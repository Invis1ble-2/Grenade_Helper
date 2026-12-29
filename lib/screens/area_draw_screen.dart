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
import '../utils/dialog_route_guards.dart';
import '../utils/isar_lifecycle_guards.dart';
import '../utils/map_canvas_geometry.dart';
import '../widgets/color_picker_widget.dart';
import '../widgets/path_image_provider.dart';
import '../widgets/responsive_scale_box.dart';
import 'area_draw/area_draw_models.dart';
import 'area_draw/area_draw_toolbar.dart';
import 'area_draw/area_stroke_painter.dart';

part 'area_draw/area_draw_actions_part.dart';

// 弹出楼层选择对话框，供区域管理、标签管理与区域绘制页复用
Future<MapLayer?> showSelectMapLayerDialog(
  BuildContext context,
  List<MapLayer> layers, {
  String title = '选择楼层',
  int? selectedLayerId,
}) {
  if (!context.isCurrentRoute) return Future<MapLayer?>.value(null);
  final closeGuard = DialogCloseGuard();
  return showDialog<MapLayer>(
    context: context,
    builder: (ctx) => AlertDialog(
      scrollable: true,
      title: Text(title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: layers
            .map(
              (l) => ListTile(
                title: Text(l.name),
                trailing: selectedLayerId != null && l.id == selectedLayerId
                    ? const Icon(Icons.check)
                    : null,
                onTap: () => closeGuard.pop(ctx, l),
              ),
            )
            .toList(),
      ),
    ),
  );
}

// 单层地图直接返回唯一楼层，多层地图弹出楼层选择框
Future<MapLayer?> pickOrDefaultMapLayer(
  BuildContext context,
  List<MapLayer> layers, {
  String title = '选择楼层',
  int? selectedLayerId,
}) async {
  if (layers.isEmpty) return null;
  if (layers.length == 1) return layers.first;
  return showSelectMapLayerDialog(
    context,
    layers,
    title: title,
    selectedLayerId: selectedLayerId,
  );
}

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

  void _rebuild([VoidCallback? fn]) => setState(fn ?? () {});

  @override
  void initState() {
    super.initState();
    _photoViewController = PhotoViewController();
    _canvasFocusNode = FocusNode();
    _nameController.addListener(_handleNameChanged);

    if (widget.isImpactAreaMode) {
      _selectedColor = resolveImpactDrawColor(widget.grenadeType).toARGB32();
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
            appBar: () {
              final appBarActionStyle = IconButton.styleFrom(
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                minimumSize: const Size(36, 36),
              );
              Widget compactAction({
                required IconData icon,
                required String tooltip,
                required VoidCallback? onPressed,
              }) =>
                  IconButton(
                    icon: Icon(icon),
                    tooltip: tooltip,
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    style: appBarActionStyle,
                    constraints:
                        const BoxConstraints(minWidth: 36, minHeight: 36),
                    onPressed: onPressed,
                  );
              return AppBar(
                titleSpacing: 8,
                title: Text(
                  widget.isImpactAreaMode
                      ? '绘制爆点区域'
                      : '绘制区域 - ${_selectedLayer!.name}',
                ),
                actions: [
                  if (!widget.isImpactAreaMode && _availableLayers.length > 1)
                    compactAction(
                      icon: Icons.layers_outlined,
                      tooltip: '切换所属楼层',
                      onPressed: isActionLocked ? null : _selectLayer,
                    ),
                  compactAction(
                    icon: Icons.undo,
                    tooltip: '撤销 (Ctrl+Z)',
                    onPressed: (_canUndo && !isActionLocked) ? _undo : null,
                  ),
                  compactAction(
                    icon: Icons.redo,
                    tooltip: '重做 (Ctrl+Y)',
                    onPressed: (_canRedo && !isActionLocked) ? _redo : null,
                  ),
                  compactAction(
                    icon: Icons.delete_outline,
                    tooltip: '清除',
                    onPressed: (_canUndo && !isActionLocked) ? _clear : null,
                  ),
                ],
              );
            }(),
            body: LayoutBuilder(
              builder: (context, bodyConstraints) {
                final constrainPanels = bodyConstraints.hasBoundedHeight &&
                    bodyConstraints.maxHeight.isFinite &&
                    context.effectiveTextScale > 1.2;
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
                      key: const ValueKey('area_draw_viewport'),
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
                              resetPhotoViewOnReattach(_photoViewController);
                            }
                            final imageBounds =
                                AreaDrawCodec.computeImageBounds(
                              constraints.maxWidth,
                              constraints.maxHeight,
                            );
                            final showUpperOnLower =
                                ref.watch(showUpperFloorOnLowerProvider);
                            final Widget layerBackground = ContainedLayerImage(
                              path: _selectedLayer!.assetPath,
                              underlayPath: resolveDualFloorUnderlayPath(
                                enabled: showUpperOnLower,
                                currentLayer: _selectedLayer,
                                knownLayers: _availableLayers,
                              ),
                              width: constraints.maxWidth,
                              height: constraints.maxHeight,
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
                                if (event is PointerScrollEvent &&
                                    constraints.hasBoundedWidth &&
                                    constraints.hasBoundedHeight) {
                                  handlePhotoViewWheelZoom(
                                    _photoViewController,
                                    event,
                                    constraints.biggest,
                                    minScaleMultiplier: _minZoomScale,
                                    maxScaleMultiplier: _maxZoomScale,
                                  );
                                }
                              },
                              child: Stack(
                                children: [
                                  PhotoView.customChild(
                                    controller: _photoViewController,
                                    backgroundDecoration: const BoxDecoration(
                                        color: Colors.black),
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
