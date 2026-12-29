part of '../grenade_detail_screen.dart';

extension _GrenadeDetailStepMediaActions on _GrenadeDetailScreenState {
  Future<void> _focusStep(GrenadeStep step) async {
    final epoch = ++_focusStepEpoch;
    final target = _stepKeys[step.id]?.currentContext;
    if (target != null) {
      await Scrollable.ensureVisible(
        target,
        duration: AppMotion.panel,
        curve: AppMotion.enter,
        alignment: 0.08,
      );
      return;
    }
    if (!_stepScrollController.hasClients) return;
    final steps = _sortedSteps();
    final targetIndex = steps.indexWhere((s) => s.id == step.id);
    if (targetIndex < 0) return;

    // 先依据步骤下标比例预跳定位，再分段逼近直至目标卡片进入构建范围
    final initialPos = _stepScrollController.position;
    final ratio = steps.length <= 1 ? 0.0 : targetIndex / (steps.length - 1);
    final estimatedOffset = (initialPos.maxScrollExtent * ratio)
        .clamp(initialPos.minScrollExtent, initialPos.maxScrollExtent);
    if ((estimatedOffset - initialPos.pixels).abs() > 1.0) {
      _stepScrollController.jumpTo(estimatedOffset);
      WidgetsBinding.instance.scheduleFrame();
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || epoch != _focusStepEpoch) return;
    }

    const maxScrollAttempts = 40;
    for (var attempt = 0; attempt < maxScrollAttempts; attempt++) {
      final currentTarget = _stepKeys[step.id]?.currentContext;
      if (currentTarget != null && currentTarget.mounted) {
        await Scrollable.ensureVisible(
          currentTarget,
          duration: AppMotion.panel,
          curve: AppMotion.enter,
          alignment: 0.08,
        );
        return;
      }
      if (!_stepScrollController.hasClients) return;
      final currentPos = _stepScrollController.position;
      int? minVisibleIndex;
      for (var i = 0; i < steps.length; i++) {
        if (_stepKeys[steps[i].id]?.currentContext != null) {
          minVisibleIndex = i;
          break;
        }
      }
      final stepDelta = currentPos.viewportDimension * 0.75;
      final moveUp = minVisibleIndex != null && targetIndex < minVisibleIndex;
      final rawNext = moveUp
          ? currentPos.pixels - stepDelta
          : currentPos.pixels + stepDelta;
      final nextOffset =
          rawNext.clamp(currentPos.minScrollExtent, currentPos.maxScrollExtent);
      if ((nextOffset - currentPos.pixels).abs() <= 0.5) {
        break;
      }
      _stepScrollController.jumpTo(nextOffset);
      WidgetsBinding.instance.scheduleFrame();
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || epoch != _focusStepEpoch) return;
    }

    final finalTarget = _stepKeys[step.id]?.currentContext;
    if (finalTarget != null && finalTarget.mounted) {
      await Scrollable.ensureVisible(
        finalTarget,
        duration: AppMotion.panel,
        curve: AppMotion.enter,
        alignment: 0.08,
      );
    }
  }

  Future<void> _viewImpactPoint() {
    return _runPointOrAreaRoute((actionEpoch, layer) async {
      final isWallbang = grenade!.type == GrenadeType.wallbang;
      final hasTargetPoint = isWallbang
          ? hasValidWallbangLine(grenade!)
          : hasValidImpactPoint(grenade!);
      await Navigator.push<void>(
        context,
        MaterialPageRoute(
          builder: (_) => ImpactPointPickerScreen(
            grenadeId: grenade!.id,
            initialX: hasTargetPoint ? grenade!.impactXRatio : null,
            initialY: hasTargetPoint ? grenade!.impactYRatio : null,
            throwX: grenade!.xRatio,
            throwY: grenade!.yRatio,
            layerId: layer.id,
            readOnly: true,
            existingStrokes: isWallbang ? null : grenade!.impactAreaStrokes,
            grenadeType: grenade!.type,
            wallbangLineMode: isWallbang,
          ),
        ),
      );
    });
  }

  Future<void> _pickThrowPoint() {
    if (grenade?.impactXRatio == null || grenade?.impactYRatio == null) {
      return Future<void>.value();
    }
    return _runPointOrAreaRoute((actionEpoch, layer) async {
      final result = await Navigator.push<Offset>(
        context,
        MaterialPageRoute(
          builder: (_) => ImpactPointPickerScreen(
            grenadeId: grenade!.id,
            initialX: grenade!.impactXRatio,
            initialY: grenade!.impactYRatio,
            throwX: grenade!.xRatio,
            throwY: grenade!.yRatio,
            layerId: layer.id,
            grenadeType: grenade!.type,
            pickThrowPoint: true,
          ),
        ),
      );
      if (result == null || _isPageActionCancelled) return;
      if ((result.dx - grenade!.xRatio).abs() <= 1e-9 &&
          (result.dy - grenade!.yRatio).abs() <= 1e-9) {
        return;
      }

      final updated = await _mutateGrenadeFields((target) {
        target.xRatio = result.dx;
        target.yRatio = result.dy;
      });
      if (!updated || _isPageActionCancelled) return;
      await _loadData(resetTitle: false);
      sendOverlayCommand('reload_data');
      _showSnackBar('✓ 投掷点已设置', backgroundColor: Colors.green);
    });
  }

  Future<void> _pickImpactPoint() {
    return _runPointOrAreaRoute((actionEpoch, layer) async {
      final isWallbang = grenade!.type == GrenadeType.wallbang;
      final hasTargetPoint = isWallbang
          ? hasValidWallbangLine(grenade!)
          : hasValidImpactPoint(grenade!);

      final result = await Navigator.push<Offset>(
        context,
        MaterialPageRoute(
          builder: (_) => ImpactPointPickerScreen(
            grenadeId: grenade!.id,
            initialX: hasTargetPoint ? grenade!.impactXRatio : null,
            initialY: hasTargetPoint ? grenade!.impactYRatio : null,
            throwX: grenade!.xRatio,
            throwY: grenade!.yRatio,
            layerId: layer.id,
            grenadeType: grenade!.type,
            wallbangLineMode: isWallbang,
          ),
        ),
      );

      if (result == null || _isPageActionCancelled) return;
      final updated = await _updateImpactPoint(result.dx, result.dy);
      if (!updated || _isDeleting) return;
      _showSnackBar(
        isWallbang ? '✓ 穿线方位已设置' : '✓ 爆点已设置',
        backgroundColor: Colors.green,
      );
    });
  }

  Future<void> _drawImpactArea() {
    return _runPointOrAreaRoute((actionEpoch, layer) async {
      final result = await Navigator.push<Map<String, dynamic>>(
        context,
        MaterialPageRoute(
          builder: (_) => AreaDrawScreen.impactArea(
            layer: layer,
            impactX: grenade!.impactXRatio,
            impactY: grenade!.impactYRatio,
            existingStrokes: grenade!.impactAreaStrokes,
            grenadeType: grenade!.type,
          ),
        ),
      );

      if (result == null ||
          !result.containsKey('strokes') ||
          _isPageActionCancelled) {
        return;
      }
      final newStrokes = result['strokes'] as String?;
      final normalizedNew =
          (newStrokes == null || newStrokes.isEmpty) ? null : newStrokes;
      final normalizedOld = (grenade!.impactAreaStrokes == null ||
              grenade!.impactAreaStrokes!.isEmpty)
          ? null
          : grenade!.impactAreaStrokes;
      if (normalizedNew == normalizedOld) {
        return;
      }
      final updated = await _mutateGrenadeFields((target) {
        target.impactAreaStrokes = newStrokes;
      });
      if (!updated) {
        if (mounted && !_isDeleting && _isar.isOpen) {
          await _loadData(resetTitle: false);
        }
        return;
      }
      if (!mounted || _isDeleting || !_isar.isOpen) return;
      await _loadData(resetTitle: false);
      sendOverlayCommand('reload_data');
      if (_isDeleting) return;
      _showSnackBar('✓ 爆点区域已保存', backgroundColor: Colors.green);
    });
  }

  Future<void> _startAddStep() async {
    if (_isAddingStep || !_canStartMediaOrRouteAction) return;
    _isAddingStep = true;
    try {
      var title = '';
      var description = '';
      while (true) {
        if (!mounted || !_canStartMediaOrRouteAction) return;
        final actionEpoch = _routeActionEpoch;
        final result = await showAddStepBottomSheet(
          context,
          initialTitle: title,
          initialDescription: description,
        );
        if (result == null ||
            _isRouteActionStale(actionEpoch) ||
            !_canStartMediaOrRouteAction) {
          return;
        }
        title = result.title;
        description = result.description;
        switch (result.action) {
          case AddStepAction.textOnly:
            await _saveStep(title, description, actionEpoch: actionEpoch);
            return;
          case AddStepAction.withImage:
            final saved = await _pickMediaForNewStep(title, description, true);
            if (saved || !_canStartMediaOrRouteAction) return;
          case AddStepAction.withVideo:
            final saved = await _pickMediaForNewStep(title, description, false);
            if (saved || !_canStartMediaOrRouteAction) return;
        }
      }
    } finally {
      _isAddingStep = false;
    }
  }

  Future<bool> _attachStepMediaInTxn(
    GrenadeStep targetStep,
    StepMedia media,
  ) async {
    await _isar.stepMedias.put(media);
    if (!_isar.isOpen) return false;
    media.step.value = targetStep;
    await media.step.save();
    if (!_isar.isOpen) return false;
    targetStep.medias.add(media);
    await targetStep.medias.save();
    return _isar.isOpen;
  }

  Future<bool> _commitWithMediaCleanup({
    required String? mediaPath,
    required Future<bool> Function() writeTxn,
  }) async {
    var saved = false;
    try {
      saved = (await _runTrackedWriteTxn<bool>(writeTxn)) == true;
    } catch (_) {
      if (mediaPath != null) {
        await DataService.deleteMediaFile(mediaPath);
      }
      if (!_isar.isOpen) return false;
      rethrow;
    }
    if (!saved && mediaPath != null) {
      await DataService.deleteMediaFile(mediaPath);
    }
    return saved;
  }

  Future<void> _saveStep(
    String title,
    String desc, {
    String? mediaPath,
    int? mediaType,
    int? actionEpoch,
  }) async {
    final effectiveEpoch = actionEpoch ?? _routeActionEpoch;
    await _waitForPendingDeleteConfirm();
    final currentGrenade = grenade;
    if (_isRouteActionStale(effectiveEpoch) || currentGrenade == null) {
      if (mediaPath != null) {
        await DataService.deleteMediaFile(mediaPath);
      }
      return;
    }
    final sorted = _sortedSteps();
    final nextStepIndex = sorted.isEmpty ? 0 : sorted.last.stepIndex + 1;
    final step = GrenadeStep(
      title: title,
      description: desc,
      stepIndex: nextStepIndex,
    );
    final now = DateTime.now();
    DateTime? savedUpdatedAt;

    final saved = await _commitWithMediaCleanup(
      mediaPath: mediaPath,
      writeTxn: () async {
        if (!_isar.isOpen || _isRouteActionStale(effectiveEpoch)) {
          return false;
        }
        final freshGrenade = await _isar.grenades.get(currentGrenade.id);
        if (!_isar.isOpen || freshGrenade == null) return false;
        await _isar.grenadeSteps.put(step);
        if (!_isar.isOpen) return false;
        step.grenade.value = freshGrenade;
        await step.grenade.save();
        if (!_isar.isOpen) return false;

        if (mediaPath != null && mediaType != null) {
          final media = StepMedia(
            localPath: mediaPath,
            type: mediaType,
            sortOrder: 0,
          );
          if (!await _attachStepMediaInTxn(step, media)) return false;
        }

        freshGrenade.steps.add(step);
        await freshGrenade.steps.save();
        if (!_isar.isOpen) return false;
        savedUpdatedAt = await _touchGrenadeInTxn(freshGrenade.id, now);
        return _isar.isOpen;
      },
    );
    if (!saved || _isRouteActionStale(effectiveEpoch) || grenade == null) {
      return;
    }
    await _applyLocalEditAndRefresh(currentGrenade, savedUpdatedAt ?? now);
  }

  Future<bool> _pickMediaForNewStep(
    String title,
    String desc,
    bool isImage,
  ) async {
    final actionEpoch = _routeActionEpoch;
    final result = await _runExclusiveMediaOrRouteAction<bool>(() async {
      final dataPath = _isar.directory ?? '';
      final path = await pickAndProcessDetailMedia(
        context,
        dataPath: dataPath,
        isImage: isImage,
        isCancelled: () => _isRouteActionStale(actionEpoch),
      );
      if (path == null) return false;
      await _waitForPendingDeleteConfirm();
      if (_isRouteActionStale(actionEpoch)) {
        await DataService.deleteMediaFile(path);
        return true;
      }
      await _saveStep(
        title,
        desc,
        mediaPath: path,
        mediaType: isImage ? MediaType.image : MediaType.video,
        actionEpoch: actionEpoch,
      );
      return true;
    });
    return result ?? false;
  }

  Future<void> _appendMediaToStep(GrenadeStep step, bool isImage) async {
    if (_isAddingStep || !_canStartMediaOrRouteAction) return;
    await _runExclusiveMediaOrRouteAction(
      stepId: step.id,
      () async {
        final actionEpoch = _routeActionEpoch;
        final path = await pickAndProcessDetailMedia(
          context,
          dataPath: _isar.directory ?? '',
          isImage: isImage,
          isCancelled: () => _isRouteActionStale(actionEpoch),
        );
        if (path == null) return;
        await _waitForPendingDeleteConfirm();
        final currentGrenade = grenade;
        if (_isRouteActionStale(actionEpoch) || currentGrenade == null) {
          await DataService.deleteMediaFile(path);
          return;
        }

        final maxSortOrder = step.medias.isEmpty
            ? -1
            : step.medias
                .toList()
                .map((m) => m.sortOrder)
                .reduce((a, b) => a > b ? a : b);
        final media = StepMedia(
          localPath: path,
          type: isImage ? MediaType.image : MediaType.video,
          sortOrder: maxSortOrder + 1,
        );
        final now = DateTime.now();
        DateTime? savedUpdatedAt;
        final saved = await _commitWithMediaCleanup(
          mediaPath: path,
          writeTxn: () async {
            if (!_isar.isOpen || _isRouteActionStale(actionEpoch)) {
              return false;
            }
            final freshStep = await _isar.grenadeSteps.get(step.id);
            final freshGrenade = await _isar.grenades.get(currentGrenade.id);
            if (!_isar.isOpen || freshStep == null || freshGrenade == null) {
              return false;
            }
            if (!await _attachStepMediaInTxn(freshStep, media)) return false;
            savedUpdatedAt = await _touchGrenadeInTxn(freshGrenade.id, now);
            return _isar.isOpen;
          },
        );
        if (!saved || _isRouteActionStale(actionEpoch) || grenade == null) {
          return;
        }
        await _applyLocalEditAndRefresh(currentGrenade, savedUpdatedAt ?? now);
      },
    );
  }

  Future<void> _editStep(GrenadeStep step) async {
    if (_isAddingStep) return;
    await _runExclusiveMediaOrRouteAction(
      stepId: step.id,
      () async {
        final actionEpoch = _routeActionEpoch;
        final result = await showEditStepBottomSheet(
          context,
          initialTitle: step.title,
          initialDescription: step.description,
        );
        if (result == null || _isRouteActionStale(actionEpoch)) return;
        if (result.title == step.title &&
            result.description == step.description) {
          return;
        }
        await _waitForPendingDeleteConfirm();
        if (_isRouteActionStale(actionEpoch)) return;

        final currentGrenade = grenade;
        final now = DateTime.now();
        DateTime? savedUpdatedAt;
        final committed = await _runTrackedWriteTxn<bool>(() async {
          if (!_isar.isOpen || _isRouteActionStale(actionEpoch)) return false;
          final freshStep = await _isar.grenadeSteps.get(step.id);
          if (!_isar.isOpen || freshStep == null) return false;
          freshStep.title = result.title;
          freshStep.description = result.description;
          await _isar.grenadeSteps.put(freshStep);
          if (!_isar.isOpen) return false;
          if (currentGrenade != null) {
            savedUpdatedAt = await _touchGrenadeInTxn(currentGrenade.id, now);
          }
          return _isar.isOpen;
        });
        if (committed != true || _isRouteActionStale(actionEpoch)) return;
        step.title = result.title;
        step.description = result.description;
        await _applyLocalEditAndRefresh(currentGrenade, savedUpdatedAt ?? now);
        if (_isPageActionCancelled || _isHandlingPop) return;
        _showSnackBar('步骤已更新', duration: const Duration(milliseconds: 800));
      },
    );
  }

  Future<void> _editImage(StepMedia media, {int? stepId}) async {
    if (_isAddingStep) return;
    final targetStepId = stepId ?? media.step.value?.id;
    await _runExclusiveMediaOrRouteAction(
      stepId: targetStepId,
      () async {
        final pageRoute = ModalRoute.of(context);
        bool isCommitAborted() =>
            _isPageActionCancelled ||
            (pageRoute != null && !pageRoute.isActive);
        bool isPrePushAborted() =>
            _isDeleting || !_isCurrentDetailRoute || isCommitAborted();
        final updated = await editDetailStepImage(
          context,
          isar: _isar,
          grenade: grenade!,
          media: media,
          isCancelled: isPrePushAborted,
          isCommitCancelled: isCommitAborted,
          onCommitted: () async {
            if (!_isar.isOpen) return;
            await _markAsLocallyEdited();
            sendOverlayCommand('reload_data');
          },
        );
        if (!updated || !mounted || _isDeleting || !_isar.isOpen) return;
        await _loadData(resetTitle: false);
        _showSnackBar('图片已更新', duration: const Duration(milliseconds: 800));
      },
    );
  }

  Future<void> _confirmAndDeleteChild({
    required int? stepId,
    required String title,
    required String content,
    required Future<void> Function(DataService dataService) performDelete,
    VoidCallback? onAfterDelete,
  }) async {
    if (_isAddingStep) return;
    await _runExclusiveMediaOrRouteAction(
      stepId: stepId,
      () async {
        final actionEpoch = _routeActionEpoch;
        final confirm = await showDetailDeleteConfirmDialog(
          context,
          title: title,
          content: content,
        );
        if (confirm != true || _isRouteActionStale(actionEpoch)) return;
        if (!_isar.isOpen) return;
        try {
          await performDelete(DataService(_isar));
        } on IsarError catch (e) {
          if (!isClosedIsarError(e, _isar)) rethrow;
          return;
        }
        if (_isPageActionCancelled) return;
        onAfterDelete?.call();
        await _markAsLocallyEdited();
        if (_isPageActionCancelled) return;
        sendOverlayCommand('reload_data');
        await _loadData(resetTitle: false);
      },
    );
  }

  Future<void> _confirmDeleteMedia(StepMedia media, {int? stepId}) =>
      _confirmAndDeleteChild(
        stepId: stepId ?? media.step.value?.id,
        title: '确认删除',
        content: media.type == MediaType.image ? '确定要删除这张图片吗？' : '确定要删除这个视频吗？',
        performDelete: (dataService) => dataService.deleteStepMedia(media),
      );

  Future<void> _deleteStep(GrenadeStep step) => _confirmAndDeleteChild(
        stepId: step.id,
        title: '删除步骤',
        content: '确定要删除这个步骤及其关联媒体文件吗？',
        performDelete: (dataService) => dataService.deleteStep(step),
        onAfterDelete: () => _stepKeys.remove(step.id),
      );

  Future<void> _swapMediaOrder(
    GrenadeStep step,
    int fromIndex,
    int toIndex,
  ) async {
    if (_isDeleting ||
        _isDeleteConfirmOpen ||
        _busyStepIds.contains(step.id) ||
        !_isar.isOpen) {
      return;
    }
    _busyStepIds.add(step.id);
    try {
      final mediaList = step.medias.toList()
        ..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));

      if (fromIndex < 0 ||
          fromIndex >= mediaList.length ||
          toIndex < 0 ||
          toIndex >= mediaList.length ||
          fromIndex == toIndex) {
        return;
      }

      // 存在重复或等值 sortOrder 时按当前排序重赋连续索引，保证交换必生效
      final seenOrders = <int>{};
      var hasDuplicateOrder = false;
      for (final media in mediaList) {
        if (!seenOrders.add(media.sortOrder)) {
          hasDuplicateOrder = true;
          break;
        }
      }

      final fromMedia = mediaList[fromIndex];
      final toMedia = mediaList[toIndex];
      final needNormalize =
          hasDuplicateOrder || fromMedia.sortOrder == toMedia.sortOrder;
      final newOrders = needNormalize
          ? List<int>.generate(mediaList.length, (i) => i)
          : mediaList.map((m) => m.sortOrder).toList();
      final tempOrder = newOrders[fromIndex];
      newOrders[fromIndex] = newOrders[toIndex];
      newOrders[toIndex] = tempOrder;

      final updatedEntries = <(StepMedia, int)>[
        if (needNormalize)
          for (int i = 0; i < mediaList.length; i++)
            (mediaList[i], newOrders[i])
        else ...[
          (fromMedia, newOrders[fromIndex]),
          (toMedia, newOrders[toIndex]),
        ],
      ];

      final currentGrenade = grenade;
      final now = DateTime.now();
      DateTime? savedUpdatedAt;
      final committed = await _runTrackedWriteTxn<bool>(() async {
        if (!_isar.isOpen) return false;
        final freshStep = await _isar.grenadeSteps.get(step.id);
        if (!_isar.isOpen || freshStep == null) return false;
        final freshMedias = await _isar.stepMedias
            .getAll(updatedEntries.map((e) => e.$1.id).toList());
        if (!_isar.isOpen || freshMedias.any((item) => item == null)) {
          return false;
        }

        final toPut = <StepMedia>[];
        for (int i = 0; i < updatedEntries.length; i++) {
          final fresh = freshMedias[i]!;
          fresh.sortOrder = updatedEntries[i].$2;
          toPut.add(fresh);
        }
        await _isar.stepMedias.putAll(toPut);
        if (!_isar.isOpen) return false;
        if (currentGrenade != null) {
          savedUpdatedAt = await _touchGrenadeInTxn(currentGrenade.id, now);
        }
        return _isar.isOpen;
      });

      if (committed != true || !_isar.isOpen) {
        if (mounted && _isar.isOpen) {
          await _loadData(resetTitle: false);
        }
        return;
      }
      for (final entry in updatedEntries) {
        entry.$1.sortOrder = entry.$2;
      }
      if (!mounted || !_isar.isOpen) return;
      await _applyLocalEditAndRefresh(currentGrenade, savedUpdatedAt ?? now);
    } finally {
      _busyStepIds.remove(step.id);
    }
  }

  Future<void> _editAuthor() async {
    if (_isAddingStep) return;
    await _runExclusiveMediaOrRouteAction(() async {
      final actionEpoch = _routeActionEpoch;
      final author = await showEditAuthorBottomSheet(
        context,
        initialAuthor: grenade?.author ?? '',
        authorHistory: _authorHistory,
        defaultAuthor: defaultGrenadeAuthor,
      );
      if (author == null || _isRouteActionStale(actionEpoch)) return;
      final updated = await _updateGrenade(author: author);
      if (!updated || _isPageActionCancelled) return;
      if (author.isNotEmpty) {
        await _saveAuthorToHistory(author);
      }
      if (_isPageActionCancelled) return;
      _showSnackBar('作者已更新', duration: const Duration(milliseconds: 800));
    });
  }

  Future<void> _editSource() async {
    if (_isAddingStep) return;
    await _runExclusiveMediaOrRouteAction(() async {
      final actionEpoch = _routeActionEpoch;
      final result = await showEditSourceBottomSheet(
        context,
        initialUrl: grenade?.sourceUrl ?? '',
        initialNote: grenade?.sourceNote ?? '',
      );
      if (result == null || _isRouteActionStale(actionEpoch)) return;
      final updated = await _updateGrenade(
        sourceUrl: result.url,
        sourceNote: result.note,
      );
      if (!updated || _isPageActionCancelled) return;
      _showSnackBar('出处信息已更新', duration: const Duration(milliseconds: 800));
    });
  }
}
