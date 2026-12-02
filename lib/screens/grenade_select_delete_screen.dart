import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:isar_community/isar.dart';

import '../main.dart' show globalWindowService, sendOverlayCommand;
import '../models.dart';
import '../providers.dart';
import '../services/data_service.dart';
import '../services/map_management_service.dart';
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
  bool _isOpeningPreview = false;
  int _loadGen = 0;

  bool get _isBusy => _isLoading || _isDeleting || _isOpeningPreview;
  bool get _isCurrentRoute => ModalRoute.of(context)?.isCurrent ?? true;
  bool get _isActiveRoute => ModalRoute.of(context)?.isActive ?? true;

  @override
  void initState() {
    super.initState();
    _loadMaps();
  }

  Future<void> _loadMaps() async {
    final isar = ref.read(isarProvider);
    if (!isar.isOpen) return;
    try {
      await MapManagementService.flushRegisteredPendingDeletes(isar);
      if (!mounted || !isar.isOpen) return;
      final maps = await isar.gameMaps.where().findAll();
      if (!mounted || !isar.isOpen) return;
      setState(() => _maps = maps);
    } on IsarError {
      if (isar.isOpen) rethrow;
    }
  }

  Future<void> _loadGrenades({bool clearSelection = false}) async {
    final targetMap = _selectedMap;
    final isar = ref.read(isarProvider);
    if (targetMap == null || !isar.isOpen) return;
    final gen = ++_loadGen;
    setState(() {
      if (clearSelection) {
        _grenades = [];
        _selectedIds.clear();
      }
      _isLoading = true;
    });

    try {
      if (!isar.isOpen) return;
      await targetMap.layers.load();
      if (!mounted || gen != _loadGen || !isar.isOpen) return;
      final grenades = <Grenade>[];
      for (final layer in targetMap.layers) {
        if (!isar.isOpen) return;
        await layer.grenades.load();
        if (!mounted || gen != _loadGen || !isar.isOpen) return;
        grenades.addAll(layer.grenades);
      }
      grenades.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));

      if (!mounted || gen != _loadGen || !isar.isOpen) return;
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
    } on IsarError {
      if (isar.isOpen) rethrow;
    } finally {
      if (mounted && gen == _loadGen && _isLoading) {
        setState(() => _isLoading = false);
      }
    }
  }

  void _toggleSelection(int id) {
    if (_isBusy || !_isCurrentRoute) return;
    setState(() {
      if (_selectedIds.contains(id)) {
        _selectedIds.remove(id);
      } else {
        _selectedIds.add(id);
      }
    });
  }

  void _selectAll() {
    if (_isBusy || !_isCurrentRoute) return;
    setState(() {
      if (_selectedIds.length == _grenades.length) {
        _selectedIds.clear();
      } else {
        _selectedIds.addAll(_grenades.map((g) => g.id));
      }
    });
  }

  Future<void> _deleteSelected() async {
    if (_isBusy || _selectedIds.isEmpty || !_isCurrentRoute) return;
    final initialIsar = ref.read(isarProvider);
    if (!initialIsar.isOpen) return;
    setState(() => _isDeleting = true);

    try {
      if (!mounted || !_isCurrentRoute) return;
      var isClosingConfirmDialog = false;
      void closeConfirmDialog(BuildContext ctx, bool result) {
        if (isClosingConfirmDialog || !ctx.mounted) return;
        final route = ModalRoute.of(ctx);
        if (route != null && (!route.isActive || !route.isCurrent)) return;
        isClosingConfirmDialog = true;
        Navigator.pop(ctx, result);
      }

      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          scrollable: true,
          title: const Text('确认删除'),
          content: Text('确定要删除选中的 ${_selectedIds.length} 个道具吗？\n\n此操作不可撤销！'),
          actions: [
            TextButton(
              onPressed: () => closeConfirmDialog(ctx, false),
              child: const Text('取消'),
            ),
            ElevatedButton(
              onPressed: () => closeConfirmDialog(ctx, true),
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.red,
                foregroundColor: Colors.white,
              ),
              child: const Text('删除'),
            ),
          ],
        ),
      );

      if (confirmed != true || !mounted || !_isCurrentRoute) return;

      final isar = ref.read(isarProvider);
      if (!isar.isOpen) return;
      final aliveTargets = <Grenade>[];
      for (final id in _selectedIds.toList(growable: false)) {
        if (!isar.isOpen) return;
        final fresh = isar.grenades.getSync(id);
        if (fresh != null) {
          aliveTargets.add(fresh);
        }
      }
      if (!mounted || !isar.isOpen || !_isCurrentRoute) return;
      if (aliveTargets.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('所选道具已不存在，已刷新列表'),
            backgroundColor: Colors.orange,
          ),
        );
        await _loadGrenades();
        return;
      }

      final progressNav = Navigator.of(context, rootNavigator: true);
      final progressRoute = DialogRoute<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => const PopScope(
          canPop: false,
          child: AlertDialog(
            scrollable: true,
            content: Row(
              children: [
                CircularProgressIndicator(),
                SizedBox(width: 16),
                Flexible(child: Text('正在删除...')),
              ],
            ),
          ),
        ),
      );
      unawaited(progressNav.push(progressRoute));

      final closeCompleter = Completer<void>();
      final windowService = globalWindowService;
      Future<void> waitBeforeCloseHook() => closeCompleter.future;
      windowService?.addBeforeCloseDatabaseHook(waitBeforeCloseHook);

      var deletedCount = 0;
      Object? deleteError;
      try {
        if (!isar.isOpen) return;
        final dataService = DataService(isar);
        deletedCount = await dataService.deleteGrenades(aliveTargets);
        sendOverlayCommand('reload_data');
      } catch (e) {
        deleteError = e;
      } finally {
        if (!closeCompleter.isCompleted) {
          closeCompleter.complete();
        }
        windowService?.removeBeforeCloseDatabaseHook(waitBeforeCloseHook);
        // 同步推入后按路由状态精确关闭进度框，防止快速删除或早抛错时锁死界面
        if (progressRoute.isActive && progressNav.mounted) {
          if (progressRoute.isCurrent) {
            progressNav.pop();
          } else {
            progressNav.removeRoute(progressRoute);
          }
        }
      }

      if (!mounted || !_isActiveRoute) return;
      if (deleteError != null) {
        if (!isar.isOpen && deleteError is IsarError) return;
        if (!isar.isOpen) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('删除失败: $deleteError'),
            backgroundColor: Colors.red,
          ),
        );
        return;
      }

      if (!isar.isOpen) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('已删除 $deletedCount 个道具'),
          backgroundColor: Colors.green,
        ),
      );
      await _loadGrenades();
    } finally {
      if (mounted) {
        setState(() => _isDeleting = false);
      } else {
        _isDeleting = false;
      }
    }
  }

  Future<void> _previewGrenade(Grenade grenade) async {
    if (_isBusy || !_isCurrentRoute) return;
    if (!ref.read(isarProvider).isOpen) return;
    setState(() => _isOpeningPreview = true);
    try {
      await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) =>
              GrenadeDetailScreen(grenadeId: grenade.id, isEditing: false),
        ),
      );
      if (mounted && _isCurrentRoute && ref.read(isarProvider).isOpen) {
        await _loadGrenades();
      }
    } finally {
      if (mounted) {
        setState(() => _isOpeningPreview = false);
      } else {
        _isOpeningPreview = false;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final allSelected =
        _grenades.isNotEmpty && _selectedIds.length == _grenades.length;
    final isBusy = _isBusy;

    return PopScope(
      canPop: !_isDeleting,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('选择删除道具'),
          actions: [
            if (!_isLoading && _grenades.isNotEmpty)
              TextButton.icon(
                onPressed: isBusy ? null : _selectAll,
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
      ),
    );
  }

  Widget _buildMapSelector(BuildContext context) {
    final isBusy = _isBusy;
    return Container(
      padding: const EdgeInsets.all(16),
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: DropdownButtonFormField<GameMap>(
        isExpanded: true,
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
        onChanged: isBusy
            ? null
            : (value) {
                if (_isBusy || !_isCurrentRoute) return;
                final changedMap = value?.id != _selectedMap?.id;
                setState(() => _selectedMap = value);
                _loadGrenades(clearSelection: changedMap);
              },
      ),
    );
  }

  Widget _buildDeleteBottomBar(BuildContext context) {
    final isBusy = _isBusy;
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
          onPressed: isBusy ? null : _deleteSelected,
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
    if (!ref.read(isarProvider).isOpen) {
      return const SizedBox.shrink();
    }
    if (_selectedMap == null) {
      return _buildEmptyState(Icons.map, '请先选择一个地图');
    }
    if (_isLoading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_grenades.isEmpty) {
      return _buildEmptyState(Icons.inbox, '该地图暂无道具');
    }

    final isBusy = _isBusy;
    return AbsorbPointer(
      absorbing: isBusy,
      child: ListView.builder(
        padding: const EdgeInsets.all(8),
        itemCount: _grenades.length,
        itemBuilder: (context, index) {
          final grenade = _grenades[index];
          return SelectableGrenadeListItem(
            grenade: grenade,
            selected: _selectedIds.contains(grenade.id),
            accentColor: Colors.red,
            onChanged: (_) => _toggleSelection(grenade.id),
            onTap: isBusy ? null : () => _toggleSelection(grenade.id),
            onPreview: () => _previewGrenade(grenade),
          );
        },
      ),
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
        Flexible(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 220),
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ),
      ],
    );
  }
}
