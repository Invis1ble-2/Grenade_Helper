import 'package:isar_community/isar.dart';

import '../../models.dart';
import '../../models/tag.dart';
import '../tag_uuid_service.dart';

final RegExp _mapIconKeyRegex = RegExp(
  r'assets[\\/]+icons[\\/]+(.+?)_icon\.svg$',
  caseSensitive: false,
);

// 从内置地图图标路径中提取小写地图标识 key
String? extractMapIconKey(String? iconPath) {
  if (iconPath == null || iconPath.isEmpty) return null;
  final match = _mapIconKeyRegex.firstMatch(iconPath.trim());
  final key = match?.group(1)?.trim();
  return (key == null || key.isEmpty) ? null : key.toLowerCase();
}

/// 按地图名与图标路径提取稳定 key 解析预设表。
T? resolveMapPreset<T>(GameMap map, Map<String, T> presets) {
  final lowerName = map.name.trim().toLowerCase();
  if (presets.containsKey(lowerName)) {
    return presets[lowerName];
  }

  final iconKey = extractMapIconKey(map.iconPath);
  if (iconKey != null && presets.containsKey(iconKey)) {
    return presets[iconKey];
  }

  final normalized = lowerName.replaceAll(RegExp(r'[^a-z0-9]+'), '');
  return presets[normalized];
}

// 校验指定地图与维度下标签名称非空且不重名
Future<void> ensureUniqueDimensionTagName(
  Isar isar, {
  required int mapId,
  required int dimension,
  required String name,
  int? excludingTagId,
  required String emptyErrorMessage,
}) async {
  final trimmed = name.trim();
  if (trimmed.isEmpty) {
    throw StateError(emptyErrorMessage);
  }
  if (!isar.isOpen) return;
  final targetKey = normalizeTagName(trimmed);
  final sameDimensionTags = await isar.tags
      .filter()
      .mapIdEqualTo(mapId)
      .dimensionEqualTo(dimension)
      .findAll();
  final conflict = sameDimensionTags.any((item) {
    if (excludingTagId != null && item.id == excludingTagId) return false;
    return normalizeTagName(item.name) == targetKey;
  });
  if (conflict) {
    throw StateError('当前分组下已存在同名标签');
  }
}

String normalizeTagUuid(String value) => value.trim().toLowerCase();

String normalizeTagName(String value) => TagUuidService.normalizeName(value);

String buildSystemTagKey(int dimension, String name) =>
    '$dimension|${normalizeTagName(name)}';

String extractPathFileName(String path) {
  final normalized = path.trim().replaceAll('\\', '/');
  if (normalized.isEmpty || normalized.endsWith('/')) return '';
  return normalized.split('/').last.trim();
}

String stripFileExtension(String fileName) {
  final dot = fileName.lastIndexOf('.');
  if (dot <= 0) return fileName;
  return fileName.substring(0, dot);
}
