import 'dart:io';

import 'package:isar_community/isar.dart';

import '../../models.dart';
import '../../screens/lan_sync/lan_sync_shared.dart';
import '../../utils/isar_lifecycle_guards.dart';
import '../data/package_sync_helpers.dart';
import '../data_service.dart';
import '../favorite_folder_service.dart';
import 'lan_sync_local_store.dart';
import 'lan_sync_transfer_client.dart';

typedef IncrementalSyncPayload = ({
  List<Map<String, dynamic>> grenadePayloads,
  List<Map<String, dynamic>> tagPayloads,
  List<Map<String, dynamic>> areaPayloads,
  List<Map<String, dynamic>> mapPayloads,
  List<Map<String, dynamic>> favoriteFolderPayloads,
  List<Map<String, dynamic>> impactGroupPayloads,
  Set<String> filesToZip,
  Map<String, String> archiveNameBySourcePath,
  List<PackageGrenadeTombstoneData> grenadeTombstones,
  List<PackageEntityTombstoneData> entityTombstones,
});

extension IncrementalSyncPayloadExt on IncrementalSyncPayload {
  bool get isEmpty =>
      grenadePayloads.isEmpty &&
      tagPayloads.isEmpty &&
      areaPayloads.isEmpty &&
      mapPayloads.isEmpty &&
      favoriteFolderPayloads.isEmpty &&
      impactGroupPayloads.isEmpty &&
      grenadeTombstones.isEmpty &&
      entityTombstones.isEmpty;
}

typedef _MapLayerMetaSnapshot = ({
  String name,
  int sortOrder,
  String assetDigest,
});

String? _readSafeTrimmedString(Object? raw) {
  if (raw == null) return '';
  if (raw is String) return raw.trim();
  return null;
}

int? _readSafeLayerSortOrder(Object? raw) {
  if (raw == null) return 0;
  if (raw is int) return raw;
  if (raw is num && raw.isFinite) return raw.toInt();
  return null;
}

Map<String, dynamic>? _toSafeStringKeyMap(Object? raw) {
  if (raw is! Map) return null;
  final result = <String, dynamic>{};
  for (final entry in raw.entries) {
    final key = entry.key;
    if (key is! String) return null;
    result[key] = entry.value;
  }
  return result;
}

_MapLayerMetaSnapshot? _parseMapLayerMeta(Object? raw) {
  final layerMap = _toSafeStringKeyMap(raw);
  if (layerMap == null) return null;
  final rawName = layerMap['name'];
  if (rawName is! String) return null;
  final name = rawName.trim();
  if (name.isEmpty) return null;
  final sortOrder = _readSafeLayerSortOrder(layerMap['sortOrder']);
  final assetDigest = _readSafeTrimmedString(layerMap['assetDigest']);
  if (sortOrder == null || assetDigest == null) return null;
  return (name: name, sortOrder: sortOrder, assetDigest: assetDigest);
}

bool shouldSendIncrementalItem(
  LanSyncManifestItem local,
  LanSyncRemoteManifestItem? remote,
) {
  if (remote == null) return true;
  if (local.digest == remote.digest) return false;
  return local.updatedAtMs >= remote.updatedAtMs;
}

bool shouldSendIncrementalMap(
  LanSyncManifestItem local,
  LanSyncRemoteManifestItem? remote,
) {
  if (remote == null) return true;
  if (local.digest == remote.digest) return false;
  final localMeta = local.meta;
  final remoteMeta = remote.meta;
  if (localMeta == null || remoteMeta == null) {
    return shouldSendIncrementalItem(local, remote);
  }
  final localBg = _readSafeTrimmedString(localMeta['backgroundDigest']);
  final remoteBg = _readSafeTrimmedString(remoteMeta['backgroundDigest']);
  if (localBg == null || remoteBg == null || localBg != remoteBg) {
    return true;
  }
  final localIcon = _readSafeTrimmedString(localMeta['iconDigest']);
  final remoteIcon = _readSafeTrimmedString(remoteMeta['iconDigest']);
  if (localIcon == null || remoteIcon == null || localIcon != remoteIcon) {
    return true;
  }

  final rawRemoteLayers = remoteMeta['layers'];
  if (rawRemoteLayers is! List) return true;
  final remoteLayerByName = <String, _MapLayerMetaSnapshot>{};
  final remoteLayerByLowerName = <String, _MapLayerMetaSnapshot>{};
  for (final raw in rawRemoteLayers) {
    final layer = _parseMapLayerMeta(raw);
    if (layer == null) return true;
    remoteLayerByName[layer.name] = layer;
    remoteLayerByLowerName[layer.name.toLowerCase()] = layer;
  }

  final rawLocalLayers = localMeta['layers'];
  if (rawLocalLayers == null) return false;
  if (rawLocalLayers is! List) return true;
  for (final raw in rawLocalLayers) {
    final localLayer = _parseMapLayerMeta(raw);
    if (localLayer == null) return true;
    final remoteLayer = remoteLayerByName[localLayer.name] ??
        remoteLayerByLowerName[localLayer.name.toLowerCase()];
    if (remoteLayer == null) return true;
    if (localLayer.sortOrder != remoteLayer.sortOrder) return true;
    if (localLayer.assetDigest != remoteLayer.assetDigest) return true;
  }
  return false;
}

// 解析为可直连的 IPv4 地址
Future<String> resolveConnectableHost(String host) async {
  final trimmedHost = host.trim();
  if (trimmedHost.isEmpty) {
    throw const SocketException('目标地址为空');
  }
  if (trimmedHost.contains('%')) {
    throw SocketException('暂不支持带作用域的 IPv6 地址：$trimmedHost');
  }
  final parsed = InternetAddress.tryParse(trimmedHost);
  if (parsed != null) {
    if (parsed.type == InternetAddressType.IPv4) {
      return parsed.address;
    }
    throw SocketException('暂不支持 IPv6 地址，请使用 IPv4 地址：$trimmedHost');
  }

  try {
    final resolved = await InternetAddress.lookup(
      trimmedHost,
      type: InternetAddressType.IPv4,
    );
    for (final address in resolved) {
      if (address.type == InternetAddressType.IPv4) {
        return address.address;
      }
    }
  } catch (_) {}

  throw SocketException('无法解析为 IPv4 设备地址：$trimmedHost');
}

Set<String> resolveLanScopeMapKeysFor({
  required Isar isar,
  required LanSendScope sendScope,
  required GameMap? selectedMap,
  required List<Grenade> selectedGrenades,
}) {
  if (!isar.isOpen) return <String>{};
  switch (sendScope) {
    case LanSendScope.all:
      return isar.gameMaps
          .where()
          .findAllSync()
          .map((e) => e.name.trim())
          .where((e) => e.isNotEmpty)
          .toSet();
    case LanSendScope.map:
      final name = selectedMap?.name.trim() ?? '';
      return name.isEmpty ? <String>{} : {name};
    case LanSendScope.grenades:
      final mapKeys = <String>{};
      for (final grenade in selectedGrenades) {
        final mapName =
            loadGrenadeLayerAndMapSync(grenade, isar).map?.name.trim() ?? '';
        if (mapName.isNotEmpty) {
          mapKeys.add(mapName);
        }
      }
      return mapKeys;
  }
}

String _stripMapPrefix(String key, String normMap) {
  final trimmed = key.trim();
  if (normMap.isEmpty) return trimmed;
  final prefix = '$normMap|';
  if (trimmed.toLowerCase().startsWith(prefix)) {
    return trimmed.substring(prefix.length).trim();
  }
  return trimmed;
}

String _extractLocalTagRawKey(
  String manifestKey,
  String normMap,
  Map<String, dynamic> rawData,
) {
  final fromPayload = (rawData['tagUuid'] as String? ?? '').trim();
  if (fromPayload.isNotEmpty) return fromPayload;
  return _stripMapPrefix(manifestKey, normMap);
}

String _extractLocalAreaRawKey(
  String manifestKey,
  String normMap,
  Map<String, dynamic> rawData,
) {
  final tagUuid = (rawData['tagUuid'] as String? ?? '').trim();
  final layerName = (rawData['layerName'] as String? ?? '').trim();
  if (tagUuid.isNotEmpty && layerName.isNotEmpty) {
    return buildAreaTombstoneKey(tagUuid: tagUuid, layerName: layerName);
  }
  return _extractRemoteAreaRawKey(manifestKey, normMap);
}

String _extractRemoteAreaRawKey(String manifestKey, String normMap) {
  final candidate = _stripMapPrefix(manifestKey, normMap);
  return candidate.contains('|') ? candidate : manifestKey.trim();
}

// 对比远端清单并组装增量同步所需实体载荷、媒体与墓碑列表
Future<IncrementalSyncPayload> prepareLanIncrementalSyncPayload({
  required DataService dataService,
  required LanSyncLocalStore localStore,
  required LanSendScope sendScope,
  required String host,
  required int port,
  required Set<String> scopeMapKeys,
  required List<String> scopeMapList,
  required String senderNodeId,
  required String peerNodeId,
}) async {
  final manifestResp = await LanSyncTransferClient.fetchRemoteManifest(
    host: host,
    port: port,
    scopeType: switch (sendScope) {
      LanSendScope.map => 'map',
      LanSendScope.grenades => 'grenades',
      LanSendScope.all => 'all',
    },
    scopeMapKeys: scopeMapList,
    senderNodeId: senderNodeId,
    receiverNodeId: peerNodeId.contains(':') ? '' : peerNodeId,
    manifestSchemaVersion: 1,
  );
  if (!manifestResp.ok || manifestResp.manifestSchemaVersion != 1) {
    throw StateError(
      '对方版本不支持新的增量协议，请改用全量同步（HTTP ${manifestResp.statusCode}）',
    );
  }

  final localManifest = await dataService.buildLanSyncManifest(
    mapKeys: scopeMapKeys,
  );

  final grenadePayloads = <Map<String, dynamic>>[];
  final tagPayloads = <Map<String, dynamic>>[];
  final areaPayloads = <Map<String, dynamic>>[];
  final mapPayloads = <Map<String, dynamic>>[];
  final favoriteFolderPayloads = <Map<String, dynamic>>[];
  final impactGroupPayloads = <Map<String, dynamic>>[];
  final filesToZip = <String>{};
  final archiveNameBySourcePath = <String, String>{};

  // 使用 (normalizedMapName, rawEntityKey) 消解跨图条件键差异
  Map<String, ({String normMap, String rawKey, T item})> indexByCompareKey<T>(
    Map<String, T> source,
    String Function(T item) mapNameOf,
    String Function(String key, String normMap, T item) rawKeyOf,
  ) {
    final result = <String, ({String normMap, String rawKey, T item})>{};
    for (final entry in source.entries) {
      final normMap = normalizeMapNameKey(mapNameOf(entry.value));
      final rawKey = rawKeyOf(entry.key, normMap, entry.value).toLowerCase();
      if (rawKey.isEmpty) continue;
      final compareKey = normMap.isEmpty ? rawKey : '$normMap|$rawKey';
      result[compareKey] = (
        normMap: normMap,
        rawKey: rawKey,
        item: entry.value,
      );
    }
    return result;
  }

  final localTagsByCompareKey = indexByCompareKey(
    localManifest.tags,
    (item) => item.mapName,
    (key, normMap, item) => _extractLocalTagRawKey(key, normMap, item.rawData),
  );
  final remoteTagsByCompareKey = indexByCompareKey(
    manifestResp.tags,
    (item) => item.mapName,
    (key, normMap, _) => _stripMapPrefix(key, normMap),
  );
  final localAreasByCompareKey = indexByCompareKey(
    localManifest.areas,
    (item) => item.mapName,
    (key, normMap, item) => _extractLocalAreaRawKey(key, normMap, item.rawData),
  );
  final remoteAreasByCompareKey = indexByCompareKey(
    manifestResp.areas,
    (item) => item.mapName,
    (key, normMap, _) => _extractRemoteAreaRawKey(key, normMap),
  );

  final remoteMapsByNormName = <String, LanSyncRemoteManifestItem>{
    for (final entry in manifestResp.maps.entries)
      normalizeMapNameKey(entry.key): entry.value,
  };

  void collectIncrementalPayloads<TLocal>(
    Map<String, TLocal> localMap,
    LanSyncManifestItem Function(TLocal local) localItemOf,
    LanSyncRemoteManifestItem? Function(String key) remoteItemOf,
    List<Map<String, dynamic>> outPayloads,
    Set<String> outSentKeys,
  ) {
    for (final entry in localMap.entries) {
      final localItem = localItemOf(entry.value);
      if (shouldSendIncrementalItem(localItem, remoteItemOf(entry.key))) {
        outPayloads.add(Map<String, dynamic>.from(localItem.rawData));
        outSentKeys.add(entry.key);
      }
    }
  }

  for (final entry in localManifest.grenades.entries) {
    if (!shouldSendIncrementalItem(
      entry.value,
      manifestResp.grenades[entry.key],
    )) {
      continue;
    }
    grenadePayloads.add(Map<String, dynamic>.from(entry.value.rawData));
    filesToZip.addAll(entry.value.filesToZip);
    archiveNameBySourcePath.addAll(entry.value.archiveNameBySourcePath);
  }
  final sentTagCompareKeys = <String>{};
  collectIncrementalPayloads(
    localTagsByCompareKey,
    (v) => v.item,
    (key) => remoteTagsByCompareKey[key]?.item,
    tagPayloads,
    sentTagCompareKeys,
  );
  final sentAreaCompareKeys = <String>{};
  collectIncrementalPayloads(
    localAreasByCompareKey,
    (v) => v.item,
    (key) => remoteAreasByCompareKey[key]?.item,
    areaPayloads,
    sentAreaCompareKeys,
  );
  for (final entry in localManifest.maps.entries) {
    final remoteMap = manifestResp.maps[entry.key] ??
        remoteMapsByNormName[normalizeMapNameKey(entry.key)];
    if (!shouldSendIncrementalMap(entry.value, remoteMap)) {
      continue;
    }
    mapPayloads.add(Map<String, dynamic>.from(entry.value.rawData));
    filesToZip.addAll(entry.value.filesToZip);
    archiveNameBySourcePath.addAll(entry.value.archiveNameBySourcePath);
  }
  final sentFavoriteFolderKeys = <String>{};
  collectIncrementalPayloads(
    localManifest.favoriteFolders,
    (v) => v,
    (key) => manifestResp.favoriteFolders[key],
    favoriteFolderPayloads,
    sentFavoriteFolderKeys,
  );
  final sentImpactGroupKeys = <String>{};
  collectIncrementalPayloads(
    localManifest.impactGroups,
    (v) => v,
    (key) => manifestResp.impactGroups[key],
    impactGroupPayloads,
    sentImpactGroupKeys,
  );

  final remoteOnlyGrenadeIds = manifestResp.grenades.keys
      .where((key) => !localManifest.grenades.containsKey(key))
      .toSet();
  final grenadeTombstonesById = await localStore.loadGrenadeTombstones(
    uniqueIds: remoteOnlyGrenadeIds,
    mapKeys: scopeMapList,
  );
  final grenadeTombstones = remoteOnlyGrenadeIds
      .map((uniqueId) {
        final tombstone = grenadeTombstonesById[uniqueId];
        final remote = manifestResp.grenades[uniqueId];
        if (tombstone == null || remote == null) return null;
        if (tombstone.deletedAt <= remote.updatedAtMs) return null;
        return PackageGrenadeTombstoneData(
          uniqueId: tombstone.uniqueId,
          mapName: tombstone.mapName,
          deletedAt: tombstone.deletedAt,
        );
      })
      .whereType<PackageGrenadeTombstoneData>()
      .toList(growable: false);

  // 扫描远端存在的全部四类实体（含本地已重建同键项），以还原删后同键重建的因果顺序
  final remoteEntityTargets = <({
    String entityType,
    String normMap,
    String rawEntityKey,
    LanSyncRemoteManifestItem remote,
    LanSyncManifestItem? local,
  })>[
    for (final entry in remoteTagsByCompareKey.entries)
      (
        entityType: LanSyncEntityTombstoneType.tag,
        normMap: entry.value.normMap,
        rawEntityKey: entry.value.rawKey,
        remote: entry.value.item,
        local: localTagsByCompareKey[entry.key]?.item,
      ),
    for (final entry in remoteAreasByCompareKey.entries)
      (
        entityType: LanSyncEntityTombstoneType.area,
        normMap: entry.value.normMap,
        rawEntityKey: entry.value.rawKey,
        remote: entry.value.item,
        local: localAreasByCompareKey[entry.key]?.item,
      ),
    for (final entry in manifestResp.favoriteFolders.entries)
      (
        entityType: LanSyncEntityTombstoneType.favoriteFolder,
        normMap: normalizeMapNameKey(entry.value.mapName),
        rawEntityKey: entry.key.trim(),
        remote: entry.value,
        local: localManifest.favoriteFolders[entry.key],
      ),
    for (final entry in manifestResp.impactGroups.entries)
      (
        entityType: LanSyncEntityTombstoneType.impactGroup,
        normMap: normalizeMapNameKey(entry.value.mapName),
        rawEntityKey: entry.key.trim(),
        remote: entry.value,
        local: localManifest.impactGroups[entry.key],
      ),
  ];

  final entityTombstoneEntries = await localStore.loadEntityTombstones(
    mapKeys: scopeMapList,
  );
  final entityTombstonesByScopedComposite =
      <String, LanSyncEntityTombstoneEntry>{};
  final entityTombstonesByComposite =
      <String, List<LanSyncEntityTombstoneEntry>>{};
  for (final entry in entityTombstoneEntries.values) {
    final type = entry.entityType.trim();
    final rawKey = entry.entityKey.trim().toLowerCase();
    final normMap = normalizeMapNameKey(entry.mapName);
    entityTombstonesByScopedComposite['$type|$normMap|$rawKey'] = entry;
    entityTombstonesByComposite
        .putIfAbsent('$type|$rawKey', () => <LanSyncEntityTombstoneEntry>[])
        .add(entry);
  }

  final entityTombstones = <PackageEntityTombstoneData>[];
  final addedEntityTombstoneKeys = <String>{};

  void appendEntityTombstone(LanSyncEntityTombstoneEntry entry) {
    final normMap = normalizeMapNameKey(entry.mapName);
    final dedupeKey =
        '${entry.entityType.trim()}|$normMap|${entry.entityKey.trim().toLowerCase()}';
    if (!addedEntityTombstoneKeys.add(dedupeKey)) return;
    entityTombstones.add(PackageEntityTombstoneData(
      entityType: entry.entityType,
      entityKey: entry.entityKey,
      mapName: entry.mapName,
      deletedAt: entry.deletedAt,
      payload: entry.payload,
    ));
  }

  ({String nameKey, String renamedTo, bool isRename}) parseFavTombstoneMeta(
    Map<String, dynamic> payload,
  ) {
    final nameKey = normalizeFolderNameKey(readJsonString(payload['nameKey']));
    final renamedTo =
        normalizeFolderNameKey(readJsonString(payload['renamedToNameKey']));
    return (
      nameKey: nameKey,
      renamedTo: renamedTo,
      isRename: renamedTo.isNotEmpty && renamedTo != nameKey,
    );
  }

  String nextFavoriteTargetKey(LanSyncEntityTombstoneEntry entry) {
    final meta = parseFavTombstoneMeta(entry.payload);
    if (meta.renamedTo.isNotEmpty) {
      return meta.renamedTo;
    }
    final deleteStrategy =
        readTrimmedJsonString(entry.payload['deleteStrategy']);
    final defaultNameKey =
        normalizeFolderNameKey(FavoriteFolderService.defaultFolderName);
    if (deleteStrategy == FavoriteFolderDeleteStrategy.moveToDefault.name &&
        meta.nameKey.isNotEmpty &&
        meta.nameKey != defaultNameKey) {
      return defaultNameKey;
    }
    return '';
  }

  bool isFavoriteTombstoneChainValid(
    LanSyncEntityTombstoneEntry candidate,
    int minDeletedAt,
    Set<String> branchVisited, {
    required bool checkRemote,
  }) {
    if (candidate.deletedAt < minDeletedAt) return false;
    final normMap = normalizeMapNameKey(candidate.mapName);
    final meta = parseFavTombstoneMeta(candidate.payload);
    if (normMap.isEmpty || meta.nameKey.isEmpty) return false;
    final manifestKey = buildFavoriteFolderTombstoneKey(
      mapName: normMap,
      nameKey: meta.nameKey,
    );
    if (checkRemote) {
      final remoteCandidate = manifestResp.favoriteFolders[manifestKey];
      if (remoteCandidate != null &&
          candidate.deletedAt <= remoteCandidate.updatedAtMs) {
        return false;
      }
    }
    final localFolder = localManifest.favoriteFolders[manifestKey];
    if (localFolder != null && localFolder.updatedAtMs < candidate.deletedAt) {
      return false;
    }
    final nextTargetKey = nextFavoriteTargetKey(candidate);
    if (nextTargetKey.isEmpty) {
      return true;
    }
    if (nextTargetKey == meta.nameKey || !branchVisited.add(nextTargetKey)) {
      return false;
    }
    final targetManifestKey = buildFavoriteFolderTombstoneKey(
      mapName: normMap,
      nameKey: nextTargetKey,
    );
    if (checkRemote && meta.renamedTo.isNotEmpty) {
      final remoteTarget = manifestResp.favoriteFolders[targetManifestKey];
      if (remoteTarget != null &&
          candidate.deletedAt <= remoteTarget.updatedAtMs) {
        return false;
      }
    }
    final localTarget = localManifest.favoriteFolders[targetManifestKey];
    final next = entityTombstonesByScopedComposite[
        '${LanSyncEntityTombstoneType.favoriteFolder}|$normMap|$targetManifestKey'];
    // 本地已落地于最终存活夹时直接放行，避免误追更早旧墓碑
    if (localTarget != null &&
        localTarget.updatedAtMs >= candidate.deletedAt &&
        (next == null || localTarget.updatedAtMs > next.deletedAt)) {
      return true;
    }
    if (next != null && next.deletedAt >= candidate.deletedAt) {
      return isFavoriteTombstoneChainValid(
        next,
        candidate.deletedAt,
        branchVisited,
        checkRemote: checkRemote,
      );
    }
    if (meta.renamedTo.isEmpty) {
      return true;
    }
    return localTarget != null &&
        localTarget.updatedAtMs >= candidate.deletedAt;
  }

  for (final target in remoteEntityTargets) {
    LanSyncEntityTombstoneEntry? tombstone;
    final rawKeyNorm = target.rawEntityKey.trim().toLowerCase();
    if (target.normMap.isNotEmpty) {
      tombstone = entityTombstonesByScopedComposite[
          '${target.entityType}|${target.normMap}|$rawKeyNorm'];
    } else {
      final candidates =
          entityTombstonesByComposite['${target.entityType}|$rawKeyNorm'];
      if (candidates != null && candidates.length == 1) {
        tombstone = candidates.single;
      }
    }
    if (tombstone == null) continue;
    if (tombstone.deletedAt <= target.remote.updatedAtMs) continue;
    if (target.local != null &&
        target.local!.updatedAtMs < tombstone.deletedAt) {
      continue;
    }
    final visited = <String>{};
    if (tombstone.entityType == LanSyncEntityTombstoneType.favoriteFolder) {
      final startMeta = parseFavTombstoneMeta(tombstone.payload);
      if (startMeta.nameKey.isNotEmpty) {
        visited.add(startMeta.nameKey);
      }
      // 对任意改名起点校验发送端本地链自洽性，防止悬空或断链污染远端
      if (startMeta.isRename &&
          !isFavoriteTombstoneChainValid(
            tombstone,
            tombstone.deletedAt,
            Set<String>.from(visited),
            checkRemote: false,
          )) {
        continue;
      }
    }
    appendEntityTombstone(tombstone);
    if (tombstone.entityType != LanSyncEntityTombstoneType.favoriteFolder) {
      continue;
    }
    // 沿同地图下游改名与迁入默认夹链补齐后续收藏夹墓碑，避免远端停在中间状态
    var current = tombstone;
    while (true) {
      final currentNameKey = parseFavTombstoneMeta(current.payload).nameKey;
      final nextTargetNameKey = nextFavoriteTargetKey(current);
      if (nextTargetNameKey.isEmpty ||
          nextTargetNameKey == currentNameKey ||
          !visited.add(nextTargetNameKey)) {
        break;
      }
      final currentNormMap = target.normMap.isNotEmpty
          ? target.normMap
          : normalizeMapNameKey(current.mapName);
      if (currentNormMap.isEmpty) break;
      final nextEntityKey = buildFavoriteFolderTombstoneKey(
        mapName: currentNormMap,
        nameKey: nextTargetNameKey,
      );
      final remoteNext = manifestResp.favoriteFolders[nextEntityKey];
      final next = entityTombstonesByScopedComposite[
          '${LanSyncEntityTombstoneType.favoriteFolder}|$currentNormMap|$nextEntityKey'];
      if (next == null) {
        break;
      }
      final nextMeta = parseFavTombstoneMeta(next.payload);
      final localCurrentTarget = localManifest.favoriteFolders[nextEntityKey];
      // 仅当下一跳为改名墓碑且本地已落地同名存活夹时停止追踪，纯删除墓碑须继续下发
      if (nextMeta.isRename &&
          localCurrentTarget != null &&
          localCurrentTarget.updatedAtMs > next.deletedAt) {
        break;
      }
      if ((remoteNext != null && next.deletedAt <= remoteNext.updatedAtMs) ||
          !isFavoriteTombstoneChainValid(
            next,
            current.deletedAt,
            Set<String>.from(visited),
            checkRemote: true,
          )) {
        break;
      }
      appendEntityTombstone(next);
      current = next;
    }
  }

  void appendRevivedPayloadIfNewer(
    LanSyncManifestItem? local,
    int deletedAt,
    String dedupeKey,
    Set<String> sentKeys,
    List<Map<String, dynamic>> payloads,
  ) {
    if (local != null &&
        local.updatedAtMs >= deletedAt &&
        sentKeys.add(dedupeKey)) {
      payloads.add(Map<String, dynamic>.from(local.rawData));
    }
  }

  // 对所有实际下发的墓碑补发本地较新的同键存活实体，防止同摘要场景远端只删不建
  for (final entry in entityTombstones) {
    final type = entry.entityType.trim();
    final normMap = normalizeMapNameKey(entry.mapName);
    final rawKey = entry.entityKey.trim();
    if (rawKey.isEmpty) continue;
    final compareKey = normMap.isEmpty
        ? rawKey.toLowerCase()
        : '$normMap|${rawKey.toLowerCase()}';
    switch (type) {
      case LanSyncEntityTombstoneType.tag:
        appendRevivedPayloadIfNewer(
          localTagsByCompareKey[compareKey]?.item,
          entry.deletedAt,
          compareKey,
          sentTagCompareKeys,
          tagPayloads,
        );
        break;
      case LanSyncEntityTombstoneType.area:
        appendRevivedPayloadIfNewer(
          localAreasByCompareKey[compareKey]?.item,
          entry.deletedAt,
          compareKey,
          sentAreaCompareKeys,
          areaPayloads,
        );
        break;
      case LanSyncEntityTombstoneType.favoriteFolder:
        final nameKey = parseFavTombstoneMeta(entry.payload).nameKey;
        final manifestKey = localManifest.favoriteFolders.containsKey(rawKey) ||
                normMap.isEmpty ||
                nameKey.isEmpty
            ? rawKey
            : buildFavoriteFolderTombstoneKey(
                mapName: normMap,
                nameKey: nameKey,
              );
        appendRevivedPayloadIfNewer(
          localManifest.favoriteFolders[manifestKey],
          entry.deletedAt,
          manifestKey,
          sentFavoriteFolderKeys,
          favoriteFolderPayloads,
        );
        break;
      case LanSyncEntityTombstoneType.impactGroup:
        appendRevivedPayloadIfNewer(
          localManifest.impactGroups[rawKey],
          entry.deletedAt,
          rawKey,
          sentImpactGroupKeys,
          impactGroupPayloads,
        );
        break;
    }
  }

  bool isFavoriteRenameTombstone(PackageEntityTombstoneData item) =>
      item.entityType == LanSyncEntityTombstoneType.favoriteFolder &&
      parseFavTombstoneMeta(item.payload).isRename;

  entityTombstones.sort((a, b) => compareEntityTombstonesForApply(
        aDeletedAt: a.deletedAt,
        aIsFavoriteRename: isFavoriteRenameTombstone(a),
        bDeletedAt: b.deletedAt,
        bIsFavoriteRename: isFavoriteRenameTombstone(b),
      ));

  return (
    grenadePayloads: grenadePayloads,
    tagPayloads: tagPayloads,
    areaPayloads: areaPayloads,
    mapPayloads: mapPayloads,
    favoriteFolderPayloads: favoriteFolderPayloads,
    impactGroupPayloads: impactGroupPayloads,
    filesToZip: filesToZip,
    archiveNameBySourcePath: archiveNameBySourcePath,
    grenadeTombstones: grenadeTombstones,
    entityTombstones: entityTombstones,
  );
}

// 打包全量或增量同步数据包到临时文件并返回路径
Future<String> buildLanSyncPackageForSend({
  required DataService dataService,
  required LanSyncMode sendMode,
  required LanSendScope sendScope,
  required GameMap? selectedMap,
  required List<Grenade> selectedGrenades,
  required Set<String> scopeMapKeys,
  required IncrementalSyncPayload? incremental,
}) async {
  if (sendScope == LanSendScope.grenades) {
    return dataService.buildLanSyncPackageToTemp(
      scopeType: 2,
      explicitGrenades: selectedGrenades,
      grenadeTombstones: const [],
      entityTombstones: const [],
    );
  }

  final isIncremental = sendMode == LanSyncMode.incremental;
  final fullManifest = isIncremental
      ? null
      : await dataService.buildLanSyncManifest(mapKeys: scopeMapKeys);
  final isSingleMapFull = sendScope == LanSendScope.map && !isIncremental;
  final archiveNameBySourcePath = isIncremental
      ? incremental!.archiveNameBySourcePath
      : <String, String>{
          for (final item
              in fullManifest?.grenades.values ?? const <LanSyncManifestItem>[])
            ...item.archiveNameBySourcePath,
          for (final item
              in fullManifest?.maps.values ?? const <LanSyncManifestItem>[])
            ...item.archiveNameBySourcePath,
        };
  List<Map<String, dynamic>> pickPayloads(
    List<Map<String, dynamic>>? incrementalPayloads,
    Map<String, LanSyncManifestItem>? fullItems,
  ) {
    if (isIncremental) return incrementalPayloads!;
    return fullItems?.values
            .map((item) => Map<String, dynamic>.from(item.rawData))
            .toList(growable: false) ??
        const [];
  }

  final explicitGrenadePayloads =
      pickPayloads(incremental?.grenadePayloads, fullManifest?.grenades);
  final explicitTagPayloads =
      pickPayloads(incremental?.tagPayloads, fullManifest?.tags);
  final explicitAreaPayloads =
      pickPayloads(incremental?.areaPayloads, fullManifest?.areas);
  final explicitMapPayloads =
      pickPayloads(incremental?.mapPayloads, fullManifest?.maps);
  final explicitFavoriteFolderPayloads = pickPayloads(
    incremental?.favoriteFolderPayloads,
    fullManifest?.favoriteFolders,
  );
  final explicitImpactGroupPayloads = pickPayloads(
    incremental?.impactGroupPayloads,
    fullManifest?.impactGroups,
  );
  final explicitFilesToZip = isIncremental
      ? incremental!.filesToZip
      : {
          ...(fullManifest?.grenades.values
                  .expand((item) => item.filesToZip)
                  .toSet() ??
              const <String>{}),
          ...(fullManifest?.maps.values
                  .expand((item) => item.filesToZip)
                  .toSet() ??
              const <String>{}),
        };
  return dataService.buildLanSyncPackageToTemp(
    scopeType: isSingleMapFull ? 1 : 2,
    singleMap: isSingleMapFull ? selectedMap : null,
    explicitGrenadePayloads: explicitGrenadePayloads,
    explicitTagPayloads: explicitTagPayloads,
    explicitAreaPayloads: explicitAreaPayloads,
    explicitMapPayloads: explicitMapPayloads,
    explicitFavoriteFolderPayloads: explicitFavoriteFolderPayloads,
    explicitImpactGroupPayloads: explicitImpactGroupPayloads,
    explicitFilesToZip: explicitFilesToZip,
    explicitArchiveNameBySourcePath: archiveNameBySourcePath,
    grenadeTombstones: incremental?.grenadeTombstones ?? const [],
    entityTombstones: incremental?.entityTombstones ?? const [],
  );
}
