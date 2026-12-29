import 'package:flutter/material.dart';

import '../../services/data_service.dart';
import '../import_preview/import_conflict_dialogs.dart';

export '../../utils/dialog_route_guards.dart' show DialogCloseGuard;
export '../import_preview/import_conflict_dialogs.dart'
    show ImportConflictStage, resolvePackageImportConflicts;

/// 局域网导入冲突弹窗决策结果（兼容别名）
typedef LanImportConflictDialogResult<T> = ConflictDialogResult<T>;

/// 展示本地版本较新时的同步冲突提示弹窗
Future<bool?> showLanImportConflictNoticeDialog(
  BuildContext context,
  ImportConflictNotice notice,
) =>
    showImportConflictNoticeDialog(context, notice);

/// 展示标签冲突解决弹窗
Future<LanImportConflictDialogResult<ImportTagConflictResolution>?>
    showLanTagConflictDialog(
  BuildContext context,
  TagConflictItem conflict, {
  required int index,
  required int total,
}) =>
        showImportTagConflictDialog(
          context,
          conflict,
          index: index,
          total: total,
        );

/// 展示区域冲突解决弹窗
Future<LanImportConflictDialogResult<ImportAreaConflictResolution>?>
    showLanAreaConflictDialog(
  BuildContext context,
  AreaConflictGroup conflict, {
  required int index,
  required int total,
}) =>
        showImportAreaConflictDialog(
          context,
          conflict,
          index: index,
          total: total,
        );
