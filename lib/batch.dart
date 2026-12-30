// Bounded parallelism for batch work.
//
// Photo/video date naming is local file I/O + EXIF/media-date
// parsing in the Rust core, one isolate per file — running a
// whole batch strictly one file at a time left the disk and CPU
// idle between files. Date batches run a few at a time.
//
// Document naming talks to the local Ollama model. It used to
// run strictly one file at a time, so Ollama sat idle while the
// next file was read/extracted (and, for scanned PDFs, while
// its pages were OCR'd) between requests. Document batches now
// pipeline two deep: while one file is being named, the next
// is already being read and its request is queued behind it.
// Two, not more: Ollama serves one model serially unless its
// parallel setting is raised, and every extra in-flight
// request costs KV-cache/VRAM (the vision OCR model counts
// too) for no extra inference. Depth two removes the
// extraction gap; deeper would mostly stack memory.
//
// Mapping safety: a proposal is written onto the exact item
// object its task was handed (see _proposeOne in main.dart),
// never into a position in a results list, so completion order
// cannot put one file's name on another file. Collision
// resolution and renaming still run afterwards, in list
// order, once every proposal has landed.

/// How many document (Ollama) proposals run at once.
const int documentConcurrency = 2;

/// Runs [task] over [items] with at most [concurrency] tasks in
/// flight. Every item runs exactly once; completion order may
/// differ from input order. A task that throws does not stop the
/// others — the first error is rethrown after all have finished.
Future<void> runBounded<T>(
  List<T> items,
  int concurrency,
  Future<void> Function(T item) task,
) async {
  if (items.isEmpty) return;
  final workers = concurrency.clamp(1, items.length);
  var next = 0;
  Object? firstError;
  StackTrace? firstTrace;
  Future<void> worker() async {
    while (next < items.length) {
      // Index claim is synchronous before any await, so workers
      // on Dart's single thread cannot claim the same item.
      final item = items[next++];
      try {
        await task(item);
      } catch (e, st) {
        firstError ??= e;
        firstTrace ??= st;
      }
    }
  }

  await Future.wait(List.generate(workers, (_) => worker()));
  if (firstError != null) {
    Error.throwWithStackTrace(firstError!, firstTrace!);
  }
}

/// How one pipelined task ended, for backoff purposes.
enum TaskOutcome {
  /// Named fine.
  success,

  /// This file failed (bad content, title/date guard, model not
  /// pulled, Ollama not running, ...). Nothing about the next
  /// file changes, so no pause — exactly the old behaviour.
  failure,

  /// The server itself is struggling (HTTP 429/5xx, timeout).
  /// Pause before starting more work so a struggling Ollama is
  /// not hammered by the rest of the batch.
  overload,
}

/// What a pipelined run actually did, for the diagnostics log.
class BoundedRunStats {
  /// Highest number of tasks ever in flight at once.
  int maxInFlight = 0;

  /// How many overload backoffs were applied.
  int backoffs = 0;
}

/// Like [runBounded], but tasks report a [TaskOutcome] and an
/// overload outcome closes a shared gate: no worker starts a
/// new task until the gate reopens. The pause doubles on
/// consecutive overloads ([baseBackoff], then 2x, 4x, ... up
/// to [maxBackoff]) and resets on the next success. Tasks
/// already in flight are never cancelled — they are bounded
/// already, and each keeps its own per-request timeout.
/// Per-file failures do not pause anything. A task that throws
/// counts as a failure and, as in [runBounded], the first
/// error is rethrown after all items have run.
Future<BoundedRunStats> runBoundedWithBackoff<T>(
  List<T> items,
  int concurrency,
  Future<TaskOutcome> Function(T item) task, {
  Duration baseBackoff = const Duration(seconds: 1),
  Duration maxBackoff = const Duration(seconds: 10),
}) async {
  final stats = BoundedRunStats();
  if (items.isEmpty) return stats;
  final workers = concurrency.clamp(1, items.length);
  var next = 0;
  var inFlight = 0;
  var consecutiveOverloads = 0;
  DateTime? gateUntil;
  Object? firstError;
  StackTrace? firstTrace;

  Future<void> waitForGate() async {
    while (true) {
      final until = gateUntil;
      if (until == null) return;
      final wait = until.difference(DateTime.now());
      if (wait <= Duration.zero) return;
      await Future<void>.delayed(wait);
      // Loop: another overload may have extended the gate
      // while this worker was waiting.
    }
  }

  Future<void> worker() async {
    while (next < items.length) {
      // Index claim is synchronous before any await, so workers
      // on Dart's single thread cannot claim the same item.
      final item = items[next++];
      await waitForGate();
      inFlight++;
      if (inFlight > stats.maxInFlight) stats.maxInFlight = inFlight;
      TaskOutcome outcome;
      try {
        outcome = await task(item);
      } catch (e, st) {
        firstError ??= e;
        firstTrace ??= st;
        outcome = TaskOutcome.failure;
      }
      inFlight--;
      switch (outcome) {
        case TaskOutcome.success:
          consecutiveOverloads = 0;
        case TaskOutcome.failure:
          break;
        case TaskOutcome.overload:
          consecutiveOverloads++;
          stats.backoffs++;
          var pause = baseBackoff * (1 << (consecutiveOverloads - 1));
          if (pause > maxBackoff) pause = maxBackoff;
          final until = DateTime.now().add(pause);
          if (gateUntil == null || until.isAfter(gateUntil!)) {
            gateUntil = until;
          }
      }
    }
  }

  await Future.wait(List.generate(workers, (_) => worker()));
  if (firstError != null) {
    Error.throwWithStackTrace(firstError!, firstTrace!);
  }
  return stats;
}

/// True when a document-naming error string (from the Rust
/// core, via _proposeOne's status) means Ollama itself is
/// overloaded or unreachable mid-request, as opposed to this
/// file simply failing. Only overload errors back off:
/// backing off on a title-guard rejection would just slow the
/// batch, and backing off when Ollama is not running at all
/// would turn a fast all-errors batch into a long wait for a
/// server that is not there.
bool isOverloadError(String status) {
  final s = status.toLowerCase();
  // "Ollama returned HTTP 503 Service Unavailable: ..." and
  // 'Vision model "..." returned 503 Service Unavailable. ...'
  // The "returned" anchor keeps a proposed title that merely
  // contains a number (the guard error quotes the title) from
  // counting as overload.
  for (final code in const ['429', '502', '503', '504']) {
    if (s.contains('returned http $code') || s.contains('returned $code')) {
      return true;
    }
  }
  // reqwest timeout / dropped connection mid-request:
  // "Ollama request failed: error sending request ... operation
  // timed out", "OCR request failed: ... connection reset ...".
  return s.contains('timed out') ||
      s.contains('connection reset') ||
      s.contains('connection closed');
}

/// The one rename-batch summary line for the diagnostics log.
/// Failures split by reason — target already exists, duplicate
/// final name blocked, rename itself failed — because the old
/// collapsed count could not tell a safe block (nothing lost,
/// fix the name) from a real I/O failure, and duplicate blocks
/// had no per-item log line at all. Breakdown only when
/// something failed, so a clean batch stays one short line.
String renameBatchSummaryLine({
  required int renamed,
  required int blockedExists,
  required int blockedDuplicate,
  required int ioFailed,
  required int skipped,
  required int elapsedMs,
}) {
  final failed = blockedExists + blockedDuplicate + ioFailed;
  final breakdown = failed == 0
      ? ''
      : ' (blocked_exists=$blockedExists '
          'blocked_duplicate=$blockedDuplicate io_failed=$ioFailed)';
  return 'rename batch done: $renamed renamed, $failed failed'
      '$breakdown, $skipped skipped, in $elapsedMs ms';
}
