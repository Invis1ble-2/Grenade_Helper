import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/cloud_package.dart';
import 'data/package_sync_helpers.dart';

/// 云端道具包下载与索引服务
class CloudPackageService {
  static const int _maxRemotePackageSizeBytes = 1024 * 1024 * 1024;
  static const String kGitHubIndexUrl =
      'https://raw.githubusercontent.com/Invis1ble-2/grenades_repo/main/';
  static const String kCDNIndexUrl =
      'https://ghproxy.grenade-helper.top/https://raw.githubusercontent.com/Invis1ble-2/grenades_repo/main/';
  static const String _lastImportedKey = 'cloud_package_last_imported';
  static const String _userAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36';

  static String kIndexBaseUrl = kGitHubIndexUrl;
  static bool _useCDN = false;
  static int _downloadSeq = 0;
  static final Map<String, http.Client> _activeClients = {};
  static final Map<String, Set<String>> _taskKeysByUrl = {};

  static bool get isUsingCDN => _useCDN;

  static Future<CloudPackageIndex?> fetchIndex() async {
    try {
      final response = await http
          .get(Uri.parse('${kIndexBaseUrl}index.json'))
          .timeout(const Duration(seconds: 15));
      if (response.statusCode == 200) {
        final decoded = jsonDecode(utf8.decode(response.bodyBytes));
        if (decoded is! Map) return null;
        return CloudPackageIndex.fromJson(Map<String, dynamic>.from(decoded));
      }
    } catch (e) {
      debugPrint('获取索引失败: $e');
    }
    return null;
  }

  static void switchSource(bool useCDN) {
    _useCDN = useCDN;
    kIndexBaseUrl = useCDN ? kCDNIndexUrl : kGitHubIndexUrl;
  }

  static void cancelDownload(String urlOrTaskKey) {
    _activeClients.remove(urlOrTaskKey)?.close();
    final linkedKeys = _taskKeysByUrl.remove(urlOrTaskKey);
    if (linkedKeys != null) {
      for (final key in linkedKeys) {
        _activeClients.remove(key)?.close();
      }
    }
  }

  static Future<String?> downloadPackage(
    String url, {
    void Function(int received, int total)? onProgress,
    String? taskKey,
  }) {
    return _downloadFromUrl(
      url,
      onProgress: onProgress,
      taskKey: taskKey,
    );
  }

  static Future<String?> downloadFromUrl(
    String url, {
    String? taskKey,
  }) =>
      _downloadFromUrl(url, taskKey: taskKey);

  static Future<String?> _downloadFromUrl(
    String url, {
    void Function(int received, int total)? onProgress,
    String? taskKey,
  }) async {
    final activeKey =
        (taskKey != null && taskKey.trim().isNotEmpty) ? taskKey.trim() : url;
    http.Client? client;
    IOSink? sink;
    Directory? workDir;
    File? tempPartFile;
    var succeeded = false;
    try {
      debugPrint('正在下载: $url');
      final request = http.Request('GET', Uri.parse(url))
        ..headers['User-Agent'] = _userAgent;

      client = http.Client();
      final previousClient = _activeClients[activeKey];
      _activeClients[activeKey] = client;
      previousClient?.close();
      if (activeKey != url) {
        _taskKeysByUrl.putIfAbsent(url, () => <String>{}).add(activeKey);
      }

      final response =
          await client.send(request).timeout(const Duration(seconds: 10));
      debugPrint('响应状态码: ${response.statusCode}');
      if (response.statusCode != 200) {
        debugPrint('下载失败，状态码: ${response.statusCode}');
        return null;
      }

      final contentLength = response.contentLength ?? 0;
      if (contentLength > _maxRemotePackageSizeBytes) {
        debugPrint('下载失败，文件超过上限');
        return null;
      }

      final tempDir = await getTemporaryDirectory();
      final parsedUri = Uri.tryParse(url);
      final rawSegment = parsedUri != null && parsedUri.pathSegments.isNotEmpty
          ? parsedUri.pathSegments.last
          : '';
      final fileName = sanitizePackageFileName(
        rawSegment,
        fallbackFileName: 'package.cs2pkg',
      );
      final uniqueDirName =
          '.dl_${DateTime.now().microsecondsSinceEpoch}_${++_downloadSeq}';
      workDir = Directory(p.join(tempDir.path, uniqueDirName));
      if (!await workDir.exists()) {
        await workDir.create(recursive: true);
      }
      tempPartFile = File(p.join(workDir.path, '$fileName.part'));
      sink = tempPartFile.openWrite();
      var received = 0;

      await for (final chunk
          in response.stream.timeout(const Duration(seconds: 30))) {
        if (received + chunk.length > _maxRemotePackageSizeBytes) {
          debugPrint('下载失败，文件超过上限');
          return null;
        }
        sink.add(chunk);
        received += chunk.length;
        onProgress?.call(received, contentLength);
      }

      await sink.flush();
      await sink.close();
      sink = null;
      if (contentLength > 0 && received < contentLength) {
        debugPrint('下载失败，文件大小不完整: $received / $contentLength');
        return null;
      }

      final targetFile = File(p.join(workDir.path, fileName));
      if (await targetFile.exists()) {
        await targetFile.delete();
      }
      await tempPartFile.rename(targetFile.path);
      succeeded = true;
      return targetFile.path;
    } catch (e) {
      debugPrint('下载失败 ($url): $e');
      return null;
    } finally {
      if (sink != null) {
        try {
          await sink.close();
        } catch (_) {}
      }
      if (!succeeded) {
        if (tempPartFile != null) {
          try {
            if (await tempPartFile.exists()) {
              await tempPartFile.delete();
            }
          } catch (_) {}
        }
        if (workDir != null) {
          try {
            if (await workDir.exists()) {
              await workDir.delete(recursive: true);
            }
          } catch (_) {}
        }
      }
      if (client != null) {
        if (identical(_activeClients[activeKey], client)) {
          _activeClients.remove(activeKey);
        }
        if (activeKey != url) {
          final urlKeys = _taskKeysByUrl[url];
          if (urlKeys != null) {
            urlKeys.remove(activeKey);
            if (urlKeys.isEmpty) {
              _taskKeysByUrl.remove(url);
            }
          }
        }
        client.close();
      }
    }
  }

  // 清理下载落盘文件及其独占临时子目录
  static Future<void> cleanupDownloadedFile(String? filePath) async {
    final trimmed = filePath?.trim() ?? '';
    if (trimmed.isEmpty) return;
    final file = File(trimmed);
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
    try {
      final parentDir = file.parent;
      if (p.basename(parentDir.path).startsWith('.dl_') &&
          await parentDir.exists() &&
          await parentDir.list().isEmpty) {
        await parentDir.delete();
      }
    } catch (_) {}
  }

  static Future<bool> isPackageUpToDate(
    String packageId,
    String version,
  ) async {
    final lastImportedVersion = await getLastImportedVersion(packageId);
    if (lastImportedVersion == null) return false;
    return compareVersion(lastImportedVersion, version) >= 0;
  }

  static int compareVersion(String v1, String v2) {
    final parts1 =
        v1.split('.').map((e) => int.tryParse(e) ?? 0).toList(growable: false);
    final parts2 =
        v2.split('.').map((e) => int.tryParse(e) ?? 0).toList(growable: false);
    final maxLen =
        parts1.length > parts2.length ? parts1.length : parts2.length;
    for (var i = 0; i < maxLen; i++) {
      final p1 = i < parts1.length ? parts1[i] : 0;
      final p2 = i < parts2.length ? parts2[i] : 0;
      if (p1 != p2) return p1 > p2 ? 1 : -1;
    }
    return 0;
  }

  static Future<void> markPackageImported(
    String packageId,
    String version,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('$_lastImportedKey:$packageId', version);
  }

  static Future<String?> getLastImportedVersion(String packageId) async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString('$_lastImportedKey:$packageId');
  }

  static List<CloudPackage> filterByMap(
    List<CloudPackage> packages,
    String? mapFilter,
  ) {
    if (mapFilter == null || mapFilter == 'all') return packages;
    return packages.where((p) => p.map == null || p.map == mapFilter).toList();
  }

  static List<String> getAvailableMaps(List<CloudPackage> packages) {
    final maps = <String>{
      for (final p in packages)
        if (p.map != null && p.map!.isNotEmpty) p.map!,
    };
    return maps.toList()..sort();
  }
}
