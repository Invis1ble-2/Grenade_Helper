part of '../area_draw_screen.dart';

extension _AreaDrawActions on _AreaDrawScreenState {
  Future<void> _loadImpactLayer(int layerId) async {
    final isar = ref.read(isarProvider);
    final layer = await runIsarGuarded<MapLayer?>(
      isar,
      () => isar.mapLayers.get(layerId),
      onClosed: () => null,
    );
    if (!mounted) return;
    _rebuild(() {
      _selectedLayer = layer;
      _isLoadingLayer = false;
    });
  }

  void _showAreaSnackBar(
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

  void _updateAllLayerDrafts(LayerDraft Function(LayerDraft draft) transform) {
    for (final entry in _draftByLayerId.entries.toList()) {
      _draftByLayerId[entry.key] = transform(entry.value);
    }
  }

  void _seedDraftFromArea(int layerId, MapArea area) {
    _draftByLayerId.putIfAbsent(
      layerId,
      () => LayerDraft(
        name: area.name,
        colorValue: area.colorValue,
        strokes: AreaDrawCodec.decodeStrokes(area.strokes),
      ),
    );
  }

  void _beginFreehandStroke(Offset ratio) {
    if (_isEraserMode && !_hasForegroundContent) return;
    _rebuild(() {
      _activeShape = null;
      _currentStroke = [ratio];
      _currentStrokeWidthRatio = _brushRatio;
      _currentStrokeSquare = _squareBrush;
    });
  }

  Future<void> _runDialogAction(Future<void> Function() action) async {
    _rebuild(() => _isHandlingDialog = true);
    try {
      await action();
    } finally {
      if (mounted) {
        _rebuild(() => _isHandlingDialog = false);
      } else {
        _isHandlingDialog = false;
      }
    }
  }

  Future<void> _loadLastUsedColor() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedColor = prefs.getInt(_AreaDrawScreenState._lastUsedColorKey);
      if (savedColor == null || !mounted) return;
      _lastUsedColor = savedColor;

      if (widget.area != null ||
          widget.initialColor != null ||
          _hasPickedColor) {
        return;
      }
      if (_isTagBoundMultiLayerMode &&
          (_tagAreasByLayerId.isNotEmpty || _globalTagAreas.isNotEmpty)) {
        return;
      }

      _rebuild(() {
        _selectedColor = savedColor;
        _initialColor = savedColor;
        if (_isCreateMultiLayerMode) {
          _updateAllLayerDrafts((d) => d.copyWith(colorValue: savedColor));
        }
      });
    } catch (_) {}
  }

  Future<void> _rememberLastUsedColor(int colorValue) async {
    _lastUsedColor = colorValue;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_AreaDrawScreenState._lastUsedColorKey, colorValue);
    } catch (_) {}
  }

  Future<void> _loadTagBoundAreas({int? preferredLayerId}) async {
    if (!_isTagBoundMultiLayerMode || widget.gameMap == null) return;
    if (!mounted) {
      _isLoadingTagAreas = false;
      return;
    }
    final isar = ref.read(isarProvider);
    if (!isar.isOpen) {
      _isLoadingTagAreas = false;
      return;
    }
    if (!_isLoadingTagAreas) {
      _rebuild(() => _isLoadingTagAreas = true);
    }
    final initialNameSnapshot = _nameController.text;
    try {
      final tagId = widget.existingTagId!;
      final all = await isar.mapAreas
          .filter()
          .mapIdEqualTo(widget.gameMap!.id)
          .tagIdEqualTo(tagId)
          .findAll();
      if (!mounted || !isar.isOpen) return;

      final groupedByLayer = <int, List<MapArea>>{};
      final globalAreas = <MapArea>[];
      for (final area in all) {
        final layerId = area.layerId;
        if (layerId == null) {
          globalAreas.add(area);
        } else {
          groupedByLayer.putIfAbsent(layerId, () => []).add(area);
        }
      }
      if (widget.area != null &&
          widget.area!.layerId == null &&
          !globalAreas.any((a) => a.id == widget.area!.id)) {
        globalAreas.add(widget.area!);
      }
      for (final list in groupedByLayer.values) {
        list.sort(compareMapAreasByRecency);
      }
      globalAreas.sort(compareMapAreasByRecency);

      _tagAreasByLayerId = groupedByLayer;
      _globalTagAreas = globalAreas;
      for (final entry in groupedByLayer.entries) {
        _seedDraftFromArea(entry.key, entry.value.first);
      }

      final targetLayerId = preferredLayerId ?? _selectedLayer?.id;
      if (globalAreas.isNotEmpty) {
        final sourceGlobal = widget.area != null && widget.area!.layerId == null
            ? widget.area!
            : globalAreas.first;
        // 优先为当前编辑层填充草稿，并同步初始化其余尚未配置楼层的全楼层草稿。
        if (targetLayerId != null) {
          _seedDraftFromArea(targetLayerId, sourceGlobal);
        }
        for (final layer in _availableLayers) {
          _seedDraftFromArea(layer.id, sourceGlobal);
        }
      }

      final preserveEditedName = _nameController.text != initialNameSnapshot;
      if (targetLayerId != null) {
        await _loadLayerAreaState(
          targetLayerId,
          preserveCurrentName: preserveEditedName,
        );
        if (!mounted || !isar.isOpen) return;
      }
      if (mounted) {
        if (!preserveEditedName) {
          _initialName = _nameController.text.trim();
        }
        if (!_hasPickedColor) {
          _initialColor = _selectedColor;
        }
        _initialLayerStrokesByLayerId = {
          for (final entry in _draftByLayerId.entries)
            entry.key: AreaDrawCodec.encodeStrokes(entry.value.strokes),
        };
        _hasInitializedUnsavedBaseline = true;
        _lastReportedUnsaved = _hasUnsavedChanges;
      }
    } catch (e) {
      if (isClosedIsarError(e, isar)) return;
      if (mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _showAreaSnackBar('加载标签区域失败：$e', backgroundColor: Colors.red);
        });
      }
    } finally {
      if (mounted) {
        _rebuild(() => _isLoadingTagAreas = false);
      } else {
        _isLoadingTagAreas = false;
      }
    }
  }

  bool get _hasUnsavedChanges {
    if (_allowPopBypass || !_hasInitializedUnsavedBaseline) return false;
    if (_isDraftMultiLayerMode && _isLoadingTagAreas) return false;
    if (_currentStroke.isNotEmpty || _penPoints.isNotEmpty) return true;
    if (widget.isImpactAreaMode) {
      return AreaDrawCodec.encodeStrokes(_strokes) !=
          _initialSingleLayerStrokesJson;
    }
    if (!widget.lockName && _nameController.text.trim() != _initialName) {
      return true;
    }
    if (_selectedColor != _initialColor) return true;
    if (_isDraftMultiLayerMode) {
      final currentLayerId = _selectedLayer?.id;
      if (currentLayerId != null) {
        final currentEncoded = AreaDrawCodec.encodeStrokes(_strokes);
        final initialEncoded =
            _initialLayerStrokesByLayerId[currentLayerId] ?? '[]';
        if (currentEncoded != initialEncoded) return true;
      }
      for (final entry in _draftByLayerId.entries) {
        if (entry.key == currentLayerId) continue;
        final encoded = AreaDrawCodec.encodeStrokes(entry.value.strokes);
        final initialEncoded = _initialLayerStrokesByLayerId[entry.key] ?? '[]';
        if (encoded != initialEncoded) return true;
      }
      return false;
    }
    if (_initialLayerId != null && _selectedLayer?.id != _initialLayerId) {
      return true;
    }
    return AreaDrawCodec.encodeStrokes(_strokes) !=
        _initialSingleLayerStrokesJson;
  }

  void _handleNameChanged() {
    if (!mounted) return;
    final dirty = _hasUnsavedChanges;
    if (dirty != _lastReportedUnsaved) {
      _rebuild(() => _lastReportedUnsaved = dirty);
    }
  }

  Future<void> _handlePopInvoked(bool didPop, Object? result) async {
    if (didPop ||
        !mounted ||
        _isSaving ||
        _isClosingPage ||
        _isConfirmingDiscard ||
        !_hasUnsavedChanges ||
        !context.isCurrentRoute) {
      return;
    }
    _isConfirmingDiscard = true;
    try {
      final closeGuard = DialogCloseGuard();
      final discard = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          scrollable: true,
          title: const Text('放弃未保存的更改？'),
          content: const Text('当前绘制或编辑内容尚未保存，退出后将丢失这些更改。'),
          actions: [
            TextButton(
              onPressed: () => closeGuard.pop(ctx, false),
              child: const Text('继续编辑'),
            ),
            TextButton(
              onPressed: () => closeGuard.pop(ctx, true),
              style: TextButton.styleFrom(foregroundColor: Colors.red),
              child: const Text('放弃更改'),
            ),
          ],
        ),
      );
      if (discard == true &&
          mounted &&
          !_isClosingPage &&
          context.isCurrentRoute) {
        _isClosingPage = true;
        _allowPopBypass = true;
        Navigator.of(context).pop();
      }
    } finally {
      _isConfirmingDiscard = false;
    }
  }

  void _syncSharedNameToDrafts(String sharedName) {
    if (!_isDraftMultiLayerMode || widget.lockName || sharedName.isEmpty) {
      return;
    }
    _updateAllLayerDrafts(
      (d) => d.name == sharedName ? d : d.copyWith(name: sharedName),
    );
  }

  Future<void> _loadLayerAreaState(
    int layerId, {
    bool preserveCurrentName = false,
  }) async {
    if (!_isDraftMultiLayerMode || !mounted) return;
    final area = _tagAreasByLayerId[layerId]?.firstOrNull;
    final draft = _draftByLayerId[layerId];
    final selected = _availableLayers.firstWhere(
      (l) => l.id == layerId,
      orElse: () => _selectedLayer!,
    );
    final keepCurrentName = preserveCurrentName &&
        !widget.lockName &&
        _nameController.text.trim().isNotEmpty;

    _rebuild(() {
      _selectedLayer = selected;
      _strokes.clear();
      _currentStroke = [];
      _penPoints.clear();
      _draggingPenPointIndex = null;
      _pendingCanvasTap = null;
      _isPanDrawing = false;
      _suppressPanStrokeUntilEnd = false;
      _activeShape = null;
      _redoStack.clear();

      if (draft != null) {
        if (!widget.lockName && !keepCurrentName) {
          _nameController.text = draft.name;
        }
        if (!_hasPickedColor) {
          _selectedColor = draft.colorValue;
        }
        _strokes.addAll(AreaDrawCodec.cloneStrokes(draft.strokes));
        _redoStack.addAll(AreaDrawCodec.cloneRedoStack(draft.redoStack));
      } else if (area != null) {
        if (!widget.lockName && !keepCurrentName) {
          _nameController.text = area.name;
        }
        if (!_hasPickedColor) {
          _selectedColor = area.colorValue;
        }
        _loadStrokes(area.strokes);
      } else {
        if (!widget.lockName && !keepCurrentName) {
          final fallbackName =
              (widget.initialName ?? widget.area?.name ?? '').trim();
          if (fallbackName.isNotEmpty) {
            _nameController.text = fallbackName;
          }
        }
        if (!_hasPickedColor) {
          if (widget.initialColor != null) {
            _selectedColor = widget.initialColor!;
          } else if (widget.area != null) {
            _selectedColor = widget.area!.colorValue;
          } else if (_tagAreasByLayerId.isEmpty && _lastUsedColor != null) {
            _selectedColor = _lastUsedColor!;
          }
        }
      }
    });
  }

  void _loadStrokes(String json) {
    final parsed = AreaDrawCodec.decodeStrokes(json);
    _strokes.addAll(parsed);
    final brushStrokes = _strokes.where((s) => !s.isShape).toList();
    if (brushStrokes.isNotEmpty) {
      _brushRatio = brushStrokes.last.widthRatio
          .clamp(kMinAreaBrushRatio, kMaxAreaBrushRatio);
      _squareBrush = brushStrokes.last.isSquare;
    }
  }

  void _cacheCurrentLayerDraft() {
    if (!_isDraftMultiLayerMode || _selectedLayer == null) return;
    final fallbackName = widget.area?.name ?? widget.initialName ?? '';
    final draftName = _nameController.text.trim().isEmpty
        ? fallbackName.trim()
        : _nameController.text.trim();
    final mergedStrokes = AreaDrawCodec.cloneStrokes(_strokes);
    if (_currentStroke.isNotEmpty) {
      mergedStrokes.add(DrawStroke(
        points: List<Offset>.from(_currentStroke),
        widthRatio: _currentStrokeWidthRatio,
        isEraser: _isEraserMode,
        isSquare: _currentStrokeSquare,
      ));
    }
    if (_penPoints.length >= 3) {
      mergedStrokes.add(DrawStroke(
        points: List<Offset>.from(_penPoints),
        widthRatio: kDefaultAreaBrushRatio,
        isEraser: false,
        isShape: true,
      ));
    }
    _draftByLayerId[_selectedLayer!.id] = LayerDraft(
      name: draftName,
      colorValue: _selectedColor,
      strokes: mergedStrokes,
      redoStack: AreaDrawCodec.cloneRedoStack(_redoStack),
    );
  }

  Offset? _localToRatio(Offset localPos, DrawImageBounds imageBounds) {
    final ratio = Offset(
      (localPos.dx - imageBounds.offsetX) / imageBounds.width,
      (localPos.dy - imageBounds.offsetY) / imageBounds.height,
    );
    if (ratio.dx < 0 || ratio.dx > 1 || ratio.dy < 0 || ratio.dy > 1) {
      return null;
    }
    return ratio;
  }

  int? _hitTestPenVertex(
    Offset ratio,
    DrawImageBounds imageBounds,
    double scale,
  ) {
    if (_penPoints.isEmpty) return null;
    final hitRadiusRatio =
        (16.0 / (imageBounds.width * scale)).clamp(0.008, 0.045);
    final hitRadiusSq = hitRadiusRatio * hitRadiusRatio;
    for (var i = 0; i < _penPoints.length; i++) {
      final d = _penPoints[i] - ratio;
      if (d.dx * d.dx + d.dy * d.dy <= hitRadiusSq) {
        return i;
      }
    }
    return null;
  }

  void _discardIncompletePenPoints() {
    _penPoints.clear();
    _draggingPenPointIndex = null;
    _redoStack.removeWhere((item) => item is Offset);
  }

  void _commitPenPolygon({bool clearIfIncomplete = true}) {
    if (_penPoints.length >= 3) {
      _strokes.add(DrawStroke(
        points: List<Offset>.from(_penPoints),
        widthRatio: kDefaultAreaBrushRatio,
        isEraser: false,
        isShape: true,
        shapeType: 0,
      ));
      _penPoints.clear();
      _draggingPenPointIndex = null;
      _redoStack.clear();
      _cacheCurrentLayerDraft();
    } else if (clearIfIncomplete) {
      _discardIncompletePenPoints();
    }
  }

  void _placePresetShapeAt(Offset center) {
    final shapeType = _activeTool == DrawTool.circle
        ? 1
        : (_activeTool == DrawTool.square ? 2 : 0);
    if (shapeType == 0) return;

    final points = shapeType == 1
        ? AreaDrawCodec.generateCirclePoints(center, _shapeSize, 32)
        : AreaDrawCodec.generateSquarePoints(center, _shapeSize);

    final shape = DrawStroke(
      points: points,
      widthRatio: kDefaultAreaBrushRatio,
      isEraser: false,
      isShape: true,
      shapeType: shapeType,
      center: center,
    );
    _rebuild(() {
      final idx = _activeShapeIndex;
      if (idx == -1) {
        _strokes.add(shape);
        _redoStack.clear();
      } else {
        _strokes[idx] = shape;
      }
      _activeShape = shape;
    });
    _cacheCurrentLayerDraft();
  }

  void _startNewShape() {
    _rebuild(() => _activeShape = null);
  }

  void _updateActivePresetShape({int? targetShapeType}) {
    final idx = _activeShapeIndex;
    if (idx == -1) return;

    final existing = _strokes[idx];
    final center =
        existing.center ?? AreaDrawCodec.computePolygonCenter(existing.points);
    final shapeType = targetShapeType ?? existing.shapeType;
    final points = shapeType == 1
        ? AreaDrawCodec.generateCirclePoints(center, _shapeSize, 32)
        : AreaDrawCodec.generateSquarePoints(center, _shapeSize);

    _rebuild(() {
      final updated = DrawStroke(
        points: points,
        widthRatio: existing.widthRatio,
        isEraser: false,
        isShape: true,
        shapeType: shapeType,
        center: center,
      );
      _strokes[idx] = updated;
      _activeShape = updated;
    });
    _cacheCurrentLayerDraft();
  }

  void _onCanvasTapDown(
    TapDownDetails details,
    DrawImageBounds imageBounds,
    double scale,
  ) {
    _pendingCanvasTap = null;
    if (_multiTouchGestureActive || _suppressPanStrokeUntilEnd) return;
    final ratio = _localToRatio(details.localPosition, imageBounds);
    if (ratio == null) return;

    if (_activeTool == DrawTool.pen) {
      _pendingCanvasTap = (
        tool: DrawTool.pen,
        localPosition: details.localPosition,
        penHitIndex: _hitTestPenVertex(ratio, imageBounds, scale),
      );
      return;
    }

    if (_activeTool == DrawTool.circle || _activeTool == DrawTool.square) {
      _pendingCanvasTap = (
        tool: _activeTool,
        localPosition: details.localPosition,
        penHitIndex: null,
      );
      return;
    }

    if (_activeTool == DrawTool.brush || _activeTool == DrawTool.eraser) {
      _beginFreehandStroke(ratio);
    }
  }

  void _onCanvasTapUp(
    TapUpDetails details,
    DrawImageBounds imageBounds,
    double scale,
  ) {
    final pending = _pendingCanvasTap;
    _pendingCanvasTap = null;
    if (_multiTouchGestureActive || _suppressPanStrokeUntilEnd) {
      _suppressPanStrokeUntilEnd = false;
      if (_currentStroke.isNotEmpty) {
        _rebuild(() => _currentStroke = []);
      }
      return;
    }

    if (_activeTool == DrawTool.brush || _activeTool == DrawTool.eraser) {
      if (_currentStroke.isEmpty) return;
      _finishFreehandStroke();
      return;
    }

    if (pending == null || pending.tool != _activeTool) return;
    if ((details.localPosition - pending.localPosition).distance > kTouchSlop) {
      return;
    }
    final upRatio = _localToRatio(details.localPosition, imageBounds);
    if (upRatio == null) return;

    if (_activeTool == DrawTool.pen) {
      final hitIdx =
          _hitTestPenVertex(upRatio, imageBounds, scale) ?? pending.penHitIndex;
      if (hitIdx == 0 && _penPoints.length >= 3) {
        _rebuild(() => _commitPenPolygon());
        return;
      }
      if (hitIdx != null) {
        return;
      }
      _rebuild(() {
        _penPoints.add(upRatio);
        _redoStack.clear();
      });
      _cacheCurrentLayerDraft();
      return;
    }

    if (_activeTool == DrawTool.circle || _activeTool == DrawTool.square) {
      _placePresetShapeAt(upRatio);
    }
  }

  void _onPanStart(
    DragStartDetails details,
    DrawImageBounds imageBounds,
    double scale,
  ) {
    _pendingCanvasTap = null;
    if (_multiTouchGestureActive || _suppressPanStrokeUntilEnd) {
      _isPanDrawing = false;
      _draggingPenPointIndex = null;
      return;
    }
    _isPanDrawing = true;
    _draggingPenPointIndex = null;
    final ratio = _localToRatio(details.localPosition, imageBounds);
    if (ratio == null) return;

    if (_activeTool == DrawTool.pen) {
      _draggingPenPointIndex = _hitTestPenVertex(ratio, imageBounds, scale);
      return;
    }

    if (_activeTool == DrawTool.circle || _activeTool == DrawTool.square) {
      _placePresetShapeAt(ratio);
      return;
    }

    if (_activeTool == DrawTool.brush || _activeTool == DrawTool.eraser) {
      _beginFreehandStroke(ratio);
    }
  }

  void _onPanUpdate(DragUpdateDetails details, DrawImageBounds imageBounds) {
    if (_multiTouchGestureActive ||
        _suppressPanStrokeUntilEnd ||
        !_isPanDrawing) {
      return;
    }
    final clampedRatio = Offset(
      ((details.localPosition.dx - imageBounds.offsetX) / imageBounds.width)
          .clamp(0.0, 1.0),
      ((details.localPosition.dy - imageBounds.offsetY) / imageBounds.height)
          .clamp(0.0, 1.0),
    );

    if (_activeTool == DrawTool.pen) {
      final idx = _draggingPenPointIndex;
      if (idx != null && idx >= 0 && idx < _penPoints.length) {
        _rebuild(() => _penPoints[idx] = clampedRatio);
      }
      return;
    }

    if (_activeTool == DrawTool.circle || _activeTool == DrawTool.square) {
      _placePresetShapeAt(clampedRatio);
      return;
    }

    if (_currentStroke.isEmpty) return;

    final last = _currentStroke.last;
    final delta = clampedRatio - last;
    final distance = delta.distance;
    final step = (_currentStrokeWidthRatio * 0.35).clamp(0.001, 0.04);

    _rebuild(() {
      if (distance <= step) {
        _currentStroke.add(clampedRatio);
        return;
      }
      final unit = delta / distance;
      var travelled = step;
      while (travelled < distance) {
        _currentStroke.add(last + unit * travelled);
        travelled += step;
      }
      _currentStroke.add(clampedRatio);
    });
  }

  void _onPanEnd(DragEndDetails details) {
    final wasPanDrawing = _isPanDrawing;
    final wasSuppressed = _suppressPanStrokeUntilEnd;
    _isPanDrawing = false;
    _suppressPanStrokeUntilEnd = false;
    if (wasSuppressed || !wasPanDrawing) {
      _draggingPenPointIndex = null;
      if (_currentStroke.isNotEmpty) {
        _rebuild(() => _currentStroke = []);
      }
      return;
    }
    if (_activeTool == DrawTool.pen) {
      if (_draggingPenPointIndex != null) {
        _draggingPenPointIndex = null;
        _cacheCurrentLayerDraft();
      }
      return;
    }
    if (_currentStroke.isEmpty) return;
    _finishFreehandStroke();
  }

  void _cancelActiveDrawGesture() {
    _isPanDrawing = false;
    _pendingCanvasTap = null;
    if (_currentStroke.isEmpty && _draggingPenPointIndex == null) return;
    _rebuild(() {
      _currentStroke = [];
      _draggingPenPointIndex = null;
    });
  }

  // PanGestureRecognizer 败给 TapGestureRecognizer 时也会触发 onPanCancel，仅清理已开始的平移绘制
  void _cancelActivePanGesture() {
    if (!_isPanDrawing) return;
    _suppressPanStrokeUntilEnd = false;
    _cancelActiveDrawGesture();
  }

  void _interruptActiveStrokeForHistory() {
    final hasActiveInput = _isPanDrawing ||
        _currentStroke.isNotEmpty ||
        _draggingPenPointIndex != null ||
        _pendingCanvasTap != null ||
        _activeCanvasPointers.isNotEmpty;
    _pendingCanvasTap = null;
    _isPanDrawing = false;
    _draggingPenPointIndex = null;
    _currentStroke = [];
    if (hasActiveInput) {
      _suppressPanStrokeUntilEnd = true;
    }
  }

  void _finishFreehandStroke() {
    if (_currentStroke.isEmpty) return;
    if (_isEraserMode && !_hasForegroundContent) {
      _rebuild(() => _currentStroke = []);
      return;
    }
    _rebuild(() {
      _strokes.add(DrawStroke(
        points: List.from(_currentStroke),
        widthRatio: _currentStrokeWidthRatio,
        isEraser: _isEraserMode,
        isSquare: _currentStrokeSquare,
      ));
      _currentStroke = [];
      _redoStack.clear();
    });
    _cacheCurrentLayerDraft();
  }

  void _switchTool(DrawTool nextTool) {
    if (_activeTool == nextTool) return;
    _pendingCanvasTap = null;
    _isPanDrawing = false;
    if (_currentStroke.isNotEmpty) {
      _finishFreehandStroke();
    }
    _rebuild(() {
      _draggingPenPointIndex = null;
      if (_activeTool == DrawTool.pen) {
        _commitPenPolygon();
      }
      _activeTool = nextTool;
      if (nextTool == DrawTool.circle) {
        _updateActivePresetShape(targetShapeType: 1);
      } else if (nextTool == DrawTool.square) {
        _updateActivePresetShape(targetShapeType: 2);
      } else {
        _activeShape = null;
      }
    });
  }

  void _undo() {
    if (!_canUndo && _activeShape == null) return;
    _rebuild(() {
      _interruptActiveStrokeForHistory();
      _activeShape = null;
      if (_penPoints.isNotEmpty) {
        _redoStack.add(_penPoints.removeLast());
      } else if (_strokes.isNotEmpty) {
        _redoStack.add(_strokes.removeLast());
      }
    });
    _cacheCurrentLayerDraft();
  }

  void _redo() {
    if (_redoStack.isEmpty) return;
    _rebuild(() {
      _interruptActiveStrokeForHistory();
      while (_redoStack.isNotEmpty) {
        final item = _redoStack.removeLast();
        if (item is Offset) {
          if (_activeTool != DrawTool.pen) continue;
          _penPoints.add(item);
          _activeShape = null;
          return;
        }
        if (item is DrawStroke) {
          _strokes.add(item);
          final matchesActiveShapeTool = item.isShape &&
              ((item.shapeType == 1 && _activeTool == DrawTool.circle) ||
                  (item.shapeType == 2 && _activeTool == DrawTool.square));
          _activeShape = matchesActiveShapeTool ? item : null;
          return;
        }
      }
    });
    _cacheCurrentLayerDraft();
  }

  void _clear() {
    _pendingCanvasTap = null;
    _isPanDrawing = false;
    _suppressPanStrokeUntilEnd = false;
    _rebuild(() {
      _strokes.clear();
      _currentStroke = [];
      _penPoints.clear();
      _draggingPenPointIndex = null;
      _activeShape = null;
      _redoStack.clear();
    });
    _cacheCurrentLayerDraft();
  }

  Future<void> _selectLayer() async {
    if (!mounted ||
        _isActionLocked ||
        _availableLayers.length <= 1 ||
        _selectedLayer == null ||
        !context.isCurrentRoute) {
      return;
    }
    await _runDialogAction(() async {
      _pendingCanvasTap = null;
      _isPanDrawing = false;
      if (_currentStroke.isNotEmpty) {
        _finishFreehandStroke();
      }
      final selected = await showSelectMapLayerDialog(
        context,
        _availableLayers,
        title: '选择区域所属楼层',
        selectedLayerId: _selectedLayer!.id,
      );
      if (!mounted || selected == null || selected.id == _selectedLayer!.id) {
        return;
      }
      if (_currentStroke.isNotEmpty) {
        _finishFreehandStroke();
      }
      _commitPenPolygon();
      if (_isDraftMultiLayerMode) {
        _cacheCurrentLayerDraft();
        _syncSharedNameToDrafts(_nameController.text.trim());
        await _loadLayerAreaState(selected.id, preserveCurrentName: true);
        return;
      }
      _rebuild(() => _selectedLayer = selected);
    });
  }

  Future<void> _pickTagColor() async {
    if (!mounted || _isActionLocked || !context.isCurrentRoute) {
      return;
    }
    await _runDialogAction(() async {
      final color = await showTagColorPickerDialog(
        context,
        initialColor: _selectedColor,
      );
      if (!mounted || color == null) return;
      _rebuild(() {
        _hasPickedColor = true;
        _selectedColor = color;
        if (_isDraftMultiLayerMode) {
          _updateAllLayerDrafts((d) => d.copyWith(colorValue: color));
        }
      });
      _cacheCurrentLayerDraft();
      _rememberLastUsedColor(color);
    });
  }

  bool _hasValidStrokes(List<DrawStroke> strokes) {
    final areaStrokes = strokes
        .map(
          (s) => AreaStrokeData(
            points: s.points,
            widthRatio: s.widthRatio,
            isEraser: s.isEraser,
            isShape: s.isShape,
            isSquare: s.isSquare,
          ),
        )
        .toList(growable: false);
    return hasEffectiveAreaStrokes(areaStrokes);
  }

  // 关库或返回未持久化占位记录时安全中止保存，避免误判成功或丢弃画布草稿。
  bool _abortSaveIfDbClosed(Isar isar, {MapArea? createdArea}) {
    final isUnpersisted =
        createdArea != null && createdArea.id == Isar.autoIncrement;
    if (isar.isOpen && !isUnpersisted) return false;
    _showAreaSnackBar('数据库已关闭，无法保存区域', backgroundColor: Colors.red);
    return true;
  }

  Future<void> _save() async {
    if (!mounted ||
        _isSaving ||
        _isLoadingTagAreas ||
        _isClosingPage ||
        !context.isCurrentRoute) {
      return;
    }
    _rebuild(() => _isSaving = true);
    try {
      _pendingCanvasTap = null;
      _isPanDrawing = false;
      if (_currentStroke.isNotEmpty) {
        _finishFreehandStroke();
      }
      if (_penPoints.isNotEmpty) {
        _rebuild(() => _commitPenPolygon());
      }

      if (widget.isImpactAreaMode) {
        if (mounted && !_isClosingPage && context.isCurrentRoute) {
          _isClosingPage = true;
          _allowPopBypass = true;
          Navigator.pop(context, {
            'strokes': _hasValidStrokes(_strokes)
                ? AreaDrawCodec.encodeStrokes(_strokes)
                : null,
          });
        }
        return;
      }

      final fallbackName = widget.area?.name ?? widget.initialName ?? '';
      final typedName = _nameController.text.trim();
      final name = typedName.isNotEmpty ? typedName : fallbackName.trim();
      if (name.isEmpty) {
        _showAreaSnackBar('请输入区域名称', backgroundColor: Colors.orange);
        return;
      }
      final isar = ref.read(isarProvider);
      if (_abortSaveIfDbClosed(isar)) return;
      final areaService = AreaService(isar);

      if (_isTagBoundMultiLayerMode) {
        _cacheCurrentLayerDraft();
        final hasAnyStroke =
            _draftByLayerId.values.any((e) => _hasValidStrokes(e.strokes));
        if (!hasAnyStroke) {
          _showAreaSnackBar('请至少绘制一个楼层的区域范围', backgroundColor: Colors.orange);
          return;
        }

        final emptyLayerIds = <int>[];
        final activeLayers = <({int layerId, String strokes})>[];
        for (final entry in _draftByLayerId.entries) {
          if (!_hasValidStrokes(entry.value.strokes)) {
            emptyLayerIds.add(entry.key);
          } else {
            activeLayers.add((
              layerId: entry.key,
              strokes: AreaDrawCodec.encodeStrokes(entry.value.strokes),
            ));
          }
        }

        final saveResult = await areaService.saveTagBoundMultiLayerAreas(
          mapId: widget.gameMap!.id,
          tagId: widget.existingTagId!,
          name: name,
          colorValue: _selectedColor,
          emptyLayerIds: emptyLayerIds,
          activeLayers: activeLayers,
        );
        if (saveResult == null) {
          if (!_abortSaveIfDbClosed(isar)) {
            _showAreaSnackBar('保存区域失败，未修改现有数据', backgroundColor: Colors.red);
          }
          return;
        }
        if (_abortSaveIfDbClosed(isar)) return;

        // 事务提交成功后再同步内存映射，避免失败回滚时破坏原有状态。
        _tagAreasByLayerId = saveResult.areasByLayerId;
        _globalTagAreas = [];

        sendOverlayCommand('reload_data');
        _showAreaSnackBar(
          '区域 "$name" 已保存：更新/新建${saveResult.savedCount}层，清除${saveResult.deletedCount}层',
          backgroundColor: Colors.green,
          duration: const Duration(seconds: 1),
        );
      } else if (_isCreateMultiLayerMode) {
        _cacheCurrentLayerDraft();
        final orderedLayerIds = <int>[
          for (final layer in _availableLayers)
            if (_draftByLayerId.containsKey(layer.id)) layer.id,
          for (final key in _draftByLayerId.keys)
            if (!_availableLayers.any((l) => l.id == key)) key,
        ];
        final activeEntries = <MapEntry<int, LayerDraft>>[
          for (final layerId in orderedLayerIds)
            if (_hasValidStrokes(_draftByLayerId[layerId]!.strokes))
              MapEntry(layerId, _draftByLayerId[layerId]!),
        ];
        if (activeEntries.isEmpty) {
          _showAreaSnackBar('请至少绘制一个楼层的区域范围', backgroundColor: Colors.orange);
          return;
        }
        final createdAreas = await areaService.createMultiLayerAreas(
          name: name,
          colorValue: _selectedColor,
          mapId: widget.gameMap!.id,
          layers: [
            for (final entry in activeEntries)
              (
                layerId: entry.key,
                strokes: AreaDrawCodec.encodeStrokes(entry.value.strokes),
              ),
          ],
        );
        if (createdAreas.isEmpty) {
          if (!_abortSaveIfDbClosed(isar)) {
            _showAreaSnackBar(
              '创建区域失败，未写入任何楼层数据',
              backgroundColor: Colors.red,
            );
          }
          return;
        }
        if (_abortSaveIfDbClosed(isar, createdArea: createdAreas.first)) {
          return;
        }
        final savedCount = createdAreas.length;
        sendOverlayCommand('reload_data');
        _showAreaSnackBar(
          savedCount > 1
              ? '区域 "$name" 已创建（覆盖 $savedCount 层）'
              : '区域 "$name" 创建成功',
          backgroundColor: Colors.green,
          duration: const Duration(seconds: 1),
        );
      } else if (widget.area != null) {
        if (!_hasValidStrokes(_strokes)) {
          _showAreaSnackBar('请绘制区域范围', backgroundColor: Colors.orange);
          return;
        }
        await areaService.updateArea(
          area: widget.area!,
          name: name,
          colorValue: _selectedColor,
          strokes: AreaDrawCodec.encodeStrokes(_strokes),
          layerId: _selectedLayer!.id,
        );
        if (_abortSaveIfDbClosed(isar)) return;
        sendOverlayCommand('reload_data');
        _showAreaSnackBar('区域 "$name" 更新成功', backgroundColor: Colors.green);
      } else {
        if (!_hasValidStrokes(_strokes)) {
          _showAreaSnackBar('请绘制区域范围', backgroundColor: Colors.orange);
          return;
        }
        final created = await areaService.createArea(
          name: name,
          colorValue: _selectedColor,
          strokes: AreaDrawCodec.encodeStrokes(_strokes),
          mapId: widget.gameMap!.id,
          layerId: _selectedLayer!.id,
          existingTagId: widget.existingTagId,
        );
        if (_abortSaveIfDbClosed(isar, createdArea: created)) return;
        sendOverlayCommand('reload_data');
        _showAreaSnackBar(
          '区域 "$name" 创建成功',
          backgroundColor: Colors.green,
          duration: const Duration(seconds: 1),
        );
      }

      if (mounted && !_isClosingPage && context.isCurrentRoute) {
        _isClosingPage = true;
        _allowPopBypass = true;
        Navigator.pop(context, true);
      }
    } catch (e) {
      if (!mounted) return;
      final isDbClosed = !ref.read(isarProvider).isOpen;
      final message =
          isDbClosed ? '数据库已关闭，无法保存区域' : (e is StateError ? e.message : '$e');
      _showAreaSnackBar(message, backgroundColor: Colors.red);
    } finally {
      if (!_isClosingPage) {
        if (mounted) {
          _rebuild(() => _isSaving = false);
        } else {
          _isSaving = false;
        }
      }
    }
  }
}
