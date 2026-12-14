import 'package:flutter/widgets.dart';
import 'package:flutter_map_maplibre/src/ffi/runtime_gate.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(MaplibreRuntimeGate.resetForTesting);

  test('shut while the app is hidden or in the background', () {
    final binding = TestWidgetsFlutterBinding.instance;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(MaplibreRuntimeGate.isOpen, isTrue);

    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    expect(MaplibreRuntimeGate.isOpen, isTrue);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    expect(MaplibreRuntimeGate.isOpen, isFalse);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    expect(MaplibreRuntimeGate.isOpen, isFalse);

    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(MaplibreRuntimeGate.isOpen, isTrue);
  });
}
