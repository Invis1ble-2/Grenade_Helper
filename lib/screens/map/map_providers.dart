import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:isar_community/isar.dart';

import '../../models.dart';
import '../../models/grenade_tag.dart';
import '../../models/map_area.dart';
import '../../models/tag.dart';
import '../../providers.dart';
import '../../utils/isar_lifecycle_guards.dart';

final isEditModeProvider = StateProvider.autoDispose<bool>((ref) => false);
final selectedLayerIndexProvider = StateProvider.autoDispose<int>((ref) => 0);
final selectedTagIdsProvider = StateProvider.autoDispose<Set<int>>((ref) => {});

final grenadeTagRevisionProvider = StreamProvider.autoDispose<int>((ref) {
  final isar = ref.watch(isarProvider);
  final controller = StreamController<int>();
  var revision = 0;
  controller.add(revision);
  if (!isar.isOpen) {
    ref.onDispose(() {
      if (!controller.isClosed) {
        controller.close();
      }
    });
    return controller.stream;
  }
  bool isAlive() => isar.isOpen && !controller.isClosed;
  void emitRevision() => controller.add(++revision);
  final linkSub = watchLazyInRootZone(
    () => isar.grenadeTags.watchLazy(),
    emitRevision,
    isAlive: isAlive,
    onError: controller.addError,
  );
  final tagSub = watchLazyInRootZone(
    () => isar.tags.watchLazy(),
    emitRevision,
    isAlive: isAlive,
    onError: controller.addError,
  );
  final areaSub = watchLazyInRootZone(
    () => isar.mapAreas.watchLazy(),
    emitRevision,
    isAlive: isAlive,
    onError: controller.addError,
  );
  ref.onDispose(() {
    cancelSubscriptionsInRootZone([linkSub, tagSub, areaSub]);
    if (!controller.isClosed) {
      controller.close();
    }
  });
  return controller.stream;
});

// 统计指定地图上道具已绑定的标签 ID 集合
Future<Set<int>> loadBoundTagIdsOnMap(Isar isar, int mapId) => runIsarGuarded(
      isar,
      () async {
        final layers = await isar.mapLayers
            .filter()
            .map((q) => q.idEqualTo(mapId))
            .findAll();
        if (!isar.isOpen || layers.isEmpty) return const <int>{};
        final grenadeIds = <int>[];
        for (final layer in layers) {
          if (!isar.isOpen) return const <int>{};
          final ids = await isar.grenades
              .filter()
              .layer((q) => q.idEqualTo(layer.id))
              .idProperty()
              .findAll();
          grenadeIds.addAll(ids);
        }
        if (grenadeIds.isEmpty || !isar.isOpen) return const <int>{};
        final boundTagIds = <int>{};
        const chunkSize = 200;
        for (var i = 0; i < grenadeIds.length; i += chunkSize) {
          if (!isar.isOpen) return boundTagIds;
          final end = i + chunkSize > grenadeIds.length
              ? grenadeIds.length
              : i + chunkSize;
          final chunk = grenadeIds.sublist(i, end);
          final tagIds = await isar.grenadeTags
              .filter()
              .anyOf(chunk, (q, int gid) => q.grenadeIdEqualTo(gid))
              .tagIdProperty()
              .findAll();
          boundTagIds.addAll(tagIds);
        }
        return boundTagIds;
      },
      onClosed: () => const <int>{},
    );

// 过滤仍有效存在的标签 ID（可选校验 mapId 归属）
Future<Set<int>> loadValidTagIds(
  Isar isar,
  Iterable<int> tagIds, {
  int? mapId,
}) {
  final ids = tagIds.toList();
  if (ids.isEmpty) return Future.value(const <int>{});
  return runIsarGuarded(
    isar,
    () async {
      final tags = await isar.tags.getAll(ids);
      final validIds = <int>{};
      final boundTagIdsByMap = <int, Set<int>>{};
      for (final tag in tags) {
        if (tag == null) continue;
        if (mapId != null && tag.mapId != mapId) continue;
        if (tag.dimension == TagDimension.area) {
          if (!isar.isOpen) return validIds;
          final hasArea =
              await isar.mapAreas.filter().tagIdEqualTo(tag.id).findFirst() !=
                  null;
          if (!hasArea) {
            final boundTagIds = boundTagIdsByMap[tag.mapId] ??=
                await loadBoundTagIdsOnMap(isar, tag.mapId);
            if (!boundTagIds.contains(tag.id)) continue;
          }
        }
        validIds.add(tag.id);
      }
      return validIds;
    },
    onClosed: () => const <int>{},
  );
}

// 选中标签（含区域标签）匹配到的道具 ID，未选标签时为 null
final tagMatchedGrenadeIdsProvider =
    FutureProvider.autoDispose<Set<int>?>((ref) async {
  final isar = ref.watch(isarProvider);
  final selectedTagIds = ref.watch(selectedTagIdsProvider);
  if (selectedTagIds.isEmpty) return null;
  ref.watch(grenadeTagRevisionProvider);
  return runIsarGuarded<Set<int>?>(
    isar,
    () async {
      final aliveTagIds = await loadValidTagIds(isar, selectedTagIds);
      if (aliveTagIds.isEmpty || !isar.isOpen) return null;
      final grenadeIds = await isar.grenadeTags
          .filter()
          .anyOf(aliveTagIds.toList(), (q, int tagId) => q.tagIdEqualTo(tagId))
          .grenadeIdProperty()
          .findAll();
      return grenadeIds.toSet();
    },
    onClosed: () => null,
  );
});

bool passesGrenadeFilter(
  Grenade g,
  Set<int> selectedTypes,
  int teamFilter,
  bool onlyFav,
  Set<int>? tagMatchedIds,
) {
  if (!selectedTypes.contains(g.type)) return false;
  if (teamFilter == TeamType.onlyAll && g.team != TeamType.all) return false;
  if (teamFilter == TeamType.ct && g.team != TeamType.ct) return false;
  if (teamFilter == TeamType.t && g.team != TeamType.t) return false;
  if (onlyFav && !g.isFavorite) return false;
  if (tagMatchedIds != null && !tagMatchedIds.contains(g.id)) return false;
  return true;
}

final mapFilteredGrenadesProvider =
    StreamProvider.autoDispose.family<List<Grenade>, int>((ref, layerId) {
  final isar = ref.watch(isarProvider);
  if (!isar.isOpen) {
    return Stream<List<Grenade>>.value(const <Grenade>[]);
  }
  final teamFilter = ref.watch(teamFilterProvider);
  final onlyFav = ref.watch(onlyFavoritesProvider);
  final selectedTypes = ref.watch(typeFilterProvider);
  final tagMatchedIdsFuture = ref.watch(tagMatchedGrenadeIdsProvider.future);

  final controller = StreamController<List<Grenade>>();
  final callerZone = Zone.current;
  late final StreamSubscription<List<Grenade>> sub;
  Zone.root.run(() {
    sub = isar.grenades
        .filter()
        .layer((q) => q.idEqualTo(layerId))
        .watch(fireImmediately: true)
        .listen(
      (allGrenades) {
        callerZone.run(() {
          if (!controller.isClosed && isar.isOpen) {
            controller.add(allGrenades);
          }
        });
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!isar.isOpen) return;
        callerZone.run(() {
          if (!isar.isOpen || controller.isClosed) return;
          controller.addError(error, stackTrace);
        });
      },
    );
  });
  ref.onDispose(() {
    cancelSubscriptionsInRootZone([sub]);
    if (!controller.isClosed) {
      controller.close();
    }
  });

  return controller.stream.asyncMap(
    (allGrenades) => runIsarGuarded(
      isar,
      () async {
        final tagMatchedIds = await tagMatchedIdsFuture;
        if (!isar.isOpen) return const <Grenade>[];
        return allGrenades
            .where((g) => passesGrenadeFilter(
                g, selectedTypes, teamFilter, onlyFav, tagMatchedIds))
            .toList();
      },
      onClosed: () => const <Grenade>[],
    ),
  );
});
