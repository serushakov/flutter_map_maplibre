import 'package:flutter/widgets.dart';

/// Whether MapLibre's runtime may be pumped or rendered now: not while the
/// app is hidden or in the background.
///
/// On iOS the runtime is pumped from the Dart UI thread, which is the main
/// thread, and `mln_runtime_run_once` runs the main run loop. In the
/// background that lets UIKit deliver notifications (backgrounding, memory
/// warnings) into the middle of the FFI call, where Flutter's engine
/// observers abort — the `run_runtime_once` SIGABRT. The pumps keep running
/// in the background because Dart timers do, in apps that stay alive there
/// (background location). Shut, nothing calls in; the work waits, and the
/// first pump after the app is back catches up.
class MaplibreRuntimeGate with WidgetsBindingObserver {
  MaplibreRuntimeGate._();

  static final _instance = MaplibreRuntimeGate._();
  static bool _observing = false;
  static bool _open = true;

  /// Open unless the app is hidden, paused or detached. Starts watching the
  /// lifecycle on first use; open before there's a binding (tests).
  static bool get isOpen {
    if (!_observing) _observe();
    return _open;
  }

  static void _observe() {
    final binding = WidgetsBinding.instance;
    _observing = true;
    binding.addObserver(_instance);
    final state = binding.lifecycleState;
    if (state != null) _open = _allows(state);
  }

  static bool _allows(AppLifecycleState state) =>
      state == AppLifecycleState.resumed || state == AppLifecycleState.inactive;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _open = _allows(state);
  }

  @visibleForTesting
  static void setOpenForTesting(bool open) {
    _observing = true;
    _open = open;
  }

  @visibleForTesting
  static void resetForTesting() {
    if (_observing) WidgetsBinding.instance.removeObserver(_instance);
    _observing = false;
    _open = true;
  }
}
