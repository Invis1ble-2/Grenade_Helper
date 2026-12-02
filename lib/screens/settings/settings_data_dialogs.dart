import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../../main.dart' show globalWindowService, sendOverlayCommand;
import '../../models.dart';
import '../../models/tag.dart';
import '../../providers.dart';
import '../../services/data_service.dart';
import '../../services/map_management_service.dart';
import '../../services/media_handle_service.dart';
import '../../services/settings/desktop_settings_storage.dart';
import '../../services/settings_service.dart';
import '../../services/tag_service.dart';
import 'hotkey_editor_dialog.dart';

enum _DataMigrationChoice { migrate, switchWithoutMigrate }

// 弹窗同帧闭合防连点守卫
class DialogCloseGuard {
  bool isClosing = false;

  bool canClose(BuildContext dialogContext) =>
      dialogContext.mounted &&
      !isClosing &&
      (ModalRoute.of(dialogContext)?.isCurrent ?? true);

  bool pop(BuildContext dialogContext, [Object? result]) {
    if (!canClose(dialogContext)) return false;
    isClosing = true;
    Navigator.pop(dialogContext, result);
    return true;
  }

  // 结束已完成的弹窗自身（非当前栈顶时仅移除自身路由，避免误关上层新弹窗）
  bool dismissSelf(BuildContext dialogContext, [Object? result]) {
    if (!dialogContext.mounted || isClosing) return false;
    final route = ModalRoute.of(dialogContext);
    if (route == null) {
      isClosing = true;
      Navigator.of(dialogContext).pop(result);
      return true;
    }
    if (!route.isActive) return false;
    final nav = route.navigator ?? Navigator.of(dialogContext);
    if (!nav.mounted) return false;
    isClosing = true;
    if (route.isCurrent) {
      nav.pop(result);
    } else {
      nav.removeRoute(route);
    }
    return true;
  }
}

/// 设置页数据管理与存储目录操作弹窗集合
class SettingsDataActions {
  const SettingsDataActions._();

  static final Set<Object> _activeDialogContexts = <Object>{};

  static bool _isActiveContext(BuildContext context) {
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return false;
    if (!Visibility.of(context)) return false;
    if (!TickerMode.valuesOf(context).enabled) return false;
    return true;
  }

  static Future<void> _runGuardedByContext(
    BuildContext context,
    Future<void> Function() action,
  ) async {
    if (!context.mounted || !_isActiveContext(context)) return;
    final Object contextKey = context;
    if (!_activeDialogContexts.add(contextKey)) return;
    try {
      await action();
    } finally {
      _activeDialogContexts.remove(contextKey);
    }
  }

  static Future<T> _runWithBeforeCloseDatabaseGuard<T>(
    Future<T> Function() action,
  ) async {
    final completer = Completer<void>();
    final windowService = globalWindowService;
    Future<void> waitBeforeCloseHook() => completer.future;
    windowService?.addBeforeCloseDatabaseHook(waitBeforeCloseHook);
    try {
      return await action();
    } finally {
      if (!completer.isCompleted) {
        completer.complete();
      }
      windowService?.removeBeforeCloseDatabaseHook(waitBeforeCloseHook);
    }
  }

  static Future<void> scanAndCleanupOrphanMediaFiles({
    required BuildContext context,
    required WidgetRef ref,
  }) {
    return _runGuardedByContext(
      context,
      () async {
        final isar = ref.read(isarProvider);
        final dataService = DataService(isar);

        if (!context.mounted || !_isActiveContext(context)) return;
        final closeScanProgress =
            _showBlockingProgressDialog(context, '正在扫描孤儿媒体文件...');

        OrphanMediaScanResult? pendingScanResult;
        Object? scanError;
        try {
          await MapManagementService.flushRegisteredPendingDeletes(isar);
          pendingScanResult = await dataService.scanOrphanMediaFiles();
        } catch (e) {
          scanError = e;
        } finally {
          closeScanProgress();
        }

        if (!context.mounted || !_isActiveContext(context)) return;
        if (scanError != null || pendingScanResult == null) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('扫描失败: $scanError'),
              backgroundColor: Colors.red,
            ),
          );
          return;
        }
        final scanResult = pendingScanResult;

        if (!scanResult.hasAnythingToClean) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('未发现可清理的孤儿媒体文件')),
          );
          return;
        }

        final previewItems =
            scanResult.orphanFiles.take(8).toList(growable: false);
        final summaryLines = <String>[];
        if (scanResult.orphanFiles.isNotEmpty) {
          summaryLines.add(
            '共发现 ${scanResult.orphanFiles.length} 个未被引用的媒体文件，预计可释放 ${_formatBytes(scanResult.totalSizeBytes)}。',
          );
        }
        if (scanResult.orphanRecordCount > 0) {
          summaryLines.add(
            '同时发现 ${scanResult.orphanRecordCount} 条无效残留数据库记录（步骤 ${scanResult.orphanStepIds.length} 条、媒体 ${scanResult.orphanMediaIds.length} 条），将一并清理。',
          );
        }

        final closeGuard = DialogCloseGuard();
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            scrollable: true,
            title: const Text('发现孤儿媒体文件'),
            content: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(summaryLines.join('\n')),
                    if (previewItems.isNotEmpty) ...[
                      const SizedBox(height: 12),
                      const Text(
                        '示例文件：',
                        style: TextStyle(fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 8),
                      ...previewItems.map(
                        (item) => Padding(
                          padding: const EdgeInsets.only(bottom: 6),
                          child: Text(
                            '${File(item.path).uri.pathSegments.isEmpty ? item.path : File(item.path).uri.pathSegments.last} · ${_formatBytes(item.sizeBytes)}',
                            style: const TextStyle(fontSize: 12),
                          ),
                        ),
                      ),
                      if (scanResult.orphanFiles.length > previewItems.length)
                        Text(
                          '还有 ${scanResult.orphanFiles.length - previewItems.length} 个文件未展开显示。',
                          style:
                              TextStyle(fontSize: 12, color: Colors.grey[600]),
                        ),
                    ],
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => closeGuard.pop(ctx, false),
                child: const Text('取消'),
              ),
              ElevatedButton(
                onPressed: () => closeGuard.pop(ctx, true),
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.lightBlueAccent,
                  foregroundColor: Colors.black,
                ),
                child: const Text('立即清理'),
              ),
            ],
          ),
        );

        if (confirmed != true || !context.mounted || !_isActiveContext(context)) {
          return;
        }
        final closeCleanupProgress =
            _showBlockingProgressDialog(context, '正在清理孤儿媒体文件...');

        OrphanMediaCleanupResult? cleanupResult;
        Object? cleanupError;
        try {
          cleanupResult = await _runWithBeforeCloseDatabaseGuard(
            () => dataService.cleanupOrphanMediaFiles(
              scanResult.orphanFiles,
              orphanStepIds: scanResult.orphanStepIds,
              orphanMediaIds: scanResult.orphanMediaIds,
            ),
          );
        } catch (e) {
          cleanupError = e;
        } finally {
          closeCleanupProgress();
        }

        if (!context.mounted) return;
        if (cleanupError != null || cleanupResult == null) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('清理失败: $cleanupError'),
              backgroundColor: Colors.red,
            ),
          );
          return;
        }

        final failedCount = cleanupResult.failedFiles.length;
        final successCount = cleanupResult.deletedFiles.length;
        final recordCount = cleanupResult.deletedRecordCount;
        final parts = <String>[];
        if (successCount > 0 || failedCount == 0) {
          parts.add(
            '已清理 $successCount 个孤儿媒体文件，释放 ${_formatBytes(cleanupResult.deletedBytes)}',
          );
        }
        if (recordCount > 0) {
          parts.add('清除 $recordCount 条残留记录');
        }
        if (failedCount > 0) {
          parts.add('失败 $failedCount 个（文件可能被其他程序占用）');
        }
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(parts.join('，')),
            backgroundColor: failedCount == 0 ? Colors.green : Colors.orange,
          ),
        );
      },
    );
  }

  static Future<void> showDeleteMapGrenadesDialog({
    required BuildContext context,
    required WidgetRef ref,
  }) {
    return _runGuardedByContext(
      context,
      () async {
        final isar = ref.read(isarProvider);
        await MapManagementService.flushRegisteredPendingDeletes(isar);
        if (!context.mounted || !_isActiveContext(context)) return;
        final maps = await isar.gameMaps.where().findAll();
        if (maps.isEmpty) {
          if (context.mounted && _isActiveContext(context)) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('暂无地图数据')),
            );
          }
          return;
        }

        final mapGrenadeCount = <int, int>{};
        for (final map in maps) {
          await map.layers.load();
          var count = 0;
          for (final layer in map.layers) {
            await layer.grenades.load();
            count += layer.grenades.length;
          }
          mapGrenadeCount[map.id] = count;
        }

        if (!context.mounted || !_isActiveContext(context)) return;
        GameMap? selectedMap;
        final closeGuard = DialogCloseGuard();
        Future<void>? pendingDeleteFuture;
        await showDialog(
          context: context,
          builder: (ctx) => StatefulBuilder(
            builder: (_, setDialogState) => AlertDialog(
              scrollable: true,
              title: const Row(
                children: [
                  Icon(Icons.delete_sweep, color: Colors.redAccent),
                  SizedBox(width: 8),
                  Flexible(child: Text('清空地图道具')),
                ],
              ),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('选择要清空道具的地图：'),
                  const SizedBox(height: 16),
                  DropdownButtonFormField<GameMap>(
                    isExpanded: true,
                    decoration: const InputDecoration(
                      border: OutlineInputBorder(),
                      contentPadding:
                          EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    ),
                    hint: const Text('选择地图'),
                    initialValue: selectedMap,
                    items: maps.map((map) {
                      final count = mapGrenadeCount[map.id] ?? 0;
                      return DropdownMenuItem(
                        value: map,
                        child: SettingsMapDropdownLabel(
                          iconPath: map.iconPath,
                          text: '${map.name} ($count 个道具)',
                        ),
                      );
                    }).toList(),
                    onChanged: (value) =>
                        setDialogState(() => selectedMap = value),
                  ),
                  const SizedBox(height: 16),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: Colors.red.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(8),
                      border:
                          Border.all(color: Colors.red.withValues(alpha: 0.3)),
                    ),
                    child: Row(
                      children: [
                        Icon(Icons.warning, color: Colors.red[400], size: 20),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(
                            '此操作不可撤销！所有道具及其媒体文件将被永久删除。',
                            style:
                                TextStyle(fontSize: 12, color: Colors.red[400]),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => closeGuard.pop(ctx),
                  child: const Text('取消'),
                ),
                ElevatedButton(
                  onPressed: selectedMap == null
                      ? null
                      : () {
                          if (!closeGuard.pop(ctx)) return;
                          pendingDeleteFuture = _performDeleteMapGrenades(
                            context: context,
                            ref: ref,
                            map: selectedMap!,
                          );
                        },
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.red,
                    foregroundColor: Colors.white,
                  ),
                  child: const Text('确认删除'),
                ),
              ],
            ),
          ),
        );
        // 等待二次确认及实际删除落盘，确保外层锁覆盖全周期
        if (pendingDeleteFuture != null) await pendingDeleteFuture;
      },
    );
  }

  static Future<void> showDeleteCustomMapsDialog({
    required BuildContext context,
    required WidgetRef ref,
  }) {
    return _runGuardedByContext(
      context,
      () async {
        final isar = ref.read(isarProvider);
        await MapManagementService.flushRegisteredPendingDeletes(isar);
        if (!context.mounted || !_isActiveContext(context)) return;
        final allMaps = await isar.gameMaps.where().findAll();
        final customMaps = allMaps
            .where(MapManagementService.isCustomMap)
            .toList(growable: false);
        if (customMaps.isEmpty) {
          if (context.mounted && _isActiveContext(context)) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('暂无可删除的自定义地图')),
            );
          }
          return;
        }

        final selectedMapIds = <int>{};
        if (!context.mounted || !_isActiveContext(context)) return;
        final closeGuard = DialogCloseGuard();
        Future<void>? pendingDeleteFuture;
        await showDialog(
          context: context,
          builder: (ctx) => StatefulBuilder(
            builder: (_, setDialogState) => AlertDialog(
              scrollable: true,
              title: Row(
                children: [
                  Icon(Icons.map_outlined, color: Colors.red[400]),
                  const SizedBox(width: 8),
                  const Flexible(child: Text('删除自定义地图')),
                ],
              ),
              content: SizedBox(
                width: 420,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('勾选要删除的自定义地图：'),
                    const SizedBox(height: 12),
                    SizedBox(
                      height: math.min(
                        280.0,
                        MediaQuery.sizeOf(ctx).height * 0.42,
                      ),
                      child: ListView.builder(
                        itemCount: customMaps.length,
                        itemBuilder: (_, index) {
                          final map = customMaps[index];
                          final checked = selectedMapIds.contains(map.id);
                          return CheckboxListTile(
                            dense: true,
                            controlAffinity: ListTileControlAffinity.leading,
                            value: checked,
                            title: SettingsMapDropdownLabel(
                              iconPath: map.iconPath,
                              text: map.name,
                            ),
                            onChanged: (value) {
                              setDialogState(() {
                                if (value == true) {
                                  selectedMapIds.add(map.id);
                                } else {
                                  selectedMapIds.remove(map.id);
                                }
                              });
                            },
                          );
                        },
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '已选择 ${selectedMapIds.length} 张地图',
                      style: const TextStyle(fontSize: 12, color: Colors.grey),
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => closeGuard.pop(ctx),
                  child: const Text('取消'),
                ),
                ElevatedButton(
                  onPressed: selectedMapIds.isEmpty
                      ? null
                      : () {
                          if (!closeGuard.pop(ctx)) return;
                          final targets = customMaps
                              .where((m) => selectedMapIds.contains(m.id))
                              .toList(growable: false);
                          pendingDeleteFuture = _performDeleteCustomMaps(
                            context: context,
                            ref: ref,
                            maps: targets,
                          );
                        },
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.red,
                    foregroundColor: Colors.white,
                  ),
                  child: const Text('删除选中'),
                ),
              ],
            ),
          ),
        );
        // 等待二次确认及实际删除落盘，确保外层锁覆盖全周期
        if (pendingDeleteFuture != null) await pendingDeleteFuture;
      },
    );
  }

  static Future<void> initializeBuiltinAreaMetadataForAllMaps({
    required BuildContext context,
    required WidgetRef ref,
  }) {
    return _runGuardedByContext(
      context,
      () async {
        final closeGuard = DialogCloseGuard();
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            scrollable: true,
            title: const Text('重导入默认区域标签/数据？'),
            content: const Text('将为所有地图补齐内置默认区域标签与区域几何数据，不会删除你已有的自定义区域与标签。'),
            actions: [
              TextButton(
                onPressed: () => closeGuard.pop(ctx, false),
                child: const Text('取消'),
              ),
              ElevatedButton(
                onPressed: () => closeGuard.pop(ctx, true),
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.teal,
                  foregroundColor: Colors.white,
                ),
                child: const Text('开始导入'),
              ),
            ],
          ),
        );

        if (confirmed != true || !context.mounted || !_isActiveContext(context)) {
          return;
        }
        final closeProgress =
            _showBlockingProgressDialog(context, '正在导入默认区域标签与区域数据...');

        DefaultAreaTagReimportSummary? result;
        Object? importError;
        try {
          final isar = ref.read(isarProvider);
          final tagService = TagService(isar);
          result = await _runWithBeforeCloseDatabaseGuard(
            () => tagService.initializeBuiltinAreaMetadataForAllMaps(
              forceOverwrite: true,
            ),
          );
        } catch (e) {
          importError = e;
        } finally {
          closeProgress();
        }

        if (!context.mounted) return;
        if (importError != null || result == null) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('重导入失败: $importError'),
              backgroundColor: Colors.red,
            ),
          );
          return;
        }

        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '已处理${result.processedMaps}张地图；标签预设${result.mapsWithPresets}张、区域预设${result.mapsWithAreaData}张；标签新增${result.addedTags}/更新${result.updatedTags}；区域新增${result.addedAreas}/更新${result.updatedAreas}/去重删除${result.removedDuplicateAreas}',
            ),
            backgroundColor: Colors.green,
          ),
        );
      },
    );
  }

  static Future<void> changeDataDirectory({
    required BuildContext context,
    required SettingsService settingsService,
    required String currentDataPath,
    required ValueChanged<String> onPathUpdated,
    WidgetRef? ref,
  }) {
    return _runGuardedByContext(
      context,
      () async {
        final result = await FilePicker.platform.getDirectoryPath(
          dialogTitle: '选择数据存储目录',
        );
        if (result == null || !context.mounted || !_isActiveContext(context)) {
          return;
        }

        await _switchDataDirectory(
          context: context,
          settingsService: settingsService,
          currentDataPath: currentDataPath,
          targetPath: result,
          customPathToSave: result,
          onPathUpdated: onPathUpdated,
          ref: ref,
        );
      },
    );
  }

  static Future<void> resetToDefaultPath({
    required BuildContext context,
    required SettingsService settingsService,
    required String currentDataPath,
    required String defaultDataPath,
    required ValueChanged<String> onPathUpdated,
    WidgetRef? ref,
  }) {
    return _runGuardedByContext(
      context,
      () async {
        await _switchDataDirectory(
          context: context,
          settingsService: settingsService,
          currentDataPath: currentDataPath,
          targetPath: defaultDataPath,
          customPathToSave: null,
          onPathUpdated: onPathUpdated,
          ref: ref,
        );
      },
    );
  }

  static String _normalizePathForCompare(String rawPath) {
    final trimmed = rawPath.trim();
    if (trimmed.isEmpty) return '';
    final normalized = p.normalize(Directory(trimmed).absolute.path);
    return Platform.isWindows ? normalized.toLowerCase() : normalized;
  }

  // 不迁移切库或重置目录后清理跨库黑名单、维度名与 LAN 墓碑缓存
  @visibleForTesting
  static Future<void> clearCrossDatabasePrefsOnSwitchWithoutMigration() async {
    final prefs = await SharedPreferences.getInstance();
    final keysToRemove = prefs.getKeys().where((key) {
      if (key.startsWith('tag_service.deleted_system_tag_uuids.v1') ||
          key.startsWith('tag_service.deleted_builtin_area_keys.v1')) {
        return true;
      }
      return key == 'tag_service.custom_dimension_names.v1' ||
          key == 'lan_sync_grenade_tombstones_v1' ||
          key == 'lan_sync_entity_tombstones_v1' ||
          key == 'lan_sync_acked_map_baselines_v1' ||
          key == 'lan_sync_map_baseline_snapshots_v1';
    }).toList(growable: false);
    for (final key in keysToRemove) {
      await prefs.remove(key);
    }
    TagDimension.loadFromMap(const {});
  }

  static Future<void> _releaseMediaHandlesBeforeMigration(
    String dirPath, {
    Isar? activeIsar,
  }) async {
    final paths = <String>{};
    final dir = Directory(dirPath);
    if (await dir.exists()) {
      try {
        await for (final entity in dir.list(
          recursive: true,
          followLinks: false,
        )) {
          if (entity is! File) continue;
          final lowerName = p.basename(entity.path).toLowerCase();
          if (lowerName == 'lock' ||
              lowerName == 'default.isar' ||
              lowerName == 'default.isar-lck' ||
              lowerName == 'default.isar.lock' ||
              lowerName.endsWith('.tmp')) {
            continue;
          }
          paths.add(entity.path);
        }
      } catch (_) {}
    }

    if (activeIsar != null && activeIsar.isOpen) {
      for (final media in await activeIsar.stepMedias.where().findAll()) {
        final raw = media.localPath.trim();
        if (raw.isNotEmpty) paths.add(raw);
      }
      for (final map in await activeIsar.gameMaps.where().findAll()) {
        final bg = map.backgroundPath.trim();
        final icon = map.iconPath.trim();
        if (bg.isNotEmpty && !bg.startsWith('assets/')) paths.add(bg);
        if (icon.isNotEmpty && !icon.startsWith('assets/')) paths.add(icon);
      }
      for (final layer in await activeIsar.mapLayers.where().findAll()) {
        final asset = layer.assetPath.trim();
        if (asset.isNotEmpty && !asset.startsWith('assets/')) {
          paths.add(asset);
        }
      }
    }

    if (paths.isEmpty) return;
    try {
      await MediaHandleService.releasePaths(paths);
    } catch (e) {
      debugPrint('[Settings] Failed to release media handles: $e');
    }
  }

  static Future<bool> _trySetCustomDataPath({
    required ScaffoldMessengerState? messenger,
    required SettingsService settingsService,
    required String? customPath,
    bool syncPendingSettings = false,
  }) async {
    try {
      await settingsService.setCustomDataPath(
        customPath,
        syncPendingSettings: syncPendingSettings,
      );
      return true;
    } catch (e) {
      messenger?.showSnackBar(
        SnackBar(
          content: Text('保存数据目录配置失败: $e'),
          backgroundColor: Colors.red,
        ),
      );
      return false;
    }
  }

  static Future<void> _switchDataDirectory({
    required BuildContext context,
    required SettingsService settingsService,
    required String currentDataPath,
    required String targetPath,
    required String? customPathToSave,
    required ValueChanged<String> onPathUpdated,
    WidgetRef? ref,
  }) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    final activeIsar = ref?.read(isarProvider);
    final activeDir = activeIsar?.directory?.trim();
    final defaultDataPath = await SettingsService.getDefaultDataPath();
    final effectiveTargetPath =
        targetPath.trim().isEmpty && customPathToSave == null
            ? defaultDataPath
            : targetPath;
    final pendingConfigRaw =
        (await settingsService.getEffectiveDataPath()).trim();
    final pendingConfigPath =
        pendingConfigRaw.isNotEmpty ? pendingConfigRaw : currentDataPath.trim();
    // 未重启二次切换时须以当前活跃 Isar 目录为真实源目录，避免空目录覆盖迁移
    final activeSourcePath = (activeIsar != null &&
            activeIsar.isOpen &&
            activeDir != null &&
            activeDir.isNotEmpty)
        ? activeDir
        : pendingConfigPath;

    final defaultNorm = _normalizePathForCompare(defaultDataPath);
    final pendingNorm = _normalizePathForCompare(pendingConfigPath);
    final sourceNorm = _normalizePathForCompare(activeSourcePath);
    final targetNorm = _normalizePathForCompare(effectiveTargetPath);
    // 目标目录即默认目录时将保存配置归一化为 null，避免冗余写入 custom_data_path.txt
    final normalizedCustomPathToSave =
        (targetNorm.isNotEmpty && targetNorm == defaultNorm)
            ? null
            : customPathToSave;

    if (pendingNorm.isNotEmpty && pendingNorm == targetNorm) {
      if (normalizedCustomPathToSave == null &&
          settingsService.getCustomDataPath() != null) {
        final saved = await _trySetCustomDataPath(
          messenger: messenger,
          settingsService: settingsService,
          customPath: null,
        );
        if (!saved) return;
        onPathUpdated(
          defaultDataPath.isNotEmpty ? defaultDataPath : effectiveTargetPath,
        );
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('已恢复默认数据目录配置')),
          );
        }
        return;
      }
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('目标目录与当前配置目录相同，无需更改')),
        );
      }
      return;
    }

    if (sourceNorm.isNotEmpty &&
        targetNorm.isNotEmpty &&
        (p.isWithin(sourceNorm, targetNorm) ||
            p.isWithin(targetNorm, sourceNorm))) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('目标目录不能位于当前数据目录内部或包含当前目录'),
            backgroundColor: Colors.red,
          ),
        );
      }
      return;
    }

    if (sourceNorm.isNotEmpty && sourceNorm == targetNorm) {
      final saved = await _trySetCustomDataPath(
        messenger: messenger,
        settingsService: settingsService,
        customPath: normalizedCustomPathToSave,
      );
      if (!saved) return;
      onPathUpdated(effectiveTargetPath);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('已切回当前正在使用的数据目录，无需重启')),
        );
      }
      return;
    }

    if (!context.mounted || !_isActiveContext(context)) return;
    final choice = await _showMigrationDialog(context);
    if (choice == null || !context.mounted || !_isActiveContext(context)) return;

    if (choice == _DataMigrationChoice.migrate) {
      final closeProgress = _showBlockingProgressDialog(context, '正在迁移数据...');
      Object? migrateError;
      try {
        await _runWithBeforeCloseDatabaseGuard(() async {
          if (activeIsar != null && activeIsar.isOpen) {
            await MapManagementService.flushRegisteredPendingDeletes(
              activeIsar,
            );
          }
          await _releaseMediaHandlesBeforeMigration(
            activeSourcePath,
            activeIsar: activeIsar,
          );
          await DesktopSettingsStorage.moveData(
            activeSourcePath,
            effectiveTargetPath,
            activeIsar: activeIsar,
          );
          await settingsService.setCustomDataPath(
            normalizedCustomPathToSave,
            syncPendingSettings: true,
          );
        });
      } catch (e) {
        migrateError = e;
      } finally {
        closeProgress();
      }
      if (migrateError != null) {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('数据迁移失败，已中止切换: $migrateError'),
              backgroundColor: Colors.red,
            ),
          );
        }
        return;
      }
    } else {
      final saved = await _trySetCustomDataPath(
        messenger: messenger,
        settingsService: settingsService,
        customPath: normalizedCustomPathToSave,
        syncPendingSettings: false,
      );
      if (!saved) return;
      await clearCrossDatabasePrefsOnSwitchWithoutMigration();
    }

    onPathUpdated(effectiveTargetPath);

    if (context.mounted && _isActiveContext(context)) {
      _showRestartDialog(context);
    }
  }

  static Future<void> _performDeleteMapGrenades({
    required BuildContext context,
    required WidgetRef ref,
    required GameMap map,
  }) async {
    if (!context.mounted || !_isActiveContext(context)) return;
    final isar = ref.read(isarProvider);
    final dataService = DataService(isar);

    final closeGuard = DialogCloseGuard();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('二次确认'),
        content: Text('确定要删除「${map.name}」地图的所有道具吗？\n\n此操作无法恢复！'),
        actions: [
          TextButton(
            onPressed: () => closeGuard.pop(ctx, false),
            child: const Text('取消'),
          ),
          ElevatedButton(
            onPressed: () => closeGuard.pop(ctx, true),
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.red,
              foregroundColor: Colors.white,
            ),
            child: const Text('确定删除'),
          ),
        ],
      ),
    );

    if (confirmed != true || !context.mounted || !_isActiveContext(context)) {
      return;
    }
    final closeProgress = _showBlockingProgressDialog(context, '正在删除...');

    var deletedCount = 0;
    Object? deleteError;
    try {
      deletedCount = await _runWithBeforeCloseDatabaseGuard(
        () => dataService.deleteAllGrenadesForMap(map),
      );
      sendOverlayCommand('reload_data');
    } catch (e) {
      deleteError = e;
    } finally {
      closeProgress();
    }

    if (!context.mounted) return;
    if (deleteError != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('删除失败: $deleteError'),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('已删除「${map.name}」的 $deletedCount 个道具'),
        backgroundColor: Colors.green,
      ),
    );
  }

  static Future<void> _performDeleteCustomMaps({
    required BuildContext context,
    required WidgetRef ref,
    required List<GameMap> maps,
  }) async {
    if (maps.isEmpty || !context.mounted || !_isActiveContext(context)) return;

    final closeGuard = DialogCloseGuard();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('二次确认'),
        content: Text(
          '确定删除选中的 ${maps.length} 张自定义地图吗？\n\n这会删除地图及其所有关联数据，且不可恢复。',
        ),
        actions: [
          TextButton(
            onPressed: () => closeGuard.pop(ctx, false),
            child: const Text('取消'),
          ),
          ElevatedButton(
            onPressed: () => closeGuard.pop(ctx, true),
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.red,
              foregroundColor: Colors.white,
            ),
            child: const Text('确定删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted || !_isActiveContext(context)) {
      return;
    }

    final closeProgress = _showBlockingProgressDialog(context, '正在删除地图...');

    var deletedCount = 0;
    Object? deleteError;
    try {
      final isar = ref.read(isarProvider);
      deletedCount = await _runWithBeforeCloseDatabaseGuard(
        () => MapManagementService(isar).deleteCustomMaps(maps),
      );
      sendOverlayCommand('reload_data');
    } catch (e) {
      deleteError = e;
    } finally {
      closeProgress();
    }

    if (!context.mounted) return;
    if (deleteError != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('删除失败: $deleteError'),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('已删除 $deletedCount 张自定义地图'),
        backgroundColor: Colors.green,
      ),
    );
  }

  static Future<_DataMigrationChoice?> _showMigrationDialog(
    BuildContext context,
  ) {
    final closeGuard = DialogCloseGuard();
    return showDialog<_DataMigrationChoice>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('迁移现有数据？'),
        content: const Text('检测到您更改了数据目录。是否将当前目录下的所有数据（数据库、设置、存档等）自动拷贝到新目录下？'),
        actions: [
          TextButton(
            onPressed: () => closeGuard.pop(ctx),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => closeGuard.pop(
              ctx,
              _DataMigrationChoice.switchWithoutMigrate,
            ),
            child: const Text('不迁移直接切换'),
          ),
          ElevatedButton(
            onPressed: () => closeGuard.pop(ctx, _DataMigrationChoice.migrate),
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.orange,
              foregroundColor: Colors.black,
            ),
            child: const Text('立即迁移'),
          ),
        ],
      ),
    );
  }

  static void _showRestartDialog(BuildContext context) {
    final closeGuard = DialogCloseGuard();
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Row(
          children: [
            Icon(Icons.restart_alt, color: Colors.orange),
            SizedBox(width: 8),
            Text('需要重启'),
          ],
        ),
        content: const Text('数据目录已更改，请手动重启应用以使更改生效。'),
        actions: [
          ElevatedButton(
            onPressed: () => closeGuard.pop(ctx),
            child: const Text('我知道了'),
          ),
        ],
      ),
    );
  }

  static VoidCallback _showBlockingProgressDialog(
      BuildContext context, String message) {
    final nav = Navigator.of(context, rootNavigator: true);
    final route = DialogRoute<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => PopScope(
        canPop: false,
        child: AlertDialog(
          scrollable: true,
          content: Row(
            children: [
              const CircularProgressIndicator(),
              const SizedBox(width: 16),
              Expanded(child: Text(message)),
            ],
          ),
        ),
      ),
    );
    unawaited(nav.push(route));
    var closed = false;
    return () {
      if (closed) return;
      closed = true;
      if (route.isActive && nav.mounted) {
        if (route.isCurrent) {
          nav.pop();
        } else {
          nav.removeRoute(route);
        }
      }
    };
  }

  static String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    const units = ['KB', 'MB', 'GB', 'TB'];
    var size = bytes.toDouble();
    var unitIndex = -1;
    while (size >= 1024 && unitIndex < units.length - 1) {
      size /= 1024;
      unitIndex++;
    }
    final fractionDigits = size >= 100 ? 0 : 1;
    return '${size.toStringAsFixed(fractionDigits)} ${units[unitIndex]}';
  }
}
