import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:isar_community/isar.dart';

import '../../models.dart';
import '../../providers.dart';
import '../../utils/dialog_route_guards.dart';
import '../../utils/isar_lifecycle_guards.dart';
import '../../widgets/grenade_selection_bars.dart';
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
  final RouteContextLock _previewLock = RouteContextLock();
  final DialogCloseGuard _closeGuard = DialogCloseGuard();

  @override
  void initState() {
    super.initState();
    _grenades = List<Grenade>.from(widget.grenades);
    final validIds = _grenades.map((e) => e.id).toSet();
    _selectedIds = widget.initialSelectedIds.where(validIds.contains).toSet();
  }

  List<Grenade> get _visibleGrenades {
    final isar = ref.read(isarProvider);
    if (!isar.isOpen) return const [];
    return _grenades.where((grenade) {
      if (_filterType != null && grenade.type != _filterType) {
        return false;
      }
      if (_filterMapName == null) return true;
      final mapName =
          loadGrenadeLayerAndMapSync(grenade, isar).map?.name.trim() ?? '';
      return mapName == _filterMapName;
    }).toList(growable: false);
  }

  List<_LanSyncMapFilterOption> get _availableMaps {
    final isar = ref.read(isarProvider);
    if (!isar.isOpen) return const [];
    final optionsByName = <String, _LanSyncMapFilterOption>{};
    for (final grenade in _grenades) {
      final map = loadGrenadeLayerAndMapSync(grenade, isar).map;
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

  Future<void> _previewGrenade(Grenade grenade) {
    return _previewLock.run(
      context,
      () async {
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
        final Grenade? refreshed;
        try {
          refreshed = await reloadLiveGrenadeWithMap(
            isar,
            grenade.id,
            canContinue: () => mounted,
          );
        } on IsarError catch (e) {
          if (!isClosedIsarError(e, isar)) rethrow;
          return;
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
      },
      extraCanOpen: () =>
          !_closeGuard.isClosing && ref.read(isarProvider).isOpen,
    );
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
    if (_previewLock.isBusy) return;
    _closeGuard.pop(context, _selectedIds.toList());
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
    final allVisibleSelected = visibleGrenades.isNotEmpty &&
        selectedInVisible == visibleGrenades.length;

    return Scaffold(
      appBar: AppBar(
        title: const Text('选择道具'),
        actions: [
          if (_grenades.isNotEmpty)
            GrenadeSelectAllAppBarAction(
              allSelected: allVisibleSelected,
              onPressed: _toggleSelectAllVisible,
              textIconSize: 18,
            ),
        ],
      ),
      body: CustomScrollView(
        slivers: [
          SliverToBoxAdapter(child: _buildMapDropdown()),
          SliverToBoxAdapter(child: _buildTypeFilter()),
          SliverToBoxAdapter(
            child: _buildSelectionBar(
              selectedInVisible,
              visibleGrenades.length,
            ),
          ),
          if (visibleGrenades.isEmpty)
            const SliverFillRemaining(
              hasScrollBody: false,
              child: Center(
                child: Text(
                  '当前筛选下没有道具',
                  style: TextStyle(color: Colors.grey),
                ),
              ),
            )
          else
            SliverPadding(
              padding: const EdgeInsets.all(8),
              sliver: SliverList.builder(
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
      bottomNavigationBar: ResponsiveBottomActionBar(
        maxHeightFraction: 0.24,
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
            child: MapDropdownLabel(
              leading: Icon(Icons.public, size: 20, color: Colors.orange),
              text: '全部地图',
              maxTextWidth: null,
            ),
          ),
          ...maps.map(
            (map) => DropdownMenuItem<String?>(
              value: map.name,
              child: MapDropdownLabel(
                iconPath: map.iconPath,
                text: map.name,
                maxTextWidth: null,
              ),
            ),
          ),
        ],
        onChanged: (value) => setState(() => _filterMapName = value),
      ),
    );
  }

  Widget _buildTypeFilter() => GrenadeTypeFilterBar(
        selectedType: _filterType,
        onTypeChanged: (type) => setState(() => _filterType = type),
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
        fullWidth: true,
      );

  Widget _buildSelectionBar(int selected, int total) => GrenadeSelectAllBar(
        value: selected == 0 ? false : (selected == total ? true : null),
        tristate: true,
        label: '当前筛选全选 ($selected/$total)',
        onToggle: _toggleSelectAllVisible,
        fullWidth: true,
        trailing: Text(
          '总计已选 ${_selectedIds.length} 个',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(color: Colors.grey[600], fontSize: 12),
        ),
      );
}

class _LanSyncMapFilterOption {
  final String name;
  final String iconPath;

  const _LanSyncMapFilterOption({required this.name, required this.iconPath});
}
