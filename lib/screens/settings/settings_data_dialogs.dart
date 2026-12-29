import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../../main.dart' show sendOverlayCommand;
import '../../models.dart';
import '../../models/tag.dart';
import '../../providers.dart';
import '../../services/data_service.dart';
import '../../services/map_management_service.dart';
import '../../services/media_handle_service.dart';
import '../../services/settings/desktop_settings_storage.dart';
import '../../services/settings_service.dart';
import '../../services/tag_service.dart';
import '../../utils/dialog_route_guards.dart';
import '../../utils/isar_lifecycle_guards.dart';
import '../../widgets/map_icon.dart';

export '../../utils/dialog_route_guards.dart' show DialogCloseGuard;

enum _DataMigrationChoice { migrate, switchWithoutMigrate }

/// 设置页数据管理与存储目录操作弹窗集合
class SettingsDataActions {
  const SettingsDataActions._();

  static final _dialogLock =
      RouteContextLock(useRouteKey: false, requireVisible: true);

  static bool _isActiveContext(BuildContext context) =>
      context.isCurrentRoute &&
      Visibility.of(context) &&
      TickerMode.valuesOf(context).enabled;

  static void _showSnackBar(
    BuildContext context,
    String message, {
    Color? backgroundColor,
  }) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), backgroundColor: backgroundColor),
    );
  }

  static Future<List<GameMap>?> _loadAllMapsGuarded(
    BuildContext context,
    Isar isar,
  ) async {
    if (!isar.isOpen) return null;
    await MapManagementService.flushRegisteredPendingDeletes(isar);
    if (!isar.isOpen || !context.mounted || !_isActiveContext(context)) {
      return null;
    }
    return runIsarGuarded<List<GameMap>?>(
      isar,
      () async {
        final maps = await isar.gameMaps.where().findAll();
        if (!isar.isOpen || !context.mounted || !_isActiveContext(context)) {
          return null;
        }
        return maps;
      },
      onClosed: () => null,
    );
  }

  static Future<void> runGuarded(
    BuildContext context,
    Future<void> Function() action,
  ) =>
      _dialogLock.run(context, action);

  static Future<void> scanAndCleanupOrphanMediaFiles({
    required BuildContext context,
    required WidgetRef ref,
  }) {
    return runGuarded(
      context,
      () async {
        final isar = ref.read(isarProvider);
        final dataService = DataService(isar);

        if (!_isActiveContext(context)) return;
        final scanOutcome = await _runBlockingTask(
          context,
          '正在扫描孤儿媒体文件...',
          () async {
            await MapManagementService.flushRegisteredPendingDeletes(isar);
            return dataService.scanOrphanMediaFiles();
          },
        );

        if (!context.mounted || !_isActiveContext(context)) return;
        final scanResult = scanOutcome.value;
        if (scanOutcome.error != null || scanResult == null) {
          _showSnackBar(
            context,
            '扫描失败: ${scanOutcome.error}',
            backgroundColor: Colors.red,
          );
          return;
        }

        if (!scanResult.hasAnythingToClean) {
          _showSnackBar(context, '未发现可清理的孤儿媒体文件');
          return;
        }

        final previewItems =
            scanResult.orphanFiles.take(8).toList(growable: false);
        final summaryLines = <String>[];
        if (scanResult.orphanFiles.isNotEmpty) {
          summaryLines.add(
            '共发现 ${scanResult.orphanFiles.length} 个未被引用的媒体文件，预计可释放 ${DataService.formatBytes(scanResult.totalSizeBytes)}。',
          );
        }
        if (scanResult.orphanRecordCount > 0) {
          summaryLines.add(
            '同时发现 ${scanResult.orphanRecordCount} 条无效残留数据库记录（步骤 ${scanResult.orphanStepIds.length} 条、媒体 ${scanResult.orphanMediaIds.length} 条），将一并清理。',
          );
        }

        final confirmed = await _showConfirmDialog(
          context,
          title: '发现孤儿媒体文件',
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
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
                        '${File(item.path).uri.pathSegments.isEmpty ? item.path : File(item.path).uri.pathSegments.last} · ${DataService.formatBytes(item.sizeBytes)}',
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                  ),
                  if (scanResult.orphanFiles.length > previewItems.length)
                    Text(
                      '还有 ${scanResult.orphanFiles.length - previewItems.length} 个文件未展开显示。',
                      style: TextStyle(fontSize: 12, color: Colors.grey[600]),
                    ),
                ],
              ],
            ),
          ),
          confirmLabel: '立即清理',
          confirmStyle: ElevatedButton.styleFrom(
            backgroundColor: Colors.lightBlueAccent,
            foregroundColor: Colors.black,
          ),
        );

        if (confirmed != true ||
            !context.mounted ||
            !_isActiveContext(context)) {
          return;
        }
        final cleanupOutcome = await _runBlockingTask(
          context,
          '正在清理孤儿媒体文件...',
          () => runWithBeforeCloseDatabaseHook(
            () => dataService.cleanupOrphanMediaFiles(
              scanResult.orphanFiles,
              orphanStepIds: scanResult.orphanStepIds,
              orphanMediaIds: scanResult.orphanMediaIds,
            ),
          ),
        );

        if (!context.mounted) return;
        final cleanupResult = cleanupOutcome.value;
        if (cleanupOutcome.error != null || cleanupResult == null) {
          _showSnackBar(
            context,
            '清理失败: ${cleanupOutcome.error}',
            backgroundColor: Colors.red,
          );
          return;
        }

        final failedCount = cleanupResult.failedFiles.length;
        final successCount = cleanupResult.deletedFiles.length;
        final recordCount = cleanupResult.deletedRecordCount;
        final parts = <String>[];
        if (successCount > 0 || failedCount == 0) {
          parts.add(
            '已清理 $successCount 个孤儿媒体文件，释放 ${DataService.formatBytes(cleanupResult.deletedBytes)}',
          );
        }
        if (recordCount > 0) {
          parts.add('清除 $recordCount 条残留记录');
        }
        if (failedCount > 0) {
          parts.add('失败 $failedCount 个（文件可能被其他程序占用）');
        }
        _showSnackBar(
          context,
          parts.join('，'),
          backgroundColor: failedCount == 0 ? Colors.green : Colors.orange,
        );
      },
    );
  }

  static Future<void> showDeleteMapGrenadesDialog({
    required BuildContext context,
    required WidgetRef ref,
  }) {
    return runGuarded(
      context,
      () async {
        final isar = ref.read(isarProvider);
        final maps = await _loadAllMapsGuarded(context, isar);
        if (maps == null || !context.mounted) return;
        if (maps.isEmpty) {
          _showSnackBar(context, '暂无地图数据');
          return;
        }
        final mapGrenadeCount = <int, int>{};
        final counted = await runIsarGuarded<bool>(
          isar,
          () async {
            for (final map in maps) {
              if (!isar.isOpen) return false;
              await map.layers.load();
              var count = 0;
              for (final layer in map.layers) {
                if (!isar.isOpen) return false;
                await layer.grenades.load();
                count += layer.grenades.length;
              }
              mapGrenadeCount[map.id] = count;
            }
            return true;
          },
          onClosed: () => false,
        );
        if (!counted ||
            !isar.isOpen ||
            !context.mounted ||
            !_isActiveContext(context)) {
          return;
        }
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
                        child: MapDropdownLabel(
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
    return runGuarded(
      context,
      () async {
        final allMaps =
            await _loadAllMapsGuarded(context, ref.read(isarProvider));
        if (allMaps == null || !context.mounted) return;
        final customMaps = allMaps
            .where(MapManagementService.isCustomMap)
            .toList(growable: false);
        if (customMaps.isEmpty) {
          _showSnackBar(context, '暂无可删除的自定义地图');
          return;
        }

        final selectedMapIds = <int>{};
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
                            title: MapDropdownLabel(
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
    return runGuarded(
      context,
      () async {
        final confirmed = await _showConfirmDialog(
          context,
          title: '重导入默认区域标签/数据？',
          content: const Text('将为所有地图补齐内置默认区域标签与区域几何数据，不会删除你已有的自定义区域与标签。'),
          confirmLabel: '开始导入',
          confirmStyle: ElevatedButton.styleFrom(
            backgroundColor: Colors.teal,
            foregroundColor: Colors.white,
          ),
        );

        if (confirmed != true ||
            !context.mounted ||
            !_isActiveContext(context)) {
          return;
        }
        final outcome = await _runBlockingTask(
          context,
          '正在导入默认区域标签与区域数据...',
          () {
            final tagService = TagService(ref.read(isarProvider));
            return runWithBeforeCloseDatabaseHook(
              () => tagService.initializeBuiltinAreaMetadataForAllMaps(
                forceOverwrite: true,
              ),
            );
          },
        );

        if (!context.mounted) return;
        final result = outcome.value;
        if (outcome.error != null || result == null) {
          _showSnackBar(
            context,
            '重导入失败: ${outcome.error}',
            backgroundColor: Colors.red,
          );
          return;
        }

        _showSnackBar(
          context,
          '已处理${result.processedMaps}张地图；标签预设${result.mapsWithPresets}张、区域预设${result.mapsWithAreaData}张；标签新增${result.addedTags}/更新${result.updatedTags}；区域新增${result.addedAreas}/更新${result.updatedAreas}/去重删除${result.removedDuplicateAreas}',
          backgroundColor: Colors.green,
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
    return runGuarded(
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
    return runGuarded(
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

  static String _normalizePathForCompare(String rawPath) =>
      rawPath.trim().isEmpty
          ? ''
          : DesktopSettingsStorage.normalizeComparePath(rawPath);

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
          if (DesktopSettingsStorage.isIgnoredMigrationFileName(
            entity.path,
            includeAppBundle: false,
            includeDefaultDb: true,
          )) {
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
        if (context.mounted) _showSnackBar(context, '已恢复默认数据目录配置');
        return;
      }
      if (context.mounted) _showSnackBar(context, '目标目录与当前配置目录相同，无需更改');
      return;
    }

    if (sourceNorm.isNotEmpty &&
        targetNorm.isNotEmpty &&
        (p.isWithin(sourceNorm, targetNorm) ||
            p.isWithin(targetNorm, sourceNorm))) {
      if (context.mounted) {
        _showSnackBar(
          context,
          '目标目录不能位于当前数据目录内部或包含当前目录',
          backgroundColor: Colors.red,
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
        _showSnackBar(context, '已切回当前正在使用的数据目录，无需重启');
      }
      return;
    }

    if (!context.mounted || !_isActiveContext(context)) return;
    final choice = await _showMigrationDialog(context);
    if (choice == null || !context.mounted || !_isActiveContext(context)) {
      return;
    }

    if (choice == _DataMigrationChoice.migrate) {
      final migrateOutcome = await _runBlockingTask(
        context,
        '正在迁移数据...',
        () => runWithBeforeCloseDatabaseHook(() async {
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
        }),
      );
      if (migrateOutcome.error != null) {
        if (context.mounted) {
          _showSnackBar(
            context,
            '数据迁移失败，已中止切换: ${migrateOutcome.error}',
            backgroundColor: Colors.red,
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

  static Future<bool?> _showConfirmDialog(
    BuildContext context, {
    required String title,
    required Widget content,
    required String confirmLabel,
    ButtonStyle? confirmStyle,
  }) {
    final closeGuard = DialogCloseGuard();
    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text(title),
        content: content,
        actions: [
          TextButton(
            onPressed: () => closeGuard.pop(ctx, false),
            child: const Text('取消'),
          ),
          ElevatedButton(
            onPressed: () => closeGuard.pop(ctx, true),
            style: confirmStyle,
            child: Text(confirmLabel),
          ),
        ],
      ),
    );
  }

  static Future<({T? value, Object? error})> _runBlockingTask<T>(
    BuildContext context,
    String progressMessage,
    Future<T> Function() task,
  ) async {
    final closeProgress = showBlockingProgressDialog(context, progressMessage);
    try {
      final value = await task();
      return (value: value, error: null);
    } catch (e) {
      return (value: null, error: e);
    } finally {
      closeProgress();
    }
  }

  static Future<void> _confirmAndRunDelete({
    required BuildContext context,
    required String confirmMessage,
    required String progressMessage,
    required Future<int> Function() executeDelete,
    required String Function(int deletedCount) successMessage,
  }) async {
    if (!_isActiveContext(context)) return;
    final confirmed = await _showConfirmDialog(
      context,
      title: '二次确认',
      content: Text(confirmMessage),
      confirmLabel: '确定删除',
      confirmStyle: ElevatedButton.styleFrom(
        backgroundColor: Colors.red,
        foregroundColor: Colors.white,
      ),
    );
    if (confirmed != true || !context.mounted || !_isActiveContext(context)) {
      return;
    }

    final outcome = await _runBlockingTask(
      context,
      progressMessage,
      () async {
        final deletedCount =
            await runWithBeforeCloseDatabaseHook(executeDelete);
        sendOverlayCommand('reload_data');
        return deletedCount;
      },
    );

    if (!context.mounted) return;
    if (outcome.error != null) {
      _showSnackBar(
        context,
        '删除失败: ${outcome.error}',
        backgroundColor: Colors.red,
      );
      return;
    }
    _showSnackBar(
      context,
      successMessage(outcome.value ?? 0),
      backgroundColor: Colors.green,
    );
  }

  static Future<void> _performDeleteMapGrenades({
    required BuildContext context,
    required WidgetRef ref,
    required GameMap map,
  }) {
    final dataService = DataService(ref.read(isarProvider));
    return _confirmAndRunDelete(
      context: context,
      confirmMessage: '确定要删除「${map.name}」地图的所有道具吗？\n\n此操作无法恢复！',
      progressMessage: '正在删除...',
      executeDelete: () => dataService.deleteAllGrenadesForMap(map),
      successMessage: (count) => '已删除「${map.name}」的 $count 个道具',
    );
  }

  static Future<void> _performDeleteCustomMaps({
    required BuildContext context,
    required WidgetRef ref,
    required List<GameMap> maps,
  }) {
    if (maps.isEmpty) return Future<void>.value();
    return _confirmAndRunDelete(
      context: context,
      confirmMessage:
          '确定删除选中的 ${maps.length} 张自定义地图吗？\n\n这会删除地图及其所有关联数据，且不可恢复。',
      progressMessage: '正在删除地图...',
      executeDelete: () =>
          MapManagementService(ref.read(isarProvider)).deleteCustomMaps(maps),
      successMessage: (count) => '已删除 $count 张自定义地图',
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
            Flexible(child: Text('需要重启')),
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
}
