import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

// 基于当前 Zone 唤醒的异步互斥锁，避免跨测试用例 Zone 残留挂起
class _AsyncSerialLock {
  bool _busy = false;
  final List<({Completer<void> completer, Zone zone})> _waiters = [];

  Future<T> run<T>(Future<T> Function() action) async {
    if (_busy) {
      final waiter = (completer: Completer<void>(), zone: Zone.current);
      _waiters.add(waiter);
      await waiter.completer.future;
    } else {
      _busy = true;
    }
    try {
      return await action();
    } finally {
      if (_waiters.isEmpty) {
        _busy = false;
      } else {
        final next = _waiters.removeAt(0);
        next.zone.run(next.completer.complete);
      }
    }
  }
}

class DesktopSettingsStorage {
  static const String _customPathFileName = 'custom_data_path.txt';
  static const String _settingsFileName = 'settings.json';
  static const Set<String> _ignoredMigrationEntries = {
    'flutter_assets',
    'icudtl.dat',
    'lock',
    'default.isar-lck',
    'default.isar.lock',
  };

  static const JsonEncoder _prettyJsonEncoder = JsonEncoder.withIndent('  ');
  static final _AsyncSerialLock _settingsIoLock = _AsyncSerialLock();
  static final _AsyncSerialLock _customDataPathIoLock = _AsyncSerialLock();

  static Future<T> _enqueueIo<T>(Future<T> Function() action) =>
      _settingsIoLock.run(action);

  static Future<T> _enqueueCustomDataPathIo<T>(Future<T> Function() action) =>
      _customDataPathIoLock.run(action);

  static Future<void> _writeTextAtomically(
    File targetFile,
    String content,
  ) async {
    if (!await targetFile.parent.exists()) {
      await targetFile.parent.create(recursive: true);
    }
    final tmpFile = File('${targetFile.path}.tmp');
    await tmpFile.writeAsString(content, flush: true);
    try {
      await tmpFile.rename(targetFile.path);
    } catch (_) {
      // Windows 目标被占用或覆盖受阻时回退直接覆写并清理临时文件
      try {
        await targetFile.writeAsString(content, flush: true);
      } finally {
        if (await tmpFile.exists()) {
          try {
            await tmpFile.delete();
          } catch (_) {}
        }
      }
    }
  }

  static Future<Map<String, dynamic>> loadSettingsFile(File file) {
    return _enqueueIo(() async {
      try {
        if (await file.exists()) {
          final content = await file.readAsString();
          if (content.isNotEmpty) {
            final decoded = jsonDecode(content);
            if (decoded is Map<String, dynamic>) {
              debugPrint(
                  '[Settings] Loaded ${decoded.length} settings from file');
              return decoded;
            }
            if (decoded is Map) {
              final normalized = Map<String, dynamic>.from(decoded);
              debugPrint(
                  '[Settings] Loaded ${normalized.length} settings from file');
              return normalized;
            }
          }
        }
      } catch (e) {
        debugPrint('[Settings] Error loading settings from file: $e');
      }
      return {};
    });
  }

  /// 读文件最新内容并合并写入，避免并发保存相互覆盖。
  static Future<Map<String, dynamic>?> saveSettingsEntries(
    File file,
    Map<String, dynamic> updates,
  ) {
    return _enqueueIo(() async {
      try {
        Map<String, dynamic> fileData = {};
        if (await file.exists()) {
          final content = await file.readAsString();
          if (content.isNotEmpty) {
            try {
              final decoded = jsonDecode(content);
              if (decoded is Map<String, dynamic>) {
                fileData = decoded;
              } else if (decoded is Map) {
                fileData = Map<String, dynamic>.from(decoded);
              }
            } catch (_) {}
          }
        }

        final nextCache = Map<String, dynamic>.from(fileData);
        for (final entry in updates.entries) {
          if (entry.value == null) {
            fileData.remove(entry.key);
            nextCache.remove(entry.key);
          } else {
            fileData[entry.key] = entry.value;
            nextCache[entry.key] = entry.value;
          }
        }

        final encoded = _prettyJsonEncoder.convert(fileData);
        await _writeTextAtomically(file, encoded);
        return nextCache;
      } catch (e) {
        debugPrint('[Settings] Error saving values to file: $e');
        return null;
      }
    });
  }

  static Future<void> migrateFromSharedPreferences({
    required Map<String, dynamic> cache,
    required File? settingsFile,
    required Map<String, dynamic Function(SharedPreferences)> readers,
  }) async {
    if (cache.isNotEmpty || settingsFile == null) return;

    try {
      final prefs = await SharedPreferences.getInstance();
      var migrated = false;
      for (final entry in readers.entries) {
        if (prefs.containsKey(entry.key)) {
          cache[entry.key] = entry.value(prefs);
          migrated = true;
        }
      }

      if (migrated) {
        await saveSettingsEntries(settingsFile, cache);
        debugPrint(
            '[Settings] Migrated settings from SharedPreferences to file');
      }
    } catch (e) {
      debugPrint('[Settings] Error migrating from SharedPreferences: $e');
    }
  }

  static Future<String> getDefaultDataPath() async {
    final directory = await getApplicationSupportDirectory();
    return path.join(directory.path, 'data');
  }

  static Future<String?> readCustomDataPathFromConfigFile() {
    return _enqueueCustomDataPathIo(() async {
      try {
        final appSupport = await getApplicationSupportDirectory();
        final configFile =
            File(path.join(appSupport.path, _customPathFileName));
        if (!await configFile.exists()) return null;
        final customPath = (await configFile.readAsString()).trim();
        return customPath.isEmpty ? null : customPath;
      } catch (e) {
        debugPrint('[Settings] Error reading custom_data_path.txt: $e');
        return null;
      }
    });
  }

  static Future<void> writeCustomDataPathToConfigFile(String? customPath) {
    // 桌面端启动前通过该独立文件定位数据目录。
    return _enqueueCustomDataPathIo(() async {
      try {
        final appSupport = await getApplicationSupportDirectory();
        final configFile =
            File(path.join(appSupport.path, _customPathFileName));
        if (customPath == null) {
          if (await configFile.exists()) {
            await configFile.delete();
          }
        } else {
          await _writeTextAtomically(configFile, customPath);
        }
      } catch (e) {
        debugPrint('[Settings] Error updating legacy config file: $e');
      }
    });
  }

  static Future<String> getDataPathBeforeInit() async {
    final customPath = await readCustomDataPathFromConfigFile();
    debugPrint('[Settings] getDataPathBeforeInit - customPath: $customPath');
    if (customPath != null && customPath.isNotEmpty) {
      return customPath;
    }

    final targetDir = await getDefaultDataPath();
    // 仅在新目录尚无数据时迁移旧版 exe 同级 data 目录。
    try {
      final newDir = Directory(targetDir);
      if (!newDir.existsSync() ||
          (newDir.listSync().isEmpty &&
              !File(path.join(targetDir, 'lock')).existsSync())) {
        final appRoot = Directory(Platform.resolvedExecutable).parent.path;
        final oldPath = path.join(appRoot, 'data');
        final legacyDbFile = File(path.join(oldPath, 'default.isar'));
        if (legacyDbFile.existsSync()) {
          debugPrint(
              '[Settings] Detecting legacy data at: $oldPath, migrating...');
          await moveData(oldPath, targetDir);
          debugPrint('[Settings] Legacy data migration completed.');
        }
      }
    } catch (e) {
      debugPrint('[Settings] Error checking legacy migration: $e');
    }
    return targetDir;
  }

  static Future<void> migrateLegacySettingsFileToDataDir(
    File? settingsFile,
  ) async {
    if (settingsFile == null) return;
    try {
      if (await settingsFile.exists()) return;
      final appSupport = await getApplicationSupportDirectory();
      final legacyFile = File(path.join(appSupport.path, _settingsFileName));
      if (!await legacyFile.exists()) return;
      if (path.equals(legacyFile.path, settingsFile.path)) return;
      await legacyFile.copy(settingsFile.path);
      debugPrint('[Settings] Migrated legacy settings.json to data directory');
    } catch (e) {
      debugPrint('[Settings] Error migrating legacy settings.json: $e');
    }
  }

  static Future<void> copyDirectory(
    Directory source,
    Directory destination, {
    Set<String> excludedRootEntries = const {},
  }) =>
      _copyDirectoryInternal(
        source,
        destination,
        excludedRootEntries: excludedRootEntries,
        isRoot: true,
      );

  static Future<void> _copyDirectoryInternal(
    Directory source,
    Directory destination, {
    Set<String> excludedRootEntries = const {},
    required bool isRoot,
  }) async {
    if (!destination.existsSync()) {
      await destination.create(recursive: true);
    }

    final excludedNames =
        excludedRootEntries.map((name) => name.trim().toLowerCase()).toSet();

    await for (final entity in source.list(recursive: false)) {
      final baseName = path.basename(entity.path);
      final lowerName = baseName.toLowerCase();
      if (_ignoredMigrationEntries.contains(lowerName) ||
          lowerName.endsWith('.tmp') ||
          excludedNames.contains(lowerName)) {
        continue;
      }
      final targetPath = path.join(destination.absolute.path, baseName);
      if (entity is Directory) {
        await _copyDirectoryInternal(
          entity,
          Directory(targetPath),
          isRoot: false,
        );
      } else if (entity is File) {
        if (isRoot && lowerName == _settingsFileName) {
          await _enqueueIo(() => _copyFileSafely(entity, File(targetPath)));
        } else {
          await _copyFileSafely(entity, File(targetPath));
        }
      }
    }
  }

  static Future<void> _copyFileSafely(
    File sourceFile,
    File targetFile,
  ) async {
    final existedBefore = await targetFile.exists();
    try {
      await sourceFile.copy(targetFile.path);
    } catch (_) {
      if (!existedBefore && await targetFile.exists()) {
        try {
          await targetFile.delete();
        } catch (_) {}
      }
      rethrow;
    }
  }

  static Future<void> _copyActiveIsarSafely(
    Isar activeIsar,
    String targetDbPath,
  ) async {
    final targetFile = File(targetDbPath);
    final backupFile = File('$targetDbPath.migrating.bak');
    final tempFile = File('$targetDbPath.migrating.tmp');
    final existedBefore = await targetFile.exists();

    if (await tempFile.exists()) {
      await tempFile.delete();
    }
    if (await backupFile.exists()) {
      await backupFile.delete();
    }

    try {
      await activeIsar.copyToFile(tempFile.path);
      if (existedBefore && await targetFile.exists()) {
        await targetFile.rename(backupFile.path);
      }
      await tempFile.rename(targetFile.path);
      if (await backupFile.exists()) {
        try {
          await backupFile.delete();
        } catch (_) {}
      }
    } catch (_) {
      // 失败时清理新建半截文件，若原本存在旧文件则尽量回滚恢复
      if (await tempFile.exists()) {
        try {
          await tempFile.delete();
        } catch (_) {}
      }
      if (!existedBefore && await targetFile.exists()) {
        try {
          await targetFile.delete();
        } catch (_) {}
      } else if (existedBefore &&
          !await targetFile.exists() &&
          await backupFile.exists()) {
        try {
          await backupFile.rename(targetFile.path);
        } catch (_) {}
      }
      rethrow;
    }
  }

  static String _normalizeComparePath(String rawPath) {
    final normalized = path.normalize(Directory(rawPath.trim()).absolute.path);
    return Platform.isWindows ? normalized.toLowerCase() : normalized;
  }

  static Future<void> moveData(
    String fromPath,
    String toPath, {
    Isar? activeIsar,
  }) async {
    final fromNorm = _normalizeComparePath(fromPath);
    final toNorm = _normalizeComparePath(toPath);
    if (fromNorm == toNorm) return;
    if (path.isWithin(fromNorm, toNorm) || path.isWithin(toNorm, fromNorm)) {
      throw StateError('目标目录不能与源数据目录互相包含');
    }

    final sourceDir = Directory(fromPath);
    if (!sourceDir.existsSync()) return;

    final targetDir = Directory(toPath);
    if (!targetDir.existsSync()) {
      await targetDir.create(recursive: true);
    }

    final activeDir = activeIsar?.directory?.trim();
    final useActiveIsarSnapshot = activeIsar != null &&
        activeIsar.isOpen &&
        activeDir != null &&
        activeDir.isNotEmpty &&
        _normalizeComparePath(activeDir) == fromNorm;
    final activeDbFileName =
        useActiveIsarSnapshot ? '${activeIsar.name}.isar' : null;

    debugPrint('[Settings] Copying data from $fromPath to $toPath');
    // 活跃数据库跳过裸拷，改用 Isar.copyToFile 热备份避免锁冲突与损坏
    await copyDirectory(
      sourceDir,
      targetDir,
      excludedRootEntries:
          activeDbFileName != null ? {activeDbFileName} : const {},
    );

    if (useActiveIsarSnapshot && activeDbFileName != null) {
      final sourceDbFile = File(path.join(sourceDir.path, activeDbFileName));
      if (await sourceDbFile.exists()) {
        await _copyActiveIsarSafely(
          activeIsar,
          path.join(targetDir.absolute.path, activeDbFileName),
        );
      }
    }
  }
}
