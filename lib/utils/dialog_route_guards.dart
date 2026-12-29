import 'dart:async';

import 'package:flutter/material.dart';

// 按路由存活与栈顶状态安全退场，避免误关上层新路由
bool dismissRouteSafely<T>(
  ModalRoute<dynamic>? route, {
  NavigatorState? fallbackNavigator,
  T? result,
}) {
  if (route == null || !route.isActive) return false;
  final nav = route.navigator ?? fallbackNavigator;
  if (nav == null || !nav.mounted) return false;
  if (route.isCurrent) {
    nav.pop<T>(result);
  } else {
    nav.removeRoute(route);
  }
  return true;
}

// 追踪并批量安全关闭挂载在宿主之上的模态子路由
class TrackedRouteDisposer {
  final Set<ModalRoute<dynamic>> _activeRoutes = <ModalRoute<dynamic>>{};

  void trackContext(BuildContext context) {
    final route = ModalRoute.of(context);
    if (route == null || !_activeRoutes.add(route)) return;
    route.completed.whenComplete(() => _activeRoutes.remove(route));
  }

  void dismissAll({
    NavigatorState? fallbackNavigator,
    bool defer = false,
  }) {
    if (_activeRoutes.isEmpty) return;
    final routes = _activeRoutes.toList(growable: false);
    void dismiss() {
      for (final route in routes.reversed) {
        dismissRouteSafely(route, fallbackNavigator: fallbackNavigator);
      }
    }

    if (defer) {
      Timer.run(dismiss);
    } else {
      dismiss();
    }
  }
}

// 弹窗同帧闭合与跨路由误关防护守卫
class DialogCloseGuard {
  bool isClosing = false;

  bool canClose(BuildContext context) => !isClosing && context.isCurrentRoute;

  bool pop<T>(BuildContext context, [T? result]) {
    if (!canClose(context)) return false;
    isClosing = true;
    Navigator.pop<T>(context, result);
    return true;
  }

  // 非当前栈顶时仅移除自身路由，防止误关上层新弹窗
  bool dismissSelf<T>(BuildContext context, [T? result]) {
    if (!context.mounted || isClosing) return false;
    final route = ModalRoute.of(context);
    if (route == null) {
      isClosing = true;
      Navigator.of(context).pop<T>(result);
      return true;
    }
    final dismissed = dismissRouteSafely<T>(
      route,
      fallbackNavigator: Navigator.of(context),
      result: result,
    );
    if (dismissed) isClosing = true;
    return dismissed;
  }
}

// 同一宿主上下文防连点/防重入异步锁
class RouteContextLock {
  final bool useRouteKey;
  final bool requireVisible;
  final Set<Object> _activeKeys = <Object>{};

  RouteContextLock({
    this.useRouteKey = true,
    this.requireVisible = false,
  });

  bool get isBusy => _activeKeys.isNotEmpty;

  Future<T?> run<T>(
    BuildContext context,
    Future<T> Function() action, {
    bool Function()? extraCanOpen,
  }) async {
    if (!context.isCurrentRoute) return null;
    if (requireVisible &&
        (!Visibility.of(context) || !TickerMode.valuesOf(context).enabled)) {
      return null;
    }
    if (extraCanOpen != null && !extraCanOpen()) return null;
    final Object lockKey =
        useRouteKey ? (ModalRoute.of(context) ?? context) : context;
    if (!_activeKeys.add(lockKey)) return null;
    try {
      return await action();
    } finally {
      _activeKeys.remove(lockKey);
    }
  }
}

// 弹出不可取消的模态进度框并返回幂等关闭回调
VoidCallback showBlockingProgressDialog(BuildContext context, String message) {
  final nav = Navigator.of(context, rootNavigator: true);
  final route = DialogRoute<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => PopScope(
      canPop: false,
      child: AlertDialog(
        scrollable: true,
        content: Row(
          children: [
            const CircularProgressIndicator(),
            const SizedBox(width: 16),
            Flexible(child: Text(message)),
          ],
        ),
      ),
    ),
  );
  unawaited(nav.push(route));
  var closed = false;
  return () {
    if (closed) return;
    closed = true;
    dismissRouteSafely(route, fallbackNavigator: nav);
  };
}

// 路由栈顶与存活状态检查扩展
extension RouteContextGuardExt on BuildContext {
  bool get isCurrentRoute {
    if (!mounted) return false;
    final route = ModalRoute.of(this);
    return route == null || (route.isActive && route.isCurrent);
  }

  bool get isActiveRoute => mounted && (ModalRoute.of(this)?.isActive ?? true);
}
