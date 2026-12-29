import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../models.dart';

typedef FileVersionFingerprint = ({int size, int modifiedMicroseconds});

/// 读取本地文件的体积与修改时间指纹，文件不存在或不可读时返回 null。
FileVersionFingerprint? readFileVersionFingerprint(File file) {
  try {
    final stat = file.statSync();
    if (stat.type != FileSystemEntityType.file || stat.size <= 0) {
      return null;
    }
    return (
      size: stat.size,
      modifiedMicroseconds: stat.modified.microsecondsSinceEpoch,
    );
  } catch (_) {
    return null;
  }
}

/// 携带 `(path, size, modified)` 版本指纹的本地文件 ImageProvider。
@immutable
class VersionedFileImage extends ImageProvider<VersionedFileImage> {
  final File file;
  final int fileSize;
  final int modifiedMicroseconds;
  final double scale;

  const VersionedFileImage(
    this.file, {
    required this.fileSize,
    required this.modifiedMicroseconds,
    this.scale = 1.0,
  });

  @override
  Future<VersionedFileImage> obtainKey(ImageConfiguration configuration) {
    return SynchronousFuture<VersionedFileImage>(this);
  }

  @override
  ImageStreamCompleter loadImage(
    VersionedFileImage key,
    ImageDecoderCallback decode,
  ) {
    return MultiFrameImageStreamCompleter(
      codec: _loadAsync(key, decode),
      scale: key.scale,
      debugLabel: key.file.path,
      informationCollector: () => <DiagnosticsNode>[
        ErrorDescription('Path: ${file.path}'),
      ],
    );
  }

  Future<ui.Codec> _loadAsync(
    VersionedFileImage key,
    ImageDecoderCallback decode,
  ) async {
    assert(key == this);
    try {
      final lengthInBytes = await file.length();
      if (lengthInBytes == 0) {
        throw StateError('$file is empty and cannot be loaded as an image.');
      }
      return await (file.runtimeType == File
          ? decode(await ui.ImmutableBuffer.fromFilePath(file.path))
          : decode(
              await ui.ImmutableBuffer.fromUint8List(await file.readAsBytes()),
            ));
    } catch (_) {
      PaintingBinding.instance.imageCache.evict(key);
      rethrow;
    }
  }

  @override
  bool operator ==(Object other) {
    if (other.runtimeType != runtimeType) return false;
    return other is VersionedFileImage &&
        other.file.path == file.path &&
        other.fileSize == fileSize &&
        other.modifiedMicroseconds == modifiedMicroseconds &&
        other.scale == scale;
  }

  @override
  int get hashCode =>
      Object.hash(file.path, fileSize, modifiedMicroseconds, scale);
}

// 规范化内置资源路径的斜杠与 assets/ 前缀，非资源路径返回 null。
String? resolveNormalizedAssetPath(String path) {
  final normalized = path.trim().replaceAll('\\', '/');
  if (normalized.length <= 7 ||
      normalized.substring(0, 7).toLowerCase() != 'assets/') {
    return null;
  }
  final suffix = normalized.substring(7);
  if (suffix.trim().isEmpty) {
    return null;
  }
  return 'assets/$suffix';
}

/// 根据路径前缀返回内置资源或带版本指纹的本地文件 ImageProvider。
ImageProvider<Object>? imageProviderFromPath(String path) {
  final assetPath = resolveNormalizedAssetPath(path);
  if (assetPath != null) return AssetImage(assetPath);

  final normalized = path.trim();
  if (normalized.isEmpty) return null;

  final file = File(normalized);
  final fingerprint = readFileVersionFingerprint(file);
  if (fingerprint == null) return null;
  return VersionedFileImage(
    file,
    fileSize: fingerprint.size,
    modifiedMicroseconds: fingerprint.modifiedMicroseconds,
  );
}

// 在开启双层叠显且当前处于双层地图首层(F1)时返回上层(F2)底图路径
String? resolveDualFloorUnderlayPath({
  required bool enabled,
  required MapLayer? currentLayer,
  List<MapLayer>? knownLayers,
}) {
  if (!enabled || currentLayer == null) return null;
  if (knownLayers != null && knownLayers.isNotEmpty) {
    return resolveUpperFloorAssetPath(currentLayer, knownLayers);
  }
  try {
    currentLayer.map.loadSync();
    final gameMap = currentLayer.map.value;
    if (gameMap == null) return null;
    gameMap.layers.loadSync();
    return resolveUpperFloorAssetPath(currentLayer, gameMap.layers);
  } catch (_) {
    return null;
  }
}

// 按 BoxFit.contain 展示路径底图，支持可选垫层底图与失败占位回退
class ContainedLayerImage extends StatelessWidget {
  final String path;
  final String? underlayPath;
  final double underlayOpacity;
  final double width;
  final double height;
  final Color fallbackColor;

  const ContainedLayerImage({
    super.key,
    required this.path,
    this.underlayPath,
    this.underlayOpacity = 0.55,
    required this.width,
    required this.height,
    this.fallbackColor = const Color(0xFF000000),
  });

  @override
  Widget build(BuildContext context) {
    final fallback = Container(
      width: width,
      height: height,
      color: fallbackColor,
    );
    final provider = imageProviderFromPath(path);
    if (provider == null) return fallback;
    final primaryImage = Image(
      image: provider,
      width: width,
      height: height,
      fit: BoxFit.contain,
      errorBuilder: (_, __, ___) => fallback,
    );
    final trimmedUnderlay = underlayPath?.trim();
    if (trimmedUnderlay == null || trimmedUnderlay.isEmpty) {
      return primaryImage;
    }
    final underlayProvider = imageProviderFromPath(trimmedUnderlay);
    if (underlayProvider == null) return primaryImage;
    final safeOpacity = underlayOpacity.isFinite
        ? underlayOpacity.clamp(0.0, 1.0).toDouble()
        : 0.55;
    return SizedBox(
      width: width,
      height: height,
      child: Stack(
        fit: StackFit.passthrough,
        children: [
          Opacity(
            opacity: safeOpacity,
            child: Image(
              image: underlayProvider,
              width: width,
              height: height,
              fit: BoxFit.contain,
              errorBuilder: (_, __, ___) => const SizedBox.shrink(),
            ),
          ),
          primaryImage,
        ],
      ),
    );
  }
}
