import 'package:flutter/material.dart';

import '../../services/favorite_folder_service.dart';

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

class _DetailDialogCloseGuard {
  bool _isClosing = false;

  bool get isClosing => _isClosing;

  bool tryPop<T>(BuildContext context, [T? result]) {
    if (_isClosing || !context.mounted) return false;
    final route = ModalRoute.of(context);
    if (route != null && (!route.isActive || !route.isCurrent)) return false;
    _isClosing = true;
    Navigator.pop(context, result);
    return true;
  }

  void dismissIfNotCurrent(BuildContext context) {
    if (_isClosing || !context.mounted) return;
    final route = ModalRoute.of(context);
    if (route == null) return;
    _isClosing = true;
    if (route.isCurrent) {
      Navigator.pop(context, null);
    } else if (route.isActive) {
      Navigator.of(context).removeRoute(route);
    }
  }
}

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
  final _closeGuard = _DetailDialogCloseGuard();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    _closeGuard.tryPop(context, _controller.text.trim());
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
          onPressed: () => _closeGuard.tryPop(context, null),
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
  bool isAbortedBeforeShow() {
    if ((isCancelled?.call() ?? false) || !context.mounted) return true;
    final route = ModalRoute.of(context);
    return route != null && (!route.isCurrent || !route.isActive);
  }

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
  final closeGuard = _DetailDialogCloseGuard();
  var isCreatingFolder = false;
  var isConfirming = false;
  return showDialog<int>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setDialogState) => AlertDialog(
        scrollable: true,
        title: const Text('选择收藏夹'),
        content: SizedBox(
          width: 360,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (hasVirtualDefault && folders.isEmpty)
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    selectedFolderId == pendingDefaultFolderId
                        ? Icons.radio_button_checked
                        : Icons.radio_button_unchecked,
                    size: 20,
                    color: selectedFolderId == pendingDefaultFolderId
                        ? Theme.of(ctx).colorScheme.primary
                        : Theme.of(ctx).disabledColor,
                  ),
                  title: const Text(
                    FavoriteFolderService.defaultFolderName,
                    overflow: TextOverflow.ellipsis,
                  ),
                  onTap: isConfirming
                      ? null
                      : () => setDialogState(
                            () => selectedFolderId = pendingDefaultFolderId,
                          ),
                ),
              ...folders.map(
                (f) => ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    selectedFolderId == f.id
                        ? Icons.radio_button_checked
                        : Icons.radio_button_unchecked,
                    size: 20,
                    color: selectedFolderId == f.id
                        ? Theme.of(ctx).colorScheme.primary
                        : Theme.of(ctx).disabledColor,
                  ),
                  title: Text(f.name, overflow: TextOverflow.ellipsis),
                  onTap: isConfirming
                      ? null
                      : () => setDialogState(() => selectedFolderId = f.id),
                ),
              ),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: isConfirming
                      ? null
                      : () async {
                          if (closeGuard.isClosing || isCreatingFolder) return;
                          isCreatingFolder = true;
                          try {
                            final name =
                                await showCreateFavoriteFolderDialog(ctx);
                            if (!ctx.mounted) return;
                            if (isAbortedInDialog()) {
                              closeGuard.tryPop(ctx, null);
                              return;
                            }
                            if (name == null || name.isEmpty) return;
                            try {
                              final created =
                                  await folderService.createFolder(mapId, name);
                              folders =
                                  await folderService.getFoldersByMap(mapId);
                              if (!ctx.mounted) return;
                              if (isAbortedInDialog()) {
                                closeGuard.tryPop(ctx, null);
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
                            isCreatingFolder = false;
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
            onPressed: isConfirming ? null : () => closeGuard.tryPop(ctx, null),
            child: const Text('取消'),
          ),
          ElevatedButton(
            onPressed: selectedFolderId == null || isConfirming
                ? null
                : () async {
                    if (closeGuard.isClosing ||
                        isConfirming ||
                        isCreatingFolder) {
                      return;
                    }
                    final pickedId = selectedFolderId;
                    if (pickedId == null) return;
                    if (pickedId == pendingDefaultFolderId) {
                      setDialogState(() => isConfirming = true);
                      try {
                        final defaultFolder =
                            await folderService.getOrCreateDefaultFolder(mapId);
                        if (!ctx.mounted) return;
                        final dialogRoute = ModalRoute.of(ctx);
                        final isCurrent = dialogRoute?.isCurrent ?? true;
                        if (isAbortedInDialog() || !isCurrent) {
                          closeGuard.dismissIfNotCurrent(ctx);
                          return;
                        }
                        if (defaultFolder.id <= 0) {
                          closeGuard.tryPop(ctx, null);
                          return;
                        }
                        closeGuard.tryPop(ctx, defaultFolder.id);
                      } catch (e) {
                        if (!ctx.mounted) return;
                        final dialogRoute = ModalRoute.of(ctx);
                        final isCurrent = dialogRoute?.isCurrent ?? true;
                        if (isAbortedInDialog() || !isCurrent) {
                          closeGuard.dismissIfNotCurrent(ctx);
                          return;
                        }
                        setDialogState(() => isConfirming = false);
                        ScaffoldMessenger.of(ctx).showSnackBar(
                          SnackBar(content: Text('创建默认收藏夹失败：$e')),
                        );
                      }
                      return;
                    }
                    closeGuard.tryPop(ctx, pickedId);
                  },
            child: const Text('确定'),
          ),
        ],
      ),
    ),
  );
}

/// 弹出清除爆点或穿线确认弹窗，取消返回 false。
Future<bool?> showClearImpactPointDialog(
  BuildContext context, {
  required bool isWallbang,
}) {
  final closeGuard = _DetailDialogCloseGuard();
  return showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      scrollable: true,
      title: Text(isWallbang ? '清除穿线' : '清除爆点'),
      content: Text(isWallbang ? '确定要清除已设置的穿线吗？' : '确定要清除已设置的爆点吗？'),
      actions: [
        TextButton(
          onPressed: () => closeGuard.tryPop(ctx, false),
          child: const Text('取消'),
        ),
        TextButton(
          onPressed: () => closeGuard.tryPop(ctx, true),
          child: const Text('清除', style: TextStyle(color: Colors.red)),
        ),
      ],
    ),
  );
}

/// 弹出通用删除确认弹窗，取消返回 null，确认返回 true。
Future<bool?> showDetailDeleteConfirmDialog(
  BuildContext context, {
  required String title,
  required String content,
}) {
  final closeGuard = _DetailDialogCloseGuard();
  return showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      scrollable: true,
      title: Text(title),
      content: Text(content),
      actions: [
        TextButton(
          onPressed: () => closeGuard.tryPop(ctx),
          child: const Text('取消'),
        ),
        TextButton(
          onPressed: () => closeGuard.tryPop(ctx, true),
          child: const Text('删除', style: TextStyle(color: Colors.red)),
        ),
      ],
    ),
  );
}

/// 弹出标题未保存退出确认弹窗，返回 cancel/discard/save 或 null。
Future<String?> showUnsavedTitleDialog(BuildContext context) {
  final closeGuard = _DetailDialogCloseGuard();
  return showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      scrollable: true,
      title: const Text('标题未保存'),
      content: const Text('您修改了道具标题但尚未保存，要如何处理？'),
      actions: [
        TextButton(
          onPressed: () => closeGuard.tryPop(ctx, 'cancel'),
          child: const Text('继续编辑'),
        ),
        TextButton(
          onPressed: () => closeGuard.tryPop(ctx, 'discard'),
          child: const Text('放弃修改', style: TextStyle(color: Colors.red)),
        ),
        TextButton(
          onPressed: () => closeGuard.tryPop(ctx, 'save'),
          child: const Text('保存并退出', style: TextStyle(color: Colors.green)),
        ),
      ],
    ),
  );
}

/// 弹出新增步骤底部表单，取消返回 null。
Future<AddStepResult?> showAddStepBottomSheet(
  BuildContext context, {
  String initialTitle = '',
  String initialDescription = '',
}) {
  return showModalBottomSheet<AddStepResult>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Theme.of(context).colorScheme.surface,
    builder: (_) => _AddStepBottomSheet(
      initialTitle: initialTitle,
      initialDescription: initialDescription,
    ),
  );
}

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
  final _closeGuard = _DetailDialogCloseGuard();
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
              '添加步骤',
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.bold,
                color: Theme.of(context).textTheme.bodyLarge?.color,
              ),
            ),
            const SizedBox(height: 15),
            TextField(
              controller: _titleController,
              onChanged: (_) {
                if (_errorText != null) {
                  setState(() => _errorText = null);
                }
              },
              decoration: InputDecoration(
                labelText: '步骤标题 (可选)',
                hintText: '例如：站位、瞄点',
                border: const OutlineInputBorder(),
                filled: true,
                fillColor: Theme.of(context).colorScheme.surfaceContainerHighest,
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
              decoration: InputDecoration(
                labelText: '说明文字',
                hintText: '在此输入详细操作说明...',
                errorText: _errorText,
                border: const OutlineInputBorder(),
                filled: true,
                fillColor: Theme.of(context).colorScheme.surfaceContainerHighest,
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
                _closeGuard.tryPop<AddStepResult>(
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
                    onPressed: () => _closeGuard.tryPop<AddStepResult>(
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
                    onPressed: () => _closeGuard.tryPop<AddStepResult>(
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
        ),
      ),
    );
  }
}

/// 弹出编辑步骤文字底部表单，取消返回 null。
Future<EditStepResult?> showEditStepBottomSheet(
  BuildContext context, {
  required String initialTitle,
  required String initialDescription,
}) {
  return showModalBottomSheet<EditStepResult>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Theme.of(context).colorScheme.surface,
    builder: (_) => _EditStepBottomSheet(
      initialTitle: initialTitle,
      initialDescription: initialDescription,
    ),
  );
}

class _EditStepBottomSheet extends StatefulWidget {
  final String initialTitle;
  final String initialDescription;

  const _EditStepBottomSheet({
    required this.initialTitle,
    required this.initialDescription,
  });

  @override
  State<_EditStepBottomSheet> createState() => _EditStepBottomSheetState();
}

class _EditStepBottomSheetState extends State<_EditStepBottomSheet> {
  late final TextEditingController _titleController;
  late final TextEditingController _descController;
  final _closeGuard = _DetailDialogCloseGuard();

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
              '编辑步骤',
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.bold,
                color: Theme.of(context).textTheme.bodyLarge?.color,
              ),
            ),
            const SizedBox(height: 15),
            TextField(
              controller: _titleController,
              decoration: InputDecoration(
                labelText: '步骤标题',
                border: const OutlineInputBorder(),
                filled: true,
                fillColor: Theme.of(context).colorScheme.surfaceContainerHighest,
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _descController,
              autofocus: true,
              maxLines: 4,
              decoration: InputDecoration(
                labelText: '说明文字',
                border: const OutlineInputBorder(),
                filled: true,
                fillColor: Theme.of(context).colorScheme.surfaceContainerHighest,
              ),
            ),
            const SizedBox(height: 20),
            ElevatedButton(
              onPressed: () => _closeGuard.tryPop<EditStepResult>(
                context,
                (
                  title: _titleController.text,
                  description: _descController.text,
                ),
              ),
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.orange,
                padding: const EdgeInsets.symmetric(vertical: 14),
              ),
              child: const Text(
                '保存修改',
                style: TextStyle(
                  color: Colors.black,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 弹出编辑作者底部表单，取消返回 null。
Future<String?> showEditAuthorBottomSheet(
  BuildContext context, {
  required String initialAuthor,
  required List<String> authorHistory,
  required String defaultAuthor,
}) {
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Theme.of(context).colorScheme.surface,
    builder: (_) => _EditAuthorBottomSheet(
      initialAuthor: initialAuthor,
      authorHistory: authorHistory,
      defaultAuthor: defaultAuthor,
    ),
  );
}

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
  final _closeGuard = _DetailDialogCloseGuard();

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
              '编辑作者',
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.bold,
                color: Theme.of(context).textTheme.bodyLarge?.color,
              ),
            ),
            const SizedBox(height: 15),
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
              decoration: InputDecoration(
                labelText: '作者名',
                hintText: '留空则使用默认: ${widget.defaultAuthor}',
                border: const OutlineInputBorder(),
                filled: true,
                fillColor: Theme.of(context).colorScheme.surfaceContainerHighest,
              ),
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 20),
            ElevatedButton(
              onPressed: () => _closeGuard.tryPop<String>(
                context,
                _authorController.text.trim(),
              ),
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.orange,
                padding: const EdgeInsets.symmetric(vertical: 14),
              ),
              child: const Text(
                '保存',
                style: TextStyle(
                  color: Colors.black,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 弹出编辑原始出处底部表单，取消返回 null。
Future<EditSourceResult?> showEditSourceBottomSheet(
  BuildContext context, {
  required String initialUrl,
  required String initialNote,
}) {
  return showModalBottomSheet<EditSourceResult>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Theme.of(context).colorScheme.surface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
    ),
    builder: (_) => _EditSourceBottomSheet(
      initialUrl: initialUrl,
      initialNote: initialNote,
    ),
  );
}

class _EditSourceBottomSheet extends StatefulWidget {
  final String initialUrl;
  final String initialNote;

  const _EditSourceBottomSheet({
    required this.initialUrl,
    required this.initialNote,
  });

  @override
  State<_EditSourceBottomSheet> createState() => _EditSourceBottomSheetState();
}

class _EditSourceBottomSheetState extends State<_EditSourceBottomSheet> {
  late final TextEditingController _urlController;
  late final TextEditingController _noteController;
  final _closeGuard = _DetailDialogCloseGuard();

  @override
  void initState() {
    super.initState();
    _urlController = TextEditingController(text: widget.initialUrl);
    _noteController = TextEditingController(text: widget.initialNote);
  }

  @override
  void dispose() {
    _urlController.dispose();
    _noteController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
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
              '编辑原始出处',
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.bold,
                color: Theme.of(context).textTheme.bodyLarge?.color,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              '记录道具的来源，方便溯源和致谢原作者',
              style: TextStyle(fontSize: 12, color: Colors.grey[600]),
            ),
            const SizedBox(height: 15),
            TextField(
              controller: _urlController,
              decoration: InputDecoration(
                labelText: '出处链接',
                hintText: '输入视频/帖子链接（可选）',
                prefixIcon: const Icon(Icons.link),
                border: const OutlineInputBorder(),
                filled: true,
                fillColor: Theme.of(context).colorScheme.surfaceContainerHighest,
              ),
              keyboardType: TextInputType.url,
            ),
            const SizedBox(height: 15),
            TextField(
              controller: _noteController,
              decoration: InputDecoration(
                labelText: '备注',
                hintText: '例如：来源于xxx的教程（可选）',
                prefixIcon: const Icon(Icons.notes),
                border: const OutlineInputBorder(),
                filled: true,
                fillColor: Theme.of(context).colorScheme.surfaceContainerHighest,
              ),
              maxLines: 2,
            ),
            const SizedBox(height: 20),
            ElevatedButton(
              onPressed: () => _closeGuard.tryPop<EditSourceResult>(
                context,
                (
                  url: _urlController.text.trim(),
                  note: _noteController.text.trim(),
                ),
              ),
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.orange,
                padding: const EdgeInsets.symmetric(vertical: 14),
              ),
              child: const Text(
                '保存',
                style: TextStyle(
                  color: Colors.black,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
