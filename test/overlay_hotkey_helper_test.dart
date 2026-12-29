import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grenade_helper/main.dart' show globalHotkeyService;
import 'package:grenade_helper/screens/overlay/overlay_hotkey_helper.dart';
import 'package:grenade_helper/screens/settings/hotkey_editor_dialog.dart';
import 'package:grenade_helper/services/hotkey_service.dart';
import 'package:grenade_helper/services/overlay_state_service.dart';
import 'package:grenade_helper/services/settings/hotkey_models.dart'
    show normalizeHotkeyPrimaryKey;
import 'package:grenade_helper/services/settings_service.dart';
import 'package:grenade_helper/services/window_service.dart';
import 'package:grenade_helper/services/windows_navigation_polling_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

  group('WindowsHotkeyPollingService 键位映射与 HotkeyService 录键暂停回归', () {
    test('numpadEnter 映射为 0x0D 且全部 Shift 移位字符键支持并下发正确虚拟键码', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      const navChannel = MethodChannel('grenade_helper/windows_navigation');
      Map<dynamic, dynamic>? lastBindings;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(navChannel, (call) async {
        if (call.method == 'setHotkeyBindings') {
          lastBindings = call.arguments as Map<dynamic, dynamic>;
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(navChannel, null);
      });

      final shiftedExpectations = <(LogicalKeyboardKey, int)>[
        (LogicalKeyboardKey.numpadEnter, 0x0D),
        (LogicalKeyboardKey.exclamation, 0x31),
        (LogicalKeyboardKey.at, 0x32),
        (LogicalKeyboardKey.numberSign, 0x33),
        (LogicalKeyboardKey.dollar, 0x34),
        (LogicalKeyboardKey.percent, 0x35),
        (LogicalKeyboardKey.caret, 0x36),
        (LogicalKeyboardKey.ampersand, 0x37),
        (LogicalKeyboardKey.asterisk, 0x38),
        (LogicalKeyboardKey.parenthesisLeft, 0x39),
        (LogicalKeyboardKey.parenthesisRight, 0x30),
        (LogicalKeyboardKey.tilde, 0xC0),
        (LogicalKeyboardKey.underscore, 0xBD),
        (LogicalKeyboardKey.add, 0xBB),
        (LogicalKeyboardKey.braceLeft, 0xDB),
        (LogicalKeyboardKey.braceRight, 0xDD),
        (LogicalKeyboardKey.bar, 0xDC),
        (LogicalKeyboardKey.colon, 0xBA),
        (LogicalKeyboardKey.less, 0xBC),
        (LogicalKeyboardKey.greater, 0xBE),
        (LogicalKeyboardKey.question, 0xBF),
      ];
      for (final (key, _) in shiftedExpectations) {
        expect(
          WindowsHotkeyPollingService.isSupportedLogicalKey(key),
          isTrue,
          reason: 'key=${key.debugName}',
        );
      }

      if (!Platform.isWindows) return;
      final tmpDir = await Directory.systemTemp.createTemp('gh_win_nav_vk_');
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => tmpDir.path);
      addTearDown(() async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      });

      final settings = SettingsService();
      await settings.init();
      await settings.saveHotkey(
        HotkeyAction.toggleOverlay,
        const HotkeyConfig(key: LogicalKeyboardKey.numpadEnter),
      );
      await settings.saveHotkey(
        HotkeyAction.hideOverlay,
        HotkeyConfig(
          key: LogicalKeyboardKey.question,
          modifiers: {LogicalKeyboardKey.shift},
        ),
      );

      final polling = WindowsHotkeyPollingService(
        settings,
        onKeyDown: (_) {},
      );
      addTearDown(polling.dispose);
      await polling.init();

      expect(lastBindings, isNotNull);
      expect(
          lastBindings![HotkeyAction.toggleOverlay.name]['virtualKey'], 0x0D);
      expect(lastBindings![HotkeyAction.hideOverlay.name]['virtualKey'], 0xBF);
      expect(
        lastBindings![HotkeyAction.hideOverlay.name]['requiresShift'],
        isTrue,
      );
    });

    test('HotkeyService.setRecordingPaused 暂停/恢复热键响应并序列化启停状态', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      final tmpDir = await Directory.systemTemp.createTemp('gh_hk_pause_');
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      const navChannel = MethodChannel('grenade_helper/windows_navigation');
      final overlayToggleHistory = <bool>[];
      var setBindingsCount = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => tmpDir.path);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(navChannel, (call) async {
        if (call.method == 'setOverlayHotkeysEnabled') {
          overlayToggleHistory.add(call.arguments as bool);
        } else if (call.method == 'setHotkeyBindings') {
          setBindingsCount++;
        }
        return null;
      });
      addTearDown(() async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(navChannel, null);
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      });

      final settings = SettingsService();
      await settings.init();
      final hotkeyService = HotkeyService(settings);
      addTearDown(hotkeyService.dispose);

      var nextHits = 0;
      hotkeyService.registerHandler(HotkeyAction.nextGrenade, () => nextHits++);
      await hotkeyService.init();

      // 并发交替启停，序列化最终收口为 true
      await Future.wait([
        hotkeyService.registerOverlayHotkeys(),
        hotkeyService.unregisterOverlayHotkeys(),
        hotkeyService.registerOverlayHotkeys(),
      ]);
      expect(overlayToggleHistory.last, isTrue);

      Future<void> emitNativeNextGrenade() async {
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        final data = const StandardMethodCodec().encodeMethodCall(
          MethodCall('onHotkeyEvent', {
            'action': HotkeyAction.nextGrenade.name,
            'pressed': true,
          }),
        );
        await messenger.handlePlatformMessage(
          navChannel.name,
          data,
          (_) {},
        );
      }

      await emitNativeNextGrenade();
      expect(nextHits, 1);

      // 录制暂停期间关闭底层热键并屏蔽事件分发
      hotkeyService.setRecordingPaused(true);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(overlayToggleHistory.last, isFalse);
      await emitNativeNextGrenade();
      expect(nextHits, 1);

      // 恢复录制后重新加载绑定并恢复悬浮窗热键启用状态与分发
      final bindingsBeforeResume = setBindingsCount;
      hotkeyService.setRecordingPaused(false);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(setBindingsCount, greaterThan(bindingsBeforeResume));
      expect(overlayToggleHistory.last, isTrue);
      await emitNativeNextGrenade();
      expect(nextHits, 2);
    });

    testWidgets('连续快速打开两个 HotkeyEditorDialog 退场重叠期不误解除 HotkeyService 录制暂停',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      final tmpDir = await tester.runAsync(
        () => Directory.systemTemp.createTemp('gh_hk_overlap_'),
      );
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      const navChannel = MethodChannel('grenade_helper/windows_navigation');
      final overlayToggleHistory = <bool>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => tmpDir!.path);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(navChannel, (call) async {
        if (call.method == 'setOverlayHotkeysEnabled') {
          overlayToggleHistory.add(call.arguments as bool);
        }
        return null;
      });
      final previousHotkeyService = globalHotkeyService;
      final settings = SettingsService();
      await tester.runAsync(() => settings.init());
      final hotkeyService = HotkeyService(settings);
      globalHotkeyService = hotkeyService;
      addTearDown(() async {
        globalHotkeyService = previousHotkeyService;
        await hotkeyService.dispose();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(navChannel, null);
        if (tmpDir != null && await tmpDir.exists()) {
          await tester.runAsync(() => tmpDir.delete(recursive: true));
        }
      });

      var nextHits = 0;
      hotkeyService.registerHandler(HotkeyAction.nextGrenade, () => nextHits++);
      await hotkeyService.init();
      await hotkeyService.registerOverlayHotkeys();
      await tester.pump();
      expect(overlayToggleHistory.last, isTrue);

      Future<void> emitNativeNextGrenade() async {
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        final data = const StandardMethodCodec().encodeMethodCall(
          MethodCall('onHotkeyEvent', {
            'action': HotkeyAction.nextGrenade.name,
            'pressed': true,
          }),
        );
        await messenger.handlePlatformMessage(navChannel.name, data, (_) {});
      }

      var showFirst = true;
      var showSecond = false;
      late StateSetter rebuildHost;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (_, setState) {
                rebuildHost = setState;
                return Stack(
                  children: [
                    if (showFirst)
                      HotkeyEditorDialog(
                        key: const ValueKey('dlg_1'),
                        action: HotkeyAction.nextGrenade,
                        label: '下一个',
                        currentConfig: const HotkeyConfig(
                          key: LogicalKeyboardKey.pageDown,
                        ),
                        onSave: (_) async => null,
                      ),
                    if (showSecond)
                      HotkeyEditorDialog(
                        key: const ValueKey('dlg_2'),
                        action: HotkeyAction.prevGrenade,
                        label: '上一个',
                        currentConfig: const HotkeyConfig(
                          key: LogicalKeyboardKey.pageUp,
                        ),
                        onSave: (_) async => null,
                      ),
                  ],
                );
              },
            ),
          ),
        ),
      );
      await tester.pump();
      expect(hotkeyService.isRecordingPaused, isTrue);

      // 模拟第二个编辑弹窗在第一个退场前挂载，随后第一个 dispose 释放自身令牌
      rebuildHost(() => showSecond = true);
      await tester.pump();
      rebuildHost(() => showFirst = false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));

      expect(hotkeyService.isRecordingPaused, isTrue);
      expect(overlayToggleHistory.last, isFalse);
      await emitNativeNextGrenade();
      expect(nextHits, 0);

      // 与 setRecordingPaused 混用时互不破坏对方持有的暂停作用域
      hotkeyService.setRecordingPaused(true);
      hotkeyService.setRecordingPaused(false);
      await tester.pump(const Duration(milliseconds: 20));
      expect(hotkeyService.isRecordingPaused, isTrue);

      // 第二个编辑弹窗彻底退场后，暂停状态解除并恢复底层热键
      rebuildHost(() => showSecond = false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(hotkeyService.isRecordingPaused, isFalse);
      expect(overlayToggleHistory.last, isTrue);
      await emitNativeNextGrenade();
      expect(nextHits, 1);

      // 验证重复 release 与手动令牌配对保护幂等安全
      final extraToken = hotkeyService.acquireRecordingPause();
      expect(hotkeyService.isRecordingPaused, isTrue);
      hotkeyService.releaseRecordingPause(extraToken);
      hotkeyService.releaseRecordingPause(extraToken);
      await tester.pump(const Duration(milliseconds: 20));
      expect(hotkeyService.isRecordingPaused, isFalse);
    });

    testWidgets(
        'normalizeHotkeyPrimaryKey 与 HotkeyConfig.conflictsWith 拦截等效虚拟键冲突且录键保存基准键',
        (tester) async {
      expect(
        normalizeHotkeyPrimaryKey(LogicalKeyboardKey.numpadEnter),
        LogicalKeyboardKey.enter,
      );
      expect(
        normalizeHotkeyPrimaryKey(LogicalKeyboardKey.exclamation),
        LogicalKeyboardKey.digit1,
      );
      expect(
        normalizeHotkeyPrimaryKey(LogicalKeyboardKey.quote),
        LogicalKeyboardKey.quoteSingle,
      );
      expect(
        normalizeHotkeyPrimaryKey(LogicalKeyboardKey.question),
        LogicalKeyboardKey.slash,
      );

      // enter 与 numpadEnter 同修饰符判定冲突
      expect(
        HotkeyConfig(
          key: LogicalKeyboardKey.enter,
          modifiers: {LogicalKeyboardKey.altLeft},
        ).conflictsWith(
          HotkeyConfig(
            key: LogicalKeyboardKey.numpadEnter,
            modifiers: {LogicalKeyboardKey.altRight},
          ),
        ),
        isTrue,
      );

      // 移位符号键与基准键在相同修饰键下判定冲突，不同修饰键不冲突
      expect(
        HotkeyConfig(
          key: LogicalKeyboardKey.digit1,
          modifiers: {LogicalKeyboardKey.shiftLeft},
        ).conflictsWith(
          HotkeyConfig(
            key: LogicalKeyboardKey.exclamation,
            modifiers: {LogicalKeyboardKey.shiftRight},
          ),
        ),
        isTrue,
      );
      expect(
        HotkeyConfig(
          key: LogicalKeyboardKey.quoteSingle,
          modifiers: {LogicalKeyboardKey.control},
        ).conflictsWith(
          HotkeyConfig(
            key: LogicalKeyboardKey.quote,
            modifiers: {LogicalKeyboardKey.controlRight},
          ),
        ),
        isTrue,
      );
      expect(
        HotkeyConfig(
          key: LogicalKeyboardKey.digit1,
          modifiers: {LogicalKeyboardKey.shift},
        ).conflictsWith(
          const HotkeyConfig(key: LogicalKeyboardKey.digit2),
        ),
        isFalse,
      );

      // 验证 HotkeyEditorDialog 录键按下移位键或 numpadEnter 时保存为归一化基准键
      HotkeyConfig? savedConfig;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () => showDialog<void>(
                  context: ctx,
                  builder: (_) => HotkeyEditorDialog(
                    action: HotkeyAction.toggleOverlay,
                    label: '呼出',
                    currentConfig: null,
                    onSave: (cfg) async {
                      savedConfig = cfg;
                      return null;
                    },
                  ),
                ),
                child: const Text('打开弹窗'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开弹窗'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('点击此处开始设置'));
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.numpadEnter);
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.numpadEnter);
      await tester.pump();
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(savedConfig, isNotNull);
      expect(savedConfig!.key, LogicalKeyboardKey.enter);

      // 对移位符号键直接向录制 Focus 节点派发 KeyDownEvent 验证归一化保存
      savedConfig = null;
      await tester.tap(find.text('打开弹窗'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('点击此处开始设置'));
      await tester.pump();
      final focusWidget = tester.widget<Focus>(
        find.descendant(
          of: find.byType(HotkeyEditorDialog),
          matching: find.byWidgetPredicate(
            (widget) =>
                widget is Focus &&
                widget.onKeyEvent != null &&
                widget.autofocus,
          ),
        ),
      );
      final keyResult = focusWidget.onKeyEvent?.call(
        focusWidget.focusNode!,
        const KeyDownEvent(
          physicalKey: PhysicalKeyboardKey.digit1,
          logicalKey: LogicalKeyboardKey.exclamation,
          timeStamp: Duration.zero,
        ),
      );
      expect(keyResult, KeyEventResult.handled);
      await tester.pump();
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(savedConfig, isNotNull);
      expect(savedConfig!.key, LogicalKeyboardKey.digit1);
      expect(tester.takeException(), isNull);
    });
  });

  group('第八轮非 Win 快捷键归一化与 HotkeyService 启动竞态回归', () {
    testWidgets(
        'matchesOverlayHotkey、resolveOverlayStopNavigationDirections 与 resolveOverlayKeyDownAction 正确匹配归一化键位',
        (tester) async {
      final hotkeys = <HotkeyAction, HotkeyConfig>{
        HotkeyAction.navigateUp: HotkeyConfig(
          key: LogicalKeyboardKey.digit1,
          modifiers: {LogicalKeyboardKey.shiftLeft},
        ),
        HotkeyAction.navigateDown: HotkeyConfig(
          key: LogicalKeyboardKey.enter,
          modifiers: {LogicalKeyboardKey.altLeft},
        ),
        HotkeyAction.nextGrenade: HotkeyConfig(
          key: LogicalKeyboardKey.exclamation,
          modifiers: {LogicalKeyboardKey.shift},
        ),
      };

      expect(
        matchesOverlayHotkey(
          LogicalKeyboardKey.exclamation,
          false,
          false,
          true,
          hotkeys[HotkeyAction.navigateUp]!,
        ),
        isTrue,
      );
      expect(
        matchesOverlayHotkey(
          LogicalKeyboardKey.digit1,
          false,
          false,
          true,
          hotkeys[HotkeyAction.nextGrenade]!,
        ),
        isTrue,
      );
      expect(
        matchesOverlayHotkey(
          LogicalKeyboardKey.numpadEnter,
          true,
          false,
          false,
          hotkeys[HotkeyAction.navigateDown]!,
        ),
        isTrue,
      );

      // 抬起 exclamation / numpadEnter 时正确停止对应导航方向
      expect(
        resolveOverlayStopNavigationDirections(
          hotkeys,
          LogicalKeyboardKey.exclamation,
          activeDirections: {
            NavigationDirection.up,
            NavigationDirection.down,
          },
        ),
        equals([NavigationDirection.up]),
      );
      expect(
        resolveOverlayStopNavigationDirections(
          hotkeys,
          LogicalKeyboardKey.numpadEnter,
          activeDirections: {
            NavigationDirection.up,
            NavigationDirection.down,
          },
        ),
        equals([NavigationDirection.down]),
      );

      // 验证 resolveOverlayKeyDownAction 匹配 Shift+digit1(exclamation) 与备用 Alt+numpadEnter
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

      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.digit1);
      expect(
        resolveOverlayKeyDownAction(capturedEvents.last, hotkeys),
        HotkeyAction.nextGrenade,
      );
      await tester.sendKeyUpEvent(LogicalKeyboardKey.digit1);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);

      final directExclamation = const KeyDownEvent(
        physicalKey: PhysicalKeyboardKey.digit1,
        logicalKey: LogicalKeyboardKey.exclamation,
        timeStamp: Duration.zero,
      );
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      expect(
        resolveOverlayKeyDownAction(directExclamation, hotkeys),
        HotkeyAction.nextGrenade,
      );
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.numpadEnter);
      expect(
        resolveOverlayKeyDownAction(capturedEvents.last, hotkeys),
        HotkeyAction.toggleMediaFullscreenPreview,
      );
      await tester.sendKeyUpEvent(LogicalKeyboardKey.numpadEnter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      expect(tester.takeException(), isNull);
    });

    test('HotkeyService 在 init 前调用 registerOverlayHotkeys 不污染注册态并在 init 后正确同步',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      final tmpDir = await Directory.systemTemp.createTemp('gh_hk_preinit_');
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      const navChannel = MethodChannel('grenade_helper/windows_navigation');
      final overlayEnabledCalls = <bool>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => tmpDir.path);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(navChannel, (call) async {
        if (call.method == 'setOverlayHotkeysEnabled') {
          overlayEnabledCalls.add(call.arguments as bool);
        }
        return null;
      });
      final settings = SettingsService();
      await settings.init();
      final hotkeyService = HotkeyService(settings);
      addTearDown(() async {
        await hotkeyService.dispose();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(navChannel, null);
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      });

      // 1) init() 之前提前注册热键，不得提前置脏 _overlayHotkeysRegistered 而跳过后续下发
      await hotkeyService.registerOverlayHotkeys();
      expect(overlayEnabledCalls, isEmpty);

      await hotkeyService.init();
      expect(overlayEnabledCalls, equals([false, true]));

      await hotkeyService.unregisterOverlayHotkeys();
      expect(overlayEnabledCalls, equals([false, true, false]));

      // 2) 若在 init() 前已处于录制暂停期，init() 后保持禁用，直到释放令牌才启用
      final hotkeyService2 = HotkeyService(settings);
      addTearDown(hotkeyService2.dispose);
      overlayEnabledCalls.clear();
      await hotkeyService2.registerOverlayHotkeys();
      final token = hotkeyService2.acquireRecordingPause();
      await hotkeyService2.init();
      expect(overlayEnabledCalls, equals([false]));

      hotkeyService2.releaseRecordingPause(token);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(overlayEnabledCalls, equals([false, true]));
    });
  });

  group('第十轮热键队列容错与录制按键消费回归', () {
    test('HotkeyService 前驱队列任务抛错后后续入队任务仍照常执行不被吞掉', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      final tmpDir = await Directory.systemTemp.createTemp('gh_hk_q_err_');
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      const navChannel = MethodChannel('grenade_helper/windows_navigation');
      final overlayEnabledCalls = <bool>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => tmpDir.path);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(navChannel, (call) async {
        if (call.method == 'setOverlayHotkeysEnabled') {
          overlayEnabledCalls.add(call.arguments as bool);
        }
        return null;
      });
      final settings = _ThrowingOnceHotkeysSettingsService();
      await settings.init();
      final hotkeyService = HotkeyService(settings);
      addTearDown(() async {
        await hotkeyService.dispose();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(navChannel, null);
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      });

      await hotkeyService.init();
      expect(overlayEnabledCalls, equals([false]));

      // 触发前驱队列 reloadFromSettings 抛错后，后续入队任务仍必须照常执行不被吞掉
      settings.throwOnNextGetHotkeys = true;
      await expectLater(
        hotkeyService.reloadFromSettings(),
        throwsA(isA<StateError>()),
      );

      await hotkeyService.registerOverlayHotkeys();
      await hotkeyService.unregisterOverlayHotkeys();
      expect(overlayEnabledCalls, equals([false, true, false]));
    });

    testWidgets('HotkeyEditorDialog 录制态按下 Esc 与 Tab 均被消费且 Esc 可正常捕获保存',
        (tester) async {
      HotkeyConfig? savedConfig;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () => showDialog<void>(
                  context: ctx,
                  builder: (_) => HotkeyEditorDialog(
                    action: HotkeyAction.toggleOverlay,
                    label: '呼出',
                    currentConfig: null,
                    onSave: (cfg) async {
                      savedConfig = cfg;
                      return null;
                    },
                  ),
                ),
                child: const Text('打开弹窗'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开弹窗'));
      await tester.pumpAndSettle();

      // 1) 录制态按 Tab 被消费且焦点不切走
      await tester.tap(find.text('点击此处开始设置'));
      await tester.pump();
      final focusWidget = tester.widget<Focus>(
        find.descendant(
          of: find.byType(HotkeyEditorDialog),
          matching: find.byWidgetPredicate(
            (w) => w is Focus && w.onKeyEvent != null && w.autofocus,
          ),
        ),
      );
      final recordingNode = focusWidget.focusNode!;
      expect(recordingNode.hasFocus, isTrue);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(find.byType(HotkeyEditorDialog), findsOneWidget);
      expect(recordingNode.hasFocus, isTrue);

      // 2) 再次点击进入录制态并按 Esc：消费事件、不关闭弹窗且正常捕获保存 Esc
      await tester.tap(find.byIcon(Icons.touch_app));
      await tester.pump();
      expect(find.text('请按下新的快捷键组合...'), findsOneWidget);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.escape);
      await tester.pump();

      expect(find.byType(HotkeyEditorDialog), findsOneWidget);
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(savedConfig, isNotNull);
      expect(savedConfig!.key, LogicalKeyboardKey.escape);
      expect(tester.takeException(), isNull);
    });
  });

  group('第十一轮异步队列容错与热键编辑弹窗连发拦截回归', () {
    test(
        'HotkeyService 与 WindowService 队列前序 unawaited 抛错不泄露 Zone 异常且后续照常执行，await reloadFromSettings 正常抛错',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      final tmpDir = await Directory.systemTemp.createTemp('gh_hk_win_unaw_');
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      const navChannel = MethodChannel('grenade_helper/windows_navigation');
      const trayChannel = MethodChannel('tray_manager');
      const winChannel = MethodChannel('window_manager');
      final overlayEnabledCalls = <bool>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => tmpDir.path);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(navChannel, (call) async {
        if (call.method == 'setOverlayHotkeysEnabled') {
          overlayEnabledCalls.add(call.arguments as bool);
        }
        return null;
      });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(trayChannel, (call) async => true);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(winChannel, (call) async => null);

      final settings = _ThrowingOnceHotkeysSettingsService();
      await settings.init();
      final hotkeyService = HotkeyService(settings);
      final failingHotkeyProxy = _FailingOnceQueueHotkeyService(settings);
      final windowService = WindowService(settings)
        ..setHotkeyService(failingHotkeyProxy);

      addTearDown(() async {
        await windowService.dispose();
        await failingHotkeyProxy.dispose();
        await hotkeyService.dispose();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(navChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(trayChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(winChannel, null);
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      });

      final zoneErrors = <Object>[];
      var showCalls = 0;
      Object? reloadError;
      Object? bodyError;
      await runZonedGuarded(() async {
        try {
          await hotkeyService.init();

          // 1) 通过录键恢复内部 unawaited(_enqueueSync) 触发前序抛错，Zone 无未捕获异常且后续照常执行
          final token = hotkeyService.acquireRecordingPause();
          settings.throwOnNextGetHotkeys = true;
          hotkeyService.releaseRecordingPause(token);
          await hotkeyService.registerOverlayHotkeys();
          await hotkeyService.unregisterOverlayHotkeys();
          await Future<void>.delayed(const Duration(milliseconds: 20));

          // 2) 显式 await reloadFromSettings() 仍向调用方正常抛出异常
          settings.throwOnNextGetHotkeys = true;
          try {
            await hotkeyService.reloadFromSettings();
          } catch (e) {
            reloadError = e;
          }

          // 3) WindowService 串行队列在 unawaited showOverlay 抛错后不泄露至 Zone 且后续可正常显隐
          await failingHotkeyProxy.init();
          windowService.onShowOverlay = () => showCalls++;
          failingHotkeyProxy.throwOnNextRegister = true;
          unawaited(windowService.showOverlay());
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await windowService.hideOverlay();
          await windowService.showOverlay();
          await Future<void>.delayed(const Duration(milliseconds: 20));
        } catch (e) {
          bodyError = e;
        }
      }, (error, _) {
        zoneErrors.add(error);
      });

      expect(bodyError, isNull);
      expect(zoneErrors, isEmpty);
      expect(overlayEnabledCalls, equals([false, true, false, false, true]));
      expect(reloadError, isA<StateError>());
      expect(showCalls, 1);
      expect(windowService.isOverlayVisible, isTrue);
    });

    testWidgets(
        'HotkeyEditorDialog 长按 Esc 连续重复不关闭弹窗保留 Esc，保存期间 PopScope 拦截返回且禁重入',
        (tester) async {
      HotkeyConfig? savedConfig;
      final saveCompleter = Completer<String?>();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () => showDialog<void>(
                  context: ctx,
                  builder: (_) => HotkeyEditorDialog(
                    action: HotkeyAction.toggleOverlay,
                    label: '呼出',
                    currentConfig: null,
                    onSave: (cfg) {
                      savedConfig = cfg;
                      return saveCompleter.future;
                    },
                  ),
                ),
                child: const Text('打开弹窗'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开弹窗'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('点击此处开始设置'));
      await tester.pump();
      expect(find.text('请按下新的快捷键组合...'), findsOneWidget);

      // 长按 Esc：按下 + 多次 Repeat + 抬起，弹窗不关闭且保留 Esc
      await tester.sendKeyDownEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.escape);
      await tester.pump();

      expect(find.byType(HotkeyEditorDialog), findsOneWidget);
      expect(find.text('Esc'), findsOneWidget);
      expect(find.text('请按下新的快捷键组合...'), findsNothing);

      // 进入保存态期间 PopScope.canPop == false、按 Esc / 尝试返回 / 点击录键框均被拦截
      await tester.tap(find.text('保存'));
      await tester.pump();
      final popScope = tester.widget<PopScope<dynamic>>(
        find.descendant(
          of: find.byType(HotkeyEditorDialog),
          matching: find.byWidgetPredicate((w) => w is PopScope),
        ),
      );
      expect(popScope.canPop, isFalse);

      await Navigator.of(tester.element(find.byType(HotkeyEditorDialog)))
          .maybePop();
      await tester.pump();
      expect(find.byType(HotkeyEditorDialog), findsOneWidget);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(find.byType(HotkeyEditorDialog), findsOneWidget);

      await tester.tap(find.text('Esc'));
      await tester.pump();
      expect(find.text('请按下新的快捷键组合...'), findsNothing);

      saveCompleter.complete(null);
      await tester.pumpAndSettle();
      expect(find.byType(HotkeyEditorDialog), findsNothing);
      expect(savedConfig?.key, LogicalKeyboardKey.escape);
      expect(tester.takeException(), isNull);
    });

    test(
        'WindowService 在 close_to_tray 为 true 退出进行中与首轮关窗失败后触发 onWindowClose 不误走 hide 且禁止 showOverlay',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({'close_to_tray': true});
      final tmpDir =
          await Directory.systemTemp.createTemp('gh_win_exit_tray_guard_');
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      const trayChannel = MethodChannel('tray_manager');
      const winChannel = MethodChannel('window_manager');

      var hideCalls = 0;
      var closeCalls = 0;
      var throwOnClose = true;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => tmpDir.path);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(trayChannel, (call) async => true);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(winChannel, (call) async {
        if (call.method == 'hide') {
          hideCalls++;
          return true;
        }
        if (call.method == 'close') {
          closeCalls++;
          if (throwOnClose) {
            throw PlatformException(code: 'close_failed');
          }
          return true;
        }
        return true;
      });

      final settings = SettingsService();
      await settings.init();
      final windowService = WindowService(settings);
      final exitGate = Completer<void>();
      var exitStageCalls = 0;
      var showOverlayCalls = 0;
      windowService.onShowOverlay = () {
        showOverlayCalls++;
      };
      windowService.onExitApp = () async {
        exitStageCalls++;
        if (exitStageCalls == 1) {
          await exitGate.future;
        }
      };

      addTearDown(() async {
        if (!exitGate.isCompleted) {
          exitGate.complete();
        }
        await windowService.dispose();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(trayChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(winChannel, null);
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      });

      final zoneErrors = <Object>[];
      Object? bodyError;
      await runZonedGuarded(() async {
        try {
          // 1) 退出异步未完成时触发 onWindowClose 与 showOverlay，均不得走 hide 或显示悬浮窗
          final firstExit = windowService.forceExitApp();
          await Future<void>.delayed(const Duration(milliseconds: 10));
          windowService.onWindowClose();
          await windowService.showOverlay();
          await Future<void>.delayed(const Duration(milliseconds: 20));
          expect(hideCalls, 0);
          expect(showOverlayCalls, 0);
          expect(windowService.isOverlayVisible, isFalse);
          expect(closeCalls, 0);

          // 2) 放行第一轮退出并令 close() 首轮抛错复位 _exitFuture，再次触发 onWindowClose 仍走退出
          exitGate.complete();
          await firstExit;
          expect(closeCalls, 1);
          expect(hideCalls, 0);

          await windowService.showOverlay();
          expect(showOverlayCalls, 0);
          expect(windowService.isOverlayVisible, isFalse);

          throwOnClose = false;
          windowService.onWindowClose();
          for (var i = 0; i < 30 && closeCalls < 2; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          await Future<void>.delayed(const Duration(milliseconds: 20));
          expect(closeCalls, 2);
          expect(hideCalls, 0);
          expect(showOverlayCalls, 0);
        } catch (e) {
          bodyError = e;
        }
      }, (error, _) {
        zoneErrors.add(error);
      });

      expect(bodyError, isNull);
      expect(zoneErrors, isEmpty);
    });

    testWidgets(
        'HotkeyEditorDialog 录制态按下 Esc 后失焦丢 KeyUp，再获焦按 Esc 可正常关闭；不失焦长按 Repeat 仍拦截',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () => showDialog<void>(
                  context: ctx,
                  builder: (_) => HotkeyEditorDialog(
                    action: HotkeyAction.toggleOverlay,
                    label: '呼出',
                    currentConfig: null,
                    onSave: (_) async => null,
                  ),
                ),
                child: const Text('打开弹窗'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开弹窗'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('点击此处开始设置'));
      await tester.pump();
      final focusWidget = tester.widget<Focus>(
        find.descendant(
          of: find.byType(HotkeyEditorDialog),
          matching: find.byWidgetPredicate(
            (w) => w is Focus && w.onKeyEvent != null && w.autofocus,
          ),
        ),
      );
      final recordingNode = focusWidget.focusNode!;
      expect(recordingNode.hasFocus, isTrue);

      // 1) 不失焦长按 Esc 时 KeyRepeatEvent 仍应被拦截不关闭弹窗
      await tester.sendKeyDownEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(find.byType(HotkeyEditorDialog), findsOneWidget);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.escape);
      await tester.pump();

      // 2) 再次录键按下 Esc 后模拟失焦（在失焦态抬起 Esc 使其丢失 KeyUp），再获焦按 Esc 正常关窗
      await tester.tap(find.text('Esc'));
      await tester.pump();
      expect(find.text('请按下新的快捷键组合...'), findsOneWidget);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(find.byType(HotkeyEditorDialog), findsOneWidget);

      recordingNode.unfocus();
      await tester.pump();
      expect(recordingNode.hasFocus, isFalse);

      // 失焦期间发送 KeyUpEvent 复位底层键盘状态，录键框本身未收到该 KeyUpEvent
      await tester.sendKeyUpEvent(LogicalKeyboardKey.escape);
      await tester.pump();

      recordingNode.requestFocus();
      await tester.pump();
      expect(recordingNode.hasFocus, isTrue);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      expect(find.byType(HotkeyEditorDialog), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('R53 HotkeyConfig.fromJson 容错回归', () {
    test('R53-A3 HotkeyConfig.fromJson 缺失 modifierIds 与脏类型字段安全降级回退', () {
      final noModifiers = HotkeyConfig.fromJson({
        'keyId': LogicalKeyboardKey.keyF.keyId,
      });
      expect(noModifiers.key, LogicalKeyboardKey.keyF);
      expect(noModifiers.modifiers, isEmpty);

      final dirtyAll = HotkeyConfig.fromJson({
        'keyId': 'not-an-int',
        'modifierIds': 'not-a-list',
      });
      expect(dirtyAll.key, LogicalKeyboardKey.keyG);
      expect(dirtyAll.modifiers, isEmpty);

      final mixedModifiers = HotkeyConfig.fromJson({
        'keyId': LogicalKeyboardKey.keyK.keyId.toString(),
        'modifierIds': [
          null,
          'bad',
          -999,
          LogicalKeyboardKey.keyA.keyId,
          LogicalKeyboardKey.control.keyId,
          LogicalKeyboardKey.shiftLeft.keyId,
        ],
      });
      expect(mixedModifiers.key, LogicalKeyboardKey.keyK);
      expect(
        mixedModifiers.modifiers,
        equals({LogicalKeyboardKey.control, LogicalKeyboardKey.shiftLeft}),
      );
    });
  });
}

class _FailingOnceQueueHotkeyService extends HotkeyService {
  bool throwOnNextRegister = false;

  _FailingOnceQueueHotkeyService(super.settings);

  @override
  Future<void> registerOverlayHotkeys() {
    if (throwOnNextRegister) {
      throwOnNextRegister = false;
      return Future<void>.error(StateError('simulated register failure'));
    }
    return super.registerOverlayHotkeys();
  }
}

class _ThrowingOnceHotkeysSettingsService extends SettingsService {
  bool throwOnNextGetHotkeys = false;

  @override
  Map<HotkeyAction, HotkeyConfig> getHotkeys() {
    if (throwOnNextGetHotkeys) {
      throwOnNextGetHotkeys = false;
      throw StateError('simulated getHotkeys failure');
    }
    return super.getHotkeys();
  }
}
