import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_map/flutter_map.dart';

import '../basemap_renderer.dart';
import '../cache_config.dart';
import '../camera_conventions.dart';
import 'maplibre_bindings.dart';
import 'mln_library.dart';
import 'runtime_gate.dart';

// ABI constants from the vendored headers, kept local so the generated
// bindings' enum shape doesn't matter (ffigen generates enums as ints).
const _statusOk = 0; // MLN_STATUS_OK
const _eventMapIdle = 8; // MLN_RUNTIME_EVENT_MAP_IDLE
const _eventUpdateAvailable = 9; // ..._MAP_RENDER_UPDATE_AVAILABLE
const _eventFrameFinished = 14; // ..._MAP_RENDER_FRAME_FINISHED
const _cameraOptionCenter = 1 << 0; // MLN_CAMERA_OPTION_CENTER
const _cameraOptionZoom = 1 << 1; // MLN_CAMERA_OPTION_ZOOM
const _cameraOptionBearing = 1 << 2; // MLN_CAMERA_OPTION_BEARING
const _mapModeContinuous = 0; // MLN_MAP_MODE_CONTINUOUS
const _runtimeOptionMaxCacheSize = 1; // MLN_RUNTIME_OPTION_MAXIMUM_CACHE_SIZE

typedef _PresentNative = Double Function(Int64);
typedef _AttachNative = Int32 Function(Int64, Int64, Pointer<Int64>);

/// [BasemapRenderer] over maplibre_native_c via dart:ffi.
///
/// Every mln_* call happens on the thread that calls [create] — the C API is
/// owner-thread affine and returns MLN_STATUS_WRONG_THREAD otherwise, which
/// is exactly the enforcement the design wants: the whole renderer lives on
/// the Flutter UI thread.
class FfiBasemapRenderer implements BasemapRenderer {
  FfiBasemapRenderer();

  static final MaplibreBindings _b = MaplibreBindings(mlnLibrary);
  static final double Function(int) _present = mlnLibrary
      .lookupFunction<_PresentNative, double Function(int)>('fmm_present');

  /// Android only: builds the OpenGL borrowed-texture descriptor natively
  /// (its fields are all process-global EGL handles Dart would only shuttle
  /// through) and attaches. Resolved lazily so iOS never looks it up.
  static final int Function(int, int, Pointer<Int64>) _attachOpenGl = mlnLibrary
      .lookupFunction<_AttachNative, int Function(int, int, Pointer<Int64>)>(
        'fmm_attach',
      );

  /// The mln runtime is one-per-thread (a second mln_runtime_create on the
  /// same thread returns MLN_STATUS_INVALID_STATE), and every
  /// FfiBasemapRenderer lives on the Dart UI thread — so all instances share
  /// one runtime, refcounted: created by the first [create], destroyed when
  /// the last renderer [dispose]s. A runtime owns any number of maps.
  static Pointer<mln_runtime> _sharedRuntime = nullptr;
  static int _sharedRuntimeUsers = 0;

  /// Live renderers keyed by their mln_map address. The shared runtime has
  /// one event queue interleaving every map's events; whoever pumps routes
  /// each event to its map's renderer (see [_pumpEvents]).
  static final Map<int, FfiBasemapRenderer> _liveByMap = {};

  /// This instance's reference to [_sharedRuntime] (nullptr before create /
  /// after dispose) — doubles as the refcount-held flag.
  Pointer<mln_runtime> _runtime = nullptr;
  Pointer<mln_map> _map = nullptr;
  Pointer<mln_render_session> _session = nullptr;
  int _presenterId = -1;
  String? _currentStyleUrl;

  // Reused native scratch, allocated in create and freed in dispose.
  Pointer<mln_camera_options> _camera = nullptr;
  Pointer<mln_runtime_event> _event = nullptr;
  Pointer<Bool> _hasEvent = nullptr;
  Pointer<Pointer<mln_runtime>> _outRuntime = nullptr;
  Pointer<Pointer<mln_map>> _outMap = nullptr;
  Pointer<Pointer<mln_render_session>> _outSession = nullptr;

  MapCamera? _lastRenderedCamera;

  /// Android only: how many presents behind the on-screen content runs.
  ///
  /// eglSwapBuffers queues into a BufferQueue and the engine latches the
  /// buffer some frames later, so the frame just presented is NOT what this
  /// Flutter frame composites — publishing it immediately makes the residual
  /// transform assert identity while the screen still shows an older camera,
  /// and the basemap visibly trails the marker layers by that much motion.
  /// iOS publishes synchronously: its presenter hands the new buffer to the
  /// very frame being rasterized (verified by the spike's Checkpoint B), so
  /// it has no pending stage and ignores this. The exact Android depth
  /// depends on the engine's texture pipeline (ImageReader under Impeller,
  /// SurfaceTexture under Skia) — tune it empirically: the dot-locked-to-map
  /// setting is the right one. Mutable at runtime for exactly that purpose.
  static int androidPresentLatencyFrames = 1;

  /// Android only: cameras of recent presents not yet promoted to
  /// [_lastRenderedCamera] — a FIFO of depth [androidPresentLatencyFrames].
  final List<MapCamera> _pendingRenderedCameras = [];

  /// What jump_to last set — becomes [_lastRenderedCamera] once a render for
  /// it actually lands (a tick render after a failed camera render publishes
  /// this camera's content).
  MapCamera? _jumpedCamera;

  bool _updateAvailable = false;
  bool _needsRepaint = false;
  bool _renderedSinceLastTick = false;
  bool _idleSinceLastJump = false;

  final _diagnostics = <String, Object?>{};
  int _frameCount = 0;
  int _cameraRenders = 0;
  int _linkRenders = 0;
  int _skippedTicks = 0;
  int _idleEvents = 0;
  double _maxRenderMs = 0;
  int _steadyFrames = 0;
  double _steadyRenderMs = 0;
  double _steadyMaxMs = 0;
  double? _renderMsInline;
  double? _blitMs;

  /// EWMA / all-time max of one [_pumpEvents] run_once call (see the timing
  /// note there).
  double? _pumpMs;
  double _pumpMsMax = 0;

  /// Same treatment for mln_map_jump_to, to rule it in or out when pump and
  /// render times don't add up to an observed stall.
  double? _jumpMs;
  double _jumpMsMax = 0;
  int _drawCalls = 0;
  int _failStreak = 0;

  @override
  Duration? frameCap;

  /// Time since the last successful present; render() and tick() gate on it
  /// while [frameCap] is set. Starts at construction so the first render is
  /// always allowed.
  final Stopwatch _sincePresent = Stopwatch()..start();
  int _cappedTicks = 0;

  /// The [_sincePresent] reading at the start of the current present —
  /// how long the presentation pipeline had been idle before it.
  Duration _gapBeforePresent = Duration.zero;

  /// Presents closer together than this ran against a busy pipeline (raster
  /// concurrent with the next build), where the engine latches one frame
  /// late. A present after a longer idle gap is latched the same frame —
  /// the raster pass runs after the build that queued it. Misclassifying a
  /// sparse (admission-gated) present as delayed places the old camera for
  /// one frame while the screen already shows the new drift-corrected
  /// content: a full-guard-band single-frame jump. ~1.5 frames at 60 Hz.
  static const _pipelineBusy = Duration(milliseconds: 25);

  @override
  bool get isReady => _session != nullptr;

  @override
  MapCamera? get lastRenderedCamera => _lastRenderedCamera;

  @override
  bool get canSleep =>
      isReady &&
      decideSleep(
        idleSinceLastJump: _idleSinceLastJump,
        updateAvailable: _updateAvailable,
        needsRepaint: _needsRepaint,
        // Not identical means the last jump's render or present failed and
        // never landed in _lastRenderedCamera: the screen still shows the
        // old camera, so sleep stays vetoed until a later render publishes
        // it (see decideSleep's doc).
        unpublishedJump: !identical(_jumpedCamera, _lastRenderedCamera),
      );

  @override
  bool pumpWork() {
    if (!isReady || !MaplibreRuntimeGate.isOpen) return false;
    _pumpEvents();
    return _updateAvailable || _needsRepaint;
  }

  @override
  Future<bool> create({
    required int backTextureAddress,
    required int presenterId,
    required int width,
    required int height,
    required double scale,
    required String styleUrl,
  }) async {
    assert(!isReady, 'dispose before re-creating');
    _camera = calloc<mln_camera_options>();
    _event = calloc<mln_runtime_event>();
    _hasEvent = calloc<Bool>();
    _outRuntime = calloc<Pointer<mln_runtime>>();
    _outMap = calloc<Pointer<mln_map>>();
    _outSession = calloc<Pointer<mln_render_session>>();
    _presenterId = presenterId;

    final runtimeStatus = _acquireSharedRuntime();
    _diagnostics['runtimeCreateStatus'] = runtimeStatus;
    if (runtimeStatus != _statusOk) return _failCreate();

    final mapOptions = calloc<mln_map_options>();
    mapOptions.ref = _b.mln_map_options_default();
    mapOptions.ref.width = width;
    mapOptions.ref.height = height;
    mapOptions.ref.scale_factor = scale;
    mapOptions.ref.map_mode = _mapModeContinuous;
    final mapStatus = _b.mln_map_create(_runtime, mapOptions, _outMap);
    calloc.free(mapOptions);
    _diagnostics['mapCreateStatus'] = mapStatus;
    if (mapStatus != _statusOk) return _failCreate();
    _map = _outMap.value;
    _liveByMap[_map.address] = this;

    final styleNative = styleUrl.toNativeUtf8();
    _diagnostics['setStyleStatus'] = _b.mln_map_set_style_url(
      _map,
      styleNative.cast(),
    );
    calloc.free(styleNative);
    _currentStyleUrl = styleUrl;
    _b.mln_map_request_repaint(_map);

    final int attachStatus;
    if (Platform.isAndroid) {
      // The presenter (keyed by the Flutter texture id) holds the EGL handles
      // and the GL back texture; backTextureAddress is just its GL name and
      // never dereferenced here.
      final outSession = calloc<Int64>();
      attachStatus = _attachOpenGl(_map.address, presenterId, outSession);
      _outSession.value = Pointer.fromAddress(outSession.value);
      calloc.free(outSession);
    } else {
      final descriptor = calloc<mln_metal_borrowed_texture_descriptor>();
      descriptor.ref = _b.mln_metal_borrowed_texture_descriptor_default();
      descriptor.ref.extent.width = width;
      descriptor.ref.extent.height = height;
      descriptor.ref.extent.scale_factor = scale;
      descriptor.ref.texture = Pointer<Void>.fromAddress(backTextureAddress);
      attachStatus = _b.mln_metal_borrowed_texture_attach(
        _map,
        descriptor,
        _outSession,
      );
      calloc.free(descriptor);
    }
    _diagnostics['attachStatus'] = attachStatus;
    if (attachStatus != _statusOk) return _failCreate();
    _session = _outSession.value;
    return true;
  }

  /// Points [_runtime] at the shared runtime, creating it on first use.
  /// Returns the mln status (OK when the runtime already existed).
  int _acquireSharedRuntime() {
    final status = _ensureSharedRuntime();
    if (status != _statusOk) return status;
    _sharedRuntimeUsers++;
    _runtime = _sharedRuntime;
    return _statusOk;
  }

  static int _ensureSharedRuntime() {
    if (_sharedRuntime != nullptr) return _statusOk;
    final options = calloc<mln_runtime_options>();
    final outRuntime = calloc<Pointer<mln_runtime>>();
    final cachePath = MaplibreCache.databasePath.toNativeUtf8();
    options.ref = _b.mln_runtime_options_default();
    options.ref.cache_path = cachePath.cast();
    final maxBytes = MaplibreCache.maxAmbientBytes;
    if (maxBytes != null) {
      options.ref.flags |= _runtimeOptionMaxCacheSize;
      options.ref.maximum_cache_size = maxBytes;
    }
    final status = _b.mln_runtime_create(options, outRuntime);
    if (status == _statusOk) {
      _sharedRuntime = outRuntime.value;
      MaplibreCache.markRuntimeCreated();
    }
    calloc.free(options);
    calloc.free(outRuntime);
    calloc.free(cachePath); // "Copied during runtime creation."
    return status;
  }

  /// A non-renderer hold on the shared runtime (the offline facade):
  /// creates it if needed and takes one refcount, so an active download
  /// survives the last map's dispose. Returns nullptr when creation fails.
  /// Pair every call with [releaseRuntimeUser].
  static Pointer<mln_runtime> acquireRuntimeUser() {
    if (_ensureSharedRuntime() != _statusOk) return nullptr;
    _sharedRuntimeUsers++;
    return _sharedRuntime;
  }

  static void releaseRuntimeUser() {
    assert(_sharedRuntimeUsers > 0, 'unbalanced releaseRuntimeUser');
    _sharedRuntimeUsers--;
    if (_sharedRuntimeUsers == 0 && _sharedRuntime != nullptr) {
      _b.mln_runtime_destroy(_sharedRuntime);
      _sharedRuntime = nullptr;
    }
  }

  bool _failCreate() {
    dispose();
    return false;
  }

  static bool _sameCamera(MapCamera? a, MapCamera b) =>
      a != null &&
      a.center.latitude == b.center.latitude &&
      a.center.longitude == b.center.longitude &&
      a.zoom == b.zoom &&
      a.rotation == b.rotation;

  /// Records a landed render. On Android the camera enters a FIFO whose depth
  /// models the BufferQueue latch latency; whatever falls off the front has
  /// certainly reached the screen. The final presents of a gesture have no
  /// successors to push them out, so [tick]'s skip branches drain one entry
  /// per tick (one tick = one engine frame — the same cadence as the latch).
  void _publishRendered(MapCamera camera) {
    if (Platform.isAndroid &&
        androidPresentLatencyFrames > 0 &&
        _gapBeforePresent < _pipelineBusy) {
      _pendingRenderedCameras.add(camera);
      while (_pendingRenderedCameras.length > androidPresentLatencyFrames) {
        _lastRenderedCamera = _pendingRenderedCameras.removeAt(0);
      }
    } else {
      // Idle pipeline (or iOS): this present is on screen this frame.
      _pendingRenderedCameras.clear();
      _lastRenderedCamera = camera;
    }
  }

  void _promotePendingFrame() {
    if (_pendingRenderedCameras.isNotEmpty) {
      _lastRenderedCamera = _pendingRenderedCameras.removeAt(0);
    }
  }

  @override
  bool render(MapCamera camera) {
    if (!isReady || !MaplibreRuntimeGate.isOpen) return false;
    // Already rendered it (shown, or queued to show shortly): the settle
    // condition, same role as the channel era's sameCamera guard.
    final newestRendered = _pendingRenderedCameras.isNotEmpty
        ? _pendingRenderedCameras.last
        : _lastRenderedCamera;
    if (_sameCamera(newestRendered, camera)) return true;

    // Drain stale events BEFORE the jump: a MAP_IDLE emitted for the old
    // camera must not survive past it, or the sleep gate would read "idle"
    // while the new camera's tiles are still loading and park with work in
    // flight.
    _pumpEvents();

    _camera.ref = _b.mln_camera_options_default();
    _camera.ref.fields =
        _cameraOptionCenter | _cameraOptionZoom | _cameraOptionBearing;
    _camera.ref.latitude = camera.center.latitude;
    _camera.ref.longitude = camera.center.longitude;
    _camera.ref.zoom = maplibreZoom(camera.zoom);
    _camera.ref.bearing = maplibreBearing(camera.rotation);
    final jumpClock = Stopwatch()..start();
    _b.mln_map_jump_to(_map, _camera);
    final jumpMs = jumpClock.elapsedMicroseconds / 1000.0;
    _jumpMs = _jumpMs == null ? jumpMs : _jumpMs! * 0.8 + jumpMs * 0.2;
    if (jumpMs > _jumpMsMax) _jumpMsMax = jumpMs;
    _b.mln_map_request_repaint(_map);
    _jumpedCamera = camera;
    _idleSinceLastJump = false;

    // Power-saving cap: the jump above is recorded (so the sleep gate stays
    // vetoed and the ticker keeps running) but the expensive render+present
    // waits for the cap window. The next eligible tick or build lands it;
    // meanwhile the widget's residual transform places the stale frame.
    if (!frameCapSatisfied(
      frameCap: frameCap,
      sinceLastPresent: _sincePresent.elapsed,
    )) {
      _cappedTicks++;
      return false;
    }

    final clock = Stopwatch()..start();
    if (!_renderAndPresent()) return false;
    final ms = clock.elapsedMicroseconds / 1000.0;
    _renderMsInline = _renderMsInline == null
        ? ms
        : _renderMsInline! * 0.8 + ms * 0.2;

    _cameraRenders++;
    _renderedSinceLastTick = true;
    _publishRendered(camera);
    return true;
  }

  @override
  bool tick() {
    if (!isReady || !MaplibreRuntimeGate.isOpen) return false;
    _pumpEvents();
    final decision = decideTick(
      updateAvailable: _updateAvailable,
      needsRepaint: _needsRepaint,
      renderedSinceLastTick: _renderedSinceLastTick,
    );
    _renderedSinceLastTick = false;
    switch (decision) {
      case TickDecision.skipIdle:
      case TickDecision.skipRenderedThisFrame:
        // A skipped tick is one engine frame after whatever was presented
        // last — the buffer is latched by now, so the trailing pending
        // camera (the gesture's final frame) can be published.
        _promotePendingFrame();
        _skippedTicks++;
        return false;
      case TickDecision.render:
        if (!frameCapSatisfied(
          frameCap: frameCap,
          sinceLastPresent: _sincePresent.elapsed,
        )) {
          // A deferral, not a skip: flags stay pending for the next tick.
          _cappedTicks++;
          return false;
        }
        if (!_renderAndPresent()) return false;
        _linkRenders++;
        // The content just presented is whatever camera the map last jumped
        // to — which matters after a failed camera render, where this tick
        // is the retry that lands it.
        if (_jumpedCamera != null) _publishRendered(_jumpedCamera!);
        return true;
    }
  }

  /// mln render (blocks until the GPU finishes) + blit-present. True only
  /// when both landed, so callers can treat it as "the front buffer changed".
  bool _renderAndPresent() {
    _gapBeforePresent = _sincePresent.elapsed;
    _sincePresent.reset();
    final clock = Stopwatch()..start();
    final status = _b.mln_render_session_render_update(_session);
    final elapsedMs = clock.elapsedMicroseconds / 1000.0;
    _diagnostics['lastRenderStatus'] = status;
    if (status != _statusOk) {
      _noteFailure('render_update status=$status');
      return false;
    }

    final blit = _present(_presenterId);
    if (blit < 0) {
      _diagnostics['presentError'] = blit;
      _noteFailure('present rc=$blit');
      return false;
    }
    // A recovered pipeline must not keep reporting the old failure.
    _diagnostics.remove('presentError');
    if (_failStreak > 0) {
      debugPrint('MLNERR recovered after streak=$_failStreak');
      _failStreak = 0;
      _diagnostics.remove('failStreak');
    }
    _blitMs = _blitMs == null ? blit : _blitMs! * 0.8 + blit * 0.2;

    _updateAvailable = false;
    _frameCount++;
    if (elapsedMs > _maxRenderMs) _maxRenderMs = elapsedMs;
    // First frames pay style load and tile upload; not steady state.
    if (_frameCount > 30) {
      _steadyFrames++;
      _steadyRenderMs += elapsedMs;
      if (elapsedMs > _steadyMaxMs) _steadyMaxMs = elapsedMs;
    }
    _diagnostics['renderMsLast'] = _round2(elapsedMs);
    return true;
  }

  /// Render failures are otherwise invisible on device — the widget silently
  /// falls back to the residual transform, and a sustained failure looks like
  /// the map vanishing. Surface the first failure of a streak, then every
  /// ~2s of a sustained one, with the failing call and its code.
  void _noteFailure(String what) {
    _failStreak++;
    _diagnostics['failStreak'] = _failStreak;
    if (_failStreak == 1 || _failStreak % 240 == 0) {
      debugPrint('MLNERR $what streak=$_failStreak');
    }
  }

  /// Drains the runtime event queue into flags. `_updateAvailable` is sticky:
  /// set here, cleared only by a successful render — per-tick clearing would
  /// lose updates that arrive while a render is skipped.
  void _pumpEvents() {
    // Timed because run_once executes MapLibre's queued owner-thread tasks
    // (tile parse, layout, placement) synchronously on the UI thread —
    // during zoom churn this, not render_update, is where stall time hides,
    // and it otherwise shows up only as unexplained Flutter build time.
    final clock = Stopwatch()..start();
    _b.mln_runtime_run_once(_runtime);
    final ms = clock.elapsedMicroseconds / 1000.0;
    _pumpMs = _pumpMs == null ? ms : _pumpMs! * 0.8 + ms * 0.2;
    if (ms > _pumpMsMax) _pumpMsMax = ms;
    while (true) {
      _event.ref.size = sizeOf<mln_runtime_event>();
      _hasEvent.value = false;
      final status = _b.mln_runtime_poll_event(_runtime, _event, _hasEvent);
      if (status != _statusOk || !_hasEvent.value) break;
      // The queue is the shared runtime's: it interleaves every live map's
      // events, each carrying its source mln_map*. Route to that map's
      // renderer; an unknown source is a runtime-scoped event (offline
      // operations — routed to the hook) or a map destroyed with events
      // still queued (dropped, matching the old per-runtime switch's
      // default).
      final renderer = _liveByMap[_event.ref.source.address];
      if (renderer != null) {
        renderer._applyEvent(_event);
      } else {
        runtimeEventHook?.call(_event);
      }
    }
  }

  /// Offline-manager/probe seam: receives every polled event whose source is
  /// not a live map — in practice the runtime-scoped offline events
  /// (operation completed, region status/error). The event pointer is only
  /// valid during the call.
  static void Function(Pointer<mln_runtime_event> event)? runtimeEventHook;

  /// The shared runtime, for the offline probe. Offline operations are legal
  /// on it from the UI thread — the same owner-thread the renderers use.
  static Pointer<mln_runtime> get sharedRuntimeForProbe => _sharedRuntime;

  /// Pumps the shared runtime outside the render tick — the probe's driver
  /// while downloads run and the map's ticker is parked.
  static void pumpSharedRuntimeForProbe() => pumpSharedRuntime();

  // Scratch for [pumpSharedRuntime] when no renderer is live to borrow from;
  // allocated once, kept for the process (tiny, and the pump can outlive
  // any individual runtime).
  static Pointer<mln_runtime_event> _staticEvent = nullptr;
  static Pointer<Bool> _staticHasEvent = nullptr;

  /// Drains the shared runtime's queue outside the render tick: map events
  /// go to their renderers, the rest to [runtimeEventHook]. The offline
  /// facade drives this on its slow timer — including after the last map
  /// disposed, when only its own runtime hold keeps the queue alive.
  static void pumpSharedRuntime() {
    if (_sharedRuntime == nullptr || !MaplibreRuntimeGate.isOpen) return;
    if (_liveByMap.isNotEmpty) {
      // Borrow a live renderer's pump so its timing stats stay honest.
      _liveByMap.values.first._pumpEvents();
      return;
    }
    if (_staticEvent == nullptr) {
      _staticEvent = calloc<mln_runtime_event>();
      _staticHasEvent = calloc<Bool>();
    }
    _b.mln_runtime_run_once(_sharedRuntime);
    while (true) {
      _staticEvent.ref.size = sizeOf<mln_runtime_event>();
      _staticHasEvent.value = false;
      final status = _b.mln_runtime_poll_event(
        _sharedRuntime,
        _staticEvent,
        _staticHasEvent,
      );
      if (status != _statusOk || !_staticHasEvent.value) break;
      runtimeEventHook?.call(_staticEvent);
    }
  }

  void _applyEvent(Pointer<mln_runtime_event> event) {
    switch (event.ref.type) {
      case _eventUpdateAvailable:
        _updateAvailable = true;
      case _eventMapIdle:
        _idleEvents++;
        _idleSinceLastJump = true;
      case _eventFrameFinished:
        if (event.ref.payload != nullptr &&
            event.ref.payload_size >=
                sizeOf<mln_runtime_event_render_frame>()) {
          final frame = event.ref.payload
              .cast<mln_runtime_event_render_frame>()
              .ref;
          _needsRepaint = frame.needs_repaint;
          _drawCalls = frame.stats.draw_call_count;
        }
      default:
        break;
    }
  }

  @override
  void setStyle(String styleUrl) {
    if (!isReady) return;
    final native = styleUrl.toNativeUtf8();
    _diagnostics['setStyleStatus'] = _b.mln_map_set_style_url(
      _map,
      native.cast(),
    );
    calloc.free(native);
    _currentStyleUrl = styleUrl;
    _b.mln_map_request_repaint(_map);
    _idleSinceLastJump = false;
  }

  /// Cache-purge nudge (spec source check 0.1) for every live renderer:
  /// re-issue the current style URL — nothing dedupes below this, so style
  /// JSON, TileJSON, sprites and glyphs re-fetch — then clear the render
  /// sources, because a same-URL reload keeps the in-memory tile pyramids
  /// (the reparsed tileset compares value-equal). The next update
  /// re-creates every source with an empty pyramid and all visible tiles
  /// re-fetch. Owner-thread only, which is exactly this thread.
  static void nudgeAllForCachePurge() {
    for (final renderer in List.of(_liveByMap.values)) {
      if (renderer.coveredForCachePurge) {
        // Device-found: nudging a covered map is worse than useless — the
        // muted ticker consumes no repaints, the one render that does land
        // at refocus blits the undrawn framebuffer (pre-purge pixels) and
        // republishes its camera, and the settle guard then pins that
        // stale frame forever. Defer instead; the widget recreates the
        // session on refocus.
        renderer._pendingPurgeNudge = true;
      } else {
        renderer._purgeNudge();
      }
    }
  }

  @override
  bool coveredForCachePurge = false;

  bool _pendingPurgeNudge = false;

  void _purgeNudge() {
    final url = _currentStyleUrl;
    if (url != null) setStyle(url);
    if (_session != nullptr) {
      _b.mln_render_session_clear_data(_session);
    }
    // The settle guard keys on camera, not content: after a purge the
    // current camera's frame is stale, so forget rendered history or the
    // next render request reports "already rendered" and never draws.
    _pendingRenderedCameras.clear();
    _lastRenderedCamera = null;
    if (_map != nullptr) _b.mln_map_request_repaint(_map);
  }

  @override
  bool flushCachePurgeNudge() {
    if (!_pendingPurgeNudge) return false;
    _pendingPurgeNudge = false;
    return true;
  }

  static double _round2(double v) => (v * 100).roundToDouble() / 100;

  @override
  Map<String, Object?> diagnostics() {
    return <String, Object?>{
      ..._diagnostics,
      'frameCount': _frameCount,
      'cameraRenders': _cameraRenders,
      'linkRenders': _linkRenders,
      'skippedTicks': _skippedTicks,
      'cappedTicks': _cappedTicks,
      'idleEvents': _idleEvents,
      'needsRepaint': _needsRepaint,
      'drawCalls': _drawCalls,
      'renderMsMax': _round2(_maxRenderMs),
      if (_steadyFrames > 0) ...{
        'renderMsAvgSteady': _round2(_steadyRenderMs / _steadyFrames),
        'renderMsMaxSteady': _round2(_steadyMaxMs),
      },
      if (_renderMsInline != null) 'renderMsInline': _round2(_renderMsInline!),
      if (_blitMs != null) 'blitMs': _round2(_blitMs!),
      if (_pumpMs != null) 'pumpMs': _round2(_pumpMs!),
      if (_pumpMsMax > 0) 'pumpMsMax': _round2(_pumpMsMax),
      if (_jumpMs != null) 'jumpMs': _round2(_jumpMs!),
      if (_jumpMsMax > 0) 'jumpMsMax': _round2(_jumpMsMax),
    };
  }

  @override
  void dispose() {
    if (_session != nullptr) {
      _b.mln_render_session_destroy(_session);
      _session = nullptr;
    }
    if (_map != nullptr) {
      _liveByMap.remove(_map.address);
      _b.mln_map_destroy(_map);
      _map = nullptr;
    }
    if (_runtime != nullptr) {
      _runtime = nullptr;
      _sharedRuntimeUsers--;
      if (_sharedRuntimeUsers == 0) {
        _b.mln_runtime_destroy(_sharedRuntime);
        _sharedRuntime = nullptr;
      }
    }
    for (final pointer in <Pointer>[
      _camera,
      _event,
      _hasEvent,
      _outRuntime,
      _outMap,
      _outSession,
    ]) {
      if (pointer != nullptr) calloc.free(pointer);
    }
    _camera = nullptr;
    _event = nullptr;
    _hasEvent = nullptr;
    _outRuntime = nullptr;
    _outMap = nullptr;
    _outSession = nullptr;
    _lastRenderedCamera = null;
    _pendingRenderedCameras.clear();
    _jumpedCamera = null;
    _idleSinceLastJump = false;
  }
}
