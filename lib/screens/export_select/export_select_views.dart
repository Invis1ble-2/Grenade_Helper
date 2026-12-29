import 'package:flutter/material.dart';

import '../../models.dart';
import '../../widgets/grenade_selection_bars.dart';
import '../../widgets/grenade_type_icon.dart';
import '../../widgets/map_icon.dart';

/// 通用全选控制栏
typedef ExportSelectAllBar = GrenadeSelectAllBar;

class _ExportMapSelectCard extends StatelessWidget {
  final GameMap map;
  final bool? checkboxValue;
  final bool tristate;
  final ValueChanged<bool?> onCheckboxChanged;
  final String subtitleText;
  final Widget? trailing;
  final VoidCallback onTap;

  const _ExportMapSelectCard({
    required this.map,
    required this.checkboxValue,
    this.tristate = false,
    required this.onCheckboxChanged,
    required this.subtitleText,
    this.trailing,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: ListTile(
        leading: Checkbox(
          value: checkboxValue,
          tristate: tristate,
          onChanged: onCheckboxChanged,
          activeColor: Colors.orange,
        ),
        title: Row(
          children: [
            MapIcon(path: map.iconPath, size: 32),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                map.name,
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
          ],
        ),
        subtitle: Padding(
          padding: const EdgeInsets.only(left: 44),
          child: Text(subtitleText),
        ),
        trailing: trailing,
        onTap: onTap,
      ),
    );
  }
}

/// 整图导出模式的地图选择视图
class ExportMapSelectView extends StatelessWidget {
  final List<GameMap> mapsWithGrenades;
  final Map<String, List<Grenade>> grenadesByMap;
  final Set<String> selectedMapNames;
  final VoidCallback onToggleSelectAll;
  final void Function(String mapName, bool selected) onToggleMap;
  final Widget bottomBar;

  const ExportMapSelectView({
    super.key,
    required this.mapsWithGrenades,
    required this.grenadesByMap,
    required this.selectedMapNames,
    required this.onToggleSelectAll,
    required this.onToggleMap,
    required this.bottomBar,
  });

  @override
  Widget build(BuildContext context) {
    final allSelected = mapsWithGrenades.isNotEmpty &&
        mapsWithGrenades.every((m) => selectedMapNames.contains(m.name));
    final selectedCount = selectedMapNames.length;
    final isPartial = selectedCount > 0 && !allSelected;

    return Scaffold(
      appBar: AppBar(title: const Text('选择要分享的地图')),
      body: Column(
        children: [
          ExportSelectAllBar(
            value: isPartial ? null : allSelected,
            tristate: isPartial,
            label: '全选 ($selectedCount/${mapsWithGrenades.length})',
            onToggle: onToggleSelectAll,
          ),
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.all(16),
              itemCount: mapsWithGrenades.length,
              itemBuilder: (context, index) {
                final map = mapsWithGrenades[index];
                final count = grenadesByMap[map.name]?.length ?? 0;
                final isSelected = selectedMapNames.contains(map.name);

                return _ExportMapSelectCard(
                  map: map,
                  checkboxValue: isSelected,
                  onCheckboxChanged: (val) =>
                      onToggleMap(map.name, val == true),
                  subtitleText: '$count 个道具',
                  onTap: () => onToggleMap(map.name, !isSelected),
                );
              },
            ),
          ),
          bottomBar,
        ],
      ),
    );
  }
}

/// 按道具导出模式下的地图目录视图
class ExportMapListForGrenadeView extends StatelessWidget {
  final List<GameMap> mapsWithGrenades;
  final Map<String, List<Grenade>> grenadesByMap;
  final Set<int> selectedGrenadeIds;
  final void Function(bool allSelected) onToggleAllMaps;
  final void Function(List<Grenade> mapGrenades, bool selectAll)
      onToggleMapGrenades;
  final ValueChanged<String> onOpenMap;
  final Widget bottomBar;

  const ExportMapListForGrenadeView({
    super.key,
    required this.mapsWithGrenades,
    required this.grenadesByMap,
    required this.selectedGrenadeIds,
    required this.onToggleAllMaps,
    required this.onToggleMapGrenades,
    required this.onOpenMap,
    required this.bottomBar,
  });

  @override
  Widget build(BuildContext context) {
    var totalGrenades = 0;
    for (final grenades in grenadesByMap.values) {
      totalGrenades += grenades.length;
    }
    final allSelected =
        totalGrenades > 0 && selectedGrenadeIds.length == totalGrenades;
    final isPartial = selectedGrenadeIds.isNotEmpty && !allSelected;

    return Scaffold(
      appBar: AppBar(title: const Text('选择地图')),
      body: Column(
        children: [
          ExportSelectAllBar(
            value: isPartial ? null : allSelected,
            tristate: isPartial,
            label: '全选所有地图 (${selectedGrenadeIds.length}/$totalGrenades)',
            onToggle: () => onToggleAllMaps(allSelected),
          ),
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.all(16),
              itemCount: mapsWithGrenades.length,
              itemBuilder: (context, index) {
                final map = mapsWithGrenades[index];
                final grenades = grenadesByMap[map.name] ?? const <Grenade>[];
                final selectedInMap = grenades
                    .where((g) => selectedGrenadeIds.contains(g.id))
                    .length;
                final allInMapSelected =
                    grenades.isNotEmpty && selectedInMap == grenades.length;
                final isMapPartial = selectedInMap > 0 && !allInMapSelected;

                return _ExportMapSelectCard(
                  map: map,
                  checkboxValue: isMapPartial ? null : allInMapSelected,
                  tristate: isMapPartial,
                  onCheckboxChanged: (_) =>
                      onToggleMapGrenades(grenades, !allInMapSelected),
                  subtitleText: '已选 $selectedInMap / ${grenades.length} 个道具',
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => onOpenMap(map.name),
                );
              },
            ),
          ),
        ],
      ),
      bottomNavigationBar: bottomBar,
    );
  }
}

/// 待导出道具列表项
class ExportGrenadeTile extends StatelessWidget {
  final Grenade grenade;
  final bool isSelected;
  final ValueChanged<bool> onChanged;
  final VoidCallback onPreview;

  const ExportGrenadeTile({
    super.key,
    required this.grenade,
    required this.isSelected,
    required this.onChanged,
    required this.onPreview,
  });

  @override
  Widget build(BuildContext context) {
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        leading: Checkbox(
          value: isSelected,
          onChanged: (val) => onChanged(val == true),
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
          onPressed: onPreview,
        ),
        dense: true,
        onTap: () => onChanged(!isSelected),
      ),
    );
  }
}
