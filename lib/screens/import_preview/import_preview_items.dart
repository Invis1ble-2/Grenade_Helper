import 'package:flutter/material.dart';

import '../../models.dart';
import '../../models/tag.dart';
import '../../services/data/package_sync_helpers.dart';
import '../../services/data_service.dart';
import '../../services/lan_sync/lan_sync_local_store.dart';
import '../../widgets/grenade_type_icon.dart';

String _formatDeletedAt(int? millis) {
  if (millis == null) return '-';
  final fallback = DateTime.fromMillisecondsSinceEpoch(0);
  final deletedAt = readSafeDateTimeFromMs(millis, fallback: fallback);
  if (millis != 0 && deletedAt == fallback) return '-';
  return '${deletedAt.year}-${deletedAt.month.toString().padLeft(2, '0')}-${deletedAt.day.toString().padLeft(2, '0')} '
      '${deletedAt.hour.toString().padLeft(2, '0')}:${deletedAt.minute.toString().padLeft(2, '0')}';
}

/// 旧版道具包提示横幅
class LegacyPackageNoticeBanner extends StatelessWidget {
  final bool visible;

  const LegacyPackageNoticeBanner({
    super.key,
    required this.visible,
  });

  @override
  Widget build(BuildContext context) {
    if (!visible) {
      return const SizedBox.shrink();
    }
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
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

/// 道具类型筛选栏
class ImportPreviewTypeFilterBar extends StatelessWidget {
  final int? selectedType;
  final bool enabled;
  final ValueChanged<int?> onTypeChanged;

  const ImportPreviewTypeFilterBar({
    super.key,
    required this.selectedType,
    this.enabled = true,
    required this.onTypeChanged,
  });

  static const _types = [
    (null, '全部'),
    (GrenadeType.smoke, '烟雾'),
    (GrenadeType.flash, '闪光'),
    (GrenadeType.molotov, '燃烧'),
    (GrenadeType.he, '手雷'),
    (GrenadeType.wallbang, '穿点'),
  ];

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 16),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: _types.map((t) {
            final isSelected = selectedType == t.$1;
            return Padding(
              padding: const EdgeInsets.only(right: 8),
              child: FilterChip(
                label: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    GrenadeFilterIcon(
                      type: t.$1,
                      size: 16,
                      color: isSelected ? Colors.white : Colors.grey,
                    ),
                    const SizedBox(width: 4),
                    Text(t.$2),
                  ],
                ),
                selected: isSelected,
                onSelected: enabled ? (_) => onTypeChanged(t.$1) : null,
                selectedColor: Colors.orange,
                checkmarkColor: Colors.white,
              ),
            );
          }).toList(),
        ),
      ),
    );
  }
}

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
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
      ),
      child: Row(
        children: [
          Checkbox(
            value: isPartial ? null : allSelected,
            tristate: isPartial,
            onChanged: enabled ? (_) => onToggleSelectAll() : null,
            activeColor: Colors.orange,
          ),
          Expanded(
            child: Text(
              '全选 ($selectedInCurrent/$currentTotal)',
              style: const TextStyle(fontWeight: FontWeight.bold),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              '已选 $totalSelectedCount 个',
              style: TextStyle(color: Colors.grey[600], fontSize: 12),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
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
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        enabled: enabled,
        leading: Checkbox(
          value: isSelected,
          onChanged: enabled ? (val) => onChanged(val == true) : null,
          activeColor: Colors.orange,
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
            _ImportStatusBadge(status: grenade.status),
          ],
        ),
        subtitle: grenade.author != null
            ? Text(
                'by: ${grenade.author}',
                style: TextStyle(fontSize: 12, color: Colors.grey[600]),
              )
            : null,
        trailing: IconButton(
          icon: const Icon(Icons.visibility, color: Colors.blueAccent),
          tooltip: '预览道具',
          onPressed: enabled ? onPreview : null,
        ),
        dense: true,
        onTap: enabled ? () => onChanged(!isSelected) : null,
      ),
    );
  }
}

class _ImportStatusBadge extends StatelessWidget {
  final ImportStatus status;

  const _ImportStatusBadge({required this.status});

  @override
  Widget build(BuildContext context) {
    final (label, color) = switch (status) {
      ImportStatus.newItem => ('新增', Colors.green),
      ImportStatus.update => ('更新', Colors.orange),
      ImportStatus.skip => ('跳过', Colors.grey),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.2),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        label,
        style: TextStyle(fontSize: 10, color: color),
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

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.1),
            blurRadius: 4,
            offset: const Offset(0, -2),
          ),
        ],
      ),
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
