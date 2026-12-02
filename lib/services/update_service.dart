import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';

/// 应用版本更新信息
class UpdateInfo {
  final int versionCode;
  final String versionName;
  final String content;
  final String downloadUrl;
  final bool forceUpdate;

  const UpdateInfo({
    required this.versionCode,
    required this.versionName,
    required this.content,
    required this.downloadUrl,
    this.forceUpdate = false,
  });

  factory UpdateInfo.fromJson(Map<String, dynamic> json) {
    final rawVersionCode = json['versionCode'];
    final versionCode = rawVersionCode is num
        ? (rawVersionCode.isFinite ? rawVersionCode.toInt() : 0)
        : (rawVersionCode is String
            ? (int.tryParse(rawVersionCode.trim()) ?? 0)
            : 0);
    return UpdateInfo(
      versionCode: versionCode,
      versionName: json['versionName'] is String
          ? json['versionName'] as String
          : (json['versionName']?.toString() ?? ''),
      content: json['content'] is String
          ? json['content'] as String
          : (json['content']?.toString() ?? ''),
      downloadUrl: json['downloadUrl'] is String
          ? json['downloadUrl'] as String
          : (json['downloadUrl']?.toString() ?? ''),
      forceUpdate: json['forceUpdate'] == true,
    );
  }
}

/// 安装包官方与网盘下载地址配置
class DownloadLinks {
  static const Map<String, String> panLinks = {
    '百度网盘': 'https://pan.baidu.com/s/5QyKQdw4AIqxcrHgbiN6gTw',
    '夸克网盘': 'https://pan.quark.cn/s/2907fabc3738',
    '蓝奏云网盘（密码4j0g）': 'https://wwanb.lanzoum.com/b016kfxakh',
  };

  static String getOfficialUrl(String platform) =>
      'https://cdn.grenade-helper.top:8443/download/$platform';
}

/// 应用版本检查更新服务
class UpdateService {
  static const String _baseUrl = 'https://cdn.grenade-helper.top:8443';

  String get currentPlatform {
    if (Platform.isWindows) return 'windows';
    if (Platform.isAndroid) return 'android';
    if (Platform.isIOS) return 'ios';
    return 'unknown';
  }

  Future<UpdateInfo?> checkForUpdate() async {
    try {
      final platform = currentPlatform;
      if (platform == 'unknown') return null;

      final packageInfo = await PackageInfo.fromPlatform();
      final response = await http
          .get(Uri.parse('$_baseUrl/update/$platform'))
          .timeout(const Duration(seconds: 10));
      if (response.statusCode != 200) return null;

      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is! Map) return null;
      final latestInfo = UpdateInfo.fromJson(
        Map<String, dynamic>.from(decoded),
      );
      return _isNewerVersion(latestInfo.versionName, packageInfo.version)
          ? latestInfo
          : null;
    } catch (e) {
      debugPrint('Update check failed: $e');
      return null;
    }
  }

  static final RegExp _digitsOnlyRegex = RegExp(r'^\d+$');

  @visibleForTesting
  bool isNewerVersion(String latest, String current) =>
      _isNewerVersion(latest, current);

  _ParsedSemVer? _parseVersion(String version) {
    var normalized = version.trim();
    if (normalized.isEmpty) return null;
    if (normalized.startsWith('v') || normalized.startsWith('V')) {
      normalized = normalized.substring(1).trim();
    }
    final buildIndex = normalized.indexOf('+');
    if (buildIndex != -1) {
      normalized = normalized.substring(0, buildIndex);
    }
    if (normalized.isEmpty) return null;

    final dashIndex = normalized.indexOf('-');
    final String coreRaw;
    final List<String> prereleaseParts;
    if (dashIndex != -1) {
      coreRaw = normalized.substring(0, dashIndex);
      final preRaw = normalized.substring(dashIndex + 1);
      if (preRaw.isEmpty) return null;
      prereleaseParts = preRaw.split('.');
      if (prereleaseParts.any((part) => part.isEmpty)) return null;
    } else {
      coreRaw = normalized;
      prereleaseParts = const [];
    }

    if (coreRaw.isEmpty) return null;
    final coreParts = <int>[];
    for (final part in coreRaw.split('.')) {
      if (!_digitsOnlyRegex.hasMatch(part)) return null;
      final parsed = int.tryParse(part);
      if (parsed == null) return null;
      coreParts.add(parsed);
    }
    return _ParsedSemVer(coreParts, prereleaseParts);
  }

  bool _isNewerVersion(String latest, String current) {
    final latestParsed = _parseVersion(latest);
    final currentParsed = _parseVersion(current);
    if (latestParsed == null || currentParsed == null) return false;
    return _compareParsedSemVer(latestParsed, currentParsed) > 0;
  }

  static int _compareParsedSemVer(_ParsedSemVer a, _ParsedSemVer b) {
    final maxCoreLen = a.coreParts.length > b.coreParts.length
        ? a.coreParts.length
        : b.coreParts.length;
    for (var i = 0; i < maxCoreLen; i++) {
      final aVal = i < a.coreParts.length ? a.coreParts[i] : 0;
      final bVal = i < b.coreParts.length ? b.coreParts[i] : 0;
      if (aVal != bVal) return aVal.compareTo(bVal);
    }

    final aPre = a.prereleaseParts;
    final bPre = b.prereleaseParts;
    if (aPre.isEmpty && bPre.isEmpty) return 0;
    if (aPre.isEmpty) return 1;
    if (bPre.isEmpty) return -1;

    final minPreLen = aPre.length < bPre.length ? aPre.length : bPre.length;
    for (var i = 0; i < minPreLen; i++) {
      final segA = aPre[i];
      final segB = bPre[i];
      final isNumA = _digitsOnlyRegex.hasMatch(segA);
      final isNumB = _digitsOnlyRegex.hasMatch(segB);
      if (isNumA && isNumB) {
        final cmp = BigInt.parse(segA).compareTo(BigInt.parse(segB));
        if (cmp != 0) return cmp;
      } else if (isNumA != isNumB) {
        return isNumA ? -1 : 1;
      } else {
        final cmp = segA.compareTo(segB);
        if (cmp != 0) return cmp;
      }
    }
    return aPre.length.compareTo(bPre.length);
  }
}

class _ParsedSemVer {
  final List<int> coreParts;
  final List<String> prereleaseParts;

  const _ParsedSemVer(this.coreParts, this.prereleaseParts);
}
