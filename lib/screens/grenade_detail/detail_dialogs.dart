import 'package:flutter/material.dart';

import '../../services/favorite_folder_service.dart';
import '../../utils/dialog_route_guards.dart';

/// 添加步骤弹窗触发的保存动作类型。
enum AddStepAction { textOnly, withImage, withVideo }

/// 添加步骤弹窗的表单提交结果。
typedef AddStepResult = ({
  AddStepAction action,
  String title,
  String description,
});

/// 编辑步骤弹窗的表单提交结果。
typedef EditStepResult = ({String title, String description});

/// 编辑原始出处弹窗的表单提交结果。
typedef EditSourceResult = ({String url, String note});

/// 弹出新建收藏夹名称输入弹窗，取消返回 null。
Future<String?> showCreateFavoriteFolderDialog(BuildContext context) {
  return showDialog<String>(
    context: context,
    builder: (_) => const _CreateFavoriteFolderDialog(),
  );
}

class _CreateFavoriteFolderDialog extends StatefulWidget {
  const _CreateFavoriteFolderDialog();

  @override
  State<_CreateFavoriteFolderDialog> createState() =>
      _CreateFavoriteFolderDialogState();
}

class _CreateFavoriteFolderDialogState
    extends State<_CreateFavoriteFolderDialog> {
  final TextEditingController _controller = TextEditingController();
  final _closeGuard = DialogCloseGuard();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    _closeGuard.pop(context, _controller.text.trim());
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      scrollable: true,
      title: const Text('新建收藏夹'),
      content: TextField(
        controller: _controller,
        autofocus: true,
        decoration: const InputDecoration(hintText: '输入收藏夹名称'),
        onSubmitted: (_) => _submit(),
      ),
      actions: [
        TextButton(
          onPressed: () => _closeGuard.pop(context, null),
          child: const Text('取消'),
        ),
        ElevatedButton(
          onPressed: _submit,
          child: const Text('创建'),
        ),
      ],
    );
  }
}

/// 弹出收藏夹单选与新建弹窗，取消返回 null。
Future<int?> showFavoriteFolderPickerDialog(
  BuildContext context, {
  required FavoriteFolderService folderService,
  required int mapId,
  bool Function()? isCancelled,
  bool Function()? isDialogCancelled,
}) async {
  bool isAbortedBeforeShow() =>
      (isCancelled?.call() ?? false) || !context.isCurrentRoute;

  bool isAbortedInDialog() =>
      (isDialogCancelled ?? isCancelled)?.call() ?? false;

  if (isAbortedBeforeShow()) return null;
  var folders = await folderService.getFoldersByMap(mapId);
  if (!context.mounted || isAbortedBeforeShow()) return null;

  // 初始无实体收藏夹时展示虚拟默认项，仅用户确认选择它时才真正落库创建
  const int pendingDefaultFolderId = -1;
  var hasVirtualDefault = folders.isEmpty;
  int? selectedFolderId =
      hasVirtualDefault ? pendingDefaultFolderId : folders.first.id;
  final closeGuard = DialogCloseGuard();
  var isCreatingFolder = false;
  var isConfirming = false;
  return showDialog<int>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setDialogState) {
        final isBusy = isConfirming || isCreatingFolder;
        Widget buildFolderRadioTile(int id, String name) {
          final isSelected = selectedFolderId == id;
          return ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(
              isSelected
                  ? Icons.radio_button_checked
                  : Icons.radio_button_unchecked,
              size: 20,
              color: isSelected
                  ? Theme.of(ctx).colorScheme.primary
                  : Theme.of(ctx).disabledColor,
            ),
            title: Text(name, overflow: TextOverflow.ellipsis),
            onTap: isBusy
                ? null
                : () => setDialogState(() => selectedFolderId = id),
          );
        }

        return PopScope(
          canPop: !isBusy,
          child: AlertDialog(
            scrollable: true,
            title: const Text('选择收藏夹'),
            content: SizedBox(
              width: 360,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (hasVirtualDefault && folders.isEmpty)
                    buildFolderRadioTile(
                      pendingDefaultFolderId,
                      FavoriteFolderService.defaultFolderName,
                    ),
                  ...folders.map((f) => buildFolderRadioTile(f.id, f.name)),
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: isBusy
                          ? null
                          : () async {
                              if (closeGuard.isClosing || isCreatingFolder) {
                                return;
                              }
                              setDialogState(() => isCreatingFolder = true);
                              try {
                                final name =
                                    await showCreateFavoriteFolderDialog(ctx);
                                if (!ctx.mounted) return;
                                if (isAbortedInDialog()) {
                                  closeGuard.dismissSelf(ctx);
                                  return;
                                }
                                if (name == null || name.isEmpty) return;
                                try {
                                  final created = await folderService
                                      .createFolder(mapId, name);
                                  folders = await folderService
                                      .getFoldersByMap(mapId);
                                  if (!ctx.mounted) return;
                                  if (isAbortedInDialog()) {
                                    closeGuard.dismissSelf(ctx);
                                    return;
                                  }
                                  if (closeGuard.isClosing) return;
                                  setDialogState(() {
                                    hasVirtualDefault = false;
                                    selectedFolderId = created.id;
                                  });
                                } catch (e) {
                                  if (!context.mounted) return;
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(content: Text('创建失败：$e')),
                                  );
                                }
                              } finally {
                                if (ctx.mounted && !closeGuard.isClosing) {
                                  setDialogState(
                                      () => isCreatingFolder = false);
                                } else {
                                  isCreatingFolder = false;
                                }
                              }
                            },
                      icon: const Icon(Icons.create_new_folder_outlined),
                      label: const Text('新建收藏夹'),
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: isBusy ? null : () => closeGuard.pop(ctx, null),
                child: const Text('取消'),
              ),
              ElevatedButton(
                onPressed: selectedFolderId == null || isBusy
                    ? null
                    : () async {
                        if (closeGuard.isClosing || isBusy) {
                          return;
                        }
                        final pickedId = selectedFolderId;
                        if (pickedId == null) return;
                        if (pickedId == pendingDefaultFolderId) {
                          setDialogState(() => isConfirming = true);
                          bool abortIfStale(BuildContext dialogCtx) {
                            if (!dialogCtx.mounted) return true;
                            if (isAbortedInDialog() ||
                                !dialogCtx.isCurrentRoute) {
                              closeGuard.dismissSelf(dialogCtx);
                              return true;
                            }
                            return false;
                          }

                          try {
                            final defaultFolder = await folderService
                                .getOrCreateDefaultFolder(mapId);
                            if (!ctx.mounted) return;
                            if (abortIfStale(ctx)) return;
                            closeGuard.pop(
                              ctx,
                              defaultFolder.id <= 0 ? null : defaultFolder.id,
                            );
                          } catch (e) {
                            if (!ctx.mounted) return;
                            if (abortIfStale(ctx)) return;
                            setDialogState(() => isConfirming = false);
                            ScaffoldMessenger.of(ctx).showSnackBar(
                              SnackBar(content: Text('创建默认收藏夹失败：$e')),
                            );
                          }
                          return;
                        }
                        closeGuard.pop(ctx, pickedId);
                      },
                child: const Text('确定'),
              ),
            ],
          ),
        );
      },
    ),
  );
}

Future<bool?> _showDestructiveConfirmDialog(
  BuildContext context, {
  required String title,
  required String content,
  required String confirmLabel,
  bool? cancelValue,
}) {
  final closeGuard = DialogCloseGuard();
  return showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      scrollable: true,
      title: Text(title),
      content: Text(content),
      actions: [
        TextButton(
          onPressed: () => closeGuard.pop(ctx, cancelValue),
          child: const Text('取消'),
        ),
        TextButton(
          onPressed: () => closeGuard.pop(ctx, true),
          child: Text(confirmLabel, style: const TextStyle(color: Colors.red)),
        ),
      ],
    ),
  );
}

/// 弹出清除爆点或穿线确认弹窗，取消返回 false。
Future<bool?> showClearImpactPointDialog(
  BuildContext context, {
  required bool isWallbang,
}) =>
    _showDestructiveConfirmDialog(
      context,
      title: isWallbang ? '清除穿线' : '清除爆点',
      content: isWallbang ? '确定要清除已设置的穿线吗？' : '确定要清除已设置的爆点吗？',
      confirmLabel: '清除',
      cancelValue: false,
    );

/// 弹出通用删除确认弹窗，取消返回 null，确认返回 true。
Future<bool?> showDetailDeleteConfirmDialog(
  BuildContext context, {
  required String title,
  required String content,
}) =>
    _showDestructiveConfirmDialog(
      context,
      title: title,
      content: content,
      confirmLabel: '删除',
    );

/// 弹出标题未保存退出确认弹窗，返回 cancel/discard/save 或 null。
Future<String?> showUnsavedTitleDialog(BuildContext context) {
  final closeGuard = DialogCloseGuard();
  return showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      scrollable: true,
      title: const Text('标题未保存'),
      content: const Text('您修改了道具标题但尚未保存，要如何处理？'),
      actions: [
        TextButton(
          onPressed: () => closeGuard.pop(ctx, 'cancel'),
          child: const Text('继续编辑'),
        ),
        TextButton(
          onPressed: () => closeGuard.pop(ctx, 'discard'),
          child: const Text('放弃修改', style: TextStyle(color: Colors.red)),
        ),
        TextButton(
          onPressed: () => closeGuard.pop(ctx, 'save'),
          child: const Text('保存并退出', style: TextStyle(color: Colors.green)),
        ),
      ],
    ),
  );
}

Widget _buildDetailBottomSheetShell(
  BuildContext context, {
  required String title,
  required List<Widget> children,
  String? subtitle,
}) {
  return SingleChildScrollView(
    child: Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(context).viewInsets.bottom + 20,
        top: 20,
        left: 20,
        right: 20,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            title,
            style: TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.bold,
              color: Theme.of(context).textTheme.bodyLarge?.color,
            ),
          ),
          if (subtitle != null) ...[
            const SizedBox(height: 8),
            Text(
              subtitle,
              style: TextStyle(fontSize: 12, color: Colors.grey[600]),
            ),
          ],
          const SizedBox(height: 15),
          ...children,
        ],
      ),
    ),
  );
}

InputDecoration _detailInputDecoration(
  BuildContext context, {
  required String labelText,
  String? hintText,
  String? errorText,
  Widget? prefixIcon,
}) =>
    InputDecoration(
      labelText: labelText,
      hintText: hintText,
      errorText: errorText,
      prefixIcon: prefixIcon,
      border: const OutlineInputBorder(),
      filled: true,
      fillColor: Theme.of(context).colorScheme.surfaceContainerHighest,
    );

Widget _buildOrangePrimarySaveButton({
  required String label,
  required VoidCallback onPressed,
}) =>
    ElevatedButton(
      onPressed: onPressed,
      style: ElevatedButton.styleFrom(
        backgroundColor: Colors.orange,
        padding: const EdgeInsets.symmetric(vertical: 14),
      ),
      child: Text(
        label,
        style: const TextStyle(
          color: Colors.black,
          fontWeight: FontWeight.bold,
        ),
      ),
    );

Future<T?> _showDetailBottomSheet<T>(
  BuildContext context, {
  required Widget child,
  ShapeBorder? shape,
}) =>
    showModalBottomSheet<T>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: shape,
      builder: (_) => child,
    );

/// 弹出新增步骤底部表单，取消返回 null。
Future<AddStepResult?> showAddStepBottomSheet(
  BuildContext context, {
  String initialTitle = '',
  String initialDescription = '',
}) =>
    _showDetailBottomSheet<AddStepResult>(
      context,
      child: _AddStepBottomSheet(
        initialTitle: initialTitle,
        initialDescription: initialDescription,
      ),
    );

class _AddStepBottomSheet extends StatefulWidget {
  final String initialTitle;
  final String initialDescription;

  const _AddStepBottomSheet({
    required this.initialTitle,
    required this.initialDescription,
  });

  @override
  State<_AddStepBottomSheet> createState() => _AddStepBottomSheetState();
}

class _AddStepBottomSheetState extends State<_AddStepBottomSheet> {
  late final TextEditingController _titleController;
  late final TextEditingController _descController;
  final _closeGuard = DialogCloseGuard();
  String? _errorText;

  @override
  void initState() {
    super.initState();
    _titleController = TextEditingController(text: widget.initialTitle);
    _descController = TextEditingController(text: widget.initialDescription);
  }

  @override
  void dispose() {
    _titleController.dispose();
    _descController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return _buildDetailBottomSheetShell(
      context,
      title: '添加步骤',
      children: [
        TextField(
          controller: _titleController,
          onChanged: (_) {
            if (_errorText != null) {
              setState(() => _errorText = null);
            }
          },
          decoration: _detailInputDecoration(
            context,
            labelText: '步骤标题 (可选)',
            hintText: '例如：站位、瞄点',
          ),
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _descController,
          autofocus: true,
          maxLines: 3,
          onChanged: (_) {
            if (_errorText != null) {
              setState(() => _errorText = null);
            }
          },
          decoration: _detailInputDecoration(
            context,
            labelText: '说明文字',
            hintText: '在此输入详细操作说明...',
            errorText: _errorText,
          ),
        ),
        const SizedBox(height: 20),
        ElevatedButton(
          onPressed: () {
            if (_closeGuard.isClosing) return;
            if (_descController.text.trim().isEmpty &&
                _titleController.text.trim().isEmpty) {
              setState(() => _errorText = '请至少输入标题或说明');
              return;
            }
            _closeGuard.pop<AddStepResult>(
              context,
              (
                action: AddStepAction.textOnly,
                title: _titleController.text,
                description: _descController.text,
              ),
            );
          },
          style: ElevatedButton.styleFrom(
            backgroundColor: Colors.grey[800],
            padding: const EdgeInsets.symmetric(vertical: 12),
          ),
          child: const Text(
            '保存 (仅文字)',
            style: TextStyle(color: Colors.white),
          ),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: ElevatedButton.icon(
                onPressed: () => _closeGuard.pop<AddStepResult>(
                  context,
                  (
                    action: AddStepAction.withImage,
                    title: _titleController.text,
                    description: _descController.text,
                  ),
                ),
                icon: const Icon(Icons.image, color: Colors.black),
                label: const Text(
                  '加图并保存',
                  style: TextStyle(
                    color: Colors.black,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.orange,
                ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: ElevatedButton.icon(
                onPressed: () => _closeGuard.pop<AddStepResult>(
                  context,
                  (
                    action: AddStepAction.withVideo,
                    title: _titleController.text,
                    description: _descController.text,
                  ),
                ),
                icon: const Icon(Icons.videocam, color: Colors.white),
                label: const Text(
                  '加视频并保存',
                  style: TextStyle(color: Colors.white),
                ),
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.blueAccent,
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// 弹出编辑步骤文字底部表单，取消返回 null。
Future<EditStepResult?> showEditStepBottomSheet(
  BuildContext context, {
  required String initialTitle,
  required String initialDescription,
}) =>
    _showDetailBottomSheet<EditStepResult>(
      context,
      child: _TwoFieldEditBottomSheet<EditStepResult>(
        title: '编辑步骤',
        firstInitialText: initialTitle,
        secondInitialText: initialDescription,
        firstLabel: '步骤标题',
        secondLabel: '说明文字',
        secondAutofocus: true,
        secondMaxLines: 4,
        fieldGap: 10,
        saveLabel: '保存修改',
        buildResult: (first, second) => (title: first, description: second),
      ),
    );

/// 弹出编辑作者底部表单，取消返回 null。
Future<String?> showEditAuthorBottomSheet(
  BuildContext context, {
  required String initialAuthor,
  required List<String> authorHistory,
  required String defaultAuthor,
}) =>
    _showDetailBottomSheet<String>(
      context,
      child: _EditAuthorBottomSheet(
        initialAuthor: initialAuthor,
        authorHistory: authorHistory,
        defaultAuthor: defaultAuthor,
      ),
    );

class _EditAuthorBottomSheet extends StatefulWidget {
  final String initialAuthor;
  final List<String> authorHistory;
  final String defaultAuthor;

  const _EditAuthorBottomSheet({
    required this.initialAuthor,
    required this.authorHistory,
    required this.defaultAuthor,
  });

  @override
  State<_EditAuthorBottomSheet> createState() => _EditAuthorBottomSheetState();
}

class _EditAuthorBottomSheetState extends State<_EditAuthorBottomSheet> {
  late final TextEditingController _authorController;
  final _closeGuard = DialogCloseGuard();

  @override
  void initState() {
    super.initState();
    _authorController = TextEditingController(text: widget.initialAuthor);
  }

  @override
  void dispose() {
    _authorController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return _buildDetailBottomSheetShell(
      context,
      title: '编辑作者',
      children: [
        if (widget.authorHistory.isNotEmpty) ...[
          const Text(
            '历史作者',
            style: TextStyle(fontSize: 12, color: Colors.grey),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: widget.authorHistory
                .map(
                  (author) => ActionChip(
                    label: Text(author),
                    onPressed: () {
                      setState(() {
                        _authorController.text = author;
                      });
                    },
                    backgroundColor: _authorController.text == author
                        ? Colors.orange.withValues(alpha: 0.3)
                        : null,
                  ),
                )
                .toList(),
          ),
          const SizedBox(height: 15),
        ],
        TextField(
          controller: _authorController,
          autofocus: true,
          decoration: _detailInputDecoration(
            context,
            labelText: '作者名',
            hintText: '留空则使用默认: ${widget.defaultAuthor}',
          ),
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: 20),
        _buildOrangePrimarySaveButton(
          label: '保存',
          onPressed: () => _closeGuard.pop<String>(
            context,
            _authorController.text.trim(),
          ),
        ),
      ],
    );
  }
}

/// 弹出编辑原始出处底部表单，取消返回 null。
Future<EditSourceResult?> showEditSourceBottomSheet(
  BuildContext context, {
  required String initialUrl,
  required String initialNote,
}) =>
    _showDetailBottomSheet<EditSourceResult>(
      context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      child: _TwoFieldEditBottomSheet<EditSourceResult>(
        title: '编辑原始出处',
        subtitle: '记录道具的来源，方便溯源和致谢原作者',
        firstInitialText: initialUrl,
        secondInitialText: initialNote,
        firstLabel: '出处链接',
        firstHint: '输入视频/帖子链接（可选）',
        firstPrefixIcon: const Icon(Icons.link),
        firstKeyboardType: TextInputType.url,
        secondLabel: '备注',
        secondHint: '例如：来源于xxx的教程（可选）',
        secondPrefixIcon: const Icon(Icons.notes),
        secondMaxLines: 2,
        fieldGap: 15,
        saveLabel: '保存',
        buildResult: (first, second) =>
            (url: first.trim(), note: second.trim()),
      ),
    );

class _TwoFieldEditBottomSheet<T> extends StatefulWidget {
  final String title;
  final String? subtitle;
  final String firstInitialText;
  final String secondInitialText;
  final String firstLabel;
  final String? firstHint;
  final Widget? firstPrefixIcon;
  final TextInputType? firstKeyboardType;
  final String secondLabel;
  final String? secondHint;
  final Widget? secondPrefixIcon;
  final bool secondAutofocus;
  final int secondMaxLines;
  final double fieldGap;
  final String saveLabel;
  final T Function(String first, String second) buildResult;

  const _TwoFieldEditBottomSheet({
    required this.title,
    this.subtitle,
    required this.firstInitialText,
    required this.secondInitialText,
    required this.firstLabel,
    this.firstHint,
    this.firstPrefixIcon,
    this.firstKeyboardType,
    required this.secondLabel,
    this.secondHint,
    this.secondPrefixIcon,
    this.secondAutofocus = false,
    required this.secondMaxLines,
    required this.fieldGap,
    required this.saveLabel,
    required this.buildResult,
  });

  @override
  State<_TwoFieldEditBottomSheet<T>> createState() =>
      _TwoFieldEditBottomSheetState<T>();
}

class _TwoFieldEditBottomSheetState<T>
    extends State<_TwoFieldEditBottomSheet<T>> {
  late final TextEditingController _firstController;
  late final TextEditingController _secondController;
  final _closeGuard = DialogCloseGuard();

  @override
  void initState() {
    super.initState();
    _firstController = TextEditingController(text: widget.firstInitialText);
    _secondController = TextEditingController(text: widget.secondInitialText);
  }

  @override
  void dispose() {
    _firstController.dispose();
    _secondController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return _buildDetailBottomSheetShell(
      context,
      title: widget.title,
      subtitle: widget.subtitle,
      children: [
        TextField(
          controller: _firstController,
          keyboardType: widget.firstKeyboardType,
          decoration: _detailInputDecoration(
            context,
            labelText: widget.firstLabel,
            hintText: widget.firstHint,
            prefixIcon: widget.firstPrefixIcon,
          ),
        ),
        SizedBox(height: widget.fieldGap),
        TextField(
          controller: _secondController,
          autofocus: widget.secondAutofocus,
          maxLines: widget.secondMaxLines,
          decoration: _detailInputDecoration(
            context,
            labelText: widget.secondLabel,
            hintText: widget.secondHint,
            prefixIcon: widget.secondPrefixIcon,
          ),
        ),
        const SizedBox(height: 20),
        _buildOrangePrimarySaveButton(
          label: widget.saveLabel,
          onPressed: () => _closeGuard.pop<T>(
            context,
            widget.buildResult(_firstController.text, _secondController.text),
          ),
        ),
      ],
    );
  }
}
