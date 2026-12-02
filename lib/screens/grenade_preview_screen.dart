import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../models.dart';
import '../services/data/package_archive_codec.dart';
import '../services/data/package_sync_helpers.dart';
import '../services/data_service.dart';
import '../widgets/grenade_type_icon.dart';

/// 道具导入预览页面。
class GrenadePreviewScreen extends StatefulWidget {
  final GrenadePreviewItem grenade;
  final Map<String, List<int>> memoryImages;
  final String? packageFilePath;
  final Map<String, String>? packageFileHashes;
  final Map<String, int>? packageFileSizes;

  const GrenadePreviewScreen({
    super.key,
    required this.grenade,
    required this.memoryImages,
    this.packageFilePath,
    this.packageFileHashes,
    this.packageFileSizes,
  });

  @override
  State<GrenadePreviewScreen> createState() => _GrenadePreviewScreenState();
}

class _GrenadePreviewScreenState extends State<GrenadePreviewScreen> {
  final Map<String, Future<Uint8List?>> _packageImageFutures =
      <String, Future<Uint8List?>>{};

  @override
  void didUpdateWidget(covariant GrenadePreviewScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.packageFilePath != widget.packageFilePath ||
        oldWidget.grenade != widget.grenade ||
        oldWidget.packageFileHashes != widget.packageFileHashes ||
        oldWidget.packageFileSizes != widget.packageFileSizes) {
      _packageImageFutures.clear();
    }
  }

  Future<Uint8List?> _getPackageImageFuture(
    String lookupKey,
    String path, {
    String? expectedSha256,
    int? expectedSizeBytes,
  }) {
    final cacheKey =
        '$lookupKey|$path|${expectedSha256 ?? ''}|${expectedSizeBytes ?? ''}';
    return _packageImageFutures.putIfAbsent(cacheKey, () async {
      final bytes = await DataService.readPackageMediaBytes(
        packageFilePath: widget.packageFilePath!,
        packageMediaPath: path,
        expectedSha256: expectedSha256,
        expectedSizeBytes: expectedSizeBytes,
      );
      if (bytes == null || bytes.isEmpty) return null;
      return Uint8List.fromList(bytes);
    });
  }

  String _readString(Object? value) => value is String ? value : '';

  int? _readInt(Object? value) {
    if (value is num) return value.isFinite ? value.toInt() : null;
    if (value is String) {
      final parsed = num.tryParse(value.trim());
      return parsed != null && parsed.isFinite ? parsed.toInt() : null;
    }
    return null;
  }

  List<Map<String, dynamic>> _sortSteps(List<dynamic> rawSteps) {
    final indexed =
        <({int originalIndex, int sortKey, Map<String, dynamic> step})>[];
    final maps = rawSteps.whereType<Map>().toList(growable: false);
    for (var i = 0; i < maps.length; i++) {
      final step = Map<String, dynamic>.from(maps[i]);
      final sortKey = _readInt(step['index']) ?? i;
      indexed.add((originalIndex: i, sortKey: sortKey, step: step));
    }
    indexed.sort((a, b) {
      final c = a.sortKey.compareTo(b.sortKey);
      return c != 0 ? c : a.originalIndex.compareTo(b.originalIndex);
    });
    return indexed.map((e) => e.step).toList(growable: false);
  }

  List<Map<String, dynamic>> _sortMedias(List<dynamic> rawMedias) {
    final indexed =
        <({int originalIndex, int sortKey, Map<String, dynamic> media})>[];
    final maps = rawMedias.whereType<Map>().toList(growable: false);
    for (var i = 0; i < maps.length; i++) {
      final media = Map<String, dynamic>.from(maps[i]);
      final sortKey = _readInt(media['sortOrder']) ?? i;
      indexed.add((originalIndex: i, sortKey: sortKey, media: media));
    }
    indexed.sort((a, b) {
      final c = a.sortKey.compareTo(b.sortKey);
      return c != 0 ? c : a.originalIndex.compareTo(b.originalIndex);
    });
    return indexed.map((e) => e.media).toList(growable: false);
  }

  @override
  Widget build(BuildContext context) {
    final rawSteps = widget.grenade.rawData['steps'];
    final steps = _sortSteps(rawSteps is List ? rawSteps : const []);

    return Scaffold(
      appBar: AppBar(
        title: Text(widget.grenade.title),
        actions: [
          _buildStatusBadge(widget.grenade.status),
          const SizedBox(width: 16),
        ],
      ),
      body: Column(
        children: [
          _buildInfoBar(context),
          Expanded(
            child: steps.isEmpty
                ? const Center(
                    child: Text("无教学步骤", style: TextStyle(color: Colors.grey)),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.all(16),
                    itemCount: steps.length,
                    itemBuilder: (context, index) =>
                        _buildStepCard(context, steps[index], index),
                  ),
          ),
          _buildFooter(context),
        ],
      ),
    );
  }

  Widget _buildInfoBar(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: Row(
        children: [
          GrenadeTypeIcon(type: widget.grenade.type, size: 26),
          const SizedBox(width: 8),
          Text(
            _getTypeName(widget.grenade.type),
            style: const TextStyle(fontWeight: FontWeight.bold),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Align(
              alignment: Alignment.centerRight,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.map, size: 16, color: Colors.grey[600]),
                  const SizedBox(width: 4),
                  Flexible(
                    child: Text(
                      "${widget.grenade.mapName} - ${widget.grenade.layerName}",
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: Colors.grey[600]),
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

  Widget _buildStepCard(
      BuildContext context, Map<String, dynamic> stepData, int index) {
    final title = _readString(stepData['title']);
    final description = _readString(stepData['description']);
    final rawMedias = stepData['medias'];
    final medias = _sortMedias(rawMedias is List ? rawMedias : const []);

    return Card(
      margin: const EdgeInsets.only(bottom: 16),
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: Row(
              children: [
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                    color: Colors.orange,
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Text(
                    "#${index + 1}",
                    style: const TextStyle(
                      color: Colors.black,
                      fontWeight: FontWeight.bold,
                      fontSize: 12,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    title.isNotEmpty ? title : "步骤 ${index + 1}",
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 16,
                      color: Theme.of(context)
                          .textTheme
                          .bodyLarge
                          ?.color
                          ?.withValues(alpha: 0.7),
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (description.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: Text(
                description,
                style: TextStyle(fontSize: 14, color: Colors.grey[400]),
              ),
            ),
          ...medias.map(_buildMediaItem),
          const SizedBox(height: 8),
        ],
      ),
    );
  }

  Widget _buildMediaItem(Map<String, dynamic> mediaData) {
    final path = _readString(mediaData['path']);
    final lookupKey = extractArchiveFileNameFromPackagePath(path);
    final type = _readInt(mediaData['type']) ?? 0;
    final imageBytes = path.isEmpty
        ? null
        : resolvePackageArchiveFileEntry(path, widget.memoryImages)?.value;
    final isLocalPreview = widget.packageFilePath == null;
    final hasManifestMetadata =
        widget.packageFileHashes != null || widget.packageFileSizes != null;
    final hashEntry = path.isEmpty || widget.packageFileHashes == null
        ? null
        : resolvePackageArchiveFileEntry(path, widget.packageFileHashes!);
    final sizeEntry = path.isEmpty || widget.packageFileSizes == null
        ? null
        : resolvePackageArchiveFileEntry(path, widget.packageFileSizes!);

    if (type == MediaType.video) {
      // 预览外部包时禁止探测宿主机本地路径
      final hasLocalFile =
          isLocalPreview && path.isNotEmpty && File(path).existsSync();
      final hasPackageEntry = widget.packageFilePath != null &&
          lookupKey.isNotEmpty &&
          (!hasManifestMetadata || hashEntry != null || sizeEntry != null);
      if (imageBytes != null || hasLocalFile || hasPackageEntry) {
        return _buildMediaPlaceholder(
          icon: Icons.videocam,
          iconColor: Colors.orange,
          text: "视频预览（导入后可播放）",
        );
      }
      return _buildUnavailableMediaPlaceholder();
    }

    if (imageBytes == null) {
      if (path.isNotEmpty) {
        if (isLocalPreview) {
          final file = File(path);
          if (file.existsSync()) {
            return _buildImageContainer(
              Image.file(
                file,
                fit: BoxFit.contain,
                width: double.infinity,
                errorBuilder: _buildBrokenImageError,
              ),
            );
          }
        } else if (lookupKey.isNotEmpty) {
          if (hasManifestMetadata && hashEntry == null && sizeEntry == null) {
            return _buildUnavailableMediaPlaceholder();
          }
          // 用唯一匹配到的清单键查询归档，避免大小写偏移时跳过 SHA 与尺寸校验
          final resolvedPackagePath = hashEntry?.key ?? sizeEntry?.key ?? path;
          return FutureBuilder<Uint8List?>(
            future: _getPackageImageFuture(
              lookupKey,
              resolvedPackagePath,
              expectedSha256: hashEntry?.value,
              expectedSizeBytes: sizeEntry?.value,
            ),
            builder: (context, snapshot) {
              final packageImageBytes = snapshot.data;
              if (packageImageBytes != null && packageImageBytes.isNotEmpty) {
                return _buildImageContainer(
                  Image.memory(
                    packageImageBytes,
                    fit: BoxFit.contain,
                    width: double.infinity,
                    errorBuilder: _buildBrokenImageError,
                  ),
                );
              }
              if (snapshot.connectionState == ConnectionState.waiting) {
                return _buildMediaBox(
                  backgroundColor: Colors.grey[850],
                  child: const Center(child: CircularProgressIndicator()),
                );
              }
              return _buildUnavailableMediaPlaceholder();
            },
          );
        }
      }
      return _buildUnavailableMediaPlaceholder();
    }

    return _buildImageContainer(
      Image.memory(
        Uint8List.fromList(imageBytes),
        fit: BoxFit.contain,
        width: double.infinity,
        errorBuilder: _buildBrokenImageError,
      ),
    );
  }

  Widget _buildImageContainer(Widget image) {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: image,
      ),
    );
  }

  Widget _buildBrokenImageError(
    BuildContext context,
    Object error,
    StackTrace? stackTrace,
  ) {
    return Container(
      height: 200,
      color: Colors.grey[800],
      child: const Center(
        child: Icon(Icons.broken_image, size: 48, color: Colors.grey),
      ),
    );
  }

  Widget _buildUnavailableMediaPlaceholder() {
    return _buildMediaPlaceholder(
      icon: Icons.image_not_supported,
      iconColor: Colors.grey,
      text: "无法加载媒体",
    );
  }

  Widget _buildMediaPlaceholder({
    required IconData icon,
    required Color iconColor,
    required String text,
  }) {
    return _buildMediaBox(
      backgroundColor: Colors.grey[800],
      child: Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 48, color: iconColor),
            const SizedBox(height: 8),
            Text(text, style: const TextStyle(color: Colors.grey)),
          ],
        ),
      ),
    );
  }

  Widget _buildMediaBox({
    required Color? backgroundColor,
    required Widget child,
  }) {
    return Container(
      height: 200,
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      decoration: BoxDecoration(
        color: backgroundColor,
        borderRadius: BorderRadius.circular(8),
      ),
      child: child,
    );
  }

  Widget _buildFooter(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.1),
            blurRadius: 4,
            offset: const Offset(0, -2),
          ),
        ],
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const Icon(Icons.person, size: 14, color: Colors.grey),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              "作者: ${widget.grenade.author ?? '匿名作者'}",
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.grey, fontSize: 12),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStatusBadge(ImportStatus status) {
    final (color, text) = switch (status) {
      ImportStatus.newItem => (Colors.green, "新增"),
      ImportStatus.update => (Colors.orange, "更新"),
      ImportStatus.skip => (Colors.grey, "跳过"),
    };

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.2),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(text, style: TextStyle(fontSize: 12, color: color)),
    );
  }

  String _getTypeName(int type) {
    return switch (type) {
      GrenadeType.smoke => "烟雾弹",
      GrenadeType.flash => "闪光弹",
      GrenadeType.molotov => "燃烧弹",
      GrenadeType.he => "手雷",
      GrenadeType.wallbang => "穿点",
      _ => "未知",
    };
  }
}
