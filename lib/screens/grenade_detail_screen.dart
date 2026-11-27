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
import '../services/tag_service.dart';
import '../theme/app_design_system.dart';
import '../widgets/grenade_tag_editor.dart';
import 'area_draw_screen.dart';
import 'grenade_detail/detail_badges_and_menus.dart';
import 'grenade_detail/detail_dialogs.dart';
import 'grenade_detail/detail_media_helpers.dart';
import 'grenade_detail/detail_step_widgets.dart';
import 'impact_point_picker_screen.dart';
import 'map/map_impact_dialogs.dart'
    show
        DeletedImpactGroupSnapshot,
        detachAndDeleteEmptyImpactGroupInTxn,
        recordDeletedImpactGroupTombstone,
        translateImpactAreaStrokes;

export 'grenade_detail/video_player_widget.dart'
    show VideoPlayerWidget, VideoPlayerWidgetState;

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
  bool _isDeleting = false;
  final _titleController = TextEditingController();
  final _stepScrollController = ScrollController();
  final Map<int, GlobalKey> _stepKeys = <int, GlobalKey>{};
  String? _originalTitle;
  List<Tag>? _grenadeTags;
  List<String> _authorHistory = [];
  int _loadGeneration = 0;
  late final Isar _isar = ref.read(isarProvider);

  @override
  void initState() {
    super.initState();
    _loadData();
    _loadAuthorHistory();
  }

  @override
  void dispose() {
    _titleController.dispose();
    _stepScrollController.dispose();
    super.dispose();
  }

  List<GrenadeStep> _sortedSteps() {
    final steps = grenade?.steps.toList() ?? <GrenadeStep>[];
    steps.sort((a, b) => a.stepIndex.compareTo(b.stepIndex));
    return steps;
  }

  Future<void> _focusStep(GrenadeStep step) async {
    final target = _stepKeys[step.id]?.currentContext;
    if (target == null) return;
    await Scrollable.ensureVisible(
      target,
      duration: AppMotion.panel,
      curve: AppMotion.enter,
      alignment: 0.08,
    );
  }

  Future<void> _loadData({bool resetTitle = true}) async {
    if (!mounted) return;
    final generation = ++_loadGeneration;
    try {
      final loaded = await _isar.grenades.get(widget.grenadeId);
      List<Tag>? resolvedTags;
      if (loaded != null) {
        loaded.steps.loadSync();
        for (final step in loaded.steps) {
          step.medias.loadSync();
        }
        await loaded.layer.load();
        final layer = loaded.layer.value;
        int? mapId;
        if (layer != null) {
          await layer.map.load();
          mapId = layer.map.value?.id;
        }
        final tagService = TagService(_isar);
        final boundTags = await tagService.getGrenadeTags(loaded.id);
        final allMapTags =
            mapId != null ? await tagService.getAllTags(mapId) : const <Tag>[];
        resolvedTags = resolveDisplayedGrenadeTags(
          allTags: allMapTags,
          boundTags: boundTags,
          grenadeTeam: loaded.team,
        );
      }
      if (!mounted || generation != _loadGeneration) return;
      grenade = loaded;
      if (loaded != null) {
        if (resetTitle) {
          _titleController.text = loaded.title;
          _originalTitle = loaded.title;
        }
        _grenadeTags = resolvedTags;
      }
    } finally {
      if (mounted && generation == _loadGeneration) {
        setState(() => _isLoading = false);
      }
    }
  }

  Future<void> _loadAuthorHistory() async {
    final prefs = await SharedPreferences.getInstance();
    _authorHistory = prefs.getStringList(_authorHistoryKey) ?? [];
  }

  Future<void> _saveAuthorToHistory(String author) async {
    if (author.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    _authorHistory.remove(author);
    _authorHistory.insert(0, author);
    if (_authorHistory.length > 10) {
      _authorHistory = _authorHistory.sublist(0, 10);
    }
    await prefs.setStringList(_authorHistoryKey, _authorHistory);
  }

  Future<void> _touchGrenadeInTxn(int grenadeId, DateTime now) async {
    final latest = await _isar.grenades.get(grenadeId);
    if (latest == null) return;
    latest.hasLocalEdits = true;
    latest.updatedAt = now;
    await _isar.grenades.put(latest);
  }

  Future<void> _applyLocalEditAndRefresh(
    Grenade? target,
    DateTime now,
  ) async {
    if (target != null) {
      target.hasLocalEdits = true;
      target.updatedAt = now;
    }
    if (mounted) {
      setState(() {});
    }
    sendOverlayCommand('reload_data');
    if (!mounted) return;
    await _loadData(resetTitle: false);
  }

  Future<void> _markAsLocallyEdited() async {
    if (grenade == null || _isDeleting) return;
    final now = DateTime.now();
    await _isar.writeTxn(() async {
      await _touchGrenadeInTxn(grenade!.id, now);
    });
    grenade!.hasLocalEdits = true;
    grenade!.updatedAt = now;
    if (mounted) {
      setState(() {});
    }
  }

  // 事务内读取最新记录再修改目标字段，避免覆盖并行更新的 team 等字段
  Future<void> _mutateGrenadeFields(
    void Function(Grenade target) updater, {
    bool cleanupOrphanedGroup = false,
  }) async {
    if (grenade == null || _isDeleting) return;
    final now = DateTime.now();
    Grenade? persisted;
    DeletedImpactGroupSnapshot? deletedGroupSnapshot;
    await _isar.writeTxn(() async {
      final latest = await _isar.grenades.get(grenade!.id);
      if (latest == null) return;
      final prevGroupId = latest.impactGroupId;
      updater(latest);
      latest.updatedAt = now;
      latest.hasLocalEdits = true;
      await _isar.grenades.put(latest);
      if (cleanupOrphanedGroup &&
          prevGroupId != null &&
          latest.impactGroupId == null) {
        deletedGroupSnapshot =
            await detachAndDeleteEmptyImpactGroupInTxn(_isar, prevGroupId);
      }
      persisted = latest;
    });
    if (deletedGroupSnapshot != null) {
      await recordDeletedImpactGroupTombstone(
        deletedGroupSnapshot!,
        deletedAt: now,
      );
    }
    if (persisted != null && grenade != null) {
      updater(grenade!);
      grenade!.team = persisted!.team;
      grenade!.updatedAt = now;
      grenade!.hasLocalEdits = true;
    }
  }

  Future<void> _updateGrenade({
    String? title,
    int? type,
    String? author,
    String? sourceUrl,
    String? sourceNote,
  }) async {
    if (grenade == null || _isDeleting) return;
    if (title != null) {
      _originalTitle = title;
    }
    await _mutateGrenadeFields(
      (target) {
        if (title != null) target.title = title;
        if (type != null) {
          final switchedWallbangBoundary =
              (target.type == GrenadeType.wallbang) !=
                  (type == GrenadeType.wallbang);
          if (target.type != type) {
            target.impactGroupId = null;
          }
          target.type = type;
          if (switchedWallbangBoundary) {
            target.impactXRatio = null;
            target.impactYRatio = null;
            target.impactAreaStrokes = null;
            target.impactGroupId = null;
          } else if (type == GrenadeType.wallbang) {
            target.impactAreaStrokes = null;
            target.impactGroupId = null;
            if (target.impactXRatio != null &&
                target.impactYRatio != null &&
                isZeroLengthPointPair(
                  target.xRatio,
                  target.yRatio,
                  target.impactXRatio!,
                  target.impactYRatio!,
                )) {
              target.impactXRatio = null;
              target.impactYRatio = null;
            }
          }
          if (type != GrenadeType.smoke && type != GrenadeType.molotov) {
            target.impactAreaStrokes = null;
          }
        }
        if (author != null) target.author = author.isEmpty ? null : author;
        if (sourceUrl != null) {
          target.sourceUrl = sourceUrl.isEmpty ? null : sourceUrl;
        }
        if (sourceNote != null) {
          target.sourceNote = sourceNote.isEmpty ? null : sourceNote;
        }
      },
      cleanupOrphanedGroup: type != null,
    );
    await _loadData(resetTitle: false);
    sendOverlayCommand('reload_data');
  }

  Future<MapLayer?> _loadGrenadeLayer() async {
    if (grenade == null) return null;
    await grenade!.layer.load();
    final layer = grenade!.layer.value;
    if (layer == null && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('无法获取楼层信息'),
          duration: Duration(seconds: 1),
        ),
      );
    }
    return layer;
  }

  Future<int?> _resolveMapId() async {
    if (grenade == null) return null;
    await grenade!.layer.load();
    final layer = grenade!.layer.value;
    if (layer == null) return null;
    await layer.map.load();
    return layer.map.value?.id;
  }

  int? _resolveMapIdSync() {
    if (grenade == null) return null;
    grenade!.layer.loadSync();
    final layer = grenade!.layer.value;
    if (layer == null) return null;
    layer.map.loadSync();
    return layer.map.value?.id;
  }

  Future<void> _handleFavoriteAction() async {
    if (grenade == null || _isDeleting) return;
    final folderService = FavoriteFolderService(_isar);

    if (grenade!.isFavorite) {
      await folderService.setFavorite(grenade!.id, favorite: false);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已取消收藏'), duration: Duration(seconds: 1)),
      );
      await _loadData(resetTitle: false);
      return;
    }

    final mapId = await _resolveMapId();
    if (mapId == null) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('无法识别当前地图'),
          duration: Duration(seconds: 1),
        ),
      );
      return;
    }
    if (!mounted) return;

    final folderId = await showFavoriteFolderPickerDialog(
      context,
      folderService: folderService,
      mapId: mapId,
    );
    if (folderId == null || _isDeleting) return;

    await folderService.setFavorite(
      grenade!.id,
      favorite: true,
      folderId: folderId,
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已加入收藏夹'), duration: Duration(seconds: 1)),
    );
    await _loadData(resetTitle: false);
  }

  Future<void> _updateImpactPoint(double x, double y) async {
    if (grenade == null || _isDeleting) return;
    final now = DateTime.now();
    Grenade? persisted;
    DeletedImpactGroupSnapshot? deletedGroupSnapshot;
    await _isar.writeTxn(() async {
      final target = await _isar.grenades.get(grenade!.id);
      if (target == null) return;
      final prevGroupId = target.impactGroupId;
      final oldX = target.impactXRatio;
      final oldY = target.impactYRatio;
      target.impactXRatio = x;
      target.impactYRatio = y;
      if (target.type == GrenadeType.wallbang) {
        target.impactAreaStrokes = null;
        target.impactGroupId = null;
      } else {
        if (oldX != null && oldY != null) {
          target.impactAreaStrokes = translateImpactAreaStrokes(
            target.impactAreaStrokes,
            x - oldX,
            y - oldY,
          );
        }
        if (target.impactGroupId != null) {
          final group = await _isar.impactGroups.get(target.impactGroupId!);
          if (group == null || group.type != target.type) {
            target.impactGroupId = null;
          } else {
            final dx = group.impactXRatio - x;
            final dy = group.impactYRatio - y;
            if (dx * dx + dy * dy >= 0.02 * 0.02) {
              target.impactGroupId = null;
            }
          }
        }
      }
      target.updatedAt = now;
      target.hasLocalEdits = true;
      await _isar.grenades.put(target);
      if (prevGroupId != null && target.impactGroupId == null) {
        deletedGroupSnapshot =
            await detachAndDeleteEmptyImpactGroupInTxn(_isar, prevGroupId);
      }
      persisted = target;
    });
    if (deletedGroupSnapshot != null) {
      await recordDeletedImpactGroupTombstone(
        deletedGroupSnapshot!,
        deletedAt: now,
      );
    }
    if (persisted != null && grenade != null) {
      grenade!.impactXRatio = persisted!.impactXRatio;
      grenade!.impactYRatio = persisted!.impactYRatio;
      grenade!.impactAreaStrokes = persisted!.impactAreaStrokes;
      grenade!.impactGroupId = persisted!.impactGroupId;
      grenade!.updatedAt = persisted!.updatedAt;
      grenade!.hasLocalEdits = persisted!.hasLocalEdits;
    }
    await _loadData(resetTitle: false);
    sendOverlayCommand('reload_data');
  }

  Future<void> _viewImpactPoint() async {
    if (grenade == null || _isDeleting) return;
    final layer = await _loadGrenadeLayer();
    if (layer == null || !mounted) return;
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
  }

  Future<void> _pickThrowPoint() async {
    if (_isDeleting ||
        grenade == null ||
        grenade!.impactXRatio == null ||
        grenade!.impactYRatio == null) {
      return;
    }
    final layer = await _loadGrenadeLayer();
    if (layer == null || !mounted) return;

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
    if (result == null) return;

    await _mutateGrenadeFields((target) {
      target.xRatio = result.dx;
      target.yRatio = result.dy;
    });
    await _loadData(resetTitle: false);
    sendOverlayCommand('reload_data');
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('✓ 投掷点已设置'),
        backgroundColor: Colors.green,
        duration: Duration(seconds: 1),
      ),
    );
  }

  Future<void> _pickImpactPoint() async {
    if (grenade == null || _isDeleting) return;
    final isWallbang = grenade!.type == GrenadeType.wallbang;
    final hasTargetPoint = isWallbang
        ? hasValidWallbangLine(grenade!)
        : hasValidImpactPoint(grenade!);
    final layer = await _loadGrenadeLayer();
    if (layer == null || !mounted) return;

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

    if (result == null) return;
    await _updateImpactPoint(result.dx, result.dy);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(isWallbang ? '✓ 穿线方位已设置' : '✓ 爆点已设置'),
        backgroundColor: Colors.green,
        duration: const Duration(seconds: 1),
      ),
    );
  }

  Future<void> _drawImpactArea() async {
    if (grenade == null || _isDeleting) return;
    final layer = await _loadGrenadeLayer();
    if (layer == null || !mounted) return;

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

    if (result == null || !result.containsKey('strokes')) return;
    final currentGrenade = grenade;
    if (currentGrenade == null) return;
    final newStrokes = result['strokes'] as String?;
    final now = DateTime.now();
    await _isar.writeTxn(() async {
      final g = await _isar.grenades.get(currentGrenade.id);
      if (g != null) {
        g.impactAreaStrokes = newStrokes;
        g.hasLocalEdits = true;
        g.updatedAt = now;
        await _isar.grenades.put(g);
      }
    });
    currentGrenade.impactAreaStrokes = newStrokes;
    await _applyLocalEditAndRefresh(currentGrenade, now);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('✓ 爆点区域已保存'),
        backgroundColor: Colors.green,
        duration: Duration(seconds: 1),
      ),
    );
  }

  Future<void> _clearImpactPoint() async {
    if (grenade == null || _isDeleting) return;
    final isWallbang = grenade!.type == GrenadeType.wallbang;
    final confirm = await showClearImpactPointDialog(
      context,
      isWallbang: isWallbang,
    );
    if (confirm != true) return;

    await _mutateGrenadeFields(
      (target) {
        target.impactXRatio = null;
        target.impactYRatio = null;
        target.impactAreaStrokes = null;
        target.impactGroupId = null;
      },
      cleanupOrphanedGroup: true,
    );
    await _loadData(resetTitle: false);
    sendOverlayCommand('reload_data');
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(isWallbang ? '穿线已清除' : '爆点已清除'),
        duration: const Duration(seconds: 1),
      ),
    );
  }

  Future<void> _deleteGrenade() async {
    final targetGrenade = grenade;
    if (targetGrenade == null || _isDeleting) return;
    setState(() => _isDeleting = true);
    final pageRoute = ModalRoute.of(context);
    final nav = Navigator.of(context);
    var deletedSuccessfully = false;
    try {
      final confirm = await showDetailDeleteConfirmDialog(
        context,
        title: '确认删除',
        content: '删除后无法恢复，确定要删除这个道具吗？',
      );
      if (confirm != true || !mounted) return;

      await DataService(_isar).deleteGrenades([targetGrenade]);
      sendOverlayCommand('reload_data');
      deletedSuccessfully = true;
      if (pageRoute != null && nav.mounted && pageRoute.isActive) {
        if (pageRoute.isCurrent) {
          nav.pop();
        } else {
          nav.removeRoute(pageRoute);
        }
      } else if (mounted) {
        Navigator.pop(context);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: Text('删除失败: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      if (!deletedSuccessfully && mounted) {
        setState(() => _isDeleting = false);
      }
    }
  }

  Future<void> _startAddStep() async {
    if (_isDeleting) return;
    var title = '';
    var description = '';
    while (true) {
      if (!mounted) return;
      final result = await showAddStepBottomSheet(
        context,
        initialTitle: title,
        initialDescription: description,
      );
      if (result == null || !mounted) return;
      title = result.title;
      description = result.description;
      switch (result.action) {
        case AddStepAction.textOnly:
          await _saveStep(title, description);
          return;
        case AddStepAction.withImage:
          final saved = await _pickMediaForNewStep(title, description, true);
          if (saved || !mounted) return;
        case AddStepAction.withVideo:
          final saved = await _pickMediaForNewStep(title, description, false);
          if (saved || !mounted) return;
      }
    }
  }

  Future<void> _saveStep(
    String title,
    String desc, {
    String? mediaPath,
    int? mediaType,
  }) async {
    final currentGrenade = grenade;
    if (currentGrenade == null || _isDeleting) return;
    final sorted = _sortedSteps();
    final nextStepIndex = sorted.isEmpty ? 0 : sorted.last.stepIndex + 1;
    final step = GrenadeStep(
      title: title,
      description: desc,
      stepIndex: nextStepIndex,
    );
    final now = DateTime.now();

    var saved = false;
    try {
      await _isar.writeTxn(() async {
        final freshGrenade = await _isar.grenades.get(currentGrenade.id);
        if (freshGrenade == null) return;
        await _isar.grenadeSteps.put(step);
        step.grenade.value = freshGrenade;
        await step.grenade.save();

        if (mediaPath != null && mediaType != null) {
          final media = StepMedia(
            localPath: mediaPath,
            type: mediaType,
            sortOrder: 0,
          );
          await _isar.stepMedias.put(media);
          media.step.value = step;
          await media.step.save();
          step.medias.add(media);
          await step.medias.save();
        }

        freshGrenade.steps.add(step);
        await freshGrenade.steps.save();
        await _touchGrenadeInTxn(freshGrenade.id, now);
        saved = true;
      });
    } catch (_) {
      if (mediaPath != null) {
        await DataService.deleteMediaFile(mediaPath);
      }
      rethrow;
    }
    if (!saved) {
      if (mediaPath != null) {
        await DataService.deleteMediaFile(mediaPath);
      }
      return;
    }
    await _applyLocalEditAndRefresh(currentGrenade, now);
  }

  Future<bool> _pickMediaForNewStep(
    String title,
    String desc,
    bool isImage,
  ) async {
    if (_isDeleting) return false;
    final dataPath = _isar.directory ?? '';
    final path = await pickAndProcessDetailMedia(
      context,
      dataPath: dataPath,
      isImage: isImage,
    );
    if (path == null) return false;
    if (!mounted) {
      await DataService.deleteMediaFile(path);
      return true;
    }
    await _saveStep(
      title,
      desc,
      mediaPath: path,
      mediaType: isImage ? MediaType.image : MediaType.video,
    );
    return true;
  }

  Future<void> _appendMediaToStep(GrenadeStep step, bool isImage) async {
    if (_isDeleting) return;
    final path = await pickAndProcessDetailMedia(
      context,
      dataPath: _isar.directory ?? '',
      isImage: isImage,
    );
    if (path == null) return;
    if (!mounted) {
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
    final currentGrenade = grenade;
    final now = DateTime.now();
    var saved = false;
    try {
      await _isar.writeTxn(() async {
        final freshStep = await _isar.grenadeSteps.get(step.id);
        final freshGrenade = currentGrenade == null
            ? null
            : await _isar.grenades.get(currentGrenade.id);
        if (freshStep == null ||
            (currentGrenade != null && freshGrenade == null)) {
          return;
        }
        await _isar.stepMedias.put(media);
        media.step.value = freshStep;
        await media.step.save();
        freshStep.medias.add(media);
        await freshStep.medias.save();
        if (freshGrenade != null) {
          await _touchGrenadeInTxn(freshGrenade.id, now);
        }
        saved = true;
      });
    } catch (_) {
      await DataService.deleteMediaFile(path);
      rethrow;
    }
    if (!saved) {
      await DataService.deleteMediaFile(path);
      return;
    }
    await _applyLocalEditAndRefresh(currentGrenade, now);
  }

  Future<void> _editStep(GrenadeStep step) async {
    if (_isDeleting) return;
    final result = await showEditStepBottomSheet(
      context,
      initialTitle: step.title,
      initialDescription: step.description,
    );
    if (result == null || !mounted) return;

    final currentGrenade = grenade;
    final now = DateTime.now();
    var saved = false;
    await _isar.writeTxn(() async {
      final freshStep = await _isar.grenadeSteps.get(step.id);
      if (freshStep == null) return;
      freshStep.title = result.title;
      freshStep.description = result.description;
      await _isar.grenadeSteps.put(freshStep);
      if (currentGrenade != null) {
        await _touchGrenadeInTxn(currentGrenade.id, now);
      }
      saved = true;
    });
    if (!saved) return;
    step.title = result.title;
    step.description = result.description;
    await _applyLocalEditAndRefresh(currentGrenade, now);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('步骤已更新'),
        duration: Duration(milliseconds: 800),
      ),
    );
  }

  Future<void> _editImage(StepMedia media) async {
    if (grenade == null || _isDeleting) return;
    final updated = await editDetailStepImage(
      context,
      isar: _isar,
      grenade: grenade!,
      media: media,
      onCommitted: () async {
        await _markAsLocallyEdited();
        sendOverlayCommand('reload_data');
      },
    );
    if (!updated || !mounted) return;
    await _loadData(resetTitle: false);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('图片已更新'),
        duration: Duration(milliseconds: 800),
      ),
    );
  }

  Future<void> _confirmDeleteMedia(StepMedia media) async {
    if (_isDeleting) return;
    final confirm = await showDetailDeleteConfirmDialog(
      context,
      title: '确认删除',
      content: media.type == MediaType.image ? '确定要删除这张图片吗？' : '确定要删除这个视频吗？',
    );
    if (confirm != true || _isDeleting) return;

    await DataService(_isar).deleteStepMedia(media);
    await _markAsLocallyEdited();
    await _loadData(resetTitle: false);
    sendOverlayCommand('reload_data');
  }

  Future<void> _deleteStep(GrenadeStep step) async {
    if (_isDeleting) return;
    final confirm = await showDetailDeleteConfirmDialog(
      context,
      title: '删除步骤',
      content: '确定要删除这个步骤及其关联媒体文件吗？',
    );
    if (confirm != true || !mounted || _isDeleting) return;
    await DataService(_isar).deleteStep(step);
    await _markAsLocallyEdited();
    await _loadData(resetTitle: false);
    sendOverlayCommand('reload_data');
  }

  Future<void> _swapMediaOrder(
    GrenadeStep step,
    int fromIndex,
    int toIndex,
  ) async {
    if (_isDeleting) return;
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
    if (needNormalize) {
      for (int i = 0; i < mediaList.length; i++) {
        mediaList[i].sortOrder = i;
      }
    }

    final tempOrder = fromMedia.sortOrder;
    fromMedia.sortOrder = toMedia.sortOrder;
    toMedia.sortOrder = tempOrder;

    final updatedMedias = needNormalize ? mediaList : [fromMedia, toMedia];
    final currentGrenade = grenade;
    final now = DateTime.now();
    await _isar.writeTxn(() async {
      await _isar.stepMedias.putAll(updatedMedias);
      if (currentGrenade != null) {
        await _touchGrenadeInTxn(currentGrenade.id, now);
      }
    });

    await _applyLocalEditAndRefresh(currentGrenade, now);
  }

  Future<void> _editAuthor() async {
    if (_isDeleting) return;
    final author = await showEditAuthorBottomSheet(
      context,
      initialAuthor: grenade?.author ?? '',
      authorHistory: _authorHistory,
      defaultAuthor: defaultGrenadeAuthor,
    );
    if (author == null || !mounted || _isDeleting) return;
    await _updateGrenade(author: author);
    if (author.isNotEmpty) {
      await _saveAuthorToHistory(author);
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('作者已更新'),
        duration: Duration(milliseconds: 800),
      ),
    );
  }

  Future<void> _editSource() async {
    if (_isDeleting) return;
    final result = await showEditSourceBottomSheet(
      context,
      initialUrl: grenade?.sourceUrl ?? '',
      initialNote: grenade?.sourceNote ?? '',
    );
    if (result == null || !mounted || _isDeleting) return;
    await _updateGrenade(sourceUrl: result.url, sourceNote: result.note);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('出处信息已更新'),
        duration: Duration(milliseconds: 800),
      ),
    );
  }

  bool _hasTitleChanges() {
    if (!widget.isEditing || _originalTitle == null) return false;
    return _titleController.text != _originalTitle;
  }

  Future<bool> _onWillPop() async {
    if (!_hasTitleChanges()) return true;
    final result = await showUnsavedTitleDialog(context);
    if (result == 'save') {
      await _updateGrenade(title: _titleController.text);
      return true;
    }
    return result == 'discard';
  }

  Future<void> _handlePopInvoked(bool didPop) async {
    if (didPop || _isHandlingPop || _isDeleting) return;
    _isHandlingPop = true;
    var popped = false;
    try {
      final shouldPop = await _onWillPop();
      if (shouldPop && mounted) {
        popped = true;
        Navigator.of(context).pop();
      }
    } finally {
      if (!popped) {
        _isHandlingPop = false;
      }
    }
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
      // 删除确认与异步删库期间屏蔽页面交互，独立 Dialog 路由不受此子树影响
      child: IgnorePointer(
        ignoring: _isDeleting,
        child: Scaffold(
          appBar: AppBar(
            title: isEditing
                ? TextField(
                    enabled: !_isDeleting,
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
                        onPressed: _isDeleting
                            ? null
                            : () {
                                FocusScope.of(context).unfocus();
                                _updateGrenade(title: _titleController.text);
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(
                                    content: Text('标题已更新'),
                                    duration: Duration(milliseconds: 500),
                                  ),
                                );
                              },
                      ),
                    ),
                    onSubmitted: (val) => _updateGrenade(title: val),
                  )
                : Text(grenade!.title),
            actions: [
              IconButton(
                icon: Icon(
                  grenade!.isFavorite ? Icons.star : Icons.star_border,
                  color: Colors.yellowAccent,
                ),
                onPressed: _isDeleting ? null : _handleFavoriteAction,
              ),
              if (isEditing)
                IconButton(
                  icon: const Icon(Icons.delete_outline, color: Colors.red),
                  onPressed: _isDeleting ? null : _deleteGrenade,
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
                  onPressed: _isDeleting ? null : _startAddStep,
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

    final mapId = _resolveMapIdSync();
    final tagService = TagService(_isar);

    return ListView(
      controller: _stepScrollController,
      padding: const EdgeInsets.all(16),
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
            tagService: tagService,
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
              if (_isDeleting) return;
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
                if (_isDeleting) return;
                showFullscreenDetailImage(context, path);
              },
              onEditImage: _editImage,
              onDeleteMedia: _confirmDeleteMedia,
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
