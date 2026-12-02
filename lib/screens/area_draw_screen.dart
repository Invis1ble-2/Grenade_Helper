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
  // 钢笔与预设形状仅在 tapDown 暂存起点，待 tapUp 校验后再落盘
  ({DrawTool tool, Offset localPosition, int? penHitIndex})? _pendingCanvasTap;
  bool _isPanDrawing = false;
  bool _suppressPanStrokeUntilEnd = false;
  final Set<int> _activeCanvasPointers = <int>{};
  bool _multiTouchGestureActive = false;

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
  bool _isHandlingDialog = false;

  bool get _isActionLocked =>
      _isSaving || _isLoadingTagAreas || _isHandlingDialog || _isClosingPage;
  String _initialName = '';
  int _initialColor = 0xFF4CAF50;
  String _initialSingleLayerStrokesJson = '[]';
  int? _initialLayerId;
  Map<int, String> _initialLayerStrokesByLayerId = {};
  bool _hasInitializedUnsavedBaseline = false;
  bool _allowPopBypass = false;
  bool _isConfirmingDiscard = false;
  bool _isClosingPage = false;
  bool _lastReportedUnsaved = false;

  bool get _isTagBoundMultiLayerMode =>
      !widget.isImpactAreaMode && widget.existingTagId != null;
  bool get _isCreateMultiLayerMode =>
      !widget.isImpactAreaMode &&
      widget.area == null &&
      widget.existingTagId == null &&
      _availableLayers.length > 1;
  bool get _isDraftMultiLayerMode =>
      _isTagBoundMultiLayerMode || _isCreateMultiLayerMode;

  bool get _isDrawingActive => _activeTool != DrawTool.move;
  bool get _isEraserMode => _activeTool == DrawTool.eraser;
  bool get _hasForegroundContent =>
      _strokes.any((s) => !s.isEraser) ||
      (_activeShape != null && !_activeShape!.isEraser) ||
      _penPoints.length >= 3;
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
    _initialLayerId = _selectedLayer?.id;
    if (!_isTagBoundMultiLayerMode) {
      _initialSingleLayerStrokesJson = AreaDrawCodec.encodeStrokes(_strokes);
      _initialLayerStrokesByLayerId = {};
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
        if (_isCreateMultiLayerMode) {
          for (final entry in _draftByLayerId.entries.toList()) {
            _draftByLayerId[entry.key] = LayerDraft(
              name: entry.value.name,
              colorValue: savedColor,
              strokes: entry.value.strokes,
              redoStack: entry.value.redoStack,
            );
          }
        }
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
      setState(() => _isLoadingTagAreas = true);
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
      if (globalAreas.isNotEmpty) {
        final sourceGlobal = widget.area != null && widget.area!.layerId == null
            ? widget.area!
            : globalAreas.first;
        // 优先为当前编辑层填充草稿，并同步初始化其余尚未配置楼层的全楼层草稿。
        if (targetLayerId != null) {
          _draftByLayerId.putIfAbsent(
            targetLayerId,
            () => LayerDraft(
              name: sourceGlobal.name,
              colorValue: sourceGlobal.colorValue,
              strokes: AreaDrawCodec.decodeStrokes(sourceGlobal.strokes),
            ),
          );
        }
        for (final layer in _availableLayers) {
          _draftByLayerId.putIfAbsent(
            layer.id,
            () => LayerDraft(
              name: sourceGlobal.name,
              colorValue: sourceGlobal.colorValue,
              strokes: AreaDrawCodec.decodeStrokes(sourceGlobal.strokes),
            ),
          );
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
      if (mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('加载标签区域失败：$e'),
              backgroundColor: Colors.red,
            ),
          );
        });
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
    if (_isDraftMultiLayerMode) {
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
      setState(() => _lastReportedUnsaved = dirty);
    }
  }

  Future<void> _handlePopInvoked(bool didPop, Object? result) async {
    if (didPop ||
        _isSaving ||
        _isClosingPage ||
        _isConfirmingDiscard ||
        !_hasUnsavedChanges ||
        !(ModalRoute.of(context)?.isCurrent ?? true)) {
      return;
    }
    _isConfirmingDiscard = true;
    try {
      var isDialogClosing = false;
      void closeDiscardDialog(BuildContext ctx, bool shouldDiscard) {
        if (!ctx.mounted ||
            isDialogClosing ||
            !(ModalRoute.of(ctx)?.isCurrent ?? true)) {
          return;
        }
        isDialogClosing = true;
        Navigator.pop(ctx, shouldDiscard);
      }

      final discard = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          scrollable: true,
          title: const Text('放弃未保存的更改？'),
          content: const Text('当前绘制或编辑内容尚未保存，退出后将丢失这些更改。'),
          actions: [
            TextButton(
              onPressed: () => closeDiscardDialog(ctx, false),
              child: const Text('继续编辑'),
            ),
            TextButton(
              onPressed: () => closeDiscardDialog(ctx, true),
              style: TextButton.styleFrom(foregroundColor: Colors.red),
              child: const Text('放弃更改'),
            ),
          ],
        ),
      );
      if (discard == true &&
          mounted &&
          !_isClosingPage &&
          (ModalRoute.of(context)?.isCurrent ?? true)) {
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
    for (final entry in _draftByLayerId.entries.toList()) {
      if (entry.value.name != sharedName) {
        _draftByLayerId[entry.key] = LayerDraft(
          name: sharedName,
          colorValue: entry.value.colorValue,
          strokes: entry.value.strokes,
          redoStack: entry.value.redoStack,
        );
      }
    }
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

    setState(() {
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
      if (_isEraserMode && !_hasForegroundContent) return;
      setState(() {
        _activeShape = null;
        _currentStroke = [ratio];
        _currentStrokeWidthRatio = _brushRatio;
        _currentStrokeSquare = _squareBrush;
      });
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
        setState(() => _currentStroke = []);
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
      final hitIdx = _hitTestPenVertex(upRatio, imageBounds, scale) ??
          pending.penHitIndex;
      if (hitIdx == 0 && _penPoints.length >= 3) {
        setState(() => _commitPenPolygon());
        return;
      }
      if (hitIdx != null) {
        return;
      }
      setState(() {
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
      if (_isEraserMode && !_hasForegroundContent) return;
      setState(() {
        _activeShape = null;
        _currentStroke = [ratio];
        _currentStrokeWidthRatio = _brushRatio;
        _currentStrokeSquare = _squareBrush;
      });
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
    final wasPanDrawing = _isPanDrawing;
    final wasSuppressed = _suppressPanStrokeUntilEnd;
    _isPanDrawing = false;
    _suppressPanStrokeUntilEnd = false;
    if (wasSuppressed || !wasPanDrawing) {
      _draggingPenPointIndex = null;
      if (_currentStroke.isNotEmpty) {
        setState(() => _currentStroke = []);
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
    setState(() {
      _currentStroke = [];
      _draggingPenPointIndex = null;
    });
  }

  // PanGestureRecognizer 败给 TapGestureRecognizer 时也会触发 onPanCancel，仅清理已开始的平移绘制
  void _cancelActivePanGesture() {
    _isPanDrawing = false;
    _suppressPanStrokeUntilEnd = false;
    if (_currentStroke.isEmpty && _draggingPenPointIndex == null) return;
    setState(() {
      _currentStroke = [];
      _draggingPenPointIndex = null;
    });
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
      setState(() => _currentStroke = []);
      return;
    }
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

  void _switchTool(DrawTool nextTool) {
    if (_activeTool == nextTool) return;
    _pendingCanvasTap = null;
    _isPanDrawing = false;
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
    if (!_canUndo && _activeShape == null) return;
    setState(() {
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
    setState(() {
      _interruptActiveStrokeForHistory();
      final item = _redoStack.removeLast();
      if (item is Offset) {
        _penPoints.add(item);
        _activeShape = null;
      } else if (item is DrawStroke) {
        _strokes.add(item);
        final matchesActiveShapeTool = item.isShape &&
            ((item.shapeType == 1 && _activeTool == DrawTool.circle) ||
                (item.shapeType == 2 && _activeTool == DrawTool.square));
        _activeShape = matchesActiveShapeTool ? item : null;
      }
    });
    _cacheCurrentLayerDraft();
  }

  void _clear() {
    _pendingCanvasTap = null;
    _isPanDrawing = false;
    _suppressPanStrokeUntilEnd = false;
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
    if (_isActionLocked ||
        _availableLayers.length <= 1 ||
        _selectedLayer == null ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    setState(() => _isHandlingDialog = true);
    try {
      _pendingCanvasTap = null;
      _isPanDrawing = false;
      if (_currentStroke.isNotEmpty) {
        _finishFreehandStroke();
      }
      var isDialogClosing = false;
      final selected = await showDialog<MapLayer>(
        context: context,
        builder: (ctx) => AlertDialog(
          scrollable: true,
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
                    onTap: () {
                      if (!ctx.mounted ||
                          isDialogClosing ||
                          !(ModalRoute.of(ctx)?.isCurrent ?? true)) {
                        return;
                      }
                      isDialogClosing = true;
                      Navigator.pop(ctx, l);
                    },
                  ),
                )
                .toList(),
          ),
        ),
      );
      if (!mounted || selected == null || selected.id == _selectedLayer!.id) {
        return;
      }
      if (_currentStroke.isNotEmpty) {
        _finishFreehandStroke();
      }
      if (_penPoints.isNotEmpty) {
        _commitPenPolygon();
      }
      if (_isDraftMultiLayerMode) {
        _cacheCurrentLayerDraft();
        _syncSharedNameToDrafts(_nameController.text.trim());
        await _loadLayerAreaState(selected.id, preserveCurrentName: true);
        return;
      }
      setState(() => _selectedLayer = selected);
    } finally {
      if (mounted) {
        setState(() => _isHandlingDialog = false);
      } else {
        _isHandlingDialog = false;
      }
    }
  }

  Future<void> _pickTagColor() async {
    if (_isActionLocked || ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    setState(() => _isHandlingDialog = true);
    try {
      final color = await showTagColorPickerDialog(
        context,
        initialColor: _selectedColor,
      );
      if (!mounted || color == null) return;
      setState(() {
        _hasPickedColor = true;
        _selectedColor = color;
        if (_isDraftMultiLayerMode) {
          for (final entry in _draftByLayerId.entries.toList()) {
            _draftByLayerId[entry.key] = LayerDraft(
              name: entry.value.name,
              colorValue: color,
              strokes: entry.value.strokes,
              redoStack: entry.value.redoStack,
            );
          }
        }
      });
      _cacheCurrentLayerDraft();
      _rememberLastUsedColor(color);
    } finally {
      if (mounted) {
        setState(() => _isHandlingDialog = false);
      } else {
        _isHandlingDialog = false;
      }
    }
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
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('数据库已关闭，无法保存区域'),
          backgroundColor: Colors.red,
        ),
      );
    }
    return true;
  }

  Future<void> _save() async {
    if (_isSaving ||
        _isLoadingTagAreas ||
        _isClosingPage ||
        !(ModalRoute.of(context)?.isCurrent ?? true)) {
      return;
    }
    setState(() => _isSaving = true);
    try {
      _pendingCanvasTap = null;
      _isPanDrawing = false;
      if (_currentStroke.isNotEmpty) {
        _finishFreehandStroke();
      }
      if (_penPoints.isNotEmpty) {
        setState(() => _commitPenPolygon());
      }

      if (widget.isImpactAreaMode) {
        if (mounted &&
            !_isClosingPage &&
            (ModalRoute.of(context)?.isCurrent ?? true)) {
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
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('请输入区域名称'),
            backgroundColor: Colors.orange,
          ),
        );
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
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('请至少绘制一个楼层的区域范围'),
              backgroundColor: Colors.orange,
            ),
          );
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
          if (!_abortSaveIfDbClosed(isar) && mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('保存区域失败，未修改现有数据'),
                backgroundColor: Colors.red,
              ),
            );
          }
          return;
        }
        if (_abortSaveIfDbClosed(isar)) return;

        // 事务提交成功后再同步内存映射，避免失败回滚时破坏原有状态。
        _tagAreasByLayerId = saveResult.areasByLayerId;
        _globalTagAreas = [];

        sendOverlayCommand('reload_data');
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '区域 "$name" 已保存：更新/新建${saveResult.savedCount}层，清除${saveResult.deletedCount}层',
            ),
            backgroundColor: Colors.green,
            duration: const Duration(seconds: 1),
          ),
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
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('请至少绘制一个楼层的区域范围'),
              backgroundColor: Colors.orange,
            ),
          );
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
          if (!_abortSaveIfDbClosed(isar) && mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('创建区域失败，未写入任何楼层数据'),
                backgroundColor: Colors.red,
              ),
            );
          }
          return;
        }
        if (_abortSaveIfDbClosed(isar, createdArea: createdAreas.first)) {
          return;
        }
        final savedCount = createdAreas.length;
        sendOverlayCommand('reload_data');
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              savedCount > 1
                  ? '区域 "$name" 已创建（覆盖 $savedCount 层）'
                  : '区域 "$name" 创建成功',
            ),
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
        if (_abortSaveIfDbClosed(isar)) return;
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
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('区域 "$name" 创建成功'),
            backgroundColor: Colors.green,
            duration: const Duration(seconds: 1),
          ),
        );
      }

      if (mounted &&
          !_isClosingPage &&
          (ModalRoute.of(context)?.isCurrent ?? true)) {
        _isClosingPage = true;
        _allowPopBypass = true;
        Navigator.pop(context, true);
      }
    } catch (e) {
      if (!mounted) return;
      final isDbClosed = !ref.read(isarProvider).isOpen;
      final message = isDbClosed
          ? '数据库已关闭，无法保存区域'
          : (e is StateError ? e.message : '$e');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(message),
          backgroundColor: Colors.red,
        ),
      );
    } finally {
      if (!_isClosingPage) {
        if (mounted) {
          setState(() => _isSaving = false);
        } else {
          _isSaving = false;
        }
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
    final isActionLocked = _isActionLocked;

    return PopScope(
      canPop: !_isSaving && !_isClosingPage && !hasUnsaved,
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
            body: LayoutBuilder(
              builder: (context, bodyConstraints) {
                final textScale = MediaQuery.textScalerOf(context).scale(1.0);
                final constrainPanels = bodyConstraints.hasBoundedHeight &&
                    bodyConstraints.maxHeight.isFinite &&
                    textScale > 1.2;
                Widget wrapPanel(Widget child, double maxHeightRatio) {
                  if (!constrainPanels) return child;
                  return ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight: bodyConstraints.maxHeight * maxHeightRatio,
                    ),
                    child: SingleChildScrollView(child: child),
                  );
                }

                return Column(
                  children: [
                    if (!widget.isImpactAreaMode)
                      wrapPanel(_buildAreaMetaHeader(), 0.22),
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
                            final layerProvider = imageProviderFromPath(
                                _selectedLayer!.assetPath);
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
                              onPointerDown: (event) {
                                if (_activeCanvasPointers.isEmpty) {
                                  _suppressPanStrokeUntilEnd = false;
                                }
                                _activeCanvasPointers.add(event.pointer);
                                if (_activeCanvasPointers.length > 1) {
                                  _multiTouchGestureActive = true;
                                  _cancelActiveDrawGesture();
                                }
                                if (!isActionLocked &&
                                    !_canvasFocusNode.hasFocus) {
                                  _canvasFocusNode.requestFocus();
                                }
                              },
                              onPointerUp: (event) {
                                _activeCanvasPointers.remove(event.pointer);
                                if (_activeCanvasPointers.isEmpty) {
                                  _multiTouchGestureActive = false;
                                }
                              },
                              onPointerCancel: (event) {
                                _activeCanvasPointers.remove(event.pointer);
                                if (_activeCanvasPointers.isEmpty) {
                                  _multiTouchGestureActive = false;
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
                                    initialScale:
                                        PhotoViewComputedScale.contained,
                                    child:
                                        StreamBuilder<PhotoViewControllerValue>(
                                      stream: _photoViewController
                                          .outputStateStream,
                                      initialData: _photoViewController.value,
                                      builder: (context, snapshot) {
                                        final scale =
                                            snapshot.data?.scale ?? 1.0;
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
                                                  behavior:
                                                      HitTestBehavior.opaque,
                                                  dragStartBehavior:
                                                      DragStartBehavior.down,
                                                  onTapDown: (d) =>
                                                      _onCanvasTapDown(
                                                    d,
                                                    imageBounds,
                                                    scale,
                                                  ),
                                                  onTapUp: (d) =>
                                                      _onCanvasTapUp(
                                                    d,
                                                    imageBounds,
                                                    scale,
                                                  ),
                                                  onTapCancel:
                                                      _cancelActiveDrawGesture,
                                                  onPanStart: (d) =>
                                                      _onPanStart(
                                                    d,
                                                    imageBounds,
                                                    scale,
                                                  ),
                                                  onPanUpdate: (d) =>
                                                      _onPanUpdate(
                                                          d, imageBounds),
                                                  onPanEnd: _onPanEnd,
                                                  onPanCancel:
                                                      _cancelActivePanGesture,
                                                  child: CustomPaint(
                                                    size: constraints.biggest,
                                                    painter: AreaStrokePainter(
                                                      strokes: _strokes,
                                                      currentStroke:
                                                          _currentStroke,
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
                    wrapPanel(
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
                            onCommitPen: () =>
                                setState(() => _commitPenPolygon()),
                            onClearPen: () =>
                                setState(_discardIncompletePenPoints),
                            onShapeSizeChanged: (val) {
                              setState(() => _shapeSize = val);
                              _updateActivePresetShape();
                            },
                            onStartNewShape: _startNewShape,
                          ),
                        ),
                      ),
                      0.42,
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildAreaMetaHeader() {
    final isActionLocked = _isActionLocked;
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
                constraints: const BoxConstraints(minHeight: 40),
                alignment: Alignment.centerLeft,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 6,
                ),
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
            onTap: isActionLocked ? null : _pickTagColor,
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
