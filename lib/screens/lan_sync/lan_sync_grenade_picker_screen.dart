import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../models.dart';
import '../../providers.dart';
import '../../widgets/grenade_type_icon.dart';
import '../../widgets/map_icon.dart';
import '../../widgets/selectable_grenade_list_item.dart';
import '../grenade_detail_screen.dart';

/// 局域网发送按道具多选页面
class LanSyncGrenadePickerScreen extends ConsumerStatefulWidget {
  final List<Grenade> grenades;
  final Set<int> initialSelectedIds;

  const LanSyncGrenadePickerScreen({
    super.key,
    required this.grenades,
    required this.initialSelectedIds,
  });

  @override
  ConsumerState<LanSyncGrenadePickerScreen> createState() =>
      _LanSyncGrenadePickerScreenState();
}

class _LanSyncGrenadePickerScreenState
    extends ConsumerState<LanSyncGrenadePickerScreen> {
  late final List<Grenade> _grenades;
  late final Set<int> _selectedIds;
  int? _filterType;
  String? _filterMapName;
  bool _isNavigatingOrClosing = false;

  @override
  void initState() {
    super.initState();
    _grenades = List<Grenade>.from(widget.grenades);
    final validIds = _grenades.map((e) => e.id).toSet();
    _selectedIds = widget.initialSelectedIds.where(validIds.contains).toSet();
  }

  List<Grenade> get _visibleGrenades {
    if (!ref.read(isarProvider).isOpen) return const [];
    return _grenades.where((grenade) {
      if (_filterType != null && grenade.type != _filterType) {
        return false;
      }
      if (_filterMapName == null) return true;
      grenade.layer.loadSync();
      final layer = grenade.layer.value;
      layer?.map.loadSync();
      final mapName = layer?.map.value?.name.trim() ?? '';
      return mapName == _filterMapName;
    }).toList(growable: false);
  }

  List<_LanSyncMapFilterOption> get _availableMaps {
    if (!ref.read(isarProvider).isOpen) return const [];
    final optionsByName = <String, _LanSyncMapFilterOption>{};
    for (final grenade in _grenades) {
      grenade.layer.loadSync();
      final layer = grenade.layer.value;
      layer?.map.loadSync();
      final map = layer?.map.value;
      final mapName = map?.name.trim() ?? '';
      if (mapName.isEmpty || optionsByName.containsKey(mapName)) continue;
      optionsByName[mapName] = _LanSyncMapFilterOption(
        name: mapName,
        iconPath: map?.iconPath.trim() ?? '',
      );
    }

    final options = optionsByName.values.toList(growable: false);
    options.sort((a, b) => a.name.compareTo(b.name));
    return options;
  }

  Future<void> _previewGrenade(Grenade grenade) async {
    if (!mounted ||
        _isNavigatingOrClosing ||
        !(ModalRoute.of(context)?.isCurrent ?? true)) {
      return;
    }
    if (!ref.read(isarProvider).isOpen) return;
    try {
      _isNavigatingOrClosing = true;
      await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => GrenadeDetailScreen(
            grenadeId: grenade.id,
            isEditing: false,
          ),
        ),
      );
      if (!mounted) return;
      final isar = ref.read(isarProvider);
      if (!isar.isOpen) return;
      final refreshed = await isar.grenades.get(grenade.id);
      if (!mounted || !isar.isOpen) return;
      if (refreshed != null) {
        await refreshed.layer.load();
        if (!mounted || !isar.isOpen) return;
        await refreshed.layer.value?.map.load();
      }
      if (!mounted || !isar.isOpen) return;
      setState(() {
        final idx = _grenades.indexWhere((g) => g.id == grenade.id);
        if (idx != -1) {
          if (refreshed != null) {
            _grenades[idx] = refreshed;
          } else {
            _grenades.removeAt(idx);
          }
        }
        final liveIds = _grenades.map((g) => g.id).toSet();
        _selectedIds.removeWhere((id) => !liveIds.contains(id));
        if (_filterMapName != null &&
            !_availableMaps.any((m) => m.name == _filterMapName)) {
          _filterMapName = null;
        }
      });
    } finally {
      _isNavigatingOrClosing = false;
    }
  }

  void _toggleSelection(int id) {
    setState(() {
      if (_selectedIds.contains(id)) {
        _selectedIds.remove(id);
      } else {
        _selectedIds.add(id);
      }
    });
  }

  void _toggleSelectAllVisible() {
    final visibleIds = _visibleGrenades.map((e) => e.id).toSet();
    final allSelected =
        visibleIds.isNotEmpty && visibleIds.every(_selectedIds.contains);
    setState(() {
      if (allSelected) {
        _selectedIds.removeAll(visibleIds);
      } else {
        _selectedIds.addAll(visibleIds);
      }
    });
  }

  void _confirmSelection() {
    if (_isNavigatingOrClosing ||
        !(ModalRoute.of(context)?.isCurrent ?? true)) {
      return;
    }
    _isNavigatingOrClosing = true;
    Navigator.pop(context, _selectedIds.toList());
  }

  @override
  Widget build(BuildContext context) {
    if (!ref.read(isarProvider).isOpen) {
      return Scaffold(
        appBar: AppBar(title: const Text('选择道具')),
        body: const Center(
          child: Text(
            '当前筛选下没有道具',
            style: TextStyle(color: Colors.grey),
          ),
        ),
      );
    }
    final visibleGrenades = _visibleGrenades;
    final selectedInVisible =
        visibleGrenades.where((e) => _selectedIds.contains(e.id)).length;

    return Scaffold(
      appBar: AppBar(
        title: const Text('选择道具'),
        actions: [
          if (_grenades.isNotEmpty)
            TextButton.icon(
              onPressed: _toggleSelectAllVisible,
              icon: Icon(
                visibleGrenades.isNotEmpty &&
                        selectedInVisible == visibleGrenades.length
                    ? Icons.deselect
                    : Icons.select_all,
                size: 18,
              ),
              label: Text(
                visibleGrenades.isNotEmpty &&
                        selectedInVisible == visibleGrenades.length
                    ? '取消全选'
                    : '全选',
              ),
            ),
        ],
      ),
      body: Column(
        children: [
          _buildMapDropdown(),
          _buildTypeFilter(),
          _buildSelectionBar(selectedInVisible, visibleGrenades.length),
          Expanded(
            child: visibleGrenades.isEmpty
                ? const Center(
                    child: Text(
                      '当前筛选下没有道具',
                      style: TextStyle(color: Colors.grey),
                    ),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.all(8),
                    itemCount: visibleGrenades.length,
                    itemBuilder: (context, index) {
                      final grenade = visibleGrenades[index];
                      final isSelected = _selectedIds.contains(grenade.id);
                      return SelectableGrenadeListItem(
                        grenade: grenade,
                        selected: isSelected,
                        onChanged: (_) => _toggleSelection(grenade.id),
                        onTap: () => _toggleSelection(grenade.id),
                        onPreview: () => _previewGrenade(grenade),
                      );
                    },
                  ),
          ),
        ],
      ),
      bottomNavigationBar: Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surface,
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.08),
              blurRadius: 6,
              offset: const Offset(0, -2),
            ),
          ],
        ),
        child: SafeArea(
          child: FilledButton.icon(
            onPressed: _confirmSelection,
            icon: const Icon(Icons.check),
            label: Text('确认选择 (${_selectedIds.length})'),
          ),
        ),
      ),
    );
  }

  Widget _buildMapDropdown() {
    final maps = _availableMaps;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: DropdownButtonFormField<String?>(
        key: ValueKey(_filterMapName),
        initialValue: _filterMapName,
        isExpanded: true,
        decoration: const InputDecoration(
          labelText: '选择地图',
          border: OutlineInputBorder(),
          contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        ),
        items: [
          const DropdownMenuItem<String?>(
            value: null,
            child: _LanSyncMapDropdownLabel(
              icon: Icon(Icons.public, size: 20, color: Colors.orange),
              text: '全部地图',
            ),
          ),
          ...maps.map(
            (map) => DropdownMenuItem<String?>(
              value: map.name,
              child: _LanSyncMapDropdownLabel(
                icon: _LanSyncMapIcon(iconPath: map.iconPath, size: 20),
                text: map.name,
              ),
            ),
          ),
        ],
        onChanged: (value) => setState(() => _filterMapName = value),
      ),
    );
  }

  Widget _buildTypeFilter() {
    const types = [
      (null, '全部'),
      (GrenadeType.smoke, '烟雾'),
      (GrenadeType.flash, '闪光'),
      (GrenadeType.molotov, '燃烧'),
      (GrenadeType.he, '手雷'),
      (GrenadeType.wallbang, '穿点'),
    ];

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: types.map((item) {
            final isSelected = _filterType == item.$1;
            return Padding(
              padding: const EdgeInsets.only(right: 8),
              child: FilterChip(
                selected: isSelected,
                onSelected: (_) => setState(() => _filterType = item.$1),
                label: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    GrenadeFilterIcon(
                      type: item.$1,
                      size: 16,
                      color: isSelected ? Colors.white : Colors.grey,
                    ),
                    const SizedBox(width: 4),
                    Text(item.$2),
                  ],
                ),
                selectedColor: Colors.orange,
                checkmarkColor: Colors.white,
              ),
            );
          }).toList(),
        ),
      ),
    );
  }

  Widget _buildSelectionBar(int selected, int total) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: Row(
        children: [
          Checkbox(
            tristate: true,
            value: selected == 0 ? false : (selected == total ? true : null),
            onChanged: (_) => _toggleSelectAllVisible(),
            activeColor: Colors.orange,
          ),
          Expanded(
            child: Text(
              '当前筛选全选 ($selected/$total)',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              '总计已选 ${_selectedIds.length} 个',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: Colors.grey[600], fontSize: 12),
            ),
          ),
        ],
      ),
    );
  }
}

class _LanSyncMapFilterOption {
  final String name;
  final String iconPath;

  const _LanSyncMapFilterOption({required this.name, required this.iconPath});
}

class _LanSyncMapIcon extends StatelessWidget {
  final String iconPath;
  final double size;

  const _LanSyncMapIcon({required this.iconPath, this.size = 18});

  @override
  Widget build(BuildContext context) {
    return MapIcon(path: iconPath, size: size);
  }
}

class _LanSyncMapDropdownLabel extends StatelessWidget {
  final Widget icon;
  final String text;

  const _LanSyncMapDropdownLabel({required this.icon, required this.text});

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        icon,
        const SizedBox(width: 10),
        Flexible(
          child: Text(text, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
      ],
    );
  }
}
