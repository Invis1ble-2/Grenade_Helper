import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../models/cloud_package.dart';
import '../providers.dart';
import '../services/cloud_package_service.dart';
import '../services/data/package_sync_helpers.dart';
import '../services/data_service.dart';
import '../utils/dialog_route_guards.dart';
import '../widgets/responsive_scale_box.dart';
import 'import_preview_screen.dart';

/// 在线云端道具库页面
class CloudPackagesScreen extends ConsumerStatefulWidget {
  const CloudPackagesScreen({super.key});

  @override
  ConsumerState<CloudPackagesScreen> createState() =>
      _CloudPackagesScreenState();
}

class _CloudPackagesScreenState extends ConsumerState<CloudPackagesScreen> {
  List<CloudPackage>? _packages;
  bool _isLoading = true;
  String? _error;
  String _selectedMap = 'all';
  final Set<String> _downloadingIds = {};
  bool _isOpeningPreview = false;
  final Map<String, ({String url, String taskKey, int token})>
      _activeDownloads = {};
  final Map<String, int> _latestDownloadTokenById = {};
  static int _downloadTokenSeq = 0;
  final Map<String, String?> _lastImportedDates = {};
  final Map<String, double> _downloadProgress = {};
  final TextEditingController _searchController = TextEditingController();
  String _searchQuery = '';
  int _loadRequestId = 0;

  bool get _hasBusyTask => _downloadingIds.isNotEmpty || _isOpeningPreview;

  bool _canAct(BuildContext context) => !_hasBusyTask && context.isCurrentRoute;

  void _clearDownloadState(String pkgId) {
    _downloadingIds.remove(pkgId);
    _downloadProgress.remove(pkgId);
  }

  @override
  void initState() {
    super.initState();
    _loadPackages();
  }

  @override
  void dispose() {
    for (final active in _activeDownloads.values.toList(growable: false)) {
      CloudPackageService.cancelDownload(active.taskKey);
    }
    _activeDownloads.clear();
    _latestDownloadTokenById.clear();
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _loadPackages() async {
    // 递增请求编号以屏蔽过期数据源回调
    final currentRequestId = ++_loadRequestId;

    setState(() {
      _isLoading = true;
      _error = null;
    });

    final index = await CloudPackageService.fetchIndex();
    if (!mounted || currentRequestId != _loadRequestId) return;

    if (index != null) {
      for (final pkg in index.packages) {
        _lastImportedDates[pkg.id] =
            await CloudPackageService.getLastImportedVersion(pkg.id);
      }

      if (!mounted || currentRequestId != _loadRequestId) return;

      setState(() {
        _packages = index.packages;
        _isLoading = false;
      });
    } else {
      setState(() {
        _error = '无法连接到云端仓库';
        _isLoading = false;
      });
    }
  }

  Future<void> _downloadAndImport(CloudPackage pkg) async {
    if (!_canAct(context)) return;
    final downloadUrl = pkg.getDownloadUrl(CloudPackageService.isUsingCDN);
    final token = ++_downloadTokenSeq;
    final taskKey = '${pkg.id}#$token';
    _latestDownloadTokenById[pkg.id] = token;
    _activeDownloads[pkg.id] = (
      url: downloadUrl,
      taskKey: taskKey,
      token: token,
    );
    setState(() {
      _downloadingIds.add(pkg.id);
      _downloadProgress[pkg.id] = 0.0;
    });

    try {
      final filePath = await CloudPackageService.downloadPackage(
        downloadUrl,
        taskKey: taskKey,
        onProgress: (received, total) {
          if (total > 0 &&
              mounted &&
              _latestDownloadTokenById[pkg.id] == token) {
            setState(() {
              _downloadProgress[pkg.id] = received / total;
            });
          }
        },
      );
      if (_activeDownloads[pkg.id]?.token == token) {
        _activeDownloads.remove(pkg.id);
      }

      final isCancelledOrStale = _latestDownloadTokenById[pkg.id] != token;
      if (isCancelledOrStale || !mounted) {
        await CloudPackageService.cleanupDownloadedFile(filePath);
        return;
      }

      if (filePath == null) {
        _showMessage('下载失败');
        return;
      }

      if (_isOpeningPreview || !context.isCurrentRoute) {
        await CloudPackageService.cleanupDownloadedFile(filePath);
        return;
      }

      String? result;
      PackagePreviewResult? postPreview;
      setState(() {
        _isOpeningPreview = true;
        _clearDownloadState(pkg.id);
      });
      try {
        result = await Navigator.push<String>(
          context,
          MaterialPageRoute(
            builder: (_) => ImportPreviewScreen(filePath: filePath),
          ),
        );
        if (result != null) {
          try {
            if (mounted) {
              postPreview = await DataService(ref.read(isarProvider))
                  .previewPackage(filePath);
            }
          } catch (_) {}
        }
      } finally {
        await CloudPackageService.cleanupDownloadedFile(filePath);
        if (mounted) {
          setState(() => _isOpeningPreview = false);
        } else {
          _isOpeningPreview = false;
        }
      }

      if (!mounted) return;
      final hasActualImportChanges = result != null &&
          (result.contains('成功') || result.contains('导入完成')) &&
          !result.contains('未选择') &&
          !result.contains('没有可导入') &&
          !result.contains('未导入') &&
          !result.contains('失败');
      final hasRemainingImportable = postPreview != null &&
          collectImportableGrenadeIds(postPreview).isNotEmpty;
      final isPackageAllUpToDate = postPreview != null &&
          !hasRemainingImportable &&
          postPreview.metadataChangeCount == 0;
      final shouldMarkImported = result != null &&
          ((hasActualImportChanges &&
                  postPreview != null &&
                  !hasRemainingImportable) ||
              isPackageAllUpToDate);
      if (shouldMarkImported) {
        await CloudPackageService.markPackageImported(pkg.id, pkg.version);
        if (mounted) {
          setState(() {
            _lastImportedDates[pkg.id] = pkg.version;
          });
        }
      }
      if (result != null && mounted && context.isCurrentRoute) {
        _showMessage(result);
      }
    } catch (e) {
      if (mounted && _latestDownloadTokenById[pkg.id] == token) {
        _showMessage('导入失败: $e');
      }
    } finally {
      if (_activeDownloads[pkg.id]?.token == token) {
        _activeDownloads.remove(pkg.id);
      }
      if (_latestDownloadTokenById[pkg.id] == token) {
        _latestDownloadTokenById.remove(pkg.id);
        if (mounted && _downloadingIds.contains(pkg.id)) {
          setState(() => _clearDownloadState(pkg.id));
        }
      }
    }
  }

  void _cancelDownload(CloudPackage pkg) {
    if (_isOpeningPreview || !_activeDownloads.containsKey(pkg.id)) {
      return;
    }
    ++_downloadTokenSeq;
    _latestDownloadTokenById.remove(pkg.id);
    final active = _activeDownloads.remove(pkg.id);
    final cancelTarget =
        active?.taskKey ?? pkg.getDownloadUrl(CloudPackageService.isUsingCDN);
    CloudPackageService.cancelDownload(cancelTarget);
    setState(() => _clearDownloadState(pkg.id));
    _showMessage('已取消下载');
  }

  void _showMessage(String msg) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), behavior: SnackBarBehavior.floating),
    );
  }

  List<CloudPackage> get _filteredPackages {
    if (_packages == null) return [];
    var result = CloudPackageService.filterByMap(_packages!, _selectedMap);
    if (_searchQuery.isNotEmpty) {
      final query = _searchQuery.toLowerCase();
      result = result
          .where((p) =>
              p.name.toLowerCase().contains(query) ||
              p.description.toLowerCase().contains(query) ||
              p.author.toLowerCase().contains(query))
          .toList();
    }
    return result;
  }

  List<String> get _availableMaps {
    if (_packages == null) return [];
    return ['all', ...CloudPackageService.getAvailableMaps(_packages!)];
  }

  String _getMapDisplayName(String map) {
    if (map == 'all') return '全部地图';
    if (map.isEmpty) return map;
    return map[0].toUpperCase() + map.substring(1);
  }

  Widget _buildMapIcon(String? map) {
    final mapKey = (map ?? '').trim().toLowerCase();
    if (mapKey.isEmpty) {
      return const Icon(Icons.public, color: Colors.orange);
    }
    const fallbackIcon = Icon(Icons.map_outlined, color: Colors.orange);
    return Padding(
      padding: const EdgeInsets.all(6),
      child: SvgPicture.asset(
        'assets/icons/${mapKey}_icon.svg',
        width: 36,
        height: 36,
        placeholderBuilder: (_) => fallbackIcon,
        errorBuilder: (_, __, ___) => fallbackIcon,
      ),
    );
  }

  PopupMenuItem<bool> _buildSourceMenuItem({
    required bool value,
    required bool isSelected,
    required String label,
  }) {
    return PopupMenuItem(
      value: value,
      child: Row(
        children: [
          Icon(
            Icons.check,
            color: isSelected ? Colors.green : Colors.transparent,
          ),
          const SizedBox(width: 8),
          Flexible(child: Text(label)),
        ],
      ),
    );
  }

  Widget _buildSearchBar() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: TextField(
        controller: _searchController,
        decoration: InputDecoration(
          hintText: '搜索道具包...',
          prefixIcon: const Icon(Icons.search, size: 20),
          suffixIcon: _searchQuery.isNotEmpty
              ? IconButton(
                  icon: const Icon(Icons.clear, size: 18),
                  onPressed: () {
                    _searchController.clear();
                    setState(() => _searchQuery = '');
                  },
                )
              : null,
          isDense: true,
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(20),
            borderSide: BorderSide.none,
          ),
          filled: true,
          fillColor: Theme.of(context).colorScheme.surfaceContainerHighest,
        ),
        onChanged: (value) => setState(() => _searchQuery = value),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final hasBusyTask = _hasBusyTask;
    final viewportHeight = MediaQuery.sizeOf(context).height;
    final inlineSearchBar =
        viewportHeight < 460 && context.effectiveTextScale > 1.2;
    final searchBarHeight = context.scaledSize(48.0, 34.0);
    return Scaffold(
      appBar: AppBar(
        title: const Text('在线道具库'),
        bottom: inlineSearchBar
            ? null
            : PreferredSize(
                preferredSize: Size.fromHeight(searchBarHeight),
                child: _buildSearchBar(),
              ),
        actions: [
          PopupMenuButton<bool>(
            enabled: !hasBusyTask,
            icon: Icon(
              CloudPackageService.isUsingCDN
                  ? Icons.speed
                  : Icons.cloud_outlined,
            ),
            tooltip: '切换下载源',
            onSelected: (useCDN) {
              if (!_canAct(context)) return;
              CloudPackageService.switchSource(useCDN);
              _loadPackages();
            },
            itemBuilder: (context) => [
              _buildSourceMenuItem(
                value: false,
                isSelected: !CloudPackageService.isUsingCDN,
                label: 'GitHub',
              ),
              _buildSourceMenuItem(
                value: true,
                isSelected: CloudPackageService.isUsingCDN,
                label: 'CDN 加速 (国内推荐)',
              ),
            ],
          ),
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: '刷新',
            onPressed: hasBusyTask ? null : _loadPackages,
          ),
        ],
      ),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? _buildErrorView()
              : _buildPackageList(includeSearchBar: inlineSearchBar),
    );
  }

  Widget _buildErrorView() {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.cloud_off, size: 64, color: Colors.grey),
            const SizedBox(height: 16),
            Text(_error!, style: const TextStyle(color: Colors.grey)),
            const SizedBox(height: 16),
            ElevatedButton.icon(
              onPressed: _loadPackages,
              icon: const Icon(Icons.refresh),
              label: const Text('重试'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPackageList({required bool includeSearchBar}) {
    final filtered = _filteredPackages;
    final chipBarHeight = context.scaledSize(50.0, 30.0);

    return CustomScrollView(
      slivers: [
        if (includeSearchBar) SliverToBoxAdapter(child: _buildSearchBar()),
        if (_availableMaps.length > 1)
          SliverToBoxAdapter(
            child: Container(
              height: chipBarHeight,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: ListView.builder(
                scrollDirection: Axis.horizontal,
                itemCount: _availableMaps.length,
                itemBuilder: (ctx, i) {
                  final map = _availableMaps[i];
                  final isSelected = _selectedMap == map;
                  return Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
                    child: FilterChip(
                      label: Text(_getMapDisplayName(map)),
                      selected: isSelected,
                      onSelected: (_) => setState(() => _selectedMap = map),
                      selectedColor: Colors.orange.withValues(alpha: 0.3),
                      checkmarkColor: Colors.orange,
                    ),
                  );
                },
              ),
            ),
          ),
        if (filtered.isEmpty)
          const SliverFillRemaining(
            hasScrollBody: false,
            child: Center(
              child: Text('暂无道具包', style: TextStyle(color: Colors.grey)),
            ),
          )
        else
          SliverPadding(
            padding: const EdgeInsets.all(8),
            sliver: SliverList.builder(
              itemCount: filtered.length,
              itemBuilder: (ctx, i) => _buildPackageCard(filtered[i]),
            ),
          ),
      ],
    );
  }

  Widget _buildPackageCard(CloudPackage pkg) {
    final isDownloading = _downloadingIds.contains(pkg.id);
    final hasBusyTask = _hasBusyTask;
    final lastImportedVersion = _lastImportedDates[pkg.id];
    final isUpToDate = lastImportedVersion != null &&
        CloudPackageService.compareVersion(lastImportedVersion, pkg.version) >=
            0;
    final hasUpdate = lastImportedVersion != null && !isUpToDate;
    final isLargeScale = context.effectiveTextScale > 1.2;
    final compactActionStyle = IconButton.styleFrom(
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      minimumSize: const Size(36, 36),
    );
    final updateBadge = hasUpdate
        ? Container(
            padding: const EdgeInsets.symmetric(
              horizontal: 6,
              vertical: 2,
            ),
            decoration: BoxDecoration(
              color: Colors.blue,
              borderRadius: BorderRadius.circular(4),
            ),
            child: const Text(
              '有更新',
              style: TextStyle(fontSize: 10, color: Colors.white),
            ),
          )
        : null;
    final titleText = Text(
      pkg.name,
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(
        fontWeight: FontWeight.bold,
        fontSize: 15,
      ),
    );

    return Card(
      margin: const EdgeInsets.symmetric(vertical: 6),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          children: [
            Container(
              width: 48,
              height: 48,
              decoration: BoxDecoration(
                color: Colors.orange.withValues(alpha: 0.2),
                borderRadius: BorderRadius.circular(8),
              ),
              child: _buildMapIcon(pkg.map),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (isLargeScale) ...[
                    titleText,
                    if (updateBadge != null) ...[
                      const SizedBox(height: 4),
                      updateBadge,
                    ],
                  ] else
                    Row(
                      children: [
                        Expanded(child: titleText),
                        if (updateBadge != null) updateBadge,
                      ],
                    ),
                  const SizedBox(height: 4),
                  Text(
                    pkg.description,
                    style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(context).textTheme.bodySmall?.color,
                    ),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    children: [
                      _buildTag(Icons.person, pkg.author),
                      _buildTag(Icons.tag, 'v${pkg.version}'),
                      _buildTag(Icons.update, pkg.updated),
                    ],
                  ),
                ],
              ),
            ),
            if (isDownloading)
              GestureDetector(
                onTap: () => _cancelDownload(pkg),
                child: SizedBox(
                  width: 48,
                  height: 48,
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      CircularProgressIndicator(
                        value: _downloadProgress[pkg.id] ?? 0,
                        strokeWidth: 3,
                        backgroundColor: Colors.grey.withValues(alpha: 0.3),
                      ),
                      const Icon(Icons.close, size: 16, color: Colors.grey),
                    ],
                  ),
                ),
              )
            else ...[
              if (lastImportedVersion != null)
                IconButton(
                  onPressed: hasBusyTask ? null : () => _downloadAndImport(pkg),
                  icon: const Icon(Icons.refresh, color: Colors.grey),
                  tooltip: '重新下载',
                  iconSize: 20,
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  style: compactActionStyle,
                  constraints:
                      const BoxConstraints(minWidth: 36, minHeight: 36),
                ),
              IconButton(
                onPressed: (isUpToDate || hasBusyTask)
                    ? null
                    : () => _downloadAndImport(pkg),
                icon: Icon(
                  isUpToDate ? Icons.check_circle : Icons.download,
                  color: isUpToDate ? Colors.green : Colors.orange,
                ),
                tooltip: isUpToDate ? '已是最新' : '下载',
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                style: compactActionStyle,
                constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildTag(IconData icon, String text) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 12, color: Colors.grey),
        const SizedBox(width: 2),
        Flexible(
          child: Text(
            text,
            style: const TextStyle(fontSize: 11, color: Colors.grey),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }
}
