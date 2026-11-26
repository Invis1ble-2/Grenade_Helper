import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;

import '../models/overlay_snapshot.dart';

typedef OverlayCommandHandler = FutureOr<void> Function(
  String command,
  Map<String, dynamic>? args,
);
typedef VoidCallback = void Function();

// 悬浮窗子进程侧 WebSocket IPC 客户端
class OverlayIpcClient {
  static const Duration _initTimeout = Duration(seconds: 10);

  final int port;
  final String token;

  WebSocket? _socket;
  OverlayCommandHandler? _onCommand;
  final List<(String, Map<String, dynamic>?)> _pendingCommands = [];
  bool _isReplaying = false;
  bool _drainScheduled = false;
  bool _closed = false;
  bool _disconnectNotified = false;
  VoidCallback? onDisconnected;

  OverlayCommandHandler? get onCommand => _onCommand;

  set onCommand(OverlayCommandHandler? value) {
    _onCommand = value;
    if (value != null && _pendingCommands.isNotEmpty) {
      _scheduleDrain();
    }
  }

  OverlayIpcClient({
    required this.port,
    required this.token,
  });

  static ({int port, String token})? parseArgs(List<String> args) {
    int? port;
    String? token;
    for (var i = 0; i < args.length - 1; i++) {
      if (args[i] == '--port') {
        port = int.tryParse(args[i + 1]);
      } else if (args[i] == '--token') {
        token = args[i + 1];
      }
    }
    if (port == null || token == null || token.isEmpty) return null;
    return (port: port, token: token);
  }

  Future<OverlayInitConfig> connectAndAwaitInit() async {
    if (_closed) {
      throw StateError('OverlayIpcClient closed');
    }
    final uri = Uri(
      scheme: 'ws',
      host: '127.0.0.1',
      port: port,
      queryParameters: {'token': token},
    );

    final socket = await WebSocket.connect(uri.toString());
    if (_closed) {
      try {
        await socket.close();
      } catch (_) {}
      throw StateError('OverlayIpcClient closed');
    }
    _socket = socket;
    final initCompleter = Completer<OverlayInitConfig>();
    // 防止超时后断连回调向无人监听的 Future 抛出未捕获错误
    initCompleter.future.ignore();

    socket.listen(
      (raw) => _handleServerMessage(raw, initCompleter),
      onDone: () => _failInitAndDisconnect(
        initCompleter,
        StateError('IPC closed before init'),
      ),
      onError: (Object error) => _failInitAndDisconnect(initCompleter, error),
      cancelOnError: true,
    );

    try {
      return await initCompleter.future.timeout(_initTimeout);
    } catch (_) {
      if (identical(_socket, socket)) {
        _socket = null;
      }
      try {
        await socket.close();
      } catch (_) {}
      rethrow;
    }
  }

  void sendEvent(String event, [Map<String, dynamic>? args]) {
    if (_closed) return;
    final socket = _socket;
    if (socket == null || socket.readyState != WebSocket.open) return;
    try {
      socket.add(jsonEncode({
        'event': event,
        if (args != null) 'args': args,
      }));
    } catch (e) {
      debugPrint('[OverlayIpcClient] Failed to send event $event: $e');
    }
  }

  Future<void> close() async {
    _closed = true;
    _pendingCommands.clear();
    try {
      await _socket?.close();
    } catch (_) {}
    _socket = null;
  }

  void _handleServerMessage(
    dynamic raw,
    Completer<OverlayInitConfig> initCompleter,
  ) {
    if (_closed || raw is! String) return;
    try {
      final dynamic decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final rawCmd = decoded['cmd'];
      if (rawCmd is! String) return;

      final rawArgs = decoded['args'];
      final args = rawArgs is Map ? Map<String, dynamic>.from(rawArgs) : null;
      if (rawCmd == 'init') {
        if (!initCompleter.isCompleted) {
          if (args == null) {
            _failInitAndDisconnect(
              initCompleter,
              StateError('Missing init args'),
            );
          } else {
            initCompleter.complete(OverlayInitConfig.fromJson(args));
          }
        }
        return;
      }
      // 所有非 init 指令统一入队串行执行，防止异步指令并发交错
      _pendingCommands.add((rawCmd, args));
      if (_onCommand != null) {
        _scheduleDrain();
      }
    } catch (e) {
      if (!initCompleter.isCompleted) {
        _failInitAndDisconnect(initCompleter, e);
      } else {
        debugPrint('[OverlayIpcClient] Invalid server message: $e');
      }
    }
  }

  void _scheduleDrain() {
    if (_closed || _isReplaying || _drainScheduled) return;
    _drainScheduled = true;
    unawaited(_drainPendingCommands());
  }

  Future<void> _drainPendingCommands() async {
    if (_isReplaying) return;
    _isReplaying = true;
    try {
      // 让出当前同步执行栈，避免阻塞 onCommand setter 赋值
      await Future<void>.value();
      _drainScheduled = false;
      while (!_closed && _pendingCommands.isNotEmpty && _onCommand != null) {
        final handler = _onCommand!;
        final (cmd, args) = _pendingCommands.removeAt(0);
        try {
          await handler(cmd, args);
        } catch (e, st) {
          debugPrint(
              '[OverlayIpcClient] Error replaying command $cmd: $e\n$st');
        }
      }
    } finally {
      _drainScheduled = false;
      _isReplaying = false;
      if (!_closed && _pendingCommands.isNotEmpty && _onCommand != null) {
        _scheduleDrain();
      }
    }
  }

  void _failInitAndDisconnect(
    Completer<OverlayInitConfig> initCompleter,
    Object error,
  ) {
    if (!initCompleter.isCompleted) {
      initCompleter.completeError(error);
    }
    if (_closed || _disconnectNotified) return;
    _disconnectNotified = true;
    onDisconnected?.call();
  }
}
