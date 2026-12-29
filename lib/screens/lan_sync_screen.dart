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
import '../services/lan_sync/lan_sync_discovery_service.dart';
import '../services/lan_sync/lan_sync_incremental_packager.dart';
import '../services/lan_sync/lan_sync_local_store.dart';
import '../services/lan_sync/lan_sync_receive_controller.dart';
import '../services/lan_sync/lan_sync_transfer_client.dart';
import '../services/map_management_service.dart';
import '../utils/dialog_route_guards.dart';
import 'import_preview_screen.dart';
import 'lan_sync/lan_sync_conflict_dialogs.dart';
import 'lan_sync/lan_sync_grenade_picker_screen.dart';
import 'lan_sync/lan_sync_receive_sections.dart';
import 'lan_sync/lan_sync_send_sections.dart';
import 'lan_sync/lan_sync_shared.dart';

part 'lan_sync/lan_sync_send_actions_part.dart';
part 'lan_sync/lan_sync_receive_actions_part.dart';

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
      shouldSendIncrementalMap(local, remote);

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
  final Set<String> _manualPreviewTaskIds = <String>{};
  Timer? _incomingExpireTimer;
  bool _isShowingApprovalDialog = false;
  String? _activeApprovalDialogRequestId;
  DialogRoute<bool>? _activeApprovalDialogRoute;
  NavigatorState? _activeApprovalDialogNavigator;
  LanSyncCancelToken? _activeUploadCancelToken;
  void Function()? _activeDiscoveryAbort;
  String? _activeImportTransferRequestId;
  bool _isAutoOpeningImportPreview = false;
  final RouteContextLock _sendDialogLock = RouteContextLock();
  bool _silentImportEnabled = false;
  int _silentImportEpoch = 0;
  bool _disposed = false;

  void _rebuild([VoidCallback? fn]) => setState(fn ?? () {});

  bool _isAlive(Isar isar) => mounted && !_disposed && isar.isOpen;

  void _showLanSnackBar(
    String message, {
    Color? backgroundColor,
    Duration? duration,
  }) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: backgroundColor,
        duration: duration ?? const Duration(milliseconds: 4000),
      ),
    );
  }

  void _clearActiveApprovalDialogTracking({bool clearShowing = false}) {
    _activeApprovalDialogRoute = null;
    _activeApprovalDialogNavigator = null;
    _activeApprovalDialogRequestId = null;
    if (clearShowing) {
      _isShowingApprovalDialog = false;
    }
  }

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
      unawaited(_scanDevicesBySubnet());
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
            onScanDevices: _scanDevicesBySubnet,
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
