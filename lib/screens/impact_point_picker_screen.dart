import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:isar_community/isar.dart';
import 'package:photo_view/photo_view.dart';

import '../models.dart';
import '../providers.dart';
import '../widgets/path_image_provider.dart';
import 'area_draw/area_draw_models.dart';
import 'impact_picker/impact_picker_painters.dart';
import 'impact_picker/impact_picker_widgets.dart';

/// 爆点坐标选择/查看页面
class ImpactPointPickerScreen extends ConsumerStatefulWidget {
  final int grenadeId;
  final double? initialX;
  final double? initialY;
  final double throwX;
  final double throwY;
  final int layerId;
  final String? existingStrokes;
  final int grenadeType;
  final bool readOnly;
  // 投掷点模式：爆点固定(initialX/Y)，点击地图设置投掷点(throwX/Y为初始值)
  final bool pickThrowPoint;
  final bool wallbangLineMode;

  const ImpactPointPickerScreen({
    super.key,
    required this.grenadeId,
    this.initialX,
    this.initialY,
    required this.throwX,
    required this.throwY,
    required this.layerId,
    this.existingStrokes,
    this.grenadeType = GrenadeType.smoke,
    this.readOnly = false,
    this.pickThrowPoint = false,
    this.wallbangLineMode = false,
  });

  @override
  ConsumerState<ImpactPointPickerScreen> createState() =>
      _ImpactPointPickerScreenState();
}

class _ImpactPointPickerScreenState
    extends ConsumerState<ImpactPointPickerScreen> {
  static const double _minZoomScale = 0.8;
  static const double _maxZoomScale = 5.0;

  late final PhotoViewController _photoViewController;
  bool _photoViewDetached = false;
  final GlobalKey _stackKey = GlobalKey();

  double? _selectedX;
  double? _selectedY;
  late final Offset _fixedPoint;
  MapLayer? _layer;
  bool _isLoadingLayer = true;
  bool _isClosing = false;
  List<DrawStroke> _drawingStrokes = const [];

  bool get _throwMode =>
      !widget.wallbangLineMode &&
      widget.pickThrowPoint &&
      widget.initialX != null &&
      widget.initialY != null;
  String get _targetName =>
      widget.wallbangLineMode ? '穿线方位' : (_throwMode ? '投掷点' : '爆点');

  @override
  void initState() {
    super.initState();
    _photoViewController = PhotoViewController();
    if (_throwMode) {
      _fixedPoint = Offset(widget.initialX!, widget.initialY!);
      // 投掷点与爆点重合视为未设置
      if (!isZeroLengthPointPair(
        widget.throwX,
        widget.throwY,
        widget.initialX!,
        widget.initialY!,
      )) {
        _selectedX = widget.throwX;
        _selectedY = widget.throwY;
      }
    } else {
      _fixedPoint = Offset(widget.throwX, widget.throwY);
      final isZeroWallbang = widget.wallbangLineMode &&
          widget.initialX != null &&
          widget.initialY != null &&
          isZeroLengthPointPair(
            widget.throwX,
            widget.throwY,
            widget.initialX!,
            widget.initialY!,
          );
      if (!isZeroWallbang) {
        _selectedX = widget.initialX;
        _selectedY = widget.initialY;
      }
    }
    _loadLayer();

    if (widget.readOnly &&
        widget.existingStrokes != null &&
        widget.existingStrokes!.isNotEmpty) {
      _drawingStrokes = AreaDrawCodec.decodeStrokes(widget.existingStrokes!);
    }
  }

  @override
  void dispose() {
    _photoViewController.dispose();
    super.dispose();
  }

  Future<void> _loadLayer() async {
    Isar? activeIsar;
    try {
      final isar = ref.read(isarProvider);
      activeIsar = isar;
      if (!isar.isOpen) return;
      _layer = await isar.mapLayers.get(widget.layerId);
    } on IsarError {
      if (activeIsar?.isOpen ?? false) rethrow;
    } finally {
      if (mounted) {
        setState(() => _isLoadingLayer = false);
      }
    }
  }

  Offset? _getLocalPosition(Offset globalPosition) {
    final RenderBox? box =
        _stackKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null) return null;

    final localPosition = box.globalToLocal(globalPosition);
    final size = box.size;
    final bounds = computePickerImageBounds(size.width, size.height);
    if (bounds.width <= 0 || bounds.height <= 0) return null;
    final tapX = localPosition.dx - bounds.offsetX;
    final tapY = localPosition.dy - bounds.offsetY;
    return Offset(tapX / bounds.width, tapY / bounds.height);
  }

  void _handleTap(TapUpDetails details) {
    final localRatio = _getLocalPosition(details.globalPosition);
    if (localRatio == null) return;

    if (localRatio.dx < 0 ||
        localRatio.dx > 1 ||
        localRatio.dy < 0 ||
        localRatio.dy > 1) {
      return;
    }
    if (_throwMode &&
        isZeroLengthPointPair(
          _fixedPoint.dx,
          _fixedPoint.dy,
          localRatio.dx,
          localRatio.dy,
        )) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('投掷点不能与爆点重合，请选择其他位置')),
      );
      return;
    }
    if (widget.wallbangLineMode &&
        isZeroLengthPointPair(
          widget.throwX,
          widget.throwY,
          localRatio.dx,
          localRatio.dy,
        )) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('穿线终点不能与穿点重合，请选择其他方位')),
      );
      return;
    }
    if (!_throwMode &&
        !widget.wallbangLineMode &&
        isZeroLengthPointPair(
          widget.throwX,
          widget.throwY,
          localRatio.dx,
          localRatio.dy,
        )) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('爆点不能与投掷点重合，请选择其他位置')),
      );
      return;
    }

    setState(() {
      _selectedX = localRatio.dx;
      _selectedY = localRatio.dy;
    });
  }

  bool _canClose() =>
      mounted && !_isClosing && (ModalRoute.of(context)?.isCurrent ?? true);

  void _confirmSelection() {
    if (!_canClose()) return;
    if (_selectedX != null && _selectedY != null) {
      _isClosing = true;
      Navigator.pop(context, Offset(_selectedX!, _selectedY!));
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(widget.wallbangLineMode
              ? '请先点击地图设置穿线方位'
              : '请先点击地图选择$_targetName位置'),
        ),
      );
    }
  }

  void _handleMouseWheelZoom(PointerScrollEvent event, Size viewportSize) {
    final double scrollDelta = event.scrollDelta.dy;
    if (scrollDelta == 0) return;

    final double zoomFactor = scrollDelta > 0 ? 0.9 : 1.1;
    final double currentScale = _photoViewController.scale ?? 1.0;
    final Offset currentPosition = _photoViewController.position;

    final double newScale =
        (currentScale * zoomFactor).clamp(_minZoomScale, _maxZoomScale);

    if ((newScale - currentScale).abs() < 0.0001) return;

    final Offset viewportCenter = viewportSize.center(Offset.zero);
    final Offset cursorPosition = event.localPosition - viewportCenter;
    final double scaleRatio = newScale / currentScale;
    final Offset newPosition =
        cursorPosition * (1 - scaleRatio) + currentPosition * scaleRatio;

    _photoViewController.updateMultiple(
      scale: newScale,
      position: newPosition,
    );
  }

  Color _getTypeColor() {
    switch (widget.grenadeType) {
      case GrenadeType.molotov:
        return Colors.orange;
      case GrenadeType.smoke:
      default:
        return Colors.white;
    }
  }

  String _resolveAppBarTitle() {
    if (widget.wallbangLineMode) {
      return widget.readOnly ? '查看穿线方位' : '设置穿线方位';
    }
    return widget.readOnly ? '查看爆点位置' : '选择$_targetName位置';
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoadingLayer) {
      _photoViewDetached = true;
      return const Scaffold(
        body: Center(child: CircularProgressIndicator()),
      );
    }
    if (_layer == null) {
      _photoViewDetached = true;
      return Scaffold(
        appBar: AppBar(
          leading: BackButton(
            onPressed: () async {
              if (!_canClose()) return;
              _isClosing = true;
              final popped = await Navigator.maybePop(context);
              if (!popped && mounted) {
                _isClosing = false;
              }
            },
          ),
          title: Text(_resolveAppBarTitle()),
          centerTitle: true,
        ),
        body: const Center(child: Text('关联楼层不存在')),
      );
    }

    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return Scaffold(
      backgroundColor: theme.scaffoldBackgroundColor,
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.close),
          onPressed: () {
            if (!_canClose()) return;
            _isClosing = true;
            Navigator.pop(context);
          },
        ),
        title: Text(_resolveAppBarTitle()),
        centerTitle: true,
        actions: [
          if (!widget.readOnly)
            TextButton(
              onPressed: _confirmSelection,
              child: Text(
                '确认',
                style: TextStyle(
                  color: colorScheme.primary,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: ClipRect(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  if (constraints.maxWidth <= 0 || constraints.maxHeight <= 0) {
                    _photoViewDetached = true;
                    return const ColoredBox(color: Colors.black);
                  }
                  if (_photoViewDetached) {
                    _photoViewDetached = false;
                    // 重挂前复位控制器并同步 prevValue，避免首帧沿用旧缩放
                    _photoViewController.reset();
                    _photoViewController.prevValue = _photoViewController.value;
                  }
                  final imageBounds = computePickerImageBounds(
                      constraints.maxWidth, constraints.maxHeight);
                  final viewportSize =
                      Size(constraints.maxWidth, constraints.maxHeight);

                  return Listener(
                    onPointerSignal: (event) {
                      if (event is PointerScrollEvent) {
                        _handleMouseWheelZoom(event, viewportSize);
                      }
                    },
                    child: PhotoView.customChild(
                      controller: _photoViewController,
                      backgroundDecoration:
                          const BoxDecoration(color: Colors.black),
                      minScale: PhotoViewComputedScale.contained * _minZoomScale,
                      maxScale: PhotoViewComputedScale.covered * _maxZoomScale,
                      initialScale: PhotoViewComputedScale.contained,
                      child: StreamBuilder<PhotoViewControllerValue>(
                        stream: _photoViewController.outputStateStream,
                        initialData: _photoViewController.value,
                        builder: (context, snapshot) {
                          final double scale = snapshot.data?.scale ?? 1.0;
                          final double markerScale = 1.0 / scale;

                          return Stack(
                            key: _stackKey,
                            children: [
                              GestureDetector(
                                onTapUp: widget.readOnly ? null : _handleTap,
                                child: _buildLayerImage(constraints),
                              ),
                              ..._buildPickerLayers(imageBounds, markerScale),
                            ],
                          );
                        },
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
          if (!widget.readOnly)
            ImpactPickerFooter(
              wallbangLineMode: widget.wallbangLineMode,
              hasSelection: _selectedX != null,
              targetName: _targetName,
            ),
        ],
      ),
    );
  }

  Widget _buildLayerImage(BoxConstraints constraints) {
    final provider = imageProviderFromPath(_layer!.assetPath);
    final fallback = Container(
      width: constraints.maxWidth,
      height: constraints.maxHeight,
      color: Colors.black,
    );
    if (provider == null) {
      return fallback;
    }
    return Image(
      image: provider,
      width: constraints.maxWidth,
      height: constraints.maxHeight,
      fit: BoxFit.contain,
      errorBuilder: (_, __, ___) => fallback,
    );
  }

  List<Widget> _buildPickerLayers(
    PickerImageBounds imageBounds,
    double markerScale,
  ) {
    final selected = _selectedX != null && _selectedY != null
        ? Offset(_selectedX!, _selectedY!)
        : null;
    final throwPoint = _throwMode ? selected : _fixedPoint;
    final impactPoint = _throwMode ? _fixedPoint : selected;
    final hasOverlappingThrowPoint = !widget.wallbangLineMode &&
        throwPoint != null &&
        impactPoint != null &&
        isZeroLengthPointPair(
          throwPoint.dx,
          throwPoint.dy,
          impactPoint.dx,
          impactPoint.dy,
        );

    return [
      if (throwPoint != null && !hasOverlappingThrowPoint)
        ImpactPointMarker.throwPoint(
          imageBounds: imageBounds,
          markerScale: markerScale,
          point: throwPoint,
        ),
      if (throwPoint != null &&
          impactPoint != null &&
          !hasOverlappingThrowPoint)
        _buildConnectionLine(imageBounds, markerScale, throwPoint, impactPoint),
      if (!widget.wallbangLineMode && impactPoint != null)
        ImpactPointMarker.impact(
          imageBounds: imageBounds,
          markerScale: markerScale,
          point: impactPoint,
        ),
      if (!widget.wallbangLineMode &&
          widget.readOnly &&
          _drawingStrokes.isNotEmpty)
        Positioned.fill(
          child: IgnorePointer(
            child: CustomPaint(
              painter: ImpactAreaPainter(
                strokes: _drawingStrokes,
                color: _getTypeColor(),
                imageBounds: imageBounds,
                opacity: 0.6,
              ),
            ),
          ),
        ),
    ];
  }

  Widget _buildConnectionLine(
    PickerImageBounds imageBounds,
    double markerScale,
    Offset from,
    Offset to,
  ) {
    if (!markerScale.isFinite || markerScale <= 0) {
      return const SizedBox.shrink();
    }
    final start = resolveFinitePickerCanvasPoint(
      from.dx,
      from.dy,
      imageBounds,
    );
    final end = resolveFinitePickerCanvasPoint(
      to.dx,
      to.dy,
      imageBounds,
    );
    if (start == null || end == null) return const SizedBox.shrink();
    final isWallbang = widget.wallbangLineMode;

    return Positioned.fill(
      child: IgnorePointer(
        child: CustomPaint(
          painter: DashedLinePainter(
            start: start,
            end: end,
            color: isWallbang
                ? Colors.cyanAccent.withValues(alpha: 0.9)
                : Colors.purpleAccent.withValues(alpha: 0.7),
            strokeWidth: 2 * markerScale,
            dashLength: (isWallbang ? 7 : 5) * markerScale,
            gapLength: (isWallbang ? 4 : 5) * markerScale,
            showArrow: isWallbang,
            arrowLength: 9.0 * markerScale,
          ),
        ),
      ),
    );
  }
}
