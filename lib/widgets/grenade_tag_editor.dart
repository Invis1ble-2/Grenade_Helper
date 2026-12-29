import 'dart:async';

import 'package:flutter/material.dart';
import 'package:isar_community/isar.dart';

import '../models.dart';
import '../models/grenade_tag.dart';
import '../models/tag.dart';
import '../services/tag/system_tag_ensurer.dart';
import '../services/tag_service.dart';
import '../utils/async_serial_locks.dart';
import '../utils/dialog_route_guards.dart';
import '../utils/isar_lifecycle_guards.dart';
import 'tag_editor/tag_editor_widgets.dart';
import 'tag_editor/tag_role_helpers.dart';

export 'tag_editor/tag_role_helpers.dart'
    show
        roleTagToTeamType,
        isRoleTeamTag,
        resolveDisplayedTagIds,
        resolveDisplayedGrenadeTags,
        sortTagsForDisplay;

// 标签较多时先折叠展示，避免占用整个道具详情页。
const int _collapsedTagCount = 12;

/// 道具标签编辑器。
class GrenadeTagEditor extends StatefulWidget {
  final int grenadeId;
  final int mapId;
  final TagService tagService;
  final int? grenadeTeam;
  final VoidCallback? onTagsChanged;
  final ValueChanged<int>? onTeamChanged;

  const GrenadeTagEditor({
    super.key,
    required this.grenadeId,
    required this.mapId,
    required this.tagService,
    this.grenadeTeam,
    this.onTagsChanged,
    this.onTeamChanged,
  });

  @override
  State<GrenadeTagEditor> createState() => _GrenadeTagEditorState();
}

class _GrenadeTagEditorState extends State<GrenadeTagEditor> {
  List<Tag> _allTags = [];
  Set<int> _selectedTagIds = {};
  bool _isLoading = true;
  bool _showAllTags = false;
  final RouteContextLock _quickTagLock = RouteContextLock();
  final SerialActionQueue _writeQueue = SerialActionQueue();
  int _loadGeneration = 0;
  int _loadDataCounter = 0;
  StreamSubscription<void>? _tagsWatchSub;
  StreamSubscription<void>? _grenadeTagsWatchSub;

  @override
  void initState() {
    super.initState();
    _subscribeTagChanges();
    _loadData();
  }

  @override
  void dispose() {
    _cancelTagWatchSubscriptions();
    super.dispose();
  }

  void _cancelTagWatchSubscriptions() {
    final tagsSub = _tagsWatchSub;
    final grenadeTagsSub = _grenadeTagsWatchSub;
    _tagsWatchSub = null;
    _grenadeTagsWatchSub = null;
    cancelSubscriptionsInRootZone([tagsSub, grenadeTagsSub]);
  }

  void _subscribeTagChanges() {
    _cancelTagWatchSubscriptions();
    final isar = widget.tagService.isar;
    if (!isar.isOpen) return;
    _tagsWatchSub = watchLazyInRootZone(
      () => isar.tags.filter().mapIdEqualTo(widget.mapId).watchLazy(),
      _handleWatchedDbChange,
      isAlive: () => mounted && widget.tagService.isar.isOpen,
    );
    _grenadeTagsWatchSub = watchLazyInRootZone(
      () => isar.grenadeTags
          .filter()
          .grenadeIdEqualTo(widget.grenadeId)
          .watchLazy(),
      _handleWatchedDbChange,
      isAlive: () => mounted && widget.tagService.isar.isOpen,
    );
  }

  void _handleWatchedDbChange() {
    if (!mounted || !widget.tagService.isar.isOpen) return;
    _loadData(showLoading: false);
  }

  @override
  void didUpdateWidget(covariant GrenadeTagEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.grenadeId != widget.grenadeId ||
        oldWidget.mapId != widget.mapId ||
        !identical(oldWidget.tagService.isar, widget.tagService.isar)) {
      _subscribeTagChanges();
      _loadData();
    } else if (oldWidget.grenadeTeam != widget.grenadeTeam) {
      _loadData(showLoading: false);
    }
  }

  Future<void> _enqueueWrite(Future<void> Function() action) {
    if (!widget.tagService.isar.isOpen) {
      return Future<void>.value();
    }
    // 使此前发起但尚未完成的异步读取失效，避免旧快照覆盖最新写入
    _loadGeneration++;
    return _writeQueue.run(() async {
      if (!widget.tagService.isar.isOpen) return;
      await action();
    });
  }

  bool _isTargetAlive(int targetGrenadeId) =>
      widget.tagService.isar.isOpen && widget.grenadeId == targetGrenadeId;

  void _showTagActionError(
    String prefix,
    Object error, {
    bool prefixStateError = true,
  }) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    final text = error is StateError
        ? (prefixStateError ? '$prefix: ${error.message}' : error.message)
        : '$prefix: $error';
    messenger.showSnackBar(
      SnackBar(content: Text(text), backgroundColor: Colors.red),
    );
  }

  Future<GrenadeTag?> _findGrenadeTagLink(
          Isar isar, int grenadeId, int tagId) =>
      isar.grenadeTags
          .filter()
          .grenadeIdEqualTo(grenadeId)
          .and()
          .tagIdEqualTo(tagId)
          .findFirst();

  Future<bool> _hasGrenadeTagLink(Isar isar, int grenadeId, int tagId) {
    return runIsarGuarded(
      isar,
      () => runInRootZonePreservingLocks(() async {
        if (!isar.isOpen) return false;
        return await _findGrenadeTagLink(isar, grenadeId, tagId) != null;
      }),
      onClosed: () => false,
    );
  }

  Future<({bool grenadeExists, bool tagExists, bool linkExists})?>
      _verifyTagTogglePersisted(Isar isar, int grenadeId, int tagId) {
    return runIsarGuarded(
      isar,
      () => runInRootZonePreservingLocks(() async {
        if (!isar.isOpen) return null;
        final grenade = await isar.grenades.get(grenadeId);
        if (!isar.isOpen) return null;
        final tag = await isar.tags.get(tagId);
        if (!isar.isOpen) return null;
        final link = await _findGrenadeTagLink(isar, grenadeId, tagId);
        return (
          grenadeExists: grenade != null,
          tagExists: tag != null,
          linkExists: link != null,
        );
      }),
      onClosed: () => null,
    );
  }

  Future<void> _loadData({bool showLoading = true}) async {
    final isar = widget.tagService.isar;
    if (!mounted || !isar.isOpen) {
      if (mounted && _isLoading) {
        setState(() => _isLoading = false);
      }
      return;
    }
    final generation = ++_loadGeneration;
    final loadToken = ++_loadDataCounter;
    var appliedSnapshot = false;
    if (showLoading && mounted && !_isLoading) {
      setState(() => _isLoading = true);
    }
    try {
      while (_writeQueue.isBusy) {
        final pendingWrite = _writeQueue.currentTail;
        try {
          await pendingWrite;
        } catch (_) {}
        if (!mounted || generation != _loadGeneration || !isar.isOpen) return;
        if (identical(pendingWrite, _writeQueue.currentTail)) break;
      }
      if (!isar.isOpen) return;
      final snapshot = await runIsarGuarded(
        isar,
        () => runInRootZonePreservingLocks(() async {
          if (!isar.isOpen) return null;
          final allTags = await widget.tagService.getAllTags(widget.mapId);
          if (!isar.isOpen) return null;
          final selectedIds =
              await widget.tagService.getGrenadeTagIds(widget.grenadeId);
          if (!isar.isOpen) return null;
          final grenade = await isar.grenades.get(widget.grenadeId);
          return (
            allTags: allTags,
            selectedIds: selectedIds,
            grenadeTeam: grenade?.team,
          );
        }),
        onClosed: () => null,
      );
      if (snapshot == null ||
          !mounted ||
          generation != _loadGeneration ||
          !isar.isOpen) {
        return;
      }
      final resolvedSelection = resolveDisplayedTagIds(
        allTags: snapshot.allTags,
        selectedIds: snapshot.selectedIds,
        grenadeTeam: snapshot.grenadeTeam,
      );
      appliedSnapshot = true;
      setState(() {
        _allTags = snapshot.allTags;
        _selectedTagIds = resolvedSelection;
        _isLoading = false;
      });
    } catch (e) {
      if (isar.isOpen) {
        _showTagActionError('加载标签失败', e);
      }
    } finally {
      // 确保关库、空快照或异常分支下不会永久卡在加载态。
      if (!appliedSnapshot &&
          mounted &&
          _isLoading &&
          (loadToken == _loadDataCounter || !isar.isOpen)) {
        setState(() => _isLoading = false);
      }
    }
  }

  Future<void> _toggleTag(Tag tag) {
    final targetGrenadeId = widget.grenadeId;
    if (!mounted || !widget.tagService.isar.isOpen) {
      return Future<void>.value();
    }
    return _enqueueWrite(() async {
      final isar = widget.tagService.isar;
      if (!_isTargetAlive(targetGrenadeId)) return;
      try {
        final clickedTeam = roleTagToTeamType(tag);
        if (clickedTeam != null) {
          await _toggleRoleTag(tag, clickedTeam, targetGrenadeId);
          return;
        }
        final wasSelected = _selectedTagIds.contains(tag.id);
        final hadLinkBefore = await _hasGrenadeTagLink(
          isar,
          targetGrenadeId,
          tag.id,
        );
        if (!_isTargetAlive(targetGrenadeId)) return;
        if (wasSelected) {
          await widget.tagService.removeTagFromGrenade(targetGrenadeId, tag.id);
        } else {
          await widget.tagService.addTagToGrenade(targetGrenadeId, tag.id);
        }
        if (!_isTargetAlive(targetGrenadeId)) return;
        final stateAfter = await _verifyTagTogglePersisted(
          isar,
          targetGrenadeId,
          tag.id,
        );
        if (stateAfter == null ||
            !stateAfter.grenadeExists ||
            !_isTargetAlive(targetGrenadeId)) {
          return;
        }
        if (wasSelected
            ? stateAfter.linkExists
            : (!stateAfter.tagExists || !stateAfter.linkExists)) {
          return;
        }
        final newSelection = Set<int>.from(_selectedTagIds);
        wasSelected ? newSelection.remove(tag.id) : newSelection.add(tag.id);
        _selectedTagIds = newSelection;
        if (mounted) {
          setState(() {});
        }
        if (wasSelected == hadLinkBefore) {
          widget.onTagsChanged?.call();
        }
      } catch (e) {
        if (widget.tagService.isar.isOpen) {
          _showTagActionError('切换标签失败', e);
        }
      }
    });
  }

  Future<void> _toggleRoleTag(
    Tag tag,
    int clickedTeam,
    int targetGrenadeId,
  ) async {
    final isar = widget.tagService.isar;
    if (!_isTargetAlive(targetGrenadeId)) return;

    final roleTags = _allTags.where(isRoleTeamTag).toList();
    final isCurrentlySelected = _selectedTagIds.contains(tag.id);

    final int targetTeam;
    final Tag? targetTag;
    if (!isCurrentlySelected) {
      targetTeam = clickedTeam;
      targetTag = tag;
    } else if (clickedTeam == TeamType.all) {
      targetTeam = TeamType.all;
      targetTag = tag;
    } else {
      targetTeam = TeamType.all;
      targetTag = findRoleTagByTeam(roleTags, TeamType.all);
    }

    final roleTagIds = roleTags.map((t) => t.id).toSet();
    final now = DateTime.now();

    try {
      final outcome = await SystemTagEnsurer.runSerializedForMap(
        isar,
        widget.mapId,
        () => runInRootZonePreservingLocks(() async {
          if (!isar.isOpen) return (applied: false, changed: false);

          // 历史脏数据下点击「通用」也需校验库内实际关联，仅在库已一致时跳过写库。
          if (isCurrentlySelected && clickedTeam == TeamType.all) {
            final currentLinks = await isar.grenadeTags
                .filter()
                .grenadeIdEqualTo(targetGrenadeId)
                .findAll();
            if (!isar.isOpen) return (applied: false, changed: false);
            final persistedRoleIds = currentLinks
                .map((link) => link.tagId)
                .where(roleTagIds.contains)
                .toList();
            final currentGrenade = await isar.grenades.get(targetGrenadeId);
            if (!isar.isOpen) return (applied: false, changed: false);
            final targetTagId = targetTag?.id;
            final linksAlreadyClean = targetTagId == null
                ? persistedRoleIds.isEmpty
                : (persistedRoleIds.length == 1 &&
                    persistedRoleIds.first == targetTagId);
            final targetTagExists =
                targetTagId == null || await isar.tags.get(targetTagId) != null;
            if (!isar.isOpen) return (applied: false, changed: false);
            if (linksAlreadyClean &&
                targetTagExists &&
                (currentGrenade == null || currentGrenade.team == targetTeam)) {
              return (applied: false, changed: false);
            }
          }

          var applied = false;
          var persistedChanged = false;
          if (!isar.isOpen) return (applied: false, changed: false);
          await isar.writeTxn(() async {
            final grenade = await isar.grenades.get(targetGrenadeId);
            if (grenade == null) return;
            if (targetTag != null &&
                await isar.tags.get(targetTag.id) == null) {
              return;
            }
            applied = true;

            final existingLinks = await isar.grenadeTags
                .filter()
                .grenadeIdEqualTo(targetGrenadeId)
                .findAll();
            var hasTargetLink = false;
            final deleteIds = <int>[];
            for (final link in existingLinks) {
              if (!roleTagIds.contains(link.tagId)) continue;
              if (targetTag != null &&
                  link.tagId == targetTag.id &&
                  !hasTargetLink) {
                hasTargetLink = true;
              } else {
                deleteIds.add(link.id);
              }
            }
            if (deleteIds.isNotEmpty) {
              await isar.grenadeTags.deleteAll(deleteIds);
              persistedChanged = true;
            }
            if (targetTag != null && !hasTargetLink) {
              await isar.grenadeTags.put(
                GrenadeTag(grenadeId: targetGrenadeId, tagId: targetTag.id),
              );
              persistedChanged = true;
            }
            if (persistedChanged || grenade.team != targetTeam) {
              grenade.team = targetTeam;
              grenade.updatedAt = resolveMonotonicTimestamp(
                candidate: now,
                strictlyAfterMs: [grenade.updatedAt.millisecondsSinceEpoch],
              );
              grenade.hasLocalEdits = true;
              await isar.grenades.put(grenade);
              persistedChanged = true;
            }
          });
          return (applied: applied, changed: persistedChanged);
        }),
      );

      if (!outcome.applied || !_isTargetAlive(targetGrenadeId)) {
        return;
      }
      final newSelection = Set<int>.from(_selectedTagIds)
        ..removeAll(roleTagIds);
      if (targetTag != null) {
        newSelection.add(targetTag.id);
      }
      _selectedTagIds = newSelection;
      if (mounted) {
        setState(() {});
      }
      if (outcome.changed) {
        // 仅组件仍挂载时同步详情页内存字段，避免调用方未判 mounted 直接 setState。
        if (mounted) {
          widget.onTeamChanged?.call(targetTeam);
        }
        widget.onTagsChanged?.call();
      }
    } on IsarError catch (e) {
      if (!isClosedIsarError(e, widget.tagService.isar)) rethrow;
    }
  }

  Future<void> _createQuickTag() {
    return _quickTagLock.run(
      context,
      () async {
        try {
          final targetGrenadeId = widget.grenadeId;
          final targetMapId = widget.mapId;
          final result = await showDialog<QuickTagDraft>(
            context: context,
            builder: (_) => const QuickCreateTagDialog(),
          );
          if (result == null || !_isTargetAlive(targetGrenadeId)) {
            return;
          }
          var wroteQuickTag = false;
          await _enqueueWrite(() async {
            if (!_isTargetAlive(targetGrenadeId)) return;
            try {
              final tag = await widget.tagService
                  .createTag(targetMapId, result.name, result.color);
              if (!_isTargetAlive(targetGrenadeId)) return;
              await widget.tagService.addTagToGrenade(targetGrenadeId, tag.id);
              if (!_isTargetAlive(targetGrenadeId)) return;
              final verified = await _verifyTagTogglePersisted(
                widget.tagService.isar,
                targetGrenadeId,
                tag.id,
              );
              if (verified == null ||
                  !verified.grenadeExists ||
                  !verified.tagExists ||
                  !verified.linkExists) {
                return;
              }
              wroteQuickTag = true;
            } on IsarError catch (e) {
              if (!isClosedIsarError(e, widget.tagService.isar)) rethrow;
            }
          });
          if (!wroteQuickTag || !_isTargetAlive(targetGrenadeId)) {
            return;
          }
          if (mounted) {
            await _loadData(showLoading: false);
          }
          if (!_isTargetAlive(targetGrenadeId)) return;
          widget.onTagsChanged?.call();
        } on IsarError catch (e) {
          if (!isClosedIsarError(e, widget.tagService.isar)) rethrow;
        } catch (e) {
          if (!widget.tagService.isar.isOpen) return;
          _showTagActionError('创建标签失败', e, prefixStateError: false);
        }
      },
      extraCanOpen: () => widget.tagService.isar.isOpen,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoading) {
      return const SizedBox(
        height: 60,
        child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
      );
    }

    final sortedTags = sortTagsForDisplay(_allTags);
    final visibleTags = _showAllTags
        ? sortedTags
        : sortedTags.take(_collapsedTagCount).toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            const Flexible(
              flex: 1,
              child: Text(
                '标签',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
              ),
            ),
            const SizedBox(width: 8),
            Flexible(
              flex: 2,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_selectedTagIds.isNotEmpty)
                    Flexible(
                      child: Text(
                        '${_selectedTagIds.length} 个已选',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(context).primaryColor,
                        ),
                      ),
                    ),
                  IconButton(
                    icon: const Icon(Icons.add_circle_outline, size: 20),
                    onPressed: _createQuickTag,
                    tooltip: '快速创建标签',
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        if (_allTags.isEmpty)
          const Text(
            '暂无标签，点击右上角创建',
            style: TextStyle(color: Colors.grey, fontSize: 12),
          )
        else
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: visibleTags
                    .map(
                      (tag) => SelectableTagChip(
                        tag: tag,
                        selected: _selectedTagIds.contains(tag.id),
                        onTap: () {
                          if (!mounted || !widget.tagService.isar.isOpen) {
                            return;
                          }
                          unawaited(_toggleTag(tag));
                        },
                      ),
                    )
                    .toList(),
              ),
              if (sortedTags.length > _collapsedTagCount)
                TagExpandToggleButton(
                  expanded: _showAllTags,
                  hiddenCount: sortedTags.length - visibleTags.length,
                  onPressed: () => setState(() => _showAllTags = !_showAllTags),
                ),
            ],
          ),
      ],
    );
  }
}

/// 显示道具标签的只读展示组件。
class GrenadeTagDisplay extends StatefulWidget {
  final List<Tag> tags;
  final bool compact;

  const GrenadeTagDisplay({
    super.key,
    required this.tags,
    this.compact = false,
  });

  @override
  State<GrenadeTagDisplay> createState() => _GrenadeTagDisplayState();
}

class _GrenadeTagDisplayState extends State<GrenadeTagDisplay> {
  bool _showAllTags = false;

  @override
  Widget build(BuildContext context) {
    if (widget.tags.isEmpty) return const SizedBox.shrink();
    final sortedTags = sortTagsForDisplay(widget.tags);
    final visibleTags = _showAllTags
        ? sortedTags
        : sortedTags.take(_collapsedTagCount).toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 4,
          runSpacing: 4,
          children: visibleTags.map((tag) {
            final color = Color(tag.colorValue);
            return Container(
              padding: EdgeInsets.symmetric(
                horizontal: widget.compact ? 6 : 8,
                vertical: widget.compact ? 2 : 4,
              ),
              decoration: BoxDecoration(
                color: color.withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(widget.compact ? 8 : 12),
                border: Border.all(color: color.withValues(alpha: 0.3)),
              ),
              child: Text(
                tag.name,
                style: TextStyle(
                  fontSize: widget.compact ? 10 : 12,
                  color: color,
                ),
              ),
            );
          }).toList(),
        ),
        if (sortedTags.length > _collapsedTagCount)
          TagExpandToggleButton(
            expanded: _showAllTags,
            hiddenCount: sortedTags.length - visibleTags.length,
            onPressed: () => setState(() => _showAllTags = !_showAllTags),
          ),
      ],
    );
  }
}
