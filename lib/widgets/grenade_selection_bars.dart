import 'package:flutter/material.dart';

import '../models.dart';
import 'grenade_type_icon.dart';
import 'responsive_scale_box.dart';

// 通用道具全选控制栏，供导出、导入预览与局域网选择页复用
class GrenadeSelectAllBar extends StatelessWidget {
  final bool? value;
  final bool tristate;
  final String label;
  final VoidCallback onToggle;
  final bool enabled;
  final Widget? trailing;
  final bool fullWidth;

  const GrenadeSelectAllBar({
    super.key,
    required this.value,
    required this.tristate,
    required this.label,
    required this.onToggle,
    this.enabled = true,
    this.trailing,
    this.fullWidth = false,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: fullWidth ? double.infinity : null,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: Row(
        children: [
          Checkbox(
            value: value,
            tristate: tristate,
            onChanged: enabled ? (_) => onToggle() : null,
            activeColor: Colors.orange,
          ),
          Expanded(
            child: Text(
              label,
              style: const TextStyle(fontWeight: FontWeight.bold),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (trailing != null) ...[
            const SizedBox(width: 8),
            Flexible(child: trailing!),
          ],
        ],
      ),
    );
  }
}

// 通用道具类型筛选条，供导出、导入预览与局域网选择页复用
class GrenadeTypeFilterBar extends StatelessWidget {
  final int? selectedType;
  final ValueChanged<int?> onTypeChanged;
  final bool enabled;
  final EdgeInsetsGeometry padding;
  final bool fullWidth;

  const GrenadeTypeFilterBar({
    super.key,
    required this.selectedType,
    required this.onTypeChanged,
    this.enabled = true,
    this.padding = const EdgeInsets.symmetric(vertical: 8, horizontal: 16),
    this.fullWidth = false,
  });

  static const _types = [
    (null, '全部'),
    (GrenadeType.smoke, '烟雾'),
    (GrenadeType.flash, '闪光'),
    (GrenadeType.molotov, '燃烧'),
    (GrenadeType.he, '手雷'),
    (GrenadeType.wallbang, '穿点'),
  ];

  @override
  Widget build(BuildContext context) {
    return Container(
      width: fullWidth ? double.infinity : null,
      padding: padding,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: _types.map((t) {
            final isSelected = selectedType == t.$1;
            return Padding(
              padding: const EdgeInsets.only(right: 8),
              child: FilterChip(
                label: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    GrenadeFilterIcon(
                      type: t.$1,
                      size: 16,
                      color: isSelected ? Colors.white : Colors.grey,
                    ),
                    const SizedBox(width: 4),
                    Text(t.$2),
                  ],
                ),
                selected: isSelected,
                onSelected: enabled ? (_) => onTypeChanged(t.$1) : null,
                selectedColor: Colors.orange,
                checkmarkColor: Colors.white,
              ),
            );
          }).toList(),
        ),
      ),
    );
  }
}

// 底部操作栏响应式容器，在矮屏或高倍字号下限高并可滚动
class ResponsiveBottomActionBar extends StatelessWidget {
  final Widget child;
  final double maxHeightFraction;
  final EdgeInsetsGeometry padding;

  const ResponsiveBottomActionBar({
    super.key,
    required this.child,
    this.maxHeightFraction = 0.30,
    this.padding = const EdgeInsets.all(16),
  });

  @override
  Widget build(BuildContext context) {
    final viewportHeight = MediaQuery.sizeOf(context).height;
    final constrainHeight =
        context.effectiveTextScale > 1.2 || viewportHeight < 460;
    return Container(
      padding: constrainHeight ? EdgeInsets.zero : padding,
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.1),
            blurRadius: 4,
            offset: const Offset(0, -2),
          ),
        ],
      ),
      child: constrainHeight
          ? ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: viewportHeight * maxHeightFraction,
              ),
              child: SingleChildScrollView(
                padding: padding,
                child: child,
              ),
            )
          : child,
    );
  }
}

// AppBar 高倍字号自适应全选/取消全选按钮
class GrenadeSelectAllAppBarAction extends StatelessWidget {
  final bool allSelected;
  final VoidCallback? onPressed;
  final double textIconSize;

  const GrenadeSelectAllAppBarAction({
    super.key,
    required this.allSelected,
    required this.onPressed,
    this.textIconSize = 20,
  });

  @override
  Widget build(BuildContext context) {
    final icon = allSelected ? Icons.deselect : Icons.select_all;
    final label = allSelected ? '取消全选' : '全选';
    if (context.effectiveTextScale > 1.2) {
      return IconButton(
        onPressed: onPressed,
        icon: Icon(icon),
        tooltip: label,
        visualDensity: VisualDensity.compact,
        style: IconButton.styleFrom(
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          minimumSize: const Size(40, 40),
        ),
      );
    }
    return TextButton.icon(
      onPressed: onPressed,
      icon: Icon(icon, size: textIconSize),
      label: Text(label),
    );
  }
}
