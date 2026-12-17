import 'dart:async';

/// Lets the user, or leaving a room, stop a LAN transfer. Cancelling runs
/// the listeners at once; transfers close their connection from one.
class TransferCancel {
  bool _cancelled = false;
  final List<void Function()> _listeners = <void Function()>[];

  bool get isCancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final listener in List.of(_listeners)) {
      listener();
    }
  }

  /// Runs [listener] on cancel (at once if already cancelled). Returns a
  /// function that removes it.
  void Function() onCancel(void Function() listener) {
    if (_cancelled) {
      listener();
      return () {};
    }
    _listeners.add(listener);
    return () => _listeners.remove(listener);
  }
}

class TransferCancelledException implements Exception {
  const TransferCancelledException();

  @override
  String toString() => 'Transfer cancelled.';
}

/// Fires [onIdle] once when [kick] has not been called for [idle]. A
/// transfer kicks it for every chunk, so it fires only when bytes stop.
class IdleWatchdog {
  IdleWatchdog(this.idle, this.onIdle);

  final Duration idle;
  final void Function() onIdle;
  Timer? _timer;
  bool _fired = false;

  bool get fired => _fired;

  void kick([Duration? wait]) {
    if (_fired) return;
    _timer?.cancel();
    _timer = Timer(wait ?? idle, () {
      _fired = true;
      onIdle();
    });
  }

  void stop() => _timer?.cancel();
}
