import 'package:flutter/material.dart';

import '../theme/app_design_system.dart';
import 'import_screen.dart';
import 'lan_sync_screen.dart';
import 'share_screen.dart';

/// 数据传输中心页面
class DataTransferHubScreen extends StatefulWidget {
  const DataTransferHubScreen({super.key});

  static const List<_TransferItem> _items = [
    _TransferItem(
      title: '导入道具包',
      description: '从文件、链接或云端仓库添加道具数据',
      icon: Icons.download_rounded,
      color: Color(0xFF2877C7),
      destination: ImportScreen(),
    ),
    _TransferItem(
      title: '导出与分享',
      description: '选择地图或道具，生成可分享的数据包',
      icon: Icons.ios_share_rounded,
      color: Color(0xFFC65D00),
      destination: ShareScreen(),
    ),
    _TransferItem(
      title: '局域网同步',
      description: '在同一网络的电脑与手机之间直接同步',
      icon: Icons.sync_rounded,
      color: Color(0xFF258A49),
      destination: LanSyncScreen(),
    ),
  ];

  @override
  State<DataTransferHubScreen> createState() => _DataTransferHubScreenState();
}

class _DataTransferHubScreenState extends State<DataTransferHubScreen> {
  bool _isNavigating = false;

  Future<void> _openDestination(Widget destination) async {
    if (_isNavigating || !(ModalRoute.of(context)?.isCurrent ?? true)) return;
    _isNavigating = true;
    try {
      await Navigator.of(context).push(
        MaterialPageRoute(builder: (_) => destination),
      );
    } finally {
      _isNavigating = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.transparent,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        title: const Text('数据传输'),
      ),
      body: LayoutBuilder(
        builder: (context, constraints) {
          final columns = constraints.maxWidth >= 1100
              ? 3
              : (constraints.maxWidth >= 720 ? 2 : 1);
          final textScale = MediaQuery.textScalerOf(context).scale(1.0);
          final mainAxisExtent = textScale <= 1.0 ? 180.0 : 180.0 * textScale;
          return GridView.builder(
            padding: AppBreakpoints.isMobile(context)
                ? AppBreakpoints.withMobileBottomBarClearance(
                    context,
                    const EdgeInsets.all(24),
                  )
                : const EdgeInsets.all(24),
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: columns,
              mainAxisExtent: mainAxisExtent,
              crossAxisSpacing: 16,
              mainAxisSpacing: 16,
            ),
            itemCount: DataTransferHubScreen._items.length,
            itemBuilder: (context, index) {
              final item = DataTransferHubScreen._items[index];
              return _TransferTile(
                item: item,
                onTap: () => _openDestination(item.destination),
              );
            },
          );
        },
      ),
    );
  }
}

class _TransferItem {
  final String title;
  final String description;
  final IconData icon;
  final Color color;
  final Widget destination;

  const _TransferItem({
    required this.title,
    required this.description,
    required this.icon,
    required this.color,
    required this.destination,
  });
}

class _TransferTile extends StatefulWidget {
  final _TransferItem item;
  final VoidCallback onTap;

  const _TransferTile({
    required this.item,
    required this.onTap,
  });

  @override
  State<_TransferTile> createState() => _TransferTileState();
}

class _TransferTileState extends State<_TransferTile> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: AnimatedScale(
        scale: _hovered ? 1.012 : 1,
        duration: AppMotion.quick,
        curve: AppMotion.enter,
        child: Card(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: widget.onTap,
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      color: widget.item.color.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Icon(widget.item.icon, color: widget.item.color),
                  ),
                  const SizedBox(height: 12),
                  Expanded(
                    child: LayoutBuilder(
                      builder: (context, textBox) => Align(
                        alignment: Alignment.bottomLeft,
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.bottomLeft,
                          child: ConstrainedBox(
                            constraints: BoxConstraints(
                              maxWidth: textBox.hasBoundedWidth
                                  ? textBox.maxWidth
                                  : double.infinity,
                            ),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  widget.item.title,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(context)
                                      .textTheme
                                      .titleMedium
                                      ?.copyWith(fontWeight: FontWeight.w700),
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  widget.item.description,
                                  maxLines: 3,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(context)
                                      .textTheme
                                      .bodySmall
                                      ?.copyWith(
                                          color: context.appTheme.mutedText),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
