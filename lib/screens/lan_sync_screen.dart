import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:isar_community/isar.dart';

import '../models.dart';
import '../providers.dart';
import '../services/data/package_sync_helpers.dart';
import '../services/data_service.dart';
import '../services/favorite_folder_service.dart';
import '../services/lan_sync/lan_sync_discovery_service.dart';
import '../services/lan_sync/lan_sync_local_store.dart';
import '../services/lan_sync/lan_sync_receive_controller.dart';
import '../services/lan_sync/lan_sync_transfer_client.dart';
import '../services/map_management_service.dart';
import 'import_preview_screen.dart';
import 'lan_sync/lan_sync_conflict_dialogs.dart';
import 'lan_sync/lan_sync_grenade_picker_screen.dart';
import 'lan_sync/lan_sync_receive_sections.dart';
import 'lan_sync/lan_sync_send_sections.dart';
import 'lan_sync/lan_sync_shared.dart';

typedef _IncrementalSyncPayload = ({
  List<Map<String, dynamic>> grenadePayloads,
  List<Map<String, dynamic>> tagPayloads,
  List<Map<String, dynamic>> areaPayloads,
  List<Map<String, dynamic>> mapPayloads,
  List<Map<String, dynamic>> favoriteFolderPayloads,
  List<Map<String, dynamic>> impactGroupPayloads,
  Set<String> filesToZip,
  Map<String, String> archiveNameBySourcePath,
  List<PackageGrenadeTombstoneData> grenadeTombstones,
  List<PackageEntityTombstoneData> entityTombstones,
});

typedef _MapLayerMetaSnapshot = ({
  String name,
  int sortOrder,
  String assetDigest,
});

String? _readSafeTrimmedString(Object? raw) {
  if (raw == null) return '';
  if (raw is String) return raw.trim();
  return null;
}

int? _readSafeLayerSortOrder(Object? raw) {
  if (raw == null) return 0;
  if (raw is int) return raw;
  if (raw is num && raw.isFinite) return raw.toInt();
  return null;
}

Map<String, dynamic>? _toSafeStringKeyMap(Object? raw) {
  if (raw is! Map) return null;
  final result = <String, dynamic>{};
  for (final entry in raw.entries) {
    final key = entry.key;
    if (key is! String) return null;
    result[key] = entry.value;
  }
  return result;
}

_MapLayerMetaSnapshot? _parseMapLayerMeta(Object? raw) {
  final layerMap = _toSafeStringKeyMap(raw);
  if (layerMap == null) return null;
  final rawName = layerMap['name'];
  if (rawName is! String) return null;
  final name = rawName.trim();
  if (name.isEmpty) return null;
  final sortOrder = _readSafeLayerSortOrder(layerMap['sortOrder']);
  final assetDigest = _readSafeTrimmedString(layerMap['assetDigest']);
  if (sortOrder == null || assetDigest == null) return null;
  return (name: name, sortOrder: sortOrder, assetDigest: assetDigest);
}

bool _shouldSendIncrementalItemImpl(
  LanSyncManifestItem local,
  LanSyncRemoteManifestItem? remote,
) {
  if (remote == null) return true;
  if (local.digest == remote.digest) return false;
  return local.updatedAtMs >= remote.updatedAtMs;
}

bool _shouldSendIncrementalMapImpl(
  LanSyncManifestItem local,
  LanSyncRemoteManifestItem? remote,
) {
  if (remote == null) return true;
  if (local.digest == remote.digest) return false;
  final localMeta = local.meta;
  final remoteMeta = remote.meta;
  if (localMeta == null || remoteMeta == null) {
    return _shouldSendIncrementalItemImpl(local, remote);
  }
  final localBg = _readSafeTrimmedString(localMeta['backgroundDigest']);
  final remoteBg = _readSafeTrimmedString(remoteMeta['backgroundDigest']);
  if (localBg == null || remoteBg == null || localBg != remoteBg) {
    return true;
  }
  final localIcon = _readSafeTrimmedString(localMeta['iconDigest']);
  final remoteIcon = _readSafeTrimmedString(remoteMeta['iconDigest']);
  if (localIcon == null || remoteIcon == null || localIcon != remoteIcon) {
    return true;
  }

  final rawRemoteLayers = remoteMeta['layers'];
  if (rawRemoteLayers is! List) return true;
  final remoteLayerByName = <String, _MapLayerMetaSnapshot>{};
  final remoteLayerByLowerName = <String, _MapLayerMetaSnapshot>{};
  for (final raw in rawRemoteLayers) {
    final layer = _parseMapLayerMeta(raw);
    if (layer == null) return true;
    remoteLayerByName[layer.name] = layer;
    remoteLayerByLowerName[layer.name.toLowerCase()] = layer;
  }

  final rawLocalLayers = localMeta['layers'];
  if (rawLocalLayers == null) return false;
  if (rawLocalLayers is! List) return true;
  for (final raw in rawLocalLayers) {
    final localLayer = _parseMapLayerMeta(raw);
    if (localLayer == null) return true;
    final remoteLayer = remoteLayerByName[localLayer.name] ??
        remoteLayerByLowerName[localLayer.name.toLowerCase()];
    if (remoteLayer == null) return true;
    if (localLayer.sortOrder != remoteLayer.sortOrder) return true;
    if (localLayer.assetDigest != remoteLayer.assetDigest) return true;
  }
  return false;
}

/// 局域网点位同步与设备互传主页面
class LanSyncScreen extends ConsumerStatefulWidget {
  @visibleForTesting
  final Duration? incomingRequestTimeout;
  @visibleForTesting
  final Future<List<NetworkInterface>> Function()? interfaceLister;

  @visibleForTesting
  static bool shouldSendIncrementalMapForTest(
    LanSyncManifestItem local,
    LanSyncRemoteManifestItem? remote,
  ) =>
      _shouldSendIncrementalMapImpl(local, remote);

  const LanSyncScreen({
    super.key,
    this.incomingRequestTimeout,
    this.interfaceLister,
  });

  @override
  ConsumerState<LanSyncScreen> createState() => _LanSyncScreenState();
}

class _LanSyncScreenState extends ConsumerState<LanSyncScreen> {
  late final LanSyncReceiveController _receiveController;
  late final LanSyncDiscoveryService _discoveryService;
  late final LanSyncLocalStore _localStore;
  late final TextEditingController _targetHostController;
  late final TextEditingController _targetPortController;
  bool _isLoadingLocal = true;
  bool _isScanningDevices = false;
  bool _isSendingAll = false;
  bool _isWaitingForApproval = false;
  double? _sendProgress;
  String _sendProgressLabel = '';
  LanSyncMode _sendMode = LanSyncMode.full;
  LanSendScope _sendScope = LanSendScope.all;
  GameMap? _selectedMapForSend;
  List<Grenade> _selectedGrenadesForSend = const [];
  List<LanDiscoveryDevice> _discoveredDevices = const [];
  static const Duration _defaultIncomingRequestTimeout = Duration(minutes: 2);
  Duration get _incomingRequestTimeout =>
      widget.incomingRequestTimeout ?? _defaultIncomingRequestTimeout;
  final Set<String> _seenReceivedTaskIds = <String>{};
  final Set<String> _handledIncomingRequestDialogs = <String>{};
  final Set<String> _expiringIncomingRequestIds = <String>{};
  final Set<String> _handledImportTaskIds = <String>{};
  Timer? _incomingExpireTimer;
  bool _isShowingApprovalDialog = false;
  String? _activeApprovalDialogRequestId;
  DialogRoute<bool>? _activeApprovalDialogRoute;
  NavigatorState? _activeApprovalDialogNavigator;
  LanSyncCancelToken? _activeUploadCancelToken;
  void Function()? _activeDiscoveryAbort;
  String? _activeImportTransferRequestId;
  bool _isAutoOpeningImportPreview = false;
  bool _isOpeningSendDialogOrRoute = false;
  bool _isLoadingSyncDebug = false;
  bool _silentImportEnabled = false;
  bool _disposed = false;

  @override
  void initState() {
    super.initState();
    _receiveController = LanSyncReceiveController(
      isar: ref.read(isarProvider),
      interfaceLister: widget.interfaceLister,
    );
    _receiveController.setLocalDeviceName(_buildEphemeralDeviceName());
    _receiveController.addListener(_onReceiveControllerChanged);
    _discoveryService = LanSyncDiscoveryService();
    _localStore = LanSyncLocalStore();
    _targetHostController = TextEditingController();
    _targetPortController = TextEditingController(text: '39527');
    unawaited(_receiveController.refreshLocalIps());
    unawaited(_loadLocalState());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(_scanDevices());
    });
  }

  @override
  void dispose() {
    _disposed = true;
    _activeDiscoveryAbort?.call();
    _activeDiscoveryAbort = null;
    _activeUploadCancelToken?.cancel();
    _activeUploadCancelToken = null;
    final activeApprovalId = _activeApprovalDialogRequestId;
    _dismissActiveApprovalDialog(useRemoveRouteOnly: true);
    if (activeApprovalId != null && activeApprovalId.isNotEmpty) {
      unawaited(
        _receiveController.rejectIncomingRequest(
          activeApprovalId,
          message: '接收方已退出同步页面',
        ),
      );
    }
    final activeImportReqId = _activeImportTransferRequestId;
    _activeImportTransferRequestId = null;
    if (activeImportReqId != null && activeImportReqId.isNotEmpty) {
      unawaited(
        _receiveController.markIncomingRequestStatus(
          activeImportReqId,
          LanIncomingTransferRequestStatus.importCancelled,
          message: '接收方已退出同步页面',
        ),
      );
    }
    _incomingExpireTimer?.cancel();
    _incomingExpireTimer = null;
    _receiveController.removeListener(_onReceiveControllerChanged);
    _targetHostController.dispose();
    _targetPortController.dispose();
    _receiveController.dispose();
    super.dispose();
  }

  void _expireTimedOutIncomingRequests() {
    _incomingExpireTimer?.cancel();
    _incomingExpireTimer = null;
    if (_disposed) return;

    final now = DateTime.now();
    Duration? nextCheckDelay;
    for (final req in _receiveController.incomingRequests) {
      final isPending = req.status == LanIncomingTransferRequestStatus.pending;
      final isApproved = req.status == LanIncomingTransferRequestStatus.approved;
      if (!isPending && !isApproved) {
        _expiringIncomingRequestIds.remove(req.id);
        continue;
      }
      final elapsed = now.difference(req.requestedAt);
      if (elapsed >= _incomingRequestTimeout) {
        if (_expiringIncomingRequestIds.add(req.id)) {
          unawaited(
            _receiveController.markIncomingRequestStatus(
              req.id,
              LanIncomingTransferRequestStatus.expired,
              message: isApproved ? '已同意但超时未开始上传' : '请求已超时未处理',
            ),
          );
        }
      } else {
        final remaining = _incomingRequestTimeout - elapsed;
        if (nextCheckDelay == null || remaining < nextCheckDelay) {
          nextCheckDelay = remaining;
        }
      }
    }

    if (nextCheckDelay != null && mounted && !_disposed) {
      _incomingExpireTimer = Timer(
        nextCheckDelay + const Duration(milliseconds: 50),
        _expireTimedOutIncomingRequests,
      );
    }
  }

  void _maybeShowPendingApprovalDialog() {
    if (!mounted || _disposed || _isShowingApprovalDialog) return;
    if (!_receiveController.isRunning) return;
    if (ModalRoute.of(context)?.isCurrent != true ||
        _isAutoOpeningImportPreview) {
      return;
    }

    final now = DateTime.now();
    for (final req in _receiveController.incomingRequests) {
      if (req.status != LanIncomingTransferRequestStatus.pending) continue;
      if (now.difference(req.requestedAt) >= _incomingRequestTimeout) continue;
      if (!_receiveController.isRunning) return;
      if (_handledIncomingRequestDialogs.add(req.id)) {
        unawaited(_showIncomingTransferApprovalDialog(req.id));
        break;
      }
    }
  }

  void _onReceiveControllerChanged() {
    for (final task in _receiveController.tasks) {
      if (task.status == LanReceiveTaskStatus.pending &&
          _seenReceivedTaskIds.add(task.id)) {
        unawaited(
          _appendHistory(
            category: 'receive',
            title: '收到同步包',
            detail:
                '${task.fileName} · ${formatLanBytes(task.sizeBytes)}${task.remoteAddress == null ? '' : ' · ${task.remoteAddress}'}',
            success: true,
          ),
        );
      }
    }
    _expireTimedOutIncomingRequests();
    _dismissActiveApprovalDialogIfStale();
    if (!mounted || _disposed) return;
    setState(() {});
    _maybeShowPendingApprovalDialog();
    _maybeOpenImportPreviewDirectly();
  }

  void _dismissActiveApprovalDialogIfStale() {
    final route = _activeApprovalDialogRoute;
    final requestId = _activeApprovalDialogRequestId;
    if (route == null || requestId == null) return;
    LanIncomingTransferRequest? currentReq;
    for (final item in _receiveController.incomingRequests) {
      if (item.id == requestId) {
        currentReq = item;
        break;
      }
    }
    if (!_receiveController.isRunning ||
        currentReq == null ||
        currentReq.status != LanIncomingTransferRequestStatus.pending) {
      _dismissActiveApprovalDialog();
    }
  }

  void _dismissActiveApprovalDialog({bool useRemoveRouteOnly = false}) {
    final route = _activeApprovalDialogRoute;
    final navigator = _activeApprovalDialogNavigator;
    _activeApprovalDialogRoute = null;
    _activeApprovalDialogNavigator = null;
    _activeApprovalDialogRequestId = null;
    _isShowingApprovalDialog = false;
    if (route == null ||
        navigator == null ||
        !navigator.mounted ||
        !route.isActive) {
      return;
    }
    if (useRemoveRouteOnly) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (navigator.mounted && route.isActive) {
          navigator.removeRoute(route);
        }
      });
      return;
    }
    if (route.isCurrent) {
      navigator.pop();
    } else {
      navigator.removeRoute(route);
    }
  }

  void _maybeOpenImportPreviewDirectly() {
    if (!mounted || _disposed || _isAutoOpeningImportPreview) return;
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return;

    LanReceivedPackageTask? task;
    for (final item in _receiveController.tasks) {
      if (item.status != LanReceiveTaskStatus.pending) continue;
      if (_handledImportTaskIds.contains(item.id)) continue;
      task = item;
      break;
    }
    if (task == null) return;

    final candidateTask = task;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _disposed || _isAutoOpeningImportPreview) return;
      final currentRoute = ModalRoute.of(context);
      if (currentRoute != null && !currentRoute.isCurrent) return;
      if (_handledImportTaskIds.contains(candidateTask.id)) return;
      final stillPending = _receiveController.tasks.any(
        (item) =>
            item.id == candidateTask.id &&
            item.status == LanReceiveTaskStatus.pending,
      );
      if (!stillPending) return;

      _handledImportTaskIds.add(candidateTask.id);
      _isAutoOpeningImportPreview = true;
      unawaited(() async {
        try {
          if (_silentImportEnabled) {
            await _importTaskSilently(candidateTask);
          } else {
            await _openImportPreview(candidateTask);
          }
        } finally {
          _isAutoOpeningImportPreview = false;
          if (mounted && !_disposed) {
            _maybeShowPendingApprovalDialog();
            _maybeOpenImportPreviewDirectly();
          }
        }
      }());
    });
  }

  Future<void> _showIncomingTransferApprovalDialog(String requestId) async {
    if (!mounted ||
        _disposed ||
        _isShowingApprovalDialog ||
        !_receiveController.isRunning) {
      return;
    }
    final req = _receiveController.incomingRequests
        .where((e) => e.id == requestId)
        .cast<LanIncomingTransferRequest?>()
        .firstWhere((e) => e != null, orElse: () => null);
    if (req == null ||
        req.status != LanIncomingTransferRequestStatus.pending ||
        !_receiveController.isRunning) {
      return;
    }

    final navigator = Navigator.of(context, rootNavigator: true);
    final route = DialogRoute<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => buildLanIncomingTransferApprovalDialog(ctx, req),
    );
    _isShowingApprovalDialog = true;
    _activeApprovalDialogRequestId = requestId;
    _activeApprovalDialogRoute = route;
    _activeApprovalDialogNavigator = navigator;
    try {
      final accepted = await navigator.push<bool>(route);
      if (identical(_activeApprovalDialogRoute, route)) {
        _activeApprovalDialogRoute = null;
        _activeApprovalDialogNavigator = null;
        _activeApprovalDialogRequestId = null;
      }
      final latest = _receiveController.incomingRequests
          .where((e) => e.id == requestId)
          .cast<LanIncomingTransferRequest?>()
          .firstWhere((e) => e != null, orElse: () => null);
      if (latest == null ||
          latest.status != LanIncomingTransferRequestStatus.pending) {
        if (mounted && !_disposed && accepted == true) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('该传输请求已超时或已处理')),
          );
        }
        return;
      }

      if (!mounted || _disposed) {
        await _receiveController.rejectIncomingRequest(
          requestId,
          message: '接收方已退出同步页面',
        );
        return;
      }

      if (accepted == true) {
        await _receiveController.approveIncomingRequest(requestId);
        await _appendHistory(
          category: 'system',
          title: '同意传输请求',
          detail: '${req.fileName} · ${formatLanBytes(req.sizeBytes)}',
          success: true,
        );
      } else {
        await _receiveController.rejectIncomingRequest(
          requestId,
          message: '接收方拒绝',
        );
        await _appendHistory(
          category: 'system',
          title: '拒绝传输请求',
          detail: req.fileName,
          success: true,
        );
      }
    } finally {
      if (identical(_activeApprovalDialogRoute, route)) {
        _activeApprovalDialogRoute = null;
        _activeApprovalDialogNavigator = null;
        _activeApprovalDialogRequestId = null;
        _isShowingApprovalDialog = false;
      } else if (_activeApprovalDialogRoute == null) {
        _isShowingApprovalDialog = false;
      }
      if (mounted && !_disposed) {
        _maybeShowPendingApprovalDialog();
        _maybeOpenImportPreviewDirectly();
      }
    }
  }

  Future<void> _loadLocalState() async {
    await _localStore.cleanupLegacySyncState();
    final nodeId = await _localStore.loadOrCreateStableNodeId();
    final silentImportEnabled =
        await _localStore.loadReceiveSilentImportEnabled();
    _receiveController.setLocalNodeId(nodeId);
    await _refreshSyncDebugInfo();
    if (!mounted) return;
    setState(() {
      _silentImportEnabled = silentImportEnabled;
      _isLoadingLocal = false;
    });
  }

  Future<void> _refreshSyncDebugInfo() async {
    if (_isLoadingSyncDebug) return;
    _isLoadingSyncDebug = true;
    try {
      await _localStore.cleanupSyncTombstones();
      await _localStore.loadTombstoneStats();
      if (!mounted) return;
      setState(() {});
    } finally {
      _isLoadingSyncDebug = false;
    }
  }

  Future<void> _appendHistory({
    required String category,
    required String title,
    required String detail,
    required bool success,
  }) async {
    final entry = LanSyncHistoryEntry(
      id: DateTime.now().microsecondsSinceEpoch.toString(),
      category: category,
      title: title,
      detail: detail,
      success: success,
      createdAt: DateTime.now(),
    );
    await _localStore.appendHistory(entry);
  }

  Future<void> _setSilentImportEnabled(bool enabled) async {
    if (_silentImportEnabled == enabled) return;
    setState(() {
      _silentImportEnabled = enabled;
    });
    await _localStore.saveReceiveSilentImportEnabled(enabled);
    await _appendHistory(
      category: 'system',
      title: enabled ? '已开启静默导入' : '已关闭静默导入',
      detail: enabled ? '接收后自动后台导入' : '接收后打开导入预览',
      success: true,
    );
    if (enabled) {
      _maybeOpenImportPreviewDirectly();
    }
  }

  Future<void> _scanDevices() async {
    await _scanDevicesBySubnet();
  }

  Future<void> _scanDevicesBySubnet() async {
    if (_isScanningDevices || _disposed) return;
    var scanAborted = false;
    void Function()? abortScanClient;
    _activeDiscoveryAbort = () {
      scanAborted = true;
      abortScanClient?.call();
    };
    setState(() => _isScanningDevices = true);
    try {
      await _receiveController.refreshLocalIps();
      if (!mounted || _disposed || scanAborted) return;
      final localIps = _receiveController.localIps;
      if (localIps.isEmpty) {
        if (_discoveredDevices.isNotEmpty) {
          setState(() {
            _discoveredDevices = const [];
          });
        }
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('未获取到本机局域网 IP，无法进行网段探测'),
            duration: Duration(seconds: 1),
          ),
        );
        return;
      }

      final results = (await _discoveryService.scan(
        localIps: localIps,
        port: 39527,
        isCancelled: () => scanAborted || _disposed || !mounted,
        onRegisterAbort: (abort) {
          abortScanClient = abort;
          if (scanAborted || _disposed) abort();
        },
      ))
          .where(
            (d) => !_isSelfDiscoveredDevice(
              host: d.host,
              deviceId: d.deviceId,
              localIps: localIps,
            ),
          )
          .toList(growable: false);
      if (!mounted || _disposed || scanAborted) return;
      setState(() {
        _discoveredDevices = results;
      });
      await _appendHistory(
        category: 'system',
        title: '网段探测完成',
        detail: '发现 ${results.length} 台设备（默认端口 39527）',
        success: true,
      );
      if (!mounted || _disposed || scanAborted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('发现 ${results.length} 台设备'),
          duration: Duration(seconds: 1),
        ),
      );
    } catch (e) {
      if (_disposed || scanAborted) return;
      await _appendHistory(
        category: 'system',
        title: '网段探测失败',
        detail: '$e',
        success: false,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('网段探测失败: $e'),
          backgroundColor: Colors.red,
          duration: Duration(seconds: 1),
        ),
      );
    } finally {
      _activeDiscoveryAbort = null;
      if (mounted) {
        setState(() => _isScanningDevices = false);
      }
    }
  }

  bool _isSelfDiscoveredDevice({
    required String host,
    required String deviceId,
    required List<String> localIps,
  }) {
    final localId = _receiveController.localDeviceId.trim();
    if (localId.isNotEmpty && deviceId.trim() == localId) {
      return true;
    }
    final trimmedHost = host.trim();
    return trimmedHost.isNotEmpty && localIps.contains(trimmedHost);
  }

  String _buildEphemeralDeviceName() {
    const adjectives = <String>[
      '敏捷',
      '冷静',
      '清晨',
      '明亮',
      '安静',
      '迅捷',
      '稳健',
      '轻盈',
      '灵巧',
      '坚实',
    ];
    const nouns = <String>[
      '海豚',
      '狐狸',
      '猎鹰',
      '熊猫',
      '北极星',
      '山猫',
      '燕子',
      '鲸鱼',
      '松鼠',
      '猫头鹰',
    ];
    final rnd = math.Random();
    final suffix = 100 + rnd.nextInt(900);
    return '${adjectives[rnd.nextInt(adjectives.length)]}'
        '${nouns[rnd.nextInt(nouns.length)]}-$suffix';
  }

  int? get _parsedTargetPort => int.tryParse(_targetPortController.text.trim());

  Future<void> _sendToHostPort(String host, int port) async {
    if (!mounted || _disposed) return;
    _targetHostController.text = host;
    _targetPortController.text = port.toString();
    if (mounted) setState(() {});
    await _sendAllToTarget();
  }

  void _resumePendingReceiveFlowsIfCurrent() {
    if (!mounted || _disposed) return;
    _maybeShowPendingApprovalDialog();
    _maybeOpenImportPreviewDirectly();
  }

  Future<void> _showSendModeHelpDialog() async {
    if (!mounted ||
        _isOpeningSendDialogOrRoute ||
        !(ModalRoute.of(context)?.isCurrent ?? true)) {
      return;
    }
    try {
      _isOpeningSendDialogOrRoute = true;
      await showLanSendModeHelpDialog(context);
    } finally {
      _isOpeningSendDialogOrRoute = false;
      _resumePendingReceiveFlowsIfCurrent();
    }
  }

  Future<void> _showManualSendDialog() async {
    if (!mounted ||
        _isOpeningSendDialogOrRoute ||
        !(ModalRoute.of(context)?.isCurrent ?? true)) {
      return;
    }
    try {
      (String, int)? result;
      try {
        _isOpeningSendDialogOrRoute = true;
        result = await showLanManualSendDialog(
          context,
          initialHost: _targetHostController.text,
          initialPort: _targetPortController.text,
        );
      } finally {
        _isOpeningSendDialogOrRoute = false;
      }
      if (!mounted || _disposed || result == null) return;
      await _sendToHostPort(result.$1, result.$2);
    } finally {
      _resumePendingReceiveFlowsIfCurrent();
    }
  }

  Future<void> _pickMapForSend() async {
    if (!mounted ||
        _isOpeningSendDialogOrRoute ||
        !(ModalRoute.of(context)?.isCurrent ?? true)) {
      return;
    }
    final isar = ref.read(isarProvider);
    if (!isar.isOpen) return;
    try {
      _isOpeningSendDialogOrRoute = true;
      await MapManagementService.flushRegisteredPendingDeletes(isar);
      if (!mounted ||
          _disposed ||
          !isar.isOpen ||
          !(ModalRoute.of(context)?.isCurrent ?? true)) {
        return;
      }
      final maps = isar.gameMaps.where().findAllSync();
      if (maps.isEmpty) {
        if (!mounted) return;
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('当前没有地图数据')));
        return;
      }
      final selected = await showLanMapPickerDialog(context, maps);
      if (selected == null || !mounted || !isar.isOpen) return;
      setState(() {
        _selectedMapForSend = selected;
        _sendScope = LanSendScope.map;
      });
    } finally {
      _isOpeningSendDialogOrRoute = false;
      _resumePendingReceiveFlowsIfCurrent();
    }
  }

  void _refreshSelectedSendTargets([Isar? isarOverride]) {
    if (!mounted) return;
    final Isar isar = isarOverride ?? ref.read(isarProvider);
    if (!isar.isOpen) return;
    final prevMap = _selectedMapForSend;
    final liveMap = prevMap == null ? null : isar.gameMaps.getSync(prevMap.id);
    final mapChanged = !identical(liveMap, prevMap);

    final prevGrenades = _selectedGrenadesForSend;
    final liveGrenades = prevGrenades.isEmpty
        ? const <Grenade>[]
        : isar.grenades
            .getAllSync(prevGrenades.map((g) => g.id).toList(growable: false))
            .whereType<Grenade>()
            .toList(growable: false);
    var grenadesChanged = liveGrenades.length != prevGrenades.length;
    if (!grenadesChanged) {
      for (var i = 0; i < liveGrenades.length; i++) {
        if (!identical(liveGrenades[i], prevGrenades[i])) {
          grenadesChanged = true;
          break;
        }
      }
    }

    if (!mapChanged && !grenadesChanged) return;
    setState(() {
      _selectedMapForSend = liveMap;
      _selectedGrenadesForSend = liveGrenades;
    });
  }

  Future<void> _pickGrenadesForSend() async {
    if (!mounted ||
        _isOpeningSendDialogOrRoute ||
        !(ModalRoute.of(context)?.isCurrent ?? true)) {
      return;
    }
    final isar = ref.read(isarProvider);
    if (!isar.isOpen) return;
    try {
      _isOpeningSendDialogOrRoute = true;
      await MapManagementService.flushRegisteredPendingDeletes(isar);
      if (!mounted ||
          _disposed ||
          !isar.isOpen ||
          !(ModalRoute.of(context)?.isCurrent ?? true)) {
        return;
      }
      final allGrenades = isar.grenades.where().findAllSync()
        ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      if (allGrenades.isEmpty) {
        _refreshSelectedSendTargets(isar);
        if (!mounted) return;
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('当前没有道具数据')));
        return;
      }

      final result = await Navigator.of(context).push<List<int>>(
        MaterialPageRoute(
          builder: (_) => LanSyncGrenadePickerScreen(
            grenades: allGrenades,
            initialSelectedIds:
                _selectedGrenadesForSend.map((e) => e.id).toSet(),
          ),
        ),
      );

      if (!mounted || !isar.isOpen) return;
      if (result == null) {
        _refreshSelectedSendTargets(isar);
        return;
      }
      final selectedIds = result.toSet().toList(growable: false);
      final liveGrenades = selectedIds.isEmpty
          ? const <Grenade>[]
          : isar.grenades
              .getAllSync(selectedIds)
              .whereType<Grenade>()
              .toList(growable: false);
      setState(() {
        _selectedGrenadesForSend = liveGrenades;
        _sendScope = LanSendScope.grenades;
      });
    } finally {
      _isOpeningSendDialogOrRoute = false;
      _resumePendingReceiveFlowsIfCurrent();
    }
  }

  String _formatScopeSummary({
    required LanSendScope sendScope,
    required GameMap? selectedMap,
    required List<Grenade> selectedGrenades,
  }) {
    switch (sendScope) {
      case LanSendScope.all:
        return '全部数据';
      case LanSendScope.map:
        return selectedMap == null ? '按地图（未选择）' : '地图：${selectedMap.name}';
      case LanSendScope.grenades:
        return '按道具（${selectedGrenades.length} 个）';
    }
  }

  String _currentScopeSummary() => _formatScopeSummary(
        sendScope: _sendScope,
        selectedMap: _selectedMapForSend,
        selectedGrenades: _selectedGrenadesForSend,
      );

  Set<String> _resolveScopeMapKeysFor({
    required Isar isar,
    required LanSendScope sendScope,
    required GameMap? selectedMap,
    required List<Grenade> selectedGrenades,
  }) {
    if (!isar.isOpen) return <String>{};
    switch (sendScope) {
      case LanSendScope.all:
        return isar.gameMaps
            .where()
            .findAllSync()
            .map((e) => e.name.trim())
            .where((e) => e.isNotEmpty)
            .toSet();
      case LanSendScope.map:
        final name = selectedMap?.name.trim() ?? '';
        return name.isEmpty ? <String>{} : {name};
      case LanSendScope.grenades:
        final mapKeys = <String>{};
        for (final grenade in selectedGrenades) {
          grenade.layer.loadSync();
          final layer = grenade.layer.value;
          if (layer == null) continue;
          layer.map.loadSync();
          final map = layer.map.value;
          if (map == null) continue;
          final mapName = map.name.trim();
          if (mapName.isNotEmpty) {
            mapKeys.add(mapName);
          }
        }
        return mapKeys;
    }
  }

  String _resolvePeerNodeId(String host, int port) {
    for (final d in _discoveredDevices) {
      if (d.host.trim() == host.trim() && d.port == port) {
        final nodeId = d.nodeId.trim();
        if (nodeId.isNotEmpty) return nodeId;
      }
    }
    return '$host:$port';
  }

  Future<String> _resolveConnectableHost(String host, int port) async {
    final trimmedHost = host.trim();
    if (trimmedHost.isEmpty) {
      throw const SocketException('目标地址为空');
    }
    if (trimmedHost.contains('%')) {
      throw SocketException('暂不支持带作用域的 IPv6 地址：$trimmedHost');
    }
    final parsed = InternetAddress.tryParse(trimmedHost);
    if (parsed != null) {
      if (parsed.type == InternetAddressType.IPv4) {
        return parsed.address;
      }
      throw SocketException('暂不支持 IPv6 地址，请使用 IPv4 地址：$trimmedHost');
    }

    try {
      final resolved = await InternetAddress.lookup(
        trimmedHost,
        type: InternetAddressType.IPv4,
      );
      for (final address in resolved) {
        if (address.type == InternetAddressType.IPv4) {
          return address.address;
        }
      }
    } catch (_) {}

    throw SocketException('无法解析为 IPv4 设备地址：$trimmedHost');
  }

  bool _shouldSendIncrementalItem(
    LanSyncManifestItem local,
    LanSyncRemoteManifestItem? remote,
  ) =>
      _shouldSendIncrementalItemImpl(local, remote);

  bool _shouldSendIncrementalMap(
    LanSyncManifestItem local,
    LanSyncRemoteManifestItem? remote,
  ) =>
      _shouldSendIncrementalMapImpl(local, remote);

  String _stripMapPrefix(String key, String normMap) {
    final trimmed = key.trim();
    if (normMap.isEmpty) return trimmed;
    final prefix = '$normMap|';
    if (trimmed.toLowerCase().startsWith(prefix)) {
      return trimmed.substring(prefix.length).trim();
    }
    return trimmed;
  }

  String _extractLocalTagRawKey(
    String manifestKey,
    String normMap,
    Map<String, dynamic> rawData,
  ) {
    final fromPayload = (rawData['tagUuid'] as String? ?? '').trim();
    if (fromPayload.isNotEmpty) return fromPayload;
    return _stripMapPrefix(manifestKey, normMap);
  }

  String _extractRemoteTagRawKey(String manifestKey, String normMap) {
    return _stripMapPrefix(manifestKey, normMap);
  }

  String _extractLocalAreaRawKey(
    String manifestKey,
    String normMap,
    Map<String, dynamic> rawData,
  ) {
    final tagUuid = (rawData['tagUuid'] as String? ?? '').trim();
    final layerName = (rawData['layerName'] as String? ?? '').trim();
    if (tagUuid.isNotEmpty && layerName.isNotEmpty) {
      return buildAreaTombstoneKey(tagUuid: tagUuid, layerName: layerName);
    }
    return _extractRemoteAreaRawKey(manifestKey, normMap);
  }

  String _extractRemoteAreaRawKey(String manifestKey, String normMap) {
    final trimmed = manifestKey.trim();
    if (normMap.isEmpty) return trimmed;
    final prefix = '$normMap|';
    if (trimmed.toLowerCase().startsWith(prefix)) {
      final candidate = trimmed.substring(prefix.length).trim();
      if (candidate.contains('|')) return candidate;
    }
    return trimmed;
  }

  Future<_IncrementalSyncPayload> _prepareIncrementalSyncPayload({
    required DataService dataService,
    required LanSendScope sendScope,
    required String host,
    required int port,
    required Set<String> scopeMapKeys,
    required List<String> scopeMapList,
    required String peerNodeId,
  }) async {
    final manifestResp = await LanSyncTransferClient.fetchRemoteManifest(
      host: host,
      port: port,
      scopeType: switch (sendScope) {
        LanSendScope.map => 'map',
        LanSendScope.grenades => 'grenades',
        LanSendScope.all => 'all',
      },
      scopeMapKeys: scopeMapList,
      senderNodeId: _receiveController.localNodeId,
      receiverNodeId: peerNodeId.contains(':') ? '' : peerNodeId,
      manifestSchemaVersion: 1,
    );
    if (!manifestResp.ok || manifestResp.manifestSchemaVersion != 1) {
      throw StateError(
        '对方版本不支持新的增量协议，请改用全量同步（HTTP ${manifestResp.statusCode}）',
      );
    }

    final localManifest = await dataService.buildLanSyncManifest(
      mapKeys: scopeMapKeys,
    );

    final grenadePayloads = <Map<String, dynamic>>[];
    final tagPayloads = <Map<String, dynamic>>[];
    final areaPayloads = <Map<String, dynamic>>[];
    final mapPayloads = <Map<String, dynamic>>[];
    final favoriteFolderPayloads = <Map<String, dynamic>>[];
    final impactGroupPayloads = <Map<String, dynamic>>[];
    final filesToZip = <String>{};
    final archiveNameBySourcePath = <String, String>{};

    // 使用 (normalizedMapName, rawEntityKey) 消解跨图条件键差异
    final localTagsByCompareKey = <String,
        ({
      String normMap,
      String rawKey,
      LanSyncManifestItem item,
    })>{};
    for (final entry in localManifest.tags.entries) {
      final normMap = normalizeMapNameKey(entry.value.mapName);
      final rawKey =
          _extractLocalTagRawKey(entry.key, normMap, entry.value.rawData);
      if (rawKey.isEmpty) continue;
      final compareKey = normMap.isEmpty ? rawKey : '$normMap|$rawKey';
      localTagsByCompareKey[compareKey] = (
        normMap: normMap,
        rawKey: rawKey,
        item: entry.value,
      );
    }
    final remoteTagsByCompareKey = <String,
        ({
      String normMap,
      String rawKey,
      LanSyncRemoteManifestItem item,
    })>{};
    for (final entry in manifestResp.tags.entries) {
      final normMap = normalizeMapNameKey(entry.value.mapName);
      final rawKey = _extractRemoteTagRawKey(entry.key, normMap);
      if (rawKey.isEmpty) continue;
      final compareKey = normMap.isEmpty ? rawKey : '$normMap|$rawKey';
      remoteTagsByCompareKey[compareKey] = (
        normMap: normMap,
        rawKey: rawKey,
        item: entry.value,
      );
    }

    final localAreasByCompareKey = <String,
        ({
      String normMap,
      String rawKey,
      LanSyncManifestItem item,
    })>{};
    for (final entry in localManifest.areas.entries) {
      final normMap = normalizeMapNameKey(entry.value.mapName);
      final rawKey =
          _extractLocalAreaRawKey(entry.key, normMap, entry.value.rawData);
      if (rawKey.isEmpty) continue;
      final compareKey = normMap.isEmpty ? rawKey : '$normMap|$rawKey';
      localAreasByCompareKey[compareKey] = (
        normMap: normMap,
        rawKey: rawKey,
        item: entry.value,
      );
    }
    final remoteAreasByCompareKey = <String,
        ({
      String normMap,
      String rawKey,
      LanSyncRemoteManifestItem item,
    })>{};
    for (final entry in manifestResp.areas.entries) {
      final normMap = normalizeMapNameKey(entry.value.mapName);
      final rawKey = _extractRemoteAreaRawKey(entry.key, normMap);
      if (rawKey.isEmpty) continue;
      final compareKey = normMap.isEmpty ? rawKey : '$normMap|$rawKey';
      remoteAreasByCompareKey[compareKey] = (
        normMap: normMap,
        rawKey: rawKey,
        item: entry.value,
      );
    }

    final remoteMapsByNormName = <String, LanSyncRemoteManifestItem>{
      for (final entry in manifestResp.maps.entries)
        normalizeMapNameKey(entry.key): entry.value,
    };

    for (final entry in localManifest.grenades.entries) {
      if (!_shouldSendIncrementalItem(
        entry.value,
        manifestResp.grenades[entry.key],
      )) {
        continue;
      }
      grenadePayloads.add(Map<String, dynamic>.from(entry.value.rawData));
      filesToZip.addAll(entry.value.filesToZip);
      archiveNameBySourcePath.addAll(entry.value.archiveNameBySourcePath);
    }
    final sentTagCompareKeys = <String>{};
    for (final entry in localTagsByCompareKey.entries) {
      if (_shouldSendIncrementalItem(
        entry.value.item,
        remoteTagsByCompareKey[entry.key]?.item,
      )) {
        tagPayloads.add(Map<String, dynamic>.from(entry.value.item.rawData));
        sentTagCompareKeys.add(entry.key);
      }
    }
    final sentAreaCompareKeys = <String>{};
    for (final entry in localAreasByCompareKey.entries) {
      if (_shouldSendIncrementalItem(
        entry.value.item,
        remoteAreasByCompareKey[entry.key]?.item,
      )) {
        areaPayloads.add(Map<String, dynamic>.from(entry.value.item.rawData));
        sentAreaCompareKeys.add(entry.key);
      }
    }
    for (final entry in localManifest.maps.entries) {
      final remoteMap = manifestResp.maps[entry.key] ??
          remoteMapsByNormName[normalizeMapNameKey(entry.key)];
      if (!_shouldSendIncrementalMap(entry.value, remoteMap)) {
        continue;
      }
      mapPayloads.add(Map<String, dynamic>.from(entry.value.rawData));
      filesToZip.addAll(entry.value.filesToZip);
      archiveNameBySourcePath.addAll(entry.value.archiveNameBySourcePath);
    }
    final sentFavoriteFolderKeys = <String>{};
    for (final entry in localManifest.favoriteFolders.entries) {
      if (_shouldSendIncrementalItem(
        entry.value,
        manifestResp.favoriteFolders[entry.key],
      )) {
        favoriteFolderPayloads.add(
          Map<String, dynamic>.from(entry.value.rawData),
        );
        sentFavoriteFolderKeys.add(entry.key);
      }
    }
    final sentImpactGroupKeys = <String>{};
    for (final entry in localManifest.impactGroups.entries) {
      if (_shouldSendIncrementalItem(
        entry.value,
        manifestResp.impactGroups[entry.key],
      )) {
        impactGroupPayloads.add(Map<String, dynamic>.from(entry.value.rawData));
        sentImpactGroupKeys.add(entry.key);
      }
    }

    final remoteOnlyGrenadeIds = manifestResp.grenades.keys
        .where((key) => !localManifest.grenades.containsKey(key))
        .toSet();
    final grenadeTombstonesById = await _localStore.loadGrenadeTombstones(
      uniqueIds: remoteOnlyGrenadeIds,
      mapKeys: scopeMapList,
    );
    final grenadeTombstones = remoteOnlyGrenadeIds
        .map((uniqueId) {
          final tombstone = grenadeTombstonesById[uniqueId];
          final remote = manifestResp.grenades[uniqueId];
          if (tombstone == null || remote == null) return null;
          if (tombstone.deletedAt <= remote.updatedAtMs) return null;
          return PackageGrenadeTombstoneData(
            uniqueId: tombstone.uniqueId,
            mapName: tombstone.mapName,
            deletedAt: tombstone.deletedAt,
          );
        })
        .whereType<PackageGrenadeTombstoneData>()
        .toList(growable: false);

    // 扫描远端存在的全部四类实体（含本地已重建同键项），以还原删后同键重建的因果顺序
    final remoteEntityTargets = <({
      String entityType,
      String normMap,
      String rawEntityKey,
      LanSyncRemoteManifestItem remote,
      LanSyncManifestItem? local,
    })>[
      for (final entry in remoteTagsByCompareKey.entries)
        (
          entityType: LanSyncEntityTombstoneType.tag,
          normMap: entry.value.normMap,
          rawEntityKey: entry.value.rawKey,
          remote: entry.value.item,
          local: localTagsByCompareKey[entry.key]?.item,
        ),
      for (final entry in remoteAreasByCompareKey.entries)
        (
          entityType: LanSyncEntityTombstoneType.area,
          normMap: entry.value.normMap,
          rawEntityKey: entry.value.rawKey,
          remote: entry.value.item,
          local: localAreasByCompareKey[entry.key]?.item,
        ),
      for (final entry in manifestResp.favoriteFolders.entries)
        (
          entityType: LanSyncEntityTombstoneType.favoriteFolder,
          normMap: normalizeMapNameKey(entry.value.mapName),
          rawEntityKey: entry.key.trim(),
          remote: entry.value,
          local: localManifest.favoriteFolders[entry.key],
        ),
      for (final entry in manifestResp.impactGroups.entries)
        (
          entityType: LanSyncEntityTombstoneType.impactGroup,
          normMap: normalizeMapNameKey(entry.value.mapName),
          rawEntityKey: entry.key.trim(),
          remote: entry.value,
          local: localManifest.impactGroups[entry.key],
        ),
    ];

    final entityTombstoneEntries = await _localStore.loadEntityTombstones(
      mapKeys: scopeMapList,
    );
    final entityTombstonesByScopedComposite =
        <String, LanSyncEntityTombstoneEntry>{};
    final entityTombstonesByComposite =
        <String, List<LanSyncEntityTombstoneEntry>>{};
    for (final entry in entityTombstoneEntries.values) {
      final type = entry.entityType.trim();
      final rawKey = entry.entityKey.trim();
      final normMap = normalizeMapNameKey(entry.mapName);
      entityTombstonesByScopedComposite['$type|$normMap|$rawKey'] = entry;
      entityTombstonesByComposite
          .putIfAbsent('$type|$rawKey', () => <LanSyncEntityTombstoneEntry>[])
          .add(entry);
    }

    final entityTombstones = <PackageEntityTombstoneData>[];
    final addedEntityTombstoneKeys = <String>{};

    void appendEntityTombstone(LanSyncEntityTombstoneEntry entry) {
      final normMap = normalizeMapNameKey(entry.mapName);
      final dedupeKey =
          '${entry.entityType.trim()}|$normMap|${entry.entityKey.trim()}';
      if (!addedEntityTombstoneKeys.add(dedupeKey)) return;
      entityTombstones.add(PackageEntityTombstoneData(
        entityType: entry.entityType,
        entityKey: entry.entityKey,
        mapName: entry.mapName,
        deletedAt: entry.deletedAt,
        payload: entry.payload,
      ));
    }

    String nextFavoriteTargetKey(LanSyncEntityTombstoneEntry entry) {
      final currentNameKey = normalizeFolderNameKey(
        readJsonString(entry.payload['nameKey']),
      );
      final renamedTo = normalizeFolderNameKey(
        readJsonString(entry.payload['renamedToNameKey']),
      );
      if (renamedTo.isNotEmpty) {
        return renamedTo;
      }
      final deleteStrategy =
          readTrimmedJsonString(entry.payload['deleteStrategy']);
      final defaultNameKey =
          normalizeFolderNameKey(FavoriteFolderService.defaultFolderName);
      if (deleteStrategy == FavoriteFolderDeleteStrategy.moveToDefault.name &&
          currentNameKey.isNotEmpty &&
          currentNameKey != defaultNameKey) {
        return defaultNameKey;
      }
      return '';
    }

    bool isLocalFavoriteRenameChainValid(
      LanSyncEntityTombstoneEntry candidate,
      int minDeletedAt,
      Set<String> branchVisited,
    ) {
      if (candidate.deletedAt < minDeletedAt) return false;
      final normMap = normalizeMapNameKey(candidate.mapName);
      final nameKey = normalizeFolderNameKey(
        readJsonString(candidate.payload['nameKey']),
      );
      if (normMap.isEmpty || nameKey.isEmpty) return false;
      final manifestKey = buildFavoriteFolderTombstoneKey(
        mapName: normMap,
        nameKey: nameKey,
      );
      final localFolder = localManifest.favoriteFolders[manifestKey];
      if (localFolder != null &&
          localFolder.updatedAtMs < candidate.deletedAt) {
        return false;
      }
      final renamedTo = normalizeFolderNameKey(
        readJsonString(candidate.payload['renamedToNameKey']),
      );
      final nextTargetKey = nextFavoriteTargetKey(candidate);
      if (nextTargetKey.isEmpty) {
        return true;
      }
      if (nextTargetKey == nameKey || !branchVisited.add(nextTargetKey)) {
        return false;
      }
      final targetManifestKey = buildFavoriteFolderTombstoneKey(
        mapName: normMap,
        nameKey: nextTargetKey,
      );
      final localTarget = localManifest.favoriteFolders[targetManifestKey];
      final next = entityTombstonesByScopedComposite[
          '${LanSyncEntityTombstoneType.favoriteFolder}|$normMap|$targetManifestKey'];
      // 本地已落地于往返最终存活夹时直接放行，避免误追更早旧墓碑
      if (localTarget != null &&
          localTarget.updatedAtMs >= candidate.deletedAt &&
          (next == null || localTarget.updatedAtMs > next.deletedAt)) {
        return true;
      }
      if (next != null && next.deletedAt >= candidate.deletedAt) {
        return isLocalFavoriteRenameChainValid(
          next,
          candidate.deletedAt,
          branchVisited,
        );
      }
      if (renamedTo.isEmpty) {
        return true;
      }
      return localTarget != null &&
          localTarget.updatedAtMs >= candidate.deletedAt;
    }

    bool isDownstreamFavoriteTombstoneConsistent(
      LanSyncEntityTombstoneEntry candidate,
      int minDeletedAt,
      Set<String> branchVisited,
    ) {
      if (candidate.deletedAt < minDeletedAt) return false;
      final normMap = normalizeMapNameKey(candidate.mapName);
      final nameKey = normalizeFolderNameKey(
        readJsonString(candidate.payload['nameKey']),
      );
      if (normMap.isEmpty || nameKey.isEmpty) return false;
      final manifestKey = buildFavoriteFolderTombstoneKey(
        mapName: normMap,
        nameKey: nameKey,
      );
      final remoteCandidate = manifestResp.favoriteFolders[manifestKey];
      if (remoteCandidate != null &&
          candidate.deletedAt <= remoteCandidate.updatedAtMs) {
        return false;
      }
      final localFolder = localManifest.favoriteFolders[manifestKey];
      if (localFolder != null &&
          localFolder.updatedAtMs < candidate.deletedAt) {
        return false;
      }
      final renamedTo = normalizeFolderNameKey(
        readJsonString(candidate.payload['renamedToNameKey']),
      );
      final nextTargetKey = nextFavoriteTargetKey(candidate);
      if (nextTargetKey.isEmpty) {
        return true;
      }
      if (nextTargetKey == nameKey || !branchVisited.add(nextTargetKey)) {
        return false;
      }
      final targetManifestKey = buildFavoriteFolderTombstoneKey(
        mapName: normMap,
        nameKey: nextTargetKey,
      );
      final remoteTarget = manifestResp.favoriteFolders[targetManifestKey];
      if (renamedTo.isNotEmpty &&
          remoteTarget != null &&
          candidate.deletedAt <= remoteTarget.updatedAtMs) {
        return false;
      }
      final localTarget = localManifest.favoriteFolders[targetManifestKey];
      final next = entityTombstonesByScopedComposite[
          '${LanSyncEntityTombstoneType.favoriteFolder}|$normMap|$targetManifestKey'];
      if (localTarget != null &&
          localTarget.updatedAtMs >= candidate.deletedAt &&
          (next == null || localTarget.updatedAtMs > next.deletedAt)) {
        return true;
      }
      if (next != null && next.deletedAt >= candidate.deletedAt) {
        return isDownstreamFavoriteTombstoneConsistent(
          next,
          candidate.deletedAt,
          branchVisited,
        );
      }
      if (renamedTo.isEmpty) {
        return true;
      }
      return localTarget != null &&
          localTarget.updatedAtMs >= candidate.deletedAt;
    }

    for (final target in remoteEntityTargets) {
      LanSyncEntityTombstoneEntry? tombstone;
      if (target.normMap.isNotEmpty) {
        tombstone = entityTombstonesByScopedComposite[
            '${target.entityType}|${target.normMap}|${target.rawEntityKey}'];
      } else {
        final candidates = entityTombstonesByComposite[
            '${target.entityType}|${target.rawEntityKey}'];
        if (candidates != null && candidates.length == 1) {
          tombstone = candidates.single;
        }
      }
      if (tombstone == null) continue;
      if (tombstone.deletedAt <= target.remote.updatedAtMs) continue;
      if (target.local != null &&
          target.local!.updatedAtMs < tombstone.deletedAt) {
        continue;
      }
      final visited = <String>{};
      if (tombstone.entityType == LanSyncEntityTombstoneType.favoriteFolder) {
        final startNameKey = normalizeFolderNameKey(
          readJsonString(tombstone.payload['nameKey']),
        );
        final startRenamedTo = normalizeFolderNameKey(
          readJsonString(tombstone.payload['renamedToNameKey']),
        );
        if (startNameKey.isNotEmpty) {
          visited.add(startNameKey);
        }
        // 对任意改名起点校验发送端本地链自洽性，防止悬空或断链污染远端
        if (startRenamedTo.isNotEmpty &&
            startRenamedTo != startNameKey &&
            !isLocalFavoriteRenameChainValid(
              tombstone,
              tombstone.deletedAt,
              Set<String>.from(visited),
            )) {
          continue;
        }
      }
      appendEntityTombstone(tombstone);
      if (tombstone.entityType != LanSyncEntityTombstoneType.favoriteFolder) {
        continue;
      }
      // 沿同地图下游改名与迁入默认夹链补齐后续收藏夹墓碑，避免远端停在中间状态
      var current = tombstone;
      while (true) {
        final currentNameKey = normalizeFolderNameKey(
          readJsonString(current.payload['nameKey']),
        );
        final nextTargetNameKey = nextFavoriteTargetKey(current);
        if (nextTargetNameKey.isEmpty ||
            nextTargetNameKey == currentNameKey ||
            !visited.add(nextTargetNameKey)) {
          break;
        }
        final currentNormMap = target.normMap.isNotEmpty
            ? target.normMap
            : normalizeMapNameKey(current.mapName);
        if (currentNormMap.isEmpty) break;
        final nextEntityKey = buildFavoriteFolderTombstoneKey(
          mapName: currentNormMap,
          nameKey: nextTargetNameKey,
        );
        final remoteNext = manifestResp.favoriteFolders[nextEntityKey];
        final next = entityTombstonesByScopedComposite[
            '${LanSyncEntityTombstoneType.favoriteFolder}|$currentNormMap|$nextEntityKey'];
        if (next == null) {
          break;
        }
        final nextRenamedTo = normalizeFolderNameKey(
          readJsonString(next.payload['renamedToNameKey']),
        );
        final localCurrentTarget = localManifest.favoriteFolders[nextEntityKey];
        // 仅当下一跳为改名墓碑且本地已落地同名存活夹时停止追踪，纯删除墓碑须继续下发
        if (nextRenamedTo.isNotEmpty &&
            nextRenamedTo != nextTargetNameKey &&
            localCurrentTarget != null &&
            localCurrentTarget.updatedAtMs > next.deletedAt) {
          break;
        }
        if ((remoteNext != null && next.deletedAt <= remoteNext.updatedAtMs) ||
            !isDownstreamFavoriteTombstoneConsistent(
              next,
              current.deletedAt,
              Set<String>.from(visited),
            )) {
          break;
        }
        appendEntityTombstone(next);
        current = next;
      }
    }

    // 对所有实际下发的墓碑补发本地较新的同键存活实体，防止同摘要场景远端只删不建
    for (final entry in entityTombstones) {
      final type = entry.entityType.trim();
      final normMap = normalizeMapNameKey(entry.mapName);
      final rawKey = entry.entityKey.trim();
      if (rawKey.isEmpty) continue;
      switch (type) {
        case LanSyncEntityTombstoneType.tag:
          final compareKey = normMap.isEmpty ? rawKey : '$normMap|$rawKey';
          final local = localTagsByCompareKey[compareKey]?.item;
          if (local != null &&
              local.updatedAtMs >= entry.deletedAt &&
              sentTagCompareKeys.add(compareKey)) {
            tagPayloads.add(Map<String, dynamic>.from(local.rawData));
          }
          break;
        case LanSyncEntityTombstoneType.area:
          final compareKey = normMap.isEmpty ? rawKey : '$normMap|$rawKey';
          final local = localAreasByCompareKey[compareKey]?.item;
          if (local != null &&
              local.updatedAtMs >= entry.deletedAt &&
              sentAreaCompareKeys.add(compareKey)) {
            areaPayloads.add(Map<String, dynamic>.from(local.rawData));
          }
          break;
        case LanSyncEntityTombstoneType.favoriteFolder:
          final nameKey = normalizeFolderNameKey(
            readJsonString(entry.payload['nameKey']),
          );
          final manifestKey =
              localManifest.favoriteFolders.containsKey(rawKey) ||
                      normMap.isEmpty ||
                      nameKey.isEmpty
                  ? rawKey
                  : buildFavoriteFolderTombstoneKey(
                      mapName: normMap,
                      nameKey: nameKey,
                    );
          final local = localManifest.favoriteFolders[manifestKey];
          if (local != null &&
              local.updatedAtMs >= entry.deletedAt &&
              sentFavoriteFolderKeys.add(manifestKey)) {
            favoriteFolderPayloads.add(
              Map<String, dynamic>.from(local.rawData),
            );
          }
          break;
        case LanSyncEntityTombstoneType.impactGroup:
          final local = localManifest.impactGroups[rawKey];
          if (local != null &&
              local.updatedAtMs >= entry.deletedAt &&
              sentImpactGroupKeys.add(rawKey)) {
            impactGroupPayloads.add(
              Map<String, dynamic>.from(local.rawData),
            );
          }
          break;
      }
    }

    bool isFavoriteRenameTombstone(PackageEntityTombstoneData item) {
      if (item.entityType != LanSyncEntityTombstoneType.favoriteFolder) {
        return false;
      }
      final nameKey =
          normalizeFolderNameKey(readJsonString(item.payload['nameKey']));
      final renamedTo = normalizeFolderNameKey(
        readJsonString(item.payload['renamedToNameKey']),
      );
      return renamedTo.isNotEmpty && renamedTo != nameKey;
    }

    entityTombstones.sort((a, b) {
      final timeCmp = a.deletedAt.compareTo(b.deletedAt);
      if (timeCmp != 0) return timeCmp;
      final aRename = isFavoriteRenameTombstone(a);
      final bRename = isFavoriteRenameTombstone(b);
      if (aRename == bRename) return 0;
      return aRename ? -1 : 1;
    });

    return (
      grenadePayloads: grenadePayloads,
      tagPayloads: tagPayloads,
      areaPayloads: areaPayloads,
      mapPayloads: mapPayloads,
      favoriteFolderPayloads: favoriteFolderPayloads,
      impactGroupPayloads: impactGroupPayloads,
      filesToZip: filesToZip,
      archiveNameBySourcePath: archiveNameBySourcePath,
      grenadeTombstones: grenadeTombstones,
      entityTombstones: entityTombstones,
    );
  }

  Future<String> _buildSyncPackageForSend({
    required Isar isar,
    required DataService dataService,
    required LanSyncMode sendMode,
    required LanSendScope sendScope,
    required GameMap? selectedMap,
    required List<Grenade> selectedGrenades,
    required Set<String> scopeMapKeys,
    required _IncrementalSyncPayload? incremental,
  }) async {
    if (sendScope == LanSendScope.grenades) {
      return dataService.buildLanSyncPackageToTemp(
        scopeType: 2,
        explicitGrenades: selectedGrenades,
        grenadeTombstones: const [],
        entityTombstones: const [],
      );
    }

    final isIncremental = sendMode == LanSyncMode.incremental;
    final fullManifest = isIncremental
        ? null
        : await dataService.buildLanSyncManifest(mapKeys: scopeMapKeys);
    final isSingleMapFull = sendScope == LanSendScope.map && !isIncremental;
    final archiveNameBySourcePath = isIncremental
        ? incremental!.archiveNameBySourcePath
        : <String, String>{
            for (final item in fullManifest?.grenades.values ??
                const <LanSyncManifestItem>[])
              ...item.archiveNameBySourcePath,
            for (final item
                in fullManifest?.maps.values ?? const <LanSyncManifestItem>[])
              ...item.archiveNameBySourcePath,
          };
    final explicitGrenadePayloads = isIncremental
        ? incremental!.grenadePayloads
        : fullManifest?.grenades.values
                .map((item) => Map<String, dynamic>.from(item.rawData))
                .toList(growable: false) ??
            const [];
    final explicitTagPayloads = isIncremental
        ? incremental!.tagPayloads
        : fullManifest?.tags.values
                .map((item) => Map<String, dynamic>.from(item.rawData))
                .toList(growable: false) ??
            const [];
    final explicitAreaPayloads = isIncremental
        ? incremental!.areaPayloads
        : fullManifest?.areas.values
                .map((item) => Map<String, dynamic>.from(item.rawData))
                .toList(growable: false) ??
            const [];
    final explicitMapPayloads = isIncremental
        ? incremental!.mapPayloads
        : fullManifest?.maps.values
                .map((item) => Map<String, dynamic>.from(item.rawData))
                .toList(growable: false) ??
            const [];
    final explicitFavoriteFolderPayloads = isIncremental
        ? incremental!.favoriteFolderPayloads
        : fullManifest?.favoriteFolders.values
                .map((item) => Map<String, dynamic>.from(item.rawData))
                .toList(growable: false) ??
            const [];
    final explicitImpactGroupPayloads = isIncremental
        ? incremental!.impactGroupPayloads
        : fullManifest?.impactGroups.values
                .map((item) => Map<String, dynamic>.from(item.rawData))
                .toList(growable: false) ??
            const [];
    final explicitFilesToZip = isIncremental
        ? incremental!.filesToZip
        : {
            ...(fullManifest?.grenades.values
                    .expand((item) => item.filesToZip)
                    .toSet() ??
                const <String>{}),
            ...(fullManifest?.maps.values
                    .expand((item) => item.filesToZip)
                    .toSet() ??
                const <String>{}),
          };
    return dataService.buildLanSyncPackageToTemp(
      scopeType: isSingleMapFull ? 1 : 2,
      singleMap: isSingleMapFull ? selectedMap : null,
      explicitGrenadePayloads: explicitGrenadePayloads,
      explicitTagPayloads: explicitTagPayloads,
      explicitAreaPayloads: explicitAreaPayloads,
      explicitMapPayloads: explicitMapPayloads,
      explicitFavoriteFolderPayloads: explicitFavoriteFolderPayloads,
      explicitImpactGroupPayloads: explicitImpactGroupPayloads,
      explicitFilesToZip: explicitFilesToZip,
      explicitArchiveNameBySourcePath: archiveNameBySourcePath,
      grenadeTombstones: incremental?.grenadeTombstones ?? const [],
      entityTombstones: incremental?.entityTombstones ?? const [],
    );
  }

  Future<void> _sendAllToTarget() async {
    if (_isSendingAll || !mounted || _disposed) return;
    final originalHost = _targetHostController.text.trim();
    final port = _parsedTargetPort;
    if (originalHost.isEmpty || port == null || port <= 0 || port > 65535) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('请输入有效的目标 IP/主机和端口'),
          backgroundColor: Colors.orange,
        ),
      );
      return;
    }

    final isar = ref.read(isarProvider);
    if (!isar.isOpen) return;
    await MapManagementService.flushRegisteredPendingDeletes(isar);
    if (!mounted || _disposed || !isar.isOpen || _isSendingAll) return;
    final sendMode = _sendMode;
    final sendScope = _sendScope;
    _refreshSelectedSendTargets(isar);
    final selectedMap = _selectedMapForSend;
    final selectedGrenades = _selectedGrenadesForSend;

    if (sendScope == LanSendScope.map && selectedMap == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('请先选择地图'),
          backgroundColor: Colors.orange,
          duration: Duration(seconds: 1),
        ),
      );
      return;
    }
    if (sendScope == LanSendScope.grenades && selectedGrenades.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('请先选择道具'),
          backgroundColor: Colors.orange,
          duration: Duration(seconds: 1),
        ),
      );
      return;
    }
    if (sendMode == LanSyncMode.incremental &&
        sendScope == LanSendScope.grenades) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('增量模式第一版暂不支持按道具发送'),
          backgroundColor: Colors.orange,
        ),
      );
      return;
    }

    final scopeSummary = _formatScopeSummary(
      sendScope: sendScope,
      selectedMap: selectedMap,
      selectedGrenades: selectedGrenades,
    );

    setState(() {
      _isSendingAll = true;
      _isWaitingForApproval = false;
      _sendProgress = null;
      _sendProgressLabel = '';
    });
    String? packagePath;
    LanSyncCancelToken? uploadCancelToken;
    try {
      final dataService = DataService(isar);
      final scopeMapKeys = _resolveScopeMapKeysFor(
        isar: isar,
        sendScope: sendScope,
        selectedMap: selectedMap,
        selectedGrenades: selectedGrenades,
      );
      if (sendScope == LanSendScope.all &&
          sendMode == LanSyncMode.incremental) {
        final seenScopeNorms = scopeMapKeys.map(normalizeMapNameKey).toSet();
        final localGrenadeTombstones =
            await _localStore.loadGrenadeTombstones();
        if (!mounted || _disposed || !isar.isOpen) return;
        final localEntityTombstones = await _localStore.loadEntityTombstones();
        if (!mounted || _disposed || !isar.isOpen) return;
        for (final entry in localGrenadeTombstones.values) {
          final mapName = entry.mapName.trim();
          final norm = normalizeMapNameKey(mapName);
          if (mapName.isNotEmpty && seenScopeNorms.add(norm)) {
            scopeMapKeys.add(mapName);
          }
        }
        for (final entry in localEntityTombstones.values) {
          final mapName = entry.mapName.trim();
          final norm = normalizeMapNameKey(mapName);
          if (mapName.isNotEmpty && seenScopeNorms.add(norm)) {
            scopeMapKeys.add(mapName);
          }
        }
      }
      final scopeMapList = scopeMapKeys.toList(growable: false);
      final peerNodeId = _resolvePeerNodeId(originalHost, port);
      final host = await _resolveConnectableHost(originalHost, port);
      if (!mounted || _disposed || !isar.isOpen) return;

      _IncrementalSyncPayload? incremental;
      if (sendMode == LanSyncMode.incremental) {
        if (scopeMapList.isEmpty) {
          if (!mounted || _disposed || !isar.isOpen) return;
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('无法识别当前范围对应的地图，请先检查范围选择'),
              backgroundColor: Colors.orange,
            ),
          );
          return;
        }
        incremental = await _prepareIncrementalSyncPayload(
          dataService: dataService,
          sendScope: sendScope,
          host: host,
          port: port,
          scopeMapKeys: scopeMapKeys,
          scopeMapList: scopeMapList,
          peerNodeId: peerNodeId,
        );
        if (!mounted || _disposed || !isar.isOpen) return;
        if (incremental.grenadePayloads.isEmpty &&
            incremental.tagPayloads.isEmpty &&
            incremental.areaPayloads.isEmpty &&
            incremental.mapPayloads.isEmpty &&
            incremental.favoriteFolderPayloads.isEmpty &&
            incremental.impactGroupPayloads.isEmpty &&
            incremental.grenadeTombstones.isEmpty &&
            incremental.entityTombstones.isEmpty) {
          ScaffoldMessenger.of(context)
              .showSnackBar(const SnackBar(content: Text('当前范围没有可同步的增量变更')));
          return;
        }
      }

      packagePath = await _buildSyncPackageForSend(
        isar: isar,
        dataService: dataService,
        sendMode: sendMode,
        sendScope: sendScope,
        selectedMap: selectedMap,
        selectedGrenades: selectedGrenades,
        scopeMapKeys: scopeMapKeys,
        incremental: incremental,
      );
      if (!mounted || _disposed || !isar.isOpen) return;

      final pkgFile = File(packagePath);
      final fileName = pkgFile.uri.pathSegments.isEmpty
          ? 'lan_sync_data.cs2pkg'
          : pkgFile.uri.pathSegments.last;
      final fileSize = await pkgFile.length();
      if (!mounted || _disposed || !isar.isOpen) return;
      final syncEnvelopeId = 'env_${DateTime.now().microsecondsSinceEpoch}';
      if (mounted) {
        setState(() {
          _isWaitingForApproval = true;
          _sendProgress = 0;
          _sendProgressLabel = '等待接收方确认...';
        });
      }

      final reqResp = await LanSyncTransferClient.requestTransfer(
        host: host,
        port: port,
        fileName: fileName,
        sizeBytes: fileSize,
        senderName: _receiveController.localDeviceName,
        scopeSummary: scopeSummary,
        syncMode: sendMode == LanSyncMode.incremental ? 'delta' : 'full',
        scopeType: switch (sendScope) {
          LanSendScope.map => 'map',
          LanSendScope.grenades => 'grenades',
          LanSendScope.all => 'all',
        },
        scopeMapKeys: scopeMapList,
        syncEnvelopeId: syncEnvelopeId,
        senderNodeId: _receiveController.localNodeId,
        receiverNodeId: peerNodeId.contains(':') ? '' : peerNodeId,
        packageSchemaVersion: 7,
      );
      if (!mounted || _disposed || !isar.isOpen) return;
      if (!reqResp.ok || reqResp.requestId.trim().isEmpty) {
        throw StateError(
          '发送请求失败（HTTP ${reqResp.statusCode}）: ${_friendlySendErrorBody(reqResp.body)}',
        );
      }

      final requestId = reqResp.requestId.trim();
      var approved = false;
      var rejectedMessage = '';
      var approvalPollErrors = 0;
      final deadline = DateTime.now().add(const Duration(minutes: 2));
      while (!_disposed && mounted && isar.isOpen && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 700));
        if (!mounted || _disposed || !isar.isOpen) break;
        final LanSyncTransferRequestResponse statusResp;
        try {
          statusResp = await LanSyncTransferClient.getTransferRequestStatus(
            host: host,
            port: port,
            requestId: requestId,
          );
          approvalPollErrors = 0;
        } catch (_) {
          approvalPollErrors++;
          if (approvalPollErrors >= 5) rethrow;
          continue;
        }
        if (!mounted || _disposed || !isar.isOpen) break;
        if (statusResp.statusCode == HttpStatus.notFound) {
          final msg = (statusResp.message ?? '').trim();
          rejectedMessage = msg.isNotEmpty ? msg : '传输请求已失效或不存在';
          break;
        }
        if (!statusResp.ok) {
          continue;
        }
        if (statusResp.status ==
            LanIncomingTransferRequestStatus.approved.name) {
          approved = true;
          break;
        }
        if (statusResp.status ==
                LanIncomingTransferRequestStatus.rejected.name ||
            statusResp.status ==
                LanIncomingTransferRequestStatus.expired.name) {
          final msg = (statusResp.message ?? '').trim();
          rejectedMessage = msg.isNotEmpty
              ? msg
              : (statusResp.status ==
                      LanIncomingTransferRequestStatus.expired.name
                  ? '传输请求已过期'
                  : '');
          break;
        }
      }
      if (!mounted || _disposed || !isar.isOpen) return;
      if (!approved) {
        throw StateError(
          rejectedMessage.isNotEmpty ? rejectedMessage : '接收方未同意传输',
        );
      }

      if (mounted) {
        setState(() {
          _isWaitingForApproval = false;
          _sendProgress = 0;
          _sendProgressLabel = '开始传输...';
        });
      }

      uploadCancelToken = LanSyncCancelToken();
      _activeUploadCancelToken = uploadCancelToken;
      final response = await LanSyncTransferClient.sendPackage(
        host: host,
        port: port,
        filePath: packagePath,
        transferRequestId: requestId,
        cancelToken: uploadCancelToken,
        onSendProgress: (sent, total) {
          if (!mounted || _disposed) return;
          setState(() {
            _sendProgress = total <= 0 ? null : (sent / total).clamp(0.0, 1.0);
            _sendProgressLabel =
                '传输中 ${formatLanBytes(sent)} / ${formatLanBytes(total)}';
          });
        },
      );
      if (!mounted || _disposed || !isar.isOpen) return;

      if (!response.isSuccess) {
        throw StateError(
          '发送失败（HTTP ${response.statusCode}）: ${_friendlySendErrorBody(response.body)}',
        );
      }

      if (mounted) {
        setState(() {
          _sendProgress = 1;
          _sendProgressLabel = '上传完成，等待对方导入...';
        });
      }

      final importDeadline = DateTime.now().add(const Duration(minutes: 5));
      var importSucceeded = false;
      String? importFailedMessage;
      var importPollErrors = 0;
      while (!_disposed &&
          mounted &&
          isar.isOpen &&
          DateTime.now().isBefore(importDeadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 700));
        if (!mounted || _disposed || !isar.isOpen) break;
        final LanSyncTransferRequestResponse statusResp;
        try {
          statusResp = await LanSyncTransferClient.getTransferRequestStatus(
            host: host,
            port: port,
            requestId: requestId,
          );
          importPollErrors = 0;
        } catch (_) {
          importPollErrors++;
          if (importPollErrors >= 5) rethrow;
          continue;
        }
        if (!mounted || _disposed || !isar.isOpen) break;
        if (statusResp.statusCode == HttpStatus.notFound) {
          final msg = (statusResp.message ?? '').trim();
          importFailedMessage = msg.isNotEmpty ? msg : '传输请求已失效或不存在';
          break;
        }
        if (!statusResp.ok) continue;
        if (statusResp.status ==
            LanIncomingTransferRequestStatus.imported.name) {
          importSucceeded = true;
          break;
        }
        if (statusResp.status ==
                LanIncomingTransferRequestStatus.importFailed.name ||
            statusResp.status ==
                LanIncomingTransferRequestStatus.importCancelled.name ||
            statusResp.status ==
                LanIncomingTransferRequestStatus.rejected.name ||
            statusResp.status ==
                LanIncomingTransferRequestStatus.expired.name) {
          importFailedMessage = (statusResp.message ?? '').trim();
          break;
        }
      }
      if (!mounted || _disposed || !isar.isOpen) return;
      if (!importSucceeded) {
        throw StateError(
          importFailedMessage?.isNotEmpty == true
              ? importFailedMessage!
              : '对方尚未完成导入确认，请稍后重试',
        );
      }

      await _refreshSyncDebugInfo();
      if (!mounted || _disposed || !isar.isOpen) return;

      await _appendHistory(
        category: 'send',
        title: '发送成功',
        detail:
            '$originalHost -> $host:$port · $scopeSummary · ${sendMode == LanSyncMode.incremental ? "增量" : "全量"}',
        success: true,
      );

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            sendMode == LanSyncMode.incremental
                ? '增量同步完成（已收到导入确认）'
                : '全量同步完成（已收到导入确认）',
          ),
          backgroundColor: Colors.green,
          duration: const Duration(seconds: 1),
        ),
      );
    } catch (e) {
      if (!isar.isOpen) return;
      await _appendHistory(
        category: 'send',
        title: '发送失败',
        detail: '$originalHost:$port · $scopeSummary · $e',
        success: false,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('发送失败: $e'),
          backgroundColor: Colors.red,
          duration: Duration(seconds: 1),
        ),
      );
    } finally {
      if (uploadCancelToken != null &&
          identical(_activeUploadCancelToken, uploadCancelToken)) {
        _activeUploadCancelToken = null;
      }
      if (packagePath != null) {
        try {
          final file = File(packagePath);
          if (await file.exists()) {
            await file.delete();
          }
        } catch (e) {
          debugPrint('[LanSync] Failed to delete temp sync package: $e');
        }
      }
      if (mounted) {
        setState(() {
          _isSendingAll = false;
          _isWaitingForApproval = false;
          _sendProgress = null;
          _sendProgressLabel = '';
        });
      }
    }
  }

  Future<void> _toggleReceiveMode(bool enabled) async {
    if (enabled) {
      await _receiveController.start();
      if (!mounted) return;
      final error = _receiveController.lastError;
      if (error != null && !_receiveController.isRunning) {
        await _appendHistory(
          category: 'system',
          title: '接收模式启动失败',
          detail: error,
          success: false,
        );
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(error),
            backgroundColor: Colors.red,
            duration: Duration(seconds: 1),
          ),
        );
      } else if (_receiveController.isRunning) {
        await _appendHistory(
          category: 'system',
          title: '接收模式已开启',
          detail: '端口 ${_receiveController.port}',
          success: true,
        );
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('接收模式已开启（端口 ${_receiveController.port}）'),
            backgroundColor: Colors.green,
          ),
        );
      }
      return;
    }

    await _receiveController.stop();
    await _appendHistory(
      category: 'system',
      title: '接收模式已关闭',
      detail: '用户手动关闭',
      success: true,
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('接收模式已关闭'), duration: Duration(seconds: 1)),
    );
  }

  Set<String> _buildSilentImportSelectedIds(PackagePreviewResult preview) {
    return collectImportableGrenadeIds(preview);
  }

  Future<void> _beginImportTask(
    LanReceivedPackageTask task,
    String transferRequestId,
  ) async {
    await _receiveController.markTaskStatus(
      task.id,
      LanReceiveTaskStatus.importing,
      clearMessage: true,
    );
    if (transferRequestId.isNotEmpty) {
      await _receiveController.markIncomingRequestStatus(
        transferRequestId,
        LanIncomingTransferRequestStatus.importing,
        clearMessage: true,
      );
    }
  }

  Future<bool> _ensureImportFileExists(
    Isar isar,
    LanReceivedPackageTask task,
    String transferRequestId, {
    required String missingHistoryTitle,
    Duration? snackBarDuration,
  }) async {
    final file = File(task.filePath);
    if (await file.exists()) return true;
    if (await _abortImportIfInactiveOrIsarClosed(
      isar,
      task,
      transferRequestId,
    )) {
      return false;
    }

    await _receiveController.markTaskStatus(
      task.id,
      LanReceiveTaskStatus.failed,
      message: '文件不存在，可能已被系统清理',
    );
    if (transferRequestId.isNotEmpty) {
      await _receiveController.markIncomingRequestStatus(
        transferRequestId,
        LanIncomingTransferRequestStatus.importFailed,
        message: '导入失败：接收文件不存在',
      );
    }
    await _appendHistory(
      category: 'import',
      title: missingHistoryTitle,
      detail: '${task.fileName} · 文件不存在',
      success: false,
    );
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Text('文件不存在，无法导入'),
          backgroundColor: Colors.red,
          duration: snackBarDuration ?? const Duration(milliseconds: 4000),
        ),
      );
    }
    return false;
  }

  Future<void> _cancelImportTask(
    LanReceivedPackageTask task,
    String transferRequestId,
    String historyDetail,
  ) async {
    _handledImportTaskIds.add(task.id);
    await _receiveController.removeTask(task.id);
    if (transferRequestId.isNotEmpty) {
      await _receiveController.markIncomingRequestStatus(
        transferRequestId,
        LanIncomingTransferRequestStatus.importCancelled,
        message: '接收方取消导入',
      );
    }
    await _appendHistory(
      category: 'import',
      title: '取消导入',
      detail: historyDetail,
      success: true,
    );
  }

  Future<void> _deferSilentImportToManualPreview(
    LanReceivedPackageTask task,
    String transferRequestId, {
    required String taskMessage,
    required String historyDetail,
  }) async {
    _handledImportTaskIds.add(task.id);
    await _receiveController.markTaskStatus(
      task.id,
      LanReceiveTaskStatus.pending,
      message: taskMessage,
    );
    if (transferRequestId.isNotEmpty) {
      await _receiveController.markIncomingRequestStatus(
        transferRequestId,
        LanIncomingTransferRequestStatus.uploadedWaitImport,
        message: taskMessage,
      );
    }
    await _appendHistory(
      category: 'import',
      title: '取消自动导入',
      detail: historyDetail,
      success: true,
    );
  }

  Future<void> _completeImportTask(
    LanReceivedPackageTask task,
    String transferRequestId,
    String importResult, {
    required bool silent,
  }) async {
    if (!importResult.contains('成功')) {
      await _failImportTask(
        task,
        transferRequestId,
        statusMessage: importResult,
        historyTitle: silent ? '静默导入失败' : '导入失败',
        detail: '${task.fileName} · $importResult',
        snackBarText: importResult,
      );
      return;
    }

    await _receiveController.markTaskStatus(
      task.id,
      LanReceiveTaskStatus.imported,
      message: importResult,
    );
    if (transferRequestId.isNotEmpty) {
      await _receiveController.markIncomingRequestStatus(
        transferRequestId,
        LanIncomingTransferRequestStatus.imported,
        message: importResult,
        importSummary: {
          'result': importResult,
          'taskId': task.id,
          'importedAtMs': DateTime.now().millisecondsSinceEpoch,
          if (silent) 'silentImport': true,
        },
      );
    }
    await _appendHistory(
      category: 'import',
      title: silent ? '静默导入完成' : '导入完成',
      detail: '${task.fileName} · $importResult',
      success: true,
    );
    // 仅当本次真正新增或更新道具并写入导入历史时才保留接收包供历史详情回看
    final hasImportedGrenades =
        RegExp(r'(新增|更新)\s+[1-9]\d*\s*个').hasMatch(importResult);
    await _receiveController.removeTask(
      task.id,
      deleteFile: !hasImportedGrenades,
    );
    if (!mounted) return;
    _refreshSelectedSendTargets();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(silent ? '静默导入完成：$importResult' : importResult),
        backgroundColor: Colors.green,
      ),
    );
  }

  Future<void> _failImportTask(
    LanReceivedPackageTask task,
    String transferRequestId, {
    required String statusMessage,
    required String historyTitle,
    required String detail,
    required String snackBarText,
  }) async {
    await _receiveController.markTaskStatus(
      task.id,
      LanReceiveTaskStatus.failed,
      message: statusMessage,
    );
    if (transferRequestId.isNotEmpty) {
      await _receiveController.markIncomingRequestStatus(
        transferRequestId,
        LanIncomingTransferRequestStatus.importFailed,
        message: statusMessage,
      );
    }
    await _appendHistory(
      category: 'import',
      title: historyTitle,
      detail: detail,
      success: false,
    );
    await _receiveController.removeTask(task.id, deleteFile: true);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(snackBarText), backgroundColor: Colors.red),
    );
  }

  Future<void> _restoreTaskToPendingPreview(
    LanReceivedPackageTask task,
    String transferRequestId,
  ) async {
    _handledImportTaskIds.add(task.id);
    await _receiveController.markTaskStatus(
      task.id,
      LanReceiveTaskStatus.pending,
      clearMessage: true,
    );
    if (transferRequestId.isNotEmpty) {
      await _receiveController.markIncomingRequestStatus(
        transferRequestId,
        LanIncomingTransferRequestStatus.uploadedWaitImport,
        clearMessage: true,
      );
    }
  }

  Future<bool> _abortSilentImportIfIsarClosed(
    Isar isar,
    LanReceivedPackageTask task,
    String transferRequestId,
  ) async {
    if (isar.isOpen) return false;
    await _restoreTaskToPendingPreview(task, transferRequestId);
    return true;
  }

  Future<bool> _abortImportIfInactiveOrIsarClosed(
    Isar isar,
    LanReceivedPackageTask task,
    String transferRequestId,
  ) async {
    // 失活或销毁时优先清理取消，防止并发关库把已退出页面回写为待导入
    if (_isImportScreenInactive) {
      await _cancelImportTask(task, transferRequestId, task.fileName);
      return true;
    }
    return _abortSilentImportIfIsarClosed(isar, task, transferRequestId);
  }

  Future<bool> _abortImportPreviewIfUnavailable(
    Isar isar,
    LanReceivedPackageTask task,
    String transferRequestId,
  ) async {
    if (await _abortImportIfInactiveOrIsarClosed(
      isar,
      task,
      transferRequestId,
    )) {
      return true;
    }
    if (!mounted) return true;
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) {
      await _restoreTaskToPendingPreview(task, transferRequestId);
      return true;
    }
    return false;
  }

  bool get _isImportScreenInactive {
    if (!mounted || _disposed) return true;
    final route = ModalRoute.of(context);
    return route != null && !route.isActive;
  }

  Future<Map<String, TResolution>?>
      _resolveSilentImportConflicts<TConflict, TResolution>({
    required Isar isar,
    required List<TConflict> conflicts,
    required List<String> Function(TConflict conflict) keysOf,
    required Future<LanImportConflictDialogResult<TResolution>?> Function(
      TConflict conflict,
      int index,
      int total,
    ) showDialogFn,
    required LanReceivedPackageTask task,
    required String transferRequestId,
    required String cancelDetail,
  }) async {
    final resolutions = <String, TResolution>{};
    TResolution? resolutionForRemaining;
    for (var i = 0; i < conflicts.length; i++) {
      if (_isImportScreenInactive || !isar.isOpen) {
        return null;
      }
      final conflict = conflicts[i];
      if (!mounted) return null;
      if (resolutionForRemaining == null &&
          !(ModalRoute.of(context)?.isCurrent ?? true)) {
        await _deferSilentImportToManualPreview(
          task,
          transferRequestId,
          taskMessage: '待手动预览导入',
          historyDetail: cancelDetail,
        );
        return null;
      }
      final dialogResult = resolutionForRemaining != null
          ? LanImportConflictDialogResult<TResolution>(
              resolution: resolutionForRemaining,
              applyToRemaining: true,
            )
          : await showDialogFn(conflict, i + 1, conflicts.length);
      if (_isImportScreenInactive || !isar.isOpen) {
        return null;
      }
      if (dialogResult == null) {
        await _deferSilentImportToManualPreview(
          task,
          transferRequestId,
          taskMessage: '待手动预览导入',
          historyDetail: cancelDetail,
        );
        return null;
      }
      for (final key in keysOf(conflict)) {
        if (key.isNotEmpty) {
          resolutions[key] = dialogResult.resolution;
        }
      }
      if (dialogResult.applyToRemaining) {
        resolutionForRemaining = dialogResult.resolution;
      }
    }
    return resolutions;
  }

  Future<void> _importTaskSilently(LanReceivedPackageTask task) async {
    final isar = ref.read(isarProvider);
    if (!isar.isOpen) return;
    final transferRequestId = (task.transferRequestId ?? '').trim();
    await _beginImportTask(task, transferRequestId);
    if (transferRequestId.isNotEmpty) {
      _activeImportTransferRequestId = transferRequestId;
    }

    try {
      if (await _abortImportIfInactiveOrIsarClosed(
        isar,
        task,
        transferRequestId,
      )) {
        return;
      }
      await MapManagementService.flushRegisteredPendingDeletes(isar);
      if (await _abortImportIfInactiveOrIsarClosed(
        isar,
        task,
        transferRequestId,
      )) {
        return;
      }
      if (!await _ensureImportFileExists(
        isar,
        task,
        transferRequestId,
        missingHistoryTitle: '静默导入失败',
        snackBarDuration: const Duration(seconds: 1),
      )) {
        return;
      }
      if (await _abortImportIfInactiveOrIsarClosed(
        isar,
        task,
        transferRequestId,
      )) {
        return;
      }
      final dataService = DataService(isar);
      final preview = await dataService.previewPackage(
        task.filePath,
        mode: ImportPackageMode.lanSync,
        requireTrustedPackage: true,
      );
      if (await _abortImportIfInactiveOrIsarClosed(
        isar,
        task,
        transferRequestId,
      )) {
        return;
      }
      if (preview == null) {
        throw StateError('文件格式错误或未通过安全校验');
      }

      final selectedIds = _buildSilentImportSelectedIds(preview);
      final conflictNotice = await dataService.collectImportConflictNotice(
        preview,
        selectedIds,
        mode: ImportPackageMode.lanSync,
      );
      if (await _abortImportIfInactiveOrIsarClosed(
        isar,
        task,
        transferRequestId,
      )) {
        return;
      }
      if (conflictNotice.hasConflicts) {
        if (!mounted) return;
        if (!(ModalRoute.of(context)?.isCurrent ?? true)) {
          await _deferSilentImportToManualPreview(
            task,
            transferRequestId,
            taskMessage: '待手动预览导入',
            historyDetail: '${task.fileName} · 冲突处理待手动预览',
          );
          return;
        }
        final continueImport = await showLanImportConflictNoticeDialog(
          context,
          conflictNotice,
        );
        if (await _abortImportIfInactiveOrIsarClosed(
          isar,
          task,
          transferRequestId,
        )) {
          return;
        }
        if (continueImport != true) {
          await _deferSilentImportToManualPreview(
            task,
            transferRequestId,
            taskMessage: '待手动预览导入',
            historyDetail: '${task.fileName} · 冲突处理已取消',
          );
          return;
        }
      }

      final tagConflictBundle = await dataService.collectTagConflicts(
        preview,
        selectedIds,
        mode: ImportPackageMode.lanSync,
      );
      if (await _abortImportIfInactiveOrIsarClosed(
        isar,
        task,
        transferRequestId,
      )) {
        return;
      }
      final tagResolutions = await _resolveSilentImportConflicts<
          TagConflictItem, ImportTagConflictResolution>(
        isar: isar,
        conflicts: tagConflictBundle.tagConflicts,
        keysOf: (conflict) => [
          scopedTagUuidKey(
            conflict.sharedTag.mapName,
            conflict.sharedTag.tagUuid,
          ),
        ],
        showDialogFn: (conflict, index, total) => showLanTagConflictDialog(
          context,
          conflict,
          index: index,
          total: total,
        ),
        task: task,
        transferRequestId: transferRequestId,
        cancelDetail: '${task.fileName} · 标签冲突处理已取消',
      );
      if (await _abortImportIfInactiveOrIsarClosed(
        isar,
        task,
        transferRequestId,
      )) {
        return;
      }
      if (tagResolutions == null) return;

      final areaConflicts = await dataService.collectAreaConflicts(
        preview,
        selectedIds,
        tagResolutions: tagResolutions,
        mode: ImportPackageMode.lanSync,
      );
      if (await _abortImportIfInactiveOrIsarClosed(
        isar,
        task,
        transferRequestId,
      )) {
        return;
      }
      final areaResolutions = await _resolveSilentImportConflicts<
          AreaConflictGroup, ImportAreaConflictResolution>(
        isar: isar,
        conflicts: areaConflicts,
        keysOf: (conflict) => [
          scopedTagUuidKey(conflict.mapName, conflict.tagUuid),
        ],
        showDialogFn: (conflict, index, total) => showLanAreaConflictDialog(
          context,
          conflict,
          index: index,
          total: total,
        ),
        task: task,
        transferRequestId: transferRequestId,
        cancelDetail: '${task.fileName} · 区域冲突处理已取消',
      );
      if (await _abortImportIfInactiveOrIsarClosed(
        isar,
        task,
        transferRequestId,
      )) {
        return;
      }
      if (areaResolutions == null) return;

      final importResult = await dataService.importFromPreview(
        preview,
        selectedIds,
        tagResolutions: tagResolutions,
        areaResolutions: areaResolutions,
        mode: ImportPackageMode.lanSync,
      );
      if (await _abortImportIfInactiveOrIsarClosed(
        isar,
        task,
        transferRequestId,
      )) {
        return;
      }

      await _completeImportTask(
        task,
        transferRequestId,
        importResult,
        silent: true,
      );
    } catch (e) {
      if (await _abortImportIfInactiveOrIsarClosed(
        isar,
        task,
        transferRequestId,
      )) {
        return;
      }
      await _failImportTask(
        task,
        transferRequestId,
        statusMessage: '静默导入失败: $e',
        historyTitle: '静默导入失败',
        detail: '${task.fileName} · $e',
        snackBarText: '静默导入失败: $e',
      );
    } finally {
      if (_activeImportTransferRequestId == transferRequestId) {
        _activeImportTransferRequestId = null;
      }
    }
  }

  Future<void> _openImportPreview(LanReceivedPackageTask task) async {
    final isar = ref.read(isarProvider);
    final transferRequestId = (task.transferRequestId ?? '').trim();
    try {
      if (await _abortImportPreviewIfUnavailable(
        isar,
        task,
        transferRequestId,
      )) {
        return;
      }
      await MapManagementService.flushRegisteredPendingDeletes(isar);
      if (await _abortImportPreviewIfUnavailable(
        isar,
        task,
        transferRequestId,
      )) {
        return;
      }
      await _beginImportTask(task, transferRequestId);
      if (transferRequestId.isNotEmpty) {
        _activeImportTransferRequestId = transferRequestId;
      }
      if (await _abortImportPreviewIfUnavailable(
        isar,
        task,
        transferRequestId,
      )) {
        return;
      }
      if (!await _ensureImportFileExists(
        isar,
        task,
        transferRequestId,
        missingHistoryTitle: '导入失败',
      )) {
        return;
      }
      if (await _abortImportPreviewIfUnavailable(
        isar,
        task,
        transferRequestId,
      )) {
        return;
      }
      if (!mounted) return;
      String? previewError;
      final importResult = await Navigator.push<String>(
        context,
        MaterialPageRoute(
          builder: (_) => ImportPreviewScreen(
            filePath: task.filePath,
            importMode: ImportPackageMode.lanSync,
            requireTrustedPackage: true,
            onPreviewFailed: (error) => previewError = error,
          ),
        ),
      );

      if (await _abortImportIfInactiveOrIsarClosed(
        isar,
        task,
        transferRequestId,
      )) {
        return;
      }
      if (previewError != null) {
        await _failImportTask(
          task,
          transferRequestId,
          statusMessage: previewError!,
          historyTitle: '导入失败',
          detail: '${task.fileName} · $previewError',
          snackBarText: previewError!,
        );
        return;
      }

      if (importResult == null) {
        await _cancelImportTask(task, transferRequestId, task.fileName);
        return;
      }

      await _completeImportTask(
        task,
        transferRequestId,
        importResult,
        silent: false,
      );
    } catch (e) {
      if (await _abortImportIfInactiveOrIsarClosed(
        isar,
        task,
        transferRequestId,
      )) {
        return;
      }
      await _failImportTask(
        task,
        transferRequestId,
        statusMessage: '导入预览失败: $e',
        historyTitle: '导入失败',
        detail: '${task.fileName} · $e',
        snackBarText: '打开导入预览失败: $e',
      );
    } finally {
      _isAutoOpeningImportPreview = false;
      if (_activeImportTransferRequestId == transferRequestId) {
        _activeImportTransferRequestId = null;
      }
    }
  }

  Future<void> _importPendingTaskManually(LanReceivedPackageTask task) async {
    if (!mounted || _disposed || _isAutoOpeningImportPreview) return;
    final stillPending = _receiveController.tasks.any(
      (item) =>
          item.id == task.id && item.status == LanReceiveTaskStatus.pending,
    );
    if (!stillPending) return;

    _handledImportTaskIds.add(task.id);
    _isAutoOpeningImportPreview = true;
    try {
      if (_silentImportEnabled) {
        await _importTaskSilently(task);
      } else {
        await _openImportPreview(task);
      }
    } finally {
      _isAutoOpeningImportPreview = false;
      _resumePendingReceiveFlowsIfCurrent();
    }
  }

  Future<void> _removePendingTask(String taskId) async {
    if (_isAutoOpeningImportPreview) return;
    final task = _receiveController.tasks
        .where((e) => e.id == taskId && e.status == LanReceiveTaskStatus.pending)
        .cast<LanReceivedPackageTask?>()
        .firstWhere((e) => e != null, orElse: () => null);
    if (task == null) return;
    _handledImportTaskIds.add(task.id);
    final transferRequestId = (task.transferRequestId ?? '').trim();
    await _cancelImportTask(
      task,
      transferRequestId,
      '${task.fileName} · 用户手动移除',
    );
  }

  String _friendlySendErrorBody(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map) {
        final error = (decoded['error'] as String? ?? '').trim();
        if (error == 'unknown_peer') {
          return '请重新配对设备';
        }
      }
    } catch (_) {}
    return body;
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: AppBar(title: const Text('局域网同步')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          LanNoticeBanner(
            backgroundColor: colorScheme.primaryContainer.withValues(
              alpha: 0.6,
            ),
            foregroundColor: colorScheme.onPrimaryContainer,
            icon: Icons.wifi,
            text:
                '该功能仅支持同一网络环境（同一 Wi-Fi / 同一局域网）下的设备互传。请确保双方设备已连接到同一网络，并且网络环境允许设备间通信（部分公共 Wi-Fi 可能有限制）。',
          ),
          const SizedBox(height: 8),
          LanNoticeBanner(
            backgroundColor: colorScheme.secondaryContainer.withValues(
              alpha: 0.45,
            ),
            foregroundColor: colorScheme.onSecondaryContainer,
            icon: Icons.sync_problem_outlined,
            text: '若你是从旧版本升级到当前版本，建议先在设备间执行一次全量同步，统一旧版本遗留的数据状态；完成后再使用增量同步会更稳定。',
          ),
          const SizedBox(height: 12),
          LanSyncSendSection(
            isLoadingLocal: _isLoadingLocal,
            isScanningDevices: _isScanningDevices,
            isSendingAll: _isSendingAll,
            isWaitingForApproval: _isWaitingForApproval,
            sendProgress: _sendProgress,
            sendProgressLabel: _sendProgressLabel,
            sendMode: _sendMode,
            sendScope: _sendScope,
            selectedGrenadesCount: _selectedGrenadesForSend.length,
            scopeSummary: _currentScopeSummary(),
            discoveredDevices: _discoveredDevices,
            onScanDevices: _scanDevices,
            onShowManualSendDialog: _showManualSendDialog,
            onSendModeChanged: (mode) => setState(() {
              _sendMode = mode;
              if (mode == LanSyncMode.incremental &&
                  _sendScope == LanSendScope.grenades) {
                _sendScope = LanSendScope.all;
              }
            }),
            onShowSendModeHelp: _showSendModeHelpDialog,
            onSendScopeChanged: (scope) => setState(() => _sendScope = scope),
            onPickMapForSend: _pickMapForSend,
            onPickGrenadesForSend: _pickGrenadesForSend,
            onSendToHostPort: _sendToHostPort,
          ),
          const SizedBox(height: 12),
          LanSyncReceiveSection(
            receiveController: _receiveController,
            silentImportEnabled: _silentImportEnabled,
            onRefreshLocalIps: () => _receiveController.refreshLocalIps(),
            onToggleReceiveMode: _toggleReceiveMode,
            onSetSilentImportEnabled: _setSilentImportEnabled,
            onRejectIncomingRequest: (requestId) {
              _handledIncomingRequestDialogs.add(requestId);
              _receiveController.rejectIncomingRequest(
                requestId,
                message: '接收方拒绝',
              );
            },
            onApproveIncomingRequest: (requestId) {
              _handledIncomingRequestDialogs.add(requestId);
              _receiveController.approveIncomingRequest(requestId);
            },
            onImportPendingTask: _importPendingTaskManually,
            onRemovePendingTask: _removePendingTask,
          ),
        ],
      ),
    );
  }
}
