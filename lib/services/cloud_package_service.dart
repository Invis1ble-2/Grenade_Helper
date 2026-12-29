import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/cloud_package.dart';
import '../utils/semver_utils.dart';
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
  static final Map<String, Map<String, http.Client>> _taskKeysByUrl = {};

  @visibleForTesting
  static int get debugTrackedUrlCount => _taskKeysByUrl.length;

  @visibleForTesting
  static Set<String> debugTrackedTaskKeysForUrl(String url) =>
      Set<String>.unmodifiable(_taskKeysByUrl[url]?.keys ?? const <String>[]);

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

  static void _removeUrlTaskClient(
    String url,
    String activeKey,
    http.Client client,
  ) {
    final urlClients = _taskKeysByUrl[url];
    if (urlClients == null || !identical(urlClients[activeKey], client)) {
      return;
    }
    urlClients.remove(activeKey);
    if (urlClients.isEmpty) {
      _taskKeysByUrl.remove(url);
    }
  }

  static void _removeTaskClientReferences(
    String activeKey,
    http.Client client,
  ) {
    for (final url in _taskKeysByUrl.keys.toList()) {
      _removeUrlTaskClient(url, activeKey, client);
    }
  }

  static void cancelDownload(String urlOrTaskKey) {
    final removedByKey = _activeClients.remove(urlOrTaskKey);
    if (removedByKey != null) {
      _removeTaskClientReferences(urlOrTaskKey, removedByKey);
      removedByKey.close();
    }
    final linkedClients = _taskKeysByUrl.remove(urlOrTaskKey);
    if (linkedClients != null) {
      for (final entry in linkedClients.entries) {
        final key = entry.key;
        final expectedClient = entry.value;
        if (identical(_activeClients[key], expectedClient)) {
          _activeClients.remove(key);
        }
        expectedClient.close();
      }
    }
  }

  static Future<String?> downloadFromUrl(
    String url, {
    String? taskKey,
  }) =>
      downloadPackage(url, taskKey: taskKey);

  static Future<String?> downloadPackage(
    String url, {
    void Function(int received, int total)? onProgress,
    String? taskKey,
  }) async {
    final activeKey =
        (taskKey != null && taskKey.trim().isNotEmpty) ? taskKey.trim() : url;
    final hasDistinctTaskKey = activeKey != url;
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
      if (previousClient != null) {
        _removeTaskClientReferences(activeKey, previousClient);
        previousClient.close();
      }
      if (hasDistinctTaskKey) {
        _taskKeysByUrl.putIfAbsent(
            url, () => <String, http.Client>{})[activeKey] = client;
      }
      bool isCancelled() => !identical(_activeClients[activeKey], client);

      final response =
          await client.send(request).timeout(const Duration(seconds: 10));
      if (isCancelled()) return null;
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
      if (isCancelled()) return null;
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
      await workDir.create(recursive: true);
      if (isCancelled()) return null;
      tempPartFile = File(p.join(workDir.path, '$fileName.part'));
      sink = tempPartFile.openWrite();
      var received = 0;

      await for (final chunk
          in response.stream.timeout(const Duration(seconds: 30))) {
        if (isCancelled()) return null;
        if (received + chunk.length > _maxRemotePackageSizeBytes) {
          debugPrint('下载失败，文件超过上限');
          return null;
        }
        sink.add(chunk);
        received += chunk.length;
        onProgress?.call(received, contentLength);
        if (isCancelled()) return null;
      }
      if (isCancelled()) return null;

      await sink.flush();
      if (isCancelled()) return null;
      await sink.close();
      sink = null;
      if (isCancelled()) return null;
      if (contentLength > 0 && received < contentLength) {
        debugPrint('下载失败，文件大小不完整: $received / $contentLength');
        return null;
      }

      final targetFile = File(p.join(workDir.path, fileName));
      final targetExists = await targetFile.exists();
      if (isCancelled()) return null;
      if (targetExists) {
        await targetFile.delete();
        if (isCancelled()) return null;
      }
      await tempPartFile.rename(targetFile.path);
      if (isCancelled()) return null;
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
        await deleteFileQuietly(tempPartFile?.path);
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
        if (hasDistinctTaskKey) {
          _removeUrlTaskClient(url, activeKey, client);
        }
        client.close();
      }
    }
  }

  // 清理下载落盘文件及其独占临时子目录
  static Future<void> cleanupDownloadedFile(String? filePath) async {
    final trimmed = filePath?.trim() ?? '';
    if (trimmed.isEmpty) return;
    await deleteFileQuietly(trimmed);
    try {
      final parentDir = File(trimmed).parent;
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

  static int compareVersion(String v1, String v2) =>
      compareSemVerStrings(v1, v2);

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
