import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:isar_community/isar.dart';

import '../main.dart' show sendOverlayCommand;
import '../models.dart';
import '../providers.dart';
import '../services/data_service.dart';
import '../widgets/map_icon.dart';
import '../widgets/selectable_grenade_list_item.dart';
import 'grenade_detail_screen.dart';

/// 道具批量选择删除页面。
class GrenadeSelectDeleteScreen extends ConsumerStatefulWidget {
  const GrenadeSelectDeleteScreen({super.key});

  @override
  ConsumerState<GrenadeSelectDeleteScreen> createState() =>
      _GrenadeSelectDeleteScreenState();
}

class _GrenadeSelectDeleteScreenState
    extends ConsumerState<GrenadeSelectDeleteScreen> {
  GameMap? _selectedMap;
  List<GameMap> _maps = [];
  List<Grenade> _grenades = [];
  final Set<int> _selectedIds = {};
  bool _isLoading = false;
  bool _isDeleting = false;
  int _loadGen = 0;

  @override
  void initState() {
    super.initState();
    _loadMaps();
  }

  Future<void> _loadMaps() async {
    final isar = ref.read(isarProvider);
    final maps = await isar.gameMaps.where().findAll();
    if (mounted) setState(() => _maps = maps);
  }

  Future<void> _loadGrenades({bool clearSelection = false}) async {
    final targetMap = _selectedMap;
    if (targetMap == null) return;
    final gen = ++_loadGen;
    setState(() {
      if (clearSelection) {
        _selectedIds.clear();
      }
      _isLoading = true;
    });

    await targetMap.layers.load();
    final grenades = <Grenade>[];
    for (final layer in targetMap.layers) {
      await layer.grenades.load();
      grenades.addAll(layer.grenades);
    }
    grenades.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));

    if (!mounted || gen != _loadGen) return;
    final validIds = grenades.map((g) => g.id).toSet();
    setState(() {
      _grenades = grenades;
      if (clearSelection) {
        _selectedIds.clear();
      } else {
        _selectedIds.retainWhere(validIds.contains);
      }
      _isLoading = false;
    });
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

  void _selectAll() {
    setState(() {
      if (_selectedIds.length == _grenades.length) {
        _selectedIds.clear();
      } else {
        _selectedIds.addAll(_grenades.map((g) => g.id));
      }
    });
  }

  Future<void> _deleteSelected() async {
    if (_isDeleting || _selectedIds.isEmpty) return;
    _isDeleting = true;

    try {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('确认删除'),
          content: Text('确定要删除选中的 ${_selectedIds.length} 个道具吗？\n\n此操作不可撤销！'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            ElevatedButton(
              onPressed: () => Navigator.pop(ctx, true),
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.red,
                foregroundColor: Colors.white,
              ),
              child: const Text('删除'),
            ),
          ],
        ),
      );

      if (confirmed != true || !mounted) return;

      ModalRoute<dynamic>? progressRoute;
      NavigatorState? progressNav;
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialogCtx) {
          progressRoute ??= ModalRoute.of(dialogCtx);
          progressNav ??= Navigator.maybeOf(dialogCtx);
          return const PopScope(
            canPop: false,
            child: AlertDialog(
              content: Row(
                children: [
                  CircularProgressIndicator(),
                  SizedBox(width: 16),
                  Text('正在删除...'),
                ],
              ),
            ),
          );
        },
      );

      var deletedCount = 0;
      Object? deleteError;
      try {
        final isar = ref.read(isarProvider);
        final dataService = DataService(isar);
        final grenades = _grenades
            .where((grenade) => _selectedIds.contains(grenade.id))
            .toList(growable: false);
        deletedCount = await dataService.deleteGrenades(grenades);
        sendOverlayCommand('reload_data');
      } catch (e) {
        deleteError = e;
      } finally {
        // 按捕获到的自身路由精确关闭进度条，避免误关闭后续路由
        if (progressRoute != null &&
            progressRoute!.isActive &&
            progressNav != null &&
            progressNav!.mounted) {
          if (progressRoute!.isCurrent) {
            progressNav!.pop();
          } else {
            progressNav!.removeRoute(progressRoute!);
          }
        }
      }

      if (!mounted) return;
      if (deleteError != null) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('删除失败: $deleteError'),
            backgroundColor: Colors.red,
          ),
        );
        return;
      }

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('已删除 $deletedCount 个道具'),
          backgroundColor: Colors.green,
        ),
      );
      await _loadGrenades();
    } finally {
      _isDeleting = false;
    }
  }

  Future<void> _previewGrenade(Grenade grenade) async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) =>
            GrenadeDetailScreen(grenadeId: grenade.id, isEditing: false),
      ),
    );
    if (mounted) {
      await _loadGrenades();
    }
  }

  @override
  Widget build(BuildContext context) {
    final allSelected =
        _grenades.isNotEmpty && _selectedIds.length == _grenades.length;

    return Scaffold(
      appBar: AppBar(
        title: const Text('选择删除道具'),
        actions: [
          if (_grenades.isNotEmpty)
            TextButton.icon(
              onPressed: _selectAll,
              icon: Icon(
                allSelected ? Icons.deselect : Icons.select_all,
                size: 20,
              ),
              label: Text(allSelected ? '取消全选' : '全选'),
            ),
        ],
      ),
      body: Column(
        children: [
          _buildMapSelector(context),
          Expanded(child: _buildContent()),
        ],
      ),
      bottomNavigationBar:
          _selectedIds.isNotEmpty ? _buildDeleteBottomBar(context) : null,
    );
  }

  Widget _buildMapSelector(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(16),
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: DropdownButtonFormField<GameMap>(
        decoration: const InputDecoration(
          labelText: '选择地图',
          border: OutlineInputBorder(),
          contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        ),
        initialValue: _selectedMap,
        items: _maps.map((map) {
          return DropdownMenuItem(
            value: map,
            child: _DeleteMapDropdownLabel(
              iconPath: map.iconPath,
              text: map.name,
            ),
          );
        }).toList(),
        onChanged: (value) {
          final changedMap = value?.id != _selectedMap?.id;
          setState(() => _selectedMap = value);
          _loadGrenades(clearSelection: changedMap);
        },
      ),
    );
  }

  Widget _buildDeleteBottomBar(BuildContext context) {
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
      child: SafeArea(
        child: ElevatedButton.icon(
          onPressed: _deleteSelected,
          icon: const Icon(Icons.delete),
          label: Text('删除选中 (${_selectedIds.length})'),
          style: ElevatedButton.styleFrom(
            backgroundColor: Colors.red,
            foregroundColor: Colors.white,
            minimumSize: const Size(double.infinity, 48),
          ),
        ),
      ),
    );
  }

  Widget _buildContent() {
    if (_selectedMap == null) {
      return _buildEmptyState(Icons.map, '请先选择一个地图');
    }
    if (_isLoading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_grenades.isEmpty) {
      return _buildEmptyState(Icons.inbox, '该地图暂无道具');
    }

    return ListView.builder(
      padding: const EdgeInsets.all(8),
      itemCount: _grenades.length,
      itemBuilder: (context, index) {
        final grenade = _grenades[index];
        return SelectableGrenadeListItem(
          grenade: grenade,
          selected: _selectedIds.contains(grenade.id),
          accentColor: Colors.red,
          onChanged: (_) => _toggleSelection(grenade.id),
          onTap: () => _toggleSelection(grenade.id),
          onPreview: () => _previewGrenade(grenade),
        );
      },
    );
  }

  Widget _buildEmptyState(IconData icon, String message) {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(icon, size: 64, color: Colors.grey),
          const SizedBox(height: 16),
          Text(message, style: const TextStyle(color: Colors.grey)),
        ],
      ),
    );
  }
}

class _DeleteMapDropdownLabel extends StatelessWidget {
  final String iconPath;
  final String text;

  const _DeleteMapDropdownLabel({
    required this.iconPath,
    required this.text,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        MapIcon(path: iconPath, size: 20),
        const SizedBox(width: 10),
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 220),
          child: Text(
            text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }
}
