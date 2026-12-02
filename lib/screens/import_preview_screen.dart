import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:isar_community/isar.dart';

import '../providers.dart';
import '../services/data/package_sync_helpers.dart';
import '../services/data_service.dart';
import '../services/map_management_service.dart';
import 'grenade_preview_screen.dart';
import 'import_preview/import_conflict_dialogs.dart';
import 'import_preview/import_preview_items.dart';
import 'import_preview/import_preview_map_selection_view.dart';

/// 导入预览页面
class ImportPreviewScreen extends ConsumerStatefulWidget {
  final String filePath;
  final ImportPackageMode importMode;
  final bool requireTrustedPackage;
  final ValueChanged<String>? onPreviewFailed;

  const ImportPreviewScreen({
    super.key,
    required this.filePath,
    this.importMode = ImportPackageMode.normal,
    this.requireTrustedPackage = false,
    this.onPreviewFailed,
  });

  @override
  ConsumerState<ImportPreviewScreen> createState() =>
      _ImportPreviewScreenState();
}

class _ImportPreviewScreenState extends ConsumerState<ImportPreviewScreen> {
  PackagePreviewResult? _preview;
  Map<String, GrenadePreviewItem> _localTombstoneItems = const {};
  bool _isLoading = true;
  String? _error;
  String? _selectedMap;
  Set<String> _selectedIds = {};
  int? _filterType;
  bool _isImporting = false;
  bool _isNavigating = false;
  bool _isClosing = false;

  @override
  void initState() {
    super.initState();
    _loadPreview();
  }

  void _handleDatabaseClosedError() {
    if (!mounted) return;
    setState(() {
      _error = '数据库已关闭';
      _isLoading = false;
    });
  }

  void _handlePreviewLoadError(Object error) {
    if (!mounted) return;
    final errorMessage = '加载失败: $error';
    setState(() {
      _error = errorMessage;
      _isLoading = false;
    });
    widget.onPreviewFailed?.call(errorMessage);
  }

  Future<void> _loadPreview() async {
    final isar = ref.read(isarProvider);
    if (!isar.isOpen) {
      _handleDatabaseClosedError();
      return;
    }
    try {
      await MapManagementService.flushRegisteredPendingDeletes(isar);
      if (!mounted) return;
      if (!isar.isOpen) {
        _handleDatabaseClosedError();
        return;
      }
      final dataService = DataService(isar);
      final preview = await dataService.previewPackage(
        widget.filePath,
        mode: widget.importMode,
        requireTrustedPackage: widget.requireTrustedPackage,
      );
      if (!mounted) return;
      if (!isar.isOpen) {
        _handleDatabaseClosedError();
        return;
      }

      if (preview == null) {
        final errorMessage =
            widget.requireTrustedPackage ? '无法解析道具包，或包未通过安全校验' : '无法解析道具包';
        setState(() {
          _error = errorMessage;
          _isLoading = false;
        });
        widget.onPreviewFailed?.call(errorMessage);
        return;
      }

      if (!preview.isMultiMap && preview.mapNames.isNotEmpty) {
        _selectedMap = preview.mapNames.first;
      }

      // 默认选中非跳过状态的全部道具
      final allIds = collectImportableGrenadeIds(preview);

      final Map<String, GrenadePreviewItem> localTombstoneItems;
      if (widget.importMode != ImportPackageMode.lanSync ||
          !preview.canApplyTombstones ||
          preview.grenadeTombstones.isEmpty) {
        localTombstoneItems = const <String, GrenadePreviewItem>{};
      } else {
        if (!isar.isOpen) {
          _handleDatabaseClosedError();
          return;
        }
        localTombstoneItems =
            await dataService.loadLocalGrenadePreviewItemsByUniqueIds(
          preview.grenadeTombstones.map((e) => e.uniqueId),
        );
      }

      if (!mounted) return;
      if (!isar.isOpen) {
        _handleDatabaseClosedError();
        return;
      }
      setState(() {
        _preview = preview;
        _localTombstoneItems = localTombstoneItems;
        _selectedIds = allIds;
        _isLoading = false;
      });
    } on IsarError catch (e) {
      if (!isar.isOpen) {
        _handleDatabaseClosedError();
        return;
      }
      _handlePreviewLoadError(e);
    } catch (e) {
      if (!isar.isOpen) {
        _handleDatabaseClosedError();
        return;
      }
      _handlePreviewLoadError(e);
    }
  }

  List<GrenadePreviewItem> _getCurrentMapGrenades() {
    final preview = _preview;
    final selectedMap = _selectedMap;
    if (preview == null || selectedMap == null) return const [];
    final targetKey = normalizeMapNameKey(selectedMap);
    if (targetKey.isEmpty) return const [];
    final matched = <GrenadePreviewItem>[];
    for (final entry in preview.grenadesByMap.entries) {
      if (normalizeMapNameKey(entry.key) == targetKey) {
        matched.addAll(entry.value);
      }
    }
    return matched;
  }

  List<GrenadePreviewItem> _getCurrentGrenades() {
    final grenades = _getCurrentMapGrenades();
    if (_filterType == null) return grenades;
    return grenades.where((g) => g.type == _filterType).toList();
  }

  List<T> _filterTombstones<T>(
    List<T> source,
    String Function(T) mapNameOf,
    int Function(T) deletedAtOf,
  ) {
    if (_preview == null ||
        widget.importMode != ImportPackageMode.lanSync ||
        !_preview!.canApplyTombstones) {
      return const [];
    }
    final selectedMap =
        _selectedMap == null ? null : normalizeMapNameKey(_selectedMap!);
    final filtered = source.where((item) {
      if (selectedMap == null) return true;
      return normalizeMapNameKey(mapNameOf(item)) == selectedMap;
    }).toList(growable: false)
      ..sort((a, b) => deletedAtOf(b).compareTo(deletedAtOf(a)));
    return filtered;
  }

  List<PackageGrenadeTombstoneData> _getCurrentTombstones() =>
      _filterTombstones(
        _preview?.grenadeTombstones ?? const [],
        (item) => item.mapName,
        (item) => item.deletedAt,
      );

  List<PackageEntityTombstoneData> _getCurrentEntityTombstones() =>
      _filterTombstones(
        _preview?.entityTombstones ?? const [],
        (item) => item.mapName,
        (item) => item.deletedAt,
      );

  int _metadataChangeCount() => _preview?.metadataChangeCount ?? 0;

  int _tombstoneCount(
    PackagePreviewResult preview, [
    Set<String>? allowedMapNames,
  ]) {
    if (widget.importMode != ImportPackageMode.lanSync ||
        !preview.canApplyTombstones) {
      return 0;
    }
    final grenadeCount = preview.grenadeTombstones
        .where((item) => isMapNameAllowed(allowedMapNames, item.mapName))
        .length;
    final entityCount = preview.entityTombstones
        .where((item) => isMapNameAllowed(allowedMapNames, item.mapName))
        .length;
    return grenadeCount + entityCount;
  }

  void _toggleSelectAll() {
    if (_isImporting || _isClosing || _isNavigating) return;
    final currentIds = _getCurrentGrenades().map((g) => g.uniqueId).toSet();
    final allSelected = currentIds.every((id) => _selectedIds.contains(id));

    setState(() {
      if (allSelected) {
        _selectedIds.removeAll(currentIds);
      } else {
        _selectedIds.addAll(currentIds);
      }
    });
  }

  void _popScreen([String? result]) {
    if (!mounted ||
        _isClosing ||
        !(ModalRoute.of(context)?.isCurrent ?? true)) {
      return;
    }
    _isClosing = true;
    Navigator.pop(context, result);
  }

  bool _canContinueImport(Isar isar) =>
      mounted &&
      !_isClosing &&
      isar.isOpen &&
      (ModalRoute.of(context)?.isCurrent ?? true);

  Future<void> _doImport() async {
    if (_isImporting ||
        _isClosing ||
        _isNavigating ||
        !(ModalRoute.of(context)?.isCurrent ?? true)) {
      return;
    }
    final isar = ref.read(isarProvider);
    if (!isar.isOpen) return;
    final preview = _preview;
    if (preview == null) return;
    final selectedIdsSnapshot = Set<String>.from(_selectedIds);
    final hasImportableGrenades =
        collectImportableGrenadeIds(preview).isNotEmpty;
    if (hasImportableGrenades && selectedIdsSnapshot.isEmpty) {
      return;
    }
    if (widget.importMode != ImportPackageMode.lanSync &&
        selectedIdsSnapshot.isEmpty &&
        _metadataChangeCount() == 0) {
      return;
    }

    setState(() => _isImporting = true);

    try {
      await MapManagementService.flushRegisteredPendingDeletes(isar);
      if (!mounted || !_canContinueImport(isar)) return;
      final dataService = DataService(isar);
      final conflictNotice = await dataService.collectImportConflictNotice(
        preview,
        selectedIdsSnapshot,
        mode: widget.importMode,
      );
      if (!mounted || !_canContinueImport(isar)) return;
      if (conflictNotice.hasConflicts) {
        final continueImport =
            await showImportConflictNoticeDialog(context, conflictNotice);
        if (!mounted || !_canContinueImport(isar)) return;
        if (continueImport != true) {
          return;
        }
      }

      final tagResolutions = <String, ImportTagConflictResolution>{};
      final areaResolutions = <String, ImportAreaConflictResolution>{};
      ImportTagConflictResolution? tagResolutionForRemaining;
      ImportAreaConflictResolution? areaResolutionForRemaining;

      final tagConflictBundle = await dataService.collectTagConflicts(
        preview,
        selectedIdsSnapshot,
        mode: widget.importMode,
      );
      if (!mounted || !_canContinueImport(isar)) return;
      final tagConflicts = tagConflictBundle.tagConflicts;
      for (var i = 0; i < tagConflicts.length; i++) {
        if (!mounted || !_canContinueImport(isar)) return;
        final conflict = tagConflicts[i];
        final dialogResult = tagResolutionForRemaining != null
            ? ConflictDialogResult<ImportTagConflictResolution>(
                resolution: tagResolutionForRemaining,
                applyToRemaining: true,
              )
            : await showImportTagConflictDialog(
                context,
                conflict,
                index: i + 1,
                total: tagConflicts.length,
              );
        if (!mounted || !_canContinueImport(isar)) return;
        if (dialogResult == null) {
          return;
        }
        final tagUuid = conflict.sharedTag.tagUuid;
        tagResolutions[scopedTagUuidKey(conflict.sharedTag.mapName, tagUuid)] =
            dialogResult.resolution;
        if (dialogResult.applyToRemaining) {
          tagResolutionForRemaining = dialogResult.resolution;
        }
      }

      final areaConflicts = await dataService.collectAreaConflicts(
        preview,
        selectedIdsSnapshot,
        tagResolutions: tagResolutions,
        mode: widget.importMode,
      );
      if (!mounted || !_canContinueImport(isar)) return;
      for (var i = 0; i < areaConflicts.length; i++) {
        if (!mounted || !_canContinueImport(isar)) return;
        final conflict = areaConflicts[i];
        final dialogResult = areaResolutionForRemaining != null
            ? ConflictDialogResult<ImportAreaConflictResolution>(
                resolution: areaResolutionForRemaining,
                applyToRemaining: true,
              )
            : await showImportAreaConflictDialog(
                context,
                conflict,
                index: i + 1,
                total: areaConflicts.length,
              );
        if (!mounted || !_canContinueImport(isar)) return;
        if (dialogResult == null) {
          return;
        }
        areaResolutions[scopedTagUuidKey(conflict.mapName, conflict.tagUuid)] =
            dialogResult.resolution;
        if (dialogResult.applyToRemaining) {
          areaResolutionForRemaining = dialogResult.resolution;
        }
      }

      if (!mounted || !_canContinueImport(isar)) return;
      final result = await dataService.importFromPreview(
        preview,
        selectedIdsSnapshot,
        tagResolutions: tagResolutions,
        areaResolutions: areaResolutions,
        mode: widget.importMode,
      );
      if (!mounted || !isar.isOpen) return;

      _popScreen(result);
    } catch (e) {
      if (!mounted || !isar.isOpen) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('导入失败: $e'), backgroundColor: Colors.red),
      );
    } finally {
      if (mounted) {
        setState(() => _isImporting = false);
      } else {
        _isImporting = false;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoading) {
      return Scaffold(
        appBar: AppBar(title: const Text('加载中...')),
        body: const Center(child: CircularProgressIndicator()),
      );
    }

    if (_error != null) {
      return PopScope<dynamic>(
        canPop: !_isClosing,
        onPopInvokedWithResult: (didPop, _) {
          if (didPop) {
            _isClosing = true;
          }
        },
        child: Scaffold(
          appBar: AppBar(title: const Text('导入预览')),
          body: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Icon(Icons.error_outline, size: 64, color: Colors.red),
                  const SizedBox(height: 16),
                  Text(_error!, style: const TextStyle(color: Colors.red)),
                  const SizedBox(height: 16),
                  ElevatedButton(
                    onPressed: _popScreen,
                    child: const Text('返回'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    final preview = _preview!;
    final isBusy = _isImporting || _isClosing || _isNavigating;
    final Widget screen;
    if (widget.importMode == ImportPackageMode.lanSync &&
        preview.canApplyTombstones &&
        preview.totalCount == 0 &&
        (preview.grenadeTombstones.isNotEmpty ||
            preview.entityTombstones.isNotEmpty)) {
      screen = _buildTombstoneOnlyScreen(preview);
    } else if (preview.isMultiMap && _selectedMap == null) {
      screen = ImportPreviewMapSelectionView(
        preview: preview,
        isar: ref.read(isarProvider),
        enabled: !isBusy,
        onSelectMap: (mapName) {
          if (_isImporting || _isClosing || _isNavigating) return;
          setState(() {
            _selectedMap = mapName;
            _filterType = null;
          });
        },
        bottomBar: _buildBottomActionBar(preview),
      );
    } else {
      screen = _buildGrenadeListScreen(preview);
    }

    return PopScope<dynamic>(
      canPop: !_isClosing &&
          !_isImporting &&
          !_isNavigating &&
          !(preview.isMultiMap && _selectedMap != null),
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) {
          _isClosing = true;
          return;
        }
        if (_isImporting || _isNavigating) return;
        if (preview.isMultiMap && _selectedMap != null) {
          setState(() {
            _selectedMap = null;
            _filterType = null;
          });
        }
      },
      child: screen,
    );
  }

  Widget _buildMetadataChangeCard(PackagePreviewResult preview) {
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        leading: const Icon(Icons.sync_alt),
        title: const Text('元数据变更'),
        subtitle: Text(
          '标签 ${preview.changedTagCount} · 区域 ${preview.changedAreaCount} · 地图 ${preview.changedMapCount} · 收藏夹 ${preview.changedFavoriteFolderCount} · 爆点分组 ${preview.changedImpactGroupCount}',
        ),
      ),
    );
  }

  Widget _buildTombstoneOnlyScreen(PackagePreviewResult preview) {
    final tombstones = _getCurrentTombstones();
    final entityTombstones = _getCurrentEntityTombstones();
    return Scaffold(
      appBar: AppBar(title: const Text('删除同步预览')),
      body: Column(
        children: [
          LegacyPackageNoticeBanner(visible: preview.isLegacyPackage),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              children: [
                if (_metadataChangeCount() > 0)
                  _buildMetadataChangeCard(preview),
                ...tombstones.map(_buildTombstoneTile),
                ...entityTombstones.map(
                  (item) => ImportPreviewEntityTombstoneTile(item: item),
                ),
              ],
            ),
          ),
          _buildBottomActionBar(preview),
        ],
      ),
    );
  }

  Widget _buildGrenadeListScreen(PackagePreviewResult preview) {
    final mapGrenades = _getCurrentMapGrenades();
    final grenades = _getCurrentGrenades();
    final tombstones = _getCurrentTombstones();
    final entityTombstones = _getCurrentEntityTombstones();
    final currentIds = grenades.map((g) => g.uniqueId).toSet();
    final selectedInCurrent =
        currentIds.where((id) => _selectedIds.contains(id)).length;
    final isBusy = _isImporting || _isClosing || _isNavigating;
    final hasVisibleItems = grenades.isNotEmpty ||
        _metadataChangeCount() > 0 ||
        tombstones.isNotEmpty ||
        entityTombstones.isNotEmpty;

    return Scaffold(
      appBar: AppBar(
        title: Text(_selectedMap ?? '道具列表'),
        leading: preview.isMultiMap
            ? IconButton(
                icon: const Icon(Icons.arrow_back),
                onPressed: isBusy
                    ? null
                    : () => setState(() {
                          _selectedMap = null;
                          _filterType = null;
                        }),
              )
            : null,
      ),
      body: Column(
        children: [
          LegacyPackageNoticeBanner(visible: preview.isLegacyPackage),
          if (mapGrenades.isNotEmpty)
            ImportPreviewTypeFilterBar(
              selectedType: _filterType,
              enabled: !isBusy,
              onTypeChanged: (type) {
                if (_isImporting || _isClosing || _isNavigating) return;
                setState(() => _filterType = type);
              },
            ),
          if (grenades.isNotEmpty)
            ImportPreviewSelectAllBar(
              selectedInCurrent: selectedInCurrent,
              currentTotal: grenades.length,
              totalSelectedCount: _selectedIds.length,
              enabled: !isBusy,
              onToggleSelectAll: _toggleSelectAll,
            ),
          Expanded(
            child: !hasVisibleItems
                ? const Center(
                    child: Text('无匹配的道具', style: TextStyle(color: Colors.grey)),
                  )
                : ListView(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    children: [
                      if (grenades.isEmpty && _metadataChangeCount() > 0)
                        _buildMetadataChangeCard(preview),
                      ...grenades.map(
                        (grenade) => ImportPreviewGrenadeTile(
                          grenade: grenade,
                          isSelected: _selectedIds.contains(grenade.uniqueId),
                          enabled: !isBusy,
                          onChanged: (selected) {
                            if (_isImporting || _isClosing || _isNavigating) {
                              return;
                            }
                            setState(() {
                              if (selected) {
                                _selectedIds.add(grenade.uniqueId);
                              } else {
                                _selectedIds.remove(grenade.uniqueId);
                              }
                            });
                          },
                          onPreview: () => _openGrenadePreview(
                            () => GrenadePreviewScreen(
                              grenade: grenade,
                              memoryImages: preview.memoryImages,
                              packageFilePath: preview.filePath,
                              packageFileHashes: preview.packageFileHashes,
                              packageFileSizes: preview.packageFileSizes,
                            ),
                          ),
                        ),
                      ),
                      if (tombstones.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        Text(
                          '删除记录',
                          style:
                              Theme.of(context).textTheme.titleSmall?.copyWith(
                                    fontWeight: FontWeight.bold,
                                  ),
                        ),
                        const SizedBox(height: 8),
                        ...tombstones.map(_buildTombstoneTile),
                      ],
                      if (entityTombstones.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        Text(
                          '其他删除记录',
                          style:
                              Theme.of(context).textTheme.titleSmall?.copyWith(
                                    fontWeight: FontWeight.bold,
                                  ),
                        ),
                        const SizedBox(height: 8),
                        ...entityTombstones.map(
                          (item) => ImportPreviewEntityTombstoneTile(
                            item: item,
                          ),
                        ),
                      ],
                    ],
                  ),
          ),
          _buildBottomActionBar(preview),
        ],
      ),
    );
  }

  Future<void> _openGrenadePreview(Widget Function() builder) async {
    if (_isImporting ||
        _isClosing ||
        _isNavigating ||
        !(ModalRoute.of(context)?.isCurrent ?? true)) {
      return;
    }
    setState(() => _isNavigating = true);
    try {
      await Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => builder()),
      );
    } finally {
      if (mounted) {
        setState(() => _isNavigating = false);
      } else {
        _isNavigating = false;
      }
    }
  }

  Widget _buildTombstoneTile(PackageGrenadeTombstoneData item) {
    final localGrenade = _localTombstoneItems[item.uniqueId];
    return ImportPreviewTombstoneTile(
      item: item,
      localGrenade: localGrenade,
      onPreviewLocal:
          localGrenade == null || _isImporting || _isClosing || _isNavigating
              ? null
              : () => _openGrenadePreview(
                    () => GrenadePreviewScreen(
                      grenade: localGrenade,
                      memoryImages: const {},
                    ),
                  ),
    );
  }

  Widget _buildBottomActionBar(PackagePreviewResult preview) {
    final allowedMapNames = resolveImportAllowedMapNames(preview, _selectedIds);
    final tombstoneCount = _tombstoneCount(preview, allowedMapNames);
    final metadataCount = preview.metadataChangeCountForMaps(allowedMapNames);
    final hasImportableGrenades =
        collectImportableGrenadeIds(preview).isNotEmpty;
    final blockDeselectedAll = hasImportableGrenades && _selectedIds.isEmpty;
    final effectiveMetadataCount = blockDeselectedAll ? 0 : metadataCount;
    final effectiveTombstoneCount = blockDeselectedAll ? 0 : tombstoneCount;
    final allowEmptyConfirm = !blockDeselectedAll &&
        widget.importMode == ImportPackageMode.lanSync &&
        !hasImportableGrenades &&
        effectiveMetadataCount == 0 &&
        effectiveTombstoneCount == 0;
    return AbsorbPointer(
      absorbing: _isNavigating || _isClosing,
      child: ImportPreviewBottomActionBar(
        grenadeCount: _selectedIds.length,
        metadataCount: effectiveMetadataCount,
        tombstoneCount: effectiveTombstoneCount,
        allowEmptyConfirm: allowEmptyConfirm,
        isImporting: _isImporting,
        onImport: _doImport,
      ),
    );
  }
}
