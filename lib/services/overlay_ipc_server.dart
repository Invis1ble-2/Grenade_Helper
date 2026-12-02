import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui' show Offset, Size;

import 'package:flutter/foundation.dart';
import 'package:isar_community/isar.dart';

import '../bootstrap/overlay_process_bootstrap.dart'
    show enumerateWindowsDisplayMonitors, resolveOverlayPlacement;
import '../models.dart';
import '../models/overlay_snapshot.dart';
import 'settings_service.dart';

// 主进程侧悬浮窗独立子进程 WebSocket IPC 服务端
class OverlayIpcServer {
  static const Duration _releaseMediaTimeout = Duration(seconds: 2);
  static const Duration _processReadyTimeout = Duration(seconds: 10);
  static const Duration _gracefulCloseTimeout = Duration(milliseconds: 800);
  static const Duration _snapshotDebounceDuration = Duration(milliseconds: 50);

  final Isar isar;
  final SettingsService settingsService;
  final VoidCallback? onOverlayHidden;

  HttpServer? _server;
  WebSocket? _socket;
  Process? _process;
  String? _token;
  Completer<void>? _readyCompleter;
  Future<void>? _startingFuture;
  Future<void>? _disposingFuture;
  Future<void> _pendingPersistence = Future<void>.value();
  bool _disposed = false;
  int _nextRequestId = 0;
  int _socketGeneration = 0;
  final Map<int, Completer<void>> _pendingReleaseAcks = {};

  GameMap? _activeMap;
  MapLayer? _activeLayer;
  StreamSubscription<void>? _grenadeWatcher;
  Timer? _snapshotDebounce;

  OverlayIpcServer({
    required this.isar,
    required this.settingsService,
    this.onOverlayHidden,
  });

  bool get isConnected =>
      _socket != null && _socket!.readyState == WebSocket.open;

  void setActiveMap(GameMap map, MapLayer layer) {
    if (_disposed) return;
    _activeMap = map;
    _activeLayer = layer;
    _rebindGrenadeWatcher();
    if (isConnected) {
      _pushCurrentMapSnapshot();
    }
  }

  void clearActiveMap() {
    _cancelGrenadeWatcher();
    _snapshotDebounce?.cancel();
    _activeMap = null;
    _activeLayer = null;
    if (isConnected) {
      _sendRaw({'cmd': 'clear_map'});
    }
  }

  Future<void> ensureRunning() async {
    if (_disposed) return;
    if (_startingFuture != null) {
      await _startingFuture;
      return;
    }
    if (isConnected) return;

    final completer = Completer<void>();
    completer.future.ignore();
    _startingFuture = completer.future;
    try {
      await _startServerIfNeeded();
      await _spawnOverlayProcess();
      completer.complete();
    } catch (e, stack) {
      debugPrint('[OverlayIpcServer] Failed to start overlay process: $e');
      if (!completer.isCompleted) {
        completer.completeError(e, stack);
      }
      rethrow;
    } finally {
      _startingFuture = null;
    }
  }

  Future<void> showOverlay() async {
    await ensureRunning();
    if (!trySendCommand('show_overlay')) {
      throw StateError('Failed to send show_overlay command');
    }
  }

  void hideOverlay() {
    if (!isConnected) return;
    sendCommand('hide_overlay');
  }

  void sendCommand(String command, [Map<String, dynamic>? args]) {
    trySendCommand(command, args);
  }

  bool trySendCommand(String command, [Map<String, dynamic>? args]) {
    if (_disposed || !isConnected) return false;
    if (command == 'reload_data') {
      return _pushCurrentMapSnapshot();
    }
    return _sendRaw({
      'cmd': command,
      if (args != null) 'args': args,
    });
  }

  Future<void> releaseMediaFiles(List<String> paths) async {
    if (_disposed || !isConnected || paths.isEmpty) return;
    final requestId = ++_nextRequestId;
    final completer = Completer<void>();
    try {
      _pendingReleaseAcks[requestId] = completer;
      final sent = _sendRaw({
        'cmd': 'release_media',
        'args': {
          'requestId': requestId,
          'paths': paths,
        },
      });
      if (!sent) return;
      await completer.future.timeout(_releaseMediaTimeout, onTimeout: () {});
    } finally {
      _pendingReleaseAcks.remove(requestId);
    }
  }

  @visibleForTesting
  Future<({int port, String token})> startServerForTesting() async {
    if (_disposed) {
      throw StateError('OverlayIpcServer disposed');
    }
    await _startServerIfNeeded();
    final server = _server;
    final token = _token;
    if (_disposed || server == null || token == null) {
      throw StateError('OverlayIpcServer disposed');
    }
    return (port: server.port, token: token);
  }

  @visibleForTesting
  Future<void> closeSocketQuietlyForTesting() => _closeSocketQuietly();

  Future<void> dispose() {
    final existing = _disposingFuture;
    if (existing != null) return existing;
    final future = _performDispose();
    _disposingFuture = future;
    return future;
  }

  Future<void> _performDispose() async {
    _disposed = true;
    _completePendingReleaseAcks();
    _cancelGrenadeWatcher();
    _snapshotDebounce?.cancel();

    final ready = _readyCompleter;
    _readyCompleter = null;
    if (ready != null && !ready.isCompleted) {
      ready.completeError(StateError('OverlayIpcServer disposed'));
    }

    final starting = _startingFuture;
    if (starting != null) {
      try {
        await starting.timeout(_gracefulCloseTimeout);
      } catch (_) {}
    }

    final process = _process;
    if (isConnected) {
      _sendRaw({'cmd': 'close'});
      if (process != null) {
        try {
          await process.exitCode.timeout(_gracefulCloseTimeout);
        } catch (_) {}
      }
    }

    if (process != null) {
      try {
        process.kill();
      } catch (_) {}
      _process = null;
    }

    await _closeSocketQuietly();
    try {
      await _server?.close(force: true);
    } catch (_) {}
    _server = null;

    await _waitForPendingPersistence();
  }

  Future<void> _startServerIfNeeded() async {
    if (_server != null || _disposed) return;
    _token = _generateToken();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    if (_disposed) {
      await server.close(force: true);
      return;
    }
    _server = server;
    server.listen(_handleHttpRequest);
  }

  Future<void> _handleHttpRequest(HttpRequest request) async {
    try {
      final token = request.uri.queryParameters['token'];
      if (token != _token || !WebSocketTransformer.isUpgradeRequest(request)) {
        request.response.statusCode = HttpStatus.forbidden;
        await request.response.close();
        return;
      }

      final socket = await WebSocketTransformer.upgrade(request);
      if (_disposed || token != _token) {
        await _closeWebSocketQuietly(socket);
        return;
      }
      final generation = ++_socketGeneration;
      await _closeSocketQuietly();
      if (_disposed || generation != _socketGeneration || token != _token) {
        await _closeWebSocketQuietly(socket);
        return;
      }
      _socket = socket;

      socket.listen(
        _handleClientMessage,
        onDone: () => _handleSocketClosed(socket),
        onError: (_) => _handleSocketClosed(socket),
        cancelOnError: true,
      );

      _sendRaw({
        'cmd': 'init',
        'args': _buildInitConfig().toJson(),
      });
      // 握手发出初始快照后立即绑定监听，防止子进程 ready 前数据库写入漏推
      _rebindGrenadeWatcher();
    } catch (e) {
      debugPrint('[OverlayIpcServer] Request error: $e');
    }
  }

  Future<void> _spawnOverlayProcess() async {
    if (_disposed || _server == null || _token == null) return;
    final oldProcess = _process;
    if (oldProcess != null) {
      // 先清空引用再清理旧进程，避免退出回调误判为当前进程
      _process = null;
      try {
        oldProcess.kill();
      } catch (_) {}
    }
    final ready = Completer<void>();
    // 防止在 Process.start 挂起或销毁早退时触发未捕获异步错误
    ready.future.ignore();
    _readyCompleter = ready;

    final Process process;
    try {
      process = await Process.start(
        Platform.resolvedExecutable,
        [
          '--overlay',
          '--port',
          '${_server!.port}',
          '--token',
          _token!,
        ],
      );
    } catch (_) {
      if (identical(_readyCompleter, ready)) {
        _readyCompleter = null;
      }
      rethrow;
    }
    if (_disposed) {
      if (identical(_readyCompleter, ready)) {
        _readyCompleter = null;
      }
      try {
        process.kill();
      } catch (_) {}
      return;
    }

    _process = process;
    _attachDebugLogPipes(process);

    unawaited(process.exitCode.then((code) {
      final isCurrent = identical(_process, process);
      if (isCurrent) {
        _process = null;
      }
      if (!ready.isCompleted) {
        ready.completeError(
          StateError('Overlay process exited early with code $code'),
        );
      }
      if (isCurrent && !_disposed) {
        unawaited(_closeSocketQuietly());
        _cancelGrenadeWatcher();
        onOverlayHidden?.call();
      }
    }));

    try {
      await ready.future.timeout(_processReadyTimeout);
    } catch (_) {
      if (identical(_readyCompleter, ready)) {
        _readyCompleter = null;
      }
      if (identical(_process, process)) {
        _process = null;
      }
      try {
        process.kill();
      } catch (_) {}
      await _closeSocketQuietly();
      _token = _generateToken();
      rethrow;
    }
    if (identical(_readyCompleter, ready)) {
      _readyCompleter = null;
    }
  }

  void _attachDebugLogPipes(Process process) {
    if (kReleaseMode) {
      unawaited(process.stdout.drain<void>());
      unawaited(process.stderr.drain<void>());
      return;
    }
    process.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(
          (line) => debugPrint('[Overlay] $line'),
          onError: (_) {},
        );
    process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(
          (line) => debugPrint('[Overlay:err] $line'),
          onError: (_) {},
        );
  }

  void _handleClientMessage(dynamic raw) {
    if (raw is! String) return;
    try {
      final dynamic decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final rawEvent = decoded['event'];
      if (rawEvent is! String) return;
      final rawArgs = decoded['args'];
      final args = rawArgs is Map ? Map<String, dynamic>.from(rawArgs) : null;

      switch (rawEvent) {
        case 'ready':
          if (_readyCompleter != null && !_readyCompleter!.isCompleted) {
            _readyCompleter!.complete();
          }
        case 'hidden':
          onOverlayHidden?.call();
        case 'bounds_changed':
          final rawX = args?['x'];
          final rawY = args?['y'];
          if (rawX is num && rawY is num) {
            final x = rawX.toDouble();
            final y = rawY.toDouble();
            if (x.isFinite && y.isFinite) {
              final sanitized = _sanitizeNormalizedPosition(x, y);
              _enqueuePersistence(
                () => settingsService.setOverlayPosition(
                  sanitized.dx,
                  sanitized.dy,
                ),
              );
            }
          }
        case 'nav_speed_changed':
          final rawSpeed = args?['speed'];
          if (rawSpeed is num && rawSpeed.isFinite) {
            final speed = rawSpeed.toInt().clamp(1, 5);
            _enqueuePersistence(
              () => settingsService.setOverlayNavSpeed(speed),
            );
          }
        case 'media_released':
          final rawRequestId = args?['requestId'];
          if (rawRequestId is num && rawRequestId.isFinite) {
            final completer = _pendingReleaseAcks.remove(rawRequestId.toInt());
            if (completer != null && !completer.isCompleted) {
              completer.complete();
            }
          }
      }
    } catch (e) {
      debugPrint('[OverlayIpcServer] Invalid client message: $e');
    }
  }

  void _handleSocketClosed(WebSocket closedSocket) {
    if (_socket != closedSocket) return;
    final wasReady = _readyCompleter == null;
    _socket = null;
    _completePendingReleaseAcks();
    _cancelGrenadeWatcher();
    _snapshotDebounce?.cancel();
    _snapshotDebounce = null;
    if (_readyCompleter != null && !_readyCompleter!.isCompleted) {
      _readyCompleter!.completeError(StateError('Overlay socket closed'));
    }
    unawaited(_closeWebSocketQuietly(closedSocket));
    if (!_disposed && wasReady) {
      final proc = _process;
      _process = null;
      if (proc != null) {
        try {
          proc.kill();
        } catch (_) {}
      }
      onOverlayHidden?.call();
    }
  }

  void _rebindGrenadeWatcher() {
    _cancelGrenadeWatcher();
    if (!isar.isOpen || _disposed || !isConnected || _activeLayer == null) {
      return;
    }

    final layerId = _activeLayer!.id;
    final callerZone = Zone.current;
    Zone.root.run(() {
      _grenadeWatcher = isar.grenades
          .filter()
          .layer((q) => q.idEqualTo(layerId))
          .watch(fireImmediately: false)
          .listen(
            (_) {
              callerZone.run(() {
                if (_disposed || !isConnected || !isar.isOpen) return;
                _snapshotDebounce?.cancel();
                _snapshotDebounce = Timer(
                  _snapshotDebounceDuration,
                  _pushCurrentMapSnapshot,
                );
              });
            },
            onError: (Object error, StackTrace stackTrace) {
              if (!isar.isOpen || _disposed) return;
              debugPrint('[OverlayIpcServer] Grenade watcher error: $error');
            },
          );
    });
  }

  void _cancelGrenadeWatcher() {
    final sub = _grenadeWatcher;
    _grenadeWatcher = null;
    if (sub == null) return;
    Zone.root.run(() {
      unawaited(sub.cancel().catchError((_) {}));
    });
  }

  void _completePendingReleaseAcks() {
    for (final completer in _pendingReleaseAcks.values) {
      if (!completer.isCompleted) {
        completer.complete();
      }
    }
    _pendingReleaseAcks.clear();
  }

  Future<void> _closeSocketQuietly() async {
    final socket = _socket;
    if (socket == null) return;
    _socket = null;
    _completePendingReleaseAcks();
    _cancelGrenadeWatcher();
    _snapshotDebounce?.cancel();
    _snapshotDebounce = null;
    await _closeWebSocketQuietly(socket);
  }

  Future<void> _closeWebSocketQuietly(WebSocket? socket) async {
    try {
      await socket?.close();
    } catch (_) {}
  }

  bool _pushCurrentMapSnapshot() {
    if (_disposed || !isConnected || !isar.isOpen) return false;
    final snapshot = _buildCurrentMapSnapshot();
    if (snapshot == null) {
      return _sendRaw({'cmd': 'clear_map'});
    }
    return _sendRaw({'cmd': 'set_map_snapshot', 'args': snapshot.toJson()});
  }

  OverlayMapSnapshot? _buildCurrentMapSnapshot() {
    final mapId = _activeMap?.id;
    final layerId = _activeLayer?.id;
    if (mapId == null || layerId == null || !isar.isOpen) return null;

    final map = isar.gameMaps.getSync(mapId);
    final layer = isar.mapLayers.getSync(layerId);
    if (map == null || layer == null) return null;

    return OverlayMapSnapshot.fromIsar(map, layer);
  }

  void _enqueuePersistence(Future<void> Function() task) {
    final next = _pendingPersistence
        .catchError((Object _) {})
        .then((_) => task())
        .catchError((Object e) {
      debugPrint('[OverlayIpcServer] Failed to persist overlay setting: $e');
    });
    _pendingPersistence = next;
  }

  Future<void> _waitForPendingPersistence() async {
    while (true) {
      final pending = _pendingPersistence;
      await pending.timeout(const Duration(seconds: 2), onTimeout: () {});
      if (identical(pending, _pendingPersistence)) break;
    }
  }

  Offset _sanitizeNormalizedPosition(double x, double y) {
    final monitors = enumerateWindowsDisplayMonitors();
    if (monitors.isEmpty) return Offset(x, y);
    // 钳位尺寸索引以匹配子进程实际创建的窗口宽高
    final clampedSizeIndex = settingsService.getOverlaySize().clamp(0, 2);
    final size = SettingsService.calculateSizePixels(clampedSizeIndex);
    final placement = resolveOverlayPlacement(
      normalizedPosition: Offset(x, y),
      logicalSize: Size(size.$1, size.$2),
      monitors: monitors,
    );
    return placement.normalizedPosition;
  }

  OverlayInitConfig _buildInitConfig() {
    final clampedSizeIndex = settingsService.getOverlaySize().clamp(0, 2);
    final size = SettingsService.calculateSizePixels(clampedSizeIndex);
    final savedX = settingsService.getOverlayX();
    final savedY = settingsService.getOverlayY();
    final hasValidSaved =
        savedX != null && savedY != null && savedX.isFinite && savedY.isFinite;
    // 兼容历史右下角停靠残留坐标，避免窗口在屏幕外初始化
    final legacyParked = hasValidSaved &&
        (savedX - (1.0 - size.$1)).abs() < 0.5 &&
        (savedY - (1.0 - size.$2)).abs() < 0.5;

    var resolvedX = (!hasValidSaved || legacyParked) ? 100.0 : savedX;
    var resolvedY = (!hasValidSaved || legacyParked) ? 100.0 : savedY;

    final monitors = enumerateWindowsDisplayMonitors();
    if (monitors.isNotEmpty) {
      final placement = resolveOverlayPlacement(
        normalizedPosition: Offset(resolvedX, resolvedY),
        logicalSize: Size(size.$1, size.$2),
        monitors: monitors,
      );
      resolvedX = placement.normalizedPosition.dx;
      resolvedY = placement.normalizedPosition.dy;
      if (hasValidSaved && !legacyParked && placement.wasClamped) {
        _enqueuePersistence(
          () => settingsService.setOverlayPosition(resolvedX, resolvedY),
        );
      }
    }

    return OverlayInitConfig(
      x: resolvedX,
      y: resolvedY,
      sizeIndex: clampedSizeIndex,
      opacity: settingsService.getOverlayOpacity(),
      navSpeedLevel: settingsService.getOverlayNavSpeed(),
      useLegacyIcons: settingsService.getMapMarkerUseEmoji(),
      hotkeys: settingsService.getHotkeys(),
      mapSnapshot: _buildCurrentMapSnapshot(),
    );
  }

  bool _sendRaw(Map<String, dynamic> payload) {
    final socket = _socket;
    if (socket == null || socket.readyState != WebSocket.open) return false;
    final String encoded;
    try {
      encoded = jsonEncode(payload);
    } catch (e) {
      debugPrint('[OverlayIpcServer] Failed to encode payload: $e');
      return false;
    }
    try {
      socket.add(encoded);
      return true;
    } catch (e) {
      debugPrint('[OverlayIpcServer] Failed to send payload: $e');
      _handleSocketClosed(socket);
      return false;
    }
  }

  static String _generateToken() {
    final rng = Random.secure();
    final bytes = List<int>.generate(24, (_) => rng.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }
}
