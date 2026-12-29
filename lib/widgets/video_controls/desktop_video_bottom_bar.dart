// ignore_for_file: implementation_imports

import 'dart:math' as math;

import 'package:chewie/src/animated_play_pause.dart';
import 'package:chewie/src/chewie_player.dart';
import 'package:chewie/src/chewie_progress_colors.dart';
import 'package:chewie/src/helpers/utils.dart';
import 'package:chewie/src/material/material_progress_bar.dart';
import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';

import '../responsive_scale_box.dart';

/// 桌面视频播放器底部控制栏。
class DesktopVideoBottomBar extends StatelessWidget {
  final double barHeight;
  final bool hideStuff;
  final ChewieController chewieController;
  final VideoPlayerController controller;
  final VideoPlayerValue latestValue;
  final bool subtitleOn;
  final VoidCallback onPlayPause;
  final VoidCallback onToggleMute;
  final VoidCallback onToggleSubtitle;
  final VoidCallback onOpenOptions;
  final VoidCallback onExpandCollapse;
  final VoidCallback onDragStart;
  final VoidCallback onDragUpdate;
  final VoidCallback onDragEnd;
  final VoidCallback? onDragCancel;

  const DesktopVideoBottomBar({
    super.key,
    required this.barHeight,
    required this.hideStuff,
    required this.chewieController,
    required this.controller,
    required this.latestValue,
    required this.subtitleOn,
    required this.onPlayPause,
    required this.onToggleMute,
    required this.onToggleSubtitle,
    required this.onOpenOptions,
    required this.onExpandCollapse,
    required this.onDragStart,
    required this.onDragUpdate,
    required this.onDragEnd,
    this.onDragCancel,
  });

  static const double _narrowBreakpoint = 340.0;

  @override
  Widget build(BuildContext context) {
    final isFullScreen = chewieController.isFullScreen;
    final hasSubtitles = chewieController.showControls &&
        chewieController.subtitle != null &&
        chewieController.subtitle!.isNotEmpty;
    final targetHeight = barHeight + (isFullScreen ? 20.0 : 0);

    return AnimatedOpacity(
      opacity: hideStuff ? 0.0 : 1.0,
      duration: const Duration(milliseconds: 300),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {},
        child: LayoutBuilder(
          builder: (context, constraints) => _buildBarLayout(
            context,
            maxWidth: constraints.maxWidth,
            maxHeight: constraints.maxHeight,
            targetHeight: targetHeight,
            isFullScreen: isFullScreen,
            hasSubtitles: hasSubtitles,
          ),
        ),
      ),
    );
  }

  Widget _buildProgressBar(
    BuildContext context, {
    required double horizontalPad,
    required double bottomPad,
  }) {
    return Container(
      padding: EdgeInsets.only(
        right: horizontalPad,
        left: horizontalPad,
        bottom: bottomPad,
      ),
      child: Row(
        children: [
          Expanded(
            child: Listener(
              onPointerCancel: (_) => onDragCancel?.call(),
              child: MaterialVideoProgressBar(
                controller,
                onDragStart: onDragStart,
                onDragUpdate: onDragUpdate,
                onDragEnd: onDragEnd,
                colors: chewieController.materialProgressColors ??
                    ChewieProgressColors(
                      playedColor: Theme.of(context).colorScheme.secondary,
                      handleColor: Theme.of(context).colorScheme.secondary,
                      bufferedColor: Theme.of(context)
                          .colorScheme
                          .surface
                          .withValues(alpha: 0.5),
                      backgroundColor: Theme.of(context)
                          .disabledColor
                          .withValues(alpha: 0.5),
                    ),
                draggableProgressBar: chewieController.draggableProgressBar,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBarLayout(
    BuildContext context, {
    required double maxWidth,
    required double maxHeight,
    required double targetHeight,
    required bool isFullScreen,
    required bool hasSubtitles,
  }) {
    final isNarrow = maxWidth.isFinite && maxWidth < _narrowBreakpoint;
    final isShort = maxHeight.isFinite && maxHeight < targetHeight;
    final isCompact = isNarrow || isShort;
    final effectiveHeight = isCompact && maxHeight.isFinite
        ? math.min(targetHeight, maxHeight)
        : targetHeight;
    if (isCompact &&
        ((maxWidth.isFinite && maxWidth <= 0) || effectiveHeight <= 0)) {
      return SizedBox(
        width: maxWidth.isFinite ? math.max(0.0, maxWidth) : 0.0,
        height: effectiveHeight > 0 ? effectiveHeight : 0.0,
      );
    }

    final showProgress =
        !chewieController.isLive && latestValue.duration > Duration.zero;
    final horizontalPad = !isCompact || !maxWidth.isFinite || maxWidth >= 60
        ? 20.0
        : (maxWidth < 16 ? 0.0 : 4.0);
    // 极矮时优先保证控制行和进度条各自高度不触发 RenderFlex 溢出
    final bottomPadding = isShort ? 0.0 : (isFullScreen ? 10.0 : 15.0);
    final contentHeight = math.max(0.0, effectiveHeight - bottomPadding);
    final progressHeight = !showProgress
        ? 0.0
        : (isShort
            ? (contentHeight >= 32.0
                ? math.min(16.0, contentHeight * 0.35)
                : contentHeight * 0.3)
            : 0.0);
    final rowHeight =
        isShort ? math.max(0.0, contentHeight - progressHeight) : barHeight;

    final controlsRow = _buildControlsRow(
      rowHeight: rowHeight,
      hasSubtitles: hasSubtitles,
      isFullScreen: isFullScreen,
      scrollable: isNarrow,
      compactHeight: isShort,
    );
    final rowWidget = isNarrow
        ? SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: controlsRow,
          )
        : controlsRow;
    final progressBar = !showProgress
        ? null
        : _buildProgressBar(
            context,
            horizontalPad: horizontalPad,
            bottomPad: isFullScreen && !isShort ? 5.0 : 0.0,
          );

    final container = Container(
      width: isCompact && maxWidth.isFinite ? maxWidth : null,
      height: effectiveHeight,
      padding: EdgeInsets.only(bottom: bottomPadding),
      child: SafeArea(
        bottom: isFullScreen && !isShort,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          verticalDirection: VerticalDirection.up,
          children: [
            if (isShort)
              SizedBox(height: rowHeight, child: rowWidget)
            else
              Flexible(child: rowWidget),
            if (progressBar != null)
              if (isShort)
                SizedBox(height: progressHeight, child: progressBar)
              else
                Expanded(child: progressBar),
          ],
        ),
      ),
    );
    return isCompact ? ClipRect(child: container) : container;
  }

  Widget _buildControlsRow({
    required double rowHeight,
    required bool hasSubtitles,
    required bool isFullScreen,
    required bool scrollable,
    required bool compactHeight,
  }) {
    final double? iconSize =
        compactHeight ? math.min(24.0, math.max(10.0, rowHeight * 0.7)) : null;
    final iconBtnSize =
        compactHeight ? math.min(48.0, math.max(16.0, rowHeight)) : 48.0;
    final iconConstraints = compactHeight
        ? BoxConstraints(
            minWidth: iconBtnSize,
            minHeight: rowHeight,
            maxHeight: rowHeight,
          )
        : null;
    final label = chewieController.isLive
        ? const Text('LIVE')
        : _PositionLabel(
            position: latestValue.position,
            duration: latestValue.duration,
            fontSize: compactHeight && rowHeight < 24 ? 10.0 : 14.0,
          );
    final labelWidget = scrollable
        ? FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: label,
          )
        : Expanded(child: ScaleDownBox(child: label));

    return Row(
      mainAxisSize: scrollable ? MainAxisSize.min : MainAxisSize.max,
      children: <Widget>[
        _BarActionButton(
          onTap: onPlayPause,
          height: rowHeight,
          color: Colors.transparent,
          margin: compactHeight
              ? const EdgeInsets.only(left: 4.0, right: 2.0)
              : const EdgeInsets.only(left: 8.0, right: 4.0),
          padding: compactHeight
              ? const EdgeInsets.symmetric(horizontal: 6.0)
              : const EdgeInsets.symmetric(horizontal: 12.0),
          child: AnimatedPlayPause(
            playing: latestValue.isPlaying,
            color: Colors.white,
            size: iconSize,
          ),
        ),
        if (chewieController.allowMuting)
          _BarActionButton(
            onTap: onToggleMute,
            height: rowHeight,
            fadeWhenHidden: hideStuff,
            clipRect: true,
            padding: EdgeInsets.only(right: compactHeight ? 8.0 : 15.0),
            child: Icon(
              latestValue.volume == 0 ? Icons.volume_off : Icons.volume_up,
              color: Colors.white,
              size: iconSize,
            ),
          ),
        labelWidget,
        if (!scrollable && chewieController.isLive) const Spacer(),
        if (hasSubtitles)
          IconButton(
            padding: EdgeInsets.zero,
            constraints: iconConstraints,
            iconSize: iconSize,
            icon: Icon(
              Icons.subtitles,
              color: subtitleOn ? Colors.white : Colors.grey[700],
            ),
            onPressed: onToggleSubtitle,
          ),
        if (chewieController.showOptions)
          AnimatedOpacity(
            opacity: hideStuff ? 0.0 : 1.0,
            duration: const Duration(milliseconds: 250),
            child: IconButton(
              padding: EdgeInsets.zero,
              constraints: iconConstraints,
              iconSize: iconSize,
              onPressed: onOpenOptions,
              icon: const Icon(Icons.settings, color: Colors.white),
            ),
          ),
        if (chewieController.allowFullScreen)
          _BarActionButton(
            onTap: onExpandCollapse,
            height: rowHeight + (isFullScreen && !compactHeight ? 15.0 : 0),
            fadeWhenHidden: hideStuff,
            margin: EdgeInsets.only(right: compactHeight ? 6.0 : 12.0),
            padding:
                EdgeInsets.symmetric(horizontal: compactHeight ? 4.0 : 8.0),
            child: Center(
              child: Icon(
                isFullScreen ? Icons.fullscreen_exit : Icons.fullscreen,
                color: Colors.white,
                size: iconSize,
              ),
            ),
          ),
      ],
    );
  }
}

class _BarActionButton extends StatelessWidget {
  final VoidCallback onTap;
  final double height;
  final Color? color;
  final EdgeInsetsGeometry? margin;
  final EdgeInsetsGeometry? padding;
  final bool? fadeWhenHidden;
  final bool clipRect;
  final Widget child;

  const _BarActionButton({
    required this.onTap,
    required this.height,
    required this.child,
    this.color,
    this.margin,
    this.padding,
    this.fadeWhenHidden,
    this.clipRect = false,
  });

  @override
  Widget build(BuildContext context) {
    Widget content = Container(
      height: height,
      color: color,
      margin: margin,
      padding: padding,
      child: child,
    );
    if (clipRect) {
      content = ClipRect(child: content);
    }
    if (fadeWhenHidden != null) {
      content = AnimatedOpacity(
        opacity: fadeWhenHidden! ? 0.0 : 1.0,
        duration: const Duration(milliseconds: 300),
        child: content,
      );
    }
    return GestureDetector(onTap: onTap, child: content);
  }
}

class _PositionLabel extends StatelessWidget {
  final Duration position;
  final Duration duration;
  final double fontSize;

  const _PositionLabel({
    required this.position,
    required this.duration,
    this.fontSize = 14.0,
  });

  @override
  Widget build(BuildContext context) {
    return Text(
      '${formatDuration(position)} / ${formatDuration(duration)}',
      style: TextStyle(fontSize: fontSize, color: Colors.white),
    );
  }
}
