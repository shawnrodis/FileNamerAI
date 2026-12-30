// Unit tests for lib/batch.dart: date batches run a few files
// at a time, document batches pipeline two deep into Ollama,
// never more than the bound, every item exactly once, and —
// the critical property — a result always lands on its own
// file even when tasks finish out of order. Run with:
// flutter test (CI runs this in windows.yml).

import 'package:filenamer_ai_flutter/batch.dart';
import 'package:flutter_test/flutter_test.dart';

/// Stands in for main.dart's FileItem: the proposal is written
/// onto the item object itself, exactly like _proposeOne does.
class _FakeItem {
  _FakeItem(this.name, this.index);
  final String name;
  final int index;
  String proposed = '';
  bool error = false;
}

void main() {
  test('runs every item exactly once, bounded concurrency', () async {
    var inFlight = 0;
    var maxInFlight = 0;
    final done = <int>[];
    await runBounded(List.generate(20, (i) => i), 4, (item) async {
      inFlight++;
      if (inFlight > maxInFlight) maxInFlight = inFlight;
      await Future<void>.delayed(const Duration(milliseconds: 5));
      inFlight--;
      done.add(item);
    });
    expect(done.length, 20);
    expect(done.toSet().length, 20);
    expect(maxInFlight, lessThanOrEqualTo(4));
    expect(maxInFlight, greaterThan(1),
        reason: 'must actually parallelize, not run sequentially');
  });

  test('empty list is a no-op', () async {
    var ran = false;
    await runBounded(<int>[], 4, (item) async => ran = true);
    expect(ran, isFalse);
    final stats = await runBoundedWithBackoff(
        <int>[], documentConcurrency, (item) async => TaskOutcome.success);
    expect(stats.maxInFlight, 0);
  });

  test('one failure does not stop the rest, error rethrown', () async {
    final done = <int>[];
    await expectLater(
      runBounded(List.generate(6, (i) => i), 3, (item) async {
        if (item == 2) throw StateError('boom');
        done.add(item);
      }),
      throwsStateError,
    );
    expect(done.toSet(), {0, 1, 3, 4, 5});
  });

  // The rename-safety property: with the pipeline two deep,
  // tasks finish out of order (here, deliberately reversed
  // within each pair), and every proposal must still land on
  // the file it was computed from — never on a neighbour.
  test('pipelined results land on their own file, out of order',
      () async {
    final items = List.generate(10, (i) => _FakeItem('file$i.pdf', i));
    final completionOrder = <String>[];
    final stats = await runBoundedWithBackoff(
      items,
      documentConcurrency,
      (item) async {
        final i = item.index;
        // Even items are slow, odd items fast: each pair
        // completes in reverse claim order.
        await Future<void>.delayed(
            Duration(milliseconds: i.isEven ? 60 : 1));
        item.proposed = 'Named For ${item.name}';
        completionOrder.add(item.name);
        return TaskOutcome.success;
      },
    );
    expect(completionOrder.length, 10);
    expect(completionOrder.toSet().length, 10,
        reason: 'every item exactly once');
    expect(completionOrder, isNot(items.map((i) => i.name).toList()),
        reason: 'test must actually complete out of order');
    for (final item in items) {
      expect(item.proposed, 'Named For ${item.name}',
          reason: '${item.name} got another file\'s name');
      expect(item.error, isFalse);
    }
    expect(stats.maxInFlight, documentConcurrency,
        reason: 'pipeline must actually run two deep');
    expect(stats.backoffs, 0);
  });

  test('mixed success/failure/overload keeps mapping and bound',
      () async {
    final items = List.generate(12, (i) => _FakeItem('doc$i.txt', i));
    var inFlight = 0;
    var maxInFlight = 0;
    final stats = await runBoundedWithBackoff(
      items,
      documentConcurrency,
      (item) async {
        inFlight++;
        if (inFlight > maxInFlight) maxInFlight = inFlight;
        final i = item.index;
        await Future<void>.delayed(Duration(milliseconds: (12 - i) * 2));
        inFlight--;
        if (i % 4 == 3) {
          item.error = true;
          item.proposed = item.name; // failure keeps own stem
          return TaskOutcome.failure;
        }
        if (i == 5) {
          item.error = true;
          item.proposed = item.name;
          return TaskOutcome.overload;
        }
        item.proposed = 'Named For ${item.name}';
        return TaskOutcome.success;
      },
      baseBackoff: const Duration(milliseconds: 20),
      maxBackoff: const Duration(milliseconds: 40),
    );
    expect(maxInFlight, lessThanOrEqualTo(documentConcurrency));
    expect(stats.backoffs, 1);
    for (final item in items) {
      if (item.error) {
        expect(item.proposed, item.name);
      } else {
        expect(item.proposed, 'Named For ${item.name}');
      }
    }
  });

  test('overload pauses new starts; per-file failure does not',
      () async {
    // Overload: the next task must not start until the gate
    // reopens.
    final starts = <int>[];
    final sw = Stopwatch()..start();
    await runBoundedWithBackoff(
      [0, 1],
      1,
      (item) async {
        starts.add(sw.elapsedMilliseconds);
        return item == 0 ? TaskOutcome.overload : TaskOutcome.success;
      },
      baseBackoff: const Duration(milliseconds: 300),
      maxBackoff: const Duration(milliseconds: 300),
    );
    expect(starts.length, 2);
    expect(starts[1] - starts[0], greaterThanOrEqualTo(200),
        reason: 'overload must pause before the next start');

    // Per-file failures (guard rejections, Ollama down) must
    // not slow the batch down at all.
    final failSw = Stopwatch()..start();
    await runBoundedWithBackoff(
      List.generate(6, (i) => i),
      documentConcurrency,
      (item) async => TaskOutcome.failure,
      baseBackoff: const Duration(milliseconds: 300),
      maxBackoff: const Duration(milliseconds: 300),
    );
    expect(failSw.elapsedMilliseconds, lessThan(200),
        reason: 'per-file failures must not back off');
  });

  test('a throwing pipelined task does not stop the rest', () async {
    final done = <int>[];
    await expectLater(
      runBoundedWithBackoff(List.generate(6, (i) => i), 2, (item) async {
        if (item == 2) throw StateError('boom');
        done.add(item);
        return TaskOutcome.success;
      }),
      throwsStateError,
    );
    expect(done.toSet(), {0, 1, 3, 4, 5});
  });

  test('isOverloadError only flags a struggling server', () {
    // Real error strings from rust/src/lib.rs.
    expect(
        isOverloadError(
            'Ollama returned HTTP 503 Service Unavailable: busy'),
        isTrue);
    expect(isOverloadError('Ollama returned HTTP 429 Too Many Requests: x'),
        isTrue);
    expect(
        isOverloadError(
            'Vision model "llava" returned 503 Service Unavailable. '
            'Is it pulled? (ollama pull llava)'),
        isTrue);
    expect(
        isOverloadError(
            'Ollama request failed: error sending request for url '
            '(http://localhost:11434/api/chat): operation timed out'),
        isTrue);
    // Not overload: no pause, old behaviour preserved.
    expect(
        isOverloadError("Ollama isn't running. Start it, then try again."),
        isFalse);
    expect(
        isOverloadError(
            'The model proposed a title that doesn\'t match the '
            'document content ("Form 503 Report") — click "New name" '
            'to try again.'),
        isFalse,
        reason: 'a number inside a quoted title is not an HTTP status');
    expect(isOverloadError('The model returned an empty name.'), isFalse);
    expect(
        isOverloadError(
            'Vision model "llava" returned 404 Not Found. '
            'Is it pulled? (ollama pull llava)'),
        isFalse);
    expect(
        isOverloadError(
            'Ollama request failed: error sending request for url '
            '(http://localhost:11434/api/chat): Connection refused'),
        isFalse,
        reason: 'Ollama down must fail fast, not back off');
  });

  group('renameBatchSummaryLine', () {
    test('clean batch stays one short line, no breakdown', () {
      final line = renameBatchSummaryLine(
          renamed: 12, blockedExists: 0, blockedDuplicate: 0,
          ioFailed: 0, skipped: 3, elapsedMs: 40);
      expect(line,
          'rename batch done: 12 renamed, 0 failed, 3 skipped, in 40 ms');
    });
    test('failures split by reason and total matches', () {
      final line = renameBatchSummaryLine(
          renamed: 5, blockedExists: 2, blockedDuplicate: 1,
          ioFailed: 1, skipped: 0, elapsedMs: 99);
      expect(line, contains('5 renamed, 4 failed'));
      expect(line, contains('blocked_exists=2'));
      expect(line, contains('blocked_duplicate=1'));
      expect(line, contains('io_failed=1'));
    });
  });
}
