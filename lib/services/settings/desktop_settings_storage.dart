import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../map_management_service.dart';

// 在根 Zone 串行调度文件锁并回传结果到调用方 Zone，避免 FakeAsync 退出导致队列永久卡死
class _AsyncSerialLock {
  Future<void> _tail = Future<void>.value();

  Future<T> run<T>(Future<T> Function() action) {
    final callerZone = Zone.current;
    final resultCompleter = Completer<T>();
    Zone.root.run(() {
      final prev = _tail;
      final stepCompleter = Completer<void>();
      _tail = stepCompleter.future;
      prev.whenComplete(() {
        Future<T>.sync(action).then(
          (value) {
            callerZone.run(() {
              if (!resultCompleter.isCompleted) {
                resultCompleter.complete(value);
              }
            });
          },
          onError: (Object error, StackTrace stackTrace) {
            callerZone.run(() {
              if (!resultCompleter.isCompleted) {
                resultCompleter.completeError(error, stackTrace);
              }
            });
          },
        ).whenComplete(() {
          if (!stepCompleter.isCompleted) {
            stepCompleter.complete();
          }
        });
      });
    });
    return resultCompleter.future;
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

  @visibleForTesting
  static String? debugLegacyAppRootOverride;

  @visibleForTesting
  static Future<void> Function(String fromPath, String toPath)?
      debugLegacyMoveDataOverride;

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

  static Future<Map<String, dynamic>> saveSettingsEntries(
    File file,
    Map<String, dynamic> updates,
  ) {
    return _enqueueIo(() async {
      try {
        Map<String, dynamic> fileData = {};
        if (await file.exists()) {
          final bytes = await file.readAsBytes();
          if (bytes.isNotEmpty) {
            try {
              final content = utf8.decode(bytes);
              if (content.trim().isNotEmpty) {
                final decoded = jsonDecode(content);
                if (decoded is Map<String, dynamic>) {
                  fileData = decoded;
                } else if (decoded is Map) {
                  fileData = Map<String, dynamic>.from(decoded);
                } else {
                  throw const FormatException(
                      'Settings root must be a JSON object');
                }
              }
            } on FormatException catch (e) {
              // 损坏配置先备份再覆写，避免历史配置与热键静默丢失
              final backupPath =
                  '${file.path}.corrupted.${DateTime.now().microsecondsSinceEpoch}';
              await file.copy(backupPath);
              debugPrint(
                  '[Settings] Backed up corrupted settings.json to $backupPath: $e');
            }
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
        rethrow;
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
        if (!prefs.containsKey(entry.key)) continue;
        try {
          final value = entry.value(prefs);
          if (value != null) {
            cache[entry.key] = value;
            migrated = true;
          }
        } catch (e) {
          debugPrint(
              '[Settings] Skipping invalid migrated key ${entry.key}: $e');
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
        rethrow;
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
    final newDir = Directory(targetDir);
    final newDirExists = await newDir.exists();
    final hasLock =
        newDirExists && await File(path.join(targetDir, 'lock')).exists();
    final isNewDirEmpty = !newDirExists ||
        (!hasLock && await newDir.list(followLinks: false).isEmpty);
    if (!isNewDirEmpty) {
      return targetDir;
    }

    final appRoot = debugLegacyAppRootOverride ??
        Directory(Platform.resolvedExecutable).parent.path;
    final oldPath = path.join(appRoot, 'data');
    if (_normalizeComparePath(oldPath) == _normalizeComparePath(targetDir)) {
      return targetDir;
    }
    final legacyDbFile = File(path.join(oldPath, 'default.isar'));
    if (!await legacyDbFile.exists()) {
      return targetDir;
    }

    debugPrint('[Settings] Detecting legacy data at: $oldPath, migrating...');
    await _migrateLegacyDataAtomically(oldPath, targetDir);
    debugPrint('[Settings] Legacy data migration completed.');
    return targetDir;
  }

  static Future<void> _migrateLegacyDataAtomically(
    String oldPath,
    String targetDir,
  ) async {
    final targetDirectory = Directory(targetDir);
    if (!await targetDirectory.parent.exists()) {
      await targetDirectory.parent.create(recursive: true);
    }
    final stagingDir = Directory('$targetDir.legacy_migrating');
    if (await stagingDir.exists()) {
      await stagingDir.delete(recursive: true);
    }

    try {
      final mover = debugLegacyMoveDataOverride ??
          ((String from, String to) => moveData(from, to));
      await mover(oldPath, stagingDir.path);
      final migratedDb = File(path.join(stagingDir.path, 'default.isar'));
      if (!await migratedDb.exists()) {
        throw StateError('Legacy migration incomplete: missing default.isar');
      }

      if (await targetDirectory.exists()) {
        try {
          await targetDirectory.delete();
        } catch (_) {
          // 空目标目录被占坑无法删除时逐项移入并支持失败回滚
          await _moveDirectoryContentsAtomically(stagingDir, targetDirectory);
          return;
        }
      }
      await stagingDir.rename(targetDir);
    } catch (e) {
      debugPrint('[Settings] Legacy data migration failed: $e');
      if (await stagingDir.exists()) {
        try {
          await stagingDir.delete(recursive: true);
        } catch (_) {}
      }
      rethrow;
    }
  }

  static Future<void> _moveDirectoryContentsAtomically(
    Directory stagingDir,
    Directory targetDirectory,
  ) async {
    final movedEntities = <FileSystemEntity>[];
    try {
      await for (final entity in stagingDir.list(followLinks: false)) {
        final targetPath =
            path.join(targetDirectory.path, path.basename(entity.path));
        final moved = await entity.rename(targetPath);
        movedEntities.add(moved);
      }
      if (await stagingDir.exists()) {
        await stagingDir.delete(recursive: true);
      }
    } catch (_) {
      for (final moved in movedEntities) {
        if (await moved.exists()) {
          try {
            await moved.delete(recursive: true);
          } catch (_) {}
        }
      }
      rethrow;
    }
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

    if (activeIsar != null && activeIsar.isOpen) {
      await MapManagementService.flushRegisteredPendingDeletes(activeIsar);
    }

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
