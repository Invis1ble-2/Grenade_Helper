part of '../lan_sync_screen.dart';

extension _LanSyncSendActions on _LanSyncScreenState {
  Future<void> _scanDevicesBySubnet() async {
    if (_isScanningDevices || _disposed) return;
    var scanAborted = false;
    void Function()? abortScanClient;
    _activeDiscoveryAbort = () {
      scanAborted = true;
      abortScanClient?.call();
    };
    _rebuild(() => _isScanningDevices = true);
    try {
      await _receiveController.refreshLocalIps();
      if (!mounted || _disposed || scanAborted) return;
      final localIps = _receiveController.localIps;
      if (localIps.isEmpty) {
        if (_discoveredDevices.isNotEmpty) {
          _rebuild(() => _discoveredDevices = const []);
        }
        _showLanSnackBar(
          '未获取到本机局域网 IP，无法进行网段探测',
          duration: const Duration(seconds: 1),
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
      _rebuild(() => _discoveredDevices = results);
      await _appendHistory(
        category: 'system',
        title: '网段探测完成',
        detail: '发现 ${results.length} 台设备（默认端口 39527）',
        success: true,
      );
      if (!mounted || _disposed || scanAborted) return;
      _showLanSnackBar(
        '发现 ${results.length} 台设备',
        duration: const Duration(seconds: 1),
      );
    } catch (e) {
      if (_disposed || scanAborted) return;
      await _appendHistory(
        category: 'system',
        title: '网段探测失败',
        detail: '$e',
        success: false,
      );
      _showLanSnackBar(
        '网段探测失败: $e',
        backgroundColor: Colors.red,
        duration: const Duration(seconds: 1),
      );
    } finally {
      _activeDiscoveryAbort = null;
      if (mounted) {
        _rebuild(() => _isScanningDevices = false);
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
    if (mounted) _rebuild();
    await _sendAllToTarget();
  }

  Future<void> _showSendModeHelpDialog() {
    return _sendDialogLock.run(context, () async {
      try {
        await showLanSendModeHelpDialog(context);
      } finally {
        _resumePendingReceiveFlowsIfCurrent();
      }
    });
  }

  Future<void> _showManualSendDialog() async {
    (String, int)? result;
    final opened = await _sendDialogLock.run(context, () async {
      result = await showLanManualSendDialog(
        context,
        initialHost: _targetHostController.text,
        initialPort: _targetPortController.text,
      );
      return true;
    });
    if (opened != true) return;
    try {
      if (!mounted || _disposed || result == null) return;
      await _sendToHostPort(result!.$1, result!.$2);
    } finally {
      _resumePendingReceiveFlowsIfCurrent();
    }
  }

  Future<void> _pickMapForSend() {
    final isar = ref.read(isarProvider);
    return _sendDialogLock.run(
      context,
      () async {
        try {
          await MapManagementService.flushRegisteredPendingDeletes(isar);
          if (!mounted || !_isAlive(isar) || !context.isCurrentRoute) {
            return;
          }
          final maps = isar.gameMaps.where().findAllSync();
          if (maps.isEmpty) {
            _showLanSnackBar('当前没有地图数据');
            return;
          }
          final selected = await showLanMapPickerDialog(context, maps);
          if (selected == null || !mounted || !isar.isOpen) return;
          _rebuild(() {
            _selectedMapForSend = selected;
            _sendScope = LanSendScope.map;
          });
        } finally {
          _resumePendingReceiveFlowsIfCurrent();
        }
      },
      extraCanOpen: () => isar.isOpen,
    );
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
    _rebuild(() {
      _selectedMapForSend = liveMap;
      _selectedGrenadesForSend = liveGrenades;
    });
  }

  Future<void> _pickGrenadesForSend() {
    final isar = ref.read(isarProvider);
    return _sendDialogLock.run(
      context,
      () async {
        try {
          await MapManagementService.flushRegisteredPendingDeletes(isar);
          if (!mounted || !_isAlive(isar) || !context.isCurrentRoute) {
            return;
          }
          final allGrenades = isar.grenades.where().findAllSync()
            ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
          if (allGrenades.isEmpty) {
            _refreshSelectedSendTargets(isar);
            _showLanSnackBar('当前没有道具数据');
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
          _rebuild(() {
            _selectedGrenadesForSend = liveGrenades;
            _sendScope = LanSendScope.grenades;
          });
        } finally {
          _resumePendingReceiveFlowsIfCurrent();
        }
      },
      extraCanOpen: () => isar.isOpen,
    );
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

  String _resolvePeerNodeId(String host, int port) {
    for (final d in _discoveredDevices) {
      if (d.host.trim() == host.trim() && d.port == port) {
        final nodeId = d.nodeId.trim();
        if (nodeId.isNotEmpty) return nodeId;
      }
    }
    return '$host:$port';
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

  Future<({bool matched, String? failureMessage})?> _pollTransferRequestStatus({
    required Isar isar,
    required String host,
    required int port,
    required String requestId,
    required Duration timeout,
    required String successStatus,
    required Set<String> failureStatuses,
    String? expiredFallbackMessage,
  }) async {
    var pollErrors = 0;
    final deadline = DateTime.now().add(timeout);
    while (_isAlive(isar) && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 700));
      if (!_isAlive(isar)) return null;
      final LanSyncTransferRequestResponse statusResp;
      try {
        statusResp = await LanSyncTransferClient.getTransferRequestStatus(
          host: host,
          port: port,
          requestId: requestId,
        );
        pollErrors = 0;
      } catch (_) {
        pollErrors++;
        if (pollErrors >= 5) rethrow;
        continue;
      }
      if (!_isAlive(isar)) return null;
      if (statusResp.statusCode == HttpStatus.notFound) {
        final msg = (statusResp.message ?? '').trim();
        return (
          matched: false,
          failureMessage: msg.isNotEmpty ? msg : '传输请求已失效或不存在',
        );
      }
      if (!statusResp.ok) continue;
      if (statusResp.status == successStatus) {
        return (matched: true, failureMessage: null);
      }
      if (failureStatuses.contains(statusResp.status)) {
        final msg = (statusResp.message ?? '').trim();
        final fallback =
            statusResp.status == LanIncomingTransferRequestStatus.expired.name
                ? expiredFallbackMessage
                : null;
        return (
          matched: false,
          failureMessage: msg.isNotEmpty ? msg : fallback,
        );
      }
    }
    if (!_isAlive(isar)) return null;
    return (matched: false, failureMessage: null);
  }

  Future<void> _sendAllToTarget() async {
    if (_isSendingAll || !mounted || _disposed) return;
    final originalHost = _targetHostController.text.trim();
    final port = _parsedTargetPort;
    if (originalHost.isEmpty || port == null || port <= 0 || port > 65535) {
      _showLanSnackBar(
        '请输入有效的目标 IP/主机和端口',
        backgroundColor: Colors.orange,
      );
      return;
    }

    final isar = ref.read(isarProvider);
    if (!isar.isOpen) return;
    await MapManagementService.flushRegisteredPendingDeletes(isar);
    if (!_isAlive(isar) || _isSendingAll) return;
    final sendMode = _sendMode;
    final sendScope = _sendScope;
    _refreshSelectedSendTargets(isar);
    final selectedMap = _selectedMapForSend;
    final selectedGrenades = _selectedGrenadesForSend;

    if (sendScope == LanSendScope.map && selectedMap == null) {
      _showLanSnackBar(
        '请先选择地图',
        backgroundColor: Colors.orange,
        duration: const Duration(seconds: 1),
      );
      return;
    }
    if (sendScope == LanSendScope.grenades && selectedGrenades.isEmpty) {
      _showLanSnackBar(
        '请先选择道具',
        backgroundColor: Colors.orange,
        duration: const Duration(seconds: 1),
      );
      return;
    }
    if (sendMode == LanSyncMode.incremental &&
        sendScope == LanSendScope.grenades) {
      _showLanSnackBar(
        '增量模式第一版暂不支持按道具发送',
        backgroundColor: Colors.orange,
      );
      return;
    }

    final scopeSummary = _formatScopeSummary(
      sendScope: sendScope,
      selectedMap: selectedMap,
      selectedGrenades: selectedGrenades,
    );

    _rebuild(() {
      _isSendingAll = true;
      _isWaitingForApproval = false;
      _sendProgress = null;
      _sendProgressLabel = '';
    });
    String? packagePath;
    LanSyncCancelToken? uploadCancelToken;
    try {
      final dataService = DataService(isar);
      final scopeMapKeys = resolveLanScopeMapKeysFor(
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
        if (!_isAlive(isar)) return;
        final localEntityTombstones = await _localStore.loadEntityTombstones();
        if (!_isAlive(isar)) return;
        for (final rawName in [
          ...localGrenadeTombstones.values.map((e) => e.mapName),
          ...localEntityTombstones.values.map((e) => e.mapName),
        ]) {
          final mapName = rawName.trim();
          final norm = normalizeMapNameKey(mapName);
          if (mapName.isNotEmpty && seenScopeNorms.add(norm)) {
            scopeMapKeys.add(mapName);
          }
        }
      }
      final scopeMapList = scopeMapKeys.toList(growable: false);
      final peerNodeId = _resolvePeerNodeId(originalHost, port);
      final host = await resolveConnectableHost(originalHost);
      if (!_isAlive(isar)) return;

      IncrementalSyncPayload? incremental;
      if (sendMode == LanSyncMode.incremental) {
        if (scopeMapList.isEmpty) {
          if (!_isAlive(isar)) return;
          _showLanSnackBar(
            '无法识别当前范围对应的地图，请先检查范围选择',
            backgroundColor: Colors.orange,
          );
          return;
        }
        incremental = await prepareLanIncrementalSyncPayload(
          dataService: dataService,
          localStore: _localStore,
          sendScope: sendScope,
          host: host,
          port: port,
          scopeMapKeys: scopeMapKeys,
          scopeMapList: scopeMapList,
          senderNodeId: _receiveController.localNodeId,
          peerNodeId: peerNodeId,
        );
        if (!_isAlive(isar)) return;
        if (incremental.isEmpty) {
          _showLanSnackBar('当前范围没有可同步的增量变更');
          return;
        }
      }

      packagePath = await buildLanSyncPackageForSend(
        dataService: dataService,
        sendMode: sendMode,
        sendScope: sendScope,
        selectedMap: selectedMap,
        selectedGrenades: selectedGrenades,
        scopeMapKeys: scopeMapKeys,
        incremental: incremental,
      );
      if (!_isAlive(isar)) return;

      final pkgFile = File(packagePath);
      final fileName = pkgFile.uri.pathSegments.isEmpty
          ? 'lan_sync_data.cs2pkg'
          : pkgFile.uri.pathSegments.last;
      final fileSize = await pkgFile.length();
      if (!_isAlive(isar)) return;
      final syncEnvelopeId = 'env_${DateTime.now().microsecondsSinceEpoch}';
      if (mounted) {
        _rebuild(() {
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
      if (!_isAlive(isar)) return;
      if (!reqResp.ok || reqResp.requestId.trim().isEmpty) {
        throw StateError(
          '发送请求失败（HTTP ${reqResp.statusCode}）: ${_friendlySendErrorBody(reqResp.body)}',
        );
      }

      final requestId = reqResp.requestId.trim();
      final approvalResult = await _pollTransferRequestStatus(
        isar: isar,
        host: host,
        port: port,
        requestId: requestId,
        timeout: const Duration(minutes: 2),
        successStatus: LanIncomingTransferRequestStatus.approved.name,
        failureStatuses: {
          LanIncomingTransferRequestStatus.rejected.name,
          LanIncomingTransferRequestStatus.expired.name,
        },
        expiredFallbackMessage: '传输请求已过期',
      );
      if (approvalResult == null) return;
      if (!approvalResult.matched) {
        throw StateError(
          approvalResult.failureMessage?.isNotEmpty == true
              ? approvalResult.failureMessage!
              : '接收方未同意传输',
        );
      }

      if (mounted) {
        _rebuild(() {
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
          _rebuild(() {
            _sendProgress = total <= 0 ? null : (sent / total).clamp(0.0, 1.0);
            _sendProgressLabel =
                '传输中 ${formatLanBytes(sent)} / ${formatLanBytes(total)}';
          });
        },
      );
      if (!_isAlive(isar)) return;

      if (!response.isSuccess) {
        throw StateError(
          '发送失败（HTTP ${response.statusCode}）: ${_friendlySendErrorBody(response.body)}',
        );
      }

      if (mounted) {
        _rebuild(() {
          _sendProgress = 1;
          _sendProgressLabel = '上传完成，等待对方导入...';
        });
      }

      final importResult = await _pollTransferRequestStatus(
        isar: isar,
        host: host,
        port: port,
        requestId: requestId,
        timeout: const Duration(minutes: 5),
        successStatus: LanIncomingTransferRequestStatus.imported.name,
        failureStatuses: {
          LanIncomingTransferRequestStatus.importFailed.name,
          LanIncomingTransferRequestStatus.importCancelled.name,
          LanIncomingTransferRequestStatus.rejected.name,
          LanIncomingTransferRequestStatus.expired.name,
        },
      );
      if (importResult == null) return;
      if (!importResult.matched) {
        throw StateError(
          importResult.failureMessage?.isNotEmpty == true
              ? importResult.failureMessage!
              : '对方尚未完成导入确认，请稍后重试',
        );
      }

      await _localStore.cleanupSyncTombstones();
      if (!_isAlive(isar)) return;

      await _appendHistory(
        category: 'send',
        title: '发送成功',
        detail:
            '$originalHost -> $host:$port · $scopeSummary · ${sendMode == LanSyncMode.incremental ? "增量" : "全量"}',
        success: true,
      );

      _showLanSnackBar(
        sendMode == LanSyncMode.incremental
            ? '增量同步完成（已收到导入确认）'
            : '全量同步完成（已收到导入确认）',
        backgroundColor: Colors.green,
        duration: const Duration(seconds: 1),
      );
    } catch (e) {
      if (!isar.isOpen) return;
      await _appendHistory(
        category: 'send',
        title: '发送失败',
        detail: '$originalHost:$port · $scopeSummary · $e',
        success: false,
      );
      _showLanSnackBar(
        '发送失败: $e',
        backgroundColor: Colors.red,
        duration: const Duration(seconds: 1),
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
        _rebuild(() {
          _isSendingAll = false;
          _isWaitingForApproval = false;
          _sendProgress = null;
          _sendProgressLabel = '';
        });
      }
    }
  }
}
