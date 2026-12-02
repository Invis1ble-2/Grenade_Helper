import 'package:flutter/foundation.dart';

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
    final json = Map<String, dynamic>.from(raw);
    final id = _readNonEmptyString(json['id']);
    final name = _readNonEmptyString(json['name']);
    final url = _readValidHttpUrl(json['url']);
    if (id == null || name == null || url == null) return null;

    return CloudPackage(
      id: id,
      name: name,
      description: _readStringOrDefault(json['description'], ''),
      author: _readStringOrDefault(json['author'], '未知'),
      map: _readTrimmedNullableString(json['map']),
      version: _readStringOrDefault(json['version'], '1.0.0'),
      updated: _readStringOrDefault(json['updated'], ''),
      url: url,
      cdnUrl: _readValidHttpUrl(json['cdnUrl']),
    );
  }

  static String? _readNonEmptyString(dynamic value) {
    if (value is! String) return null;
    return value.trim().isEmpty ? null : value;
  }

  static String _readStringOrDefault(dynamic value, String defaultValue) {
    return value is String ? value : defaultValue;
  }

  static String? _readTrimmedNullableString(dynamic value) {
    if (value is! String) return null;
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  static String? _readValidHttpUrl(dynamic value) {
    if (value is! String) return null;
    final trimmed = value.trim();
    if (trimmed.isEmpty) return null;
    final uri = Uri.tryParse(trimmed);
    if (uri == null || uri.host.isEmpty) return null;
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return null;
    return trimmed;
  }

  /// 启用加速且存在有效 CDN 链接时优先返回加速地址
  String getDownloadUrl(bool useCDN) {
    if (useCDN) {
      final candidate = _readValidHttpUrl(cdnUrl);
      if (candidate != null) {
        return candidate;
      }
    }
    return _readValidHttpUrl(url) ?? url.trim();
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
    final sources = <String>[];
    if (rawSources is List) {
      for (final item in rawSources) {
        if (item is String) sources.add(item);
      }
    }
    final packages = <CloudPackage>[];
    if (rawPackages is List) {
      for (final item in rawPackages) {
        final pkg = CloudPackage.tryFromJson(item);
        if (pkg != null) packages.add(pkg);
      }
    }
    final rawVersion = json['version'];
    final rawUpdated = json['updated'];
    return CloudPackageIndex(
      version: rawVersion is num ? rawVersion.toInt() : 1,
      updated: rawUpdated is String ? rawUpdated : null,
      sources: List<String>.unmodifiable(sources),
      packages: List<CloudPackage>.unmodifiable(packages),
    );
  }
}
