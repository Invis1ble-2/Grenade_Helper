import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:isar_community/isar.dart';

import '../models.dart';
import '../providers.dart';
import '../services/map_management_service.dart';
import 'export_select_screen.dart';

/// 道具导出与分享入口页
class ShareScreen extends ConsumerStatefulWidget {
  const ShareScreen({super.key});

  @override
  ConsumerState<ShareScreen> createState() => _ShareScreenState();
}

class _ShareScreenState extends ConsumerState<ShareScreen> {
  int _grenadeCount = 0;
  int _singleGrenadeMapCount = 0;
  int _mapsWithDataCount = 0;
  bool _isInitialized = false;
  bool _isNavigating = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_loadData());
    });
  }

  void _finishInitialized() {
    if (mounted && !_isInitialized) {
      setState(() => _isInitialized = true);
    }
  }

  Future<void> _loadData() async {
    final isar = ref.read(isarProvider);
    if (!isar.isOpen) {
      _finishInitialized();
      return;
    }
    await MapManagementService.flushRegisteredPendingDeletes(isar);
    if (!mounted || !isar.isOpen) {
      _finishInitialized();
      return;
    }
    try {
      final maps = isar.gameMaps.where().findAllSync();
      final grenades = isar.grenades.where().findAllSync();
      // 预计算统计数据到内存状态，避免 build 期同步查库
      final mapStats = <String, int>{};
      for (final g in grenades) {
        if (!isar.isOpen) {
          _finishInitialized();
          return;
        }
        if (!g.layer.isLoaded) g.layer.loadSync();
        final layer = g.layer.isLoaded ? g.layer.value : null;
        if (layer != null && !layer.map.isLoaded) layer.map.loadSync();
        final mapName = (layer != null && layer.map.isLoaded)
            ? (layer.map.value?.name ?? '未知')
            : '未知';
        mapStats[mapName] = (mapStats[mapName] ?? 0) + 1;
      }
      var mapsWithDataCount = 0;
      for (final map in maps) {
        if (!isar.isOpen) {
          _finishInitialized();
          return;
        }
        if (!map.layers.isLoaded) map.layers.loadSync();
        for (final layer in map.layers) {
          if (!isar.isOpen) {
            _finishInitialized();
            return;
          }
          if (!layer.grenades.isLoaded) layer.grenades.loadSync();
          if (layer.grenades.isNotEmpty) {
            mapsWithDataCount++;
            break;
          }
        }
      }
      if (!mounted) return;
      setState(() {
        _grenadeCount = grenades.length;
        _singleGrenadeMapCount = mapStats.length;
        _mapsWithDataCount = mapsWithDataCount;
        _isInitialized = true;
      });
    } on IsarError {
      if (isar.isOpen) rethrow;
      _finishInitialized();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_isInitialized) {
      return Scaffold(
        appBar: AppBar(title: const Text('分享')),
        body: const Center(child: CircularProgressIndicator()),
      );
    }

    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('分享'),
          bottom: const TabBar(
            indicatorColor: Colors.orange,
            labelColor: Colors.orange,
            unselectedLabelColor: Colors.grey,
            tabs: [
              Tab(text: '选择道具'),
              Tab(text: '选择地图'),
            ],
          ),
        ),
        body: TabBarView(
          children: [
            _buildSingleGrenadeTab(context),
            _buildMapTab(context),
          ],
        ),
      ),
    );
  }

  Widget _buildSingleGrenadeTab(BuildContext context) {
    if (_grenadeCount == 0) {
      return const Center(
        child: Text('暂无道具数据', style: TextStyle(color: Colors.grey)),
      );
    }

    return _buildModeTab(
      context,
      icon: Icons.checklist,
      accentColor: Colors.blueAccent,
      headline: '数据库中共有 $_grenadeCount 个道具',
      subline: '分布在 $_singleGrenadeMapCount 张地图中',
      buttonLabel: '选择要分享的道具',
      helperText: '可以按地图筛选，选择具体要分享的道具',
      exportMode: 0,
    );
  }

  Widget _buildMapTab(BuildContext context) {
    if (_mapsWithDataCount == 0) {
      return const Center(
        child: Text('暂无可分享的地图数据', style: TextStyle(color: Colors.grey)),
      );
    }

    return _buildModeTab(
      context,
      icon: Icons.map,
      accentColor: Colors.orange,
      headline: '共有 $_mapsWithDataCount 张地图包含道具',
      subline: '总计 $_grenadeCount 个道具',
      buttonLabel: '选择要分享的地图',
      helperText: '选择地图后，将导出所选地图的全部道具',
      exportMode: 1,
    );
  }

  Widget _buildModeTab(
    BuildContext context, {
    required IconData icon,
    required Color accentColor,
    required String headline,
    required String subline,
    required String buttonLabel,
    required String helperText,
    required int exportMode,
  }) {
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: constraints.maxHeight),
          child: Center(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 80, color: accentColor),
                const SizedBox(height: 20),
                Text(headline, style: const TextStyle(fontSize: 18)),
                const SizedBox(height: 8),
                Text(subline, style: TextStyle(color: Colors.grey[600])),
                const SizedBox(height: 40),
                ElevatedButton.icon(
                  onPressed: () async {
                    if (_isNavigating ||
                        !(ModalRoute.of(context)?.isCurrent ?? true)) {
                      return;
                    }
                    _isNavigating = true;
                    try {
                      await Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => ExportSelectScreen(mode: exportMode),
                        ),
                      );
                    } finally {
                      _isNavigating = false;
                    }
                    if (mounted) await _loadData();
                  },
                  icon: const Icon(Icons.check_box),
                  label: Text(buttonLabel, style: const TextStyle(fontSize: 16)),
                  style: ElevatedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 30,
                      vertical: 15,
                    ),
                    backgroundColor: accentColor,
                    foregroundColor: Colors.white,
                  ),
                ),
                const SizedBox(height: 20),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 40),
                  child: Text(
                    helperText,
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.grey),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
