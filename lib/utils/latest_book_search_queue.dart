import 'dart:async';

const bookSearchIdleDelay = Duration(seconds: 2);

/// Serialize pages within the current query, retaining only its newest
/// pending operation. Invalidating a query detaches its drain immediately;
/// the next query never waits for an abandoned operation to return.
/// Callers cancel the transport where possible and guard result publication
/// with their own query generation.
class LatestBookSearchQueue {
  int _generation = 0;
  bool _running = false;
  ({Future<void> Function() run, Completer<void> done})? _pending;

  Future<void> submit(Future<void> Function() run) {
    _dropPending();
    final done = Completer<void>();
    _pending = (run: run, done: done);
    if (!_running) unawaited(_drain(_generation));
    return done.future;
  }

  void _dropPending() {
    final pending = _pending;
    _pending = null;
    pending?.done.complete();
  }

  void cancelPending() {
    _generation++;
    _running = false;
    _dropPending();
  }

  Future<void> _drain(int generation) async {
    _running = true;
    try {
      while (generation == _generation && _pending != null) {
        final job = _pending!;
        _pending = null;
        try {
          await job.run();
          job.done.complete();
        } catch (error, stack) {
          job.done.completeError(error, stack);
        }
      }
    } finally {
      if (generation == _generation) _running = false;
    }
  }
}
