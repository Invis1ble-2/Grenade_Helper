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
import '../../utils/dialog_route_guards.dart';
import '../../utils/isar_lifecycle_guards.dart';
import '../../widgets/grenade_type_icon.dart';
import '../../widgets/responsive_scale_box.dart';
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
        final textScale = context.effectiveTextScale;
        final maxSafeHeight =
            math.max(42.0, MediaQuery.sizeOf(context).height * 0.25);
        final barHeight = context.scaledSize(42.0, 18.0, max: maxSafeHeight);
        final emptyVerticalPadding = textScale <= 1.0 ? 6.0 : 4.0;
        final listVerticalPadding = textScale <= 1.0 ? 6.0 : 4.0;
        final chipVerticalPadding = textScale <= 1.0 ? 4.0 : 3.0;
        return MapCapsuleSurface(
          radius: 14,
          useBlur: isMobile,
          height: barHeight,
          padding: const EdgeInsets.symmetric(horizontal: 6),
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
        );
      },
    );
  }
}

final _favoriteFolderManagerLock = RouteContextLock();
final _favoriteFolderItemsSheetLock = RouteContextLock();
final _favoriteFolderDialogLock = RouteContextLock();
final _tagFilterSheetLock = RouteContextLock();

bool _isContextRouteActive(
  BuildContext hostContext, {
  BuildContext? dialogContext,
  bool Function()? canOpenDialog,
}) =>
    hostContext.mounted &&
    (dialogContext != null
        ? (dialogContext.isCurrentRoute &&
            (canOpenDialog == null || canOpenDialog()))
        : hostContext.isCurrentRoute);

void _showShortSnackBar(BuildContext context, String message) {
  if (!context.mounted) return;
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(content: Text(message), duration: const Duration(seconds: 1)),
  );
}

bool _ensureFolderDbOpen(
  BuildContext hostContext,
  FavoriteFolderService folderService,
) {
  if (folderService.isar.isOpen) return true;
  _showShortSnackBar(hostContext, '数据库已关闭，操作未执行');
  return false;
}

class _FavoritesSheetListScaffold extends StatelessWidget {
  final Widget headerTile;
  final int itemCount;
  final String emptyText;
  final NullableIndexedWidgetBuilder itemBuilder;

  const _FavoritesSheetListScaffold({
    required this.headerTile,
    required this.itemCount,
    required this.emptyText,
    required this.itemBuilder,
  });

  @override
  Widget build(BuildContext context) {
    return CustomScrollView(
      slivers: [
        SliverToBoxAdapter(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              headerTile,
              const Divider(height: 1),
            ],
          ),
        ),
        if (itemCount == 0)
          SliverFillRemaining(
            hasScrollBody: false,
            child: Center(child: Text(emptyText)),
          )
        else
          SliverList.separated(
            itemCount: itemCount,
            separatorBuilder: (_, __) => const Divider(height: 1),
            itemBuilder: itemBuilder,
          ),
      ],
    );
  }
}

String _resolveGrenadeLayerNameSafely(Grenade grenade, Isar isar) =>
    loadGrenadeLayerAndMapSync(grenade, isar).layer?.name ?? '未知楼层';

Future<void> _showFavoritesModalSheet({
  required BuildContext hostContext,
  required RouteContextLock lock,
  required GameMap gameMap,
  required FavoriteFolderService folderService,
  required Widget Function(
    BuildContext ctx,
    DialogCloseGuard closeGuard,
    List<FolderWithGrenades> folders,
  ) contentBuilder,
}) =>
    lock.run(hostContext, () async {
      final closeGuard = DialogCloseGuard();
      final favoritesStream = folderService.watchMapFavorites(gameMap.id);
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
            stream: favoritesStream,
            builder: (ctx, snapshot) => contentBuilder(
              ctx,
              closeGuard,
              snapshot.data ?? const <FolderWithGrenades>[],
            ),
          ),
        ),
      );
    });

Future<void> showFavoriteFolderItemsSheet({
  required BuildContext hostContext,
  required GameMap gameMap,
  required FavoriteFolderService folderService,
  required int folderId,
  required ValueChanged<Grenade> onGrenadeTap,
}) =>
    _showFavoritesModalSheet(
      hostContext: hostContext,
      lock: _favoriteFolderItemsSheetLock,
      gameMap: gameMap,
      folderService: folderService,
      contentBuilder: (ctx, closeGuard, folders) {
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
        return _FavoritesSheetListScaffold(
          headerTile: ListTile(
            leading: const Icon(Icons.folder, color: Colors.orangeAccent),
            title: Text(folderData.folder.name),
            subtitle: Text('${grenades.length} 个收藏道具'),
          ),
          itemCount: grenades.length,
          emptyText: '该收藏夹暂无道具',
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
                  color: Theme.of(ctx).textTheme.bodySmall?.color,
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
                      canOpenDialog: () => closeGuard.canClose(ctx),
                    );
                  } else if (value == 'unfavorite') {
                    if (!_ensureFolderDbOpen(hostContext, folderService)) {
                      return;
                    }
                    await folderService.setFavorite(g.id, favorite: false);
                    if (!hostContext.mounted ||
                        !_ensureFolderDbOpen(hostContext, folderService)) {
                      return;
                    }
                    _showShortSnackBar(hostContext, '已取消收藏');
                  }
                },
                itemBuilder: (_) => const [
                  PopupMenuItem<String>(
                    value: 'move',
                    child: Text('移动到其他收藏夹'),
                  ),
                  PopupMenuItem<String>(
                    value: 'unfavorite',
                    child: Text('取消收藏'),
                  ),
                ],
              ),
              onTap: () {
                if (!closeGuard.pop(ctx)) return;
                onGrenadeTap(g);
              },
            );
          },
        );
      },
    );

Future<void> showMoveFavoriteDialog({
  required BuildContext hostContext,
  required GameMap gameMap,
  required FavoriteFolderService folderService,
  required Grenade grenade,
  required int currentFolderId,
  BuildContext? dialogContext,
  bool Function()? canOpenDialog,
}) {
  final anchorContext = dialogContext ?? hostContext;
  return _favoriteFolderDialogLock.run(
    anchorContext,
    () async {
      if (!_ensureFolderDbOpen(hostContext, folderService)) return;
      final folders = await folderService.getFoldersByMap(gameMap.id);
      if (!anchorContext.mounted ||
          !_isContextRouteActive(
            hostContext,
            dialogContext: dialogContext,
            canOpenDialog: canOpenDialog,
          )) {
        return;
      }
      if (!_ensureFolderDbOpen(hostContext, folderService)) return;
      final targets = folders.where((f) => f.id != currentFolderId).toList();
      if (targets.isEmpty) {
        _showShortSnackBar(hostContext, '暂无可移动的目标收藏夹');
        return;
      }

      int? selectedFolderId = targets.first.id;
      final closeGuard = DialogCloseGuard();
      final confirmed = await showDialog<bool>(
        context: anchorContext,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialogState) => AlertDialog(
            scrollable: true,
            title: const Text('移动到收藏夹'),
            content: SizedBox(
              width: 360,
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
      if (!hostContext.mounted ||
          !_ensureFolderDbOpen(hostContext, folderService)) {
        return;
      }

      try {
        await folderService.moveFavorite(grenade.id, selectedFolderId!);
        if (!hostContext.mounted ||
            !_ensureFolderDbOpen(hostContext, folderService)) {
          return;
        }
        _showShortSnackBar(hostContext, '已移动收藏夹');
      } catch (e) {
        _showShortSnackBar(hostContext, '移动失败：$e');
      }
    },
    extraCanOpen: () =>
        hostContext.mounted && (canOpenDialog == null || canOpenDialog()),
  );
}

Future<void> showFavoriteFolderManager({
  required BuildContext hostContext,
  required GameMap gameMap,
  required FavoriteFolderService folderService,
  required ValueChanged<Grenade> onGrenadeTap,
}) =>
    _showFavoritesModalSheet(
      hostContext: hostContext,
      lock: _favoriteFolderManagerLock,
      gameMap: gameMap,
      folderService: folderService,
      contentBuilder: (ctx, closeGuard, folders) => _FavoritesSheetListScaffold(
        headerTile: ListTile(
          leading: const Icon(Icons.folder_open, color: Colors.orangeAccent),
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
        itemCount: folders.length,
        emptyText: '暂无收藏夹',
        itemBuilder: (_, index) {
          final folderData = folders[index];
          return ListTile(
            dense: true,
            leading: const Icon(Icons.folder, color: Colors.orangeAccent),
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
                  icon: const Icon(Icons.edit_outlined, size: 18),
                  onPressed: () {
                    if (!closeGuard.canClose(ctx)) return;
                    showRenameFavoriteFolderDialog(
                      hostContext: hostContext,
                      folderService: folderService,
                      folder: folderData.folder,
                      dialogContext: ctx,
                      canOpenDialog: () => closeGuard.canClose(ctx),
                    );
                  },
                ),
                IconButton(
                  icon: const Icon(
                    Icons.delete_outline,
                    size: 18,
                    color: Colors.redAccent,
                  ),
                  onPressed: () {
                    if (!closeGuard.canClose(ctx)) return;
                    showDeleteFavoriteFolderDialog(
                      hostContext: hostContext,
                      folderService: folderService,
                      folderData: folderData,
                      dialogContext: ctx,
                      canOpenDialog: () => closeGuard.canClose(ctx),
                    );
                  },
                ),
              ],
            ),
          );
        },
      ),
    );

Future<void> _showFavoriteFolderNameDialog({
  required BuildContext hostContext,
  required FavoriteFolderService folderService,
  required String title,
  required String hintText,
  required String submitLabel,
  required String successMessage,
  String initialName = '',
  bool skipWhenUnchanged = false,
  required Future<String?> Function(String trimmed) onPersist,
  required String Function(Object e) formatError,
  BuildContext? dialogContext,
  bool Function()? canOpenDialog,
}) {
  final ctx = dialogContext ?? hostContext;
  return _favoriteFolderDialogLock.run(
    ctx,
    () async {
      final done = await showDialog<bool>(
        context: ctx,
        builder: (_) => _FavoriteFolderNameDialog(
          folderService: folderService,
          title: title,
          hintText: hintText,
          submitLabel: submitLabel,
          initialName: initialName,
          skipWhenUnchanged: skipWhenUnchanged,
          onPersist: onPersist,
          formatError: formatError,
        ),
      );
      if (done != true || !hostContext.mounted || !folderService.isar.isOpen) {
        return;
      }
      _showShortSnackBar(hostContext, successMessage);
    },
    extraCanOpen: () =>
        hostContext.mounted && (canOpenDialog == null || canOpenDialog()),
  );
}

Future<void> showCreateFavoriteFolderDialog({
  required BuildContext hostContext,
  required GameMap gameMap,
  required FavoriteFolderService folderService,
  BuildContext? dialogContext,
  bool Function()? canOpenDialog,
}) =>
    _showFavoriteFolderNameDialog(
      hostContext: hostContext,
      folderService: folderService,
      title: '新建收藏夹',
      hintText: '输入收藏夹名称',
      submitLabel: '创建',
      successMessage: '收藏夹已创建',
      dialogContext: dialogContext,
      canOpenDialog: canOpenDialog,
      onPersist: (trimmed) async {
        final created = await folderService.createFolder(gameMap.id, trimmed);
        if (!folderService.isar.isOpen || created.id == Isar.autoIncrement) {
          return '数据库已关闭，操作未执行';
        }
        return null;
      },
      formatError: (e) => e is StateError ? e.message : '创建失败：$e',
    );

Future<void> showRenameFavoriteFolderDialog({
  required BuildContext hostContext,
  required FavoriteFolderService folderService,
  required FavoriteFolder folder,
  BuildContext? dialogContext,
  bool Function()? canOpenDialog,
}) =>
    _showFavoriteFolderNameDialog(
      hostContext: hostContext,
      folderService: folderService,
      title: '重命名收藏夹',
      hintText: '输入新名称',
      submitLabel: '保存',
      successMessage: '收藏夹已重命名',
      initialName: folder.name,
      skipWhenUnchanged: true,
      dialogContext: dialogContext,
      canOpenDialog: canOpenDialog,
      onPersist: (trimmed) async {
        final folders = await folderService.getFoldersByMap(folder.mapId);
        if (!folderService.isar.isOpen) return '数据库已关闭，操作未执行';
        final targetKey = folderService.normalizeFolderName(trimmed);
        final hasDuplicate = folders.any(
          (other) =>
              other.id != folder.id &&
              folderService.normalizeFolderName(other.name) == targetKey,
        );
        if (hasDuplicate) return '收藏夹名称已存在';
        if (!folderService.isar.isOpen) return '数据库已关闭，操作未执行';
        await folderService.renameFolder(folder.id, trimmed);
        if (!folderService.isar.isOpen) return '数据库已关闭，操作未执行';
        return null;
      },
      formatError: (e) => '重命名失败：$e',
    );

class _FavoriteFolderNameDialog extends StatefulWidget {
  final FavoriteFolderService folderService;
  final String title;
  final String hintText;
  final String submitLabel;
  final String initialName;
  final bool skipWhenUnchanged;
  final Future<String?> Function(String trimmed) onPersist;
  final String Function(Object e) formatError;

  const _FavoriteFolderNameDialog({
    required this.folderService,
    required this.title,
    required this.hintText,
    required this.submitLabel,
    required this.initialName,
    required this.skipWhenUnchanged,
    required this.onPersist,
    required this.formatError,
  });

  @override
  State<_FavoriteFolderNameDialog> createState() =>
      _FavoriteFolderNameDialogState();
}

class _FavoriteFolderNameDialogState extends State<_FavoriteFolderNameDialog> {
  late final TextEditingController _controller;
  final _closeGuard = DialogCloseGuard();
  String? _errorText;
  bool _isSubmitting = false;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialName);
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
    if (widget.skipWhenUnchanged && trimmed == widget.initialName.trim()) {
      _closeGuard.pop(context, false);
      return;
    }
    if (!widget.folderService.isar.isOpen) {
      setState(() => _errorText = '数据库已关闭，操作未执行');
      return;
    }
    setState(() => _isSubmitting = true);
    try {
      final validationError = await widget.onPersist(trimmed);
      if (!mounted) return;
      if (validationError != null) {
        setState(() {
          _errorText = validationError;
          _isSubmitting = false;
        });
        return;
      }
      if (!_closeGuard.dismissSelf(context, true) && mounted) {
        setState(() => _isSubmitting = false);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorText = widget.formatError(e);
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
        title: Text(widget.title),
        content: TextField(
          controller: _controller,
          enabled: !_isSubmitting,
          autofocus: true,
          decoration: InputDecoration(
            hintText: widget.hintText,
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
            child: Text(widget.submitLabel),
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
}) {
  final anchorContext = dialogContext ?? hostContext;
  return _favoriteFolderDialogLock.run(
    anchorContext,
    () async {
      final folder = folderData.folder;
      final count = folderData.grenades.length;
      final closeGuard = DialogCloseGuard();
      final strategy = await showDialog<FavoriteFolderDeleteStrategy>(
        context: anchorContext,
        builder: (ctx) => AlertDialog(
          scrollable: true,
          title: Text(count == 0 ? '删除收藏夹' : '删除非空收藏夹'),
          content: Text(
            count == 0
                ? '确认删除收藏夹「${folder.name}」吗？'
                : '收藏夹「${folder.name}」中有 $count 个道具。\n请选择删除后如何处理这些收藏道具：',
          ),
          actions: count == 0
              ? [
                  TextButton(
                    onPressed: () => closeGuard.pop(ctx, null),
                    child: const Text('取消'),
                  ),
                  ElevatedButton(
                    onPressed: () => closeGuard.pop(
                      ctx,
                      FavoriteFolderDeleteStrategy.unfavorite,
                    ),
                    child: const Text('删除'),
                  ),
                ]
              : [
                  TextButton(
                    onPressed: () => closeGuard.pop(ctx, null),
                    child: const Text('取消'),
                  ),
                  TextButton(
                    onPressed: () => closeGuard.pop(
                      ctx,
                      FavoriteFolderDeleteStrategy.unfavorite,
                    ),
                    child: const Text('取消收藏'),
                  ),
                  if (!folderService.isDefaultFolder(folder))
                    ElevatedButton(
                      onPressed: () => closeGuard.pop(
                        ctx,
                        FavoriteFolderDeleteStrategy.moveToDefault,
                      ),
                      child: const Text('迁移到默认夹'),
                    ),
                ],
        ),
      );
      if (strategy == null) return;

      if (!hostContext.mounted ||
          !_ensureFolderDbOpen(hostContext, folderService)) {
        return;
      }

      try {
        await folderService.deleteFolder(folder.id, strategy);
        if (!hostContext.mounted ||
            !_ensureFolderDbOpen(hostContext, folderService)) {
          return;
        }
        _showShortSnackBar(hostContext, '收藏夹已删除');
      } catch (e) {
        _showShortSnackBar(hostContext, '删除失败：$e');
      }
    },
    extraCanOpen: () =>
        hostContext.mounted && (canOpenDialog == null || canOpenDialog()),
  );
}

Future<void> showTagFilterSheet({
  required BuildContext hostContext,
  required WidgetRef ref,
  required GameMap gameMap,
  required int layerId,
}) =>
    _tagFilterSheetLock.run(hostContext, () async {
      Isar? activeIsar;
      try {
        final isar = ref.read(isarProvider);
        activeIsar = isar;
        bool isStillActive() =>
            isar.isOpen && _isContextRouteActive(hostContext);
        if (!isar.isOpen) return;
        final tagService = TagService(isar);
        await tagService.initializeSystemTags(gameMap.id, gameMap.name);
        if (!isStillActive()) return;
        final allTags = await tagService.getAllTags(gameMap.id);
        if (!isStillActive()) return;
        final areaTagIds =
            (await isar.mapAreas.filter().mapIdEqualTo(gameMap.id).findAll())
                .map((a) => a.tagId)
                .toSet();
        final boundTagIdsOnMap = await loadBoundTagIdsOnMap(isar, gameMap.id);
        if (!isStillActive()) return;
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
        if (!hostContext.mounted || !isStillActive()) return;

        final closeGuard = DialogCloseGuard();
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
              constraints: BoxConstraints(
                  maxHeight: MediaQuery.of(ctx).size.height * 0.6),
              child: LayoutBuilder(
                builder: (ctx, constraints) {
                  final isCompact =
                      constraints.maxHeight < ctx.scaledSize(220.0, 80.0) ||
                          constraints.maxWidth < 320;
                  Widget buildManageButton({
                    required IconData icon,
                    required String tooltip,
                    required WidgetBuilder pageBuilder,
                  }) =>
                      IconButton(
                        icon: Icon(icon, color: Colors.grey),
                        tooltip: tooltip,
                        visualDensity: isCompact ? VisualDensity.compact : null,
                        padding: EdgeInsets.all(isCompact ? 4 : 8),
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
                            MaterialPageRoute(builder: pageBuilder),
                          );
                        },
                      );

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
                    buildManageButton(
                      icon: Icons.map_outlined,
                      tooltip: '管理区域',
                      pageBuilder: (_) => AreaManagerScreen(gameMap: gameMap),
                    ),
                    buildManageButton(
                      icon: Icons.settings,
                      tooltip: '管理标签',
                      pageBuilder: (_) => TagManagerScreen(
                          mapId: gameMap.id, mapName: gameMap.name),
                    ),
                  ]);

                  final emptyBody = Center(
                    child: Padding(
                      padding: EdgeInsets.all(isCompact ? 12 : 32),
                      child: Text(
                        '暂无标签，点击右上角管理',
                        style: TextStyle(
                          color: Theme.of(ctx).textTheme.bodySmall?.color,
                        ),
                      ),
                    ),
                  );
                  final emptyContent = isCompact
                      ? emptyBody
                      : SingleChildScrollView(child: emptyBody);

                  final tagGroupsList = ListView(
                    shrinkWrap: true,
                    physics:
                        isCompact ? const NeverScrollableScrollPhysics() : null,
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
                                ref
                                    .read(selectedTagIdsProvider.notifier)
                                    .state = Set<int>.from(selectedIds);
                              },
                              setSheetState: setSheetState,
                            ))
                        .toList(),
                  );

                  final bodyContent =
                      tags.isEmpty ? emptyContent : tagGroupsList;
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

                  final sheetColumn = Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      headerRow,
                      if (selectedIds.isNotEmpty)
                        Padding(
                          padding: EdgeInsets.only(bottom: isCompact ? 4 : 8),
                          child: Text(
                            '已选 ${selectedIds.length} 个标签',
                            style: TextStyle(
                              color: Theme.of(ctx).textTheme.bodySmall?.color,
                              fontSize: 12,
                            ),
                          ),
                        ),
                      SizedBox(height: isCompact ? 4 : 8),
                      if (isCompact)
                        bodyContent
                      else
                        Flexible(child: bodyContent),
                      SizedBox(height: isCompact ? 8 : 12),
                      confirmBtn,
                    ],
                  );
                  if (isCompact) {
                    return SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
                      child: sheetColumn,
                    );
                  }
                  return Padding(
                    padding: const EdgeInsets.all(16),
                    child: sheetColumn,
                  );
                },
              ),
            );
          }),
        );
      } on IsarError catch (e) {
        if (!isClosedIsarError(e, activeIsar)) rethrow;
      }
    });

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
