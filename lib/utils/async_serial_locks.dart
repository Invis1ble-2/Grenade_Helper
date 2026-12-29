import 'dart:async';
import 'dart:collection';

import 'package:isar_community/isar.dart';

// 在根 Zone 推进队列并回传到调用方 Zone，避免 FakeAsync 退出卡死
class RootZoneSerialLock {
  Future<void> _tail = Future<void>.value();

  Future<T> run<T>(Future<T> Function() action) {
    final callerZone = Zone.current;
    final resultCompleter = Completer<T>();
    Zone.root.run(() {
      final prev = _tail;
      final stepCompleter = Completer<void>();
      _tail = stepCompleter.future;
      prev.whenComplete(() {
        Future<T>.sync(action).then(
          (value) {
            callerZone.run(() {
              if (!resultCompleter.isCompleted) {
                resultCompleter.complete(value);
              }
            });
          },
          onError: (Object error, StackTrace stackTrace) {
            callerZone.run(() {
              if (!resultCompleter.isCompleted) {
                resultCompleter.completeError(error, stackTrace);
              }
            });
          },
        ).whenComplete(() {
          if (!stepCompleter.isCompleted) {
            stepCompleter.complete();
          }
        });
      });
    });
    return resultCompleter.future;
  }
}

// 显式等待队列互斥锁，在各自调用方 Zone 唤醒以避免空闲时残留引用
class ZoneAwareMutex {
  bool _busy = false;
  final Queue<({Completer<void> completer, Zone zone})> _waiters =
      Queue<({Completer<void> completer, Zone zone})>();

  Future<T> run<T>(Future<T> Function() action) async {
    if (_busy) {
      final waiter = (completer: Completer<void>(), zone: Zone.current);
      _waiters.addLast(waiter);
      await waiter.completer.future;
    } else {
      _busy = true;
    }
    try {
      return await action();
    } finally {
      _release();
    }
  }

  void _release() {
    while (_waiters.isNotEmpty) {
      final next = _waiters.removeFirst();
      if (next.completer.isCompleted) continue;
      try {
        next.zone.run(next.completer.complete);
        return;
      } catch (_) {
        if (!next.completer.isCompleted) {
          next.completer.complete();
          return;
        }
      }
    }
    _busy = false;
  }
}

// 按 Key 串行排队并支持同调用链 Zone 可重入的异步锁
class KeyedReentrantLock<K extends Object> {
  static final Object _allLocksZoneKey = Object();

  final Map<K, Future<void>> _queues = <K, Future<void>>{};
  final Object _lockId = Object();

  static Map<Object, Object?> captureZoneValues([
    Iterable<KeyedReentrantLock<dynamic>>? _,
  ]) {
    final held = Zone.current[_allLocksZoneKey];
    return held == null
        ? const <Object, Object?>{}
        : <Object, Object?>{_allLocksZoneKey: held};
  }

  Future<T> run<T>(K key, Future<T> Function() action) {
    final allHeld = Zone.current[_allLocksZoneKey] as Map<Object, Set<Object>>?;
    final heldKeys = allHeld?[_lockId];
    if (heldKeys != null && heldKeys.contains(key)) {
      return action();
    }
    final previous = _queues[key] ?? Future<void>.value();
    final completer = Completer<void>();
    final ownerZone = Zone.current;
    _queues[key] = completer.future;

    return (() async {
      try {
        await previous;
      } catch (_) {}
      try {
        return await runZoned(
          action,
          zoneValues: {
            _allLocksZoneKey: <Object, Set<Object>>{
              ...?allHeld,
              _lockId: <Object>{...?heldKeys, key},
            },
          },
        );
      } finally {
        if (identical(_queues[key], completer.future)) {
          _queues.remove(key);
        }
        if (!completer.isCompleted) {
          ownerZone.run(completer.complete);
        }
      }
    })();
  }
}

// 在根 Zone 执行异步动作并自动透传当前调用链持有的全部可重入锁状态
Future<T> runInRootZonePreservingLocks<T>(Future<T> Function() action) {
  final callerZone = Zone.current;
  if (identical(callerZone, Zone.root)) {
    return action();
  }
  final inheritedLocks = KeyedReentrantLock.captureZoneValues();
  final completer = Completer<T>();
  Zone.root.run(() {
    Future<T> runAction() => Future<T>.sync(action);
    final future = inheritedLocks.isNotEmpty
        ? runZoned(runAction, zoneValues: inheritedLocks)
        : runAction();
    future.then(
      (value) {
        callerZone.run(() {
          if (!completer.isCompleted) {
            completer.complete(value);
          }
        });
      },
      onError: (Object error, StackTrace stackTrace) {
        callerZone.run(() {
          if (!completer.isCompleted) {
            completer.completeError(error, stackTrace);
          }
        });
      },
    );
  });
  return completer.future;
}

// 极简实例级串行动作队列，前序失败不阻塞后续任务
class SerialActionQueue {
  Future<void> _tail = Future<void>.value();
  int _pending = 0;

  bool get isBusy => _pending > 0;
  Future<void> get currentTail => _tail;

  Future<T> run<T>(Future<T> Function() task) {
    _pending++;
    final next = _tail.then((_) => task());
    _tail = next.then<void>((_) {}, onError: (Object _) {}).whenComplete(() {
      _pending--;
    });
    return next;
  }
}

// 构造绑定到 Isar 实例与可选作用域的稳定锁键
String buildIsarLockKey(Isar isar, [Object? scope]) {
  String base;
  try {
    base = '${isar.name}::${isar.directory ?? ''}';
  } catch (_) {
    base = '${identityHashCode(isar)}';
  }
  return scope == null ? base : '$base::$scope';
}
