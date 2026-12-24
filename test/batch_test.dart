// Unit tests for lib/batch.dart runBounded: date batches run a
// few files at a time, never more than the bound, every item
// exactly once. Run with: flutter test (CI runs this in
// windows.yml).

import 'package:filenamer_ai_flutter/batch.dart';
import 'package:flutter_test/flutter_test.dart';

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
}
