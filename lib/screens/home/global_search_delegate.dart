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

  GlobalSearchDelegate(
    this.ref, {
    this.excludedMapIds = const <int>{},
  });

  @override
  List<Widget>? buildActions(BuildContext context) =>
      [IconButton(onPressed: () => query = '', icon: const Icon(Icons.clear))];

  @override
  Widget? buildLeading(BuildContext context) => IconButton(
        onPressed: () => close(context, null),
        icon: const Icon(Icons.arrow_back),
      );

  @override
  Widget buildResults(BuildContext context) => _buildList(context);

  @override
  Widget buildSuggestions(BuildContext context) => _buildList(context);

  Widget _buildList(BuildContext context) {
    if (query.isEmpty) return const SizedBox();

    final isar = ref.read(isarProvider);
    final rawResults = isar.grenades
        .filter()
        .titleContains(query, caseSensitive: false)
        .findAllSync();
    final entries = <({Grenade grenade, String mapName})>[];
    for (final grenade in rawResults) {
      grenade.layer.loadSync();
      final layer = grenade.layer.value;
      layer?.map.loadSync();
      final map = layer?.map.value;
      if (map == null || excludedMapIds.contains(map.id)) {
        continue;
      }
      entries.add((grenade: grenade, mapName: map.name));
    }

    return ListView.builder(
      itemCount: entries.length,
      itemBuilder: (ctx, index) {
        final entry = entries[index];
        final grenade = entry.grenade;
        return ListTile(
          leading: GrenadeTypeIcon(type: grenade.type),
          title: Text(grenade.title),
          subtitle:
              Text(entry.mapName, style: const TextStyle(color: Colors.orange)),
          onTap: () async {
            final latest = isar.grenades.getSync(grenade.id);
            if (latest == null) {
              showResults(context);
              return;
            }
            latest.layer.loadSync();
            latest.layer.value?.map.loadSync();
            final latestMap = latest.layer.value?.map.value;
            if (latestMap == null || excludedMapIds.contains(latestMap.id)) {
              showResults(context);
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
            if (!context.mounted) return;
            showResults(context);
          },
        );
      },
    );
  }
}
