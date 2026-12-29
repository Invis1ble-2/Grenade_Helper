import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;

import '../../data/builtin_maps.dart';
import '../../models.dart';
import '../../models/map_area.dart';
import '../../models/tag.dart';
import '../../utils/isar_lifecycle_guards.dart';
import '../../widgets/tag_editor/tag_role_helpers.dart';
import '../favorite_folder_service.dart';
import '../impact_group_helper.dart';
import '../lan_sync/lan_sync_local_store.dart';
import '../tag/tag_preset_resolver.dart';
import '../tag_uuid_service.dart';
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
    final occProtected = isProtectedBuiltinRoleTag(occ);
    final winnerProtected = isProtectedBuiltinRoleTag(winner);
    if ((occProtected && !winnerProtected) ||
        (occProtected == winnerProtected &&
            occUpdatedAtMs > item.shared.updatedAt)) {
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
  Set<String>? selectedUniqueIds, {
  bool includeGrenadeTombstones = false,
  Set<String>? allowedMapNames,
}) {
  final result = <String, IncomingFavoriteIntent>{};
  if (selectedUniqueIds != null && selectedUniqueIds.isNotEmpty) {
    for (final mapGrenades in preview.grenadesByMap.values) {
      for (final item in mapGrenades) {
        if (!selectedUniqueIds.contains(item.uniqueId)) continue;
        if (!item.rawData.containsKey('isFavorite') &&
            !item.rawData.containsKey('favoriteFolderRef')) {
          continue;
        }
        final rawUid = readTrimmedJsonString(item.rawData['uniqueId']);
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
        final updatedAtMs = item.rawData.containsKey('updatedAt')
            ? readComparableTimestampMs(item.rawData['updatedAt'])
            : readComparableTimestampMs(item.updatedAt.millisecondsSinceEpoch);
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
  }
  if (includeGrenadeTombstones && preview.canApplyTombstones) {
    for (final tombstone in preview.grenadeTombstones) {
      final uid = tombstone.uniqueId.trim();
      if (uid.isEmpty || tombstone.deletedAt <= 0) continue;
      if (allowedMapNames != null &&
          !isMapNameAllowed(allowedMapNames, tombstone.mapName)) {
        continue;
      }
      final previous = result[uid];
      if (previous == null || tombstone.deletedAt >= previous.updatedAtMs) {
        result[uid] = (
          updatedAtMs: tombstone.deletedAt,
          isFavorite: false,
          folderRefKey: null,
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

/// 将日期时间格式化为 YYYY-MM-DD HH:mm
String formatDateTimeMinute(DateTime date) =>
    '${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')} '
    '${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}';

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

double roundRatio3(double value) {
  final scaled = value * 1000;
  if (!value.isFinite || !scaled.isFinite) return 0.0;
  return scaled.round() / 1000.0;
}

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
      readJsonMap(canonicalizePackageJsonValue(value)) ?? <String, dynamic>{};
  normalized.remove('createdAt');
  normalized.remove('updatedAt');
  if (removeHasLocalEdits) {
    normalized.remove('hasLocalEdits');
  }
  if (normalized['steps'] is List) {
    normalized['steps'] = normalizeOrderedGrenadeSteps(
      readJsonList(normalized['steps']),
    );
  }
  if (normalized['tagUuid'] is String) {
    normalized['tagUuid'] = normalizeTagUuid(normalized['tagUuid'] as String);
  }
  if (normalized['tagUuids'] is List) {
    final sortedTagUuids = readTagUuids(normalized)
        .map(normalizeTagUuid)
        .where((e) => e.isNotEmpty)
        .toSet()
        .toList(growable: false)
      ..sort();
    normalized['tagUuids'] =
        sortedTagUuids.isEmpty ? const <String>[] : sortedTagUuids;
  }
  return normalized;
}

List<Map<String, dynamic>> _normalizeOrderedJsonMaps(
  List<dynamic> rawItems,
  String sortKeyField, {
  void Function(Map<String, dynamic> item)? transform,
}) {
  final indexed =
      <({int originalIndex, int sortKey, Map<String, dynamic> item})>[];
  for (var i = 0; i < rawItems.length; i++) {
    final raw = rawItems[i];
    if (raw is! Map) continue;
    final item = Map<String, dynamic>.from(raw);
    transform?.call(item);
    indexed.add((
      originalIndex: i,
      sortKey: readJsonInt(item[sortKeyField], fallback: i),
      item: item,
    ));
  }
  indexed.sort((a, b) {
    final c = a.sortKey.compareTo(b.sortKey);
    return c != 0 ? c : a.originalIndex.compareTo(b.originalIndex);
  });
  return indexed.map((e) => e.item).toList(growable: false);
}

List<Map<String, dynamic>> normalizeOrderedGrenadeSteps(
  List<dynamic> rawSteps,
) =>
    _normalizeOrderedJsonMaps(
      rawSteps,
      'index',
      transform: (step) {
        final rawMedias = step['medias'];
        if (rawMedias is List) {
          step['medias'] = normalizeOrderedStepMedias(rawMedias);
        }
      },
    );

List<Map<String, dynamic>> normalizeOrderedStepMedias(
  List<dynamic> rawMedias,
) =>
    _normalizeOrderedJsonMaps(rawMedias, 'sortOrder');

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

bool isSharedAreaGeometryEquivalent(MapArea local, PackageAreaData shared) {
  return normalizeStructuredJsonString(local.strokes) ==
      normalizeStructuredJsonString(shared.strokes);
}

String? resolvePackageArchiveFileKey(
  String rawPathOrFileName,
  Iterable<String> candidateKeys,
) {
  final trimmed = rawPathOrFileName.trim();
  if (trimmed.isEmpty) return null;
  if (extractArchiveFileNameFromPackagePath(trimmed).isEmpty) return null;
  if (candidateKeys is Set<String> && candidateKeys.contains(trimmed)) {
    return trimmed;
  }
  return resolveArchivePathCandidate<String>(
    trimmed,
    candidateKeys,
    (key) => key,
  );
}

MapEntry<String, T>? resolvePackageArchiveFileEntry<T>(
  String rawPathOrFileName,
  Map<String, T> entries,
) {
  if (entries.isEmpty) return null;
  final trimmed = rawPathOrFileName.trim();
  if (trimmed.isEmpty) return null;
  final fileName = extractArchiveFileNameFromPackagePath(trimmed);
  if (fileName.isEmpty) return null;
  if (entries.containsKey(trimmed)) {
    return MapEntry(trimmed, entries[trimmed] as T);
  }
  final resolvedKey = resolvePackageArchiveFileKey(trimmed, entries.keys);
  if (resolvedKey == null) return null;
  return MapEntry(resolvedKey, entries[resolvedKey] as T);
}

Future<bool> isLocalFileEquivalentToPackagePath({
  required String localPath,
  required String sharedRawPath,
  required Map<String, String> packageFileHashes,
  Set<String>? availablePackageFiles,
  bool treatMissingPackageFileAsNoop = false,
  bool treatDisallowedAssetPathAsNoop = false,
}) async {
  final normalizedShared = normalizeLegacyBuiltinAssetPath(sharedRawPath);
  final rawLocal = localPath.trim();
  final normalizedLocal = isAssetPath(rawLocal)
      ? normalizeLegacyBuiltinAssetPath(rawLocal)
      : rawLocal;
  if (normalizedShared.isEmpty) return normalizedLocal.isEmpty;
  if (isAssetPath(normalizedShared)) {
    return treatDisallowedAssetPathAsNoop ||
        normalizedLocal == normalizedShared;
  }
  final fileName = extractArchiveFileNameFromPackagePath(normalizedShared);
  final extension = p.extension(fileName).toLowerCase();
  final resolvedAvailableKey = availablePackageFiles != null
      ? resolvePackageArchiveFileKey(normalizedShared, availablePackageFiles)
      : null;
  if (treatMissingPackageFileAsNoop &&
      (fileName.isEmpty ||
          !trackedMediaExtensions.contains(extension) ||
          resolvedAvailableKey == null)) {
    return true;
  }
  if (normalizedLocal.isEmpty) return false;
  final hashLookupTarget = resolvedAvailableKey ?? normalizedShared;
  final expectedHash = resolvePackageArchiveFileEntry(
        hashLookupTarget,
        packageFileHashes,
      )?.value ??
      '';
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
    treatDisallowedAssetPathAsNoop: treatMissingPackageFileAsNoop,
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
  final sortedSharedLayers = shared.layers.toList(growable: false)
    ..sort((a, b) =>
        compareLayerOrderAndName(a.sortOrder, a.name, b.sortOrder, b.name));
  final seenLayerNames = <String>{};
  for (final sharedLayer in sortedSharedLayers) {
    final layerName = sharedLayer.name.trim();
    if (layerName.isEmpty || !seenLayerNames.add(layerName.toLowerCase())) {
      continue;
    }
    final localLayer = findMapLayerByName(local.layers, layerName);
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

bool isProtectedBuiltinRoleTag(Tag tag) => tag.isSystem && isRoleTeamTag(tag);

int? roleTeamForSharedTag(PackageTagData shared) {
  if (shared.dimension != TagDimension.role) return null;
  return roleTagToTeamType(Tag(
    tagUuid: '',
    name: shared.name,
    colorValue: 0,
    dimension: shared.dimension,
    mapId: 0,
  ));
}

bool isTamperingProtectedBuiltinRoleTag(Tag local, PackageTagData shared) {
  if (!isProtectedBuiltinRoleTag(local)) return false;
  final localTeam = roleTagToTeamType(local);
  return localTeam != null &&
      (shared.dimension != TagDimension.role ||
          roleTeamForSharedTag(shared) != localTeam ||
          !shared.isSystem);
}

Tag? findProtectedBuiltinRoleTagForShared(
  Iterable<Tag> mapTags,
  PackageTagData shared,
) {
  final sharedRoleTeam = roleTeamForSharedTag(shared);
  if (sharedRoleTeam == null) return null;
  for (final candidate in mapTags) {
    if (isProtectedBuiltinRoleTag(candidate) &&
        roleTagToTeamType(candidate) == sharedRoleTeam) {
      return candidate;
    }
  }
  return null;
}

String semanticTagKey(int mapId, int dimension, String name) {
  return '$mapId|$dimension|${TagUuidService.normalizeName(name)}';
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
  final mapName = readTrimmedJsonString(raw['mapName']);
  final nameKey = normalizeFolderNameKey(readJsonString(raw['nameKey']));
  if (mapName.isEmpty || nameKey.isEmpty) return null;
  return PackageFavoriteFolderRef(mapName: mapName, nameKey: nameKey);
}

PackageImpactGroupRef? readImpactGroupRef(Map<String, dynamic> item) {
  final raw = item['impactGroupRef'];
  if (raw is! Map) return null;
  final mapName = readTrimmedJsonString(raw['mapName']);
  final layerName = readTrimmedJsonString(raw['layerName']);
  final name = readTrimmedJsonString(raw['name']);
  final type = readOptionalJsonInt(raw['type']);
  final x = readOptionalJsonDouble(raw['impactXRatio']);
  final y = readOptionalJsonDouble(raw['impactYRatio']);
  if (mapName.isEmpty ||
      layerName.isEmpty ||
      name.isEmpty ||
      type == null ||
      !isValidImpactGroupType(type) ||
      x == null ||
      y == null ||
      !isUnitRatio(x) ||
      !isUnitRatio(y)) {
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
  return '${mapName.trim().toLowerCase()}|${normalizeTagUuid(tagUuid)}';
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
      final rawMapName = readTrimmedJsonString(item.rawData['mapName']);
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
  final normalizedSelected =
      selectedTagUuids.map(normalizeTagUuid).where((e) => e.isNotEmpty).toSet();
  final effectiveTags = collectEffectivePreviewTags(preview);
  final result = <PackageTagData>[];
  for (final tag in effectiveTags) {
    final uuid = normalizeTagUuid(tag.tagUuid);
    final mapName = tag.mapName.trim();
    if (uuid.isEmpty || mapName.isEmpty || tag.name.trim().isEmpty) continue;
    if (!normalizedSelected.contains(uuid)) continue;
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
      final uuid = normalizeTagUuid(tag.tagUuid);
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

const int _maxDateTimeMilliseconds = 8640000000000000;

String? readOptionalJsonString(Object? value) {
  return value is String ? value : null;
}

String readJsonString(Object? value, {String fallback = ''}) {
  return value is String ? value : fallback;
}

String readTrimmedJsonString(Object? value, {String fallback = ''}) {
  return value is String ? value.trim() : fallback;
}

int? readOptionalJsonInt(Object? value) {
  return value is num && value.isFinite ? value.toInt() : null;
}

int readJsonInt(Object? value, {int fallback = 0}) {
  return readOptionalJsonInt(value) ?? fallback;
}

double? readOptionalJsonDouble(Object? value) {
  return value is num && value.isFinite ? value.toDouble() : null;
}

double readJsonDouble(Object? value, {double fallback = 0.0}) {
  return readOptionalJsonDouble(value) ?? fallback;
}

bool isValidGrenadeType(int value) =>
    value >= GrenadeType.smoke && value <= GrenadeType.wallbang;

int normalizeImportedGrenadeType(
  int? value, {
  int fallback = GrenadeType.smoke,
}) {
  if (value != null && isValidGrenadeType(value)) return value;
  return isValidGrenadeType(fallback) ? fallback : GrenadeType.smoke;
}

bool isValidImpactGroupType(int value) =>
    value >= GrenadeType.smoke && value <= GrenadeType.he;

bool isUnitRatio(double value) =>
    value.isFinite && value >= 0.0 && value <= 1.0;

double clampUnitRatio(double? value, {double fallback = 0.0}) {
  if (value == null || !value.isFinite) {
    return fallback.isFinite ? fallback.clamp(0.0, 1.0).toDouble() : 0.0;
  }
  return value.clamp(0.0, 1.0).toDouble();
}

bool isValidPackageImpactGroup(PackageImpactGroupData group) =>
    group.mapName.trim().isNotEmpty &&
    group.layerName.trim().isNotEmpty &&
    group.name.trim().isNotEmpty &&
    isValidImpactGroupType(group.type) &&
    isUnitRatio(group.impactXRatio) &&
    isUnitRatio(group.impactYRatio);

List<dynamic> readJsonList(Object? value) {
  return value is List ? value : const [];
}

Map<String, dynamic>? readJsonMap(Object? value) {
  return value is Map ? Map<String, dynamic>.from(value) : null;
}

List<Map<String, dynamic>> readJsonMapList(Object? value) {
  if (value is! List) return const [];
  return value
      .whereType<Map>()
      .map((e) => Map<String, dynamic>.from(e))
      .toList(growable: false);
}

// 读取可比较的毫秒时间戳，缺失或越界统一归零避免抬升为当前时间
int readComparableTimestampMs(Object? value) {
  final ms = readOptionalJsonInt(value);
  if (ms == null ||
      ms < -_maxDateTimeMilliseconds ||
      ms > _maxDateTimeMilliseconds) {
    return 0;
  }
  return ms;
}

DateTime readSafeDateTimeFromMs(int? ms, {DateTime? fallback}) {
  if (ms == null ||
      ms < -_maxDateTimeMilliseconds ||
      ms > _maxDateTimeMilliseconds) {
    return fallback ?? DateTime.now();
  }
  return DateTime.fromMillisecondsSinceEpoch(ms);
}

String buildImportedMediaCacheKey(
  String fileName,
  Map<String, String> packageFileHashes,
) {
  if (fileName.isEmpty) return '';
  final entry = resolvePackageArchiveFileEntry(fileName, packageFileHashes);
  final resolvedName = entry?.key ?? fileName;
  final hash = entry?.value ?? '';
  return '$resolvedName|$hash';
}

String buildSharedGrenadeDigest(
  Map<String, dynamic> item,
  Map<String, String> packageFileHashes, {
  Set<String>? availableArchiveFiles,
  bool ignoreFavoriteFields = false,
}) {
  final normalized = normalizeGrenadePayloadForSync(item);
  if (ignoreFavoriteFields) {
    normalized.remove('isFavorite');
    normalized.remove('favoriteFolderRef');
  }
  if (normalized['tagUuids'] is! List) {
    normalized['tagUuids'] = const <String>[];
  }
  final sharedSteps = readJsonMapList(normalized['steps']);
  for (var i = 0; i < sharedSteps.length; i++) {
    final medias = readJsonMapList(sharedSteps[i]['medias']);
    final normalizedMedias = <Map<String, dynamic>>[];
    for (var j = 0; j < medias.length; j++) {
      final mediaMap = medias[j];
      final rawMediaPath = readJsonString(mediaMap['path']);
      final fileName = extractArchiveFileNameFromPackagePath(rawMediaPath);
      final extension = p.extension(fileName).toLowerCase();
      if (fileName.isEmpty || !trackedMediaExtensions.contains(extension)) {
        continue;
      }
      var lookupKey = rawMediaPath;
      if (availableArchiveFiles != null) {
        final resolvedKey =
            resolvePackageArchiveFileKey(rawMediaPath, availableArchiveFiles);
        if (resolvedKey == null) {
          continue;
        }
        lookupKey = resolvedKey;
      }
      final mediaHash = resolvePackageArchiveFileEntry(
            lookupKey,
            packageFileHashes,
          )?.value ??
          '';
      normalizedMedias.add({
        'type': mediaMap['type'],
        'sortOrder': readJsonInt(mediaMap['sortOrder'], fallback: j),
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
  return findMapLayerByName(map.layers, layerName) ??
      (map.layers.isNotEmpty ? map.layers.first : null);
}

Future<Grenade?> findExistingGrenadeByUniqueId(
  Isar isar,
  String? importedUniqueId,
) async {
  if (importedUniqueId == null || importedUniqueId.isEmpty) return null;
  return isar.grenades.where().uniqueIdEqualTo(importedUniqueId).findFirst();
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
    final matched = await findExistingGrenadeByUniqueId(isar, importedUniqueId);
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

const String kDefaultFavoriteFolderName = '默认收藏夹';

// 解析收藏夹生效规范键（空 nameKey 时回退 name）
String effectiveFolderNameKey(String name, String nameKey) {
  return nameKey.trim().isEmpty
      ? normalizeFolderNameKey(name)
      : normalizeFolderNameKey(nameKey);
}

// 地图楼层名称双表索引（精确名优先、小写回退）
class PackageLayerIndex {
  final Map<String, MapLayer> _byExactKey;
  final Map<String, MapLayer> _byLowerKey;

  PackageLayerIndex._(this._byExactKey, this._byLowerKey);

  static Future<PackageLayerIndex> build(Iterable<GameMap> maps) async {
    final byExact = <String, MapLayer>{};
    final byLower = <String, MapLayer>{};
    final seenMapIds = <int>{};
    for (final map in maps) {
      if (!seenMapIds.add(map.id)) continue;
      final normMap = normalizeMapNameKey(map.name);
      await map.layers.load();
      for (final layer in map.layers) {
        final trimmed = layer.name.trim();
        byExact['$normMap|$trimmed'] = layer;
        byLower['$normMap|${trimmed.toLowerCase()}'] = layer;
      }
    }
    return PackageLayerIndex._(byExact, byLower);
  }

  MapLayer? resolve(String mapName, String layerName) {
    final normMap = normalizeMapNameKey(mapName);
    final trimmed = layerName.trim();
    return _byExactKey['$normMap|$trimmed'] ??
        _byLowerKey['$normMap|${trimmed.toLowerCase()}'];
  }

  int? resolveId(String mapName, String layerName) =>
      resolve(mapName, layerName)?.id;
}

// 按精确名称优先、忽略大小写次之查找地图楼层
MapLayer? findMapLayerByName(Iterable<MapLayer> layers, String layerName) {
  final target = layerName.trim();
  if (target.isEmpty) return null;
  for (final layer in layers) {
    if (layer.name.trim() == target) return layer;
  }
  final lower = target.toLowerCase();
  for (final layer in layers) {
    if (layer.name.trim().toLowerCase() == lower) return layer;
  }
  return null;
}

// 加载指定地图集合的本地收藏夹索引（键为 mapId|nameKey）
Future<Map<String, FavoriteFolder>> loadLocalFavoriteFoldersByMapAndKey(
  Isar isar,
  Iterable<GameMap> maps,
) async {
  final result = <String, FavoriteFolder>{};
  final seenMapIds = <int>{};
  for (final map in maps) {
    if (!seenMapIds.add(map.id)) continue;
    final folders =
        await isar.favoriteFolders.filter().mapIdEqualTo(map.id).findAll();
    for (final folder in folders) {
      result['${map.id}|${effectiveFolderNameKey(folder.name, folder.nameKey)}'] =
          folder;
    }
  }
  return result;
}

// 加载指定图层集合的本地爆点分组语义索引
Future<Map<String, ImpactGroup>> loadLocalImpactGroupsBySemanticKey(
  Isar isar,
  Iterable<int> layerIds,
) async {
  final result = <String, ImpactGroup>{};
  for (final layerId in layerIds.toSet()) {
    final scope = await loadImpactGroupLayerScope(isar, layerId);
    if (scope == null) continue;
    final groups =
        await isar.impactGroups.filter().layerIdEqualTo(layerId).findAll();
    for (final group in groups) {
      final key = impactGroupSemanticKey(
        mapName: scope.mapName,
        layerName: scope.layerName,
        type: group.type,
        name: group.name,
        impactXRatio: group.impactXRatio,
        impactYRatio: group.impactYRatio,
      );
      result[key] = group;
    }
  }
  return result;
}

// 事务内获取或创建指定地图的默认收藏夹，可选推高时间戳晚于历史墓碑
Future<FavoriteFolder> getOrCreateDefaultFolderInTxn(
  Isar isar,
  int mapId, {
  DateTime? timestamp,
  int? minStrictlyAfterMs,
  Map<int, FavoriteFolder>? cacheByMapId,
}) async {
  Future<FavoriteFolder> ensureMonotonicOnExisting(
    FavoriteFolder folder,
  ) async {
    final nextUpdatedAt = resolveMonotonicTimestamp(
      candidate: folder.updatedAt,
      strictlyAfterMs: [minStrictlyAfterMs],
    );
    if (nextUpdatedAt != folder.updatedAt) {
      folder.updatedAt = nextUpdatedAt;
      await isar.favoriteFolders.put(folder);
    }
    return folder;
  }

  final cached = cacheByMapId?[mapId];
  if (cached != null) {
    return ensureMonotonicOnExisting(cached);
  }
  final defaultKey = normalizeFolderNameKey(kDefaultFavoriteFolderName);
  final folders =
      await isar.favoriteFolders.filter().mapIdEqualTo(mapId).findAll();
  for (final folder in folders) {
    if (effectiveFolderNameKey(folder.name, folder.nameKey) == defaultKey) {
      await ensureMonotonicOnExisting(folder);
      if (cacheByMapId != null) cacheByMapId[mapId] = folder;
      return folder;
    }
  }
  folders.sort((a, b) {
    final byOrder = a.sortOrder.compareTo(b.sortOrder);
    return byOrder != 0 ? byOrder : a.createdAt.compareTo(b.createdAt);
  });
  final now = resolveMonotonicTimestamp(
    candidate: timestamp,
    strictlyAfterMs: [minStrictlyAfterMs],
  );
  final created = FavoriteFolder(
    mapId: mapId,
    name: kDefaultFavoriteFolderName,
    nameKey: defaultKey,
    sortOrder: folders.isEmpty ? 0 : folders.last.sortOrder + 1,
    created: now,
    updated: now,
  );
  await isar.favoriteFolders.put(created);
  if (cacheByMapId != null) cacheByMapId[mapId] = created;
  return created;
}

// 按作用域标签与楼层对共享区域去重保留最新版本
Map<String, PackageAreaData> dedupePackageAreasByScopedLayer(
  Iterable<PackageAreaData> areas, {
  Set<String>? allowedMapNames,
  Set<String>? normalizedUsedUuids,
  bool requireNonEmptyFields = false,
}) {
  final deduped = <String, PackageAreaData>{};
  for (final area in areas) {
    final mapName = area.mapName.trim();
    final tagUuid = area.tagUuid.trim();
    final layerName = area.layerName.trim();
    if (requireNonEmptyFields &&
        (mapName.isEmpty || tagUuid.isEmpty || layerName.isEmpty)) {
      continue;
    }
    if (allowedMapNames != null &&
        !isMapNameAllowed(allowedMapNames, mapName)) {
      continue;
    }
    if (normalizedUsedUuids != null &&
        !normalizedUsedUuids.contains(normalizeTagUuid(tagUuid))) {
      continue;
    }
    final key =
        '${scopedTagUuidKey(mapName, tagUuid)}|${layerName.toLowerCase()}';
    final previous = deduped[key];
    if (previous == null || area.updatedAt >= previous.updatedAt) {
      deduped[key] = area;
    }
  }
  return deduped;
}

// 按 UUID 优先、语义回退解析共享区域对应的本地标签
Tag? resolveLocalTagForSharedArea(
  LocalTagContext context,
  GameMap? map,
  PackageAreaData area,
  PackageTagData? sharedTag,
) {
  if (map == null) return null;
  final byUuid = context.findByMapAndUuid(map.id, area.tagUuid);
  if (byUuid != null) return byUuid;
  if (sharedTag != null) {
    return context.localBySemantic[
        semanticTagKey(map.id, sharedTag.dimension, sharedTag.name)];
  }
  if (TagUuidService.normalizeName(area.name).isNotEmpty) {
    return context
        .localBySemantic[semanticTagKey(map.id, TagDimension.area, area.name)];
  }
  return null;
}

// 从同层区域候选中选取更新时间最新（次选 ID 最大）的记录
MapArea selectLatestMapArea(List<MapArea> sameLayerAreas) {
  var best = sameLayerAreas.first;
  for (var i = 1; i < sameLayerAreas.length; i++) {
    final current = sameLayerAreas[i];
    if (current.updatedAt.isAfter(best.updatedAt) ||
        (current.updatedAt == best.updatedAt && current.id > best.id)) {
      best = current;
    }
  }
  return best;
}

// 构建标签删除同步墓碑条目
LanSyncEntityTombstoneEntry buildTagTombstoneEntry({
  required String tagUuid,
  required String tagName,
  required String mapName,
  required int dimension,
  required int colorValue,
  required bool deleteRelatedAreas,
  required int deletedAtMs,
}) {
  final normalizedUuid = normalizeTagUuid(tagUuid);
  return LanSyncEntityTombstoneEntry(
    entityType: LanSyncEntityTombstoneType.tag,
    entityKey: normalizedUuid,
    mapName: mapName,
    deletedAt: deletedAtMs,
    payload: {
      'tagUuid': normalizedUuid,
      'tagName': tagName,
      'dimension': dimension,
      'colorValue': colorValue,
      'deleteRelatedAreas': deleteRelatedAreas,
    },
  );
}

// 构建区域删除同步墓碑条目
LanSyncEntityTombstoneEntry buildAreaTombstoneEntry({
  required String tagUuid,
  required String tagName,
  required String mapName,
  required String layerName,
  required int deletedAtMs,
}) {
  final normalizedUuid = normalizeTagUuid(tagUuid);
  return LanSyncEntityTombstoneEntry(
    entityType: LanSyncEntityTombstoneType.area,
    entityKey: buildAreaTombstoneKey(
      tagUuid: normalizedUuid,
      layerName: layerName,
    ),
    mapName: mapName,
    deletedAt: deletedAtMs,
    payload: {
      'tagUuid': normalizedUuid,
      'tagName': tagName,
      'layerName': layerName,
    },
  );
}

int compareGrenadeSteps(GrenadeStep a, GrenadeStep b) {
  final byIndex = a.stepIndex.compareTo(b.stepIndex);
  return byIndex != 0 ? byIndex : a.id.compareTo(b.id);
}

int compareStepMedias(StepMedia a, StepMedia b) {
  final byOrder = a.sortOrder.compareTo(b.sortOrder);
  return byOrder != 0 ? byOrder : a.id.compareTo(b.id);
}

Future<void> deleteFileQuietly(String? path) async {
  final trimmed = path?.trim() ?? '';
  if (trimmed.isEmpty) return;
  try {
    final file = File(trimmed);
    if (await file.exists()) {
      await file.delete();
    }
  } catch (_) {}
}

// 判断本地收藏夹中某个较新收藏道具是否已被入包意图覆盖移除
bool isGrenadeFavoriteOverriddenByIncoming(
  Grenade localGrenade, {
  required Map<String, IncomingFavoriteIntent> incomingIntentByUid,
  required String currentFolderRefKey,
}) {
  final uid = (localGrenade.uniqueId ?? '').trim();
  if (uid.isEmpty) return false;
  final incoming = incomingIntentByUid[uid];
  if (incoming == null) return false;
  return incoming.updatedAtMs >=
          localGrenade.updatedAt.millisecondsSinceEpoch &&
      (!incoming.isFavorite || incoming.folderRefKey != currentFolderRefKey);
}

int compareLayerOrderAndName(
  int aOrder,
  String aName,
  int bOrder,
  String bName,
) {
  final orderCompare = aOrder.compareTo(bOrder);
  return orderCompare != 0 ? orderCompare : aName.compareTo(bName);
}

// 按时间升序排序实体墓碑，同毫秒收藏夹改名优先于纯删除以保证链式顺序一致
int compareEntityTombstonesForApply({
  required int aDeletedAt,
  required bool aIsFavoriteRename,
  required int bDeletedAt,
  required bool bIsFavoriteRename,
}) {
  final timeCmp = aDeletedAt.compareTo(bDeletedAt);
  if (timeCmp != 0) return timeCmp;
  if (aIsFavoriteRename == bIsFavoriteRename) return 0;
  return aIsFavoriteRename ? -1 : 1;
}

// 按作用域键优先、原始 UUID 与规范化 UUID 依次回退查找标签映射值
T? lookupScopedTagMapValue<T>(
  Map<String, T> map,
  String mapName,
  String rawUuid,
) {
  final trimmed = rawUuid.trim();
  final norm = normalizeTagUuid(trimmed);
  if (norm.isEmpty) return null;
  return map[scopedTagUuidKey(mapName, norm)] ?? map[trimmed] ?? map[norm];
}

// 同时注册作用域键、规范化 UUID 与原始 UUID 映射项
void registerScopedTagMapValue<T>(
  Map<String, T> map,
  String mapName,
  String rawUuid,
  T value,
) {
  final trimmed = rawUuid.trim();
  final norm = normalizeTagUuid(trimmed);
  if (norm.isEmpty) return;
  map[scopedTagUuidKey(mapName, norm)] = value;
  map.putIfAbsent(norm, () => value);
  if (trimmed != norm) {
    map.putIfAbsent(trimmed, () => value);
  }
}

// 索引全量本地标签的跨图 UUID 归属集合及按地图分组的内置角色保护标签
({
  Map<String, Set<int>> tagMapIdsByUuid,
  Map<int, List<Tag>> protectedRoleTagsByMapId,
}) indexLocalTagOwnershipAndRoles(Iterable<Tag> allTags) {
  final tagMapIdsByUuid = <String, Set<int>>{};
  final protectedRoleTagsByMapId = <int, List<Tag>>{};
  for (final tag in allTags) {
    final uuid = normalizeTagUuid(tag.tagUuid);
    if (uuid.isNotEmpty) {
      tagMapIdsByUuid.putIfAbsent(uuid, () => <int>{}).add(tag.mapId);
    }
    if (isProtectedBuiltinRoleTag(tag)) {
      protectedRoleTagsByMapId.putIfAbsent(tag.mapId, () => <Tag>[]).add(tag);
    }
  }
  return (
    tagMapIdsByUuid: tagMapIdsByUuid,
    protectedRoleTagsByMapId: protectedRoleTagsByMapId,
  );
}

// 带缓存按合并标签组批量读取同地图已有区域记录
Future<List<MapArea>> loadMergedTagAreasCached(
  Isar isar,
  int mapId,
  Iterable<int> memberTagIds,
  Map<String, List<MapArea>> cache,
) async {
  final result = <MapArea>[];
  for (final memberTagId in memberTagIds) {
    final cacheKey = '$mapId|$memberTagId';
    final list = cache[cacheKey] ??
        await isar.mapAreas
            .filter()
            .mapIdEqualTo(mapId)
            .tagIdEqualTo(memberTagId)
            .findAll();
    cache[cacheKey] = list;
    result.addAll(list);
  }
  return result;
}

// 比较同地图同标签同层共享区域候选的优先级（更新时间戳 > 显式决策 > UUID 精确命中）
bool shouldPreferSharedAreaCandidate({
  required PackageAreaData candidate,
  required PackageAreaData? previous,
  required String targetTagUuid,
  bool candidateHasResolution = false,
  bool previousHasResolution = false,
}) {
  if (previous == null) return true;
  if (candidate.updatedAt != previous.updatedAt) {
    return candidate.updatedAt > previous.updatedAt;
  }
  if (candidateHasResolution != previousHasResolution) {
    return candidateHasResolution;
  }
  final targetNorm = normalizeTagUuid(targetTagUuid);
  return normalizeTagUuid(candidate.tagUuid) == targetNorm &&
      normalizeTagUuid(previous.tagUuid) != targetNorm;
}

// 判断目标地图是否可领用共享标签 UUID（未被其他地图占用）
bool canAdoptIncomingSharedTagUuid(
  Map<String, Set<int>> tagMapIdsByUuid,
  String rawUuid,
  int mapId,
) {
  final owners = tagMapIdsByUuid[normalizeTagUuid(rawUuid)];
  return !(owners != null && owners.any((id) => id != mapId));
}

// 判断本地同语义标签与共享标签是否存在属性差异或可领用的新 UUID
bool isSemanticTagDifferentOrAdoptable(
  Tag semanticTag,
  PackageTagData shared, {
  required bool canAdoptSharedUuid,
}) =>
    isTagDifferent(semanticTag, shared) ||
    (canAdoptSharedUuid &&
        normalizeTagUuid(semanticTag.tagUuid) !=
            normalizeTagUuid(shared.tagUuid));

// 带缓存读取指定合并标签组在目标图层上的最新本地画区
Future<MapArea?> findLatestLocalMergedAreaOnLayer(
  Isar isar, {
  required int mapId,
  required int layerId,
  required Set<int> mergedTagIds,
  required Map<String, List<MapArea>> cache,
}) async {
  final existing = await loadMergedTagAreasCached(
    isar,
    mapId,
    mergedTagIds,
    cache,
  );
  final sameLayer =
      existing.where((a) => a.layerId == layerId).toList(growable: false);
  return sameLayer.isEmpty ? null : selectLatestMapArea(sameLayer);
}

// 解析导入收藏夹应使用的展示名称（默认收藏夹强制锁定标准名）
String resolveImportedFavoriteFolderName(
  PackageFavoriteFolderData shared,
  String normalizedNameKey, {
  String? fallbackName,
}) {
  final defaultKey =
      normalizeFolderNameKey(FavoriteFolderService.defaultFolderName);
  if (normalizedNameKey == defaultKey) {
    return FavoriteFolderService.defaultFolderName;
  }
  return shared.name.isEmpty
      ? (fallbackName ?? normalizedNameKey)
      : shared.name;
}

// 判断本地收藏夹与导入收藏夹内容是否不同
bool isFavoriteFolderContentDifferent(
  FavoriteFolder local,
  PackageFavoriteFolderData shared,
  String normalizedNameKey,
) {
  final nextName = resolveImportedFavoriteFolderName(
    shared,
    normalizedNameKey,
    fallbackName: local.name,
  );
  return local.name != nextName ||
      local.nameKey != normalizedNameKey ||
      local.sortOrder != shared.sortOrder;
}

// 判断本地爆点分组与导入爆点分组内容是否不同
bool isImpactGroupContentDifferent(
  ImpactGroup local,
  PackageImpactGroupData shared,
) =>
    local.name != shared.name ||
    local.impactXRatio != shared.impactXRatio ||
    local.impactYRatio != shared.impactYRatio;

// 解析导入道具原始 JSON 的定位与匹配核心字段
({
  String mapName,
  String layerName,
  String? importedUniqueId,
  String title,
  double xRatio,
  double yRatio,
}) parseImportedGrenadeLookupFields(
  Map<String, dynamic> rawData, {
  String fallbackMapName = '',
  String fallbackLayerName = '',
  String fallbackTitle = '',
}) {
  final rawMapName =
      readJsonString(rawData['mapName'], fallback: fallbackMapName).trim();
  final rawLayerName =
      readJsonString(rawData['layerName'], fallback: fallbackLayerName).trim();
  final rawUniqueId = readTrimmedJsonString(rawData['uniqueId']);
  return (
    mapName: rawMapName.isEmpty ? 'Unknown' : rawMapName,
    layerName: rawLayerName.isEmpty ? 'Default' : rawLayerName,
    importedUniqueId: rawUniqueId.isEmpty ? null : rawUniqueId,
    title: readJsonString(rawData['title'], fallback: fallbackTitle),
    xRatio: clampUnitRatio(readOptionalJsonDouble(rawData['x'])),
    yRatio: clampUnitRatio(readOptionalJsonDouble(rawData['y'])),
  );
}
