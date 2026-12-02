import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:isar_community/isar.dart';

import '../../models.dart';
import '../../providers.dart';
import '../../widgets/grenade_type_icon.dart';
import '../grenade_detail_screen.dart';

// 首页全局道具搜索委托
class GlobalSearchDelegate extends SearchDelegate {
  final WidgetRef ref;
  final Set<int> excludedMapIds;
  final ValueNotifier<int> _refreshTick = ValueNotifier<int>(0);
  bool _isDisposed = false;
  ModalRoute<dynamic>? _closingRoute;

  GlobalSearchDelegate(
    this.ref, {
    this.excludedMapIds = const <int>{},
  });

  bool _canActOnRoute(BuildContext context) {
    if (_isDisposed || !context.mounted) return false;
    final route = ModalRoute.of(context);
    // 按路由对象去重闭合锁，避免委托实例复用时误锁新开搜索路由
    if (route != null && identical(_closingRoute, route)) return false;
    return route != null ? (route.isActive && route.isCurrent) : true;
  }

  void _closeSearch(BuildContext context) {
    if (!_canActOnRoute(context)) return;
    _closingRoute = ModalRoute.of(context);
    close(context, null);
  }

  void _triggerRefresh(BuildContext context) {
    if (!_canActOnRoute(context)) return;
    _refreshTick.value++;
    showResults(context);
  }

  @override
  void dispose() {
    if (!_isDisposed) {
      _isDisposed = true;
      _closingRoute = null;
      _refreshTick.dispose();
    }
    super.dispose();
  }

  @override
  List<Widget>? buildActions(BuildContext context) => [
        IconButton(
          onPressed: () {
            if (!_canActOnRoute(context)) return;
            query = '';
          },
          icon: const Icon(Icons.clear),
        ),
      ];

  @override
  Widget? buildLeading(BuildContext context) => IconButton(
        onPressed: () => _closeSearch(context),
        icon: const Icon(Icons.arrow_back),
      );

  @override
  Widget buildResults(BuildContext context) => _buildList(context);

  @override
  Widget buildSuggestions(BuildContext context) => _buildList(context);

  Widget _buildList(BuildContext context) {
    if (query.isEmpty) return const SizedBox();

    // 监听刷新计数，确保已处于 results 视图时仍能同步重建列表
    return ValueListenableBuilder<int>(
      valueListenable: _refreshTick,
      builder: (context, _, __) {
        final isar = ref.read(isarProvider);
        if (!isar.isOpen) return const SizedBox.shrink();
        final entries = <({Grenade grenade, String subtitle})>[];
        try {
          final rawResults = isar.grenades
              .filter()
              .titleContains(query, caseSensitive: false)
              .findAllSync();
          final isMultiLayerByMapId = <int, bool>{};
          for (final grenade in rawResults) {
            if (!isar.isOpen) return const SizedBox.shrink();
            grenade.layer.loadSync();
            final layer = grenade.layer.value;
            layer?.map.loadSync();
            final map = layer?.map.value;
            if (map == null || excludedMapIds.contains(map.id)) {
              continue;
            }
            final isMultiLayer = isMultiLayerByMapId.putIfAbsent(map.id, () {
              map.layers.loadSync();
              return map.layers.length > 1;
            });
            final subtitle = isMultiLayer && layer != null
                ? '${map.name} · ${layer.name}'
                : map.name;
            entries.add((grenade: grenade, subtitle: subtitle));
          }
        } on IsarError {
          if (!isar.isOpen) return const SizedBox.shrink();
          rethrow;
        }

        return ListView.builder(
          itemCount: entries.length,
          itemBuilder: (ctx, index) {
            final entry = entries[index];
            final grenade = entry.grenade;
            return ListTile(
              leading: GrenadeTypeIcon(type: grenade.type),
              title: Text(grenade.title),
              subtitle: Text(
                entry.subtitle,
                style: const TextStyle(color: Colors.orange),
              ),
              onTap: () async {
                if (!_canActOnRoute(context) || !isar.isOpen) return;
                final latest = isar.grenades.getSync(grenade.id);
                if (latest == null) {
                  _triggerRefresh(context);
                  return;
                }
                latest.layer.loadSync();
                latest.layer.value?.map.loadSync();
                final latestMap = latest.layer.value?.map.value;
                if (latestMap == null ||
                    excludedMapIds.contains(latestMap.id)) {
                  _triggerRefresh(context);
                  return;
                }
                await Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => GrenadeDetailScreen(
                      grenadeId: grenade.id,
                      isEditing: false,
                    ),
                  ),
                );
                if (!context.mounted || !_canActOnRoute(context)) return;
                // 详情返回前若已关库，跳过列表刷新以避免触发同步查库
                if (!ref.read(isarProvider).isOpen) return;
                _triggerRefresh(context);
              },
            );
          },
        );
      },
    );
  }
}
