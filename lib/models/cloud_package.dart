import 'package:flutter/foundation.dart';

// 校验并返回去首尾空白的合法 http/https URL，非法返回 null
String? tryNormalizeHttpUrl(dynamic value) {
  if (value is! String) return null;
  final trimmed = value.trim();
  if (trimmed.isEmpty) return null;
  final uri = Uri.tryParse(trimmed);
  if (uri == null || uri.host.isEmpty) return null;
  return (uri.scheme == 'http' || uri.scheme == 'https') ? trimmed : null;
}

/// 云端道具包模型
@immutable
class CloudPackage {
  final String id;
  final String name;
  final String description;
  final String author;

  /// 适用地图标识，null 表示全图通用
  final String? map;
  final String version;
  final String updated;
  final String url;

  /// 可选的 CDN 加速下载地址
  final String? cdnUrl;

  const CloudPackage({
    required this.id,
    required this.name,
    required this.description,
    required this.author,
    this.map,
    required this.version,
    required this.updated,
    required this.url,
    this.cdnUrl,
  });

  factory CloudPackage.fromJson(Map<String, dynamic> json) {
    final parsed = tryFromJson(json);
    if (parsed == null) {
      throw const FormatException('Invalid CloudPackage payload');
    }
    return parsed;
  }

  static CloudPackage? tryFromJson(dynamic raw) {
    if (raw is! Map) return null;
    final id = _readNonEmptyString(raw['id']);
    final name = _readNonEmptyString(raw['name']);
    final url = tryNormalizeHttpUrl(raw['url']);
    if (id == null || name == null || url == null) return null;

    return CloudPackage(
      id: id,
      name: name,
      description: _readStringOrDefault(raw['description'], ''),
      author: _readStringOrDefault(raw['author'], '未知'),
      map: _readTrimmedNullableString(raw['map']),
      version: _readStringOrDefault(raw['version'], '1.0.0'),
      updated: _readStringOrDefault(raw['updated'], ''),
      url: url,
      cdnUrl: tryNormalizeHttpUrl(raw['cdnUrl']),
    );
  }

  static String? _readNonEmptyString(dynamic value) =>
      _readTrimmedNullableString(value) == null ? null : value as String;

  static String _readStringOrDefault(dynamic value, String defaultValue) {
    return value is String ? value : defaultValue;
  }

  static String? _readTrimmedNullableString(dynamic value) {
    if (value is! String) return null;
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  /// 启用加速且存在有效 CDN 链接时优先返回加速地址
  String getDownloadUrl(bool useCDN) {
    if (useCDN) {
      final candidate = tryNormalizeHttpUrl(cdnUrl);
      if (candidate != null) {
        return candidate;
      }
    }
    return tryNormalizeHttpUrl(url) ?? url.trim();
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'description': description,
        'author': author,
        'map': map,
        'version': version,
        'updated': updated,
        'url': url,
        if (cdnUrl != null) 'cdnUrl': cdnUrl,
      };
}

/// 云端仓库索引模型
@immutable
class CloudPackageIndex {
  final int version;
  final String? updated;

  /// 贡献者索引 JSON 文件路径列表
  final List<String> sources;
  final List<CloudPackage> packages;

  const CloudPackageIndex({
    required this.version,
    this.updated,
    this.sources = const [],
    required this.packages,
  });

  factory CloudPackageIndex.fromJson(Map<String, dynamic> json) {
    final rawSources = json['sources'];
    final rawPackages = json['packages'];
    final rawVersion = json['version'];
    final rawUpdated = json['updated'];
    return CloudPackageIndex(
      version: rawVersion is num ? rawVersion.toInt() : 1,
      updated: rawUpdated is String ? rawUpdated : null,
      sources: rawSources is List
          ? List<String>.unmodifiable(rawSources.whereType<String>())
          : const [],
      packages: rawPackages is List
          ? List<CloudPackage>.unmodifiable(
              rawPackages
                  .map(CloudPackage.tryFromJson)
                  .whereType<CloudPackage>(),
            )
          : const [],
    );
  }
}
