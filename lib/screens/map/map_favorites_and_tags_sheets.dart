import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:isar_community/isar.dart';

import '../../models.dart';
import '../../models/map_area.dart';
import '../../models/tag.dart';
import '../../providers.dart';
import '../../services/favorite_folder_service.dart';
import '../../services/tag_service.dart';
import '../../theme/app_design_system.dart';
import '../../widgets/grenade_type_icon.dart';
import '../area_manager_screen.dart';
import '../tag_manager_screen.dart';
import 'map_markers_and_lines.dart';
import 'map_providers.dart';
import 'map_toolbars.dart';

class MapFavoritesBar extends ConsumerStatefulWidget {
  final GameMap gameMap;
  final FavoriteFolderService folderService;
  final ValueChanged<Grenade> onGrenadeTap;

  const MapFavoritesBar({
    super.key,
    required this.gameMap,
    required this.folderService,
    required this.onGrenadeTap,
  });

  @override
  ConsumerState<MapFavoritesBar> createState() => _MapFavoritesBarState();
}

class _MapFavoritesBarState extends ConsumerState<MapFavoritesBar> {
  late Stream<List<FolderWithGrenades>> _favoritesStream;

  @override
  void initState() {
    super.initState();
    _favoritesStream =
        widget.folderService.watchMapFavorites(widget.gameMap.id);
  }

  @override
  void didUpdateWidget(covariant MapFavoritesBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.gameMap.id != widget.gameMap.id ||
        !identical(oldWidget.folderService.isar, widget.folderService.isar)) {
      _favoritesStream =
          widget.folderService.watchMapFavorites(widget.gameMap.id);
    }
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<List<FolderWithGrenades>>(
      stream: _favoritesStream,
      builder: (context, snapshot) {
        final allFolders = snapshot.data ?? const <FolderWithGrenades>[];
        final visibleFolders =
            allFolders.where((f) => f.grenades.isNotEmpty).toList();

        final isMobile = AppBreakpoints.isMobile(context);
        final textScale =
            math.max(1.0, MediaQuery.textScalerOf(context).scale(1.0));
        final maxSafeHeight =
            math.max(42.0, MediaQuery.sizeOf(context).height * 0.25);
        final barHeight = textScale <= 1.0
            ? 42.0
            : math.min(maxSafeHeight, 42.0 + (textScale - 1.0) * 18.0);
        final emptyVerticalPadding = textScale <= 1.0 ? 6.0 : 4.0;
        final listVerticalPadding = textScale <= 1.0 ? 6.0 : 4.0;
        final chipVerticalPadding = textScale <= 1.0 ? 4.0 : 3.0;
        return MapCapsuleSurface(
          radius: 14,
          useBlur: isMobile,
          child: Container(
            height: barHeight,
            padding: const EdgeInsets.symmetric(horizontal: 6),
            decoration: BoxDecoration(
              color: isMobile
                  ? Colors.black.withValues(alpha: 0.56)
                  : const Color(0xD612151B),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: Colors.white.withValues(alpha: 0.12),
              ),
            ),
            child: visibleFolders.isEmpty
                ? InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: () => showFavoriteFolderManager(
                      hostContext: context,
                      gameMap: widget.gameMap,
                      folderService: widget.folderService,
                      onGrenadeTap: widget.onGrenadeTap,
                    ),
                    child: Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: emptyVerticalPadding,
                      ),
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.folder_open_rounded,
                            size: 17,
                            color: Colors.orangeAccent,
                          ),
                          SizedBox(width: 6),
                          Flexible(
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                '收藏夹',
                                maxLines: 1,
                                softWrap: false,
                                style: TextStyle(
                                  color: Colors.white70,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  )
                : Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        tooltip: '管理收藏夹',
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.all(6),
                        constraints:
                            const BoxConstraints(minWidth: 30, minHeight: 30),
                        onPressed: () => showFavoriteFolderManager(
                          hostContext: context,
                          gameMap: widget.gameMap,
                          folderService: widget.folderService,
                          onGrenadeTap: widget.onGrenadeTap,
                        ),
                        icon: const Icon(
                          Icons.folder_open_rounded,
                          size: 17,
                          color: Colors.orangeAccent,
                        ),
                      ),
                      Container(
                        width: 1,
                        height: 16,
                        margin: const EdgeInsets.symmetric(horizontal: 4),
                        color: Colors.white.withValues(alpha: 0.16),
                      ),
                      Flexible(
                        child: ListView.separated(
                          shrinkWrap: true,
                          scrollDirection: Axis.horizontal,
                          padding: EdgeInsets.symmetric(
                              horizontal: 4, vertical: listVerticalPadding),
                          itemCount: visibleFolders.length,
                          separatorBuilder: (_, __) => const SizedBox(width: 6),
                          itemBuilder: (_, index) {
                            final folderData = visibleFolders[index];
                            return GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: () => showFavoriteFolderItemsSheet(
                                hostContext: context,
                                gameMap: widget.gameMap,
                                folderService: widget.folderService,
                                folderId: folderData.folder.id,
                                onGrenadeTap: widget.onGrenadeTap,
                              ),
                              child: Container(
                                padding: EdgeInsets.symmetric(
                                    horizontal: 9, vertical: chipVerticalPadding),
                                decoration: BoxDecoration(
                                  color: Colors.white.withValues(alpha: 0.1),
                                  borderRadius: BorderRadius.circular(9),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Icon(
                                      Icons.folder_rounded,
                                      size: 13,
                                      color: Colors.orangeAccent,
                                    ),
                                    const SizedBox(width: 5),
                                    FittedBox(
                                      fit: BoxFit.scaleDown,
                                      child: Text(
                                        '${folderData.folder.name} (${folderData.grenades.length})',
                                        maxLines: 1,
                                        softWrap: false,
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontSize: 12,
                                          fontWeight: FontWeight.w500,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    ],
                  ),
          ),
        );
      },
    );
  }
}

// 弹窗与抽屉同帧闭合防连点守卫
class _SheetDialogCloseGuard {
  bool isClosing = false;

  bool canClose(BuildContext dialogContext) =>
      dialogContext.mounted &&
      !isClosing &&
      (ModalRoute.of(dialogContext)?.isCurrent ?? true);

  bool pop(BuildContext dialogContext, [Object? result]) {
    if (!canClose(dialogContext)) return false;
    isClosing = true;
    Navigator.pop(dialogContext, result);
    return true;
  }
}

final Set<Object> _activeFavoriteFolderManagerContexts = <Object>{};
final Set<Object> _activeFavoriteFolderItemsSheetContexts = <Object>{};
final Set<Object> _activeFavoriteFolderDialogContexts = <Object>{};

Object _resolveRouteLockKey(BuildContext context) =>
    ModalRoute.of(context) ?? context;

bool _isContextRouteActive(
  BuildContext hostContext, {
  BuildContext? dialogContext,
  bool Function()? canOpenDialog,
}) {
  if (!hostContext.mounted) return false;
  if (dialogContext != null) {
    if (!dialogContext.mounted) return false;
    if (!(ModalRoute.of(dialogContext)?.isCurrent ?? true)) return false;
    if (canOpenDialog != null && !canOpenDialog()) return false;
    return true;
  }
  return ModalRoute.of(hostContext)?.isCurrent ?? true;
}

void _showDbClosedSnackBar(BuildContext context) {
  if (!context.mounted) return;
  ScaffoldMessenger.of(context).showSnackBar(
    const SnackBar(
      content: Text('数据库已关闭，操作未执行'),
      duration: Duration(seconds: 1),
    ),
  );
}

String _resolveGrenadeLayerNameSafely(Grenade grenade, Isar isar) {
  if (!grenade.layer.isLoaded) {
    if (!isar.isOpen) return '未知楼层';
    try {
      grenade.layer.loadSync();
    } on IsarError {
      if (isar.isOpen) rethrow;
      return '未知楼层';
    }
  }
  if (!grenade.layer.isLoaded && !isar.isOpen) return '未知楼层';
  try {
    return grenade.layer.value?.name ?? '未知楼层';
  } on IsarError {
    if (isar.isOpen) rethrow;
    return '未知楼层';
  }
}

Future<void> showFavoriteFolderItemsSheet({
  required BuildContext hostContext,
  required GameMap gameMap,
  required FavoriteFolderService folderService,
  required int folderId,
  required ValueChanged<Grenade> onGrenadeTap,
}) async {
  if (!_isContextRouteActive(hostContext)) return;
  final lockKey = _resolveRouteLockKey(hostContext);
  if (!_activeFavoriteFolderItemsSheetContexts.add(lockKey)) return;
  final closeGuard = _SheetDialogCloseGuard();
  try {
    await showModalBottomSheet(
      context: hostContext,
      isScrollControlled: true,
      backgroundColor: Theme.of(hostContext).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) {
        return SizedBox(
          height: MediaQuery.of(ctx).size.height * 0.6,
          child: StreamBuilder<List<FolderWithGrenades>>(
            stream: folderService.watchMapFavorites(gameMap.id),
            builder: (ctx, snapshot) {
              final folders = snapshot.data ?? const <FolderWithGrenades>[];
              FolderWithGrenades? folderData;
              for (final item in folders) {
                if (item.folder.id == folderId) {
                  folderData = item;
                  break;
                }
              }
              if (folderData == null) {
                return const Center(child: Text('收藏夹不存在或已删除'));
              }

              final grenades = folderData.grenades;
              return Column(
                children: [
                  ListTile(
                    leading:
                        const Icon(Icons.folder, color: Colors.orangeAccent),
                    title: Text(folderData.folder.name),
                    subtitle: Text('${grenades.length} 个收藏道具'),
                  ),
                  const Divider(height: 1),
                  Expanded(
                    child: grenades.isEmpty
                        ? const Center(child: Text('该收藏夹暂无道具'))
                        : ListView.separated(
                            itemCount: grenades.length,
                            separatorBuilder: (_, __) =>
                                const Divider(height: 1),
                            itemBuilder: (_, index) {
                              final g = grenades[index];
                              final layerName = _resolveGrenadeLayerNameSafely(
                                g,
                                folderService.isar,
                              );
                              return ListTile(
                                dense: true,
                                leading: GrenadeTypeIcon(
                                  type: g.type,
                                  color: mapTypeColor(g.type),
                                  size: 18,
                                ),
                                title: Text(
                                  g.title,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 13),
                                ),
                                subtitle: Text(
                                  '$layerName · ${mapTypeName(g.type)} · ${mapTeamName(g.team)}',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color:
                                        Theme.of(ctx).textTheme.bodySmall?.color,
                                  ),
                                ),
                                trailing: PopupMenuButton<String>(
                                  onSelected: (value) async {
                                    if (!closeGuard.canClose(ctx)) return;
                                    if (value == 'move') {
                                      await showMoveFavoriteDialog(
                                        hostContext: hostContext,
                                        gameMap: gameMap,
                                        folderService: folderService,
                                        grenade: g,
                                        currentFolderId: folderData!.folder.id,
                                        dialogContext: ctx,
                                        canOpenDialog: () =>
                                            closeGuard.canClose(ctx),
                                      );
                                    } else if (value == 'unfavorite') {
                                      if (!folderService.isar.isOpen) {
                                        _showDbClosedSnackBar(hostContext);
                                        return;
                                      }
                                      await folderService.setFavorite(g.id,
                                          favorite: false);
                                      if (!hostContext.mounted) return;
                                      if (!folderService.isar.isOpen) {
                                        _showDbClosedSnackBar(hostContext);
                                        return;
                                      }
                                      ScaffoldMessenger.of(hostContext)
                                          .showSnackBar(
                                        const SnackBar(
                                          content: Text('已取消收藏'),
                                          duration: Duration(seconds: 1),
                                        ),
                                      );
                                    }
                                  },
                                  itemBuilder: (_) => const [
                                    PopupMenuItem<String>(
                                        value: 'move',
                                        child: Text('移动到其他收藏夹')),
                                    PopupMenuItem<String>(
                                        value: 'unfavorite',
                                        child: Text('取消收藏')),
                                  ],
                                ),
                                onTap: () {
                                  if (!closeGuard.pop(ctx)) return;
                                  onGrenadeTap(g);
                                },
                              );
                            },
                          ),
                  ),
                ],
              );
            },
          ),
        );
      },
    );
  } finally {
    _activeFavoriteFolderItemsSheetContexts.remove(lockKey);
  }
}

Future<void> showMoveFavoriteDialog({
  required BuildContext hostContext,
  required GameMap gameMap,
  required FavoriteFolderService folderService,
  required Grenade grenade,
  required int currentFolderId,
  BuildContext? dialogContext,
  bool Function()? canOpenDialog,
}) async {
  final anchorContext = dialogContext ?? hostContext;
  if (!_isContextRouteActive(
    hostContext,
    dialogContext: dialogContext,
    canOpenDialog: canOpenDialog,
  )) {
    return;
  }
  final lockKey = _resolveRouteLockKey(anchorContext);
  if (!_activeFavoriteFolderDialogContexts.add(lockKey)) return;

  try {
    if (!folderService.isar.isOpen) {
      _showDbClosedSnackBar(hostContext);
      return;
    }
    final folders = await folderService.getFoldersByMap(gameMap.id);
    if (!hostContext.mounted ||
        !anchorContext.mounted ||
        !_isContextRouteActive(
          hostContext,
          dialogContext: dialogContext,
          canOpenDialog: canOpenDialog,
        )) {
      return;
    }
    if (!folderService.isar.isOpen) {
      _showDbClosedSnackBar(hostContext);
      return;
    }
    final targets = folders.where((f) => f.id != currentFolderId).toList();
    if (targets.isEmpty) {
      ScaffoldMessenger.of(hostContext).showSnackBar(const SnackBar(
          content: Text('暂无可移动的目标收藏夹'), duration: Duration(seconds: 1)));
      return;
    }

    int? selectedFolderId = targets.first.id;
    final closeGuard = _SheetDialogCloseGuard();
    final confirmed = await showDialog<bool>(
      context: anchorContext,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: const Text('移动到收藏夹'),
          content: SizedBox(
            width: 360,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.of(ctx).size.height * 0.5,
              ),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: targets
                      .map((f) => ListTile(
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
                            onTap: () =>
                                setDialogState(() => selectedFolderId = f.id),
                          ))
                      .toList(),
                ),
              ),
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => closeGuard.pop(ctx, false),
                child: const Text('取消')),
            ElevatedButton(
                onPressed: () => closeGuard.pop(ctx, true),
                child: const Text('确定')),
          ],
        ),
      ),
    );

    if (confirmed != true || selectedFolderId == null) return;
    if (!hostContext.mounted) return;
    if (!folderService.isar.isOpen) {
      _showDbClosedSnackBar(hostContext);
      return;
    }

    try {
      await folderService.moveFavorite(grenade.id, selectedFolderId!);
      if (!hostContext.mounted) return;
      if (!folderService.isar.isOpen) {
        _showDbClosedSnackBar(hostContext);
        return;
      }
      ScaffoldMessenger.of(hostContext).showSnackBar(const SnackBar(
          content: Text('已移动收藏夹'), duration: Duration(seconds: 1)));
    } catch (e) {
      if (!hostContext.mounted) return;
      ScaffoldMessenger.of(hostContext).showSnackBar(
          SnackBar(content: Text('移动失败：$e'), duration: Duration(seconds: 1)));
    }
  } finally {
    _activeFavoriteFolderDialogContexts.remove(lockKey);
  }
}

Future<void> showFavoriteFolderManager({
  required BuildContext hostContext,
  required GameMap gameMap,
  required FavoriteFolderService folderService,
  required ValueChanged<Grenade> onGrenadeTap,
}) async {
  if (!_isContextRouteActive(hostContext)) return;
  final lockKey = _resolveRouteLockKey(hostContext);
  if (!_activeFavoriteFolderManagerContexts.add(lockKey)) return;
  final closeGuard = _SheetDialogCloseGuard();
  try {
    await showModalBottomSheet(
      context: hostContext,
      isScrollControlled: true,
      backgroundColor: Theme.of(hostContext).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) => SizedBox(
        height: MediaQuery.of(ctx).size.height * 0.6,
        child: StreamBuilder<List<FolderWithGrenades>>(
          stream: folderService.watchMapFavorites(gameMap.id),
          builder: (ctx, snapshot) {
            final folders = snapshot.data ?? const <FolderWithGrenades>[];
            return Column(
              children: [
                ListTile(
                  leading:
                      const Icon(Icons.folder_open, color: Colors.orangeAccent),
                  title: const Text('收藏夹管理'),
                  subtitle: Text('共 ${folders.length} 个收藏夹'),
                  trailing: IconButton(
                    icon: const Icon(Icons.add),
                    tooltip: '新建收藏夹',
                    onPressed: () {
                      if (!closeGuard.canClose(ctx)) return;
                      showCreateFavoriteFolderDialog(
                        hostContext: hostContext,
                        gameMap: gameMap,
                        folderService: folderService,
                        dialogContext: ctx,
                        canOpenDialog: () => closeGuard.canClose(ctx),
                      );
                    },
                  ),
                ),
                const Divider(height: 1),
                Expanded(
                  child: folders.isEmpty
                      ? const Center(child: Text('暂无收藏夹'))
                      : ListView.separated(
                          itemCount: folders.length,
                          separatorBuilder: (_, __) => const Divider(height: 1),
                          itemBuilder: (_, index) {
                            final folderData = folders[index];
                            return ListTile(
                              dense: true,
                              leading: const Icon(Icons.folder,
                                  color: Colors.orangeAccent),
                              title: Text(
                                folderData.folder.name,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: Text(
                                '${folderData.grenades.length} 个道具',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: Theme.of(ctx).textTheme.bodySmall?.color,
                                ),
                              ),
                              onTap: () {
                                if (!closeGuard.pop(ctx)) return;
                                showFavoriteFolderItemsSheet(
                                  hostContext: hostContext,
                                  gameMap: gameMap,
                                  folderService: folderService,
                                  folderId: folderData.folder.id,
                                  onGrenadeTap: onGrenadeTap,
                                );
                              },
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  IconButton(
                                    icon:
                                        const Icon(Icons.edit_outlined, size: 18),
                                    onPressed: () {
                                      if (!closeGuard.canClose(ctx)) return;
                                      showRenameFavoriteFolderDialog(
                                        hostContext: hostContext,
                                        folderService: folderService,
                                        folder: folderData.folder,
                                        dialogContext: ctx,
                                        canOpenDialog: () =>
                                            closeGuard.canClose(ctx),
                                      );
                                    },
                                  ),
                                  IconButton(
                                    icon: const Icon(Icons.delete_outline,
                                        size: 18, color: Colors.redAccent),
                                    onPressed: () {
                                      if (!closeGuard.canClose(ctx)) return;
                                      showDeleteFavoriteFolderDialog(
                                        hostContext: hostContext,
                                        folderService: folderService,
                                        folderData: folderData,
                                        dialogContext: ctx,
                                        canOpenDialog: () =>
                                            closeGuard.canClose(ctx),
                                      );
                                    },
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
                ),
              ],
            );
          },
        ),
      ),
    );
  } finally {
    _activeFavoriteFolderManagerContexts.remove(lockKey);
  }
}

Future<void> showCreateFavoriteFolderDialog({
  required BuildContext hostContext,
  required GameMap gameMap,
  required FavoriteFolderService folderService,
  BuildContext? dialogContext,
  bool Function()? canOpenDialog,
}) async {
  final ctx = dialogContext ?? hostContext;
  if (!_isContextRouteActive(
    hostContext,
    dialogContext: dialogContext,
    canOpenDialog: canOpenDialog,
  )) {
    return;
  }
  final lockKey = _resolveRouteLockKey(ctx);
  if (!_activeFavoriteFolderDialogContexts.add(lockKey)) return;

  try {
    final created = await showDialog<bool>(
      context: ctx,
      builder: (_) => _CreateFavoriteFolderDialog(
        gameMap: gameMap,
        folderService: folderService,
      ),
    );

    if (created != true || !hostContext.mounted || !folderService.isar.isOpen) {
      return;
    }
    ScaffoldMessenger.of(hostContext).showSnackBar(
      const SnackBar(content: Text('收藏夹已创建'), duration: Duration(seconds: 1)),
    );
  } finally {
    _activeFavoriteFolderDialogContexts.remove(lockKey);
  }
}

class _CreateFavoriteFolderDialog extends StatefulWidget {
  final GameMap gameMap;
  final FavoriteFolderService folderService;

  const _CreateFavoriteFolderDialog({
    required this.gameMap,
    required this.folderService,
  });

  @override
  State<_CreateFavoriteFolderDialog> createState() =>
      _CreateFavoriteFolderDialogState();
}

class _CreateFavoriteFolderDialogState
    extends State<_CreateFavoriteFolderDialog> {
  final TextEditingController _controller = TextEditingController();
  final _SheetDialogCloseGuard _closeGuard = _SheetDialogCloseGuard();
  String? _errorText;
  bool _isSubmitting = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_isSubmitting || !_closeGuard.canClose(context)) return;
    final trimmed = _controller.text.trim();
    if (trimmed.isEmpty) {
      setState(() => _errorText = '收藏夹名称不能为空');
      return;
    }
    if (!widget.folderService.isar.isOpen) {
      setState(() => _errorText = '数据库已关闭，操作未执行');
      return;
    }
    setState(() => _isSubmitting = true);
    try {
      final created =
          await widget.folderService.createFolder(widget.gameMap.id, trimmed);
      if (!mounted) return;
      if (!widget.folderService.isar.isOpen ||
          created.id == Isar.autoIncrement) {
        setState(() {
          _errorText = '数据库已关闭，操作未执行';
          _isSubmitting = false;
        });
        return;
      }
      _closeGuard.pop(context, true);
    } catch (e) {
      if (!mounted) return;
      final message = e is StateError ? e.message : '创建失败：$e';
      setState(() {
        _errorText = message;
        _isSubmitting = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_isSubmitting,
      child: AlertDialog(
        scrollable: true,
        title: const Text('新建收藏夹'),
        content: TextField(
          controller: _controller,
          enabled: !_isSubmitting,
          autofocus: true,
          decoration: InputDecoration(
            hintText: '输入收藏夹名称',
            errorText: _errorText,
          ),
          onChanged: (_) {
            if (_errorText != null) {
              setState(() => _errorText = null);
            }
          },
          onSubmitted: _isSubmitting ? null : (_) => _submit(),
        ),
        actions: [
          TextButton(
            onPressed:
                _isSubmitting ? null : () => _closeGuard.pop(context, false),
            child: const Text('取消'),
          ),
          ElevatedButton(
            onPressed: _isSubmitting ? null : _submit,
            child: const Text('创建'),
          ),
        ],
      ),
    );
  }
}

Future<void> showRenameFavoriteFolderDialog({
  required BuildContext hostContext,
  required FavoriteFolderService folderService,
  required FavoriteFolder folder,
  BuildContext? dialogContext,
  bool Function()? canOpenDialog,
}) async {
  final ctx = dialogContext ?? hostContext;
  if (!_isContextRouteActive(
    hostContext,
    dialogContext: dialogContext,
    canOpenDialog: canOpenDialog,
  )) {
    return;
  }
  final lockKey = _resolveRouteLockKey(ctx);
  if (!_activeFavoriteFolderDialogContexts.add(lockKey)) return;

  try {
    final renamed = await showDialog<bool>(
      context: ctx,
      builder: (_) => _RenameFavoriteFolderDialog(
        folderService: folderService,
        folder: folder,
      ),
    );

    if (renamed != true ||
        !hostContext.mounted ||
        !folderService.isar.isOpen) {
      return;
    }
    ScaffoldMessenger.of(hostContext).showSnackBar(const SnackBar(
        content: Text('收藏夹已重命名'), duration: Duration(seconds: 1)));
  } finally {
    _activeFavoriteFolderDialogContexts.remove(lockKey);
  }
}

class _RenameFavoriteFolderDialog extends StatefulWidget {
  final FavoriteFolderService folderService;
  final FavoriteFolder folder;

  const _RenameFavoriteFolderDialog({
    required this.folderService,
    required this.folder,
  });

  @override
  State<_RenameFavoriteFolderDialog> createState() =>
      _RenameFavoriteFolderDialogState();
}

class _RenameFavoriteFolderDialogState
    extends State<_RenameFavoriteFolderDialog> {
  late final TextEditingController _controller;
  final _SheetDialogCloseGuard _closeGuard = _SheetDialogCloseGuard();
  String? _errorText;
  bool _isSubmitting = false;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.folder.name);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_isSubmitting || !_closeGuard.canClose(context)) return;
    final trimmed = _controller.text.trim();
    if (trimmed.isEmpty) {
      setState(() => _errorText = '收藏夹名称不能为空');
      return;
    }
    // 允许仅大小写变化通过校验，仅完全未改变时跳过写库
    if (trimmed == widget.folder.name.trim()) {
      _closeGuard.pop(context, false);
      return;
    }
    if (!widget.folderService.isar.isOpen) {
      setState(() => _errorText = '数据库已关闭，操作未执行');
      return;
    }
    setState(() => _isSubmitting = true);
    try {
      final folders =
          await widget.folderService.getFoldersByMap(widget.folder.mapId);
      if (!mounted) return;
      if (!widget.folderService.isar.isOpen) {
        setState(() {
          _errorText = '数据库已关闭，操作未执行';
          _isSubmitting = false;
        });
        return;
      }
      final targetKey = widget.folderService.normalizeFolderName(trimmed);
      final hasDuplicate = folders.any(
        (other) =>
            other.id != widget.folder.id &&
            widget.folderService.normalizeFolderName(other.name) == targetKey,
      );
      if (hasDuplicate) {
        setState(() {
          _errorText = '收藏夹名称已存在';
          _isSubmitting = false;
        });
        return;
      }
      if (!widget.folderService.isar.isOpen) {
        setState(() {
          _errorText = '数据库已关闭，操作未执行';
          _isSubmitting = false;
        });
        return;
      }
      await widget.folderService.renameFolder(widget.folder.id, trimmed);
      if (!mounted) return;
      if (!widget.folderService.isar.isOpen) {
        setState(() {
          _errorText = '数据库已关闭，操作未执行';
          _isSubmitting = false;
        });
        return;
      }
      _closeGuard.pop(context, true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorText = '重命名失败：$e';
        _isSubmitting = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_isSubmitting,
      child: AlertDialog(
        scrollable: true,
        title: const Text('重命名收藏夹'),
        content: TextField(
          controller: _controller,
          enabled: !_isSubmitting,
          autofocus: true,
          decoration: InputDecoration(
            hintText: '输入新名称',
            errorText: _errorText,
          ),
          onChanged: (_) {
            if (_errorText != null) {
              setState(() => _errorText = null);
            }
          },
          onSubmitted: _isSubmitting ? null : (_) => _submit(),
        ),
        actions: [
          TextButton(
            onPressed:
                _isSubmitting ? null : () => _closeGuard.pop(context, false),
            child: const Text('取消'),
          ),
          ElevatedButton(
            onPressed: _isSubmitting ? null : _submit,
            child: const Text('保存'),
          ),
        ],
      ),
    );
  }
}

Future<void> showDeleteFavoriteFolderDialog({
  required BuildContext hostContext,
  required FavoriteFolderService folderService,
  required FolderWithGrenades folderData,
  BuildContext? dialogContext,
  bool Function()? canOpenDialog,
}) async {
  final anchorContext = dialogContext ?? hostContext;
  if (!_isContextRouteActive(
    hostContext,
    dialogContext: dialogContext,
    canOpenDialog: canOpenDialog,
  )) {
    return;
  }
  final lockKey = _resolveRouteLockKey(anchorContext);
  if (!_activeFavoriteFolderDialogContexts.add(lockKey)) return;

  try {
    final folder = folderData.folder;
    final count = folderData.grenades.length;

    final FavoriteFolderDeleteStrategy? strategy;
    if (count == 0) {
      final closeGuard = _SheetDialogCloseGuard();
      final confirmed = await showDialog<bool>(
        context: anchorContext,
        builder: (ctx) => AlertDialog(
          scrollable: true,
          title: const Text('删除收藏夹'),
          content: Text('确认删除收藏夹「${folder.name}」吗？'),
          actions: [
            TextButton(
                onPressed: () => closeGuard.pop(ctx, false),
                child: const Text('取消')),
            ElevatedButton(
                onPressed: () => closeGuard.pop(ctx, true),
                child: const Text('删除')),
          ],
        ),
      );
      if (confirmed != true) return;
      strategy = FavoriteFolderDeleteStrategy.unfavorite;
    } else {
      final closeGuard = _SheetDialogCloseGuard();
      strategy = await showDialog<FavoriteFolderDeleteStrategy>(
        context: anchorContext,
        builder: (ctx) => AlertDialog(
          scrollable: true,
          title: const Text('删除非空收藏夹'),
          content: Text('收藏夹「${folder.name}」中有 $count 个道具。\n请选择删除后如何处理这些收藏道具：'),
          actions: [
            TextButton(
              onPressed: () => closeGuard.pop(ctx, null),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () =>
                  closeGuard.pop(ctx, FavoriteFolderDeleteStrategy.unfavorite),
              child: const Text('取消收藏'),
            ),
            if (!folderService.isDefaultFolder(folder))
              ElevatedButton(
                onPressed: () => closeGuard.pop(
                    ctx, FavoriteFolderDeleteStrategy.moveToDefault),
                child: const Text('迁移到默认夹'),
              ),
          ],
        ),
      );
      if (strategy == null) return;
    }

    if (!hostContext.mounted) return;
    if (!folderService.isar.isOpen) {
      _showDbClosedSnackBar(hostContext);
      return;
    }

    try {
      await folderService.deleteFolder(folder.id, strategy);
      if (!hostContext.mounted) return;
      if (!folderService.isar.isOpen) {
        _showDbClosedSnackBar(hostContext);
        return;
      }
      ScaffoldMessenger.of(hostContext).showSnackBar(const SnackBar(
          content: Text('收藏夹已删除'), duration: Duration(seconds: 1)));
    } catch (e) {
      if (!hostContext.mounted) return;
      ScaffoldMessenger.of(hostContext).showSnackBar(
          SnackBar(content: Text('删除失败：$e'), duration: Duration(seconds: 1)));
    }
  } finally {
    _activeFavoriteFolderDialogContexts.remove(lockKey);
  }
}

final Set<Object> _activeTagFilterSheetContexts = <Object>{};

Future<void> showTagFilterSheet({
  required BuildContext hostContext,
  required WidgetRef ref,
  required GameMap gameMap,
  required int layerId,
}) async {
  if (!_isContextRouteActive(hostContext)) return;
  // 按宿主路由身份加锁，避免异步查库期间重复弹窗或切换页面后穿透
  final Object contextKey = _resolveRouteLockKey(hostContext);
  if (!_activeTagFilterSheetContexts.add(contextKey)) return;
  Isar? activeIsar;
  try {
    final isar = ref.read(isarProvider);
    activeIsar = isar;
    if (!isar.isOpen) return;
    final tagService = TagService(isar);
    await tagService.initializeSystemTags(gameMap.id, gameMap.name);
    if (!isar.isOpen ||
        !hostContext.mounted ||
        !_isContextRouteActive(hostContext)) {
      return;
    }
    final allTags = await tagService.getAllTags(gameMap.id);
    if (!isar.isOpen ||
        !hostContext.mounted ||
        !_isContextRouteActive(hostContext)) {
      return;
    }
    final areaTagIds =
        (await isar.mapAreas.filter().mapIdEqualTo(gameMap.id).findAll())
            .map((a) => a.tagId)
            .toSet();
    final boundTagIdsOnMap = await loadBoundTagIdsOnMap(isar, gameMap.id);
    if (!isar.isOpen ||
        !hostContext.mounted ||
        !_isContextRouteActive(hostContext)) {
      return;
    }
    final tags = allTags
        .where((tag) =>
            tag.dimension != TagDimension.role &&
            (tag.dimension != TagDimension.area ||
                areaTagIds.contains(tag.id) ||
                boundTagIdsOnMap.contains(tag.id)))
        .toList();
    final validTagIds = tags.map((e) => e.id).toSet();
    final selectedBefore = ref.read(selectedTagIdsProvider);
    final selectedSanitized =
        selectedBefore.where((id) => validTagIds.contains(id)).toSet();
    if (selectedBefore.length != selectedSanitized.length) {
      ref.read(selectedTagIdsProvider.notifier).state = selectedSanitized;
    }
    Set<int> selectedIds = Set<int>.from(
      ref.read(selectedTagIdsProvider),
    );
    if (!isar.isOpen ||
        !hostContext.mounted ||
        !_isContextRouteActive(hostContext)) {
      return;
    }

    final closeGuard = _SheetDialogCloseGuard();
    await showModalBottomSheet(
      context: hostContext,
      backgroundColor: Theme.of(hostContext).colorScheme.surface,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setSheetState) {
        final grouped = <int, List<Tag>>{};
        for (final tag in tags) {
          grouped.putIfAbsent(tag.dimension, () => []).add(tag);
        }
        return Container(
          constraints:
              BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.6),
          child: LayoutBuilder(
            builder: (ctx, constraints) {
              final isCompact =
                  constraints.maxHeight < 220 || constraints.maxWidth < 320;
              final headerRow = Row(children: [
                const Icon(Icons.label, color: Colors.blueAccent),
                const SizedBox(width: 8),
                Flexible(
                  fit: FlexFit.tight,
                  child: Text(
                    '标签筛选',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: isCompact ? 16 : 18,
                      fontWeight: FontWeight.bold,
                      color: Theme.of(ctx).textTheme.titleLarge?.color,
                    ),
                  ),
                ),
                if (selectedIds.isNotEmpty)
                  TextButton(
                    style: isCompact
                        ? TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            padding: const EdgeInsets.symmetric(
                                horizontal: 8, vertical: 4),
                          )
                        : null,
                    onPressed: () {
                      if (!hostContext.mounted) {
                        closeGuard.pop(ctx);
                        return;
                      }
                      selectedIds = {};
                      ref.read(selectedTagIdsProvider.notifier).state =
                          selectedIds;
                      setSheetState(() {});
                    },
                    child: const Text('清除'),
                  ),
                IconButton(
                  icon: const Icon(Icons.map_outlined, color: Colors.grey),
                  tooltip: '管理区域',
                  visualDensity: isCompact ? VisualDensity.compact : null,
                  padding: isCompact
                      ? const EdgeInsets.all(4)
                      : const EdgeInsets.all(8),
                  constraints: isCompact
                      ? const BoxConstraints(minWidth: 32, minHeight: 32)
                      : null,
                  onPressed: () {
                    if (!hostContext.mounted) {
                      closeGuard.pop(ctx);
                      return;
                    }
                    if (!closeGuard.pop(ctx)) return;
                    Navigator.push(
                        hostContext,
                        MaterialPageRoute(
                            builder: (_) =>
                                AreaManagerScreen(gameMap: gameMap)));
                  },
                ),
                IconButton(
                  icon: const Icon(Icons.settings, color: Colors.grey),
                  tooltip: '管理标签',
                  visualDensity: isCompact ? VisualDensity.compact : null,
                  padding: isCompact
                      ? const EdgeInsets.all(4)
                      : const EdgeInsets.all(8),
                  constraints: isCompact
                      ? const BoxConstraints(minWidth: 32, minHeight: 32)
                      : null,
                  onPressed: () {
                    if (!hostContext.mounted) {
                      closeGuard.pop(ctx);
                      return;
                    }
                    if (!closeGuard.pop(ctx)) return;
                    Navigator.push(
                        hostContext,
                        MaterialPageRoute(
                            builder: (_) => TagManagerScreen(
                                mapId: gameMap.id, mapName: gameMap.name)));
                  },
                ),
              ]);

              final emptyContent = SingleChildScrollView(
                child: Center(
                  child: Padding(
                    padding: EdgeInsets.all(isCompact ? 12 : 32),
                    child: Text(
                      '暂无标签，点击右上角管理',
                      style: TextStyle(
                        color: Theme.of(ctx).textTheme.bodySmall?.color,
                      ),
                    ),
                  ),
                ),
              );

              final tagGroupsList = ListView(
                shrinkWrap: true,
                physics: isCompact
                    ? const NeverScrollableScrollPhysics()
                    : null,
                children: grouped.entries
                    .map((e) => _TagDimensionGroup(
                          dimension: e.key,
                          tags: e.value,
                          selectedIds: selectedIds,
                          onToggleTag: (tagId) {
                            if (!hostContext.mounted) {
                              closeGuard.pop(ctx);
                              return;
                            }
                            if (selectedIds.contains(tagId)) {
                              selectedIds.remove(tagId);
                            } else {
                              selectedIds.add(tagId);
                            }
                            ref.read(selectedTagIdsProvider.notifier).state =
                                Set<int>.from(selectedIds);
                          },
                          setSheetState: setSheetState,
                        ))
                    .toList(),
              );

              final bodyContent = tags.isEmpty ? emptyContent : tagGroupsList;
              final confirmBtn = SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  style: isCompact
                      ? ElevatedButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        )
                      : null,
                  onPressed: () => closeGuard.pop(ctx),
                  child: const Text('确定'),
                ),
              );

              if (isCompact) {
                return SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      headerRow,
                      if (selectedIds.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: Text(
                            '已选 ${selectedIds.length} 个标签',
                            style: TextStyle(
                              color: Theme.of(ctx).textTheme.bodySmall?.color,
                              fontSize: 12,
                            ),
                          ),
                        ),
                      const SizedBox(height: 4),
                      bodyContent,
                      const SizedBox(height: 8),
                      confirmBtn,
                    ],
                  ),
                );
              }

              return Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    headerRow,
                    if (selectedIds.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Text(
                          '已选 ${selectedIds.length} 个标签',
                          style: TextStyle(
                            color: Theme.of(ctx).textTheme.bodySmall?.color,
                            fontSize: 12,
                          ),
                        ),
                      ),
                    const SizedBox(height: 8),
                    Flexible(child: bodyContent),
                    const SizedBox(height: 12),
                    confirmBtn,
                  ],
                ),
              );
            },
          ),
        );
      }),
    );
  } on IsarError {
    if (activeIsar?.isOpen ?? false) rethrow;
  } finally {
    _activeTagFilterSheetContexts.remove(contextKey);
  }
}

class _TagDimensionGroup extends StatelessWidget {
  final int dimension;
  final List<Tag> tags;
  final Set<int> selectedIds;
  final void Function(int tagId) onToggleTag;
  final void Function(void Function()) setSheetState;

  const _TagDimensionGroup({
    required this.dimension,
    required this.tags,
    required this.selectedIds,
    required this.onToggleTag,
    required this.setSheetState,
  });

  @override
  Widget build(BuildContext context) {
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Text(TagDimension.getName(dimension),
              style: const TextStyle(
                  fontSize: 12,
                  color: Colors.grey,
                  fontWeight: FontWeight.w500))),
      Wrap(
          spacing: 8,
          runSpacing: 8,
          children: tags.map((tag) {
            final isSelected = selectedIds.contains(tag.id);
            final color = Color(tag.colorValue);
            return GestureDetector(
              onTap: () {
                onToggleTag(tag.id);
                setSheetState(() {});
              },
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                    color: isSelected ? color : color.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                        color:
                            isSelected ? color : color.withValues(alpha: 0.4))),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  if (isSelected)
                    const Padding(
                        padding: EdgeInsets.only(right: 4),
                        child:
                            Icon(Icons.check, size: 14, color: Colors.white)),
                  Flexible(
                    child: Text(
                      tag.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        color: isSelected ? Colors.white : color,
                      ),
                    ),
                  ),
                ]),
              ),
            );
          }).toList()),
      const SizedBox(height: 12),
    ]);
  }
}
