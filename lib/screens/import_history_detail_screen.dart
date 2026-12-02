import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models.dart';
import '../providers.dart';
import '../services/data_service.dart';
import '../widgets/grenade_type_icon.dart';
import 'grenade_detail_screen.dart';

/// 导入历史详情页面
class ImportHistoryDetailScreen extends ConsumerStatefulWidget {
  final int historyId;

  const ImportHistoryDetailScreen({super.key, required this.historyId});

  @override
  ConsumerState<ImportHistoryDetailScreen> createState() =>
      _ImportHistoryDetailScreenState();
}

class _ImportHistoryDetailScreenState
    extends ConsumerState<ImportHistoryDetailScreen> {
  ImportHistory? _history;
  List<Grenade> _grenades = [];
  List<GrenadePreviewItem> _fallbackGrenades = [];
  bool _isLoading = true;
  bool _isNavigatingDetail = false;
  int _loadGen = 0;

  @override
  void initState() {
    super.initState();
    _loadData();
  }

  void _stopLoading(int gen) {
    if (mounted && gen == _loadGen && _isLoading) {
      setState(() => _isLoading = false);
    }
  }

  Future<void> _loadData() async {
    final gen = ++_loadGen;
    final isar = ref.read(isarProvider);
    if (!isar.isOpen) {
      _stopLoading(gen);
      return;
    }
    try {
      final history = await isar.importHistorys.get(widget.historyId);
      if (!mounted || gen != _loadGen || !isar.isOpen) {
        _stopLoading(gen);
        return;
      }

      if (history != null) {
        await history.grenades.load();
        if (!mounted || gen != _loadGen || !isar.isOpen) {
          _stopLoading(gen);
          return;
        }
        final linkedGrenades = history.grenades.toList()
          ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
        // 预加载关联道具的楼层与地图链接，避免 build 期访问未加载链接
        for (final grenade in linkedGrenades) {
          if (!isar.isOpen) {
            _stopLoading(gen);
            return;
          }
          if (!grenade.layer.isLoaded) await grenade.layer.load();
          final layer = grenade.layer.isLoaded ? grenade.layer.value : null;
          if (layer != null && !layer.map.isLoaded) await layer.map.load();
          if (!mounted || gen != _loadGen || !isar.isOpen) {
            _stopLoading(gen);
            return;
          }
        }
        final fallbackGrenades = linkedGrenades.isEmpty
            ? await _loadGrenadesFromOriginalPackage(history.fileName)
            : const <GrenadePreviewItem>[];
        if (!mounted || gen != _loadGen) return;
        setState(() {
          _history = history;
          _grenades = linkedGrenades;
          _fallbackGrenades = fallbackGrenades;
          _isLoading = false;
        });
      } else {
        setState(() => _isLoading = false);
      }
    } on IsarError {
      if (isar.isOpen) rethrow;
      _stopLoading(gen);
    }
  }

  Future<List<GrenadePreviewItem>> _loadGrenadesFromOriginalPackage(
    String fileName,
  ) async {
    final packageFile = await _locateOriginalPackage(fileName);
    if (packageFile == null) return const [];

    try {
      final isar = ref.read(isarProvider);
      if (!isar.isOpen) return const [];
      final dataService = DataService(isar);
      final preview = await dataService.previewPackage(packageFile.path);
      if (preview == null) return const [];
      return preview.grenadesByMap.values.expand((e) => e).toList(
            growable: false,
          )..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    } catch (_) {
      return const [];
    }
  }

  Future<File?> _locateOriginalPackage(String fileName) async {
    final trimmed = fileName.trim();
    if (trimmed.isEmpty) return null;

    final tempDir = await getTemporaryDirectory();
    final candidates = <String>[
      p.join(tempDir.path, trimmed),
      p.join(tempDir.path, 'lan_sync_inbox', trimmed),
    ];
    for (final candidate in candidates) {
      final file = File(candidate);
      if (await file.exists()) {
        return file;
      }
    }
    return null;
  }

  String _formatDate(DateTime date) {
    return '${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')} '
        '${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoading) {
      return Scaffold(
        appBar: AppBar(title: const Text('导入详情')),
        body: const Center(child: CircularProgressIndicator()),
      );
    }

    if (_history == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('导入详情')),
        body: const Center(child: Text('记录不存在')),
      );
    }

    final hasLinked = _grenades.isNotEmpty;
    final itemCount = hasLinked ? _grenades.length : _fallbackGrenades.length;

    return Scaffold(
      appBar: AppBar(title: Text(_history!.fileName)),
      body: Column(
        children: [
          Container(
            margin: const EdgeInsets.all(16),
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Column(
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const Icon(Icons.access_time, size: 16, color: Colors.grey),
                    const SizedBox(width: 4),
                    Flexible(
                      child: Text(
                        _formatDate(_history!.importedAt),
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: Colors.grey),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: _buildStatChip(
                        '新增',
                        _history!.newCount,
                        Colors.green,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: _buildStatChip(
                        '更新',
                        _history!.updatedCount,
                        Colors.orange,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: _buildStatChip(
                        '跳过',
                        _history!.skippedCount,
                        Colors.grey,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          if (!hasLinked && _fallbackGrenades.isNotEmpty)
            Container(
              margin: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(12),
              ),
              child: const Row(
                children: [
                  Icon(Icons.info_outline, size: 18, color: Colors.orange),
                  SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '历史关联记录缺失，当前列表已从原始同步包回读。',
                      style: TextStyle(fontSize: 12),
                    ),
                  ),
                ],
              ),
            ),
          Expanded(
            child: itemCount == 0
                ? const Center(child: Text('没有导入的道具记录'))
                : ListView.builder(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    itemCount: itemCount,
                    itemBuilder: (context, index) {
                      if (hasLinked) {
                        final grenade = _grenades[index];
                        final mapName = _resolveLinkedGrenadeMapName(grenade);
                        return _buildGrenadeCard(
                          type: grenade.type,
                          title: grenade.title,
                          subtitle: mapName,
                          onTap: () => _openGrenadeDetail(grenade.id),
                        );
                      }
                      final preview = _fallbackGrenades[index];
                      return _buildGrenadeCard(
                        type: preview.type,
                        title: preview.title,
                        subtitle: '${preview.mapName} / ${preview.layerName}',
                        onTap: () => _openFallbackGrenadeDetail(preview),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  String _resolveLinkedGrenadeMapName(Grenade grenade) {
    final isar = ref.read(isarProvider);
    if (!grenade.layer.isLoaded && isar.isOpen) {
      try {
        grenade.layer.loadSync();
      } on IsarError {
        if (isar.isOpen) rethrow;
      }
    }
    final layer = grenade.layer.isLoaded ? grenade.layer.value : null;
    if (layer != null && !layer.map.isLoaded && isar.isOpen) {
      try {
        layer.map.loadSync();
      } on IsarError {
        if (isar.isOpen) rethrow;
      }
    }
    final mapName =
        (layer != null && layer.map.isLoaded) ? layer.map.value?.name : null;
    return mapName ?? '未知地图';
  }

  Widget _buildGrenadeCard({
    required int type,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        leading: GrenadeTypeIcon(type: type, size: 22),
        title: Text(title),
        subtitle: Text(subtitle),
        trailing: const Icon(Icons.chevron_right),
        onTap: onTap,
      ),
    );
  }

  bool get _isCurrentRoute => ModalRoute.of(context)?.isCurrent ?? true;

  Future<void> _pushGrenadeDetail(int grenadeId) async {
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => GrenadeDetailScreen(
          grenadeId: grenadeId,
          isEditing: false,
        ),
      ),
    );
    if (!mounted) return;
    await _loadData();
  }

  Future<void> _openGrenadeDetail(int grenadeId) async {
    if (_isNavigatingDetail || !_isCurrentRoute) return;
    _isNavigatingDetail = true;
    try {
      await _pushGrenadeDetail(grenadeId);
    } finally {
      _isNavigatingDetail = false;
    }
  }

  Future<void> _openFallbackGrenadeDetail(
    GrenadePreviewItem previewItem,
  ) async {
    if (_isNavigatingDetail || !_isCurrentRoute) return;
    _isNavigatingDetail = true;
    final isar = ref.read(isarProvider);
    try {
      if (!isar.isOpen) return;
      final uniqueId = previewItem.uniqueId.trim();
      Grenade? grenade;
      if (uniqueId.isNotEmpty) {
        final allGrenades = await isar.grenades.where().findAll();
        if (!mounted || !isar.isOpen || !_isCurrentRoute) return;
        grenade = allGrenades
            .where((item) => (item.uniqueId ?? '').trim() == uniqueId)
            .firstOrNull;
      }
      if (!mounted || !_isCurrentRoute) return;
      if (grenade == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('本地未找到该道具，可能已被删除')),
        );
        return;
      }
      await _pushGrenadeDetail(grenade.id);
    } on IsarError {
      if (isar.isOpen) rethrow;
    } finally {
      _isNavigatingDetail = false;
    }
  }

  Widget _buildStatChip(String label, int count, Color color) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            count.toString(),
            style: TextStyle(
              fontSize: 24,
              fontWeight: FontWeight.bold,
              color: color,
            ),
          ),
        ),
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(label, style: const TextStyle(color: Colors.grey)),
        ),
      ],
    );
  }
}
