// Bounded parallelism for batch work.
//
// Photo/video date naming is local file I/O + EXIF/media-date
// parsing in the Rust core, one isolate per file — running a
// whole batch strictly one file at a time left the disk and CPU
// idle between files. Date batches now run a few at a time.
// Document naming stays sequential: it talks to the local Ollama
// model, and queueing parallel prompts at it helps nobody.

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
