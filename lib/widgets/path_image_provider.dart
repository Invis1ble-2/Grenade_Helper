import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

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
