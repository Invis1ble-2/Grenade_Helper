import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:grenade_helper/models/map_area.dart';
import 'package:isar_community/isar.dart';
import 'package:photo_view/photo_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../main.dart' show sendOverlayCommand;
import '../models.dart';
import '../models/tag.dart';
import '../providers.dart';
import '../services/area/area_geometry.dart';
import '../services/area_service.dart';
import '../widgets/color_picker_widget.dart';
import '../widgets/path_image_provider.dart';
import 'area_draw/area_draw_models.dart';
import 'area_draw/area_draw_toolbar.dart';
import 'area_draw/area_stroke_painter.dart';

/// 统一区域/爆点范围绘制界面
class AreaDrawScreen extends ConsumerStatefulWidget {
  final GameMap? gameMap;
  final MapLayer? layer;
  final int? layerId;
  final MapArea? area;
  final int? existingTagId;
  final String? initialName;
  final int? initialColor;
  final bool lockName;
  final bool isImpactAreaMode;
  final String? existingStrokes;
  final int grenadeType;
  final double? impactX;
  final double? impactY;

  const AreaDrawScreen({
    super.key,
    required GameMap this.gameMap,
    required MapLayer this.layer,
    this.area,
    this.existingTagId,
    this.initialName,
    this.initialColor,
    this.lockName = false,
  })  : isImpactAreaMode = false,
        layerId = null,
        existingStrokes = null,
        grenadeType = GrenadeType.smoke,
        impactX = null,
        impactY = null;

  const AreaDrawScreen.impactArea({
    super.key,
    this.layer,
    this.layerId,
    this.existingStrokes,
    this.grenadeType = GrenadeType.smoke,
    this.impactX,
    this.impactY,
  })  : isImpactAreaMode = true,
        gameMap = null,
        area = null,
        existingTagId = null,
        initialName = null,
        initialColor = null,
        lockName = true;

  @override
  ConsumerState<AreaDrawScreen> createState() => _AreaDrawScreenState();
}

class _AreaDrawScreenState extends ConsumerState<AreaDrawScreen> {
  static const String _lastUsedColorKey = 'area_draw_last_used_color';
  static const double _minZoomScale = 0.8;
  static const double _maxZoomScale = 5.0;

  late final PhotoViewController _photoViewController;
  bool _photoViewDetached = false;
  List<MapLayer> _availableLayers = [];
  MapLayer? _selectedLayer;
  final GlobalKey _stackKey = GlobalKey();
  final List<DrawStroke> _strokes = [];
  List<Offset> _currentStroke = [];
  double _currentStrokeWidthRatio = kDefaultAreaBrushRatio;
  bool _currentStrokeSquare = false;

  final List<Offset> _penPoints = [];
  int? _draggingPenPointIndex;

  double _shapeSize = 0.05;
  DrawStroke? _activeShape;

  // 重做栈：元素为被撤销的笔画或钢笔锚点
  final List<Object> _redoStack = [];

  final _nameController = TextEditingController();
  final FocusNode _nameFocusNode = FocusNode();
  late final FocusNode _canvasFocusNode;
  int _selectedColor = 0xFF4CAF50;
  DrawTool _activeTool = DrawTool.move;
  double _brushRatio = kDefaultAreaBrushRatio;
  bool _squareBrush = false;
  Map<int, List<MapArea>> _tagAreasByLayerId = {};
  List<MapArea> _globalTagAreas = [];
  final Map<int, LayerDraft> _draftByLayerId = {};
  int? _lastUsedColor;
  bool _hasPickedColor = false;
  bool _isLoadingLayer = false;
  bool _isLoadingTagAreas = false;
  bool _isSaving = false;
  String _initialName = '';
  int _initialColor = 0xFF4CAF50;
  String _initialSingleLayerStrokesJson = '[]';
  Map<int, String> _initialLayerStrokesByLayerId = {};
  bool _hasInitializedUnsavedBaseline = false;
  bool _allowPopBypass = false;
  bool _isConfirmingDiscard = false;
  bool _lastReportedUnsaved = false;

  bool get _isTagBoundMultiLayerMode =>
      !widget.isImpactAreaMode && widget.existingTagId != null;

  bool get _isDrawingActive => _activeTool != DrawTool.move;
  bool get _isEraserMode => _activeTool == DrawTool.eraser;
  bool get _canUndo => _penPoints.isNotEmpty || _strokes.isNotEmpty;
  bool get _canRedo => _redoStack.isNotEmpty;

  int get _activeShapeIndex => _activeShape == null
      ? -1
      : _strokes.indexWhere((s) => identical(s, _activeShape));

  @override
  void initState() {
    super.initState();
    _photoViewController = PhotoViewController();
    _canvasFocusNode = FocusNode();
    _nameController.addListener(_handleNameChanged);

    if (widget.isImpactAreaMode) {
      _selectedColor = _resolveImpactColor(widget.grenadeType).toARGB32();
      if (widget.existingStrokes != null &&
          widget.existingStrokes!.isNotEmpty) {
        _loadStrokes(widget.existingStrokes!);
      }
      _initialSingleLayerStrokesJson = AreaDrawCodec.encodeStrokes(_strokes);
      _hasInitializedUnsavedBaseline = true;
      if (widget.layer != null) {
        _selectedLayer = widget.layer;
      } else if (widget.layerId != null) {
        _isLoadingLayer = true;
        _loadImpactLayer(widget.layerId!);
      }
      return;
    }

    final gameMap = widget.gameMap!;
    gameMap.layers.loadSync();
    _availableLayers = gameMap.layers.toList()
      ..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));
    _selectedLayer = widget.layer;
    if (widget.area != null && widget.area!.layerId != null) {
      final areaLayer =
          _availableLayers.where((l) => l.id == widget.area!.layerId);
      if (areaLayer.isNotEmpty) {
        _selectedLayer = areaLayer.first;
      }
    }

    if (widget.area != null) {
      _nameController.text = widget.area!.name;
      _selectedColor = widget.area!.colorValue;
      _loadStrokes(widget.area!.strokes);
    } else {
      if (widget.initialName != null && widget.initialName!.trim().isNotEmpty) {
        _nameController.text = widget.initialName!.trim();
      }
      if (widget.initialColor != null) {
        _selectedColor = widget.initialColor!;
      }
    }

    _initialName = _nameController.text.trim();
    _initialColor = _selectedColor;
    if (!_isTagBoundMultiLayerMode) {
      _initialSingleLayerStrokesJson = AreaDrawCodec.encodeStrokes(_strokes);
      _hasInitializedUnsavedBaseline = true;
    } else if (_selectedLayer != null) {
      _isLoadingTagAreas = true;
      _loadTagBoundAreas(preferredLayerId: _selectedLayer!.id);
    }
    _loadLastUsedColor();
  }

  @override
  void dispose() {
    _nameController.removeListener(_handleNameChanged);
    _photoViewController.dispose();
    _canvasFocusNode.dispose();
    _nameFocusNode.dispose();
    _nameController.dispose();
    super.dispose();
  }

  KeyEventResult _handlePageKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (_nameFocusNode.hasFocus ||
        FocusManager.instance.primaryFocus?.context?.widget is EditableText) {
      return KeyEventResult.ignored;
    }
    final isPlainCtrl = HardwareKeyboard.instance.isControlPressed &&
        !HardwareKeyboard.instance.isShiftPressed &&
        !HardwareKeyboard.instance.isAltPressed &&
        !HardwareKeyboard.instance.isMetaPressed;
    if (!isPlainCtrl || _isLoadingTagAreas || _isSaving) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.keyZ) {
      if (_canUndo) _undo();
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.keyY) {
      if (_canRedo) _redo();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Future<void> _loadImpactLayer(int layerId) async {
    try {
      final isar = ref.read(isarProvider);
      final layer = await isar.mapLayers.get(layerId);
      if (!mounted) return;
      setState(() {
        _selectedLayer = layer;
        _isLoadingLayer = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _isLoadingLayer = false);
    }
  }

  Color _resolveImpactColor(int grenadeType) {
    switch (grenadeType) {
      case GrenadeType.molotov:
        return Colors.orange;
      case GrenadeType.smoke:
      default:
        return Colors.white;
    }
  }

  Future<void> _loadLastUsedColor() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedColor = prefs.getInt(_lastUsedColorKey);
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

      setState(() {
        _selectedColor = savedColor;
        _initialColor = savedColor;
      });
    } catch (_) {}
  }

  Future<void> _rememberLastUsedColor(int colorValue) async {
    _lastUsedColor = colorValue;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_lastUsedColorKey, colorValue);
    } catch (_) {}
  }

  bool _isAreaNewer(MapArea a, MapArea b) {
    if (a.updatedAt.isAfter(b.updatedAt)) return true;
    if (a.updatedAt.isBefore(b.updatedAt)) return false;
    if (a.createdAt.isAfter(b.createdAt)) return true;
    if (a.createdAt.isBefore(b.createdAt)) return false;
    return a.id > b.id;
  }

  int _compareAreasByNewest(MapArea a, MapArea b) {
    if (a.id == b.id) return 0;
    return _isAreaNewer(a, b) ? -1 : 1;
  }

  Future<void> _loadTagBoundAreas({int? preferredLayerId}) async {
    if (!_isTagBoundMultiLayerMode || widget.gameMap == null) return;
    if (mounted) {
      setState(() => _isLoadingTagAreas = true);
    } else {
      _isLoadingTagAreas = true;
    }
    final initialNameSnapshot = _nameController.text;
    try {
      final isar = ref.read(isarProvider);
      final tagId = widget.existingTagId!;
      final all = await isar.mapAreas
          .filter()
          .mapIdEqualTo(widget.gameMap!.id)
          .tagIdEqualTo(tagId)
          .findAll();
      if (!mounted) return;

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
        list.sort(_compareAreasByNewest);
      }
      globalAreas.sort(_compareAreasByNewest);

      _tagAreasByLayerId = groupedByLayer;
      _globalTagAreas = globalAreas;
      for (final entry in groupedByLayer.entries) {
        final layerId = entry.key;
        final latest = entry.value.first;
        _draftByLayerId.putIfAbsent(
          layerId,
          () => LayerDraft(
            name: latest.name,
            colorValue: latest.colorValue,
            strokes: AreaDrawCodec.decodeStrokes(latest.strokes),
          ),
        );
      }

      final targetLayerId = preferredLayerId ?? _selectedLayer?.id;
      if (targetLayerId != null &&
          !_draftByLayerId.containsKey(targetLayerId) &&
          globalAreas.isNotEmpty) {
        final sourceGlobal = widget.area != null && widget.area!.layerId == null
            ? widget.area!
            : globalAreas.first;
        _draftByLayerId[targetLayerId] = LayerDraft(
          name: sourceGlobal.name,
          colorValue: sourceGlobal.colorValue,
          strokes: AreaDrawCodec.decodeStrokes(sourceGlobal.strokes),
        );
      }

      final preserveEditedName = _nameController.text != initialNameSnapshot;
      if (targetLayerId != null) {
        await _loadLayerAreaState(
          targetLayerId,
          preserveCurrentName: preserveEditedName,
        );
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
    } finally {
      if (mounted) {
        setState(() => _isLoadingTagAreas = false);
      } else {
        _isLoadingTagAreas = false;
      }
    }
  }

  bool get _hasUnsavedChanges {
    if (_allowPopBypass) return false;
    if (widget.isImpactAreaMode) {
      if (!_hasInitializedUnsavedBaseline) return false;
      if (_currentStroke.isNotEmpty || _penPoints.isNotEmpty) return true;
      return AreaDrawCodec.encodeStrokes(_strokes) !=
          _initialSingleLayerStrokesJson;
    }
    if (_isTagBoundMultiLayerMode) {
      if (!_hasInitializedUnsavedBaseline || _isLoadingTagAreas) return false;
      if (_currentStroke.isNotEmpty || _penPoints.isNotEmpty) return true;
      if (!widget.lockName && _nameController.text.trim() != _initialName) {
        return true;
      }
      if (_selectedColor != _initialColor) return true;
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
    if (!_hasInitializedUnsavedBaseline) return false;
    if (_currentStroke.isNotEmpty || _penPoints.isNotEmpty) return true;
    if (!widget.lockName && _nameController.text.trim() != _initialName) {
      return true;
    }
    if (_selectedColor != _initialColor) return true;
    return AreaDrawCodec.encodeStrokes(_strokes) !=
        _initialSingleLayerStrokesJson;
  }

  void _handleNameChanged() {
    if (!mounted) return;
    final dirty = _hasUnsavedChanges;
    if (dirty != _lastReportedUnsaved) {
      setState(() => _lastReportedUnsaved = dirty);
    }
  }

  Future<void> _handlePopInvoked(bool didPop, Object? result) async {
    if (didPop || _isSaving || _isConfirmingDiscard || !_hasUnsavedChanges) {
      return;
    }
    _isConfirmingDiscard = true;
    try {
      final discard = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('放弃未保存的更改？'),
          content: const Text('当前绘制或编辑内容尚未保存，退出后将丢失这些更改。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('继续编辑'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              style: TextButton.styleFrom(foregroundColor: Colors.red),
              child: const Text('放弃更改'),
            ),
          ],
        ),
      );
      if (discard == true && mounted) {
        _allowPopBypass = true;
        Navigator.of(context).pop();
      }
    } finally {
      _isConfirmingDiscard = false;
    }
  }

  void _syncSharedNameToDrafts(String sharedName) {
    if (!_isTagBoundMultiLayerMode || widget.lockName || sharedName.isEmpty) {
      return;
    }
    for (final entry in _draftByLayerId.entries.toList()) {
      if (entry.value.name != sharedName) {
        _draftByLayerId[entry.key] = LayerDraft(
          name: sharedName,
          colorValue: entry.value.colorValue,
          strokes: entry.value.strokes,
        );
      }
    }
  }

  Future<void> _loadLayerAreaState(
    int layerId, {
    bool preserveCurrentName = false,
  }) async {
    if (!_isTagBoundMultiLayerMode || !mounted) return;
    final area = _tagAreasByLayerId[layerId]?.firstOrNull;
    final draft = _draftByLayerId[layerId];
    final selected = _availableLayers.firstWhere(
      (l) => l.id == layerId,
      orElse: () => _selectedLayer!,
    );
    final keepCurrentName = preserveCurrentName &&
        !widget.lockName &&
        _nameController.text.trim().isNotEmpty;

    setState(() {
      _selectedLayer = selected;
      _strokes.clear();
      _currentStroke = [];
      _penPoints.clear();
      _draggingPenPointIndex = null;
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
    if (!_isTagBoundMultiLayerMode || _selectedLayer == null) return;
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
    );
  }

  void _handleMouseWheelZoom(
    PointerScrollEvent event,
    BoxConstraints constraints,
  ) {
    if (!constraints.hasBoundedWidth ||
        !constraints.hasBoundedHeight ||
        constraints.maxWidth <= 0 ||
        constraints.maxHeight <= 0) {
      return;
    }

    final double scrollDelta = event.scrollDelta.dy;
    if (scrollDelta == 0) return;

    final double zoomFactor = scrollDelta > 0 ? 0.9 : 1.1;
    final double currentScale = _photoViewController.scale ?? 1.0;
    final Offset currentPosition = _photoViewController.position;

    final double newScale =
        (currentScale * zoomFactor).clamp(_minZoomScale, _maxZoomScale);

    if ((newScale - currentScale).abs() < 0.0001) return;

    final Offset viewportCenter = constraints.biggest.center(Offset.zero);
    final Offset cursorPosition = event.localPosition - viewportCenter;

    final double scaleRatio = newScale / currentScale;
    final Offset newPosition =
        cursorPosition * (1 - scaleRatio) + currentPosition * scaleRatio;

    _photoViewController.updateMultiple(scale: newScale, position: newPosition);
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
    setState(() {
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
    setState(() => _activeShape = null);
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

    setState(() {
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
    final ratio = _localToRatio(details.localPosition, imageBounds);
    if (ratio == null) return;

    if (_activeTool == DrawTool.pen) {
      final hitIdx = _hitTestPenVertex(ratio, imageBounds, scale);
      if (hitIdx == 0 && _penPoints.length >= 3) {
        setState(() => _commitPenPolygon());
        return;
      }
      if (hitIdx != null) {
        return;
      }
      setState(() {
        _penPoints.add(ratio);
        _redoStack.clear();
      });
      _cacheCurrentLayerDraft();
      return;
    }

    if (_activeTool == DrawTool.circle || _activeTool == DrawTool.square) {
      _placePresetShapeAt(ratio);
      return;
    }

    if (_activeTool == DrawTool.brush || _activeTool == DrawTool.eraser) {
      setState(() {
        _activeShape = null;
        _currentStroke = [ratio];
        _currentStrokeWidthRatio = _brushRatio;
        _currentStrokeSquare = _squareBrush;
      });
    }
  }

  void _onCanvasTapUp(TapUpDetails details) {
    if (_activeTool == DrawTool.brush || _activeTool == DrawTool.eraser) {
      _finishFreehandStroke();
    }
  }

  void _onPanStart(
    DragStartDetails details,
    DrawImageBounds imageBounds,
    double scale,
  ) {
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
      setState(() {
        _activeShape = null;
        _currentStroke = [ratio];
        _currentStrokeWidthRatio = _brushRatio;
        _currentStrokeSquare = _squareBrush;
      });
    }
  }

  void _onPanUpdate(DragUpdateDetails details, DrawImageBounds imageBounds) {
    final clampedRatio = Offset(
      ((details.localPosition.dx - imageBounds.offsetX) / imageBounds.width)
          .clamp(0.0, 1.0),
      ((details.localPosition.dy - imageBounds.offsetY) / imageBounds.height)
          .clamp(0.0, 1.0),
    );

    if (_activeTool == DrawTool.pen) {
      final idx = _draggingPenPointIndex;
      if (idx != null && idx >= 0 && idx < _penPoints.length) {
        setState(() => _penPoints[idx] = clampedRatio);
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

    setState(() {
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
    if (_activeTool == DrawTool.pen) {
      if (_draggingPenPointIndex != null) {
        _draggingPenPointIndex = null;
        _cacheCurrentLayerDraft();
      }
      return;
    }
    _finishFreehandStroke();
  }

  void _cancelActiveDrawGesture() {
    if (_currentStroke.isEmpty && _draggingPenPointIndex == null) return;
    setState(() {
      _currentStroke = [];
      _draggingPenPointIndex = null;
    });
  }

  void _finishFreehandStroke() {
    if (_currentStroke.isNotEmpty) {
      setState(() {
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
  }

  void _switchTool(DrawTool nextTool) {
    if (_activeTool == nextTool) return;
    if (_currentStroke.isNotEmpty) {
      _finishFreehandStroke();
    }
    setState(() {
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
    setState(() {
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
    setState(() {
      final item = _redoStack.removeLast();
      if (item is Offset) {
        _penPoints.add(item);
      } else if (item is DrawStroke) {
        _strokes.add(item);
      }
    });
    _cacheCurrentLayerDraft();
  }

  void _clear() {
    setState(() {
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
    if (_availableLayers.length <= 1 || _selectedLayer == null) return;
    if (_currentStroke.isNotEmpty) {
      _finishFreehandStroke();
    }
    final selected = await showDialog<MapLayer>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('选择区域所属楼层'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: _availableLayers
              .map(
                (l) => ListTile(
                  title: Text(l.name),
                  trailing: l.id == _selectedLayer!.id
                      ? const Icon(Icons.check)
                      : null,
                  onTap: () => Navigator.pop(ctx, l),
                ),
              )
              .toList(),
        ),
      ),
    );
    if (selected == null || selected.id == _selectedLayer!.id) return;
    if (_currentStroke.isNotEmpty) {
      _finishFreehandStroke();
    }
    if (_penPoints.isNotEmpty) {
      _commitPenPolygon();
    }
    if (_isTagBoundMultiLayerMode) {
      _cacheCurrentLayerDraft();
      _syncSharedNameToDrafts(_nameController.text.trim());
      await _loadLayerAreaState(selected.id, preserveCurrentName: true);
      return;
    }
    setState(() => _selectedLayer = selected);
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

  Future<void> _save() async {
    if (_isSaving || _isLoadingTagAreas) return;
    setState(() => _isSaving = true);
    try {
      if (_currentStroke.isNotEmpty) {
        _finishFreehandStroke();
      }
      if (_penPoints.isNotEmpty) {
        setState(() => _commitPenPolygon());
      }

      if (widget.isImpactAreaMode) {
        _allowPopBypass = true;
        Navigator.pop(context, {
          'strokes': _hasValidStrokes(_strokes)
              ? AreaDrawCodec.encodeStrokes(_strokes)
              : null,
        });
        return;
      }

      final fallbackName = widget.area?.name ?? widget.initialName ?? '';
      final typedName = _nameController.text.trim();
      final name = typedName.isNotEmpty ? typedName : fallbackName.trim();
      if (name.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('请输入区域名称'),
            backgroundColor: Colors.orange,
          ),
        );
        return;
      }
      final isar = ref.read(isarProvider);
      final areaService = AreaService(isar);

      if (_isTagBoundMultiLayerMode) {
        _cacheCurrentLayerDraft();
        final hasAnyStroke =
            _draftByLayerId.values.any((e) => _hasValidStrokes(e.strokes));
        if (!hasAnyStroke) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('请至少绘制一个楼层的区域范围'),
              backgroundColor: Colors.orange,
            ),
          );
          return;
        }

        var targetTagId = widget.existingTagId!;
        final existingTag = await isar.tags.get(targetTagId);
        await areaService.ensureAreaTagNameUnique(
          mapId: widget.gameMap!.id,
          name: name,
          dimension: existingTag?.dimension ?? TagDimension.area,
          excludingTagId: targetTagId,
        );
        var savedCount = 0;
        var deletedCount = 0;

        final emptyLayerIds = <int>[];
        final activeEntries = <MapEntry<int, LayerDraft>>[];
        for (final entry in _draftByLayerId.entries) {
          if (!_hasValidStrokes(entry.value.strokes)) {
            emptyLayerIds.add(entry.key);
          } else {
            activeEntries.add(entry);
          }
        }

        // 先删清空笔画楼层，确保系统标签降级前保留原 UUID 记录删除黑名单与墓碑
        for (final layerId in emptyLayerIds) {
          final existingList =
              List<MapArea>.from(_tagAreasByLayerId[layerId] ?? const []);
          for (final existing in existingList) {
            await areaService.deleteArea(existing, deleteTag: false);
          }
          _tagAreasByLayerId.remove(layerId);
          if (existingList.isNotEmpty) {
            deletedCount++;
          }
        }

        // 先写既有与其余新建楼层再迁入旧全局记录，防止离开 layerId == null 时误删目标新层关联
        final remainingGlobals = List<MapArea>.from(_globalTagAreas);
        final existingEntries = <MapEntry<int, LayerDraft>>[];
        final newEntries = <MapEntry<int, LayerDraft>>[];
        for (final entry in activeEntries) {
          final existingList = _tagAreasByLayerId[entry.key] ?? const [];
          if (existingList.isEmpty) {
            newEntries.add(entry);
          } else {
            existingEntries.add(entry);
          }
        }
        final migrateCount = remainingGlobals.length < newEntries.length
            ? remainingGlobals.length
            : newEntries.length;
        final entriesToMigrate = newEntries.take(migrateCount).toList();
        final entriesToCreate = newEntries.skip(migrateCount).toList();

        for (final entry in existingEntries) {
          final layerId = entry.key;
          final draft = entry.value;
          final existingList =
              List<MapArea>.from(_tagAreasByLayerId[layerId] ?? const []);
          final strokesJson = AreaDrawCodec.encodeStrokes(draft.strokes);
          final primary = existingList.first;
          for (final duplicate in existingList.skip(1)) {
            await areaService.deleteArea(duplicate, deleteTag: false);
          }

          final changed = primary.name != name ||
              primary.colorValue != _selectedColor ||
              primary.strokes != strokesJson ||
              primary.layerId != layerId ||
              primary.tagId != targetTagId;
          if (changed) {
            primary.tagId = targetTagId;
            await areaService.updateArea(
              area: primary,
              name: name,
              colorValue: _selectedColor,
              strokes: strokesJson,
              layerId: layerId,
            );
            targetTagId = primary.tagId;
            savedCount++;
          }
          _tagAreasByLayerId[layerId] = [primary];
        }

        for (final entry in entriesToCreate) {
          final layerId = entry.key;
          final draft = entry.value;
          final strokesJson = AreaDrawCodec.encodeStrokes(draft.strokes);
          final created = await areaService.createArea(
            name: name,
            colorValue: _selectedColor,
            strokes: strokesJson,
            mapId: widget.gameMap!.id,
            layerId: layerId,
            existingTagId: targetTagId,
          );
          targetTagId = created.tagId;
          _tagAreasByLayerId[layerId] = [created];
          savedCount++;
        }

        for (final entry in entriesToMigrate) {
          final layerId = entry.key;
          final draft = entry.value;
          final strokesJson = AreaDrawCodec.encodeStrokes(draft.strokes);
          final migrated = remainingGlobals.removeAt(0);
          migrated.tagId = targetTagId;
          await areaService.updateArea(
            area: migrated,
            name: name,
            colorValue: _selectedColor,
            strokes: strokesJson,
            layerId: layerId,
          );
          targetTagId = migrated.tagId;
          _tagAreasByLayerId[layerId] = [migrated];
          savedCount++;
        }

        // 清理未迁移的旧全局复用记录，防止跨层残留。
        for (final leftoverGlobal in remainingGlobals) {
          await areaService.deleteArea(leftoverGlobal, deleteTag: false);
        }
        _globalTagAreas = [];

        sendOverlayCommand('reload_data');
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('区域 "$name" 已保存：更新/新建$savedCount层，清除$deletedCount层'),
            backgroundColor: Colors.green,
            duration: const Duration(seconds: 1),
          ),
        );
      } else if (widget.area != null) {
        if (!_hasValidStrokes(_strokes)) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('请绘制区域范围'),
              backgroundColor: Colors.orange,
            ),
          );
          return;
        }
        await areaService.updateArea(
          area: widget.area!,
          name: name,
          colorValue: _selectedColor,
          strokes: AreaDrawCodec.encodeStrokes(_strokes),
          layerId: _selectedLayer!.id,
        );
        sendOverlayCommand('reload_data');
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('区域 "$name" 更新成功'),
            backgroundColor: Colors.green,
          ),
        );
      } else {
        if (!_hasValidStrokes(_strokes)) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('请绘制区域范围'),
              backgroundColor: Colors.orange,
            ),
          );
          return;
        }
        await areaService.createArea(
          name: name,
          colorValue: _selectedColor,
          strokes: AreaDrawCodec.encodeStrokes(_strokes),
          mapId: widget.gameMap!.id,
          layerId: _selectedLayer!.id,
          existingTagId: widget.existingTagId,
        );
        sendOverlayCommand('reload_data');
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('区域 "$name" 创建成功'),
            backgroundColor: Colors.green,
            duration: const Duration(seconds: 1),
          ),
        );
      }

      _allowPopBypass = true;
      Navigator.pop(context, true);
    } catch (e) {
      if (!mounted) return;
      final message = e is StateError ? e.message : '$e';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(message),
          backgroundColor: Colors.red,
        ),
      );
    } finally {
      if (mounted) {
        setState(() => _isSaving = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_selectedLayer == null) {
      _photoViewDetached = true;
      return Scaffold(
        appBar: AppBar(
          title: Text(widget.isImpactAreaMode ? '绘制爆点区域' : '绘制区域'),
        ),
        body: Center(
          child: _isLoadingLayer
              ? const CircularProgressIndicator()
              : const Text('关联楼层不存在'),
        ),
      );
    }

    final isCompactToolbar = MediaQuery.of(context).size.width < 700;
    final overlayOpacity =
        widget.isImpactAreaMode ? ref.watch(impactAreaOpacityProvider) : 0.5;
    final drawColor = Color(_selectedColor);
    final hasUnsaved = _hasUnsavedChanges;
    _lastReportedUnsaved = hasUnsaved;
    final isActionLocked = _isSaving || _isLoadingTagAreas;

    return PopScope(
      canPop: !_isSaving && !hasUnsaved,
      onPopInvokedWithResult: _handlePopInvoked,
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: _handlePageKeyEvent,
        child: FocusScope(
          child: Scaffold(
            backgroundColor: Theme.of(context).scaffoldBackgroundColor,
            appBar: AppBar(
              title: Text(
                widget.isImpactAreaMode
                    ? '绘制爆点区域'
                    : '绘制区域 - ${_selectedLayer!.name}',
              ),
              actions: [
                if (!widget.isImpactAreaMode && _availableLayers.length > 1)
                  IconButton(
                    icon: const Icon(Icons.layers_outlined),
                    tooltip: '切换所属楼层',
                    onPressed: isActionLocked ? null : _selectLayer,
                  ),
                IconButton(
                  icon: const Icon(Icons.undo),
                  onPressed: (_canUndo && !isActionLocked) ? _undo : null,
                  tooltip: '撤销 (Ctrl+Z)',
                ),
                IconButton(
                  icon: const Icon(Icons.redo),
                  onPressed: (_canRedo && !isActionLocked) ? _redo : null,
                  tooltip: '重做 (Ctrl+Y)',
                ),
                IconButton(
                  icon: const Icon(Icons.delete_outline),
                  onPressed: (_canUndo && !isActionLocked) ? _clear : null,
                  tooltip: '清除',
                ),
              ],
            ),
            body: Column(
              children: [
                if (!widget.isImpactAreaMode) _buildAreaMetaHeader(),
                Expanded(
                  child: Focus(
                    focusNode: _canvasFocusNode,
                    autofocus: true,
                    child: ClipRect(
                      child: LayoutBuilder(builder: (context, constraints) {
                        if (constraints.maxWidth <= 0 ||
                            constraints.maxHeight <= 0) {
                          _photoViewDetached = true;
                          return const ColoredBox(color: Colors.black);
                        }
                        if (_photoViewDetached) {
                          _photoViewDetached = false;
                          // 重挂前复位控制器并同步 prevValue，避免 PhotoView 首帧沿用旧缩放
                          _photoViewController.reset();
                          _photoViewController.prevValue =
                              _photoViewController.value;
                        }
                        final imageBounds = AreaDrawCodec.computeImageBounds(
                          constraints.maxWidth,
                          constraints.maxHeight,
                        );
                        final layerFallback = Container(
                          width: constraints.maxWidth,
                          height: constraints.maxHeight,
                          color: Colors.black,
                        );
                        final layerProvider =
                            imageProviderFromPath(_selectedLayer!.assetPath);
                        final Widget layerBackground = layerProvider == null
                            ? layerFallback
                            : Image(
                                image: layerProvider,
                                width: constraints.maxWidth,
                                height: constraints.maxHeight,
                                fit: BoxFit.contain,
                                errorBuilder: (_, __, ___) => layerFallback,
                              );
                        return Listener(
                          onPointerDown: (_) {
                            if (!isActionLocked && !_canvasFocusNode.hasFocus) {
                              _canvasFocusNode.requestFocus();
                            }
                          },
                          onPointerSignal: (event) {
                            if (event is PointerScrollEvent) {
                              _handleMouseWheelZoom(event, constraints);
                            }
                          },
                          child: Stack(
                            children: [
                              PhotoView.customChild(
                                controller: _photoViewController,
                                backgroundDecoration:
                                    const BoxDecoration(color: Colors.black),
                                minScale: PhotoViewComputedScale.contained *
                                    _minZoomScale,
                                maxScale: PhotoViewComputedScale.covered *
                                    _maxZoomScale,
                                initialScale: PhotoViewComputedScale.contained,
                                child: StreamBuilder<PhotoViewControllerValue>(
                                  stream:
                                      _photoViewController.outputStateStream,
                                  initialData: _photoViewController.value,
                                  builder: (context, snapshot) {
                                    final scale = snapshot.data?.scale ?? 1.0;
                                    final markerScale = 1.0 / scale;

                                    return Stack(
                                      key: _stackKey,
                                      children: [
                                        layerBackground,
                                        if (widget.isImpactAreaMode &&
                                            widget.impactX != null &&
                                            widget.impactY != null)
                                          ImpactReferenceMarker(
                                            imageBounds: imageBounds,
                                            markerScale: markerScale,
                                            impactX: widget.impactX!,
                                            impactY: widget.impactY!,
                                          ),
                                        Positioned.fill(
                                          child: IgnorePointer(
                                            ignoring: isActionLocked ||
                                                !_isDrawingActive,
                                            child: GestureDetector(
                                              behavior: HitTestBehavior.opaque,
                                              onTapDown: (d) =>
                                                  _onCanvasTapDown(
                                                d,
                                                imageBounds,
                                                scale,
                                              ),
                                              onTapUp: _onCanvasTapUp,
                                              onTapCancel:
                                                  _cancelActiveDrawGesture,
                                              onPanStart: (d) => _onPanStart(
                                                d,
                                                imageBounds,
                                                scale,
                                              ),
                                              onPanUpdate: (d) =>
                                                  _onPanUpdate(d, imageBounds),
                                              onPanEnd: _onPanEnd,
                                              onPanCancel:
                                                  _cancelActiveDrawGesture,
                                              child: CustomPaint(
                                                size: constraints.biggest,
                                                painter: AreaStrokePainter(
                                                  strokes: _strokes,
                                                  currentStroke: _currentStroke,
                                                  currentStrokeWidthRatio:
                                                      _currentStrokeWidthRatio,
                                                  currentIsEraser:
                                                      _isEraserMode,
                                                  currentIsSquare:
                                                      _currentStrokeSquare,
                                                  penPoints: _penPoints,
                                                  color: drawColor,
                                                  opacity: overlayOpacity,
                                                  imageBounds: imageBounds,
                                                  markerScale: markerScale,
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ],
                                    );
                                  },
                                ),
                              ),
                              if (_isLoadingTagAreas)
                                const Positioned.fill(
                                  child: ColoredBox(
                                    color: Colors.black45,
                                    child: Center(
                                        child: CircularProgressIndicator()),
                                  ),
                                ),
                            ],
                          ),
                        );
                      }),
                    ),
                  ),
                ),
                IgnorePointer(
                  ignoring: isActionLocked,
                  child: Opacity(
                    opacity: isActionLocked ? 0.55 : 1.0,
                    child: AreaDrawBottomToolbar(
                      compact: isCompactToolbar,
                      drawColor: drawColor,
                      isImpactAreaMode: widget.isImpactAreaMode,
                      activeTool: _activeTool,
                      brushRatio: _brushRatio,
                      squareBrush: _squareBrush,
                      penPointCount: _penPoints.length,
                      shapeSize: _shapeSize,
                      hasActiveShape: _activeShapeIndex != -1,
                      onSelectTool: _switchTool,
                      onSave: _save,
                      onSquareBrushChanged: (square) =>
                          setState(() => _squareBrush = square),
                      onBrushRatioChanged: (val) =>
                          setState(() => _brushRatio = val),
                      onCommitPen: () => setState(() => _commitPenPolygon()),
                      onClearPen: () => setState(_discardIncompletePenPoints),
                      onShapeSizeChanged: (val) {
                        setState(() => _shapeSize = val);
                        _updateActivePresetShape();
                      },
                      onStartNewShape: _startNewShape,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildAreaMetaHeader() {
    final isActionLocked = _isSaving || _isLoadingTagAreas;
    return Container(
      padding: const EdgeInsets.all(12),
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: Row(
        children: [
          if (!widget.lockName)
            Expanded(
              child: TextField(
                controller: _nameController,
                focusNode: _nameFocusNode,
                enabled: !isActionLocked,
                decoration: const InputDecoration(
                  labelText: '区域名称',
                  hintText: '如: A大, 中路...',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
            )
          else
            Expanded(
              child: Container(
                height: 40,
                alignment: Alignment.centerLeft,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: Theme.of(context).colorScheme.outlineVariant,
                  ),
                ),
                child: Text(
                  '绑定标签：${_nameController.text.trim().isEmpty ? "未命名标签" : _nameController.text.trim()}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13),
                ),
              ),
            ),
          const SizedBox(width: 12),
          GestureDetector(
            onTap: isActionLocked
                ? null
                : () async {
                    final color = await showTagColorPickerDialog(
                      context,
                      initialColor: _selectedColor,
                    );
                    if (color != null) {
                      setState(() {
                        _hasPickedColor = true;
                        _selectedColor = color;
                        if (_isTagBoundMultiLayerMode) {
                          for (final entry
                              in _draftByLayerId.entries.toList()) {
                            _draftByLayerId[entry.key] = LayerDraft(
                              name: entry.value.name,
                              colorValue: color,
                              strokes: entry.value.strokes,
                            );
                          }
                        }
                      });
                      _cacheCurrentLayerDraft();
                      _rememberLastUsedColor(color);
                    }
                  },
            child: Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: Color(_selectedColor).withValues(alpha: 0.22),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Color(_selectedColor)),
              ),
              child: Icon(
                Icons.palette,
                color: Color(_selectedColor),
                size: 20,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
