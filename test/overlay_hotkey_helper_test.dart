import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grenade_helper/screens/overlay/overlay_hotkey_helper.dart';
import 'package:grenade_helper/services/overlay_state_service.dart';
import 'package:grenade_helper/services/settings_service.dart';

void main() {
  group('OverlayHotkeyHelper 修饰键、方向停止与备用热键边界', () {
    test('matchesOverlayHotkey 校验 hasMeta 状态', () {
      final withMeta = HotkeyConfig(
        key: LogicalKeyboardKey.keyK,
        modifiers: {LogicalKeyboardKey.control, LogicalKeyboardKey.meta},
      );
      final withoutMeta = HotkeyConfig(
        key: LogicalKeyboardKey.keyK,
        modifiers: {LogicalKeyboardKey.control},
      );

      expect(
        matchesOverlayHotkey(
          LogicalKeyboardKey.keyK,
          false,
          true,
          false,
          withMeta,
          hasMeta: false,
        ),
        isFalse,
      );
      expect(
        matchesOverlayHotkey(
          LogicalKeyboardKey.keyK,
          false,
          true,
          false,
          withMeta,
          hasMeta: true,
        ),
        isTrue,
      );
      expect(
        matchesOverlayHotkey(
          LogicalKeyboardKey.keyK,
          false,
          true,
          false,
          withoutMeta,
          hasMeta: true,
        ),
        isFalse,
      );
    });

    test('resolveOverlayNavigationDirection 绑定组合键时拦截单键与多余 Meta 按压', () {
      final hotkeys = <HotkeyAction, HotkeyConfig>{
        HotkeyAction.navigateUp: HotkeyConfig(
          key: LogicalKeyboardKey.keyW,
          modifiers: {LogicalKeyboardKey.control},
        ),
      };

      // 单按 W（无 Ctrl）不触发
      expect(
        resolveOverlayNavigationDirection(
          hotkeys,
          LogicalKeyboardKey.keyW,
          hasAlt: false,
          hasCtrl: false,
          hasShift: false,
          hasMeta: false,
        ),
        isNull,
      );

      // 多余按压 Meta 不触发
      expect(
        resolveOverlayNavigationDirection(
          hotkeys,
          LogicalKeyboardKey.keyW,
          hasAlt: false,
          hasCtrl: true,
          hasShift: false,
          hasMeta: true,
        ),
        isNull,
      );

      // 精确 Ctrl + W 触发向上导航
      expect(
        resolveOverlayNavigationDirection(
          hotkeys,
          LogicalKeyboardKey.keyW,
          hasAlt: false,
          hasCtrl: true,
          hasShift: false,
          hasMeta: false,
        ),
        NavigationDirection.up,
      );
    });

    test('resolveOverlayStopNavigationDirections 主键或修饰键抬起时停止对应已激活方向', () {
      final hotkeys = <HotkeyAction, HotkeyConfig>{
        HotkeyAction.navigateUp: HotkeyConfig(
          key: LogicalKeyboardKey.keyW,
          modifiers: {LogicalKeyboardKey.control},
        ),
        HotkeyAction.navigateDown: HotkeyConfig(
          key: LogicalKeyboardKey.keyS,
          modifiers: {LogicalKeyboardKey.alt},
        ),
        HotkeyAction.navigateRight: HotkeyConfig(
          key: LogicalKeyboardKey.keyD,
          modifiers: {LogicalKeyboardKey.meta},
        ),
      };

      // 主键抬起停止对应方向
      expect(
        resolveOverlayStopNavigationDirections(
          hotkeys,
          LogicalKeyboardKey.keyW,
          activeDirections: {NavigationDirection.up, NavigationDirection.down},
        ),
        equals([NavigationDirection.up]),
      );

      // 修饰键 Ctrl 抬起仅停止依赖 Ctrl 的已激活方向 up，保留 alt 的 down，不误触发未激活的 right
      expect(
        resolveOverlayStopNavigationDirections(
          hotkeys,
          LogicalKeyboardKey.controlLeft,
          activeDirections: {NavigationDirection.up, NavigationDirection.down},
          hasAlt: true,
          hasCtrl: false,
          hasShift: false,
          hasMeta: false,
        ),
        equals([NavigationDirection.up]),
      );

      // Meta 修饰键抬起停止依赖 Meta 的已激活方向 right
      expect(
        resolveOverlayStopNavigationDirections(
          hotkeys,
          LogicalKeyboardKey.metaLeft,
          activeDirections: {NavigationDirection.right},
          hasAlt: false,
          hasCtrl: false,
          hasShift: false,
          hasMeta: false,
        ),
        equals([NavigationDirection.right]),
      );

      // 未激活该方向时修饰键抬起不返回停止项
      expect(
        resolveOverlayStopNavigationDirections(
          hotkeys,
          LogicalKeyboardKey.controlLeft,
          activeDirections: {NavigationDirection.down},
          hasAlt: true,
          hasCtrl: false,
          hasShift: false,
          hasMeta: false,
        ),
        isEmpty,
      );
    });

    testWidgets(
        'resolveOverlayKeyDownAction 改绑播放/全屏热键后原 Alt+P/Alt+Enter 失效，未配置时保持兼容',
        (tester) async {
      final capturedEvents = <KeyDownEvent>[];
      final focusNode = FocusNode();
      addTearDown(focusNode.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: KeyboardListener(
            focusNode: focusNode,
            autofocus: true,
            onKeyEvent: (event) {
              if (event is KeyDownEvent) {
                capturedEvents.add(event);
              }
            },
            child: const SizedBox.shrink(),
          ),
        ),
      );
      await tester.pump();

      Future<HotkeyAction?> dispatchCombo(
        Map<HotkeyAction, HotkeyConfig> hotkeys,
        LogicalKeyboardKey key, {
        bool alt = false,
      }) async {
        capturedEvents.clear();
        if (alt) {
          await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
        }
        await tester.sendKeyDownEvent(key);
        final keyEvent = capturedEvents.last;
        final result = resolveOverlayKeyDownAction(keyEvent, hotkeys);
        await tester.sendKeyUpEvent(key);
        if (alt) {
          await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
        }
        return result;
      }

      // 未显式配置时保留 Alt+P 与 Alt+Enter 备用兼容
      const emptyHotkeys = <HotkeyAction, HotkeyConfig>{};
      expect(
        await dispatchCombo(emptyHotkeys, LogicalKeyboardKey.keyP, alt: true),
        HotkeyAction.togglePlayPause,
      );
      expect(
        await dispatchCombo(emptyHotkeys, LogicalKeyboardKey.enter, alt: true),
        HotkeyAction.toggleMediaFullscreenPreview,
      );

      // 显式改绑后，原 Alt+P 与 Alt+Enter 失效，仅新热键生效
      const reboundHotkeys = <HotkeyAction, HotkeyConfig>{
        HotkeyAction.togglePlayPause: HotkeyConfig(key: LogicalKeyboardKey.f8),
        HotkeyAction.toggleMediaFullscreenPreview:
            HotkeyConfig(key: LogicalKeyboardKey.f11),
      };
      expect(
        await dispatchCombo(reboundHotkeys, LogicalKeyboardKey.keyP, alt: true),
        isNull,
      );
      expect(
        await dispatchCombo(reboundHotkeys, LogicalKeyboardKey.enter,
            alt: true),
        isNull,
      );
      expect(
        await dispatchCombo(reboundHotkeys, LogicalKeyboardKey.f8),
        HotkeyAction.togglePlayPause,
      );
      expect(
        await dispatchCombo(reboundHotkeys, LogicalKeyboardKey.f11),
        HotkeyAction.toggleMediaFullscreenPreview,
      );
    });
  });
}
