import 'package:flutter/material.dart';

import '../../models/tag.dart';
import '../../services/data/package_sync_helpers.dart';
import '../../services/data_service.dart';
import '../../services/lan_sync/lan_sync_local_store.dart';
import '../../widgets/grenade_selection_bars.dart';
import '../../widgets/grenade_type_icon.dart';
import '../../widgets/responsive_scale_box.dart';

String _formatDeletedAt(int? millis) {
  if (millis == null) return '-';
  final fallback = DateTime.fromMillisecondsSinceEpoch(0);
  final deletedAt = readSafeDateTimeFromMs(millis, fallback: fallback);
  if (millis != 0 && deletedAt == fallback) return '-';
  return formatDateTimeMinute(deletedAt);
}

/// 旧版道具包提示横幅
class LegacyPackageNoticeBanner extends StatelessWidget {
  final bool visible;
  final EdgeInsetsGeometry margin;

  const LegacyPackageNoticeBanner({
    super.key,
    required this.visible,
    this.margin = const EdgeInsets.fromLTRB(16, 12, 16, 0),
  });

  @override
  Widget build(BuildContext context) {
    if (!visible) {
      return const SizedBox.shrink();
    }
    return Container(
      width: double.infinity,
      margin: margin,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.orange.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.orange.withValues(alpha: 0.35)),
      ),
      child: const Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.warning_amber_rounded, color: Colors.orange),
          SizedBox(width: 8),
          Expanded(
            child: Text(
              '这是旧版道具包，未包含新版完整性校验。建议仅在信任来源下导入。',
              style: TextStyle(fontSize: 13),
            ),
          ),
        ],
      ),
    );
  }
}

// 按归一化地图名聚合预览包内该地图的全部道具
List<GrenadePreviewItem> grenadesForNormalizedMap(
  PackagePreviewResult preview,
  String mapName,
) {
  final targetKey = normalizeMapNameKey(mapName);
  if (targetKey.isEmpty) return const [];
  return [
    for (final entry in preview.grenadesByMap.entries)
      if (normalizeMapNameKey(entry.key) == targetKey) ...entry.value,
  ];
}

/// 道具类型筛选栏
typedef ImportPreviewTypeFilterBar = GrenadeTypeFilterBar;

/// 道具全选控制栏
class ImportPreviewSelectAllBar extends StatelessWidget {
  final int selectedInCurrent;
  final int currentTotal;
  final int totalSelectedCount;
  final bool enabled;
  final VoidCallback onToggleSelectAll;

  const ImportPreviewSelectAllBar({
    super.key,
    required this.selectedInCurrent,
    required this.currentTotal,
    required this.totalSelectedCount,
    this.enabled = true,
    required this.onToggleSelectAll,
  });

  @override
  Widget build(BuildContext context) {
    final allSelected = currentTotal > 0 && selectedInCurrent == currentTotal;
    final isPartial = selectedInCurrent > 0 && selectedInCurrent < currentTotal;
    return GrenadeSelectAllBar(
      value: isPartial ? null : allSelected,
      tristate: isPartial,
      label: '全选 ($selectedInCurrent/$currentTotal)',
      enabled: enabled,
      onToggle: onToggleSelectAll,
      trailing: Text(
        '已选 $totalSelectedCount 个',
        style: TextStyle(color: Colors.grey[600], fontSize: 12),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
    );
  }
}

/// 待导入道具列表项
class ImportPreviewGrenadeTile extends StatelessWidget {
  final GrenadePreviewItem grenade;
  final bool isSelected;
  final bool enabled;
  final ValueChanged<bool> onChanged;
  final VoidCallback onPreview;

  const ImportPreviewGrenadeTile({
    super.key,
    required this.grenade,
    required this.isSelected,
    this.enabled = true,
    required this.onChanged,
    required this.onPreview,
  });

  @override
  Widget build(BuildContext context) {
    final isLargeScale = context.effectiveTextScale > 1.2;
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        enabled: enabled,
        contentPadding: const EdgeInsets.symmetric(horizontal: 12),
        horizontalTitleGap: 8,
        leading: Checkbox(
          value: isSelected,
          onChanged: enabled ? (val) => onChanged(val == true) : null,
          activeColor: Colors.orange,
          visualDensity: VisualDensity.compact,
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        title: Row(
          children: [
            GrenadeTypeIcon(type: grenade.type, size: 18),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                grenade.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (!isLargeScale) ImportStatusBadge(status: grenade.status),
          ],
        ),
        subtitle: isLargeScale
            ? Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    ImportStatusBadge(status: grenade.status),
                    if (grenade.author != null)
                      Text(
                        'by: ${grenade.author}',
                        style: TextStyle(fontSize: 12, color: Colors.grey[600]),
                      ),
                  ],
                ),
              )
            : (grenade.author != null
                ? Text(
                    'by: ${grenade.author}',
                    style: TextStyle(fontSize: 12, color: Colors.grey[600]),
                  )
                : null),
        trailing: IconButton(
          icon: const Icon(Icons.visibility, color: Colors.blueAccent),
          tooltip: '预览道具',
          visualDensity: VisualDensity.compact,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
          style: IconButton.styleFrom(
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            minimumSize: const Size(32, 32),
          ),
          onPressed: enabled ? onPreview : null,
        ),
        dense: true,
        onTap: enabled ? () => onChanged(!isSelected) : null,
      ),
    );
  }
}

// 导入状态标签徽章，供导入预览列表与单道具预览页复用
class ImportStatusBadge extends StatelessWidget {
  final ImportStatus status;
  final EdgeInsetsGeometry padding;
  final double fontSize;

  const ImportStatusBadge({
    super.key,
    required this.status,
    this.padding = const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
    this.fontSize = 10,
  });

  @override
  Widget build(BuildContext context) {
    final (label, color) = switch (status) {
      ImportStatus.newItem => ('新增', Colors.green),
      ImportStatus.update => ('更新', Colors.orange),
      ImportStatus.skip => ('跳过', Colors.grey),
    };
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.2),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        label,
        style: TextStyle(fontSize: fontSize, color: color),
      ),
    );
  }
}

/// 道具删除墓碑列表项
class ImportPreviewTombstoneTile extends StatelessWidget {
  final PackageGrenadeTombstoneData item;
  final GrenadePreviewItem? localGrenade;
  final VoidCallback? onPreviewLocal;

  const ImportPreviewTombstoneTile({
    super.key,
    required this.item,
    required this.localGrenade,
    this.onPreviewLocal,
  });

  @override
  Widget build(BuildContext context) {
    final deletedAtText = _formatDeletedAt(item.deletedAt);
    final local = localGrenade;
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        leading: local != null
            ? GrenadeTypeIcon(type: local.type, size: 20)
            : const Icon(Icons.delete_outline, size: 20, color: Colors.grey),
        title: Text(local?.title ?? item.uniqueId),
        subtitle: Text(
          local != null
              ? '${local.mapName} - ${local.layerName} · $deletedAtText'
              : '${item.mapName} · $deletedAtText',
        ),
        trailing: local == null
            ? null
            : IconButton(
                icon: const Icon(Icons.visibility, color: Colors.blueAccent),
                tooltip: '预览本地道具',
                onPressed: onPreviewLocal,
              ),
      ),
    );
  }
}

/// 非道具实体删除墓碑列表项
class ImportPreviewEntityTombstoneTile extends StatelessWidget {
  final PackageEntityTombstoneData item;

  const ImportPreviewEntityTombstoneTile({
    super.key,
    required this.item,
  });

  @override
  Widget build(BuildContext context) {
    final deletedAtText = _formatDeletedAt(item.deletedAt);
    final payload = item.payload;
    final tagName =
        readJsonString(payload['tagName'], fallback: item.entityKey).trim();
    final entityName =
        readJsonString(payload['name'], fallback: item.entityKey).trim();
    final areaLayerName =
        readJsonString(payload['layerName'], fallback: 'Default').trim();
    final groupLayerName =
        readJsonString(payload['layerName'], fallback: '-').trim();
    final dimension =
        readOptionalJsonInt(payload['dimension']) ?? TagDimension.custom;
    final (icon, title, subtitle) = switch (item.entityType) {
      LanSyncEntityTombstoneType.tag => (
          Icons.sell_outlined,
          '标签：$tagName',
          '${item.mapName} · ${TagDimension.getName(dimension)} · $deletedAtText',
        ),
      LanSyncEntityTombstoneType.area => (
          Icons.polyline_outlined,
          '区域：$tagName',
          '${item.mapName} / $areaLayerName · $deletedAtText',
        ),
      LanSyncEntityTombstoneType.favoriteFolder => (
          Icons.folder_delete_outlined,
          '收藏夹：$entityName',
          '${item.mapName} · $deletedAtText',
        ),
      LanSyncEntityTombstoneType.impactGroup => (
          Icons.scatter_plot_outlined,
          '爆点分组：$entityName',
          '${item.mapName} / $groupLayerName · $deletedAtText',
        ),
      _ => (
          Icons.delete_outline,
          item.entityKey,
          '${item.mapName} · $deletedAtText',
        ),
    };

    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        leading: Icon(icon, color: Colors.redAccent),
        title: Text(title),
        subtitle: Text(subtitle),
      ),
    );
  }
}

/// 底部确认导入操作栏
class ImportPreviewBottomActionBar extends StatelessWidget {
  final int grenadeCount;
  final int metadataCount;
  final int tombstoneCount;
  final bool allowEmptyConfirm;
  final bool isImporting;
  final VoidCallback onImport;

  const ImportPreviewBottomActionBar({
    super.key,
    required this.grenadeCount,
    required this.metadataCount,
    required this.tombstoneCount,
    this.allowEmptyConfirm = false,
    required this.isImporting,
    required this.onImport,
  });

  @override
  Widget build(BuildContext context) {
    final canImport = grenadeCount > 0 ||
        metadataCount > 0 ||
        tombstoneCount > 0 ||
        allowEmptyConfirm;
    final labelParts = <String>[
      if (grenadeCount > 0) '$grenadeCount 个道具',
      if (metadataCount > 0) '元数据 $metadataCount 项',
      if (tombstoneCount > 0) '删除 $tombstoneCount 条',
    ];
    final label = labelParts.isNotEmpty
        ? '确认导入 (${labelParts.join(' + ')})'
        : (allowEmptyConfirm ? '确认同步（数据已是最新）' : '确认导入');

    return ResponsiveBottomActionBar(
      maxHeightFraction: 0.28,
      child: SizedBox(
        width: double.infinity,
        child: ElevatedButton(
          onPressed: !canImport || isImporting ? null : onImport,
          style: ElevatedButton.styleFrom(
            backgroundColor: Colors.green,
            foregroundColor: Colors.white,
            padding: const EdgeInsets.symmetric(vertical: 16),
            disabledBackgroundColor: Colors.grey,
          ),
          child: isImporting
              ? const SizedBox(
                  width: 24,
                  height: 24,
                  child: CircularProgressIndicator(
                    color: Colors.white,
                    strokeWidth: 2,
                  ),
                )
              : Text(
                  label,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                  ),
                ),
        ),
      ),
    );
  }
}
