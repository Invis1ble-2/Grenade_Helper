import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:isar_community/isar.dart';

import '../../main.dart';
import '../../models.dart';
import '../../providers.dart';
import '../../services/data/package_sync_helpers.dart';
import '../../services/data_service.dart';
import '../../services/impact_group_helper.dart';
import '../../services/lan_sync/lan_sync_local_store.dart';
import '../../utils/dialog_route_guards.dart';
import '../../utils/isar_lifecycle_guards.dart';
import '../../widgets/grenade_type_icon.dart';
import 'map_clustering.dart';
import 'map_markers_and_lines.dart';

export '../../services/impact_group_helper.dart';

bool isGrenadeUnassignedToGroup(Grenade g, Set<int> validGroupIds) =>
    g.impactGroupId == null || !validGroupIds.contains(g.impactGroupId);

// 优先保留当前簇成员绑定的同层分组，未被他簇占用的空分组按距离保留
Future<List<ImpactGroup>> loadImpactGroups(
  Isar isar,
  GrenadeCluster? cluster,
  int? layerId, {
  double threshold = 0.02,
}) {
  if (cluster == null || layerId == null) return Future.value(const []);
  return runIsarGuarded(
    isar,
    () async {
      final allGroups =
          await isar.impactGroups.filter().layerIdEqualTo(layerId).findAll();
      if (allGroups.isEmpty || !isar.isOpen) return const <ImpactGroup>[];
      final clusterGrenadeIds = cluster.grenades.map((g) => g.id).toSet();
      final referencedIds =
          cluster.grenades.map((g) => g.impactGroupId).whereType<int>().toSet();
      final layerGrenades = await isar.grenades
          .filter()
          .layer((q) => q.idEqualTo(layerId))
          .findAll();
      if (!isar.isOpen) return const <ImpactGroup>[];
      final otherOccupiedGroupIds = <int>{};
      for (final g in layerGrenades) {
        if (clusterGrenadeIds.contains(g.id)) continue;
        final groupId = g.impactGroupId;
        if (groupId != null) {
          otherOccupiedGroupIds.add(groupId);
        }
      }
      final thresholdSq = threshold * threshold;
      return allGroups.where((g) {
        if (referencedIds.contains(g.id)) return true;
        if (otherOccupiedGroupIds.contains(g.id)) return false;
        final dx = (g.impactXRatio - cluster.xRatio).abs();
        final dy = (g.impactYRatio - cluster.yRatio).abs();
        return (dx * dx + dy * dy) < thresholdSq;
      }).toList();
    },
    onClosed: () => const <ImpactGroup>[],
  );
}

class MapImpactTypeSelector extends ConsumerWidget {
  final Map<int, List<Grenade>> typeGroups;
  final GrenadeCluster? cluster;
  final int? layerId;
  final bool isEditMode;
  final bool useLegacyMarkers;
  final List<ImpactGroup>? customGroups;
  final void Function(void Function())? setPanelState;
  final void Function(int? groupId, int? typeFilter) onSelectImpactFilter;
  final Future<void> Function(
    ImpactGroup group,
    List<Grenade> grenades,
    void Function(void Function())? setPanelState,
  ) onOpenGroupImpactAreaDrawing;
  final VoidCallback onParentRefresh;

  const MapImpactTypeSelector({
    super.key,
    required this.typeGroups,
    required this.cluster,
    required this.layerId,
    required this.isEditMode,
    required this.useLegacyMarkers,
    this.customGroups,
    required this.setPanelState,
    required this.onSelectImpactFilter,
    required this.onOpenGroupImpactAreaDrawing,
    required this.onParentRefresh,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isar = ref.read(isarProvider);
    if (customGroups != null) {
      return _buildContent(context, isar, customGroups!);
    }
    return FutureBuilder<List<ImpactGroup>>(
      future: loadImpactGroups(isar, cluster, layerId),
      builder: (context, snapshot) =>
          _buildContent(context, isar, snapshot.data ?? []),
    );
  }

  Widget _buildContent(
    BuildContext context,
    Isar isar,
    List<ImpactGroup> resolvedGroups,
  ) {
    final validGroupIds = resolvedGroups.map((g) => g.id).toSet();
    final allGrenades = typeGroups.values.expand((e) => e).toList();
    final unassignedGrenades = allGrenades
        .where((g) => isGrenadeUnassignedToGroup(g, validGroupIds))
        .toList();

    if (resolvedGroups.isEmpty && unassignedGrenades.isEmpty) {
      return Center(
        child: SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.folder_open,
                    size: 48,
                    color: Colors.purpleAccent.withValues(alpha: 0.5)),
                const SizedBox(height: 12),
                Text("暂无分组和道具",
                    style: TextStyle(
                        color: Theme.of(context).textTheme.bodySmall?.color,
                        fontSize: 14)),
                const SizedBox(height: 8),
                Text("点击右上角 + 按钮创建分组或添加道具",
                    style: TextStyle(
                        color: Theme.of(context)
                            .textTheme
                            .bodySmall
                            ?.color
                            ?.withValues(alpha: 0.6),
                        fontSize: 12)),
              ],
            ),
          ),
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.symmetric(vertical: 8),
      children: [
        if (unassignedGrenades.isNotEmpty || resolvedGroups.isEmpty)
          ListTile(
            leading: Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: Colors.grey.withValues(alpha: 0.2),
                shape: BoxShape.circle,
                border: Border.all(color: Colors.grey, width: 2),
              ),
              child: const Icon(Icons.inbox, size: 20, color: Colors.grey),
            ),
            title: const Text("未分类",
                style: TextStyle(
                    color: Colors.grey,
                    fontWeight: FontWeight.bold,
                    fontSize: 14)),
            subtitle: Text("${unassignedGrenades.length} 个投掷点",
                style: TextStyle(
                    color: Theme.of(context).textTheme.bodySmall?.color,
                    fontSize: 12)),
            trailing: Icon(Icons.chevron_right,
                color: Colors.grey.withValues(alpha: 0.7)),
            onTap: () {
              onSelectImpactFilter(-1, null);
              setPanelState?.call(() {});
            },
          ),
        if (resolvedGroups.isNotEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Row(
              children: [
                Container(
                    width: 20,
                    height: 1,
                    color: Colors.purpleAccent.withValues(alpha: 0.5)),
                const SizedBox(width: 8),
                Text("自定义分组",
                    style: TextStyle(
                        color: Colors.purpleAccent.withValues(alpha: 0.8),
                        fontSize: 12,
                        fontWeight: FontWeight.w500)),
                const SizedBox(width: 8),
                Expanded(
                    child: Container(
                        height: 1,
                        color: Colors.purpleAccent.withValues(alpha: 0.5))),
              ],
            ),
          ),
        ...resolvedGroups.map((group) {
          final typeColor = mapGroupTypeColor(group.type);
          final groupGrenades =
              allGrenades.where((g) => g.impactGroupId == group.id).toList();

          return ListTile(
            leading: MapGrenadeTypeBadge(
              type: group.type,
              color: typeColor,
              size: 40,
              iconSize: useLegacyMarkers ? 21 : 26,
              backgroundColor: Colors.purpleAccent.withValues(alpha: 0.2),
              borderColor: Colors.purpleAccent,
            ),
            title: Text(
              group.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.purpleAccent,
                fontWeight: FontWeight.bold,
                fontSize: 14,
              ),
            ),
            subtitle: Text(
              "${mapTypeName(group.type)} · ${groupGrenades.length} 个投掷点",
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: Theme.of(context).textTheme.bodySmall?.color,
                fontSize: 12,
              ),
            ),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if ((group.type == GrenadeType.smoke ||
                        group.type == GrenadeType.molotov) &&
                    layerId != null &&
                    isEditMode)
                  buildCompactMapActionButton(
                    onPressed: () {
                      if (groupGrenades.isEmpty) {
                        ScaffoldMessenger.of(context).hideCurrentSnackBar();
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                            content: Text('该分组暂无道具，请先往分组分配道具后再绘制爆点区域'),
                            backgroundColor: Colors.orange,
                            behavior: SnackBarBehavior.floating,
                            duration: Duration(seconds: 2),
                          ),
                        );
                        return;
                      }
                      onOpenGroupImpactAreaDrawing(
                        group,
                        groupGrenades,
                        setPanelState,
                      );
                    },
                    icon: Icons.brush,
                    color: Colors.amber,
                    tooltip: "绘制分组爆点范围",
                  ),
                if (isEditMode)
                  buildCompactMapActionButton(
                    onPressed: () => showAssignGrenadesToGroupDialog(
                      context: context,
                      isar: isar,
                      group: group,
                      allGrenades: allGrenades,
                      useLegacyMarkers: useLegacyMarkers,
                      setPanelState: setPanelState,
                      onSaved: onParentRefresh,
                    ),
                    icon: Icons.playlist_add,
                    color: Colors.amber,
                    tooltip: "分类投掷点",
                  ),
                if (isEditMode)
                  buildCompactMapActionButton(
                    onPressed: () => deleteImpactGroup(
                      context: context,
                      isar: isar,
                      group: group,
                      setPanelState: setPanelState,
                      onDeleted: onParentRefresh,
                    ),
                    icon: Icons.delete_outline,
                    color: Colors.red.withValues(alpha: 0.7),
                    tooltip: "删除分组",
                  ),
                Icon(Icons.chevron_right,
                    color: Colors.purpleAccent.withValues(alpha: 0.7)),
              ],
            ),
            onTap: () {
              onSelectImpactFilter(group.id, group.type);
              setPanelState?.call(() {});
            },
          );
        }),
      ],
    );
  }
}

class _MapImpactTypeChip extends StatelessWidget {
  final int type;
  final int selectedType;
  final ValueChanged<int> onTap;

  const _MapImpactTypeChip({
    required this.type,
    required this.selectedType,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final isSelected = type == selectedType;
    final name = mapTypeName(type);
    final typeColor = mapGroupTypeColor(type);

    return GestureDetector(
      onTap: () => onTap(type),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: isSelected
              ? typeColor.withValues(alpha: 0.3)
              : Colors.black.withValues(alpha: 0.2),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: isSelected ? typeColor : Colors.grey.withValues(alpha: 0.5),
            width: isSelected ? 2 : 1,
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            GrenadeTypeIcon(type: type, size: 19, color: typeColor),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                name,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    color: typeColor,
                    fontWeight:
                        isSelected ? FontWeight.bold : FontWeight.normal,
                    fontSize: 13),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

final _impactDialogLock = RouteContextLock();

// 校验同层同类型邻域内是否已存在同名爆点分组
Future<bool> _hasDuplicateImpactGroupNameInArea({
  required Isar isar,
  required int layerId,
  required int type,
  required String normalizedName,
  required double xRatio,
  required double yRatio,
  int? excludeGroupId,
  Set<int> alwaysMatchGroupIds = const <int>{},
  bool inclusiveRadius = false,
}) async {
  final sameLayerTypeGroups = await isar.impactGroups
      .filter()
      .layerIdEqualTo(layerId)
      .typeEqualTo(type)
      .findAll();
  return sameLayerTypeGroups.any((other) {
    if (excludeGroupId != null && other.id == excludeGroupId) return false;
    if (normalizeImpactGroupName(other.name) != normalizedName) return false;
    if (alwaysMatchGroupIds.contains(other.id)) return true;
    if (!inclusiveRadius) {
      return isWithinImpactGroupRadius(other, xRatio, yRatio);
    }
    final dx = other.impactXRatio - xRatio;
    final dy = other.impactYRatio - yRatio;
    return dx * dx + dy * dy <= 0.02 * 0.02;
  });
}

// 解析爆点分组创建或重命名所需的作用域、语义键及晚于历史墓碑的单调时间戳
Future<
    ({
      ({String mapName, String layerName})? scope,
      String? targetEntityKey,
      String? oldEntityKey,
      DateTime updatedAt,
    })> _resolveImpactGroupMutationContext({
  required Isar isar,
  required int layerId,
  required int type,
  required String name,
  required double xRatio,
  required double yRatio,
  String? oldName,
  int? minExistingUpdatedAtMs,
}) async {
  final scope = await loadImpactGroupLayerScope(isar, layerId);
  var updatedAt = DateTime.now();
  if (scope == null) {
    return (
      scope: null,
      targetEntityKey: null,
      oldEntityKey: null,
      updatedAt: updatedAt,
    );
  }
  final targetEntityKey = buildImpactGroupTombstoneKey(
    mapName: scope.mapName,
    layerName: scope.layerName,
    type: type,
    name: name,
    impactXRatio: xRatio,
    impactYRatio: yRatio,
  );
  final oldEntityKey = oldName == null
      ? null
      : buildImpactGroupTombstoneKey(
          mapName: scope.mapName,
          layerName: scope.layerName,
          type: type,
          name: oldName,
          impactXRatio: xRatio,
          impactYRatio: yRatio,
        );
  final existingTombstones = await loadExistingImpactGroupTombstoneDeletedAtMs(
    mapName: scope.mapName,
    entityKeys: [
      targetEntityKey,
      if (oldEntityKey != null) oldEntityKey,
    ],
  );
  updatedAt = resolveMonotonicImpactGroupTimestamp(
    candidate: updatedAt,
    strictlyAfterMs: [
      minExistingUpdatedAtMs,
      existingTombstones[targetEntityKey],
      if (oldEntityKey != null) existingTombstones[oldEntityKey],
    ],
  );
  return (
    scope: scope,
    targetEntityKey: targetEntityKey,
    oldEntityKey: oldEntityKey,
    updatedAt: updatedAt,
  );
}

Future<void> showAddImpactGroupDialog({
  required BuildContext context,
  required Isar isar,
  required GrenadeCluster cluster,
  required int layerId,
  required void Function(void Function()) setPanelState,
  required VoidCallback onCreated,
}) =>
    _impactDialogLock.run(context, () async {
      await showDialog<void>(
        context: context,
        builder: (_) => _AddImpactGroupDialog(
          isar: isar,
          cluster: cluster,
          layerId: layerId,
          setPanelState: setPanelState,
          onCreated: onCreated,
        ),
      );
    });

class _AddImpactGroupDialog extends StatefulWidget {
  final Isar isar;
  final GrenadeCluster cluster;
  final int layerId;
  final void Function(void Function()) setPanelState;
  final VoidCallback onCreated;

  const _AddImpactGroupDialog({
    required this.isar,
    required this.cluster,
    required this.layerId,
    required this.setPanelState,
    required this.onCreated,
  });

  @override
  State<_AddImpactGroupDialog> createState() => _AddImpactGroupDialogState();
}

class _AddImpactGroupDialogState extends State<_AddImpactGroupDialog> {
  final TextEditingController _nameController = TextEditingController();
  final _closeGuard = DialogCloseGuard();
  int _selectedType = GrenadeType.smoke;
  String? _errorText;
  bool _isSubmitting = false;

  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_isSubmitting || !_closeGuard.canClose(context)) return;
    final name = _nameController.text.trim();
    if (name.isEmpty) {
      setState(() => _errorText = "请输入分组名称");
      return;
    }
    setState(() => _isSubmitting = true);
    try {
      final normalizedName = normalizeImpactGroupName(name);
      final referencedGroupIds = widget.cluster.grenades
          .map((g) => g.impactGroupId)
          .whereType<int>()
          .toSet();
      final hasDuplicate = await _hasDuplicateImpactGroupNameInArea(
        isar: widget.isar,
        layerId: widget.layerId,
        type: _selectedType,
        normalizedName: normalizedName,
        xRatio: widget.cluster.xRatio,
        yRatio: widget.cluster.yRatio,
        alwaysMatchGroupIds: referencedGroupIds,
        inclusiveRadius: true,
      );
      if (hasDuplicate) {
        if (mounted) {
          setState(() {
            _errorText = "该爆点下分组名称已存在";
            _isSubmitting = false;
          });
        }
        return;
      }
      final ctx = await _resolveImpactGroupMutationContext(
        isar: widget.isar,
        layerId: widget.layerId,
        type: _selectedType,
        name: name,
        xRatio: widget.cluster.xRatio,
        yRatio: widget.cluster.yRatio,
      );
      final group = ImpactGroup(
        name: name,
        type: _selectedType,
        impactXRatio: widget.cluster.xRatio,
        impactYRatio: widget.cluster.yRatio,
        layerId: widget.layerId,
        updated: ctx.updatedAt,
      );
      await widget.isar.writeTxn(() async {
        await widget.isar.impactGroups.put(group);
      });
      if (ctx.scope != null && ctx.targetEntityKey != null) {
        await clearStaleImpactGroupTombstones(
          mapName: ctx.scope!.mapName,
          targets: [
            (
              entityKey: ctx.targetEntityKey!,
              maxDeletedAtMs: group.updatedAt.millisecondsSinceEpoch,
            ),
          ],
        );
      }
      sendOverlayCommand('reload_data');
      if (mounted) {
        final closed = _closeGuard.dismissSelf(context);
        if (!closed) {
          setState(() => _isSubmitting = false);
        }
      }
      widget.setPanelState(() {});
      widget.onCreated();
    } catch (e) {
      if (mounted) {
        setState(() {
          _isSubmitting = false;
          _errorText = '创建失败: $e';
        });
      }
    }
  }

  Widget _buildTypeChipRow(int leftType, int rightType) {
    Widget chip(int type) => Expanded(
          child: _MapImpactTypeChip(
            type: type,
            selectedType: _selectedType,
            onTap: (selected) {
              if (_isSubmitting) return;
              setState(() {
                _selectedType = selected;
                _errorText = null;
              });
            },
          ),
        );
    return Row(
      children: [chip(leftType), const SizedBox(width: 8), chip(rightType)],
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_isSubmitting,
      child: AlertDialog(
        backgroundColor: Theme.of(context).colorScheme.surface,
        scrollable: true,
        title: Row(
          children: [
            const Icon(Icons.add_circle, color: Colors.purpleAccent),
            const SizedBox(width: 8),
            Flexible(
              child: Text("添加爆点分组",
                  style: TextStyle(
                      color: Theme.of(context).textTheme.bodyLarge?.color)),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text("选择道具类型",
                style: TextStyle(
                    color: Theme.of(context).textTheme.bodySmall?.color,
                    fontSize: 12)),
            const SizedBox(height: 12),
            _buildTypeChipRow(GrenadeType.smoke, GrenadeType.flash),
            const SizedBox(height: 8),
            _buildTypeChipRow(GrenadeType.molotov, GrenadeType.he),
            const SizedBox(height: 16),
            Text("分组名称",
                style: TextStyle(
                    color: Theme.of(context).textTheme.bodySmall?.color,
                    fontSize: 12)),
            const SizedBox(height: 8),
            TextField(
              controller: _nameController,
              enabled: !_isSubmitting,
              decoration: InputDecoration(
                hintText: "例如: 烟雾1、A点闪等",
                errorText: _errorText,
                border: const OutlineInputBorder(),
                isDense: true,
              ),
              autofocus: true,
              onChanged: (_) {
                if (_errorText != null) {
                  setState(() => _errorText = null);
                }
              },
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: _isSubmitting ? null : () => _closeGuard.pop(context),
            child: const Text("取消"),
          ),
          ElevatedButton(
            onPressed: _isSubmitting ? null : _submit,
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.purpleAccent,
              foregroundColor: Colors.white,
            ),
            child: const Text("创建"),
          ),
        ],
      ),
    );
  }
}

Future<void> showAssignGrenadesToGroupDialog({
  required BuildContext context,
  required Isar isar,
  required ImpactGroup group,
  required List<Grenade> allGrenades,
  required bool useLegacyMarkers,
  required void Function(void Function())? setPanelState,
  required VoidCallback onSaved,
}) =>
    _impactDialogLock.run(context, () async {
      final eligibleGrenades =
          allGrenades.where((g) => g.type == group.type).toList();
      final assignedIds = eligibleGrenades
          .where((g) => g.impactGroupId == group.id)
          .map((g) => g.id)
          .toSet();
      Set<int> selectedIds = Set.from(assignedIds);
      bool isSubmitting = false;
      final closeGuard = DialogCloseGuard();

      await showDialog<void>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialogState) {
            final maxContentHeight =
                math.min(300.0, MediaQuery.sizeOf(ctx).height * 0.45);
            return PopScope(
              canPop: !isSubmitting,
              child: AlertDialog(
                backgroundColor: Theme.of(ctx).colorScheme.surface,
                title: Row(
                  children: [
                    const Icon(Icons.playlist_add, color: Colors.amber),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text("分类投掷点到 \"${group.name}\"",
                          maxLines: 1,
                          style: TextStyle(
                              color: Theme.of(ctx).textTheme.bodyLarge?.color,
                              fontSize: 16),
                          overflow: TextOverflow.ellipsis),
                    ),
                  ],
                ),
                content: SizedBox(
                  width: double.maxFinite,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxHeight: maxContentHeight),
                    child: eligibleGrenades.isEmpty
                        ? Center(
                            child: SingleChildScrollView(
                              child: Text(
                                "没有 ${mapTypeName(group.type)} 类型的投掷点",
                                style: TextStyle(
                                  color:
                                      Theme.of(ctx).textTheme.bodySmall?.color,
                                ),
                              ),
                            ),
                          )
                        : ListView.builder(
                            shrinkWrap: true,
                            itemCount: eligibleGrenades.length,
                            itemBuilder: (ctx, index) {
                              final g = eligibleGrenades[index];
                              final isSelected = selectedIds.contains(g.id);
                              final typeColor = mapGroupTypeColor(g.type);

                              return CheckboxListTile(
                                value: isSelected,
                                onChanged: isSubmitting
                                    ? null
                                    : (val) {
                                        setDialogState(() {
                                          if (val == true) {
                                            selectedIds.add(g.id);
                                          } else {
                                            selectedIds.remove(g.id);
                                          }
                                        });
                                      },
                                activeColor: Colors.purpleAccent,
                                title: Text(g.title,
                                    style: TextStyle(
                                        color: Theme.of(ctx)
                                            .textTheme
                                            .bodyLarge
                                            ?.color,
                                        fontSize: 14),
                                    overflow: TextOverflow.ellipsis),
                                subtitle: Text(mapTypeName(g.type),
                                    style: TextStyle(
                                        color: typeColor, fontSize: 12)),
                                secondary: MapGrenadeTypeBadge(
                                  type: g.type,
                                  color: typeColor,
                                  size: 30,
                                  iconSize: useLegacyMarkers ? 15 : 20,
                                  backgroundColor:
                                      typeColor.withValues(alpha: 0.2),
                                  borderWidth: 1.5,
                                ),
                                dense: true,
                              );
                            },
                          ),
                  ),
                ),
                actions: [
                  TextButton(
                    onPressed: isSubmitting ? null : () => closeGuard.pop(ctx),
                    child: const Text("取消"),
                  ),
                  ElevatedButton(
                    onPressed: isSubmitting
                        ? null
                        : () async {
                            if (isSubmitting || !closeGuard.canClose(ctx)) {
                              return;
                            }
                            setDialogState(() => isSubmitting = true);
                            try {
                              if (!isar.isOpen) throw StateError('数据库已关闭');
                              var hasChanges = false;
                              String? overlapConflictTitle;
                              final deletedSnapshots =
                                  <DeletedImpactGroupSnapshot>[];
                              final syncedPairs =
                                  <({Grenade memory, Grenade persisted})>[];
                              late final DateTime now;
                              await isar.writeTxn(() async {
                                if (!isar.isOpen) throw StateError('数据库已关闭');
                                now = DateTime.now();
                                final latestGroup =
                                    await isar.impactGroups.get(group.id);
                                final candidateOldGroupIds = <int>{};
                                final pendingGrenades = <Grenade>[];
                                final pendingPairs =
                                    <({Grenade memory, Grenade persisted})>[];
                                for (final g in eligibleGrenades) {
                                  final fresh = await isar.grenades.get(g.id);
                                  if (fresh == null) continue;
                                  final prevGroupId = fresh.impactGroupId;
                                  final wantsAssign =
                                      selectedIds.contains(g.id);
                                  if (wantsAssign && latestGroup == null) {
                                    continue;
                                  }
                                  final targetGroupId = wantsAssign
                                      ? latestGroup!.id
                                      : (prevGroupId == group.id
                                          ? null
                                          : prevGroupId);
                                  var grenadeChanged = false;
                                  if (prevGroupId != targetGroupId) {
                                    if (prevGroupId != null) {
                                      candidateOldGroupIds.add(prevGroupId);
                                    }
                                    fresh.impactGroupId = targetGroupId;
                                    grenadeChanged = true;
                                  }
                                  if (targetGroupId == group.id &&
                                      latestGroup != null) {
                                    final oldX = fresh.impactXRatio;
                                    final oldY = fresh.impactYRatio;
                                    final needsShift = oldX == null ||
                                        oldY == null ||
                                        !isWithinImpactGroupRadius(
                                          latestGroup,
                                          oldX,
                                          oldY,
                                        );
                                    if (needsShift) {
                                      final wasUnsetThrow =
                                          fresh.type != GrenadeType.wallbang &&
                                              oldX != null &&
                                              oldY != null &&
                                              isZeroLengthPointPair(
                                                fresh.xRatio,
                                                fresh.yRatio,
                                                oldX,
                                                oldY,
                                              );
                                      // 独立投掷点若与目标分组坐标重合会退化为零长度，拦截此次写入
                                      if (fresh.type != GrenadeType.wallbang &&
                                          !wasUnsetThrow &&
                                          isZeroLengthPointPair(
                                            fresh.xRatio,
                                            fresh.yRatio,
                                            latestGroup.impactXRatio,
                                            latestGroup.impactYRatio,
                                          )) {
                                        overlapConflictTitle = fresh.title;
                                        return;
                                      }
                                      applyImpactPointMoveToGrenade(
                                        fresh,
                                        latestGroup.impactXRatio,
                                        latestGroup.impactYRatio,
                                      );
                                      grenadeChanged = true;
                                    }
                                  }
                                  if (grenadeChanged) {
                                    fresh.updatedAt =
                                        resolveMonotonicImpactGroupTimestamp(
                                      candidate: now,
                                      strictlyAfterMs: [
                                        fresh.updatedAt.millisecondsSinceEpoch,
                                      ],
                                    );
                                    fresh.hasLocalEdits = true;
                                    pendingGrenades.add(fresh);
                                    pendingPairs
                                        .add((memory: g, persisted: fresh));
                                  }
                                }
                                if (!isar.isOpen) throw StateError('数据库已关闭');
                                if (pendingGrenades.isNotEmpty) {
                                  await isar.grenades.putAll(pendingGrenades);
                                  syncedPairs.addAll(pendingPairs);
                                  hasChanges = true;
                                }
                                for (final oldGroupId in candidateOldGroupIds) {
                                  final snapshot =
                                      await detachAndDeleteEmptyImpactGroupInTxn(
                                    isar,
                                    oldGroupId,
                                  );
                                  if (snapshot != null) {
                                    deletedSnapshots.add(snapshot);
                                  }
                                }
                              });
                              if (overlapConflictTitle != null) {
                                if (ctx.mounted) {
                                  setDialogState(() => isSubmitting = false);
                                  ScaffoldMessenger.maybeOf(ctx)?.showSnackBar(
                                    SnackBar(
                                      content: Text(
                                        '「$overlapConflictTitle」的投掷点与目标分组爆点重合，不能归入该分组',
                                      ),
                                      backgroundColor: Colors.orange,
                                    ),
                                  );
                                }
                                return;
                              }
                              for (final pair in syncedPairs) {
                                syncPersistedGrenadeImpactFields(
                                  pair.memory,
                                  pair.persisted,
                                );
                              }
                              if (deletedSnapshots.isNotEmpty) {
                                try {
                                  await recordDeletedImpactGroupTombstones(
                                    deletedSnapshots,
                                    deletedAt: now,
                                  );
                                } catch (e, st) {
                                  debugPrint('写入爆点分组墓碑失败: $e\n$st');
                                }
                              }
                              if (hasChanges || deletedSnapshots.isNotEmpty) {
                                sendOverlayCommand('reload_data');
                              }
                              if (ctx.mounted) {
                                final closed = closeGuard.dismissSelf(ctx);
                                if (!closed) {
                                  setDialogState(() => isSubmitting = false);
                                }
                              }
                              setPanelState?.call(() {});
                              onSaved();
                            } catch (e) {
                              if (ctx.mounted) {
                                setDialogState(() => isSubmitting = false);
                                ScaffoldMessenger.maybeOf(ctx)?.showSnackBar(
                                  SnackBar(
                                    content: Text('保存失败: $e'),
                                    backgroundColor: Colors.red,
                                  ),
                                );
                              }
                            }
                          },
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.purpleAccent,
                      foregroundColor: Colors.white,
                    ),
                    child: const Text("确定"),
                  ),
                ],
              ),
            );
          },
        ),
      );
    });

Future<void> deleteImpactGroup({
  required BuildContext context,
  required Isar isar,
  required ImpactGroup group,
  required void Function(void Function())? setPanelState,
  required VoidCallback onDeleted,
}) =>
    _impactDialogLock.run(context, () async {
      final confirm = await showMapDeleteConfirmDialog(
        context,
        title: "删除分组",
        content: "确定要删除分组 \"${group.name}\" 吗？\n该分组下的投掷点不会被删除。",
      );
      if (confirm != true ||
          !context.mounted ||
          !context.isCurrentRoute ||
          !isar.isOpen) {
        return;
      }
      try {
        await DataService(isar).deleteImpactGroup(group);
        if (!isar.isOpen) return;
        sendOverlayCommand('reload_data');
        setPanelState?.call(() {});
        onDeleted();
      } catch (e) {
        if (isClosedIsarError(e, isar)) return;
        if (context.mounted) {
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
            SnackBar(
              content: Text('删除失败: $e'),
              backgroundColor: Colors.red,
            ),
          );
        }
      }
    });

Future<void> showRenameImpactPointDialog({
  required BuildContext context,
  required Isar isar,
  ImpactGroup? group,
  Grenade? grenade,
  required VoidCallback onSuccess,
}) =>
    _impactDialogLock.run(context, () async {
      await showDialog<void>(
        context: context,
        builder: (_) => _RenameImpactPointDialog(
          isar: isar,
          group: group,
          grenade: grenade,
          onSuccess: onSuccess,
        ),
      );
    });

class _RenameImpactPointDialog extends StatefulWidget {
  final Isar isar;
  final ImpactGroup? group;
  final Grenade? grenade;
  final VoidCallback onSuccess;

  const _RenameImpactPointDialog({
    required this.isar,
    this.group,
    this.grenade,
    required this.onSuccess,
  });

  @override
  State<_RenameImpactPointDialog> createState() =>
      _RenameImpactPointDialogState();
}

class _RenameImpactPointDialogState extends State<_RenameImpactPointDialog> {
  late final TextEditingController _controller;
  final _closeGuard = DialogCloseGuard();
  String? _errorText;
  bool _isSubmitting = false;

  bool get _isGroup => widget.group != null;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(
      text: _isGroup ? widget.group!.name : (widget.grenade?.description ?? ""),
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_isSubmitting || !_closeGuard.canClose(context)) return;
    final trimmed = _controller.text.trim();
    if (_isGroup && trimmed.isEmpty) {
      setState(() => _errorText = '分组名称不能为空');
      return;
    }
    final isar = widget.isar;
    final group = widget.group;
    if (group != null && group.name.trim() == trimmed) {
      _closeGuard.pop(context);
      return;
    }
    setState(() => _isSubmitting = true);
    try {
      if (!isar.isOpen) throw StateError('数据库已关闭');
      if (group != null) {
        final normalizedTarget = normalizeImpactGroupName(trimmed);
        final hasDuplicate = await _hasDuplicateImpactGroupNameInArea(
          isar: isar,
          layerId: group.layerId,
          type: group.type,
          normalizedName: normalizedTarget,
          xRatio: group.impactXRatio,
          yRatio: group.impactYRatio,
          excludeGroupId: group.id,
        );
        if (hasDuplicate) {
          if (!mounted) return;
          setState(() {
            _errorText = '同一爆点下已存在同名分组';
            _isSubmitting = false;
          });
          return;
        }

        final oldName = group.name;
        final isCrossSemanticRename =
            normalizeImpactGroupName(oldName) != normalizedTarget;
        final ctx = await _resolveImpactGroupMutationContext(
          isar: isar,
          layerId: group.layerId,
          type: group.type,
          name: trimmed,
          xRatio: group.impactXRatio,
          yRatio: group.impactYRatio,
          oldName: isCrossSemanticRename ? oldName : null,
          minExistingUpdatedAtMs: group.updatedAt.millisecondsSinceEpoch,
        );
        final scope = ctx.scope;
        final targetEntityKey = ctx.targetEntityKey;
        final oldEntityKey = ctx.oldEntityKey;
        var now = ctx.updatedAt;
        var groupUpdated = false;
        await isar.writeTxn(() async {
          if (!isar.isOpen) throw StateError('数据库已关闭');
          final targetGroup = await isar.impactGroups.get(group.id);
          if (targetGroup == null) return;
          now = resolveMonotonicImpactGroupTimestamp(
            candidate: now,
            strictlyAfterMs: [targetGroup.updatedAt.millisecondsSinceEpoch],
          );
          targetGroup.name = trimmed;
          targetGroup.updatedAt = now;
          await isar.impactGroups.put(targetGroup);
          groupUpdated = true;
          final linkedGrenades = await isar.grenades
              .filter()
              .impactGroupIdEqualTo(group.id)
              .findAll();
          for (final g in linkedGrenades) {
            final fresh = await isar.grenades.get(g.id);
            if (fresh == null) continue;
            fresh.updatedAt = resolveMonotonicImpactGroupTimestamp(
              candidate: now,
              strictlyAfterMs: [fresh.updatedAt.millisecondsSinceEpoch],
            );
            fresh.hasLocalEdits = true;
            await isar.grenades.put(fresh);
          }
        });
        if (groupUpdated) {
          group.name = trimmed;
          group.updatedAt = now;
        }

        // 仅当分组存活且旧语义键已不再被同层同类型其他分组占用时写入旧名称墓碑，并清理目标新语义键旧墓碑
        if (groupUpdated && scope != null) {
          final updatedAtMs = now.millisecondsSinceEpoch;
          if (isCrossSemanticRename && oldEntityKey != null && isar.isOpen) {
            try {
              final remainingGroups = await isar.impactGroups
                  .filter()
                  .layerIdEqualTo(group.layerId)
                  .typeEqualTo(group.type)
                  .findAll();
              final isOldKeyOccupied = remainingGroups.any((other) {
                final otherKey = buildImpactGroupTombstoneKey(
                  mapName: scope.mapName,
                  layerName: scope.layerName,
                  type: other.type,
                  name: other.name,
                  impactXRatio: other.impactXRatio,
                  impactYRatio: other.impactYRatio,
                );
                return otherKey == oldEntityKey;
              });
              if (!isOldKeyOccupied) {
                await LanSyncLocalStore().upsertEntityTombstones([
                  buildImpactGroupTombstoneEntry(
                    mapName: scope.mapName,
                    layerName: scope.layerName,
                    type: group.type,
                    name: oldName,
                    impactXRatio: group.impactXRatio,
                    impactYRatio: group.impactYRatio,
                    deletedAtMs: updatedAtMs,
                  ),
                ]);
              }
            } catch (e, st) {
              debugPrint('写入重命名爆点分组墓碑失败: $e\n$st');
            }
          }
          if (targetEntityKey != null) {
            await clearStaleImpactGroupTombstones(
              mapName: scope.mapName,
              targets: [
                (entityKey: targetEntityKey, maxDeletedAtMs: updatedAtMs),
              ],
            );
          }
        }

        if (groupUpdated) {
          sendOverlayCommand('reload_data');
          widget.onSuccess();
        }
        if (mounted) {
          final closed = _closeGuard.dismissSelf(context);
          if (!closed) {
            setState(() => _isSubmitting = false);
          }
        }
        return;
      }

      var updated = false;
      String? savedDesc;
      DateTime? savedUpdatedAt;
      final grenade = widget.grenade;
      await isar.writeTxn(() async {
        if (!isar.isOpen) throw StateError('数据库已关闭');
        if (grenade != null) {
          final fresh = await isar.grenades.get(grenade.id);
          if (fresh != null) {
            final nextUpdatedAt = resolveMonotonicImpactGroupTimestamp(
              candidate: DateTime.now(),
              strictlyAfterMs: [fresh.updatedAt.millisecondsSinceEpoch],
            );
            final nextDesc = trimmed.isEmpty ? null : trimmed;
            fresh.description = nextDesc;
            fresh.updatedAt = nextUpdatedAt;
            fresh.hasLocalEdits = true;
            await isar.grenades.put(fresh);
            savedDesc = nextDesc;
            savedUpdatedAt = nextUpdatedAt;
            updated = true;
          }
        }
      });
      if (updated && grenade != null) {
        grenade.description = savedDesc;
        grenade.updatedAt = savedUpdatedAt!;
        grenade.hasLocalEdits = true;
        sendOverlayCommand('reload_data');
      }
      widget.onSuccess();
      if (mounted) {
        final closed = _closeGuard.dismissSelf(context);
        if (!closed) {
          setState(() => _isSubmitting = false);
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _isSubmitting = false;
          _errorText = '保存失败: $e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_isSubmitting,
      child: AlertDialog(
        scrollable: true,
        title: Text(_isGroup ? "重命名分组" : "重命名爆点"),
        content: TextField(
          controller: _controller,
          enabled: !_isSubmitting,
          decoration: InputDecoration(
            labelText: "名称",
            errorText: _errorText,
          ),
          autofocus: true,
          onChanged: (_) {
            if (_errorText != null) {
              setState(() => _errorText = null);
            }
          },
        ),
        actions: [
          TextButton(
            onPressed: _isSubmitting ? null : () => _closeGuard.pop(context),
            child: const Text("取消"),
          ),
          TextButton(
            onPressed: _isSubmitting ? null : _submit,
            child: const Text("保存"),
          ),
        ],
      ),
    );
  }
}
