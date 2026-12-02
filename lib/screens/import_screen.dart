import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:isar_community/isar.dart';

import '../models.dart';
import '../providers.dart';
import '../services/cloud_package_service.dart';
import '../services/map_management_service.dart';
import 'cloud_packages_screen.dart';
import 'import_history_detail_screen.dart';
import 'import_preview_screen.dart';

/// 道具导入主页面
class ImportScreen extends ConsumerStatefulWidget {
  const ImportScreen({super.key});

  @override
  ConsumerState<ImportScreen> createState() => _ImportScreenState();
}

class _ImportScreenState extends ConsumerState<ImportScreen>
    with SingleTickerProviderStateMixin {
  bool _isDragging = false;
  bool _isUrlImporting = false;
  bool _isOpeningPreview = false;
  bool _isPickingFile = false;
  bool _isNavigating = false;
  int _urlDownloadSeq = 0;
  String? _activeUrlDownloadKey;
  List<ImportHistory> _histories = [];
  late final TabController _tabController;
  final TextEditingController _urlController = TextEditingController();

  bool get _isDesktop =>
      Platform.isWindows || Platform.isMacOS || Platform.isLinux;
  bool get _isBusy =>
      _isUrlImporting || _isOpeningPreview || _isPickingFile || _isNavigating;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
    _loadHistories();
  }

  @override
  void dispose() {
    final activeKey = _activeUrlDownloadKey;
    _activeUrlDownloadKey = null;
    if (activeKey != null) {
      CloudPackageService.cancelDownload(activeKey);
    }
    _tabController.dispose();
    _urlController.dispose();
    super.dispose();
  }

  Future<void> _loadHistories() async {
    final isar = ref.read(isarProvider);
    if (!isar.isOpen) return;
    try {
      final histories =
          await isar.importHistorys.where().sortByImportedAtDesc().findAll();
      if (!mounted || !isar.isOpen) return;
      setState(() => _histories = histories);
    } on IsarError {
      if (isar.isOpen) rethrow;
    }
  }

  Future<void> _pushGuarded(
    Widget page, {
    Future<void> Function()? onReturned,
  }) async {
    if (_isBusy || !(ModalRoute.of(context)?.isCurrent ?? true)) return;
    setState(() {
      _isNavigating = true;
      _isDragging = false;
    });
    try {
      await Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => page),
      );
    } finally {
      if (mounted) {
        setState(() => _isNavigating = false);
      } else {
        _isNavigating = false;
      }
    }
    if (!mounted || onReturned == null) return;
    await onReturned();
  }

  Future<bool> _openPreviewAndHandleResult(
    String filePath, {
    bool requireTrustedPackage = false,
  }) async {
    if (!mounted ||
        _isOpeningPreview ||
        !(ModalRoute.of(context)?.isCurrent ?? true)) {
      return false;
    }
    setState(() {
      _isOpeningPreview = true;
      _isDragging = false;
    });
    try {
      await MapManagementService.flushRegisteredPendingDeletes(
        ref.read(isarProvider),
      );
      if (!mounted || !(ModalRoute.of(context)?.isCurrent ?? true)) {
        return false;
      }
      final importResult = await Navigator.push<String>(
        context,
        MaterialPageRoute(
          builder: (_) => ImportPreviewScreen(
            filePath: filePath,
            requireTrustedPackage: requireTrustedPackage,
          ),
        ),
      );
      if (importResult == null) return false;
      await _loadHistories();
      if (!mounted) return true;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(importResult),
          backgroundColor:
              importResult.contains('成功') ? Colors.green : Colors.orange,
        ),
      );
      return true;
    } finally {
      if (mounted) {
        setState(() => _isOpeningPreview = false);
      } else {
        _isOpeningPreview = false;
      }
    }
  }

  Future<void> _handleImport() async {
    if (_isBusy || !(ModalRoute.of(context)?.isCurrent ?? true)) return;
    setState(() {
      _isPickingFile = true;
      _isDragging = false;
    });
    try {
      final result = await FilePicker.platform.pickFiles(
        dialogTitle: '选择要导入的 .cs2pkg 文件',
      );
      if (result == null || result.files.isEmpty) return;

      final filePath = result.files.first.path?.trim();
      if (filePath == null || filePath.isEmpty) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('无法获取所选文件路径'),
            backgroundColor: Colors.orange,
          ),
        );
        return;
      }
      if (!filePath.toLowerCase().endsWith('.cs2pkg')) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('请选择 .cs2pkg 格式的文件'),
            backgroundColor: Colors.orange,
          ),
        );
        return;
      }

      await _openPreviewAndHandleResult(filePath);
    } finally {
      if (mounted) {
        setState(() => _isPickingFile = false);
      } else {
        _isPickingFile = false;
      }
    }
  }

  Future<void> _handleFileDrop(List<String> filePaths) async {
    for (final filePath in filePaths) {
      if (!mounted ||
          _isBusy ||
          !(ModalRoute.of(context)?.isCurrent ?? true)) {
        return;
      }
      if (filePath.toLowerCase().endsWith('.cs2pkg')) {
        await _openPreviewAndHandleResult(filePath);
      }
    }
  }

  Future<void> _handleUrlImport() async {
    if (_isBusy || !(ModalRoute.of(context)?.isCurrent ?? true)) return;
    final url = _urlController.text.trim();
    if (url.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('请输入 URL'),
          backgroundColor: Colors.orange,
        ),
      );
      return;
    }
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('请输入有效的 URL'),
          backgroundColor: Colors.orange,
        ),
      );
      return;
    }

    final downloadKey = 'import_url_${++_urlDownloadSeq}';
    _activeUrlDownloadKey = downloadKey;
    setState(() {
      _isUrlImporting = true;
      _isDragging = false;
    });
    String? downloadedFilePath;

    try {
      final filePath = await CloudPackageService.downloadFromUrl(
        url,
        taskKey: downloadKey,
      );
      if (_activeUrlDownloadKey == downloadKey) {
        _activeUrlDownloadKey = null;
      }
      if (!mounted) {
        downloadedFilePath = filePath;
        return;
      }
      if (filePath == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('下载失败，请检查 URL'),
            backgroundColor: Colors.red,
          ),
        );
        return;
      }
      downloadedFilePath = filePath;
      if (_isOpeningPreview || !(ModalRoute.of(context)?.isCurrent ?? true)) {
        return;
      }

      final imported = await _openPreviewAndHandleResult(
        filePath,
        requireTrustedPackage: true,
      );
      if (imported && mounted) {
        _urlController.clear();
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('导入失败: $e'), backgroundColor: Colors.red),
        );
      }
    } finally {
      if (_activeUrlDownloadKey == downloadKey) {
        _activeUrlDownloadKey = null;
      }
      await CloudPackageService.cleanupDownloadedFile(downloadedFilePath);
      if (mounted) {
        setState(() => _isUrlImporting = false);
      }
    }
  }

  String _formatDate(DateTime date) {
    return '${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')} '
        '${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('导入'),
        bottom: TabBar(
          controller: _tabController,
          indicatorColor: Colors.green,
          labelColor: Colors.green,
          unselectedLabelColor: Colors.grey,
          tabs: const [
            Tab(text: '导入文件'),
            Tab(text: '导入历史'),
          ],
        ),
      ),
      body: TabBarView(
        controller: _tabController,
        children: [
          _buildImportTab(),
          _buildHistoryTab(),
        ],
      ),
    );
  }

  Widget _buildImportTab() {
    final content = Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              Icons.file_download,
              size: 100,
              color: Colors.greenAccent.withValues(alpha: 0.8),
            ),
            const SizedBox(height: 24),
            const Text(
              '导入道具数据',
              style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 16),
            Text(
              _isDesktop
                  ? '点击下方按钮选择文件，或直接拖拽 .cs2pkg 文件到此页面'
                  : '点击下方按钮选择 .cs2pkg 文件进行导入',
              style: const TextStyle(color: Colors.grey, fontSize: 14),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 40),
            ElevatedButton.icon(
              onPressed: _isBusy ? null : _handleImport,
              icon: const Icon(Icons.folder_open),
              label: const Text('选择文件', style: TextStyle(fontSize: 16)),
              style: ElevatedButton.styleFrom(
                padding:
                    const EdgeInsets.symmetric(horizontal: 32, vertical: 16),
                backgroundColor: Colors.green,
                foregroundColor: Colors.white,
                disabledBackgroundColor: Colors.grey,
              ),
            ),
            const SizedBox(height: 32),
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Row(
                    children: [
                      Icon(Icons.link, size: 18, color: Colors.orange),
                      SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          '从 URL 导入',
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 15,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _urlController,
                          decoration: InputDecoration(
                            hintText: '输入 .cs2pkg 文件 URL',
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(8),
                            ),
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 10,
                            ),
                            isDense: true,
                          ),
                          onSubmitted:
                              _isBusy ? null : (_) => _handleUrlImport(),
                        ),
                      ),
                      const SizedBox(width: 12),
                      ElevatedButton(
                        onPressed: _isBusy ? null : _handleUrlImport,
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.orange,
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 20,
                            vertical: 12,
                          ),
                        ),
                        child: _isUrlImporting
                            ? const SizedBox(
                                width: 20,
                                height: 20,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Colors.white,
                                ),
                              )
                            : const Text('导入'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    '支持 GitHub 直链下载',
                    style: TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 24),
            OutlinedButton.icon(
              onPressed: _isBusy
                  ? null
                  : () => _pushGuarded(
                        const CloudPackagesScreen(),
                        onReturned: _loadHistories,
                      ),
              icon: const Icon(Icons.cloud_download),
              label: const Text('浏览在线道具库', style: TextStyle(fontSize: 14)),
              style: OutlinedButton.styleFrom(
                padding:
                    const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
                foregroundColor: Colors.orange,
                side: const BorderSide(color: Colors.orange),
              ),
            ),
          ],
        ),
      ),
    );

    if (!_isDesktop) return content;

    final canAcceptDrop =
        !_isBusy && (ModalRoute.of(context)?.isCurrent ?? true);
    if (!canAcceptDrop && _isDragging) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _isDragging) {
          setState(() => _isDragging = false);
        }
      });
    }

    return DropTarget(
      enable: canAcceptDrop,
      onDragEntered: (_) {
        if (!mounted || !canAcceptDrop) return;
        setState(() => _isDragging = true);
      },
      onDragExited: (_) {
        if (!mounted) return;
        setState(() => _isDragging = false);
      },
      onDragDone: (details) async {
        if (!mounted) return;
        setState(() => _isDragging = false);
        if (!canAcceptDrop) return;
        await _handleFileDrop(details.files.map((f) => f.path).toList());
      },
      child: Stack(
        children: [
          content,
          if (_isDragging && canAcceptDrop)
            Container(
              color: Colors.black.withValues(alpha: 0.7),
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.file_download,
                      size: 80,
                      color: Colors.orange.withValues(alpha: 0.8),
                    ),
                    const SizedBox(height: 16),
                    const Text(
                      '释放以导入 .cs2pkg 文件',
                      style: TextStyle(
                        fontSize: 20,
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildHistoryTab() {
    if (_histories.isEmpty) {
      return const Center(
        child: SingleChildScrollView(
          padding: EdgeInsets.all(16),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Icons.history, size: 64, color: Colors.grey),
              SizedBox(height: 16),
              Text('暂无导入记录', style: TextStyle(color: Colors.grey)),
            ],
          ),
        ),
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.all(16),
      itemCount: _histories.length,
      itemBuilder: (context, index) {
        final history = _histories[index];
        final total = history.newCount + history.updatedCount;

        return Card(
          margin: const EdgeInsets.only(bottom: 12),
          child: ListTile(
            leading: Container(
              width: 48,
              height: 48,
              decoration: BoxDecoration(
                color: Colors.green.withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(8),
              ),
              child: const Icon(Icons.folder_zip, color: Colors.green),
            ),
            title: Text(
              history.fileName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _formatDate(history.importedAt),
                  style: const TextStyle(fontSize: 12),
                ),
                const SizedBox(height: 4),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    if (history.newCount > 0)
                      _buildBadge('新增 ${history.newCount}', Colors.green),
                    if (history.updatedCount > 0)
                      _buildBadge('更新 ${history.updatedCount}', Colors.orange),
                  ],
                ),
              ],
            ),
            trailing: Text(
              '$total 个',
              style: const TextStyle(
                fontWeight: FontWeight.bold,
                color: Colors.green,
              ),
            ),
            onTap: _isBusy
                ? null
                : () => _pushGuarded(
                      ImportHistoryDetailScreen(historyId: history.id),
                    ),
          ),
        );
      },
    );
  }

  Widget _buildBadge(String text, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 10,
          color: color,
          fontWeight: FontWeight.w500,
        ),
      ),
    );
  }
}
