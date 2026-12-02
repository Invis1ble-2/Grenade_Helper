import 'package:flutter/material.dart';

import '../../models/tag.dart';
import '../../services/data_service.dart';

// 弹窗同帧闭合防连点守卫
class _DialogCloseGuard {
  bool isClosing = false;

  bool pop(BuildContext dialogCtx, [Object? result]) {
    if (!dialogCtx.mounted ||
        isClosing ||
        !(ModalRoute.of(dialogCtx)?.isCurrent ?? true)) {
      return false;
    }
    isClosing = true;
    Navigator.pop(dialogCtx, result);
    return true;
  }
}

/// 冲突处理对话框返回结果
class ConflictDialogResult<T> {
  final T resolution;
  final bool applyToRemaining;

  const ConflictDialogResult({
    required this.resolution,
    required this.applyToRemaining,
  });
}

/// 展示本地版本较新时的同步冲突提示框
Future<bool?> showImportConflictNoticeDialog(
  BuildContext context,
  ImportConflictNotice notice,
) {
  final lines = <String>[];
  for (final item in notice.newerLocalGrenades.take(6)) {
    lines.add('本地较新，将跳过更新：${item.mapName} / ${item.title}');
  }
  for (final item in notice.newerLocalDeleteConflicts.take(6)) {
    lines.add('本地较新，将跳过删除：${item.mapName} / ${item.title}');
  }
  for (final item in notice.newerLocalFavoriteFolderDeletes.take(6)) {
    lines.add('本地较新，将跳过收藏夹删除：$item');
  }
  final hiddenCount = notice.newerLocalGrenades.length +
      notice.newerLocalDeleteConflicts.length +
      notice.newerLocalFavoriteFolderDeletes.length -
      lines.length;
  if (hiddenCount > 0) {
    lines.add('还有 $hiddenCount 条冲突未展开');
  }

  final closeGuard = _DialogCloseGuard();
  return showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (dialogCtx) => AlertDialog(
      title: const Text('发现同步冲突'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('以下内容会在导入时被保留为本地版本，不会被对端覆盖或删除：'),
            const SizedBox(height: 8),
            ...lines.map((line) => Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Text(line),
                )),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => closeGuard.pop(dialogCtx, false),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => closeGuard.pop(dialogCtx, true),
          child: const Text('继续导入'),
        ),
      ],
    ),
  );
}

/// 展示标签冲突解决对话框
Future<ConflictDialogResult<ImportTagConflictResolution>?>
    showImportTagConflictDialog(
  BuildContext context,
  TagConflictItem conflict, {
  required int index,
  required int total,
}) {
  final reason = conflict.type == TagConflictType.uuidMismatch
      ? '同 UUID 标签属性不一致'
      : '本地已存在同地图同维度同名标签（UUID 不同）';
  final shared = conflict.sharedTag;
  final local = conflict.localTag;

  return _showResolutionConflictDialog<ImportTagConflictResolution>(
    context: context,
    title: '标签冲突 $index/$total',
    detailChildren: [
      Text(reason),
      const SizedBox(height: 8),
      Text('地图：${shared.mapName}'),
      Text('维度：${TagDimension.getName(shared.dimension)}'),
      const SizedBox(height: 8),
      Text(
        '本地：${local.name} | 颜色: 0x${local.colorValue.toRadixString(16).toUpperCase()}',
      ),
      Text(
        '分享：${shared.name} | 颜色: 0x${shared.colorValue.toRadixString(16).toUpperCase()}',
      ),
      const SizedBox(height: 8),
      const Text('请选择保留哪一侧标签数据：'),
    ],
    keepLocalValue: ImportTagConflictResolution.local,
    keepLocalLabel: '用本地',
    useSharedValue: ImportTagConflictResolution.shared,
    useSharedLabel: '用分享',
  );
}

/// 展示区域冲突解决对话框
Future<ConflictDialogResult<ImportAreaConflictResolution>?>
    showImportAreaConflictDialog(
  BuildContext context,
  AreaConflictGroup conflict, {
  required int index,
  required int total,
}) {
  final layersText = conflict.layers.join('、');

  return _showResolutionConflictDialog<ImportAreaConflictResolution>(
    context: context,
    title: '区域冲突 $index/$total',
    detailChildren: [
      Text('标签：${conflict.tagName}'),
      Text('地图：${conflict.mapName}'),
      Text('冲突楼层：$layersText'),
      const SizedBox(height: 8),
      const Text('请选择该标签的区域导入策略：'),
    ],
    keepLocalValue: ImportAreaConflictResolution.keepLocal,
    keepLocalLabel: '本地保留',
    useSharedValue: ImportAreaConflictResolution.overwriteShared,
    useSharedLabel: '分享覆盖',
  );
}

Future<ConflictDialogResult<T>?> _showResolutionConflictDialog<T>({
  required BuildContext context,
  required String title,
  required List<Widget> detailChildren,
  required T keepLocalValue,
  required String keepLocalLabel,
  required T useSharedValue,
  required String useSharedLabel,
}) {
  var applyToRemaining = false;
  final closeGuard = _DialogCloseGuard();
  return showDialog<ConflictDialogResult<T>>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => StatefulBuilder(
      builder: (dialogCtx, setDialogState) => AlertDialog(
        title: Text(title),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ...detailChildren,
              const SizedBox(height: 4),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                controlAffinity: ListTileControlAffinity.leading,
                value: applyToRemaining,
                onChanged: (value) {
                  setDialogState(() {
                    applyToRemaining = value ?? false;
                  });
                },
                title: const Text('接下来的冲突也一样操作'),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => closeGuard.pop(dialogCtx),
            child: const Text('取消导入'),
          ),
          OutlinedButton(
            onPressed: () => closeGuard.pop(
              dialogCtx,
              ConflictDialogResult<T>(
                resolution: keepLocalValue,
                applyToRemaining: applyToRemaining,
              ),
            ),
            child: Text(keepLocalLabel),
          ),
          FilledButton(
            onPressed: () => closeGuard.pop(
              dialogCtx,
              ConflictDialogResult<T>(
                resolution: useSharedValue,
                applyToRemaining: applyToRemaining,
              ),
            ),
            child: Text(useSharedLabel),
          ),
        ],
      ),
    ),
  );
}
