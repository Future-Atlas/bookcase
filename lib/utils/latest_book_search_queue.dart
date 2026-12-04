import 'dart:async';

/// Serialize catalogue searches, retaining only the newest waiting operation.
/// The caller invalidates an old generation immediately; its in-flight
/// request may finish, but no intermediate query needs to hit the network.
class LatestBookSearchQueue {
  bool _running = false;
  ({Future<void> Function() run, Completer<void> done})? _pending;

  Future<void> submit(Future<void> Function() run) {
    cancelPending();
    final done = Completer<void>();
    _pending = (run: run, done: done);
    if (!_running) unawaited(_drain());
    return done.future;
  }

  void cancelPending() {
    final pending = _pending;
    _pending = null;
    pending?.done.complete();
  }

  Future<void> _drain() async {
    _running = true;
    try {
      while (_pending != null) {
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
      _running = false;
    }
  }
}
