import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:isar_community/isar.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../main.dart' show sendOverlayCommand;
import '../models.dart';
import '../models/tag.dart';
import '../providers.dart';
import '../services/data_service.dart';
import '../services/favorite_folder_service.dart';
import '../services/impact_group_helper.dart';
import '../services/tag_service.dart';
import '../theme/app_design_system.dart';
import '../utils/async_serial_locks.dart';
import '../utils/dialog_route_guards.dart';
import '../utils/isar_lifecycle_guards.dart';
import '../widgets/grenade_tag_editor.dart';
import '../widgets/responsive_scale_box.dart';
import 'area_draw_screen.dart';
import 'grenade_detail/detail_badges_and_menus.dart';
import 'grenade_detail/detail_dialogs.dart';
import 'grenade_detail/detail_media_helpers.dart';
import 'grenade_detail/detail_step_widgets.dart';
import 'impact_point_picker_screen.dart';

export 'grenade_detail/video_player_widget.dart'
    show VideoPlayerWidget, VideoPlayerWidgetState;

part 'grenade_detail/grenade_detail_persistence_part.dart';
part 'grenade_detail/grenade_detail_step_media_part.dart';

/// 道具教学详情与编辑页面。
class GrenadeDetailScreen extends ConsumerStatefulWidget {
  final int grenadeId;
  final bool isEditing;
  // 为 true 时表示爆点已固定，改为设置投掷点坐标
  final bool pickThrowPoint;

  const GrenadeDetailScreen({
    super.key,
    required this.grenadeId,
    required this.isEditing,
    this.pickThrowPoint = false,
  });

  @override
  ConsumerState<GrenadeDetailScreen> createState() =>
      _GrenadeDetailScreenState();
}

class _GrenadeDetailScreenState extends ConsumerState<GrenadeDetailScreen> {
  static const String _authorHistoryKey = 'author_history';

  Grenade? grenade;
  bool _isLoading = true;
  bool _isHandlingPop = false;
  bool _isClosingPage = false;
  bool _isDeleteConfirmOpen = false;
  bool _isDeleting = false;
  bool _isAddingStep = false;
  bool _isHandlingFavorite = false;
  bool _isMediaOrRouteBusy = false;
  final Set<int> _busyStepIds = <int>{};
  Completer<void>? _deleteConfirmGate;
  int _inFlightWriteCount = 0;
  Completer<void>? _inFlightWriteDoneGate;
  final _updateGrenadeLock = SerialActionQueue();
  final _titleController = TextEditingController();
  final _stepScrollController = ScrollController();
  final Map<int, GlobalKey> _stepKeys = <int, GlobalKey>{};
  String? _originalTitle;
  int? _resolvedMapId;
  List<Tag>? _grenadeTags;
  List<String> _authorHistory = [];
  int _loadGeneration = 0;
  int _routeActionEpoch = 0;
  int _focusStepEpoch = 0;
  ({double x, double y})? _wallbangSavedPlaceholderPoint;
  late final Isar _isar = ref.read(isarProvider);
  late final TagService _tagService = TagService(_isar);

  void _rebuild([VoidCallback? fn]) => setState(fn ?? () {});

  @override
  void initState() {
    super.initState();
    _loadData();
    _loadAuthorHistory();
  }

  @override
  void dispose() {
    if (_deleteConfirmGate != null && !_deleteConfirmGate!.isCompleted) {
      _deleteConfirmGate!.complete();
    }
    if (_inFlightWriteDoneGate != null &&
        !_inFlightWriteDoneGate!.isCompleted) {
      _inFlightWriteDoneGate!.complete();
    }
    _titleController.dispose();
    _stepScrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    if (grenade == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('道具详情')),
        body: const Center(child: Text('道具不存在或已被删除')),
      );
    }
    final isEditing = widget.isEditing;
    final steps = _sortedSteps();

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) => _handlePopInvoked(didPop),
      // 删除确认与退场返回确认期间屏蔽页面交互，独立 Dialog 路由不受此子树影响
      child: IgnorePointer(
        ignoring: _isPageInteractionLocked,
        child: Scaffold(
          appBar: AppBar(
            title: isEditing
                ? TextField(
                    enabled: !_isDeleting && !_isDeleteConfirmOpen,
                    controller: _titleController,
                    style: TextStyle(
                      color: Theme.of(context).appBarTheme.foregroundColor,
                      fontSize: 18,
                    ),
                    decoration: InputDecoration(
                      border: InputBorder.none,
                      hintText: '输入标题',
                      hintStyle: TextStyle(color: Theme.of(context).hintColor),
                      suffixIcon: IconButton(
                        icon: const Icon(
                          Icons.check_circle,
                          color: Colors.greenAccent,
                        ),
                        tooltip: '保存标题',
                        onPressed: _isPageInteractionLocked
                            ? null
                            : () {
                                FocusScope.of(context).unfocus();
                                _submitTitle(
                                  _titleController.text,
                                  showSuccessSnackBar: true,
                                );
                              },
                      ),
                    ),
                    onSubmitted: (val) => _submitTitle(val),
                  )
                : Text(grenade!.title),
            actions: [
              IconButton(
                icon: Icon(
                  grenade!.isFavorite ? Icons.star : Icons.star_border,
                  color: Colors.yellowAccent,
                ),
                onPressed:
                    _isPageInteractionLocked ? null : _handleFavoriteAction,
              ),
              if (isEditing)
                IconButton(
                  icon: const Icon(Icons.delete_outline, color: Colors.red),
                  onPressed: _isPageInteractionLocked ? null : _deleteGrenade,
                ),
            ],
          ),
          body: Column(
            children: [
              GrenadeDetailHeader(
                isEditing: isEditing,
                grenadeType: grenade!.type,
                grenadeTeam: grenade!.team,
                stepCount: steps.length,
                onTypeChanged: (value) => _updateGrenade(type: value),
              ),
              Expanded(
                child: GrenadeResponsiveStepLayout(
                  steps: steps,
                  onSelectStep: _focusStep,
                  content: _buildStepList(isEditing, steps),
                ),
              ),
            ],
          ),
          floatingActionButton: isEditing
              ? FloatingActionButton.extended(
                  onPressed: _isPageInteractionLocked ? null : _startAddStep,
                  icon: const Icon(Icons.add),
                  label: const Text('添加步骤'),
                  backgroundColor: Colors.orange,
                )
              : null,
        ),
      ),
    );
  }

  Widget _buildStepList(bool isEditing, List<GrenadeStep> steps) {
    final isWallbang = grenade!.type == GrenadeType.wallbang;
    final hasTargetPoint = isWallbang
        ? hasValidWallbangLine(grenade!)
        : hasValidImpactPoint(grenade!);
    final showImpactCard = isEditing || hasTargetPoint;
    final hasTags = _grenadeTags != null && _grenadeTags!.isNotEmpty;

    if (steps.isEmpty && !showImpactCard && !hasTags) {
      return const Center(
        child: Text('暂无教学步骤', style: TextStyle(color: Colors.grey)),
      );
    }

    final mapId = _resolvedMapId ?? _resolveMapIdSync();

    return ListView(
      controller: _stepScrollController,
      padding: EdgeInsets.fromLTRB(
        16,
        16,
        16,
        isEditing ? context.scaledSize(96, 16) : 16,
      ),
      children: [
        if (showImpactCard)
          ImpactPointSectionCard(
            grenade: grenade!,
            isEditing: isEditing,
            pickThrowPoint: widget.pickThrowPoint,
            onViewImpactPoint: _viewImpactPoint,
            onPickThrowPoint: _pickThrowPoint,
            onPickImpactPoint: _pickImpactPoint,
            onClearImpactPoint: _clearImpactPoint,
            onDrawImpactArea: _drawImpactArea,
          ),
        if (mapId != null)
          GrenadeTagSection(
            grenadeId: grenade!.id,
            mapId: mapId,
            tagService: _tagService,
            isEditing: isEditing,
            grenadeTeam: grenade!.team,
            cachedTags: _grenadeTags,
            onTeamChanged: (team) {
              if (_isDeleting) return;
              if (grenade != null && grenade!.team != team) {
                setState(() => grenade!.team = team);
              }
            },
            onTagsChanged: () {
              if (_isDeleting || !_isar.isOpen) return;
              _loadData(resetTitle: false);
              sendOverlayCommand('reload_data');
            },
          ),
        if (steps.isEmpty && !isEditing)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 32),
            child: Center(
              child: Text('暂无教学步骤', style: TextStyle(color: Colors.grey)),
            ),
          ),
        ...steps.map(
          (step) => KeyedSubtree(
            key: _stepKeys.putIfAbsent(step.id, GlobalKey.new),
            child: GrenadeStepCard(
              step: step,
              isEditing: isEditing,
              onEditStep: () => _editStep(step),
              onAddImage: () => _appendMediaToStep(step, true),
              onAddVideo: () => _appendMediaToStep(step, false),
              onDeleteStep: () => _deleteStep(step),
              onSwapMediaOrder: (fromIndex, toIndex) =>
                  _swapMediaOrder(step, fromIndex, toIndex),
              onOpenFullscreenImage: (path) {
                if (_isAddingStep || !_canStartMediaOrRouteAction) return;
                showFullscreenDetailImage(context, path);
              },
              onEditImage: (media) => _editImage(media, stepId: step.id),
              onDeleteMedia: (media) =>
                  _confirmDeleteMedia(media, stepId: step.id),
            ),
          ),
        ),
        GrenadeDetailFooter(
          grenade: grenade!,
          isEditing: isEditing,
          onEditAuthor: _editAuthor,
          onEditSource: _editSource,
        ),
      ],
    );
  }
}
