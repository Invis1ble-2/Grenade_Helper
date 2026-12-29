import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import 'path_image_provider.dart';

class _VersionedSvgFileLoader extends SvgFileLoader {
  final int fileSize;
  final int modifiedMicroseconds;

  const _VersionedSvgFileLoader(
    super.file, {
    required this.fileSize,
    required this.modifiedMicroseconds,
  });

  @override
  bool operator ==(Object other) {
    return other is _VersionedSvgFileLoader &&
        other.file.path == file.path &&
        other.fileSize == fileSize &&
        other.modifiedMicroseconds == modifiedMicroseconds &&
        other.theme == theme &&
        other.colorMapper == colorMapper;
  }

  @override
  int get hashCode => Object.hash(
      file.path, fileSize, modifiedMicroseconds, theme, colorMapper);
}

/// 地图图标渲染组件，兼容 SVG/位图及内置资源/本地文件。
class MapIcon extends StatelessWidget {
  final String path;
  final double size;
  final Color fallbackColor;

  const MapIcon({
    super.key,
    required this.path,
    this.size = 20,
    this.fallbackColor = Colors.orange,
  });

  Widget _buildFallbackIcon() =>
      Icon(Icons.map_outlined, size: size, color: fallbackColor);

  @override
  Widget build(BuildContext context) {
    final normalized = path.trim();
    if (normalized.isEmpty) {
      return _buildFallbackIcon();
    }

    final isSvg = normalized.toLowerCase().endsWith('.svg');
    final assetPath = resolveNormalizedAssetPath(normalized);

    if (assetPath != null) {
      if (isSvg) {
        return SvgPicture.asset(
          assetPath,
          width: size,
          height: size,
          placeholderBuilder: (_) => _buildFallbackIcon(),
          errorBuilder: (_, __, ___) => _buildFallbackIcon(),
        );
      }
      return Image.asset(
        assetPath,
        width: size,
        height: size,
        fit: BoxFit.contain,
        errorBuilder: (_, __, ___) => _buildFallbackIcon(),
      );
    }

    final file = File(normalized);
    final fingerprint = readFileVersionFingerprint(file);
    if (fingerprint == null) {
      return _buildFallbackIcon();
    }

    if (isSvg) {
      return SvgPicture(
        _VersionedSvgFileLoader(
          file,
          fileSize: fingerprint.size,
          modifiedMicroseconds: fingerprint.modifiedMicroseconds,
        ),
        key: ValueKey(
          '${file.path}:${fingerprint.size}:${fingerprint.modifiedMicroseconds}',
        ),
        width: size,
        height: size,
        placeholderBuilder: (_) => _buildFallbackIcon(),
        errorBuilder: (_, __, ___) => _buildFallbackIcon(),
      );
    }
    return Image(
      image: VersionedFileImage(
        file,
        fileSize: fingerprint.size,
        modifiedMicroseconds: fingerprint.modifiedMicroseconds,
      ),
      width: size,
      height: size,
      fit: BoxFit.contain,
      errorBuilder: (_, __, ___) => _buildFallbackIcon(),
    );
  }
}

// 通用地图下拉菜单图标与单行省略标题组件
class MapDropdownLabel extends StatelessWidget {
  final String? iconPath;
  final Widget? leading;
  final String text;
  final double? maxTextWidth;

  const MapDropdownLabel({
    super.key,
    this.iconPath,
    this.leading,
    required this.text,
    this.maxTextWidth = 220,
  });

  @override
  Widget build(BuildContext context) {
    final textWidget = Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
    return Row(
      children: [
        leading ?? MapIcon(path: iconPath ?? '', size: 20),
        const SizedBox(width: 10),
        Flexible(
          child: maxTextWidth == null
              ? textWidget
              : ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: maxTextWidth!),
                  child: textWidget,
                ),
        ),
      ],
    );
  }
}
