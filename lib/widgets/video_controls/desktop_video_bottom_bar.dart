// ignore_for_file: implementation_imports

import 'dart:math' as math;

import 'package:chewie/src/animated_play_pause.dart';
import 'package:chewie/src/chewie_player.dart';
import 'package:chewie/src/chewie_progress_colors.dart';
import 'package:chewie/src/helpers/utils.dart';
import 'package:chewie/src/material/material_progress_bar.dart';
import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';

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
          builder: (context, constraints) {
            final maxWidth = constraints.maxWidth;
            final maxHeight = constraints.maxHeight;
            final isNarrow = maxWidth.isFinite && maxWidth < _narrowBreakpoint;
            final isShort = maxHeight.isFinite && maxHeight < targetHeight;
            if (!isNarrow && !isShort) {
              return _buildStandardBar(context, isFullScreen, hasSubtitles);
            }
            return _buildCompactBar(
              context,
              maxWidth: maxWidth,
              maxHeight: maxHeight,
              targetHeight: targetHeight,
              isFullScreen: isFullScreen,
              hasSubtitles: hasSubtitles,
              isNarrow: isNarrow,
              isShort: isShort,
            );
          },
        ),
      ),
    );
  }

  Widget _buildStandardBar(
    BuildContext context,
    bool isFullScreen,
    bool hasSubtitles,
  ) {
    return Container(
      height: barHeight + (isFullScreen ? 20.0 : 0),
      padding: EdgeInsets.only(bottom: isFullScreen ? 10.0 : 15),
      child: SafeArea(
        bottom: isFullScreen,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          verticalDirection: VerticalDirection.up,
          children: [
            Flexible(
              child: Row(
                children: <Widget>[
                  _PlayPauseButton(
                    barHeight: barHeight,
                    isPlaying: latestValue.isPlaying,
                    onTap: onPlayPause,
                  ),
                  if (chewieController.allowMuting)
                    _MuteButton(
                      barHeight: barHeight,
                      hideStuff: hideStuff,
                      isMuted: latestValue.volume == 0,
                      onTap: onToggleMute,
                    ),
                  if (chewieController.isLive) ...[
                    const Expanded(child: Text('LIVE')),
                    const Spacer(),
                  ] else
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerLeft,
                          child: _PositionLabel(
                            position: latestValue.position,
                            duration: latestValue.duration,
                          ),
                        ),
                      ),
                    ),
                  if (hasSubtitles)
                    IconButton(
                      padding: EdgeInsets.zero,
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
                        onPressed: onOpenOptions,
                        icon: const Icon(Icons.settings, color: Colors.white),
                      ),
                    ),
                  if (chewieController.allowFullScreen)
                    _ExpandButton(
                      barHeight: barHeight,
                      hideStuff: hideStuff,
                      isFullScreen: isFullScreen,
                      onTap: onExpandCollapse,
                    ),
                ],
              ),
            ),
            if (!chewieController.isLive &&
                latestValue.duration > Duration.zero)
              Expanded(
                child: Container(
                  padding: EdgeInsets.only(
                    right: 20,
                    left: 20,
                    bottom: isFullScreen ? 5.0 : 0,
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
                                  playedColor:
                                      Theme.of(context).colorScheme.secondary,
                                  handleColor:
                                      Theme.of(context).colorScheme.secondary,
                                  bufferedColor: Theme.of(context)
                                      .colorScheme
                                      .surface
                                      .withValues(alpha: 0.5),
                                  backgroundColor: Theme.of(context)
                                      .disabledColor
                                      .withValues(alpha: 0.5),
                                ),
                            draggableProgressBar:
                                chewieController.draggableProgressBar,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildCompactBar(
    BuildContext context, {
    required double maxWidth,
    required double maxHeight,
    required double targetHeight,
    required bool isFullScreen,
    required bool hasSubtitles,
    required bool isNarrow,
    required bool isShort,
  }) {
    final effectiveHeight =
        maxHeight.isFinite ? math.min(targetHeight, maxHeight) : targetHeight;
    if ((maxWidth.isFinite && maxWidth <= 0) || effectiveHeight <= 0) {
      return SizedBox(
        width: maxWidth.isFinite ? math.max(0.0, maxWidth) : 0.0,
        height: effectiveHeight > 0 ? effectiveHeight : 0.0,
      );
    }

    final showProgress =
        !chewieController.isLive && latestValue.duration > Duration.zero;
    final horizontalPad = !maxWidth.isFinite || maxWidth >= 60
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

    final controlsRow = _buildCompactControlsRow(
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
        : Container(
            padding: EdgeInsets.only(
              right: horizontalPad,
              left: horizontalPad,
              bottom: isFullScreen && !isShort ? 5.0 : 0.0,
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
                            playedColor:
                                Theme.of(context).colorScheme.secondary,
                            handleColor:
                                Theme.of(context).colorScheme.secondary,
                            bufferedColor: Theme.of(context)
                                .colorScheme
                                .surface
                                .withValues(alpha: 0.5),
                            backgroundColor: Theme.of(context)
                                .disabledColor
                                .withValues(alpha: 0.5),
                          ),
                      draggableProgressBar:
                          chewieController.draggableProgressBar,
                    ),
                  ),
                ),
              ],
            ),
          );

    return ClipRect(
      child: Container(
        width: maxWidth.isFinite ? maxWidth : null,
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
      ),
    );
  }

  Widget _buildCompactControlsRow({
    required double rowHeight,
    required bool hasSubtitles,
    required bool isFullScreen,
    required bool scrollable,
    required bool compactHeight,
  }) {
    final iconSize =
        compactHeight ? math.min(24.0, math.max(10.0, rowHeight * 0.7)) : 24.0;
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
    final labelWidget = (!chewieController.isLive && !scrollable)
        ? Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: label,
              ),
            ),
          )
        : (compactHeight && rowHeight < 20
            ? FittedBox(fit: BoxFit.scaleDown, child: label)
            : (chewieController.isLive && !scrollable
                ? Expanded(child: label)
                : label));

    return Row(
      mainAxisSize: scrollable ? MainAxisSize.min : MainAxisSize.max,
      children: <Widget>[
        _PlayPauseButton(
          barHeight: rowHeight,
          isPlaying: latestValue.isPlaying,
          onTap: onPlayPause,
          compact: compactHeight,
          iconSize: iconSize,
        ),
        if (chewieController.allowMuting)
          _MuteButton(
            barHeight: rowHeight,
            hideStuff: hideStuff,
            isMuted: latestValue.volume == 0,
            onTap: onToggleMute,
            compact: compactHeight,
            iconSize: iconSize,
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
          _ExpandButton(
            barHeight: rowHeight,
            hideStuff: hideStuff,
            isFullScreen: isFullScreen,
            onTap: onExpandCollapse,
            compact: compactHeight,
            iconSize: iconSize,
          ),
      ],
    );
  }
}

class _PlayPauseButton extends StatelessWidget {
  final double barHeight;
  final bool isPlaying;
  final VoidCallback onTap;
  final bool compact;
  final double? iconSize;

  const _PlayPauseButton({
    required this.barHeight,
    required this.isPlaying,
    required this.onTap,
    this.compact = false,
    this.iconSize,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        height: barHeight,
        color: Colors.transparent,
        margin: compact
            ? const EdgeInsets.only(left: 4.0, right: 2.0)
            : const EdgeInsets.only(left: 8.0, right: 4.0),
        padding: compact
            ? const EdgeInsets.only(left: 6.0, right: 6.0)
            : const EdgeInsets.only(left: 12.0, right: 12.0),
        child: AnimatedPlayPause(
          playing: isPlaying,
          color: Colors.white,
          size: iconSize,
        ),
      ),
    );
  }
}

class _MuteButton extends StatelessWidget {
  final double barHeight;
  final bool hideStuff;
  final bool isMuted;
  final VoidCallback onTap;
  final bool compact;
  final double? iconSize;

  const _MuteButton({
    required this.barHeight,
    required this.hideStuff,
    required this.isMuted,
    required this.onTap,
    this.compact = false,
    this.iconSize,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: AnimatedOpacity(
        opacity: hideStuff ? 0.0 : 1.0,
        duration: const Duration(milliseconds: 300),
        child: ClipRect(
          child: Container(
            height: barHeight,
            padding: EdgeInsets.only(right: compact ? 8.0 : 15.0),
            child: Icon(
              isMuted ? Icons.volume_off : Icons.volume_up,
              color: Colors.white,
              size: iconSize,
            ),
          ),
        ),
      ),
    );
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

class _ExpandButton extends StatelessWidget {
  final double barHeight;
  final bool hideStuff;
  final bool isFullScreen;
  final VoidCallback onTap;
  final bool compact;
  final double? iconSize;

  const _ExpandButton({
    required this.barHeight,
    required this.hideStuff,
    required this.isFullScreen,
    required this.onTap,
    this.compact = false,
    this.iconSize,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: AnimatedOpacity(
        opacity: hideStuff ? 0.0 : 1.0,
        duration: const Duration(milliseconds: 300),
        child: Container(
          height: barHeight + (isFullScreen && !compact ? 15.0 : 0),
          margin: EdgeInsets.only(right: compact ? 6.0 : 12.0),
          padding: EdgeInsets.symmetric(horizontal: compact ? 4.0 : 8.0),
          child: Center(
            child: Icon(
              isFullScreen ? Icons.fullscreen_exit : Icons.fullscreen,
              color: Colors.white,
              size: iconSize,
            ),
          ),
        ),
      ),
    );
  }
}
