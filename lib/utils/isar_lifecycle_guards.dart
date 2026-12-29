import 'dart:async';

import 'package:isar_community/isar.dart';

import '../bootstrap/app_globals.dart' show globalWindowService;
import '../models.dart';

// 判断是否为 Isar 已关闭触发的异常
bool isClosedIsarError(Object error, [Isar? isar]) {
  if (isar != null && !isar.isOpen) return true;
  if (error is! IsarError) return false;
  return error.message.toLowerCase().contains('closed');
}

// 解析严格晚于给定毫秒下界的单调时间并保留时区属性
DateTime resolveMonotonicTimestamp({
  DateTime? candidate,
  Iterable<int?> strictlyAfterMs = const [],
}) {
  final base = candidate ?? DateTime.now();
  var targetMs = base.millisecondsSinceEpoch;
  for (final ms in strictlyAfterMs) {
    if (ms != null && ms + 1 > targetMs) {
      targetMs = ms + 1;
    }
  }
  return targetMs > base.millisecondsSinceEpoch
      ? DateTime.fromMillisecondsSinceEpoch(targetMs, isUtc: base.isUtc)
      : base;
}

// 执行 Isar 异步操作并在库关闭时安全回退
Future<T> runIsarGuarded<T>(
  Isar isar,
  Future<T> Function() action, {
  required T Function() onClosed,
}) async {
  if (!isar.isOpen) return onClosed();
  try {
    return await action();
  } on IsarError catch (e) {
    if (isClosedIsarError(e, isar)) return onClosed();
    rethrow;
  }
}

// 同步安全加载道具的楼层与所属地图链接，关库时静默返回已加载部分
({MapLayer? layer, GameMap? map}) loadGrenadeLayerAndMapSync(
  Grenade grenade, [
  Isar? isar,
]) {
  MapLayer? layer;
  if (grenade.layer.isLoaded) {
    layer = grenade.layer.value;
  } else if (isar == null || isar.isOpen) {
    try {
      grenade.layer.loadSync();
      layer = grenade.layer.isLoaded ? grenade.layer.value : null;
    } on IsarError catch (e) {
      if (!isClosedIsarError(e, isar)) rethrow;
    }
  }
  if (layer != null && !layer.map.isLoaded && (isar == null || isar.isOpen)) {
    try {
      layer.map.loadSync();
    } on IsarError catch (e) {
      if (!isClosedIsarError(e, isar)) rethrow;
    }
  }
  final map = (layer != null && layer.map.isLoaded) ? layer.map.value : null;
  return (layer: layer, map: map);
}

// 异步重读最新道具并预加载楼层与地图链接，关库或中止时安全返回 null
Future<Grenade?> reloadLiveGrenadeWithMap(
  Isar isar,
  int grenadeId, {
  bool Function()? canContinue,
  bool requireMap = false,
}) async {
  bool alive() => isar.isOpen && (canContinue?.call() ?? true);
  if (!alive()) return null;
  final fresh = await isar.grenades.get(grenadeId);
  if (!alive() || fresh == null) return null;
  await fresh.layer.load();
  if (!alive()) return null;
  final layer = fresh.layer.isLoaded ? fresh.layer.value : null;
  if (layer == null) return requireMap ? null : fresh;
  await layer.map.load();
  if (!alive()) return null;
  if (requireMap && !(layer.map.isLoaded && layer.map.value != null)) {
    return null;
  }
  return fresh;
}

// 事务内复核仍存库后再批量更新，防止并发删除后复活
Future<List<T>> putLiveEntitiesInTxn<T>(
  IsarCollection<T> collection,
  List<T> candidates,
  int Function(T item) idOf,
) async {
  if (candidates.isEmpty) return const [];
  final existing = await collection.getAll(
    candidates.map(idOf).toList(growable: false),
  );
  final liveIds = existing.whereType<T>().map(idOf).toSet();
  final liveItems =
      candidates.where((item) => liveIds.contains(idOf(item))).toList(
            growable: false,
          );
  if (liveItems.isNotEmpty) {
    await collection.putAll(liveItems);
  }
  return liveItems;
}

// 在窗口关库前等待长事务完成，避免写入期间强行关库崩溃
Future<T> runWithBeforeCloseDatabaseHook<T>(
  Future<T> Function() action,
) async {
  final completer = Completer<void>();
  final windowService = globalWindowService;
  Future<void> waitBeforeCloseHook() => completer.future;
  windowService?.addBeforeCloseDatabaseHook(waitBeforeCloseHook);
  try {
    return await action();
  } finally {
    if (!completer.isCompleted) {
      completer.complete();
    }
    windowService?.removeBeforeCloseDatabaseHook(waitBeforeCloseHook);
  }
}

// 在根 Zone 取消 Isar 监听，避免 FakeAsync 下阻塞 isar.close()
void cancelSubscriptionsInRootZone(
  Iterable<StreamSubscription<dynamic>?> subscriptions,
) {
  final active =
      subscriptions.whereType<StreamSubscription<dynamic>>().toList();
  if (active.isEmpty) return;
  Zone.root.run(() {
    for (final sub in active) {
      unawaited(sub.cancel().catchError((_) {}));
    }
  });
}

// 在根 Zone 建立惰性监听并在调用方 Zone 安全回调
StreamSubscription<void> watchLazyInRootZone(
  Stream<void> Function() streamFactory,
  void Function() onData, {
  required bool Function() isAlive,
  void Function(Object error, StackTrace stackTrace)? onError,
}) {
  final callerZone = Zone.current;
  return Zone.root.run(() {
    return streamFactory().listen(
      (_) {
        callerZone.run(() {
          if (isAlive()) onData();
        });
      },
      onError: onError == null
          ? null
          : (Object error, StackTrace stackTrace) {
              callerZone.run(() {
                if (isAlive()) onError(error, stackTrace);
              });
            },
    );
  });
}
