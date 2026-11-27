import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;

import '../../data/builtin_maps.dart';
import '../../models.dart';
import '../../models/map_area.dart';
import '../../models/tag.dart';
import 'data_package_models.dart';
import 'package_archive_codec.dart';

typedef SimulatedTagSlotUpdate = ({
  int mapId,
  Tag localByUuid,
  PackageTagData shared,
});

typedef IncomingFavoriteIntent = ({
  int updatedAtMs,
  bool isFavorite,
  String? folderRefKey,
});

class SimulatedTagMergeState {
  final Map<int, Tag> _mergedTargetByTagId;
  final Map<int, Set<int>> _mergedSourceIdsByTargetId;

  const SimulatedTagMergeState(
    this._mergedTargetByTagId,
    this._mergedSourceIdsByTargetId,
  );

  Tag effectiveTarget(Tag tag) {
    var current = tag;
    final visited = <int>{};
    while (current.id != Isar.autoIncrement && visited.add(current.id)) {
      final next = _mergedTargetByTagId[current.id];
      if (next == null || next.id == current.id) break;
      current = next;
    }
    return current;
  }

  Set<int> mergedGroupIds(int targetTagId) {
    if (targetTagId == Isar.autoIncrement) return const <int>{};
    final sources = _mergedSourceIdsByTargetId[targetTagId];
    if (sources == null || sources.isEmpty) return <int>{targetTagId};
    return <int>{targetTagId, ...sources};
  }
}

SimulatedTagMergeState simulateTagSlotSyncAndMerges(
  LocalTagContext context,
  List<SimulatedTagSlotUpdate> updates,
) {
  if (updates.isEmpty) {
    return const SimulatedTagMergeState({}, {});
  }
  final effectiveUpdatedAtById = <int, int>{
    for (final item in updates) item.localByUuid.id: item.shared.updatedAt,
  };
  for (final item in updates) {
    final oldKey = semanticTagKey(
      item.mapId,
      item.localByUuid.dimension,
      item.localByUuid.name,
    );
    final newKey =
        semanticTagKey(item.mapId, item.shared.dimension, item.shared.name);
    if (oldKey == newKey) continue;
    final existing = context.localBySemantic[oldKey];
    if (existing != null && existing.id == item.localByUuid.id) {
      context.localBySemantic.remove(oldKey);
    }
  }

  final mergedTargetByTagId = <int, Tag>{};
  final mergedSourceIdsByTargetId = <int, Set<int>>{};

  Tag resolveRoot(Tag tag) {
    var current = tag;
    final visited = <int>{};
    while (current.id != Isar.autoIncrement && visited.add(current.id)) {
      final next = mergedTargetByTagId[current.id];
      if (next == null || next.id == current.id) break;
      current = next;
    }
    return current;
  }

  void recordMerge(Tag fromTag, Tag toTag) {
    final fromId = fromTag.id;
    final toId = toTag.id;
    if (fromId == Isar.autoIncrement ||
        toId == Isar.autoIncrement ||
        fromId == toId) {
      return;
    }
    mergedTargetByTagId[fromId] = toTag;
    for (final key in mergedTargetByTagId.keys.toList(growable: false)) {
      if (mergedTargetByTagId[key]?.id == fromId) {
        mergedTargetByTagId[key] = toTag;
      }
    }
    final sources = mergedSourceIdsByTargetId.putIfAbsent(toId, () => <int>{});
    sources.add(fromId);
    final movedSources = mergedSourceIdsByTargetId.remove(fromId);
    if (movedSources != null) {
      sources.addAll(movedSources);
    }
  }

  final sorted = List<SimulatedTagSlotUpdate>.from(updates)
    ..sort((a, b) => b.shared.updatedAt.compareTo(a.shared.updatedAt));
  for (final item in sorted) {
    final winner = item.localByUuid;
    if (mergedTargetByTagId.containsKey(winner.id)) continue;
    final newKey =
        semanticTagKey(item.mapId, item.shared.dimension, item.shared.name);
    final existing = context.localBySemantic[newKey];
    if (existing == null) {
      context.localBySemantic[newKey] = winner;
      continue;
    }
    final occ = resolveRoot(existing);
    if (occ.id == winner.id) {
      context.localBySemantic[newKey] = winner;
      continue;
    }
    final occUpdatedAtMs =
        effectiveUpdatedAtById[occ.id] ?? occ.updatedAt.millisecondsSinceEpoch;
    if (occUpdatedAtMs > item.shared.updatedAt) {
      recordMerge(winner, occ);
      context.localBySemantic[newKey] = occ;
    } else {
      recordMerge(occ, winner);
      context.localBySemantic[newKey] = winner;
    }
  }
  return SimulatedTagMergeState(
    mergedTargetByTagId,
    mergedSourceIdsByTargetId,
  );
}

Map<String, IncomingFavoriteIntent> buildIncomingFavoriteIntentByUid(
  PackagePreviewResult preview,
  Set<String>? selectedUniqueIds,
) {
  final result = <String, IncomingFavoriteIntent>{};
  if (selectedUniqueIds == null || selectedUniqueIds.isEmpty) {
    return result;
  }
  for (final mapGrenades in preview.grenadesByMap.values) {
    for (final item in mapGrenades) {
      if (!selectedUniqueIds.contains(item.uniqueId)) continue;
      if (!item.rawData.containsKey('isFavorite') &&
          !item.rawData.containsKey('favoriteFolderRef')) {
        continue;
      }
      final rawUid = (item.rawData['uniqueId'] as String? ?? '').trim();
      final uid = rawUid.isNotEmpty ? rawUid : item.uniqueId.trim();
      if (uid.isEmpty) continue;
      final isFavorite = item.rawData['isFavorite'] == true;
      final ref = isFavorite ? readFavoriteFolderRef(item.rawData) : null;
      final folderRefKey = ref == null
          ? null
          : favoriteFolderRefKey(
              mapName: ref.mapName,
              nameKey: ref.nameKey,
            );
      final updatedAtMs = (item.rawData['updatedAt'] as num?)?.toInt() ??
          item.updatedAt.millisecondsSinceEpoch;
      final previous = result[uid];
      if (previous == null || updatedAtMs >= previous.updatedAtMs) {
        result[uid] = (
          updatedAtMs: updatedAtMs,
          isFavorite: isFavorite && folderRefKey != null,
          folderRefKey: folderRefKey,
        );
      }
    }
  }
  return result;
}

final RegExp _windowsReservedPackageStemPattern = RegExp(
  r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\..*)?$',
  caseSensitive: false,
);

/// 分配归档内大小写无关的唯一媒体与资源文件名
class PackageArchiveNameAllocator {
  final Set<String> _usedLowerNames = <String>{
    packageDataFileName.toLowerCase(),
    packageManifestFileName.toLowerCase(),
  };
  final Map<String, String> _assignedBySourceKey = <String, String>{};
  final Map<String, String> _archiveNameBySourcePath = <String, String>{};

  Map<String, String> get archiveNameBySourcePath =>
      Map<String, String>.unmodifiable(_archiveNameBySourcePath);

  String allocate(String rawPath) {
    final trimmed = rawPath.trim();
    if (trimmed.isEmpty) return '';
    final absPath = p.normalize(File(trimmed).absolute.path);
    final sourceKey = Platform.isWindows ? absPath.toLowerCase() : absPath;
    final existing = _assignedBySourceKey[sourceKey];
    if (existing != null) {
      _archiveNameBySourcePath[rawPath] = existing;
      _archiveNameBySourcePath[trimmed] = existing;
      _archiveNameBySourcePath[File(trimmed).path] = existing;
      return existing;
    }

    final baseName = extractArchiveFileNameFromPackagePath(trimmed);
    final effectiveBase = baseName.isEmpty ? 'media' : baseName;
    var candidate = effectiveBase;
    if (_usedLowerNames.contains(candidate.toLowerCase())) {
      final rawStem = p.basenameWithoutExtension(effectiveBase);
      final ext = p.extension(effectiveBase);
      final stem = rawStem.isEmpty ? 'media' : rawStem;
      var suffix = 2;
      do {
        candidate = '${stem}_$suffix$ext';
        suffix++;
      } while (_usedLowerNames.contains(candidate.toLowerCase()));
    }

    _usedLowerNames.add(candidate.toLowerCase());
    _assignedBySourceKey[sourceKey] = candidate;
    _archiveNameBySourcePath[rawPath] = candidate;
    _archiveNameBySourcePath[trimmed] = candidate;
    _archiveNameBySourcePath[File(trimmed).path] = candidate;
    return candidate;
  }
}

/// 清洗导出或传输包文件名主名，非法或系统保留名返回空串
String sanitizePackageFileStem(String rawName) {
  var sanitized = rawName
      .trim()
      .replaceAll(RegExp(r'[\x00-\x1F]'), '')
      .replaceAll(RegExp(r'[\\/:*?"<>|]'), '_')
      .trim();
  while (true) {
    sanitized = sanitized.replaceFirst(RegExp(r'[.\s]+$'), '').trim();
    if (sanitized.toLowerCase().endsWith('.cs2pkg')) {
      sanitized = sanitized.substring(0, sanitized.length - 7).trim();
      continue;
    }
    break;
  }
  if (sanitized.isEmpty) return '';
  if (RegExp(r'^\.+$').hasMatch(sanitized)) return '';
  if (_windowsReservedPackageStemPattern.hasMatch(sanitized)) return '';
  return sanitized;
}

/// 清洗完整包文件名并确保带 `.cs2pkg` 后缀，非法时回退默认文件名
String sanitizePackageFileName(
  String? rawName, {
  required String fallbackFileName,
}) {
  final stem = sanitizePackageFileStem(rawName ?? '');
  if (stem.isEmpty) return fallbackFileName;
  return '$stem.cs2pkg';
}

bool isAssetPath(String path) {
  return path.trim().replaceAll('\\', '/').toLowerCase().startsWith('assets/');
}

bool isBuiltinAssetMap(GameMap map) {
  return isAssetPath(map.backgroundPath);
}

void addMapFileToZipIfNeeded(String path, Set<String> filesToZip) {
  final normalized = path.trim();
  if (normalized.isEmpty || isAssetPath(normalized)) return;
  final file = File(normalized);
  if (!file.existsSync()) return;
  filesToZip.add(file.path);
}

String normalizeFolderNameKey(String value) {
  return value.trim().toLowerCase();
}

String normalizeImpactGroupName(String value) {
  return value.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
}

double roundRatio3(double value) => (value * 1000).round() / 1000.0;

String impactGroupSemanticKey({
  required String mapName,
  required String layerName,
  required int type,
  required String name,
  required double impactXRatio,
  required double impactYRatio,
}) {
  return '${mapName.trim().toLowerCase()}|'
      '${layerName.trim().toLowerCase()}|'
      '$type|'
      '${normalizeImpactGroupName(name)}|'
      '${roundRatio3(impactXRatio).toStringAsFixed(3)}|'
      '${roundRatio3(impactYRatio).toStringAsFixed(3)}';
}

String favoriteFolderRefKey({
  required String mapName,
  required String nameKey,
}) {
  return '${mapName.trim().toLowerCase()}|${nameKey.trim().toLowerCase()}';
}

String buildEntityTombstoneKey({
  required String entityType,
  required String entityKey,
}) {
  return '${entityType.trim()}|${entityKey.trim()}';
}

String buildAreaTombstoneKey({
  required String tagUuid,
  required String layerName,
}) {
  return '${tagUuid.trim()}|${layerName.trim().toLowerCase()}';
}

String buildFavoriteFolderTombstoneKey({
  required String mapName,
  required String nameKey,
}) {
  return favoriteFolderRefKey(mapName: mapName, nameKey: nameKey);
}

String buildImpactGroupTombstoneKey({
  required String mapName,
  required String layerName,
  required int type,
  required String name,
  required double impactXRatio,
  required double impactYRatio,
}) {
  return impactGroupSemanticKey(
    mapName: mapName,
    layerName: layerName,
    type: type,
    name: name,
    impactXRatio: impactXRatio,
    impactYRatio: impactYRatio,
  );
}

String digestJsonValue(Object? value) {
  final canonical = canonicalizePackageJsonValue(value);
  final encoded = jsonEncode(canonical);
  return sha256.convert(utf8.encode(encoded)).toString();
}

Map<String, dynamic> normalizePayloadForSyncDigest(
  Map<String, dynamic> value, {
  bool removeHasLocalEdits = false,
}) {
  final normalized =
      Map<String, dynamic>.from(canonicalizePackageJsonValue(value) as Map);
  normalized.remove('createdAt');
  normalized.remove('updatedAt');
  if (removeHasLocalEdits) {
    normalized.remove('hasLocalEdits');
  }
  if (normalized['steps'] is List) {
    normalized['steps'] = normalizeOrderedGrenadeSteps(
      normalized['steps'] as List,
    );
  }
  return normalized;
}

List<Map<String, dynamic>> normalizeOrderedGrenadeSteps(
    List<dynamic> rawSteps) {
  final indexedSteps =
      <({int originalIndex, int sortKey, Map<String, dynamic> step})>[];
  for (var i = 0; i < rawSteps.length; i++) {
    final raw = rawSteps[i];
    if (raw is! Map) continue;
    final step = Map<String, dynamic>.from(raw);
    final rawMedias = step['medias'];
    if (rawMedias is List) {
      step['medias'] = normalizeOrderedStepMedias(rawMedias);
    }
    final sortKey = (step['index'] as num?)?.toInt() ?? i;
    indexedSteps.add((originalIndex: i, sortKey: sortKey, step: step));
  }
  indexedSteps.sort((a, b) {
    final c = a.sortKey.compareTo(b.sortKey);
    return c != 0 ? c : a.originalIndex.compareTo(b.originalIndex);
  });
  return indexedSteps.map((e) => e.step).toList(growable: false);
}

List<Map<String, dynamic>> normalizeOrderedStepMedias(List<dynamic> rawMedias) {
  final indexedMedias =
      <({int originalIndex, int sortKey, Map<String, dynamic> media})>[];
  for (var i = 0; i < rawMedias.length; i++) {
    final raw = rawMedias[i];
    if (raw is! Map) continue;
    final media = Map<String, dynamic>.from(raw);
    final sortKey = (media['sortOrder'] as num?)?.toInt() ?? i;
    indexedMedias.add((originalIndex: i, sortKey: sortKey, media: media));
  }
  indexedMedias.sort((a, b) {
    final c = a.sortKey.compareTo(b.sortKey);
    return c != 0 ? c : a.originalIndex.compareTo(b.originalIndex);
  });
  return indexedMedias.map((e) => e.media).toList(growable: false);
}

Map<String, dynamic> normalizeGrenadePayloadForSync(
  Map<String, dynamic> value,
) {
  return normalizePayloadForSyncDigest(
    value,
    removeHasLocalEdits: true,
  );
}

String normalizeStructuredJsonString(String value) {
  final trimmed = value.trim();
  if (trimmed.isEmpty) return trimmed;
  try {
    final decoded = jsonDecode(trimmed);
    return jsonEncode(canonicalizePackageJsonValue(decoded));
  } catch (_) {
    return trimmed;
  }
}

bool isSharedAreaEquivalent(MapArea local, PackageAreaData shared) {
  return local.name == shared.name &&
      local.colorValue == shared.colorValue &&
      normalizeStructuredJsonString(local.strokes) ==
          normalizeStructuredJsonString(shared.strokes);
}

Future<bool> isLocalFileEquivalentToPackagePath({
  required String localPath,
  required String sharedRawPath,
  required Map<String, String> packageFileHashes,
  Set<String>? availablePackageFiles,
  bool treatMissingPackageFileAsNoop = false,
}) async {
  final normalizedShared = normalizeLegacyBuiltinAssetPath(sharedRawPath);
  final rawLocal = localPath.trim();
  final normalizedLocal = isAssetPath(rawLocal)
      ? normalizeLegacyBuiltinAssetPath(rawLocal)
      : rawLocal;
  if (normalizedShared.isEmpty) return normalizedLocal.isEmpty;
  if (isAssetPath(normalizedShared)) {
    return normalizedLocal == normalizedShared;
  }
  final fileName = extractArchiveFileNameFromPackagePath(normalizedShared);
  if (treatMissingPackageFileAsNoop &&
      fileName.isNotEmpty &&
      !(availablePackageFiles?.contains(fileName) ?? false)) {
    return true;
  }
  if (normalizedLocal.isEmpty) return false;
  final expectedHash = packageFileHashes[fileName] ?? '';
  if (expectedHash.isEmpty) {
    return normalizedLocal == normalizedShared;
  }
  final localHash = await sha256FileHex(normalizedLocal);
  return localHash.isNotEmpty && localHash == expectedHash;
}

Future<bool> isSharedMapEquivalentToLocal(
  PackageMapData shared,
  GameMap local, {
  required Map<String, String> packageFileHashes,
  Set<String>? availablePackageFiles,
  bool treatMissingPackageFileAsNoop = false,
}) async {
  if (!await isLocalFileEquivalentToPackagePath(
    localPath: local.backgroundPath,
    sharedRawPath: shared.backgroundPath,
    packageFileHashes: packageFileHashes,
    availablePackageFiles: availablePackageFiles,
    treatMissingPackageFileAsNoop: treatMissingPackageFileAsNoop,
  )) {
    return false;
  }
  if (!await isLocalFileEquivalentToPackagePath(
    localPath: local.iconPath,
    sharedRawPath: shared.iconPath,
    packageFileHashes: packageFileHashes,
    availablePackageFiles: availablePackageFiles,
    treatMissingPackageFileAsNoop: treatMissingPackageFileAsNoop,
  )) {
    return false;
  }

  await local.layers.load();
  final localLayerByName = <String, MapLayer>{
    for (final layer in local.layers)
      if (layer.name.trim().isNotEmpty) layer.name.trim(): layer,
  };
  final localLayerByLowerName = <String, MapLayer>{
    for (final layer in local.layers)
      if (layer.name.trim().isNotEmpty) layer.name.trim().toLowerCase(): layer,
  };
  for (final sharedLayer in shared.layers) {
    final layerName = sharedLayer.name.trim();
    if (layerName.isEmpty) continue;
    final localLayer = localLayerByName[layerName] ??
        localLayerByLowerName[layerName.toLowerCase()];
    if (localLayer == null) return false;
    if (localLayer.sortOrder != sharedLayer.sortOrder) return false;
    if (!await isLocalFileEquivalentToPackagePath(
      localPath: localLayer.assetPath,
      sharedRawPath: sharedLayer.assetPath,
      packageFileHashes: packageFileHashes,
      availablePackageFiles: availablePackageFiles,
      treatMissingPackageFileAsNoop: treatMissingPackageFileAsNoop,
    )) {
      return false;
    }
  }
  return true;
}

String semanticTagKey(int mapId, int dimension, String name) {
  return '$mapId|$dimension|${name.trim().toLowerCase()}';
}

bool isTagDifferent(Tag local, PackageTagData shared) {
  return local.name != shared.name ||
      local.colorValue != shared.colorValue ||
      local.dimension != shared.dimension ||
      (local.groupName ?? '') != (shared.groupName ?? '') ||
      local.isSystem != shared.isSystem;
}

bool requiresManualConflictResolution({
  required int sharedUpdatedAtMs,
  required int localUpdatedAtMs,
  required bool contentDifferent,
}) {
  return sharedUpdatedAtMs == localUpdatedAtMs && contentDifferent;
}

bool shouldApplyIncomingUpdate({
  required int sharedUpdatedAtMs,
  required int localUpdatedAtMs,
  required bool contentDifferent,
}) {
  if (sharedUpdatedAtMs > localUpdatedAtMs) return true;
  if (sharedUpdatedAtMs < localUpdatedAtMs) return false;
  return contentDifferent;
}

List<String> readTagUuids(Map<String, dynamic> item) {
  final raw = item['tagUuids'];
  if (raw is List) {
    return raw
        .whereType<String>()
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toSet()
        .toList(growable: false);
  }
  return const [];
}

PackageFavoriteFolderRef? readFavoriteFolderRef(Map<String, dynamic> item) {
  final raw = item['favoriteFolderRef'];
  if (raw is! Map) return null;
  final mapName = (raw['mapName'] as String? ?? '').trim();
  final nameKey = normalizeFolderNameKey(raw['nameKey'] as String? ?? '');
  if (mapName.isEmpty || nameKey.isEmpty) return null;
  return PackageFavoriteFolderRef(mapName: mapName, nameKey: nameKey);
}

PackageImpactGroupRef? readImpactGroupRef(Map<String, dynamic> item) {
  final raw = item['impactGroupRef'];
  if (raw is! Map) return null;
  final mapName = (raw['mapName'] as String? ?? '').trim();
  final layerName = (raw['layerName'] as String? ?? '').trim();
  final name = (raw['name'] as String? ?? '').trim();
  final type = (raw['type'] as num?)?.toInt();
  final x = (raw['impactXRatio'] as num?)?.toDouble();
  final y = (raw['impactYRatio'] as num?)?.toDouble();
  if (mapName.isEmpty ||
      layerName.isEmpty ||
      name.isEmpty ||
      type == null ||
      x == null ||
      y == null) {
    return null;
  }
  return PackageImpactGroupRef(
    mapName: mapName,
    layerName: layerName,
    name: name,
    type: type,
    impactXRatio: x,
    impactYRatio: y,
  );
}

String scopedTagUuidKey(String mapName, String tagUuid) {
  return '${mapName.trim().toLowerCase()}|${tagUuid.trim()}';
}

List<PackageTagData> collectEffectivePreviewTags(PackagePreviewResult preview) {
  final source =
      preview.tags.isNotEmpty ? preview.tags : preview.tagsByUuid.values;
  final deduped = <String, PackageTagData>{};
  for (final tag in source) {
    final uuid = tag.tagUuid.trim();
    if (uuid.isEmpty) continue;
    final key = scopedTagUuidKey(tag.mapName, uuid);
    final previous = deduped[key];
    if (previous == null || tag.updatedAt >= previous.updatedAt) {
      deduped[key] = tag;
    }
  }
  return deduped.values.toList(growable: false);
}

PackageTagData? findSharedTagByMapAndUuid(
  PackagePreviewResult preview, {
  required String mapName,
  required String tagUuid,
}) {
  final normalizedUuid = tagUuid.trim();
  if (normalizedUuid.isEmpty) return null;
  final normalizedMap = mapName.trim().toLowerCase();
  final source =
      preview.tags.isNotEmpty ? preview.tags : preview.tagsByUuid.values;
  if (normalizedMap.isNotEmpty) {
    for (final tag in source) {
      if (tag.tagUuid.trim() == normalizedUuid &&
          tag.mapName.trim().toLowerCase() == normalizedMap) {
        return tag;
      }
    }
    return null;
  }
  return preview.tagsByUuid[normalizedUuid];
}

String normalizeMapNameKey(String value) {
  return value.trim().toLowerCase();
}

bool isMapNameAllowed(Set<String>? allowedMapNames, String mapName) {
  if (allowedMapNames == null) return true;
  final target = normalizeMapNameKey(mapName);
  if (target.isEmpty) return false;
  return allowedMapNames.any((item) => normalizeMapNameKey(item) == target);
}

Future<GameMap?> findGameMapByNameIgnoreCase(
  Isar isar,
  String mapName,
) async {
  final target = normalizeMapNameKey(mapName);
  if (target.isEmpty) return null;
  final exact =
      await isar.gameMaps.filter().nameEqualTo(mapName.trim()).findFirst();
  if (exact != null) return exact;
  final allMaps = await isar.gameMaps.where().findAll();
  for (final map in allMaps) {
    if (normalizeMapNameKey(map.name) == target) {
      return map;
    }
  }
  return null;
}

Future<Map<String, GameMap>> buildGameMapByNormalizedName(
  Isar isar,
  Iterable<String> mapNames,
) async {
  final targets =
      mapNames.map(normalizeMapNameKey).where((e) => e.isNotEmpty).toSet();
  if (targets.isEmpty) return const {};
  final allMaps = await isar.gameMaps.where().findAll();
  final result = <String, GameMap>{};
  for (final map in allMaps) {
    final key = normalizeMapNameKey(map.name);
    if (targets.contains(key)) {
      result.putIfAbsent(key, () => map);
    }
  }
  return result;
}

Set<String> collectImportableGrenadeIds(PackagePreviewResult preview) {
  final ids = <String>{};
  for (final mapItems in preview.grenadesByMap.values) {
    for (final item in mapItems) {
      if (item.status != ImportStatus.skip && item.uniqueId.isNotEmpty) {
        ids.add(item.uniqueId);
      }
    }
  }
  return ids;
}

Set<String> collectSelectedMapNames(
  PackagePreviewResult preview,
  Set<String> selectedUniqueIds,
) {
  if (selectedUniqueIds.isEmpty) return const {};
  final mapNames = <String>{};
  for (final entry in preview.grenadesByMap.entries) {
    for (final item in entry.value) {
      if (!selectedUniqueIds.contains(item.uniqueId)) continue;
      final rawMapName = (item.rawData['mapName'] as String?)?.trim() ?? '';
      final mapName = rawMapName.isNotEmpty
          ? rawMapName
          : (item.mapName.trim().isNotEmpty
              ? item.mapName.trim()
              : entry.key.trim());
      if (mapName.isNotEmpty) {
        mapNames.add(mapName);
      }
    }
  }
  return mapNames;
}

Set<String>? resolveImportAllowedMapNames(
  PackagePreviewResult preview,
  Set<String> selectedUniqueIds,
) {
  final importableIds = collectImportableGrenadeIds(preview);
  if (importableIds.isEmpty) {
    return null;
  }
  if (selectedUniqueIds.isEmpty) {
    return const <String>{};
  }
  if (importableIds.any((id) => !selectedUniqueIds.contains(id))) {
    return collectSelectedMapNames(preview, selectedUniqueIds);
  }
  return null;
}

Set<String> collectSelectedTagUuids(
  PackagePreviewResult preview,
  Set<String> selectedUniqueIds,
) {
  final result = <String>{};
  for (final mapItems in preview.grenadesByMap.values) {
    for (final item in mapItems) {
      if (!selectedUniqueIds.contains(item.uniqueId)) continue;
      final raw = item.rawData['tagUuids'];
      if (raw is! List) continue;
      for (final uuid in raw) {
        if (uuid is String && uuid.trim().isNotEmpty) {
          result.add(uuid.trim());
        }
      }
    }
  }
  return result;
}

Set<String> collectImportTagUuids(
  PackagePreviewResult preview,
  Set<String> selectedUniqueIds, {
  Set<String>? allowedMapNames,
}) {
  final selected = collectSelectedTagUuids(preview, selectedUniqueIds);
  final effectiveTags = collectEffectivePreviewTags(preview);
  final uuids = <String>{
    ...selected,
    for (final tag in effectiveTags)
      if (isMapNameAllowed(allowedMapNames, tag.mapName)) tag.tagUuid.trim(),
    if (allowedMapNames == null)
      ...preview.tagsByUuid.keys.map((e) => e.trim()),
    for (final area in preview.areas)
      if (isMapNameAllowed(allowedMapNames, area.mapName)) area.tagUuid.trim(),
  };
  return uuids.map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();
}

List<PackageTagData> collectScopedImportTags(
  PackagePreviewResult preview,
  Set<String> selectedTagUuids, {
  Set<String>? allowedMapNames,
}) {
  if (selectedTagUuids.isEmpty) return const [];
  final effectiveTags = collectEffectivePreviewTags(preview);
  final result = <PackageTagData>[];
  for (final tag in effectiveTags) {
    final uuid = tag.tagUuid.trim();
    final mapName = tag.mapName.trim();
    if (uuid.isEmpty || mapName.isEmpty) continue;
    if (!selectedTagUuids.contains(uuid)) continue;
    if (!isMapNameAllowed(allowedMapNames, mapName)) {
      continue;
    }
    result.add(tag);
  }
  return result;
}

Future<LocalTagContext> buildLocalTagContext(
  Isar isar,
  Set<String> mapNames,
) async {
  final mapByNorm = await buildGameMapByNormalizedName(isar, mapNames);
  final mapByName = <String, GameMap>{};
  for (final rawName in mapNames) {
    final trimmed = rawName.trim();
    if (trimmed.isEmpty) continue;
    final map = mapByNorm[normalizeMapNameKey(trimmed)];
    if (map != null) {
      mapByName[trimmed] = map;
      mapByName.putIfAbsent(map.name.trim(), () => map);
    }
  }

  final localByUuid = <String, Tag>{};
  final localBySemantic = <String, Tag>{};
  final localByMapAndUuid = <String, Tag>{};
  final uniqueMaps = <int, GameMap>{
    for (final map in mapByName.values) map.id: map,
  };
  for (final map in uniqueMaps.values) {
    final tags = await isar.tags.filter().mapIdEqualTo(map.id).findAll();
    for (final tag in tags) {
      final uuid = tag.tagUuid.trim();
      if (uuid.isNotEmpty) {
        localByUuid[uuid] = tag;
        localByMapAndUuid['${map.id}|$uuid'] = tag;
      }
      localBySemantic[semanticTagKey(map.id, tag.dimension, tag.name)] = tag;
    }
  }

  return LocalTagContext(
    mapByName: mapByName,
    localByUuid: localByUuid,
    localBySemantic: localBySemantic,
    localByMapAndUuid: localByMapAndUuid,
  );
}

String buildSharedGrenadeDigest(
  Map<String, dynamic> item,
  Map<String, String> packageFileHashes, {
  bool ignoreFavoriteFields = false,
}) {
  final normalized = normalizeGrenadePayloadForSync(item);
  if (ignoreFavoriteFields) {
    normalized.remove('isFavorite');
    normalized.remove('favoriteFolderRef');
  }
  final sharedSteps = ((normalized['steps'] as List?) ?? const [])
      .map((e) => Map<String, dynamic>.from(e as Map))
      .toList(growable: false);
  for (var i = 0; i < sharedSteps.length; i++) {
    final medias =
        ((sharedSteps[i]['medias'] as List?) ?? const []).cast<dynamic>();
    final normalizedMedias = <Map<String, dynamic>>[];
    for (var j = 0; j < medias.length; j++) {
      final mediaMap = Map<String, dynamic>.from(medias[j] as Map);
      final fileName = extractArchiveFileNameFromPackagePath(
          mediaMap['path'] as String? ?? '');
      final mediaHash =
          fileName.isNotEmpty && packageFileHashes.containsKey(fileName)
              ? packageFileHashes[fileName]!
              : '';
      normalizedMedias.add({
        'type': mediaMap['type'],
        'sortOrder': (mediaMap['sortOrder'] as num?)?.toInt() ?? j,
        'contentHash': mediaHash,
      });
    }
    sharedSteps[i]['medias'] = normalizedMedias;
  }
  normalized['steps'] = sharedSteps;
  return digestJsonValue(normalized);
}

Future<MapLayer?> resolveTargetLayerForImport(
  GameMap map,
  String layerName,
) async {
  await map.layers.load();
  final target = layerName.trim();
  for (final l in map.layers) {
    if (l.name.trim() == target) {
      return l;
    }
  }
  final targetLower = target.toLowerCase();
  for (final l in map.layers) {
    if (l.name.trim().toLowerCase() == targetLower) {
      return l;
    }
  }
  return map.layers.isNotEmpty ? map.layers.first : null;
}

Future<Grenade?> findExistingGrenadeForImport(
  Isar isar,
  MapLayer layer, {
  required String? importedUniqueId,
  required String title,
  required double xRatio,
  required double yRatio,
}) async {
  if (importedUniqueId != null && importedUniqueId.isNotEmpty) {
    final allGrenades = await isar.grenades.where().findAll();
    final matched =
        allGrenades.where((g) => g.uniqueId == importedUniqueId).firstOrNull;
    if (matched != null) return matched;
  }
  if (importedUniqueId == null) {
    await layer.grenades.load();
    return layer.grenades
        .where((g) =>
            g.title == title &&
            (g.xRatio - xRatio).abs() < 0.01 &&
            (g.yRatio - yRatio).abs() < 0.01)
        .firstOrNull;
  }
  return null;
}
