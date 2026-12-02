import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:isar_community/isar.dart';

import '../models.dart';
import '../providers.dart';
import '../services/data_service.dart';
import '../services/map_management_service.dart';
import 'export_select/export_bottom_action_bar.dart';
import 'export_select/export_select_views.dart';
import 'grenade_detail_screen.dart';

/// 导出选择界面
class ExportSelectScreen extends ConsumerStatefulWidget {
  /// 0=选择道具(从所有道具), 1=选择地图, 2=从指定地图选择道具
  final int mode;
  final GameMap? singleMap;

  const ExportSelectScreen({
    super.key,
    required this.mode,
    this.singleMap,
  });

  @override
  ConsumerState<ExportSelectScreen> createState() => _ExportSelectScreenState();
}

class _ExportSelectScreenState extends ConsumerState<ExportSelectScreen> {
  bool _isLoading = true;
  bool _isExporting = false;
  bool _isNavigating = false;
  bool _isEstimating = false;
  int _estimateRequestId = 0;
  ExportPackageEstimate? _exportEstimate;
  String? _estimateError;

  int _loadGen = 0;

  List<GameMap> _maps = [];
  Map<String, List<Grenade>> _grenadesByMap = {};
  Set<String> _selectedMapNames = {};
  Set<int> _selectedGrenadeIds = {};
  String? _currentMapName;
  int? _filterType;

  @override
  void initState() {
    super.initState();
    unawaited(_loadData());
  }

  void _stopLoading(int gen) {
    if (mounted && gen == _loadGen && _isLoading) {
      setState(() => _isLoading = false);
    }
  }

  Future<void> _loadData({bool preserveSelection = false}) async {
    final gen = ++_loadGen;
    final isar = ref.read(isarProvider);
    if (!isar.isOpen) {
      _stopLoading(gen);
      return;
    }
    await MapManagementService.flushRegisteredPendingDeletes(isar);
    if (!mounted || gen != _loadGen || !isar.isOpen) {
      _stopLoading(gen);
      return;
    }

    try {
      final maps = isar.gameMaps.where().findAllSync();
      final grenadesByMap = <String, List<Grenade>>{};

      for (final map in maps) {
        if (!isar.isOpen) {
          _stopLoading(gen);
          return;
        }
        map.layers.loadSync();
        final grenades = <Grenade>[];
        for (final layer in map.layers) {
          if (!isar.isOpen) {
            _stopLoading(gen);
            return;
          }
          layer.grenades.loadSync();
          for (final g in layer.grenades) {
            if (!isar.isOpen) {
              _stopLoading(gen);
              return;
            }
            g.layer.loadSync();
            if (g.layer.isLoaded) {
              g.layer.value?.map.loadSync();
            }
            grenades.add(g);
          }
        }
        if (grenades.isNotEmpty) {
          grenadesByMap[map.name] = grenades;
        }
      }

      final validGrenadeIds = <int>{
        for (final list in grenadesByMap.values) ...list.map((g) => g.id),
      };
      if (preserveSelection) {
        _selectedMapNames.retainWhere(grenadesByMap.containsKey);
        _selectedGrenadeIds.retainWhere(validGrenadeIds.contains);
        if (_currentMapName != null &&
            !grenadesByMap.containsKey(_currentMapName)) {
          _currentMapName = null;
          _filterType = null;
        }
      } else if (widget.mode == 1) {
        // 按模式初始化默认全选范围
        _selectedMapNames = grenadesByMap.keys.toSet();
      } else if (widget.mode == 2 && widget.singleMap != null) {
        _currentMapName = widget.singleMap!.name;
        final mapGrenades = grenadesByMap[_currentMapName] ?? const <Grenade>[];
        _selectedGrenadeIds = mapGrenades.map((g) => g.id).toSet();
      } else {
        _selectedGrenadeIds = Set<int>.of(validGrenadeIds);
      }

      setState(() {
        _maps = maps;
        _grenadesByMap = grenadesByMap;
        _isLoading = false;
      });
      _refreshExportEstimate();
    } on IsarError {
      if (isar.isOpen) rethrow;
      _stopLoading(gen);
    }
  }

  List<Grenade> _getCurrentGrenades() {
    if (_currentMapName == null) return [];
    final grenades = _grenadesByMap[_currentMapName] ?? [];
    if (_filterType == null) return grenades;
    return grenades.where((g) => g.type == _filterType).toList();
  }

  void _toggleSelectAllGrenades() {
    if (_isExporting || _isNavigating) return;
    final currentIds = _getCurrentGrenades().map((g) => g.id).toSet();
    final allSelected =
        currentIds.every((id) => _selectedGrenadeIds.contains(id));

    _updateSelectionState(() {
      if (allSelected) {
        _selectedGrenadeIds.removeAll(currentIds);
      } else {
        _selectedGrenadeIds.addAll(currentIds);
      }
    });
  }

  void _toggleSelectAllMaps() {
    if (_isExporting || _isNavigating) return;
    final allMaps = _grenadesByMap.keys.toSet();
    final allSelected =
        allMaps.every((name) => _selectedMapNames.contains(name));

    _updateSelectionState(() {
      if (allSelected) {
        _selectedMapNames.clear();
      } else {
        _selectedMapNames = allMaps;
      }
    });
  }

  void _updateSelectionState(VoidCallback change) {
    if (_isExporting || _isNavigating) return;
    setState(change);
    _refreshExportEstimate();
  }

  List<Grenade> _getSelectedGrenadesForExport() {
    final result = <Grenade>[];
    if (widget.mode == 1) {
      for (final mapName in _selectedMapNames) {
        result.addAll(_grenadesByMap[mapName] ?? const <Grenade>[]);
      }
      return result;
    }
    for (final grenades in _grenadesByMap.values) {
      result.addAll(
        grenades.where((g) => _selectedGrenadeIds.contains(g.id)),
      );
    }
    return result;
  }

  Future<void> _refreshExportEstimate() async {
    final grenades = _getSelectedGrenadesForExport();
    final requestId = ++_estimateRequestId;

    if (grenades.isEmpty) {
      if (!mounted) return;
      setState(() {
        _isEstimating = false;
        _exportEstimate = null;
        _estimateError = null;
      });
      return;
    }

    final isar = ref.read(isarProvider);
    if (!isar.isOpen) return;

    setState(() {
      _isEstimating = true;
      _estimateError = null;
    });

    try {
      final dataService = DataService(isar);
      final estimate = await dataService.estimateExportPackage(grenades);
      if (!mounted || requestId != _estimateRequestId || !isar.isOpen) return;
      setState(() {
        _isEstimating = false;
        _exportEstimate = estimate;
      });
    } catch (_) {
      if (!mounted || requestId != _estimateRequestId || !isar.isOpen) return;
      setState(() {
        _isEstimating = false;
        _exportEstimate = null;
        _estimateError = '无法估算导出包体';
      });
    }
  }

  Future<void> _doExport() async {
    if (_isExporting ||
        _isNavigating ||
        !(ModalRoute.of(context)?.isCurrent ?? true)) {
      return;
    }
    Isar? activeIsar;
    try {
      final grenadesToExport = _getSelectedGrenadesForExport();
      if (grenadesToExport.isEmpty) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('未选择任何道具'),
              backgroundColor: Colors.orange,
            ),
          );
        }
        return;
      }

      if ((_exportEstimate?.exceedsLimit ?? false) && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '预计导出包体 ${DataService.formatBytes(_exportEstimate!.estimatedPackageBytes)}，'
              '已超过上限 ${DataService.formatBytes(_exportEstimate!.limitBytes)}',
            ),
            backgroundColor: Colors.red,
          ),
        );
        return;
      }

      setState(() => _isExporting = true);

      // 让出主线程一帧以先渲染加载态指示器
      await Future.delayed(const Duration(milliseconds: 50));
      if (!mounted || !(ModalRoute.of(context)?.isCurrent ?? true)) return;

      final isar = ref.read(isarProvider);
      activeIsar = isar;
      if (!isar.isOpen) return;
      final aliveGrenades = <Grenade>[];
      final seenIds = <int>{};
      for (final candidate in grenadesToExport) {
        if (!seenIds.add(candidate.id)) continue;
        if (!mounted ||
            !isar.isOpen ||
            !(ModalRoute.of(context)?.isCurrent ?? true)) {
          return;
        }
        final fresh = await isar.grenades.get(candidate.id);
        if (!mounted ||
            !isar.isOpen ||
            !(ModalRoute.of(context)?.isCurrent ?? true)) {
          return;
        }
        if (fresh == null) continue;
        await fresh.layer.load();
        if (!mounted ||
            !isar.isOpen ||
            !(ModalRoute.of(context)?.isCurrent ?? true)) {
          return;
        }
        final layer = fresh.layer.isLoaded ? fresh.layer.value : null;
        if (layer == null) continue;
        await layer.map.load();
        if (!mounted ||
            !isar.isOpen ||
            !(ModalRoute.of(context)?.isCurrent ?? true)) {
          return;
        }
        if ((layer.map.isLoaded ? layer.map.value : null) == null) continue;
        aliveGrenades.add(fresh);
      }
      if (!mounted ||
          !isar.isOpen ||
          !(ModalRoute.of(context)?.isCurrent ?? true)) {
        return;
      }
      if (aliveGrenades.isEmpty) {
        setState(() => _isExporting = false);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('所选道具已不存在，已刷新列表'),
            backgroundColor: Colors.orange,
          ),
        );
        await _loadData(preserveSelection: true);
        return;
      }

      final dataService = DataService(isar);
      await dataService.exportSelectedGrenades(context, aliveGrenades);
    } catch (e) {
      if (e is IsarError && !(activeIsar?.isOpen ?? true)) {
        return;
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('导出失败: $e'), backgroundColor: Colors.red),
        );
      }
    } finally {
      if (mounted) {
        if (_isExporting) {
          setState(() => _isExporting = false);
        }
      } else {
        _isExporting = false;
      }
    }
  }

  Widget _buildBottomActionBar(bool enabled) {
    final count = widget.mode == 1
        ? _selectedMapNames.fold<int>(
            0,
            (sum, name) => sum + (_grenadesByMap[name]?.length ?? 0),
          )
        : _selectedGrenadeIds.length;

    return AbsorbPointer(
      absorbing: _isNavigating,
      child: ExportBottomActionBar(
        enabled: enabled,
        selectedCount: count,
        isExporting: _isExporting,
        isEstimating: _isEstimating,
        exportEstimate: _exportEstimate,
        estimateError: _estimateError,
        onExport: _doExport,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoading) {
      return Scaffold(
        appBar: AppBar(title: const Text('选择要分享的内容')),
        body: const Center(child: CircularProgressIndicator()),
      );
    }

    final mapsWithGrenades =
        _maps.where((m) => _grenadesByMap.containsKey(m.name)).toList();

    final Widget content;
    if (widget.mode == 1) {
      content = ExportMapSelectView(
        mapsWithGrenades: mapsWithGrenades,
        grenadesByMap: _grenadesByMap,
        selectedMapNames: _selectedMapNames,
        onToggleSelectAll: _toggleSelectAllMaps,
        onToggleMap: (mapName, selected) {
          _updateSelectionState(() {
            if (selected) {
              _selectedMapNames.add(mapName);
            } else {
              _selectedMapNames.remove(mapName);
            }
          });
        },
        bottomBar: _buildBottomActionBar(_selectedMapNames.isNotEmpty),
      );
    } else if (widget.mode == 0 && _currentMapName == null) {
      content = ExportMapListForGrenadeView(
        mapsWithGrenades: mapsWithGrenades,
        grenadesByMap: _grenadesByMap,
        selectedGrenadeIds: _selectedGrenadeIds,
        onToggleAllMaps: (allSelected) {
          _updateSelectionState(() {
            if (allSelected) {
              _selectedGrenadeIds.clear();
            } else {
              for (final grenades in _grenadesByMap.values) {
                _selectedGrenadeIds.addAll(grenades.map((g) => g.id));
              }
            }
          });
        },
        onToggleMapGrenades: (mapGrenades, selectAll) {
          _updateSelectionState(() {
            final ids = mapGrenades.map((g) => g.id);
            if (selectAll) {
              _selectedGrenadeIds.addAll(ids);
            } else {
              _selectedGrenadeIds.removeAll(ids);
            }
          });
        },
        onOpenMap: (mapName) {
          if (_isExporting ||
              _isNavigating ||
              !(ModalRoute.of(context)?.isCurrent ?? true)) {
            return;
          }
          setState(() {
            _currentMapName = mapName;
            _filterType = null;
          });
        },
        bottomBar: _buildBottomActionBar(_selectedGrenadeIds.isNotEmpty),
      );
    } else {
      content = _buildGrenadeListScreen();
    }

    return PopScope(
      canPop: !_isExporting && !_isNavigating,
      child: content,
    );
  }

  Future<void> _previewGrenade(Grenade grenade) async {
    if (_isExporting ||
        _isNavigating ||
        !(ModalRoute.of(context)?.isCurrent ?? true)) {
      return;
    }
    setState(() => _isNavigating = true);
    try {
      await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => GrenadeDetailScreen(
            grenadeId: grenade.id,
            isEditing: false,
          ),
        ),
      );
      if (!mounted) return;
      final isar = ref.read(isarProvider);
      if (!isar.isOpen) return;
      final refreshed = await isar.grenades.get(grenade.id);
      if (!mounted || !isar.isOpen) return;
      if (refreshed != null) {
        await refreshed.layer.load();
        if (!mounted || !isar.isOpen) return;
        await refreshed.layer.value?.map.load();
      }
      if (!mounted || !isar.isOpen) return;
      setState(() {
        for (final entry in _grenadesByMap.entries.toList()) {
          final list = entry.value;
          final idx = list.indexWhere((g) => g.id == grenade.id);
          if (idx == -1) continue;
          if (refreshed != null) {
            list[idx] = refreshed;
          } else {
            list.removeAt(idx);
            _selectedGrenadeIds.remove(grenade.id);
            if (list.isEmpty) {
              _grenadesByMap.remove(entry.key);
              _selectedMapNames.remove(entry.key);
            }
          }
          break;
        }
      });
      _refreshExportEstimate();
    } on IsarError {
      if (ref.read(isarProvider).isOpen) rethrow;
    } finally {
      if (mounted) {
        setState(() => _isNavigating = false);
      } else {
        _isNavigating = false;
      }
    }
  }

  Widget _buildGrenadeListScreen() {
    final grenades = _getCurrentGrenades();
    final currentIds = grenades.map((g) => g.id).toSet();
    final selectedInCurrent =
        currentIds.where((id) => _selectedGrenadeIds.contains(id)).length;
    final allSelected =
        grenades.isNotEmpty && selectedInCurrent == grenades.length;
    final isPartial = selectedInCurrent > 0 && !allSelected;

    return PopScope(
      canPop: !_isExporting &&
          !_isNavigating &&
          (widget.mode != 0 || _currentMapName == null),
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop &&
            !_isExporting &&
            !_isNavigating &&
            widget.mode == 0 &&
            _currentMapName != null) {
          setState(() {
            _currentMapName = null;
            _filterType = null;
          });
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(_currentMapName ?? '选择道具'),
          leading: widget.mode == 0
              ? IconButton(
                  icon: const Icon(Icons.arrow_back),
                  onPressed: _isExporting || _isNavigating
                      ? null
                      : () => setState(() {
                            _currentMapName = null;
                            _filterType = null;
                          }),
                )
              : null,
        ),
        body: Column(
          children: [
            ExportTypeFilterBar(
              selectedType: _filterType,
              onTypeChanged: (type) {
                if (_isExporting || _isNavigating) return;
                setState(() => _filterType = type);
              },
            ),
            ExportSelectAllBar(
              value: isPartial ? null : allSelected,
              tristate: isPartial,
              label: '全选 ($selectedInCurrent/${grenades.length})',
              onToggle: _toggleSelectAllGrenades,
              trailing: Text(
                '共选 ${_selectedGrenadeIds.length} 个',
                style: TextStyle(color: Colors.grey[600], fontSize: 12),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            Expanded(
              child: grenades.isEmpty
                  ? const Center(
                      child:
                          Text('无匹配的道具', style: TextStyle(color: Colors.grey)),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      itemCount: grenades.length,
                      itemBuilder: (context, index) {
                        final grenade = grenades[index];
                        return ExportGrenadeTile(
                          grenade: grenade,
                          isSelected: _selectedGrenadeIds.contains(grenade.id),
                          onChanged: (selected) {
                            _updateSelectionState(() {
                              if (selected) {
                                _selectedGrenadeIds.add(grenade.id);
                              } else {
                                _selectedGrenadeIds.remove(grenade.id);
                              }
                            });
                          },
                          onPreview: () => _previewGrenade(grenade),
                        );
                      },
                    ),
            ),
            _buildBottomActionBar(_selectedGrenadeIds.isNotEmpty),
          ],
        ),
      ),
    );
  }
}
