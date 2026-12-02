import 'package:uuid/uuid.dart';

class TagUuidService {
  static const Uuid _uuid = Uuid();

  // 固定命名空间，确保跨设备为系统标签生成一致的 UUID v5。
  static const String _systemTagNamespace =
      '4f5b6f2c-2d6d-4cb0-8f4a-8b7a76f5a5b1';

  static String newRandomUuid() => _uuid.v4();

  static String buildSystemTagUuid({
    required String mapName,
    String? mapIconPath,
    required int dimension,
    required String tagName,
  }) {
    final mapKey = _resolveMapKey(mapName: mapName, mapIconPath: mapIconPath);
    final normalizedTagName = _normalize(tagName);
    final seed =
        'grenade_helper.system_tag|$mapKey|$dimension|$normalizedTagName';
    return _uuid.v5(_systemTagNamespace, seed);
  }

  static String _resolveMapKey({
    required String mapName,
    String? mapIconPath,
  }) {
    final iconPath = mapIconPath ?? '';
    final match = RegExp(
      r'assets[\\/]+icons[\\/]+(.+?)_icon\.svg$',
      caseSensitive: false,
    ).firstMatch(iconPath);
    if (match != null && match.groupCount >= 1) {
      final key = _normalize(match.group(1) ?? '');
      if (key.isNotEmpty) return key;
    }
    return _normalize(mapName);
  }

  static String normalizeName(String value) {
    final buffer = StringBuffer();
    for (final codeUnit in value.codeUnits) {
      if (codeUnit == 0x3000) {
        buffer.writeCharCode(0x20);
      } else if (codeUnit >= 0xFF01 && codeUnit <= 0xFF5E) {
        buffer.writeCharCode(codeUnit - 0xFEE0);
      } else {
        buffer.writeCharCode(codeUnit);
      }
    }
    return buffer
        .toString()
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim()
        .toLowerCase();
  }

  static String _normalize(String value) => normalizeName(value);
}
