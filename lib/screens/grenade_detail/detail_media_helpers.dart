import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:isar_community/isar.dart';
import 'package:pasteboard/pasteboard.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:photo_view/photo_view.dart';
import 'package:pro_image_editor/designs/frosted_glass/frosted_glass.dart';
import 'package:pro_image_editor/pro_image_editor.dart';

import '../../models.dart';
import '../../services/data_service.dart';
import '../../services/settings_service.dart';
import '../../widgets/path_image_provider.dart';

/// 媒体导入来源选项。
enum DetailMediaSource { gallery, clipboard }

/// 弹出媒体来源底部选择面板。
Future<DetailMediaSource?> showDetailMediaSourcePicker(
  BuildContext context,
  bool isImage,
) {
  var isClosing = false;
  void selectSource(BuildContext ctx, DetailMediaSource source) {
    if (isClosing || !ctx.mounted) return;
    final route = ModalRoute.of(ctx);
    if (route != null && (!route.isActive || !route.isCurrent)) return;
    isClosing = true;
    Navigator.pop(ctx, source);
  }

  return showModalBottomSheet<DetailMediaSource>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Theme.of(context).colorScheme.surface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
    ),
    builder: (ctx) => Padding(
      padding: const EdgeInsets.all(20),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              isImage ? '选择图片来源' : '选择视频来源',
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.bold,
                color: Theme.of(ctx).textTheme.bodyLarge?.color,
              ),
            ),
            const SizedBox(height: 20),
            ListTile(
              leading:
                  const Icon(Icons.photo_library, color: Colors.blueAccent),
              title: const Text('从图库选择'),
              onTap: () => selectSource(ctx, DetailMediaSource.gallery),
            ),
            ListTile(
              leading:
                  const Icon(Icons.content_paste, color: Colors.orangeAccent),
              title: const Text('从剪切板粘贴'),
              subtitle: const Text('读取已复制的媒体文件'),
              onTap: () => selectSource(ctx, DetailMediaSource.clipboard),
            ),
            const SizedBox(height: 10),
          ],
        ),
      ),
    ),
  );
}

/// 构建详情页统一的图片涂鸦编辑器中文配置。
ProImageEditorConfigs buildDetailImageEditorConfigs() {
  return ProImageEditorConfigs(
    designMode: ImageEditorDesignMode.cupertino,
    theme: ThemeData.dark().copyWith(
      scaffoldBackgroundColor: Colors.black,
      iconTheme: const IconThemeData(color: Colors.white),
    ),
    mainEditor: MainEditorConfigs(
      tools: const [
        SubEditorMode.paint,
        SubEditorMode.text,
        SubEditorMode.cropRotate,
        SubEditorMode.tune,
        SubEditorMode.filter,
        SubEditorMode.blur,
        SubEditorMode.emoji,
      ],
      widgets: MainEditorWidgets(
        appBar: (editor, rebuildStream) => null,
        bottomBar: (editor, rebuildStream, key) => null,
        bodyItems: (editor, rebuildStream) => [
          ReactiveWidget(
            stream: rebuildStream,
            builder: (_) => FrostedGlassActionBar(
              editor: editor,
              openStickerEditor: () {},
            ),
          ),
        ],
      ),
    ),
    paintEditor: PaintEditorConfigs(
      widgets: PaintEditorWidgets(
        appBar: (paintEditor, rebuildStream) => null,
        bottomBar: (paintEditor, rebuildStream) => null,
        bodyItems: (paintEditor, rebuildStream) => [
          ReactiveWidget(
            stream: rebuildStream,
            builder: (_) => paintEditor.isActive
                ? const SizedBox.shrink()
                : FrostedGlassPaintAppbar(paintEditor: paintEditor),
          ),
          ReactiveWidget(
            stream: rebuildStream,
            builder: (_) =>
                FrostedGlassPaintBottomBar(paintEditor: paintEditor),
          ),
        ],
      ),
    ),
    textEditor: TextEditorConfigs(
      widgets: TextEditorWidgets(
        appBar: (textEditor, rebuildStream) => null,
        bottomBar: (textEditor, rebuildStream) => null,
        bodyItems: (textEditor, rebuildStream) => [
          ReactiveWidget(
            stream: rebuildStream,
            builder: (_) => const FrostedGlassEffect(
              radius: BorderRadius.zero,
              child: SizedBox.expand(),
            ),
          ),
          ReactiveWidget(
            stream: rebuildStream,
            builder: (_) => FrostedGlassTextAppbar(textEditor: textEditor),
          ),
          ReactiveWidget(
            stream: rebuildStream,
            builder: (_) => FrostedGlassTextBottomBar(
              configs: textEditor.configs,
              initColor: textEditor.primaryColor,
              onColorChanged: (color) => textEditor.primaryColor = color,
              selectedStyle: textEditor.selectedTextStyle,
              onFontChange: textEditor.setTextStyle,
            ),
          ),
        ],
      ),
    ),
    cropRotateEditor: CropRotateEditorConfigs(
      widgets: CropRotateEditorWidgets(
        appBar: (cropRotateEditor, rebuildStream) => null,
        bottomBar: (cropRotateEditor, rebuildStream) => ReactiveWidget(
          stream: rebuildStream,
          builder: (_) => FrostedGlassCropRotateToolbar(
            configs: cropRotateEditor.configs,
            onCancel: cropRotateEditor.close,
            onRotate: cropRotateEditor.rotate,
            onDone: cropRotateEditor.done,
            onReset: cropRotateEditor.reset,
            openAspectRatios: cropRotateEditor.openAspectRatioOptions,
          ),
        ),
      ),
    ),
    filterEditor: FilterEditorConfigs(
      widgets: FilterEditorWidgets(
        appBar: (filterEditor, rebuildStream) => null,
        bodyItems: (filterEditor, rebuildStream) => [
          ReactiveWidget(
            stream: rebuildStream,
            builder: (_) =>
                FrostedGlassFilterAppbar(filterEditor: filterEditor),
          ),
        ],
      ),
    ),
    blurEditor: BlurEditorConfigs(
      widgets: BlurEditorWidgets(
        appBar: (blurEditor, rebuildStream) => null,
        bodyItems: (blurEditor, rebuildStream) => [
          ReactiveWidget(
            stream: rebuildStream,
            builder: (_) => FrostedGlassBlurAppbar(blurEditor: blurEditor),
          ),
        ],
      ),
    ),
    tuneEditor: TuneEditorConfigs(
      widgets: TuneEditorWidgets(
        appBar: (tuneEditor, rebuildStream) => null,
        bottomBar: (tuneEditor, rebuildStream) => null,
        bodyItems: (tuneEditor, rebuildStream) => [
          ReactiveWidget(
            stream: rebuildStream,
            builder: (_) => FrostedGlassTuneAppbar(tuneEditor: tuneEditor),
          ),
          ReactiveWidget(
            stream: rebuildStream,
            builder: (_) => FrostedGlassTuneBottombar(tuneEditor: tuneEditor),
          ),
        ],
      ),
    ),
    dialogConfigs: DialogConfigs(
      widgets: DialogWidgets(
        loadingDialog: (message, configs) => FrostedGlassLoadingDialog(
          message: message,
          configs: configs,
        ),
      ),
    ),
    i18n: const I18n(
      various: I18nVarious(
        loadingDialogMsg: '正在处理...',
        closeEditorWarningTitle: '确认关闭',
        closeEditorWarningMessage: '确定要关闭编辑器吗？未保存的更改将丢失',
        closeEditorWarningConfirmBtn: '确定',
        closeEditorWarningCancelBtn: '取消',
      ),
      paintEditor: I18nPaintEditor(
        bottomNavigationBarText: '画笔',
        freestyle: '自由线',
        arrow: '箭头',
        line: '直线',
        rectangle: '矩形',
        circle: '圆形',
        dashLine: '虚线',
        lineWidth: '线宽',
        toggleFill: '填充',
        undo: '撤销',
        redo: '重做',
        done: '完成',
        back: '返回',
      ),
      textEditor: I18nTextEditor(
        inputHintText: '输入文字',
        bottomNavigationBarText: '文字',
        done: '完成',
        back: '返回',
        textAlign: '对齐',
        backgroundMode: '背景模式',
      ),
      cropRotateEditor: I18nCropRotateEditor(
        bottomNavigationBarText: '裁剪',
        rotate: '旋转',
        ratio: '比例',
        back: '返回',
        done: '完成',
        reset: '重置',
        undo: '撤销',
        redo: '重做',
      ),
      filterEditor: I18nFilterEditor(
        bottomNavigationBarText: '滤镜',
        back: '返回',
        done: '完成',
      ),
      blurEditor: I18nBlurEditor(
        bottomNavigationBarText: '模糊',
        back: '返回',
        done: '完成',
      ),
      tuneEditor: I18nTuneEditor(
        bottomNavigationBarText: '调色',
        back: '返回',
        done: '完成',
        brightness: '亮度',
        contrast: '对比度',
        saturation: '饱和度',
        exposure: '曝光',
        hue: '色调',
        temperature: '色温',
        sharpness: '锐度',
        fade: '褪色',
        luminance: '明度',
      ),
      emojiEditor: I18nEmojiEditor(bottomNavigationBarText: '表情'),
      cancel: '取消',
      undo: '撤销',
      redo: '重做',
      done: '完成',
      remove: '删除',
    ),
  );
}

/// 生成防同名覆盖的唯一媒体文件路径。
String buildUniqueDetailMediaPath(
  String dataPath, {
  required String extension,
  DateTime? timestamp,
}) {
  final normalizedExt = extension.isEmpty || extension.startsWith('.')
      ? extension
      : '.$extension';
  final stem = (timestamp ?? DateTime.now()).millisecondsSinceEpoch.toString();
  var candidate = p.join(dataPath, '$stem$normalizedExt');
  var suffix = 1;
  while (File(candidate).existsSync()) {
    candidate = p.join(dataPath, '${stem}_$suffix$normalizedExt');
    suffix++;
  }
  return candidate;
}

bool _canOpenDetailImageEditor(
  BuildContext context, {
  bool Function()? isCancelled,
}) {
  if (!context.mounted) return false;
  if (isCancelled?.call() == true) return false;
  return ModalRoute.of(context)?.isCurrent ?? true;
}

/// 打开图片涂鸦编辑器并在确认后触发回调与关闭编辑器路由。
Future<void> openDetailImageEditor(
  BuildContext context, {
  required File file,
  required Future<void> Function(Uint8List bytes) onSave,
  bool Function()? isCancelled,
}) async {
  if (!_canOpenDetailImageEditor(context, isCancelled: isCancelled)) return;
  var isSaving = false;
  var isClosing = false;
  var suppressNextMainClose = false;
  var isDoneEditingFlow = false;
  await Navigator.push<void>(
    context,
    MaterialPageRoute(
      builder: (editorContext) {
        final editorRoute = ModalRoute.of(editorContext);
        void closeEditorRoute() {
          if (isClosing || !editorContext.mounted) return;
          final isCurrentRoute = editorRoute == null
              ? (ModalRoute.of(editorContext)?.isCurrent ?? true)
              : (editorRoute.isActive && editorRoute.isCurrent);
          if (!isCurrentRoute) return;
          isClosing = true;
          Navigator.pop(editorContext);
        }

        return ProImageEditor.file(
          file,
          callbacks: ProImageEditorCallbacks(
            onImageEditingStarted: () {
              isDoneEditingFlow = true;
            },
            cropRotateEditorCallbacks: CropRotateEditorCallbacks(
              onDone: () {
                // 裁剪子编辑器完成也会触发 onImageEditingStarted，此处及时复位避免误判
                isDoneEditingFlow = false;
              },
            ),
            onImageEditingComplete: (Uint8List bytes) async {
              if (isSaving || isClosing) return;
              isSaving = true;
              suppressNextMainClose = false;
              try {
                await onSave(bytes);
                closeEditorRoute();
              } catch (e) {
                debugPrint('Image editing save error: $e');
                if (!isDoneEditingFlow) rethrow;
                // doneEditing 未包裹 try/finally，吞并异常使 hide() 与状态复位继续执行
                suppressNextMainClose = true;
                final messenger = editorContext.mounted
                    ? ScaffoldMessenger.maybeOf(editorContext)
                    : (context.mounted
                        ? ScaffoldMessenger.maybeOf(context)
                        : null);
                messenger?.showSnackBar(
                  SnackBar(content: Text('保存失败: $e')),
                );
              } finally {
                // 复位流程标志与保存锁以兼容重试，成功关闭时已由 isClosing 锁住后续闭合
                isDoneEditingFlow = false;
                isSaving = false;
              }
            },
            onCloseEditor: (editorMode) {
              if (isSaving) return;
              if (editorMode == EditorMode.main) {
                if (suppressNextMainClose) {
                  suppressNextMainClose = false;
                  return;
                }
                closeEditorRoute();
                return;
              }
              // 子编辑器独立路由退场不置位 isClosing，且主路由恢复顶层后阻断同帧连点穿透
              if (isClosing || !editorContext.mounted) return;
              final hasSubEditorOnTop = editorRoute == null ||
                  (editorRoute.isActive && !editorRoute.isCurrent);
              if (!hasSubEditorOnTop) return;
              Navigator.pop(editorContext);
            },
          ),
          configs: buildDetailImageEditorConfigs(),
        );
      },
    ),
  );
}

Future<bool> _validateEditableImageFile(
  BuildContext context,
  File file, {
  bool Function()? isCancelled,
}) async {
  var isValid = false;
  ui.Codec? codec;
  ui.FrameInfo? frame;
  try {
    final bytes = await file.readAsBytes();
    if (bytes.isNotEmpty) {
      codec = await ui.instantiateImageCodec(bytes);
      frame = await codec.getNextFrame();
      isValid = frame.image.width > 0 && frame.image.height > 0;
    }
  } catch (e) {
    debugPrint('Image decode validation error: $e');
    isValid = false;
  } finally {
    frame?.image.dispose();
    codec?.dispose();
  }

  if (!isValid &&
      context.mounted &&
      _canOpenDetailImageEditor(context, isCancelled: isCancelled)) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('图片文件无效或已损坏，无法打开编辑器')),
    );
  }
  return isValid;
}

String _formatDetailMediaError(String prefix, Object error) {
  debugPrint('$prefix: $error');
  final detail = switch (error) {
    PlatformException e => e.message ?? e.code,
    FileSystemException e => e.message,
    _ => error.toString(),
  };
  return '$prefix: $detail';
}

Future<String?> _editAndSaveNewImage(
  BuildContext context,
  File sourceFile,
  String dataPath, {
  bool Function()? isCancelled,
}) async {
  if (!_canOpenDetailImageEditor(context, isCancelled: isCancelled)) return null;
  final isValid = await _validateEditableImageFile(
    context,
    sourceFile,
    isCancelled: isCancelled,
  );
  if (!isValid ||
      !context.mounted ||
      !_canOpenDetailImageEditor(context, isCancelled: isCancelled)) {
    return null;
  }
  String? resultPath;
  await openDetailImageEditor(
    context,
    file: sourceFile,
    isCancelled: isCancelled,
    onSave: (bytes) async {
      if (isCancelled?.call() == true) return;
      final savePath = buildUniqueDetailMediaPath(dataPath, extension: '.jpg');
      var committed = false;
      try {
        await File(savePath).writeAsBytes(bytes);
        if (isCancelled?.call() == true) return;
        resultPath = savePath;
        committed = true;
      } finally {
        if (!committed) {
          await DataService.deleteMediaFile(savePath);
        }
      }
    },
  );
  return resultPath;
}

/// 从剪贴板读取图片并经涂鸦编辑器保存为步骤图片文件。
Future<String?> processImageFromClipboard(
  BuildContext context,
  String dataPath, {
  bool Function()? isCancelled,
}) async {
  if (isCancelled?.call() == true || !context.mounted) return null;
  File? tempFile;
  String? createdTempPath;

  try {
    final imageBytes = await Pasteboard.image;
    if (isCancelled?.call() == true || !context.mounted) return null;

    if (imageBytes != null && imageBytes.isNotEmpty) {
      final tempDir = await getTemporaryDirectory();
      if (isCancelled?.call() == true || !context.mounted) return null;
      final tempPath = p.join(
        tempDir.path,
        '_clipboard_temp_${DateTime.now().millisecondsSinceEpoch}.png',
      );
      createdTempPath = tempPath;
      tempFile = File(tempPath);
      await tempFile.writeAsBytes(imageBytes);
      if (isCancelled?.call() == true || !context.mounted) return null;
    } else {
      final files = await Pasteboard.files();
      if (isCancelled?.call() == true || !context.mounted) return null;
      for (final filePath in files) {
        final ext = p.extension(filePath).toLowerCase();
        if (DataService.trackedImageExtensions.contains(ext) && ext != '.svg') {
          tempFile = File(filePath);
          break;
        }
      }
    }

    if (tempFile == null || !await tempFile.exists()) {
      if (context.mounted && isCancelled?.call() != true) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('剪切板中没有找到图片')),
        );
      }
      return null;
    }

    if (isCancelled?.call() == true || !context.mounted) return null;
    return await _editAndSaveNewImage(
      context,
      tempFile,
      dataPath,
      isCancelled: isCancelled,
    );
  } catch (e) {
    if (e is! PlatformException && e is! FileSystemException) rethrow;
    final msg = _formatDetailMediaError('读取剪切板图片失败', e);
    if (context.mounted && isCancelled?.call() != true) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
    }
    return null;
  } finally {
    if (createdTempPath != null) {
      await DataService.deleteMediaFile(createdTempPath);
    }
  }
}

/// 从剪贴板文件列表中读取视频并复制到数据目录。
Future<String?> processVideoFromClipboard(
  BuildContext context,
  String dataPath, {
  bool Function()? isCancelled,
}) async {
  if (isCancelled?.call() == true || !context.mounted) return null;
  final List<String> files;
  try {
    files = await Pasteboard.files();
  } catch (e) {
    if (e is! PlatformException && e is! FileSystemException) rethrow;
    final msg = _formatDetailMediaError('读取剪切板视频失败', e);
    if (context.mounted && isCancelled?.call() != true) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
    }
    return null;
  }
  if (isCancelled?.call() == true || !context.mounted) return null;
  if (files.isEmpty) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('剪切板中没有找到文件')),
      );
    }
    return null;
  }

  String? videoPath;
  for (final filePath in files) {
    final ext = p.extension(filePath).toLowerCase();
    if (DataService.trackedVideoExtensions.contains(ext)) {
      videoPath = filePath;
      break;
    }
  }

  if (videoPath == null) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('剪切板中没有找到视频文件')),
      );
    }
    return null;
  }

  String? savePath;
  try {
    savePath = buildUniqueDetailMediaPath(
      dataPath,
      extension: p.extension(videoPath),
    );
    await File(videoPath).copy(savePath);
    if (isCancelled?.call() == true || !context.mounted) {
      await DataService.deleteMediaFile(savePath);
      return null;
    }
    return savePath;
  } catch (e) {
    if (savePath != null) {
      await DataService.deleteMediaFile(savePath);
    }
    final msg = _formatDetailMediaError('复制视频失败', e);
    if (context.mounted && isCancelled?.call() != true) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
    }
    return null;
  }
}

/// 拾取并处理新媒体文件（桌面端支持图库或剪贴板）。
Future<String?> pickAndProcessDetailMedia(
  BuildContext context, {
  required String dataPath,
  required bool isImage,
  bool Function()? isCancelled,
}) async {
  if (isCancelled?.call() == true || !context.mounted) return null;
  // 仅桌面端提供来源选择，移动端直接打开系统图库
  final isDesktop = SettingsService.isDesktop;
  if (isDesktop) {
    final source = await showDetailMediaSourcePicker(context, isImage);
    if (source == null || isCancelled?.call() == true || !context.mounted) {
      return null;
    }
    if (source == DetailMediaSource.clipboard) {
      return isImage
          ? processImageFromClipboard(
              context,
              dataPath,
              isCancelled: isCancelled,
            )
          : processVideoFromClipboard(
              context,
              dataPath,
              isCancelled: isCancelled,
            );
    }
  }

  final picker = ImagePicker();
  if (isImage) {
    final xFile = await picker.pickImage(source: ImageSource.gallery);
    if (xFile == null || isCancelled?.call() == true || !context.mounted) {
      return null;
    }
    return _editAndSaveNewImage(
      context,
      File(xFile.path),
      dataPath,
      isCancelled: isCancelled,
    );
  }

  final xFile = await picker.pickVideo(source: ImageSource.gallery);
  if (xFile == null || isCancelled?.call() == true || !context.mounted) {
    return null;
  }
  String? savePath;
  try {
    savePath = buildUniqueDetailMediaPath(
      dataPath,
      extension: p.extension(xFile.path),
    );
    await File(xFile.path).copy(savePath);
    if (isCancelled?.call() == true || !context.mounted) {
      await DataService.deleteMediaFile(savePath);
      return null;
    }
    return savePath;
  } catch (e) {
    if (savePath != null) {
      await DataService.deleteMediaFile(savePath);
    }
    debugPrint('Video copy error: $e');
    return null;
  }
}

/// 重新编辑步骤图片，写库失败时自动回滚并清理临时文件。
Future<bool> editDetailStepImage(
  BuildContext context, {
  required Isar isar,
  required Grenade grenade,
  required StepMedia media,
  required Future<void> Function() onCommitted,
  bool Function()? isCancelled,
  bool Function()? isCommitCancelled,
}) async {
  bool isPrePushAborted() => !isar.isOpen || (isCancelled?.call() ?? false);
  bool isSaveAborted() =>
      !isar.isOpen || ((isCommitCancelled ?? isCancelled)?.call() ?? false);
  if (media.type != MediaType.image) return false;
  if (!_canOpenDetailImageEditor(context, isCancelled: isPrePushAborted)) {
    return false;
  }
  final file = File(media.localPath);
  final isValid = await _validateEditableImageFile(
    context,
    file,
    isCancelled: isPrePushAborted,
  );
  if (!isValid ||
      !context.mounted ||
      !_canOpenDetailImageEditor(context, isCancelled: isPrePushAborted)) {
    return false;
  }

  final dataService = DataService(isar);
  final dataPath = isar.directory ?? '';
  var updated = false;

  await openDetailImageEditor(
    context,
    file: file,
    isCancelled: isPrePushAborted,
    onSave: (bytes) async {
      if (isSaveAborted()) return;
      final previousPath = media.localPath;
      final savePath = buildUniqueDetailMediaPath(dataPath, extension: '.jpg');
      var committedToDb = false;
      try {
        await File(savePath).writeAsBytes(bytes);
        if (isSaveAborted()) return;

        media.localPath = savePath;
        final now = DateTime.now();
        var saved = false;
        await isar.writeTxn(() async {
          if (isSaveAborted()) return;
          final freshMedia = await isar.stepMedias.get(media.id);
          final latest = await isar.grenades.get(grenade.id);
          if (freshMedia == null || latest == null) return;
          freshMedia.localPath = savePath;
          await isar.stepMedias.put(freshMedia);
          latest.updatedAt = now;
          latest.hasLocalEdits = true;
          await isar.grenades.put(latest);
          saved = true;
        });
        if (!saved) return;
        committedToDb = true;
        grenade.updatedAt = now;
        grenade.hasLocalEdits = true;
      } catch (_) {
        if (!isar.isOpen) return;
        rethrow;
      } finally {
        if (!committedToDb) {
          media.localPath = previousPath;
          await DataService.deleteMediaFile(savePath);
        }
      }

      if (isSaveAborted()) return;
      if (previousPath != savePath) {
        await dataService.deleteMediaFileIfUnused(
          previousPath,
          excludingMediaId: media.id,
        );
      }
      if (isSaveAborted()) return;
      await onCommitted();
      updated = true;
    },
  );
  return updated;
}

Widget _buildFullscreenImagePlaceholder() {
  return const Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      Icon(Icons.broken_image_outlined, size: 48, color: Colors.white54),
      SizedBox(height: 12),
      Text(
        '图片不存在或无法加载',
        style: TextStyle(color: Colors.white70, fontSize: 14),
      ),
    ],
  );
}

/// 打开全屏可缩放图片查看页。
void showFullscreenDetailImage(BuildContext context, String imagePath) {
  if (!context.mounted || !(ModalRoute.of(context)?.isCurrent ?? true)) return;
  final imageProvider = imageProviderFromPath(imagePath);
  var isClosing = false;
  Navigator.push(
    context,
    MaterialPageRoute(
      builder: (pageContext) => Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          backgroundColor: Colors.transparent,
          elevation: 0,
          leading: IconButton(
            icon: const Icon(Icons.close, color: Colors.white),
            onPressed: () {
              if (isClosing || !pageContext.mounted) return;
              final route = ModalRoute.of(pageContext);
              if (route != null && (!route.isActive || !route.isCurrent)) {
                return;
              }
              isClosing = true;
              Navigator.pop(pageContext);
            },
          ),
        ),
        extendBodyBehindAppBar: true,
        body: Center(
          child: imageProvider == null
              ? _buildFullscreenImagePlaceholder()
              : PhotoView(
                  imageProvider: imageProvider,
                  minScale: PhotoViewComputedScale.contained,
                  maxScale: PhotoViewComputedScale.covered * 3,
                  backgroundDecoration:
                      const BoxDecoration(color: Colors.black),
                  errorBuilder: (_, __, ___) =>
                      _buildFullscreenImagePlaceholder(),
                ),
        ),
      ),
    ),
  );
}
