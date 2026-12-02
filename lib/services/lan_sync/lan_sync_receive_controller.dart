import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:isar_community/isar.dart';

import 'lan_sync_auth.dart';
import 'receive/lan_receive_models.dart';
import 'receive/lan_receive_request_router.dart';

export 'receive/lan_receive_models.dart'
    show
        LanIncomingTransferRequest,
        LanIncomingTransferRequestStatus,
        LanReceiveTaskStatus,
        LanReceivedPackageTask;

/// 局域网同步接收服务门面控制器
class LanSyncReceiveController extends ChangeNotifier {
  final Isar isar;
  String _localNodeId;
  HttpServer? _server;
  bool _disposed = false;
  bool _isStarting = false;
  int _startEpoch = 0;
  String? _lastError;
  final List<String> _localIps = [];
  final List<LanReceivedPackageTask> _tasks = [];
  final List<LanIncomingTransferRequest> _incomingRequests = [];
  final Map<String, String> _trustedPeerSecrets = <String, String>{};
  String _localDeviceName = Platform.localHostname;
  bool _requireAuthForUpload = false;
  String? _activePairCode;
  int? _activePairCodeExpireAtMs;
  final Future<HttpServer> Function(
    Object address,
    int port, {
    bool shared,
  }) _bindServer;
  final Future<List<NetworkInterface>> Function()? _listInterfaces;
  late final LanReceiveRequestRouter _router =
      LanReceiveRequestRouter(_ControllerRouterDelegate(this));

  LanSyncReceiveController({
    required this.isar,
    String? stableNodeId,
    @visibleForTesting
    Future<HttpServer> Function(
      Object address,
      int port, {
      bool shared,
    })? serverBinder,
    Future<List<NetworkInterface>> Function()? interfaceLister,
  })  : _localNodeId = (stableNodeId ?? '').trim().isEmpty
            ? 'node_${LanSyncAuth.generateSecret(bytes: 9)}'
            : stableNodeId!.trim(),
        _bindServer = serverBinder ?? _defaultBindServer,
        _listInterfaces = interfaceLister;

  static Future<HttpServer> _defaultBindServer(
    Object address,
    int port, {
    bool shared = false,
  }) {
    return HttpServer.bind(address, port, shared: shared);
  }

  bool get isStarting => _isStarting;
  bool get isRunning => _server != null;
  int? get port => _server?.port;
  String? get lastError => _lastError;
  String get localNodeId => _localNodeId;
  String get localDeviceId => _localNodeId;
  String get localDeviceName => _localDeviceName;
  bool get requireAuthForUpload => _requireAuthForUpload;
  String? get activePairCode => _activePairCode;
  DateTime? get activePairCodeExpireAt => _activePairCodeExpireAtMs == null
      ? null
      : DateTime.fromMillisecondsSinceEpoch(_activePairCodeExpireAtMs!);
  List<String> get localIps => List.unmodifiable(_localIps);
  List<LanReceivedPackageTask> get tasks => List.unmodifiable(_tasks);
  List<LanIncomingTransferRequest> get incomingRequests =>
      List.unmodifiable(_incomingRequests);
  int get trustedPeerCount => _trustedPeerSecrets.length;

  String get healthPath => LanReceiveRequestRouter.healthPath;
  String get pairPath => LanReceiveRequestRouter.pairPath;
  String get transferRequestPath => LanReceiveRequestRouter.transferRequestPath;
  String get transferRequestStatusPath =>
      LanReceiveRequestRouter.transferRequestStatusPath;
  String get transferManifestPath =>
      LanReceiveRequestRouter.transferManifestPath;
  String get uploadPath => LanReceiveRequestRouter.uploadPath;

  void setLocalNodeId(String nodeId) {
    final next = nodeId.trim();
    if (next.isEmpty || next == _localNodeId) return;
    _localNodeId = next;
    notifyListeners();
  }

  void setLocalDeviceName(String name) {
    final next = name.trim();
    if (next.isEmpty || next == _localDeviceName) return;
    _localDeviceName = next;
    notifyListeners();
  }

  void setRequireAuthForUpload(bool value) {
    if (_requireAuthForUpload == value) return;
    _requireAuthForUpload = value;
    notifyListeners();
  }

  void setTrustedPeerSecrets(Map<String, String> peerSecretByPeerId) {
    _trustedPeerSecrets
      ..clear()
      ..addEntries(peerSecretByPeerId.entries.where(
        (e) => e.key.trim().isNotEmpty && e.value.trim().isNotEmpty,
      ));
    notifyListeners();
  }

  String issuePairCode({Duration ttl = const Duration(minutes: 5)}) {
    _activePairCode = LanSyncAuth.generatePairCode();
    _activePairCodeExpireAtMs = DateTime.now().add(ttl).millisecondsSinceEpoch;
    notifyListeners();
    return _activePairCode!;
  }

  void clearPairCode() {
    _activePairCode = null;
    _activePairCodeExpireAtMs = null;
    notifyListeners();
  }

  Future<void> refreshLocalIps() async {
    try {
      final interfaces = await (_listInterfaces?.call() ??
          NetworkInterface.list(
            type: InternetAddressType.IPv4,
            includeLoopback: false,
          ));
      final next = <String>{};
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          if (addr.isLoopback ||
              addr.isLinkLocal ||
              addr.type != InternetAddressType.IPv4) {
            continue;
          }
          next.add(addr.address);
        }
      }
      _localIps
        ..clear()
        ..addAll(next.toList()..sort());
      notifyListeners();
    } catch (e) {
      _lastError = '读取本机地址失败: $e';
      notifyListeners();
    }
  }

  Future<void> start({int preferredPort = 39527}) async {
    if (_disposed || isRunning || _isStarting) return;

    final epoch = ++_startEpoch;
    _isStarting = true;
    _lastError = null;
    notifyListeners();

    try {
      HttpServer server;
      try {
        server = await _bindServer(
          InternetAddress.anyIPv4,
          preferredPort,
          shared: true,
        );
      } on SocketException {
        if (_disposed || epoch != _startEpoch) {
          return;
        }
        server = await _bindServer(
          InternetAddress.anyIPv4,
          0,
          shared: true,
        );
      }

      if (_disposed || epoch != _startEpoch) {
        await server.close(force: true);
        return;
      }

      _server = server;
      server.listen(
        (request) => unawaited(_router.handleRequest(request)),
        onError: (Object e, StackTrace st) {
          if (_disposed || !identical(_server, server)) return;
          _lastError = '接收服务异常: $e';
          notifyListeners();
        },
        onDone: () {
          if (!identical(_server, server)) return;
          _server = null;
          if (!_disposed) {
            notifyListeners();
          }
        },
      );

      await refreshLocalIps();
      if (_disposed || epoch != _startEpoch) {
        if (identical(_server, server)) {
          _server = null;
        }
        await server.close(force: true);
        return;
      }
    } catch (e) {
      if (!_disposed && epoch == _startEpoch) {
        _lastError = '启动接收服务失败: $e';
      }
    } finally {
      if (epoch == _startEpoch) {
        _isStarting = false;
      }
      notifyListeners();
    }
  }

  Future<void> stop() async {
    _startEpoch++;
    _isStarting = false;
    final server = _server;
    _server = null;
    if (server != null) {
      await server.close(force: true);
    }
    for (var i = 0; i < _incomingRequests.length; i++) {
      final req = _incomingRequests[i];
      if (req.status == LanIncomingTransferRequestStatus.pending ||
          req.status == LanIncomingTransferRequestStatus.approved ||
          req.status == LanIncomingTransferRequestStatus.uploading) {
        _incomingRequests[i] = req.copyWith(
          status: LanIncomingTransferRequestStatus.rejected,
          message: '接收方已关闭接收模式',
        );
      }
    }
    final removedTasks = <LanReceivedPackageTask>[];
    _tasks.removeWhere((task) {
      final shouldRemove = task.status == LanReceiveTaskStatus.receiving ||
          task.status == LanReceiveTaskStatus.failed;
      if (shouldRemove) {
        removedTasks.add(task);
      }
      return shouldRemove;
    });
    for (final task in removedTasks) {
      final path = task.filePath.trim();
      if (path.isEmpty) continue;
      try {
        final file = File(path);
        if (await file.exists()) {
          await file.delete();
        }
      } catch (e) {
        debugPrint('[LanSync] Failed to delete stopped task file: $e');
      }
    }
    notifyListeners();
  }

  bool _hasValidPairCode(String code) {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (_activePairCode == null || _activePairCodeExpireAtMs == null) {
      return false;
    }
    if (now > _activePairCodeExpireAtMs!) {
      clearPairCode();
      return false;
    }
    return _activePairCode == code.trim();
  }

  LanIncomingTransferRequest? _findIncomingRequest(String id) {
    for (final request in _incomingRequests) {
      if (request.id == id) return request;
    }
    return null;
  }

  void _updateTask(
    String taskId, {
    LanReceiveTaskStatus? status,
    String? message,
    bool clearMessage = false,
    int? sizeBytes,
    int? bytesReceived,
  }) {
    final index = _tasks.indexWhere((e) => e.id == taskId);
    if (index < 0) return;
    _tasks[index] = _tasks[index].copyWith(
      status: status,
      message: message,
      clearMessage: clearMessage,
      sizeBytes: sizeBytes,
      bytesReceived: bytesReceived,
    );
    notifyListeners();
  }

  Future<void> approveIncomingRequest(String requestId) async {
    if (!isRunning || _disposed) return;
    final current = _findIncomingRequest(requestId);
    if (current == null ||
        current.status != LanIncomingTransferRequestStatus.pending) {
      return;
    }
    await markIncomingRequestStatus(
      requestId,
      LanIncomingTransferRequestStatus.approved,
      clearMessage: true,
    );
  }

  Future<void> rejectIncomingRequest(
    String requestId, {
    String? message,
  }) async {
    if (!isRunning || _disposed) return;
    final current = _findIncomingRequest(requestId);
    if (current == null) return;
    final canReject =
        current.status == LanIncomingTransferRequestStatus.pending ||
            current.status == LanIncomingTransferRequestStatus.approved ||
            current.status == LanIncomingTransferRequestStatus.uploading;
    if (!canReject) return;
    await markIncomingRequestStatus(
      requestId,
      LanIncomingTransferRequestStatus.rejected,
      message: message ?? '接收方已拒绝',
    );
  }

  Future<void> markTaskStatus(
    String taskId,
    LanReceiveTaskStatus status, {
    String? message,
    bool clearMessage = false,
  }) async {
    _updateTask(
      taskId,
      status: status,
      message: message,
      clearMessage: clearMessage,
    );
  }

  Future<void> markIncomingRequestStatus(
    String requestId,
    LanIncomingTransferRequestStatus status, {
    String? message,
    Map<String, dynamic>? importSummary,
    bool clearMessage = false,
    bool clearImportSummary = false,
  }) async {
    final index = _incomingRequests.indexWhere((e) => e.id == requestId);
    if (index < 0) return;
    _incomingRequests[index] = _incomingRequests[index].copyWith(
      status: status,
      message: message,
      clearMessage: clearMessage,
      importSummary: importSummary,
      clearImportSummary: clearImportSummary,
    );
    notifyListeners();
  }

  Future<void> removeTask(String taskId, {bool deleteFile = true}) async {
    final index = _tasks.indexWhere((e) => e.id == taskId);
    if (index < 0) return;
    final task = _tasks.removeAt(index);
    if (deleteFile) {
      final path = task.filePath.trim();
      if (path.isNotEmpty) {
        try {
          final file = File(path);
          if (await file.exists()) {
            await file.delete();
          }
        } catch (e) {
          debugPrint('[LanSync] Failed to delete task file: $e');
        }
      }
    }
    notifyListeners();
  }

  Future<void> clearImportedTasks() async {
    final imported = _tasks
        .where((e) => e.status == LanReceiveTaskStatus.imported)
        .map((e) => e.id)
        .toList(growable: false);
    for (final id in imported) {
      await removeTask(id);
    }
  }

  @override
  void notifyListeners() {
    if (_disposed) return;
    super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _startEpoch++;
    _isStarting = false;
    final server = _server;
    _server = null;
    if (server != null) {
      unawaited(server.close(force: true));
    }
    for (final task in _tasks) {
      if (task.status == LanReceiveTaskStatus.imported ||
          task.status == LanReceiveTaskStatus.importing) {
        continue;
      }
      final path = task.filePath.trim();
      if (path.isEmpty) continue;
      try {
        final file = File(path);
        if (file.existsSync()) {
          file.deleteSync();
        }
      } catch (_) {}
    }
    super.dispose();
  }
}

class _ControllerRouterDelegate implements LanReceiveRouterDelegate {
  final LanSyncReceiveController _controller;

  const _ControllerRouterDelegate(this._controller);

  @override
  bool get isDisposed => _controller._disposed;

  @override
  bool get isRunning => _controller.isRunning;

  @override
  Isar get isar => _controller.isar;

  @override
  int? get port => _controller.port;

  @override
  String get localNodeId => _controller.localNodeId;

  @override
  String get localDeviceName => _controller.localDeviceName;

  @override
  bool get requireAuthForUpload => _controller.requireAuthForUpload;

  @override
  Map<String, String> get trustedPeerSecrets => _controller._trustedPeerSecrets;

  @override
  bool verifyPairCode(String code) => _controller._hasValidPairCode(code);

  @override
  void clearPairCode() => _controller.clearPairCode();

  @override
  void saveTrustedPeerSecret(String peerId, String secret) {
    _controller._trustedPeerSecrets[peerId] = secret;
    _controller.notifyListeners();
  }

  @override
  LanIncomingTransferRequest? findIncomingRequest(String id) =>
      _controller._findIncomingRequest(id);

  static const int _maxRetainedItems = 100;

  static bool _isTerminalIncomingStatus(LanIncomingTransferRequestStatus status) {
    return status == LanIncomingTransferRequestStatus.rejected ||
        status == LanIncomingTransferRequestStatus.imported ||
        status == LanIncomingTransferRequestStatus.importFailed ||
        status == LanIncomingTransferRequestStatus.importCancelled ||
        status == LanIncomingTransferRequestStatus.expired;
  }

  static bool _isTerminalTaskStatus(LanReceiveTaskStatus status) {
    return status == LanReceiveTaskStatus.imported ||
        status == LanReceiveTaskStatus.failed;
  }

  @override
  void prependIncomingRequest(LanIncomingTransferRequest incoming) {
    _controller._incomingRequests.insert(0, incoming);
    while (_controller._incomingRequests.length > _maxRetainedItems) {
      final terminalIdx = _controller._incomingRequests
          .lastIndexWhere((req) => _isTerminalIncomingStatus(req.status));
      if (terminalIdx >= 0) {
        _controller._incomingRequests.removeAt(terminalIdx);
      } else {
        _controller._incomingRequests.removeLast();
      }
    }
    _controller.notifyListeners();
  }

  @override
  void updateIncomingRequest(
    String requestId,
    LanIncomingTransferRequestStatus status, {
    String? message,
    bool clearMessage = false,
    bool clearImportSummary = false,
  }) {
    unawaited(_controller.markIncomingRequestStatus(
      requestId,
      status,
      message: message,
      clearMessage: clearMessage,
      clearImportSummary: clearImportSummary,
    ));
  }

  @override
  void prependTask(LanReceivedPackageTask task) {
    _controller._tasks.insert(0, task);
    while (_controller._tasks.length > _maxRetainedItems) {
      final terminalIdx = _controller._tasks
          .lastIndexWhere((item) => _isTerminalTaskStatus(item.status));
      if (terminalIdx < 0) break;
      _controller._tasks.removeAt(terminalIdx);
    }
    _controller.notifyListeners();
  }

  @override
  void updateTask(
    String taskId, {
    LanReceiveTaskStatus? status,
    String? message,
    bool clearMessage = false,
    int? sizeBytes,
    int? bytesReceived,
  }) {
    _controller._updateTask(
      taskId,
      status: status,
      message: message,
      clearMessage: clearMessage,
      sizeBytes: sizeBytes,
      bytesReceived: bytesReceived,
    );
  }

  @override
  void reportRequestError(String message) {
    _controller._lastError = message;
    _controller.notifyListeners();
  }
}
