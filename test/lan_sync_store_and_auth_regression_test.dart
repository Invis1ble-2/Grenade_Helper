import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grenade_helper/models.dart';
import 'package:grenade_helper/models/cloud_package.dart';
import 'package:grenade_helper/models/grenade_tag.dart';
import 'package:grenade_helper/models/map_area.dart';
import 'package:grenade_helper/models/tag.dart';
import 'package:grenade_helper/providers.dart';
import 'package:grenade_helper/screens/grenade_select_delete_screen.dart';
import 'package:grenade_helper/screens/import_preview/import_preview_items.dart';
import 'package:grenade_helper/screens/import_preview/import_preview_map_selection_view.dart';
import 'package:grenade_helper/screens/import_preview_screen.dart';
import 'package:grenade_helper/screens/lan_sync/lan_sync_conflict_dialogs.dart';
import 'package:grenade_helper/screens/lan_sync/lan_sync_grenade_picker_screen.dart';
import 'package:grenade_helper/screens/lan_sync/lan_sync_receive_sections.dart';
import 'package:grenade_helper/screens/lan_sync/lan_sync_send_sections.dart';
import 'package:grenade_helper/screens/lan_sync/lan_sync_shared.dart';
import 'package:grenade_helper/screens/lan_sync_screen.dart';
import 'package:grenade_helper/widgets/selectable_grenade_list_item.dart';
import 'package:grenade_helper/services/cloud_package_service.dart';
import 'package:grenade_helper/services/data/data_package_models.dart';
import 'package:grenade_helper/services/data/lan_sync_package_builder.dart';
import 'package:grenade_helper/services/data/package_archive_codec.dart';
import 'package:grenade_helper/services/data/package_export_engine.dart';
import 'package:grenade_helper/services/data/package_sync_helpers.dart';
import 'package:grenade_helper/services/data_service.dart';
import 'package:grenade_helper/services/favorite_folder_service.dart';
import 'package:grenade_helper/services/lan_sync/lan_sync_auth.dart';
import 'package:grenade_helper/services/lan_sync/lan_sync_discovery_service.dart';
import 'package:grenade_helper/services/lan_sync/lan_sync_incremental_packager.dart';
import 'package:grenade_helper/services/lan_sync/lan_sync_local_store.dart';
import 'package:grenade_helper/services/lan_sync/lan_sync_receive_controller.dart';
import 'package:grenade_helper/services/lan_sync/lan_sync_transfer_client.dart';
import 'package:grenade_helper/services/lan_sync/receive/lan_receive_request_router.dart';
import 'package:grenade_helper/services/lan_sync/receive/lan_receive_signature_verifier.dart';
import 'package:grenade_helper/services/lan_sync/store/lan_sync_store_codec.dart';
import 'package:grenade_helper/services/lan_sync/store/lan_sync_tombstone_baseline_store.dart';
import 'package:grenade_helper/services/map_management_service.dart';
import 'package:grenade_helper/services/tag/system_tag_ensurer.dart';
import 'package:grenade_helper/services/tag_service.dart';
import 'package:grenade_helper/services/update_service.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/types.dart';

class _DirectHttpOverrides extends HttpOverrides {}

Future<List<NetworkInterface>> _emptyTestInterfaces() async =>
    const <NetworkInterface>[];

void _mockTempPathProvider(Directory dir) {
  const channel = MethodChannel('plugins.flutter.io/path_provider');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, (call) async {
    if (call.method == 'getTemporaryDirectory' ||
        call.method == 'getApplicationDocumentsDirectory' ||
        call.method == 'getApplicationSupportDirectory') {
      return dir.path;
    }
    return null;
  });
  addTearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });
}

Future<void> _initIsarCoreForTest() async {
  final libraries = <Abi, String>{};
  final packageConfigFile = File(
    p.join(Directory.current.path, '.dart_tool', 'package_config.json'),
  );
  if (await packageConfigFile.exists()) {
    final decoded = jsonDecode(await packageConfigFile.readAsString());
    if (decoded is Map && decoded['packages'] is List) {
      for (final pkg in decoded['packages'] as List) {
        if (pkg is Map && pkg['name'] == 'isar_community_flutter_libs') {
          final rootUri = pkg['rootUri'] as String?;
          if (rootUri != null && rootUri.isNotEmpty) {
            final rootPath = Uri.parse(rootUri).toFilePath();
            final winDll = File(p.join(rootPath, 'windows', 'libisar.dll'));
            if (await winDll.exists()) {
              libraries[Abi.windowsX64] = winDll.path;
            }
          }
          break;
        }
      }
    }
  }
  await Isar.initializeIsarCore(libraries: libraries);
}

Future<Isar> _openTestIsar(Directory dir, String name) {
  return Isar.open(
    [
      GameMapSchema,
      MapLayerSchema,
      GrenadeSchema,
      GrenadeStepSchema,
      StepMediaSchema,
      ImportHistorySchema,
      ImpactGroupSchema,
      FavoriteFolderSchema,
      TagSchema,
      GrenadeTagSchema,
      MapAreaSchema,
    ],
    directory: dir.path,
    name: name,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await _initIsarCoreForTest();
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('LanSyncAuth 令牌与签名校验', () {
    test('generatePairCode 生成 6 位纯数字配对码', () {
      for (var i = 0; i < 20; i++) {
        final code = LanSyncAuth.generatePairCode();
        expect(code, matches(RegExp(r'^\d{6}$')));
      }
    });

    test('generateSecret 与 generateNonce 生成无填充 URL-safe 随机串', () {
      final s1 = LanSyncAuth.generateSecret(bytes: 24);
      final s2 = LanSyncAuth.generateSecret(bytes: 24);
      final nonce = LanSyncAuth.generateNonce(bytes: 12);

      expect(s1.length, 32);
      expect(s1.contains('='), isFalse);
      expect(s1, isNot(equals(s2)));
      expect(nonce.length, 16);
      expect(nonce.contains('='), isFalse);
    });

    test('sha256Hex 与 sha256FileHex 产出一致摘要', () async {
      final bytes = utf8.encode('abc');
      const expected =
          'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad';
      expect(LanSyncAuth.sha256Hex(bytes), expected);

      final tempDir = await Directory.systemTemp.createTemp('gh_lan_auth_sha_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
      final file = File(p.join(tempDir.path, 'sample.bin'))
        ..writeAsBytesSync(bytes);
      expect(await LanSyncAuth.sha256FileHex(file.path), expected);
    });

    test('buildSigningPayload、hmacSha256Hex 与 constantTimeEquals 行为一致', () {
      final payload = LanSyncAuth.buildSigningPayload(
        method: 'post',
        path: '/v1/transfer/package',
        timestampMs: '1700000000000',
        nonce: 'nonce123',
        bodySha256: 'deadbeef',
        peerId: 'peer-1',
      );
      expect(
        payload,
        'POST\n/v1/transfer/package\n1700000000000\nnonce123\ndeadbeef\npeer-1',
      );

      final signA = LanSyncAuth.hmacSha256Hex(
        secret: 'secret-key',
        payload: payload,
      );
      final signB = LanSyncAuth.hmacSha256Hex(
        secret: 'secret-key',
        payload: payload,
      );
      final signWrongSecret = LanSyncAuth.hmacSha256Hex(
        secret: 'other-key',
        payload: payload,
      );

      expect(signA, hasLength(64));
      expect(LanSyncAuth.constantTimeEquals(signA, signB), isTrue);
      expect(
        LanSyncAuth.constantTimeEquals(signA, signWrongSecret),
        isFalse,
      );
      expect(LanSyncAuth.constantTimeEquals('abc', 'abcd'), isFalse);
      expect(LanSyncAuth.constantTimeEquals('abc', 'abd'), isFalse);
    });
  });

  group('LanSyncLocalStore 节点、历史与开关读写', () {
    test('loadOrCreateStableNodeId 首次生成并持久化稳定节点标识', () async {
      final store = LanSyncLocalStore();
      final first = await store.loadOrCreateStableNodeId();
      final second = await store.loadOrCreateStableNodeId();

      expect(first, startsWith('node_'));
      expect(second, first);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('lan_sync_stable_node_id_v1'), first);
    });

    test('savePeers 与 loadPeers 过滤无效节点并按最近使用时间降序排列', () async {
      final store = LanSyncLocalStore();
      final t1 = DateTime(2026, 1, 1, 10);
      final t2 = DateTime(2026, 1, 2, 10);
      final t3 = DateTime(2026, 1, 3, 10);

      await store.savePeers([
        LanSyncPeerEntry(
          id: 'p1',
          name: 'Peer 1',
          host: '192.168.1.10',
          port: 39527,
          peerId: 'remote-1',
          sharedSecret: 'sec-1',
          isPaired: true,
          remoteDeviceName: 'Desk',
          createdAt: t1,
          updatedAt: t1,
          note: 'n1',
        ),
        LanSyncPeerEntry(
          id: '',
          name: 'Invalid Empty Id',
          host: '192.168.1.11',
          port: 39527,
          createdAt: t1,
          updatedAt: t1,
        ),
        LanSyncPeerEntry(
          id: 'p2',
          name: 'Peer 2',
          host: '192.168.1.12',
          port: 39528,
          createdAt: t1,
          updatedAt: t2,
          lastUsedAt: t3,
        ),
      ]);

      final peers = await store.loadPeers();
      expect(peers.map((e) => e.id).toList(), ['p2', 'p1']);
      expect(peers[1].isPaired, isTrue);
      expect(peers[1].sharedSecret, 'sec-1');
      expect(peers[1].remoteDeviceName, 'Desk');
      expect(peers[1].note, 'n1');
      expect(peers[0].lastUsedAt, t3);
    });

    test('appendHistory 按时间倒序保留上限 120 条并支持清空', () async {
      final store = LanSyncLocalStore();
      for (var i = 0; i < 125; i++) {
        await store.appendHistory(
          LanSyncHistoryEntry(
            id: 'h_$i',
            category: 'send',
            title: 'T$i',
            detail: 'D$i',
            success: i.isEven,
            createdAt: DateTime(2026, 1, 1).add(Duration(minutes: i)),
          ),
        );
      }

      final loaded = await store.loadHistory();
      expect(loaded, hasLength(120));
      expect(loaded.first.id, 'h_124');
      expect(loaded.last.id, 'h_5');

      await store.clearHistory();
      expect(await store.loadHistory(), isEmpty);
    });

    test('静默导入开关默认关闭并支持持久化切换', () async {
      final store = LanSyncLocalStore();
      expect(await store.loadReceiveSilentImportEnabled(), isFalse);
      await store.saveReceiveSilentImportEnabled(true);
      expect(await store.loadReceiveSilentImportEnabled(), isTrue);
    });
  });

  group('LanSyncLocalStore 墓碑与基线读写清理', () {
    test('upsertGrenadeTombstones 与 loadGrenadeTombstones 支持过滤与过期裁剪', () async {
      final store = LanSyncLocalStore();
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final expiredMs = DateTime.now()
          .subtract(const Duration(days: 91))
          .millisecondsSinceEpoch;

      await store.upsertGrenadeTombstones([
        LanSyncGrenadeTombstoneEntry(
          uniqueId: 'g-mirage-1',
          mapName: 'mirage',
          deletedAt: nowMs,
        ),
        LanSyncGrenadeTombstoneEntry(
          uniqueId: 'g-inferno-1',
          mapName: 'inferno',
          deletedAt: nowMs - 1000,
        ),
        LanSyncGrenadeTombstoneEntry(
          uniqueId: '',
          mapName: 'mirage',
          deletedAt: nowMs,
        ),
      ]);

      // 手动写入过期墓碑以验证读取时自动淘汰并写回存储
      final prefs = await SharedPreferences.getInstance();
      final rawMap = jsonDecode(
        prefs.getString('lan_sync_grenade_tombstones_v1')!,
      ) as Map<String, dynamic>;
      rawMap['g-expired'] = {
        'uniqueId': 'g-expired',
        'mapName': 'mirage',
        'deletedAt': expiredMs,
      };
      await prefs.setString(
        'lan_sync_grenade_tombstones_v1',
        jsonEncode(rawMap),
      );

      final mirageOnly = await store.loadGrenadeTombstones(
        mapKeys: const ['mirage'],
      );
      expect(mirageOnly.keys, ['g-mirage-1']);

      final persistedAfterPrune = jsonDecode(
        prefs.getString('lan_sync_grenade_tombstones_v1')!,
      ) as Map<String, dynamic>;
      expect(persistedAfterPrune.containsKey('g-expired'), isFalse);

      final byId = await store.loadGrenadeTombstones(
        uniqueIds: const ['g-inferno-1'],
      );
      expect(byId.keys, ['g-inferno-1']);
    });

    test('upsertEntityTombstones 与 loadEntityTombstones 校验类型并支持过滤', () async {
      final store = LanSyncLocalStore();
      final nowMs = DateTime.now().millisecondsSinceEpoch;

      await store.upsertEntityTombstones([
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.tag,
          entityKey: 'tag-uuid-1',
          mapName: 'mirage',
          deletedAt: nowMs,
          payload: const {'tagName': 'A区'},
        ),
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.area,
          entityKey: 'area-key-1',
          mapName: 'dust2',
          deletedAt: nowMs,
        ),
        LanSyncEntityTombstoneEntry(
          entityType: 'unknown_type',
          entityKey: 'bad-1',
          mapName: 'mirage',
          deletedAt: nowMs,
        ),
      ]);

      final tags = await store.loadEntityTombstones(
        entityTypes: const [LanSyncEntityTombstoneType.tag],
      );
      expect(tags, hasLength(1));
      final tagEntry = tags.values.single;
      expect(tagEntry.entityKey, 'tag-uuid-1');
      expect(tagEntry.payload['tagName'], 'A区');

      final stats = await store.loadTombstoneStats();
      expect(stats.grenadeCount, 0);
      expect(stats.entityCount, 2);

      await store.cleanupSyncTombstones();
      final afterCleanup = await store.loadTombstoneStats();
      expect(afterCleanup.entityCount, 2);
    });

    test('基线读写、调试汇总与旧同步状态清理行为一致', () async {
      final store = LanSyncLocalStore();
      await store.upsertAckedMapBaselines(
        peerNodeId: 'peer-a',
        mapKeys: const ['mirage', 'dust2'],
        baselineId: 'bl_001',
      );
      expect(
        await store.hasAckedMapBaselines(
          peerNodeId: 'peer-a',
          mapKeys: const ['mirage', 'dust2'],
        ),
        isTrue,
      );
      expect(
        await store.loadAckedMapBaselineIds(
          peerNodeId: 'peer-a',
          mapKeys: const ['mirage'],
        ),
        {'mirage': 'bl_001'},
      );

      await store.upsertMapBaselineSnapshots(
        peerNodeId: 'peer-a',
        mapDigests: const {
          'mirage': {'g1': 'd1', 'g2': 'd2'},
        },
        baselineId: 'bl_001',
      );
      final matched = await store.loadMapBaselineSnapshots(
        peerNodeId: 'peer-a',
        mapKeys: const ['mirage'],
        expectedBaselineIds: const {'mirage': 'bl_001'},
      );
      expect(matched['mirage'], {'g1': 'd1', 'g2': 'd2'});

      final mismatched = await store.loadMapBaselineSnapshots(
        peerNodeId: 'peer-a',
        mapKeys: const ['mirage'],
        expectedBaselineIds: const {'mirage': 'bl_other'},
      );
      expect(mismatched, isEmpty);

      final debugPeers = await store.loadBaselineDebugPeers();
      expect(debugPeers, hasLength(1));
      expect(debugPeers.first.peerNodeId, 'peer-a');
      expect(
        debugPeers.first.maps.map((e) => e.mapKey).toList(),
        ['dust2', 'mirage'],
      );
      expect(debugPeers.first.maps[0].snapshotCount, 0);
      expect(debugPeers.first.maps[1].snapshotCount, 2);

      await store.cleanupLegacySyncState();
      expect(await store.loadBaselineDebugPeers(), isEmpty);
    });
  });

  group('接收控制器、传输客户端与云包更新回归', () {
    test('LanSyncReceiveController 与 LanSyncTransferClient 门面协同闭环', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final tempDir =
            await Directory.systemTemp.createTemp('gh_lan_receive_test_');
        final isar = await _openTestIsar(tempDir, 'lan_receive_test');
        final controller = LanSyncReceiveController(
          isar: isar,
          stableNodeId: 'node_receiver_test',
        );
        addTearDown(() async {
          controller.dispose();
          await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        await controller.start(preferredPort: 0);
        expect(controller.isRunning, isTrue);
        final port = controller.port!;

        final pairCode = controller.issuePairCode();
        final badPairResp = await LanSyncTransferClient.pairRequest(
          host: '127.0.0.1',
          port: port,
          pairCode: '000000' == pairCode ? '999999' : '000000',
          localPeerId: 'sender-peer-1',
          localDeviceName: 'SenderDevice',
        );
        expect(badPairResp.ok, isFalse);
        expect(badPairResp.statusCode, HttpStatus.unauthorized);

        final pairResp = await LanSyncTransferClient.pairRequest(
          host: '127.0.0.1',
          port: port,
          pairCode: pairCode,
          localPeerId: 'sender-peer-1',
          localDeviceName: 'SenderDevice',
        );
        expect(pairResp.ok, isTrue);
        expect(pairResp.peerId, 'sender-peer-1');
        expect(pairResp.sharedSecret, isNotEmpty);
        expect(pairResp.remoteDeviceId, 'node_receiver_test');
        expect(controller.trustedPeerCount, 1);

        final reqResp = await LanSyncTransferClient.requestTransfer(
          host: '127.0.0.1',
          port: port,
          fileName: 'mirage.cs2pkg',
          sizeBytes: 2048,
          senderName: 'SenderDevice',
          syncMode: 'delta',
          scopeType: 'maps',
          scopeMapKeys: const [' mirage ', ''],
        );
        expect(reqResp.ok, isTrue);
        expect(reqResp.status, LanIncomingTransferRequestStatus.pending.name);
        expect(reqResp.scopeMapKeys, ['mirage']);

        await controller.approveIncomingRequest(reqResp.requestId);
        final statusResp = await LanSyncTransferClient.getTransferRequestStatus(
          host: '127.0.0.1',
          port: port,
          requestId: reqResp.requestId,
        );
        expect(statusResp.ok, isTrue);
        expect(
          statusResp.status,
          LanIncomingTransferRequestStatus.approved.name,
        );
      }, _DirectHttpOverrides());
    });

    test('LanSyncReceiveController bind 期间 stop 取消生效不占用端口且支持重开', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final tempDir =
            await Directory.systemTemp.createTemp('gh_lan_bind_stop_race_');
        final isar = await _openTestIsar(tempDir, 'lan_bind_stop_race');

        final firstBindEntered = Completer<void>();
        final allowFirstBindFinish = Completer<void>();
        var bindCount = 0;
        HttpServer? firstServer;
        int? firstPort;
        HttpServer? secondServer;

        final controller = LanSyncReceiveController(
          isar: isar,
          stableNodeId: 'node_bind_stop_race',
          serverBinder: (address, port, {bool shared = false}) async {
            bindCount++;
            final server = await HttpServer.bind(
              InternetAddress.loopbackIPv4,
              port,
              shared: shared,
            );
            if (bindCount == 1) {
              firstServer = server;
              firstPort = server.port;
              if (!firstBindEntered.isCompleted) {
                firstBindEntered.complete();
              }
              await allowFirstBindFinish.future;
            } else {
              secondServer = server;
            }
            return server;
          },
        );
        addTearDown(() async {
          if (!allowFirstBindFinish.isCompleted) {
            allowFirstBindFinish.complete();
          }
          controller.dispose();
          await firstServer?.close(force: true);
          await secondServer?.close(force: true);
          await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        final startFuture = controller.start(preferredPort: 0);
        await firstBindEntered.future;
        expect(controller.isStarting, isTrue);
        expect(controller.isRunning, isFalse);

        // bind 挂起期间调用 stop，应立即清除启动中状态并作废该次 bind
        await controller.stop();
        expect(controller.isStarting, isFalse);
        expect(controller.isRunning, isFalse);

        allowFirstBindFinish.complete();
        await startFuture;

        expect(controller.isRunning, isFalse);
        expect(controller.isStarting, isFalse);
        expect(controller.port, isNull);
        expect(firstServer, isNotNull);
        expect(firstPort, isNotNull);
        expect(() => firstServer!.port, throwsA(isA<HttpException>()));

        // 验证首次 bind 的端口已被强制关闭释放（非 shared 独占绑定可成功）
        final probeServer = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          firstPort!,
        );
        await probeServer.close(force: true);

        // 验证在 bind 期间 stop 后仍可再次正常启动，且不被旧 bind 结果覆盖
        final secondBindEntered = Completer<void>();
        final allowSecondBindFinish = Completer<void>();
        HttpServer? racedOldServer;
        int? racedOldPort;
        HttpServer? racedNewServer;
        var raceBindCount = 0;
        final raceController = LanSyncReceiveController(
          isar: isar,
          stableNodeId: 'node_bind_restart_race',
          serverBinder: (address, port, {bool shared = false}) async {
            raceBindCount++;
            final server = await HttpServer.bind(
              InternetAddress.loopbackIPv4,
              port,
              shared: shared,
            );
            if (raceBindCount == 1) {
              racedOldServer = server;
              racedOldPort = server.port;
              if (!secondBindEntered.isCompleted) {
                secondBindEntered.complete();
              }
              await allowSecondBindFinish.future;
            } else {
              racedNewServer = server;
            }
            return server;
          },
        );
        addTearDown(() async {
          if (!allowSecondBindFinish.isCompleted) {
            allowSecondBindFinish.complete();
          }
          raceController.dispose();
          await racedOldServer?.close(force: true);
          await racedNewServer?.close(force: true);
        });

        final oldStart = raceController.start(preferredPort: 0);
        await secondBindEntered.future;
        await raceController.stop();
        await raceController.start(preferredPort: 0);

        allowSecondBindFinish.complete();
        await oldStart;

        expect(raceController.isRunning, isTrue);
        expect(raceController.isStarting, isFalse);
        expect(raceController.port, racedNewServer!.port);
        expect(() => racedOldServer!.port, throwsA(isA<HttpException>()));

        final probeOldPort = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          racedOldPort!,
        );
        await probeOldPort.close(force: true);
      }, _DirectHttpOverrides());
    });

    test('LanSyncReceiveController 底层 server 异常关闭触发 onDone 后可正常恢复重开', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final tempDir =
            await Directory.systemTemp.createTemp('gh_lan_server_ondone_');
        final isar = await _openTestIsar(tempDir, 'lan_server_ondone');

        final boundServers = <HttpServer>[];
        final controller = LanSyncReceiveController(
          isar: isar,
          stableNodeId: 'node_server_ondone',
          serverBinder: (address, port, {bool shared = false}) async {
            final server = await HttpServer.bind(
              InternetAddress.loopbackIPv4,
              port,
              shared: shared,
            );
            boundServers.add(server);
            return server;
          },
        );
        addTearDown(() async {
          controller.dispose();
          for (final s in boundServers) {
            await s.close(force: true);
          }
          await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        await controller.start(preferredPort: 0);
        expect(controller.isRunning, isTrue);
        final firstPort = controller.port!;

        var notifyCount = 0;
        controller.addListener(() => notifyCount++);

        // 直接关闭底层 HttpServer 模拟流异常终止触发 onDone
        await boundServers.single.close(force: true);
        for (var i = 0; i < 40 && controller.isRunning; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }

        expect(controller.isRunning, isFalse);
        expect(controller.port, isNull);
        expect(notifyCount, greaterThanOrEqualTo(1));

        // 触发 onDone 重置状态后应可重新 start 并提供服务
        await controller.start(preferredPort: 0);
        expect(controller.isRunning, isTrue);
        expect(boundServers, hasLength(2));
        expect(controller.port, boundServers.last.port);
        expect(controller.port, isNot(equals(0)));
        expect(firstPort, isPositive);

        final client = HttpClient();
        try {
          final req = await client.get(
            InternetAddress.loopbackIPv4.address,
            controller.port!,
            controller.healthPath,
          );
          final resp = await req.close();
          await resp.drain<void>();
          expect(resp.statusCode, HttpStatus.ok);
        } finally {
          client.close(force: true);
        }
      }, _DirectHttpOverrides());
    });

    test('CloudPackageService、UpdateService、Discovery 与 MapManagement 纯逻辑稳定',
        () async {
      CloudPackageService.switchSource(true);
      expect(CloudPackageService.isUsingCDN, isTrue);
      expect(
          CloudPackageService.kIndexBaseUrl, CloudPackageService.kCDNIndexUrl);
      CloudPackageService.switchSource(false);
      expect(CloudPackageService.isUsingCDN, isFalse);

      expect(CloudPackageService.compareVersion('1.2.0', '1.1.9'), 1);
      expect(CloudPackageService.compareVersion('1.2', '1.2.0'), 0);
      expect(CloudPackageService.compareVersion('1.0.9', '1.1.0'), -1);

      await CloudPackageService.markPackageImported('pkg-1', '1.2.0');
      expect(await CloudPackageService.isPackageUpToDate('pkg-1', '1.2.0'),
          isTrue);
      expect(
        await CloudPackageService.isPackageUpToDate('pkg-1', '1.3.0'),
        isFalse,
      );

      const packages = [
        CloudPackage(
          id: '1',
          name: 'All',
          description: '',
          author: 'A',
          version: '1.0.0',
          updated: '',
          url: 'https://example.com/1',
        ),
        CloudPackage(
          id: '2',
          name: 'Mirage',
          description: '',
          author: 'A',
          map: 'mirage',
          version: '1.0.0',
          updated: '',
          url: 'https://example.com/2',
        ),
        CloudPackage(
          id: '3',
          name: 'Dust2',
          description: '',
          author: 'A',
          map: 'dust2',
          version: '1.0.0',
          updated: '',
          url: 'https://example.com/3',
        ),
      ];
      expect(
        CloudPackageService.getAvailableMaps(packages),
        ['dust2', 'mirage'],
      );
      expect(
        CloudPackageService.filterByMap(packages, 'mirage').map((e) => e.id),
        ['1', '2'],
      );

      final updateInfo = UpdateInfo.fromJson({
        'versionCode': 24,
        'versionName': '2.1.0',
        'content': 'Fix',
        'downloadUrl': 'https://example.com/app.exe',
        'forceUpdate': true,
      });
      expect(updateInfo.versionCode, 24);
      expect(updateInfo.forceUpdate, isTrue);
      expect(
        DownloadLinks.getOfficialUrl('windows'),
        'https://cdn.grenade-helper.top:8443/download/windows',
      );
      expect(DownloadLinks.panLinks.length, 3);

      const device = LanDiscoveryDevice(
        host: '192.168.1.5',
        port: 39527,
        nodeId: 'node_1',
        displayName: 'PC',
        requireAuthForUpload: true,
        trustedPeerCount: 2,
      );
      expect(device.deviceId, 'node_1');
      expect(device.deviceName, 'PC');
      expect(
        MapManagementService.isCustomMap(
          GameMap(name: 'Mirage', backgroundPath: 'assets/maps/mirage.svg'),
        ),
        isFalse,
      );
      expect(
        MapManagementService.isCustomMap(
          GameMap(name: 'Custom', backgroundPath: 'C:/custom/bg.png'),
        ),
        isTrue,
      );
    });

    test(
        'LanReceiveSignatureVerifier.verifyUploadSignatureWithBodyHash 流式哈希验签通过且篡改体哈希或签名时拒绝',
        () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final verifier = LanReceiveSignatureVerifier();
        const peerId = 'peer-stream-1';
        const secret = 'stream-secret-xyz';
        const trusted = {peerId: secret};
        final bodyBytes = utf8.encode('streamed-package-payload');
        final validHash = LanSyncAuth.sha256Hex(bodyBytes);

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() async => server.close(force: true));

        server.listen((req) async {
          await req.drain<void>();
          final actualHash = req.uri.queryParameters['actualHash'] ?? '';
          final result = verifier.verifyUploadSignatureWithBodyHash(
            method: req.method,
            path: req.uri.path,
            actualBodySha256Hex: actualHash,
            headers: req.headers,
            trustedPeerSecrets: trusted,
          );
          req.response.statusCode = HttpStatus.ok;
          req.response.write(result ?? 'OK');
          await req.response.close();
        });

        final client = HttpClient();
        addTearDown(client.close);

        Future<String> sendCheck({
          required String nonce,
          required String headerHash,
          required String actualHash,
          bool tamperSign = false,
        }) async {
          final ts = DateTime.now().millisecondsSinceEpoch.toString();
          final payload = LanSyncAuth.buildSigningPayload(
            method: 'POST',
            path: '/v1/transfer/package',
            timestampMs: ts,
            nonce: nonce,
            bodySha256: headerHash,
            peerId: peerId,
          );
          var sign = LanSyncAuth.hmacSha256Hex(
            secret: secret,
            payload: payload,
          );
          if (tamperSign) {
            sign = '${sign.substring(0, sign.length - 1)}0' == sign
                ? '${sign.substring(0, sign.length - 1)}1'
                : '${sign.substring(0, sign.length - 1)}0';
          }
          final req = await client.postUrl(
            Uri.parse(
              'http://127.0.0.1:${server.port}/v1/transfer/package?actualHash=${Uri.encodeQueryComponent(actualHash)}',
            ),
          );
          req.headers.set('x-lan-peer-id', peerId);
          req.headers.set('x-lan-ts', ts);
          req.headers.set('x-lan-nonce', nonce);
          req.headers.set('x-lan-body-sha256', headerHash);
          req.headers.set('x-lan-sign', sign);
          req.add(bodyBytes);
          final resp = await req.close();
          return utf8.decodeStream(resp);
        }

        expect(
          await sendCheck(
            nonce: 'nonce-ok',
            headerHash: validHash,
            actualHash: ' ${validHash.toUpperCase()} ',
          ),
          'OK',
        );
        expect(
          await sendCheck(
            nonce: 'nonce-ok',
            headerHash: validHash,
            actualHash: validHash,
          ),
          'replayed_nonce',
        );
        expect(
          await sendCheck(
            nonce: 'nonce-bad-body',
            headerHash: validHash,
            actualHash: LanSyncAuth.sha256Hex(utf8.encode('tampered-body')),
          ),
          'body_hash_mismatch',
        );
        expect(
          await sendCheck(
            nonce: 'nonce-bad-sign',
            headerHash: validHash,
            actualHash: validHash,
            tamperSign: true,
          ),
          'bad_signature',
        );
      }, _DirectHttpOverrides());
    });

    test('LanReceiveRequestRouter 在 size != expectedBytes 时拒绝截断上传并清理残损文件',
        () async {
      final dbDir = await Directory.systemTemp.createTemp('gh_lan_trunc_db_');
      final tmpDir = await Directory.systemTemp.createTemp('gh_lan_trunc_tmp_');
      final isar = await _openTestIsar(
        dbDir,
        'lan_trunc_${DateTime.now().microsecondsSinceEpoch}',
      );
      _mockTempPathProvider(tmpDir);
      addTearDown(() async {
        await isar.close();
        if (await dbDir.exists()) {
          await dbDir.delete(recursive: true);
        }
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      });

      await HttpOverrides.runWithHttpOverrides(() async {
        final controller = LanSyncReceiveController(isar: isar);
        controller.setRequireAuthForUpload(false);
        addTearDown(controller.dispose);
        await controller.start(preferredPort: 0);
        final port = controller.port;
        expect(port, isNotNull);

        final reqResp = await LanSyncTransferClient.requestTransfer(
          host: '127.0.0.1',
          port: port!,
          fileName: 'truncated.cs2pkg',
          sizeBytes: 100,
        );
        expect(reqResp.ok, isTrue);
        await controller.approveIncomingRequest(reqResp.requestId);

        final client = HttpClient();
        addTearDown(client.close);
        final uploadReq = await client.postUrl(
          Uri.parse(
            'http://127.0.0.1:$port/v1/transfer/package?filename=truncated.cs2pkg',
          ),
        );
        uploadReq.headers.contentType = ContentType.binary;
        uploadReq.headers.set('x-transfer-request-id', reqResp.requestId);
        uploadReq.add(utf8.encode('short-bytes!'));
        final uploadResp = await uploadReq.close();
        final uploadBody = await utf8.decodeStream(uploadResp);

        expect(uploadResp.statusCode, HttpStatus.badRequest);
        final decoded = jsonDecode(uploadBody) as Map<String, dynamic>;
        expect(decoded['ok'], isFalse);
        expect(decoded['error'], 'incomplete_upload');

        // 验证失败任务记录及收件箱临时残损文件已被删除
        expect(controller.tasks, hasLength(1));
        expect(controller.tasks.single.status, LanReceiveTaskStatus.failed);
        expect(controller.tasks.single.message, contains('文件接收不完整'));
        final inboxDir = Directory(p.join(tmpDir.path, 'lan_sync_inbox'));
        if (await inboxDir.exists()) {
          expect(inboxDir.listSync(), isEmpty);
        }
      }, _DirectHttpOverrides());
    });

    testWidgets('LanSyncScreen 在 LanSendScope.all 增量同步时提取全局墓碑中已删除自定义地图名',
        (tester) async {
      late Directory dbDir;
      late Directory dbDirB;
      late Directory tmpDir;
      late Isar isar;
      late Isar isarB;
      await tester.runAsync(() async {
        dbDir = await Directory.systemTemp.createTemp('gh_lan_delmap_db_');
        dbDirB = await Directory.systemTemp.createTemp('gh_lan_delmap_db_b_');
        tmpDir = await Directory.systemTemp.createTemp('gh_lan_delmap_tmp_');
        isar = await _openTestIsar(
          dbDir,
          'lan_delmap_a_${DateTime.now().microsecondsSinceEpoch}',
        );
        isarB = await _openTestIsar(
          dbDirB,
          'lan_delmap_b_${DateTime.now().microsecondsSinceEpoch}',
        );
      });
      _mockTempPathProvider(tmpDir);
      addTearDown(() async {
        await tester.runAsync(() async {
          await isar.close();
          await isarB.close();
          if (await dbDir.exists()) {
            await dbDir.delete(recursive: true);
          }
          if (await dbDirB.exists()) {
            await dbDirB.delete(recursive: true);
          }
          if (await tmpDir.exists()) {
            await tmpDir.delete(recursive: true);
          }
        });
      });

      const deletedMapName = 'CustomDeletedArena';
      const deletedGrenadeUid = 'del-map-grenade-uid-1';
      await tester.runAsync(() async {
        final keepMap = GameMap(
          name: 'Mirage',
          backgroundPath: 'assets/maps/mirage.svg',
        );
        final keepLayer = MapLayer(
          name: 'Default',
          assetPath: 'mirage.png',
          sortOrder: 0,
        );
        final customBg = File(p.join(tmpDir.path, 'custom_arena.png'))
          ..writeAsBytesSync(const [1, 2, 3, 4]);
        final customMap = GameMap(
          name: deletedMapName,
          backgroundPath: customBg.path,
        );
        final customLayer = MapLayer(
          name: 'Default',
          assetPath: customBg.path,
          sortOrder: 0,
        );
        final delGrenade = Grenade(
          title: '将被整图删除的道具',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.4,
          yRatio: 0.5,
          uniqueId: deletedGrenadeUid,
          updated: DateTime(2026, 2, 1),
        );
        await isar.writeTxn(() async {
          await isar.gameMaps.putAll([keepMap, customMap]);
          keepLayer.map.value = keepMap;
          customLayer.map.value = customMap;
          await isar.mapLayers.putAll([keepLayer, customLayer]);
          await keepLayer.map.save();
          await customLayer.map.save();
          keepMap.layers.add(keepLayer);
          customMap.layers.add(customLayer);
          await keepMap.layers.save();
          await customMap.layers.save();

          delGrenade.layer.value = customLayer;
          await isar.grenades.put(delGrenade);
          await delGrenade.layer.save();
          customLayer.grenades.add(delGrenade);
          await customLayer.grenades.save();
        });

        // 整图删除自定义地图后，本地库仅剩 Mirage，但全局墓碑仍保留该地图名
        final deletedCount =
            await MapManagementService(isar).deleteCustomMaps([customMap]);
        expect(deletedCount, 1);
      });

      await HttpOverrides.runWithHttpOverrides(() async {
        List<String>? manifestScopeMapKeys;
        String? manifestScopeType;
        List<int>? uploadedPackageBytes;
        final packageUploaded = Completer<void>();

        final fakeServer = await tester.runAsync(
          () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
        );
        addTearDown(() async {
          await tester.runAsync(() => fakeServer!.close(force: true));
        });

        fakeServer!.listen((req) async {
          if (req.uri.path == '/v1/transfer/manifest') {
            final body = jsonDecode(await utf8.decodeStream(req))
                as Map<String, dynamic>;
            manifestScopeType = body['scopeType'] as String?;
            manifestScopeMapKeys = List<String>.from(
              body['scopeMapKeys'] as List? ?? const [],
            );
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'ok': true,
                'manifestSchemaVersion': 1,
                'generatedAtMs': DateTime.now().millisecondsSinceEpoch,
                'grenadesByMap': {
                  deletedMapName: {
                    deletedGrenadeUid: {
                      'digest': 'remote-stale-digest',
                      'updatedAtMs': 1000,
                      'mapName': deletedMapName,
                    },
                  },
                },
                'entitiesByType': {
                  'tag': {},
                  'area': {},
                  'map': {},
                  'favoriteFolder': {},
                  'impactGroup': {},
                },
              }),
            );
            await req.response.close();
            return;
          }
          if (req.uri.path == '/v1/transfer/request') {
            await req.drain<void>();
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'ok': true,
                'requestId': 'req-del-map',
                'status': 'pending',
              }),
            );
            await req.response.close();
            return;
          }
          if (req.uri.path == '/v1/transfer/request_status') {
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'ok': true,
                'requestId': 'req-del-map',
                'status': packageUploaded.isCompleted ? 'imported' : 'approved',
              }),
            );
            await req.response.close();
            return;
          }
          if (req.uri.path == '/v1/transfer/package') {
            final bytes = <int>[];
            await for (final chunk in req) {
              bytes.addAll(chunk);
            }
            uploadedPackageBytes = bytes;
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({'ok': true, 'syncEnvelopeId': 'env-del-map'}),
            );
            await req.response.close();
            if (!packageUploaded.isCompleted) {
              packageUploaded.complete();
            }
            return;
          }
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
        });

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
                home: LanSyncScreen(interfaceLister: _emptyTestInterfaces)),
          ),
        );

        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 100));
          if (find.text('增量').evaluate().isNotEmpty) break;
        }
        expect(find.text('增量'), findsOneWidget);

        await tester.tap(find.text('增量'));
        await tester.pump();
        final sendSection = tester.widget<LanSyncSendSection>(
          find.byType(LanSyncSendSection),
        );
        expect(sendSection.sendScope, LanSendScope.all);
        expect(sendSection.sendMode, LanSyncMode.incremental);
        sendSection.onSendToHostPort('127.0.0.1', fakeServer.port);
        await tester.pump();

        for (var i = 0; i < 120 && !packageUploaded.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 200));
        }

        expect(packageUploaded.isCompleted, isTrue);
        expect(manifestScopeType, 'all');
        expect(
          manifestScopeMapKeys,
          containsAll(['Mirage', deletedMapName]),
        );

        final uploadedFile = File(p.join(tmpDir.path, 'uploaded_delta.cs2pkg'))
          ..writeAsBytesSync(uploadedPackageBytes!);
        final preview = await tester.runAsync(
          () => DataService(isarB).previewPackage(
            uploadedFile.path,
            mode: ImportPackageMode.lanSync,
          ),
        );
        expect(preview, isNotNull);
        expect(
          preview!.grenadeTombstones.map((e) => e.uniqueId),
          contains(deletedGrenadeUid),
        );

        // 等待传输收尾及后台扫描完全结束，再安全卸载页面释放全部计时器
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 200));
          final currentSection = tester.widget<LanSyncSendSection>(
            find.byType(LanSyncSendSection),
          );
          if (!currentSection.isSendingAll &&
              !currentSection.isScanningDevices) {
            break;
          }
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
        expect(tester.takeException(), isNull);
      }, _DirectHttpOverrides());
    });
  });

  group('UpdateService 版本号比较', () {
    test('支持 v/V 前缀、+build/-beta 后缀以及 4 段与不同长度版本号比较', () {
      final service = UpdateService();
      expect(service.isNewerVersion('v1.2.3', '1.2.2'), isTrue);
      expect(service.isNewerVersion('V1.2.10', 'v1.2.2'), isTrue);
      expect(service.isNewerVersion('1.2.3+45', '1.2.3'), isFalse);
      expect(service.isNewerVersion('v1.2.4-beta', '1.2.3+9'), isTrue);
      expect(service.isNewerVersion('1.2.3-rc.1', '1.2.3'), isFalse);
      expect(service.isNewerVersion('1.2.3.1', '1.2.3'), isTrue);
      expect(service.isNewerVersion('1.2.4', '1.2.3.9'), isTrue);
      expect(service.isNewerVersion('1.2', '1.2.0.0'), isFalse);
      expect(service.isNewerVersion('v2.0', '1.9.9.9'), isTrue);
      expect(service.isNewerVersion('', '1.0.0'), isFalse);
      expect(service.isNewerVersion('invalid', '1.0.0'), isFalse);
    });
  });

  group('第六轮局域网路由、跨图同步清单与空变更放行回归', () {
    test(
        'LanReceiveRequestRouter 覆盖 entitiesByType.mapName、x-file-name 编解码、上传失败恢复 approved 与超大 JSON 413',
        () async {
      final dbDir = await Directory.systemTemp.createTemp('gh_lan_r6_db_');
      final tmpDir = await Directory.systemTemp.createTemp('gh_lan_r6_tmp_');
      final isar = await _openTestIsar(
        dbDir,
        'lan_r6_${DateTime.now().microsecondsSinceEpoch}',
      );
      _mockTempPathProvider(tmpDir);
      addTearDown(() async {
        await isar.close();
        if (await dbDir.exists()) {
          await dbDir.delete(recursive: true);
        }
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      });

      final now = DateTime(2026, 11, 25, 10);
      await isar.writeTxn(() async {
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        layer.map.value = map;
        await layer.map.save();
        map.layers.add(layer);
        await map.layers.save();

        final tag = Tag(
          tagUuid: 'r6-manifest-tag-uuid',
          name: 'A点',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          mapId: map.id,
          updated: now,
        );
        await isar.tags.put(tag);
        await isar.mapAreas.put(
          MapArea(
            name: 'A点',
            colorValue: 0xFF4CAF50,
            strokes: '[{"isShape":true,"points":[{"x":0.2,"y":0.2}]}]',
            mapId: map.id,
            layerId: layer.id,
            tagId: tag.id,
            createdAt: now,
            updated: now,
          ),
        );
        await isar.favoriteFolders.put(
          FavoriteFolder(
            name: '常用',
            nameKey: '常用',
            mapId: map.id,
            created: now,
            updated: now,
          ),
        );
        await isar.impactGroups.put(
          ImpactGroup(
            name: 'VIP烟',
            type: GrenadeType.smoke,
            impactXRatio: 0.4,
            impactYRatio: 0.5,
            layerId: layer.id,
            created: now,
            updated: now,
          ),
        );
      });

      await HttpOverrides.runWithHttpOverrides(() async {
        const peerId = 'trusted-peer-1';
        const secret = 'trusted-secret-key';
        final controller = LanSyncReceiveController(isar: isar);
        controller.setRequireAuthForUpload(true);
        controller.setTrustedPeerSecrets({peerId: secret});
        addTearDown(controller.dispose);
        await controller.start(preferredPort: 0);
        final port = controller.port!;

        // 1) 核查 /v1/transfer/manifest 返回的 entitiesByType 每项带 mapName
        final client = HttpClient();
        addTearDown(client.close);
        final manifestReq = await client.postUrl(
          Uri.parse('http://127.0.0.1:$port${controller.transferManifestPath}'),
        );
        manifestReq.headers.contentType = ContentType.json;
        manifestReq.write(
          jsonEncode({
            'manifestSchemaVersion': 1,
            'scopeType': 'all',
            'scopeMapKeys': ['Mirage'],
          }),
        );
        final manifestResp = await manifestReq.close();
        expect(manifestResp.statusCode, HttpStatus.ok);
        final manifestJson = jsonDecode(await utf8.decodeStream(manifestResp))
            as Map<String, dynamic>;
        final entitiesByType =
            manifestJson['entitiesByType'] as Map<String, dynamic>;
        for (final typeKey in [
          LanSyncEntityTombstoneType.tag,
          LanSyncEntityTombstoneType.area,
          'map',
          LanSyncEntityTombstoneType.favoriteFolder,
          LanSyncEntityTombstoneType.impactGroup,
        ]) {
          final items = entitiesByType[typeKey] as Map<String, dynamic>;
          expect(items, isNotEmpty, reason: 'type=$typeKey');
          for (final item in items.values) {
            expect((item as Map<String, dynamic>)['mapName'], 'Mirage');
          }
        }

        // 2) 超大 JSON 请求体（> 2MB）返回 HTTP 413
        final oversizeBytes =
            utf8.encode('{"pad":"${'a' * (2 * 1024 * 1024 + 1024)}"}');
        final oversizeClient = HttpClient();
        addTearDown(() => oversizeClient.close(force: true));
        final oversizeReq = await oversizeClient.postUrl(
          Uri.parse('http://127.0.0.1:$port${controller.transferRequestPath}'),
        );
        oversizeReq.persistentConnection = false;
        oversizeReq.headers.contentType = ContentType.json;
        oversizeReq.contentLength = oversizeBytes.length;
        oversizeReq.add(oversizeBytes);
        final oversizeResp = await oversizeReq.close();
        expect(oversizeResp.statusCode, HttpStatus.requestEntityTooLarge);
        oversizeClient.close(force: true);

        // 3) 发起传输请求并批准后，预验失败保持 approved，体哈希篡改失败从 uploading 恢复 approved
        final reqResp = await LanSyncTransferClient.requestTransfer(
          host: '127.0.0.1',
          port: port,
          fileName: '测试 包#1&.cs2pkg',
          sizeBytes: 32,
        );
        expect(reqResp.ok, isTrue);
        await controller.approveIncomingRequest(reqResp.requestId);

        final pkgFile = File(p.join(tmpDir.path, '测试 包#1&.cs2pkg'))
          ..writeAsBytesSync(utf8.encode('payload-for-chinese-header-retry'));

        // 3a) 无签名头预验拒绝 401，状态保持 approved
        final noAuthReq = await client.postUrl(
          Uri.parse('http://127.0.0.1:$port${controller.uploadPath}'),
        );
        noAuthReq.headers.contentType = ContentType.binary;
        noAuthReq.headers.set('x-transfer-request-id', reqResp.requestId);
        noAuthReq.headers
            .set('x-file-name', Uri.encodeComponent('测试 包#1&.cs2pkg'));
        noAuthReq.add(await pkgFile.readAsBytes());
        final noAuthResp = await noAuthReq.close();
        await noAuthResp.drain<void>();
        expect(noAuthResp.statusCode, HttpStatus.unauthorized);
        expect(
          controller.incomingRequests
              .firstWhere((r) => r.id == reqResp.requestId)
              .status,
          LanIncomingTransferRequestStatus.approved,
        );

        // 3b) 头部通过预验但声明的 body sha256 与实际包体不一致，后验失败后恢复为 approved
        final ts = DateTime.now().millisecondsSinceEpoch.toString();
        final badNonce = LanSyncAuth.generateNonce();
        final fakeHash = LanSyncAuth.sha256Hex(utf8.encode('wrong-body'));
        final badPayload = LanSyncAuth.buildSigningPayload(
          method: 'POST',
          path: controller.uploadPath,
          timestampMs: ts,
          nonce: badNonce,
          bodySha256: fakeHash,
          peerId: peerId,
        );
        final badSign =
            LanSyncAuth.hmacSha256Hex(secret: secret, payload: badPayload);
        final badHashReq = await client.postUrl(
          Uri.parse('http://127.0.0.1:$port${controller.uploadPath}'),
        );
        badHashReq.headers.contentType = ContentType.binary;
        badHashReq.headers
          ..set('x-transfer-request-id', reqResp.requestId)
          ..set('x-file-name', Uri.encodeComponent('测试 包#1&.cs2pkg'))
          ..set('x-lan-peer-id', peerId)
          ..set('x-lan-ts', ts)
          ..set('x-lan-nonce', badNonce)
          ..set('x-lan-body-sha256', fakeHash)
          ..set('x-lan-sign', badSign);
        badHashReq.add(await pkgFile.readAsBytes());
        final badHashResp = await badHashReq.close();
        await badHashResp.drain<void>();
        expect(badHashResp.statusCode, HttpStatus.unauthorized);
        expect(
          controller.incomingRequests
              .firstWhere((r) => r.id == reqResp.requestId)
              .status,
          LanIncomingTransferRequestStatus.approved,
        );

        // 3c) 恢复 approved 后以正确签名与中文/特殊字符文件名的 x-file-name 重试上传成功
        final okResp = await LanSyncTransferClient.sendPackage(
          host: '127.0.0.1',
          port: port,
          filePath: pkgFile.path,
          peerId: peerId,
          sharedSecret: secret,
          transferRequestId: reqResp.requestId,
        );
        expect(okResp.isSuccess, isTrue);
        final receivedTask = controller.tasks.first;
        expect(receivedTask.status, LanReceiveTaskStatus.pending);
        expect(receivedTask.fileName, '测试 包#1&.cs2pkg');

        // 3d) 不传 query filename，仅靠 URL 编码的 x-file-name 请求头也应正确解码中文及特殊字符
        final reqResp2 = await LanSyncTransferClient.requestTransfer(
          host: '127.0.0.1',
          port: port,
          fileName: '只靠头解码 包#2&.cs2pkg',
          sizeBytes: pkgFile.lengthSync(),
        );
        await controller.approveIncomingRequest(reqResp2.requestId);
        final bodyBytes = await pkgFile.readAsBytes();
        final bodySha = LanSyncAuth.sha256Hex(bodyBytes);
        final ts2 = DateTime.now().millisecondsSinceEpoch.toString();
        final nonce2 = LanSyncAuth.generateNonce();
        final sign2 = LanSyncAuth.hmacSha256Hex(
          secret: secret,
          payload: LanSyncAuth.buildSigningPayload(
            method: 'POST',
            path: controller.uploadPath,
            timestampMs: ts2,
            nonce: nonce2,
            bodySha256: bodySha,
            peerId: peerId,
          ),
        );
        final headerOnlyReq = await client.postUrl(
          Uri.parse('http://127.0.0.1:$port${controller.uploadPath}'),
        );
        headerOnlyReq.headers.contentType = ContentType.binary;
        headerOnlyReq.headers
          ..set('x-transfer-request-id', reqResp2.requestId)
          ..set('x-file-name', Uri.encodeComponent('只靠头解码 包#2&.cs2pkg'))
          ..set('x-lan-peer-id', peerId)
          ..set('x-lan-ts', ts2)
          ..set('x-lan-nonce', nonce2)
          ..set('x-lan-body-sha256', bodySha)
          ..set('x-lan-sign', sign2);
        headerOnlyReq.add(bodyBytes);
        final headerOnlyResp = await headerOnlyReq.close();
        await headerOnlyResp.drain<void>();
        expect(headerOnlyResp.statusCode, HttpStatus.ok);
        expect(controller.tasks.first.fileName, '只靠头解码 包#2&.cs2pkg');
      }, _DirectHttpOverrides());
    });

    test(
        'LanSyncPackageBuilder.buildLanSyncPackageToTemp 生成唯一定位临时包且墓碑存储忽略 mapKeys 大小写',
        () async {
      final dbDir = await Directory.systemTemp.createTemp('gh_lan_uniq_db_');
      final tmpDir = await Directory.systemTemp.createTemp('gh_lan_uniq_tmp_');
      final isar = await _openTestIsar(
        dbDir,
        'lan_uniq_${DateTime.now().microsecondsSinceEpoch}',
      );
      _mockTempPathProvider(tmpDir);
      addTearDown(() async {
        await isar.close();
        if (await dbDir.exists()) {
          await dbDir.delete(recursive: true);
        }
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      });

      final now = DateTime(2026, 11, 25, 11);
      late GameMap map;
      late Grenade grenade;
      await isar.writeTxn(() async {
        map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        layer.map.value = map;
        await layer.map.save();
        map.layers.add(layer);
        await map.layers.save();
        grenade = Grenade(
          title: '并发隔离烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.3,
          yRatio: 0.4,
          uniqueId: 'uniq-temp-grenade',
          created: now,
          updated: now,
        );
        grenade.layer.value = layer;
        await isar.grenades.put(grenade);
        await grenade.layer.save();
        layer.grenades.add(grenade);
        await layer.grenades.save();
      });

      final builder = LanSyncPackageBuilder(isar, PackageExportEngine(isar));
      final paths = await Future.wait([
        builder.buildLanSyncPackageToTemp(
            scopeType: 2, explicitGrenades: [grenade]),
        builder.buildLanSyncPackageToTemp(
            scopeType: 2, explicitGrenades: [grenade]),
      ]);
      expect(paths[0], isNot(paths[1]));
      expect(File(paths[0]).existsSync(), isTrue);
      expect(File(paths[1]).existsSync(), isTrue);

      final store = LanSyncLocalStore();
      await store.upsertGrenadeTombstones([
        LanSyncGrenadeTombstoneEntry(
          uniqueId: 'g-case-1',
          mapName: 'De_Mirage',
          deletedAt: now.millisecondsSinceEpoch,
        ),
      ]);
      await store.upsertEntityTombstones([
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.tag,
          entityKey: 'tag-case-1',
          mapName: 'De_Mirage',
          deletedAt: now.millisecondsSinceEpoch,
        ),
      ]);
      final loadedGrenades =
          await store.loadGrenadeTombstones(mapKeys: ['de_mirage']);
      final loadedEntities =
          await store.loadEntityTombstones(mapKeys: ['DE_MIRAGE']);
      expect(loadedGrenades.containsKey('g-case-1'), isTrue);
      expect(loadedEntities, hasLength(1));
    });

    testWidgets('LanSyncScreen 跨图同 tagUuid 增量同步精确匹配 mapName|entityKey 与墓碑且不串图',
        (tester) async {
      late Directory dbDir;
      late Directory tmpDir;
      late Isar isar;
      await tester.runAsync(() async {
        dbDir = await Directory.systemTemp.createTemp('gh_lan_xmap_db_');
        tmpDir = await Directory.systemTemp.createTemp('gh_lan_xmap_tmp_');
        isar = await _openTestIsar(
          dbDir,
          'lan_xmap_${DateTime.now().microsecondsSinceEpoch}',
        );
      });
      _mockTempPathProvider(tmpDir);
      addTearDown(() async {
        await tester.runAsync(() async {
          await isar.close();
          if (await dbDir.exists()) {
            await dbDir.delete(recursive: true);
          }
          if (await tmpDir.exists()) {
            await tmpDir.delete(recursive: true);
          }
        });
      });

      const sharedUuid = 'shared-tag-uuid-across-maps';
      final tRemote = DateTime(2026, 11, 24, 10);
      final tNewer = tRemote.add(const Duration(hours: 1));
      final tDelete = tRemote.add(const Duration(hours: 2));

      late String sameDigestB;
      await tester.runAsync(() async {
        Future<void> seedMapWithTag(
          String mapName,
          String tagName,
          DateTime updated,
        ) async {
          final map = GameMap(name: mapName, backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isar.writeTxn(() async {
            await isar.gameMaps.put(map);
            await isar.mapLayers.put(layer);
            layer.map.value = map;
            await layer.map.save();
            map.layers.add(layer);
            await map.layers.save();
            await isar.tags.put(
              Tag(
                tagUuid: sharedUuid,
                name: tagName,
                colorValue: 0xFF4CAF50,
                dimension: TagDimension.custom,
                mapId: map.id,
                updated: updated,
              ),
            );
          });
        }

        await seedMapWithTag('MapA', 'A新本地名', tNewer);
        await seedMapWithTag('MapB', 'B未变更名', tRemote);
        // 预先写入 MapC 上同 UUID 的本地墓碑，验证远端多图同 UUID 时仅对 MapC 生成墓碑
        await LanSyncLocalStore().upsertEntityTombstones([
          LanSyncEntityTombstoneEntry(
            entityType: LanSyncEntityTombstoneType.tag,
            entityKey: sharedUuid,
            mapName: 'MapC',
            deletedAt: tDelete.millisecondsSinceEpoch,
          ),
        ]);

        final manifestB = await DataService(isar).buildLanSyncManifest(
          mapKeys: {'MapB'},
        );
        sameDigestB = manifestB.tags.values.single.digest;
      });

      await HttpOverrides.runWithHttpOverrides(() async {
        List<int>? uploadedBytes;
        final uploadedDone = Completer<void>();
        final server = await tester.runAsync(
          () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
        );
        addTearDown(() async {
          await tester.runAsync(() => server!.close(force: true));
        });

        server!.listen((req) async {
          if (req.uri.path == '/v1/transfer/manifest') {
            await req.drain<void>();
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'ok': true,
                'manifestSchemaVersion': 1,
                'generatedAtMs': DateTime.now().millisecondsSinceEpoch,
                'grenadesByMap': const {},
                'entitiesByType': {
                  'tag': {
                    scopedTagUuidKey('MapA', sharedUuid): {
                      'digest': 'old-remote-digest-a',
                      'updatedAtMs': tRemote.millisecondsSinceEpoch,
                      'mapName': 'MapA',
                    },
                    scopedTagUuidKey('MapB', sharedUuid): {
                      'digest': sameDigestB,
                      'updatedAtMs': tRemote.millisecondsSinceEpoch,
                      'mapName': 'MapB',
                    },
                    scopedTagUuidKey('MapC', sharedUuid): {
                      'digest': 'remote-alive-on-c',
                      'updatedAtMs': tRemote.millisecondsSinceEpoch,
                      'mapName': 'MapC',
                    },
                  },
                  'area': const {},
                  'map': const {},
                  'favoriteFolder': const {},
                  'impactGroup': const {},
                },
              }),
            );
            await req.response.close();
            return;
          }
          if (req.uri.path == '/v1/transfer/request') {
            await req.drain<void>();
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'ok': true,
                'requestId': 'req-xmap-1',
                'status': 'pending',
              }),
            );
            await req.response.close();
            return;
          }
          if (req.uri.path == '/v1/transfer/request_status') {
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'ok': true,
                'requestId': 'req-xmap-1',
                'status': uploadedDone.isCompleted ? 'imported' : 'approved',
              }),
            );
            await req.response.close();
            return;
          }
          if (req.uri.path == '/v1/transfer/package') {
            final bytes = <int>[];
            await for (final chunk in req) {
              bytes.addAll(chunk);
            }
            uploadedBytes = bytes;
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({'ok': true, 'syncEnvelopeId': 'env-xmap-1'}),
            );
            await req.response.close();
            if (!uploadedDone.isCompleted) {
              uploadedDone.complete();
            }
            return;
          }
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
        });

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
                home: LanSyncScreen(interfaceLister: _emptyTestInterfaces)),
          ),
        );
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 100));
          if (find.text('增量').evaluate().isNotEmpty &&
              find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
            final ss = tester.widget<LanSyncSendSection>(
              find.byType(LanSyncSendSection),
            );
            if (!ss.isLoadingLocal && !ss.isScanningDevices) break;
          }
        }
        await tester.ensureVisible(find.text('增量'));
        await tester.tap(find.text('增量'));
        await tester.pump();

        final sendSection = tester.widget<LanSyncSendSection>(
          find.byType(LanSyncSendSection),
        );
        sendSection.onSendToHostPort('127.0.0.1', server.port);
        await tester.pump();

        for (var i = 0; i < 360 && !uploadedDone.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 200));
        }

        expect(uploadedDone.isCompleted, isTrue);
        final uploadedFile = File(p.join(tmpDir.path, 'uploaded_xmap.cs2pkg'))
          ..writeAsBytesSync(uploadedBytes!);
        final preview = await tester.runAsync(
          () => DataService(isar).previewPackage(
            uploadedFile.path,
            mode: ImportPackageMode.lanSync,
          ),
        );
        expect(preview, isNotNull);
        expect(preview!.tags.map((e) => e.mapName).toList(), equals(['MapA']));
        expect(preview.entityTombstones, hasLength(1));
        expect(preview.entityTombstones.single.mapName, 'MapC');
        expect(preview.entityTombstones.single.entityKey, sharedUuid);

        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 200));
          final currentSection = tester.widget<LanSyncSendSection>(
            find.byType(LanSyncSendSection),
          );
          if (!currentSection.isSendingAll &&
              !currentSection.isScanningDevices) {
            break;
          }
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
      }, _DirectHttpOverrides());
    });

    testWidgets('ImportPreviewScreen 在 lanSync 空变更下显示确认同步文案并放行完成导入',
        (tester) async {
      late Directory dbDir;
      late Directory tmpDir;
      late Isar isar;
      late String emptyPkgPath;
      await tester.runAsync(() async {
        dbDir = await Directory.systemTemp.createTemp('gh_lan_empty_ok_db_');
        tmpDir = await Directory.systemTemp.createTemp('gh_lan_empty_ok_tmp_');
        isar = await _openTestIsar(
          dbDir,
          'lan_empty_ok_${DateTime.now().microsecondsSinceEpoch}',
        );
        final tLocalNew = DateTime(2026, 11, 25, 12);
        final tPkgOld = DateTime(2026, 11, 25, 10);
        await isar.writeTxn(() async {
          final map = GameMap(name: 'Mirage', backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          final g = Grenade(
            title: '已是最新烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.3,
            yRatio: 0.4,
            uniqueId: 'skip-only-grenade',
            created: tPkgOld,
            updated: tLocalNew,
          );
          g.layer.value = layer;
          await isar.grenades.put(g);
          await g.layer.save();
          layer.grenades.add(g);
          await layer.grenades.save();
        });
        emptyPkgPath = p.join(tmpDir.path, 'empty_lan_sync.cs2pkg');
        final encoder = ZipFileEncoder();
        encoder.create(emptyPkgPath);
        encoder.addArchiveFile(
          ArchiveFile.string(
            'data.json',
            jsonEncode({
              'schemaVersion': lanSyncSchemaVersion,
              'packageType': packageTypeLanSync,
              'grenades': [
                {
                  'uniqueId': 'skip-only-grenade',
                  'title': '已是最新烟',
                  'type': GrenadeType.smoke,
                  'team': TeamType.t,
                  'mapName': 'Mirage',
                  'layerName': 'Default',
                  'x': 0.3,
                  'y': 0.4,
                  'createdAt': tPkgOld.millisecondsSinceEpoch,
                  'updatedAt': tPkgOld.millisecondsSinceEpoch,
                  'steps': const [],
                },
              ],
            }),
          ),
        );
        await encoder.close();
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          await isar.close();
          if (await dbDir.exists()) {
            await dbDir.delete(recursive: true);
          }
          if (await tmpDir.exists()) {
            await tmpDir.delete(recursive: true);
          }
        });
      });

      String? poppedResult;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            home: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () async {
                  poppedResult = await Navigator.push<String>(
                    context,
                    MaterialPageRoute(
                      builder: (_) => ImportPreviewScreen(
                        filePath: emptyPkgPath,
                        importMode: ImportPackageMode.lanSync,
                      ),
                    ),
                  );
                },
                child: const Text('打开空同步预览'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开空同步预览'));
      await tester.pump();
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pump(const Duration(milliseconds: 50));
        if (find.byType(ImportPreviewBottomActionBar).evaluate().isNotEmpty) {
          break;
        }
      }

      expect(find.text('确认同步（数据已是最新）'), findsOneWidget);
      await tester.tap(find.text('确认同步（数据已是最新）'));
      await tester.pump();
      for (var i = 0; i < 40 && poppedResult == null; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }

      expect(poppedResult, '同步成功：数据已是最新');
    });
  });

  group('第七轮并发历史存储、接收文件名清洗、未导入清理与按道具发送回归', () {
    test('LanSyncLocalStore 并发 appendHistory 互斥写入不丢记录', () async {
      SharedPreferences.setMockInitialValues({});
      final store = LanSyncLocalStore();

      await Future.wait(
        List.generate(
          12,
          (index) => store.appendHistory(
            LanSyncHistoryEntry(
              id: 'hist_concurrent_$index',
              category: 'send',
              title: '并发记录 $index',
              detail: 'detail_$index',
              success: true,
              createdAt: DateTime(2026, 11, 25, 12, 0, index),
            ),
          ),
        ),
      );

      final loaded = await store.loadHistory();
      expect(loaded, hasLength(12));
      expect(
        loaded.map((e) => e.id).toSet(),
        equals({for (var i = 0; i < 12; i++) 'hist_concurrent_$i'}),
      );
    });

    test(
        'LanReceiveRequestRouter 清洗非法包名，LanSyncReceiveController.dispose 仅清理未导入包',
        () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        SharedPreferences.setMockInitialValues({});
        final tempDir =
            await Directory.systemTemp.createTemp('gh_lan_dispose_');
        _mockTempPathProvider(tempDir);
        final dbDir = Directory(p.join(tempDir.path, 'db'))..createSync();
        final isar = await Isar.open(
          [
            GameMapSchema,
            MapLayerSchema,
            GrenadeSchema,
            GrenadeStepSchema,
            StepMediaSchema,
            ImportHistorySchema,
            ImpactGroupSchema,
            FavoriteFolderSchema,
            TagSchema,
            GrenadeTagSchema,
            MapAreaSchema,
          ],
          directory: dbDir.path,
          name: 'lan_dispose_${DateTime.now().microsecondsSinceEpoch}',
        );
        final controller = LanSyncReceiveController(
          isar: isar,
          stableNodeId: 'receiver-node-dispose-test',
        );
        var controllerDisposed = false;
        addTearDown(() async {
          if (!controllerDisposed) {
            controllerDisposed = true;
            controller.dispose();
          }
          await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        await controller.start(preferredPort: 0);
        final port = controller.port;
        expect(port, isNotNull);
        controller.setRequireAuthForUpload(false);

        // 请求并上传一个模拟包，返回对应接收文件任务
        Future<LanReceivedPackageTask> uploadSample(
          String requestedFileName,
        ) async {
          final pkgPath = p.join(
            tempDir.path,
            'src_${DateTime.now().microsecondsSinceEpoch}.cs2pkg',
          );
          final encoder = ZipFileEncoder();
          encoder.create(pkgPath);
          encoder.addArchiveFile(
            ArchiveFile.string(
              'data.json',
              jsonEncode({'schemaVersion': 6, 'grenades': const []}),
            ),
          );
          await encoder.close();
          final bytes = await File(pkgPath).readAsBytes();

          final client = HttpClient();
          try {
            final reqHttp = await client.post(
              InternetAddress.loopbackIPv4.address,
              port!,
              controller.transferRequestPath,
            );
            reqHttp.headers.contentType = ContentType.json;
            reqHttp.write(jsonEncode({
              'fileName': requestedFileName,
              'sizeBytes': bytes.length,
              'senderName': 'Sender',
              'scopeSummary': '全部数据',
            }));
            final reqResp = await reqHttp.close();
            final reqBody = jsonDecode(await utf8.decodeStream(reqResp)) as Map;
            final requestId = reqBody['requestId'] as String;
            await controller.approveIncomingRequest(requestId);

            final upHttp = await client.post(
              InternetAddress.loopbackIPv4.address,
              port,
              '${controller.uploadPath}?filename=${Uri.encodeQueryComponent(requestedFileName)}',
            );
            upHttp.headers.set('x-transfer-request-id', requestId);
            upHttp.add(bytes);
            final upResp = await upHttp.close();
            expect(upResp.statusCode, HttpStatus.ok);
          } finally {
            client.close(force: true);
          }
          return controller.tasks.first;
        }

        final reservedTask = await uploadSample('NUL.cs2pkg');
        expect(reservedTask.fileName, 'sync_package.cs2pkg');
        expect(File(reservedTask.filePath).existsSync(), isTrue);

        final traversalTask = await uploadSample('../../bad\x01_pkg.cs2pkg');
        expect(traversalTask.fileName, 'bad_pkg.cs2pkg');
        expect(File(traversalTask.filePath).existsSync(), isTrue);

        // 标记第一条已导入，第二条维持待确认/未导入态，dispose 后仅清理未导入包文件
        await controller.markTaskStatus(
          reservedTask.id,
          LanReceiveTaskStatus.imported,
        );
        controllerDisposed = true;
        controller.dispose();
        expect(File(reservedTask.filePath).existsSync(), isTrue);
        expect(File(traversalTask.filePath).existsSync(), isFalse);
      }, _DirectHttpOverrides());
    });

    testWidgets('LanSyncScreen 按道具发送重查存活道具与选人页删后刷新，传输期禁用模式与范围控件',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues({});
      late Directory tempDir;
      late Isar isar;
      late Grenade gAlive;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_lan_pick_');
        _mockTempPathProvider(tempDir);
        isar = await Isar.open(
          [
            GameMapSchema,
            MapLayerSchema,
            GrenadeSchema,
            GrenadeStepSchema,
            StepMediaSchema,
            ImportHistorySchema,
            ImpactGroupSchema,
            FavoriteFolderSchema,
            TagSchema,
            GrenadeTagSchema,
            MapAreaSchema,
          ],
          directory: tempDir.path,
          name: 'lan_pick_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        gAlive = Grenade(
          uniqueId: 'lan-send-alive-1',
          title: '待发送A1烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.4,
          yRatio: 0.4,
        );
        await isar.writeTxn(() async {
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(layer);
          map.layers.add(layer);
          await map.layers.save();
          await isar.grenades.put(gAlive);
          gAlive.layer.value = layer;
          await gAlive.layer.save();
        });
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      // 1) 验证传输期 LanSyncSendSection 模式、范围与选点控件禁用
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: LanSyncSendSection(
                isLoadingLocal: false,
                isScanningDevices: false,
                isSendingAll: true,
                isWaitingForApproval: false,
                sendProgress: 0.4,
                sendProgressLabel: '传输中',
                sendMode: LanSyncMode.full,
                sendScope: LanSendScope.grenades,
                selectedGrenadesCount: 1,
                scopeSummary: '按道具（1 个）',
                discoveredDevices: const [],
                onScanDevices: () {},
                onShowManualSendDialog: () {},
                onSendModeChanged: (_) {},
                onShowSendModeHelp: () {},
                onSendScopeChanged: (_) {},
                onPickMapForSend: () {},
                onPickGrenadesForSend: () {},
                onSendToHostPort: (_, __) {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      for (final chip
          in tester.widgetList<ChoiceChip>(find.byType(ChoiceChip))) {
        expect(chip.onSelected, isNull);
      }
      expect(
        tester
            .widget<OutlinedButton>(find.widgetWithText(OutlinedButton, '选择地图'))
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<OutlinedButton>(
              find.widgetWithText(OutlinedButton, '已选 1 个道具'),
            )
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<TextButton>(find.widgetWithText(TextButton, '手动输入'))
            .onPressed,
        isNull,
      );

      // 2) LanSyncScreen 选中道具后在库中删除它，发送时重查存活列表并提示请先选择道具
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
              home: LanSyncScreen(interfaceLister: _emptyTestInterfaces)),
        ),
      );
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
        if (find.text('选择道具').evaluate().isNotEmpty) break;
      }

      // 等待 initState 触发的探测提示 SnackBar 消散，避免遮挡或排队断言失败
      await tester.pump(const Duration(seconds: 2));

      await tester.ensureVisible(find.text('选择道具'));
      await tester.tap(find.text('选择道具'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byType(LanSyncGrenadePickerScreen), findsOneWidget);
      await tester.tap(find.text('待发送A1烟'));
      await tester.pump();
      await tester.tap(find.textContaining('确认选择'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('已选 1 个道具'), findsOneWidget);

      await tester.runAsync(() async {
        await isar.writeTxn(() async {
          await isar.grenades.delete(gAlive.id);
        });
      });

      await tester.ensureVisible(find.text('手动输入'));
      await tester.tap(find.text('手动输入'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      final fields = find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      );
      await tester.enterText(fields.at(0), '127.0.0.1');
      await tester.enterText(fields.at(1), '39527');
      await tester.tap(find.text('连接并发送'));
      await tester.pump();
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        if (find.text('请先选择道具').evaluate().isNotEmpty) break;
      }

      expect(find.text('请先选择道具'), findsOneWidget);
      expect(find.text('选择道具'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.takeException(), isNull);
    });

    test(
        'LanReceiveRequestRouter 在上传建文件前与写盘后检测到 _delegate.isDisposed 清理临时包并返回 503，真实 controller.dispose 清理在途收件',
        () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        SharedPreferences.setMockInitialValues({});
        final tempDir =
            await Directory.systemTemp.createTemp('gh_lan_dispose_race_');
        _mockTempPathProvider(tempDir);
        final dbDir = Directory(p.join(tempDir.path, 'db'))..createSync();
        final isar = await _openTestIsar(
          dbDir,
          'lan_race_${DateTime.now().microsecondsSinceEpoch}',
        );
        late final HttpServer server;
        final delegate = _RaceDisposingRouterDelegate(isar);
        final router = LanReceiveRequestRouter(delegate);
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        delegate.boundPort = server.port;
        server.listen(router.handleRequest);
        addTearDown(() async {
          await server.close(force: true);
          await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        final pkgBytes = utf8.encode('fake-cs2pkg-payload-for-race-test');
        final inboxDir = Directory(p.join(tempDir.path, 'lan_sync_inbox'));

        // 1) 在 _getInboxDir 之后（updateIncomingRequest 时）即已 disposed，应直接返回 503 且不创建临时文件
        delegate.disposeOnUpdateIncoming = true;
        delegate.disposeOnUpdateTask = false;
        delegate.isDisposed = false;
        delegate.requests['req_race_1'] = LanIncomingTransferRequest(
          id: 'req_race_1',
          fileName: 'race_before_create.cs2pkg',
          sizeBytes: pkgBytes.length,
          requestedAt: DateTime.now(),
          status: LanIncomingTransferRequestStatus.approved,
        );

        final client = HttpClient();
        try {
          final up1 = await client.post(
            InternetAddress.loopbackIPv4.address,
            server.port,
            LanReceiveRequestRouter.uploadPath,
          );
          up1.headers.set('x-transfer-request-id', 'req_race_1');
          up1.add(pkgBytes);
          final resp1 = await up1.close();
          final body1 = jsonDecode(await utf8.decodeStream(resp1)) as Map;
          expect(resp1.statusCode, HttpStatus.serviceUnavailable);
          expect(body1['error'], 'receiver_disposed');
          if (inboxDir.existsSync()) {
            expect(inboxDir.listSync(), isEmpty);
          }

          // 2) 写盘期间（updateTask 回调触发）才变成 disposed，关闭 sink 后应清理临时包文件并返回 503
          delegate.disposeOnUpdateIncoming = false;
          delegate.disposeOnUpdateTask = true;
          delegate.isDisposed = false;
          delegate.requests['req_race_2'] = LanIncomingTransferRequest(
            id: 'req_race_2',
            fileName: 'race_mid_stream.cs2pkg',
            sizeBytes: pkgBytes.length,
            requestedAt: DateTime.now(),
            status: LanIncomingTransferRequestStatus.approved,
          );

          final up2 = await client.post(
            InternetAddress.loopbackIPv4.address,
            server.port,
            LanReceiveRequestRouter.uploadPath,
          );
          up2.headers.set('x-transfer-request-id', 'req_race_2');
          up2.add(pkgBytes);
          final resp2 = await up2.close();
          final body2 = jsonDecode(await utf8.decodeStream(resp2)) as Map;
          expect(resp2.statusCode, HttpStatus.serviceUnavailable);
          expect(body2['error'], 'receiver_disposed');
          expect(delegate.createdTaskFilePaths, isNotEmpty);
          expect(
            File(delegate.createdTaskFilePaths.last).existsSync(),
            isFalse,
          );
        } finally {
          client.close(force: true);
        }

        // 3) 真实 LanSyncReceiveController 在上传流未完时直接 dispose 应清理临时包不残留
        final controller = LanSyncReceiveController(
          isar: isar,
          stableNodeId: 'receiver-race-real',
        );
        var ctrlDisposed = false;
        addTearDown(() {
          if (!ctrlDisposed) {
            ctrlDisposed = true;
            controller.dispose();
          }
        });
        await controller.start(preferredPort: 0);
        controller.setRequireAuthForUpload(false);
        final ctrlPort = controller.port!;

        final c2 = HttpClient();
        try {
          final rHttp = await c2.post(
            InternetAddress.loopbackIPv4.address,
            ctrlPort,
            controller.transferRequestPath,
          );
          rHttp.headers.contentType = ContentType.json;
          rHttp.write(jsonEncode({
            'fileName': 'mid_dispose.cs2pkg',
            'sizeBytes': 64,
            'senderName': 'Sender',
            'scopeSummary': '全部',
          }));
          final rResp = await rHttp.close();
          final rJson = jsonDecode(await utf8.decodeStream(rResp)) as Map;
          final rid = rJson['requestId'] as String;
          await controller.approveIncomingRequest(rid);

          final uReq = await c2.post(
            InternetAddress.loopbackIPv4.address,
            ctrlPort,
            controller.uploadPath,
          );
          uReq.headers.set('x-transfer-request-id', rid);
          uReq.add(utf8.encode('partial-chunk'));
          await uReq.flush();
          for (var i = 0; i < 40 && controller.tasks.isEmpty; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          expect(controller.tasks, isNotEmpty);
          final partialPath = controller.tasks.first.filePath;
          ctrlDisposed = true;
          controller.dispose();
          await Future<void>.delayed(const Duration(milliseconds: 50));
          expect(File(partialPath).existsSync(), isFalse);
        } finally {
          c2.close(force: true);
        }
      }, _DirectHttpOverrides());
    });

    test(
        'LanSyncReceiveController.dispose 保留 importing 与 imported 包文件并清理 receiving/pending/failed',
        () async {
      final dbDir =
          await Directory.systemTemp.createTemp('gh_lan_disp_keep_db_');
      final tmpDir =
          await Directory.systemTemp.createTemp('gh_lan_disp_keep_tmp_');
      final isar = await _openTestIsar(
        dbDir,
        'lan_disp_keep_${DateTime.now().microsecondsSinceEpoch}',
      );
      _mockTempPathProvider(tmpDir);
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await dbDir.exists()) {
          await dbDir.delete(recursive: true);
        }
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      });

      await HttpOverrides.runWithHttpOverrides(() async {
        final controller = LanSyncReceiveController(
          isar: isar,
          stableNodeId: 'receiver-dispose-keep',
        );
        controller.setRequireAuthForUpload(false);
        var disposed = false;
        addTearDown(() {
          if (!disposed) {
            disposed = true;
            controller.dispose();
          }
        });
        await controller.start(preferredPort: 0);
        final port = controller.port!;
        final client = HttpClient();
        addTearDown(() => client.close(force: true));

        Future<LanReceivedPackageTask> uploadTask(String fileName) async {
          final bytes = utf8.encode('payload-$fileName');
          final reqResp = await LanSyncTransferClient.requestTransfer(
            host: '127.0.0.1',
            port: port,
            fileName: fileName,
            sizeBytes: bytes.length,
          );
          expect(reqResp.ok, isTrue);
          await controller.approveIncomingRequest(reqResp.requestId);
          final req = await client.post(
            InternetAddress.loopbackIPv4.address,
            port,
            controller.uploadPath,
          );
          req.headers.set('x-transfer-request-id', reqResp.requestId);
          req.add(bytes);
          final resp = await req.close();
          await resp.drain<void>();
          expect(resp.statusCode, HttpStatus.ok);
          return controller.tasks.first;
        }

        final importingTask = await uploadTask('keep_importing.cs2pkg');
        final importedTask = await uploadTask('keep_imported.cs2pkg');
        final pendingTask = await uploadTask('drop_pending.cs2pkg');
        final failedTask = await uploadTask('drop_failed.cs2pkg');
        final receivingTask = await uploadTask('drop_receiving.cs2pkg');

        await controller.markTaskStatus(
          importingTask.id,
          LanReceiveTaskStatus.importing,
        );
        await controller.markTaskStatus(
          importedTask.id,
          LanReceiveTaskStatus.imported,
        );
        await controller.markTaskStatus(
          failedTask.id,
          LanReceiveTaskStatus.failed,
        );
        await controller.markTaskStatus(
          receivingTask.id,
          LanReceiveTaskStatus.receiving,
        );
        expect(pendingTask.status, LanReceiveTaskStatus.pending);

        for (final task in [
          importingTask,
          importedTask,
          pendingTask,
          failedTask,
          receivingTask,
        ]) {
          expect(File(task.filePath).existsSync(), isTrue);
        }

        disposed = true;
        controller.dispose();

        expect(File(importingTask.filePath).existsSync(), isTrue);
        expect(File(importedTask.filePath).existsSync(), isTrue);
        expect(File(pendingTask.filePath).existsSync(), isFalse);
        expect(File(failedTask.filePath).existsSync(), isFalse);
        expect(File(receivingTask.filePath).existsSync(), isFalse);
      }, _DirectHttpOverrides());
    });

    test(
        'LanReceiveRequestRouter writeJson 断连不泄露异常，且 pair/transfer/manifest 异步遇 isDisposed 返回 503',
        () async {
      final zoneErrors = <Object>[];
      await runZonedGuarded(() async {
        await HttpOverrides.runWithHttpOverrides(() async {
          final tempDir =
              await Directory.systemTemp.createTemp('gh_lan_router_race_');
          final isar = await _openTestIsar(
            tempDir,
            'lan_router_race_${DateTime.now().microsecondsSinceEpoch}',
          );
          final delegate = _RaceDisposingRouterDelegate(isar);
          final router = LanReceiveRequestRouter(delegate);

          final disconnectServer =
              await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          final raceServer =
              await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          delegate.boundPort = raceServer.port;
          raceServer.listen(router.handleRequest);
          addTearDown(() async {
            await disconnectServer.close(force: true);
            await raceServer.close(force: true);
            await isar.close(deleteFromDisk: true);
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });

          // 1) 客户端发请求后立即强拆连接，随后服务端调用 writeJson 写大数据响应应安全吞异常
          final writeDone = Completer<void>();
          final reqReceived = Completer<void>();
          disconnectServer.listen((req) async {
            if (!reqReceived.isCompleted) reqReceived.complete();
            await Future<void>.delayed(const Duration(milliseconds: 40));
            await router.writeJson(req.response, HttpStatus.ok, {
              'ok': true,
              'padding': List<String>.filled(2048, 'chunk').join(),
            });
            if (!writeDone.isCompleted) writeDone.complete();
          });
          final abortSock = await Socket.connect(
            InternetAddress.loopbackIPv4,
            disconnectServer.port,
          );
          abortSock.write(
            'GET /v1/health HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n',
          );
          await abortSock.flush();
          await reqReceived.future;
          abortSock.destroy();
          await writeDone.future;

          Future<String> sendSplitJsonAndReadResponse({
            required String path,
            required String firstHalf,
            required String secondHalf,
            required VoidCallback beforeSecondHalf,
          }) async {
            final fullBytes = utf8.encode('$firstHalf$secondHalf');
            final sock = await Socket.connect(
              InternetAddress.loopbackIPv4,
              raceServer.port,
            );
            try {
              sock.write(
                'POST $path HTTP/1.1\r\n'
                'Host: 127.0.0.1:${raceServer.port}\r\n'
                'Content-Type: application/json\r\n'
                'Content-Length: ${fullBytes.length}\r\n'
                'Connection: close\r\n\r\n',
              );
              sock.add(utf8.encode(firstHalf));
              await sock.flush();
              await Future<void>.delayed(const Duration(milliseconds: 25));
              beforeSecondHalf();
              sock.add(utf8.encode(secondHalf));
              await sock.flush();
              final raw = await utf8.decodeStream(sock);
              return raw;
            } finally {
              sock.destroy();
            }
          }

          // 2) pairPath 与 transferRequestPath 在读取请求体异步期间发生 dispose 返回 503
          delegate.isDisposed = false;
          final pairResp = await sendSplitJsonAndReadResponse(
            path: LanReceiveRequestRouter.pairPath,
            firstHalf: '{"pairCode":"123456"',
            secondHalf: ',"peerId":"peer-1","deviceName":"D1"}',
            beforeSecondHalf: () => delegate.isDisposed = true,
          );
          expect(pairResp, contains('503'));
          expect(pairResp, contains('receiver_disposed'));

          delegate.isDisposed = false;
          final transferResp = await sendSplitJsonAndReadResponse(
            path: LanReceiveRequestRouter.transferRequestPath,
            firstHalf: '{"fileName":"test.cs2pkg"',
            secondHalf: ',"sizeBytes":128}',
            beforeSecondHalf: () => delegate.isDisposed = true,
          );
          expect(transferResp, contains('503'));
          expect(transferResp, contains('receiver_disposed'));

          // 3) transferManifestPath 在请求体读取期间及 buildLanSyncManifest 之后发生 dispose 均返回 503
          delegate.isDisposed = false;
          final manifestResp1 = await sendSplitJsonAndReadResponse(
            path: LanReceiveRequestRouter.transferManifestPath,
            firstHalf: '{"manifestSchemaVersion":',
            secondHalf: '1,"scopeMapKeys":[]}',
            beforeSecondHalf: () => delegate.isDisposed = true,
          );
          expect(manifestResp1, contains('503'));
          expect(manifestResp1, contains('receiver_disposed'));

          delegate.resetIsDisposedCheckSchedule(checksBeforeDispose: 2);
          final client = HttpClient();
          try {
            final req = await client.post(
              InternetAddress.loopbackIPv4.address,
              raceServer.port,
              LanReceiveRequestRouter.transferManifestPath,
            );
            req.headers.contentType = ContentType.json;
            req.write(jsonEncode({
              'manifestSchemaVersion': 1,
              'scopeMapKeys': const <String>[],
            }));
            final resp = await req.close();
            final body = jsonDecode(await utf8.decodeStream(resp)) as Map;
            expect(resp.statusCode, HttpStatus.serviceUnavailable);
            expect(body['error'], 'receiver_disposed');
          } finally {
            client.close(force: true);
          }
        }, _DirectHttpOverrides());
      }, (error, stack) {
        zoneErrors.add(error);
      });
      expect(zoneErrors, isEmpty);
    });

    testWidgets('LanSyncScreen 增量同步远端仅持A时完整携带A->B->C与X->Y->删Y链式墓碑且远端导入无僵尸',
        (tester) async {
      late Directory dbDirA;
      late Directory dbDirB;
      late Directory tmpDir;
      late Isar isarA;
      late Isar isarB;
      await tester.runAsync(() async {
        dbDirA = await Directory.systemTemp.createTemp('gh_lan_chain_a_');
        dbDirB = await Directory.systemTemp.createTemp('gh_lan_chain_b_');
        tmpDir = await Directory.systemTemp.createTemp('gh_lan_chain_tmp_');
        isarA = await _openTestIsar(
          dbDirA,
          'lan_chain_a_${DateTime.now().microsecondsSinceEpoch}',
        );
        isarB = await _openTestIsar(
          dbDirB,
          'lan_chain_b_${DateTime.now().microsecondsSinceEpoch}',
        );
      });
      _mockTempPathProvider(tmpDir);
      addTearDown(() async {
        await tester.runAsync(() async {
          await isarA.close();
          await isarB.close();
          if (await dbDirA.exists()) {
            await dbDirA.delete(recursive: true);
          }
          if (await dbDirB.exists()) {
            await dbDirB.delete(recursive: true);
          }
          if (await tmpDir.exists()) {
            await tmpDir.delete(recursive: true);
          }
        });
      });

      final t0 = DateTime(2026, 11, 25, 10, 0).millisecondsSinceEpoch;
      final t1 = DateTime(2026, 11, 25, 10, 5).millisecondsSinceEpoch;
      final t1B = t1 + 1000;
      final t2 = DateTime(2026, 11, 25, 10, 10).millisecondsSinceEpoch;
      final t2B = t2 + 1000;

      await tester.runAsync(() async {
        final mapA1 = GameMap(name: 'MapA', backgroundPath: '');
        final layerA1 = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final mapB1 = GameMap(name: 'MapB', backgroundPath: '');
        final layerB1 = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isarA.writeTxn(() async {
          await isarA.gameMaps.putAll([mapA1, mapB1]);
          await isarA.mapLayers.putAll([layerA1, layerB1]);
          layerA1.map.value = mapA1;
          layerB1.map.value = mapB1;
          await layerA1.map.save();
          await layerB1.map.save();
          mapA1.layers.add(layerA1);
          mapB1.layers.add(layerB1);
          await mapA1.layers.save();
          await mapB1.layers.save();

          await isarA.favoriteFolders.put(
            FavoriteFolder(
              mapId: mapA1.id,
              name: 'C',
              nameKey: 'c',
              sortOrder: 1,
              created: DateTime.fromMillisecondsSinceEpoch(t0),
              updated: DateTime.fromMillisecondsSinceEpoch(t2),
            ),
          );
        });

        await LanSyncLocalStore().upsertEntityTombstones([
          LanSyncEntityTombstoneEntry(
            entityType: LanSyncEntityTombstoneType.favoriteFolder,
            entityKey:
                buildFavoriteFolderTombstoneKey(mapName: 'MapA', nameKey: 'a'),
            mapName: 'MapA',
            deletedAt: t1,
            payload: const {
              'nameKey': 'a',
              'renamedToNameKey': 'b',
              'renamedToName': 'B',
            },
          ),
          LanSyncEntityTombstoneEntry(
            entityType: LanSyncEntityTombstoneType.favoriteFolder,
            entityKey:
                buildFavoriteFolderTombstoneKey(mapName: 'MapA', nameKey: 'b'),
            mapName: 'MapA',
            deletedAt: t2,
            payload: const {
              'nameKey': 'b',
              'renamedToNameKey': 'c',
              'renamedToName': 'C',
            },
          ),
          LanSyncEntityTombstoneEntry(
            entityType: LanSyncEntityTombstoneType.favoriteFolder,
            entityKey:
                buildFavoriteFolderTombstoneKey(mapName: 'MapB', nameKey: 'x'),
            mapName: 'MapB',
            deletedAt: t1B,
            payload: const {
              'nameKey': 'x',
              'renamedToNameKey': 'y',
              'renamedToName': 'Y',
            },
          ),
          LanSyncEntityTombstoneEntry(
            entityType: LanSyncEntityTombstoneType.favoriteFolder,
            entityKey:
                buildFavoriteFolderTombstoneKey(mapName: 'MapB', nameKey: 'y'),
            mapName: 'MapB',
            deletedAt: t2B,
            payload: const {
              'nameKey': 'y',
              'deleteStrategy': 'moveToDefault',
            },
          ),
        ]);

        // 远端库 B 仅持有起点夹 A 与 X 及其挂载的道具
        final mapA2 = GameMap(name: 'MapA', backgroundPath: '');
        final layerA2 = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final mapB2 = GameMap(name: 'MapB', backgroundPath: '');
        final layerB2 = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final remoteA = FavoriteFolder(
          mapId: mapA2.id,
          name: 'A',
          nameKey: 'a',
          created: DateTime.fromMillisecondsSinceEpoch(t0),
          updated: DateTime.fromMillisecondsSinceEpoch(t0),
        );
        final remoteX = FavoriteFolder(
          mapId: mapB2.id,
          name: 'X',
          nameKey: 'x',
          created: DateTime.fromMillisecondsSinceEpoch(t0),
          updated: DateTime.fromMillisecondsSinceEpoch(t0),
        );
        await isarB.writeTxn(() async {
          await isarB.gameMaps.putAll([mapA2, mapB2]);
          await isarB.mapLayers.putAll([layerA2, layerB2]);
          layerA2.map.value = mapA2;
          layerB2.map.value = mapB2;
          await layerA2.map.save();
          await layerB2.map.save();
          mapA2.layers.add(layerA2);
          mapB2.layers.add(layerB2);
          await mapA2.layers.save();
          await mapB2.layers.save();

          remoteA.mapId = mapA2.id;
          remoteX.mapId = mapB2.id;
          await isarB.favoriteFolders.putAll([remoteA, remoteX]);

          final ga = Grenade(
            title: 'A线道具',
            type: GrenadeType.smoke,
            xRatio: 0.3,
            yRatio: 0.3,
            isFavorite: true,
            uniqueId: 'chain-ga',
            created: DateTime.fromMillisecondsSinceEpoch(t0),
            updated: DateTime.fromMillisecondsSinceEpoch(t0),
          )..favoriteFolderId = remoteA.id;
          final gx = Grenade(
            title: 'X线道具',
            type: GrenadeType.flash,
            xRatio: 0.4,
            yRatio: 0.4,
            isFavorite: true,
            uniqueId: 'chain-gx',
            created: DateTime.fromMillisecondsSinceEpoch(t0),
            updated: DateTime.fromMillisecondsSinceEpoch(t0),
          )..favoriteFolderId = remoteX.id;
          await isarB.grenades.putAll([ga, gx]);
          ga.layer.value = layerA2;
          gx.layer.value = layerB2;
          await ga.layer.save();
          await gx.layer.save();
        });
      });

      await HttpOverrides.runWithHttpOverrides(() async {
        List<int>? uploadedBytes;
        final uploadedDone = Completer<void>();
        final server = await tester.runAsync(
          () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
        );
        addTearDown(() async {
          await tester.runAsync(() => server!.close(force: true));
        });

        server!.listen((req) async {
          if (req.uri.path == '/v1/transfer/manifest') {
            await req.drain<void>();
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'ok': true,
                'manifestSchemaVersion': 1,
                'generatedAtMs': DateTime.now().millisecondsSinceEpoch,
                'grenadesByMap': const {},
                'entitiesByType': {
                  'tag': const {},
                  'area': const {},
                  'map': const {},
                  'impactGroup': const {},
                  'favoriteFolder': {
                    buildFavoriteFolderTombstoneKey(
                      mapName: 'MapA',
                      nameKey: 'a',
                    ): {
                      'digest': 'remote-folder-a',
                      'updatedAtMs': t0,
                      'mapName': 'MapA',
                    },
                    buildFavoriteFolderTombstoneKey(
                      mapName: 'MapB',
                      nameKey: 'x',
                    ): {
                      'digest': 'remote-folder-x',
                      'updatedAtMs': t0,
                      'mapName': 'MapB',
                    },
                  },
                },
              }),
            );
            await req.response.close();
            return;
          }
          if (req.uri.path == '/v1/transfer/request') {
            await req.drain<void>();
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'ok': true,
                'requestId': 'req-chain-1',
                'status': 'pending',
              }),
            );
            await req.response.close();
            return;
          }
          if (req.uri.path == '/v1/transfer/request_status') {
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'ok': true,
                'requestId': 'req-chain-1',
                'status': uploadedDone.isCompleted ? 'imported' : 'approved',
              }),
            );
            await req.response.close();
            return;
          }
          if (req.uri.path == '/v1/transfer/package') {
            final bytes = <int>[];
            await for (final chunk in req) {
              bytes.addAll(chunk);
            }
            uploadedBytes = bytes;
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({'ok': true, 'syncEnvelopeId': 'env-chain-1'}),
            );
            await req.response.close();
            if (!uploadedDone.isCompleted) {
              uploadedDone.complete();
            }
            return;
          }
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
        });

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isarA)],
            child: MaterialApp(
                home: LanSyncScreen(interfaceLister: _emptyTestInterfaces)),
          ),
        );
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 100));
          if (find.text('增量').evaluate().isNotEmpty &&
              find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
            final ss = tester.widget<LanSyncSendSection>(
              find.byType(LanSyncSendSection),
            );
            if (!ss.isLoadingLocal && !ss.isScanningDevices) break;
          }
        }
        await tester.ensureVisible(find.text('增量'));
        await tester.tap(find.text('增量'));
        await tester.pump();

        final sendSection = tester.widget<LanSyncSendSection>(
          find.byType(LanSyncSendSection),
        );
        sendSection.onSendToHostPort('127.0.0.1', server.port);
        await tester.pump();

        for (var i = 0; i < 360 && !uploadedDone.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 200));
        }

        expect(uploadedDone.isCompleted, isTrue);
        final pkgFile = File(p.join(tmpDir.path, 'uploaded_chain.cs2pkg'))
          ..writeAsBytesSync(uploadedBytes!);
        await tester.runAsync(() async {
          final remoteService = DataService(isarB);
          final preview = await remoteService.previewPackage(
            pkgFile.path,
            mode: ImportPackageMode.lanSync,
          );
          expect(preview, isNotNull);
          final tombs = preview!.entityTombstones;
          expect(
            tombs.map((e) => e.entityKey).toList(),
            equals([
              buildFavoriteFolderTombstoneKey(mapName: 'MapA', nameKey: 'a'),
              buildFavoriteFolderTombstoneKey(mapName: 'MapB', nameKey: 'x'),
              buildFavoriteFolderTombstoneKey(mapName: 'MapA', nameKey: 'b'),
              buildFavoriteFolderTombstoneKey(mapName: 'MapB', nameKey: 'y'),
            ]),
          );

          await remoteService.importFromPreview(
            preview,
            const {},
            mode: ImportPackageMode.lanSync,
          );

          final mapA2 =
              await isarB.gameMaps.filter().nameEqualTo('MapA').findFirst();
          final mapB2 =
              await isarB.gameMaps.filter().nameEqualTo('MapB').findFirst();
          final foldersA = await isarB.favoriteFolders
              .filter()
              .mapIdEqualTo(mapA2!.id)
              .findAll();
          expect(foldersA.map((f) => f.nameKey).toList(), equals(['c']));
          final ga = await isarB.grenades
              .filter()
              .uniqueIdEqualTo('chain-ga')
              .findFirst();
          expect(ga!.favoriteFolderId, foldersA.single.id);

          final foldersB = await isarB.favoriteFolders
              .filter()
              .mapIdEqualTo(mapB2!.id)
              .findAll();
          expect(foldersB.any((f) => f.nameKey == 'x' || f.nameKey == 'y'),
              isFalse);
          final defaultB = foldersB
              .where((f) => f.name == FavoriteFolderService.defaultFolderName)
              .single;
          final gx = await isarB.grenades
              .filter()
              .uniqueIdEqualTo('chain-gx')
              .findFirst();
          expect(gx!.favoriteFolderId, defaultB.id);
        });

        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 200));
          final currentSection = tester.widget<LanSyncSendSection>(
            find.byType(LanSyncSendSection),
          );
          if (!currentSection.isSendingAll &&
              !currentSection.isScanningDevices) {
            break;
          }
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
        expect(tester.takeException(), isNull);
      }, _DirectHttpOverrides());
    });

    testWidgets('增量同步下游收藏夹改名链遇到远端同毫秒或较新本地夹时停止下发下游墓碑且不误删误改远端夹', (tester) async {
      final dbDirA =
          Directory.systemTemp.createTempSync('gh_lan_chain_stop_a_');
      final dbDirB =
          Directory.systemTemp.createTempSync('gh_lan_chain_stop_b_');
      final tmpDir =
          Directory.systemTemp.createTempSync('gh_lan_chain_remote_tmp_');
      _mockTempPathProvider(tmpDir);
      late Isar isarA;
      late Isar isarB;
      await tester.runAsync(() async {
        final ts = DateTime.now().microsecondsSinceEpoch;
        isarA = await _openTestIsar(dbDirA, 'chain_stop_a_$ts');
        isarB = await _openTestIsar(dbDirB, 'chain_stop_b_$ts');
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          await isarA.close();
          await isarB.close();
          if (await dbDirA.exists()) {
            await dbDirA.delete(recursive: true);
          }
          if (await dbDirB.exists()) {
            await dbDirB.delete(recursive: true);
          }
          if (await tmpDir.exists()) {
            await tmpDir.delete(recursive: true);
          }
        });
      });

      final t0 = DateTime(2026, 11, 25, 10, 0).millisecondsSinceEpoch;
      final t1 = DateTime(2026, 11, 25, 10, 5).millisecondsSinceEpoch;
      final t2 = DateTime(2026, 11, 25, 10, 10).millisecondsSinceEpoch;
      final t3 = DateTime(2026, 11, 25, 10, 15).millisecondsSinceEpoch;

      await tester.runAsync(() async {
        final mapA1 = GameMap(name: 'MapA', backgroundPath: '');
        final layerA1 = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final mapB1 = GameMap(name: 'MapB', backgroundPath: '');
        final layerB1 = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isarA.writeTxn(() async {
          await isarA.gameMaps.putAll([mapA1, mapB1]);
          await isarA.mapLayers.putAll([layerA1, layerB1]);
          layerA1.map.value = mapA1;
          layerB1.map.value = mapB1;
          await layerA1.map.save();
          await layerB1.map.save();
          mapA1.layers.add(layerA1);
          mapB1.layers.add(layerB1);
          await mapA1.layers.save();
          await mapB1.layers.save();

          await isarA.favoriteFolders.putAll([
            FavoriteFolder(
              mapId: mapA1.id,
              name: 'C',
              nameKey: 'c',
              sortOrder: 1,
              created: DateTime.fromMillisecondsSinceEpoch(t0),
              updated: DateTime.fromMillisecondsSinceEpoch(t2),
            ),
            FavoriteFolder(
              mapId: mapB1.id,
              name: 'Q',
              nameKey: 'q',
              sortOrder: 1,
              created: DateTime.fromMillisecondsSinceEpoch(t0),
              updated: DateTime.fromMillisecondsSinceEpoch(t2),
            ),
            FavoriteFolder(
              mapId: mapB1.id,
              name: 'S',
              nameKey: 's',
              sortOrder: 2,
              created: DateTime.fromMillisecondsSinceEpoch(t0),
              updated: DateTime.fromMillisecondsSinceEpoch(t3),
            ),
          ]);
        });

        await LanSyncLocalStore().upsertEntityTombstones([
          LanSyncEntityTombstoneEntry(
            entityType: LanSyncEntityTombstoneType.favoriteFolder,
            entityKey:
                buildFavoriteFolderTombstoneKey(mapName: 'MapA', nameKey: 'a'),
            mapName: 'MapA',
            deletedAt: t1,
            payload: const {
              'nameKey': 'a',
              'renamedToNameKey': 'b',
              'renamedToName': 'B',
            },
          ),
          LanSyncEntityTombstoneEntry(
            entityType: LanSyncEntityTombstoneType.favoriteFolder,
            entityKey:
                buildFavoriteFolderTombstoneKey(mapName: 'MapA', nameKey: 'b'),
            mapName: 'MapA',
            deletedAt: t2,
            payload: const {
              'nameKey': 'b',
              'renamedToNameKey': 'c',
              'renamedToName': 'C',
            },
          ),
          LanSyncEntityTombstoneEntry(
            entityType: LanSyncEntityTombstoneType.favoriteFolder,
            entityKey:
                buildFavoriteFolderTombstoneKey(mapName: 'MapB', nameKey: 'p'),
            mapName: 'MapB',
            deletedAt: t1,
            payload: const {
              'nameKey': 'p',
              'renamedToNameKey': 'q',
              'renamedToName': 'Q',
            },
          ),
          LanSyncEntityTombstoneEntry(
            entityType: LanSyncEntityTombstoneType.favoriteFolder,
            entityKey:
                buildFavoriteFolderTombstoneKey(mapName: 'MapB', nameKey: 'q'),
            mapName: 'MapB',
            deletedAt: t2,
            payload: const {
              'nameKey': 'q',
              'renamedToNameKey': 'r',
              'renamedToName': 'R',
            },
          ),
          LanSyncEntityTombstoneEntry(
            entityType: LanSyncEntityTombstoneType.favoriteFolder,
            entityKey:
                buildFavoriteFolderTombstoneKey(mapName: 'MapB', nameKey: 'r'),
            mapName: 'MapB',
            deletedAt: t3,
            payload: const {
              'nameKey': 'r',
              'renamedToNameKey': 's',
              'renamedToName': 'S',
            },
          ),
        ]);

        // 远端库 B 持有起点 A/P，以及同毫秒 B (t2 == deletedAt) 和较新 R (t3 + 1000 > deletedAt)
        final mapA2 = GameMap(name: 'MapA', backgroundPath: '');
        final layerA2 = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final mapB2 = GameMap(name: 'MapB', backgroundPath: '');
        final layerB2 = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final remoteA = FavoriteFolder(
          mapId: 0,
          name: 'A',
          nameKey: 'a',
          created: DateTime.fromMillisecondsSinceEpoch(t0),
          updated: DateTime.fromMillisecondsSinceEpoch(t0),
        );
        final remoteB = FavoriteFolder(
          mapId: 0,
          name: 'B',
          nameKey: 'b',
          created: DateTime.fromMillisecondsSinceEpoch(t0),
          updated: DateTime.fromMillisecondsSinceEpoch(t2),
        );
        final remoteP = FavoriteFolder(
          mapId: 0,
          name: 'P',
          nameKey: 'p',
          created: DateTime.fromMillisecondsSinceEpoch(t0),
          updated: DateTime.fromMillisecondsSinceEpoch(t0),
        );
        final remoteR = FavoriteFolder(
          mapId: 0,
          name: 'R',
          nameKey: 'r',
          created: DateTime.fromMillisecondsSinceEpoch(t0),
          updated: DateTime.fromMillisecondsSinceEpoch(t3 + 1000),
        );
        await isarB.writeTxn(() async {
          await isarB.gameMaps.putAll([mapA2, mapB2]);
          await isarB.mapLayers.putAll([layerA2, layerB2]);
          layerA2.map.value = mapA2;
          layerB2.map.value = mapB2;
          await layerA2.map.save();
          await layerB2.map.save();
          mapA2.layers.add(layerA2);
          mapB2.layers.add(layerB2);
          await mapA2.layers.save();
          await mapB2.layers.save();

          remoteA.mapId = mapA2.id;
          remoteB.mapId = mapA2.id;
          remoteP.mapId = mapB2.id;
          remoteR.mapId = mapB2.id;
          await isarB.favoriteFolders
              .putAll([remoteA, remoteB, remoteP, remoteR]);

          final gb = Grenade(
            title: 'B夹道具',
            type: GrenadeType.smoke,
            xRatio: 0.3,
            yRatio: 0.3,
            isFavorite: true,
            uniqueId: 'stop-gb',
            created: DateTime.fromMillisecondsSinceEpoch(t0),
            updated: DateTime.fromMillisecondsSinceEpoch(t2),
          )..favoriteFolderId = remoteB.id;
          final gr = Grenade(
            title: 'R夹道具',
            type: GrenadeType.flash,
            xRatio: 0.4,
            yRatio: 0.4,
            isFavorite: true,
            uniqueId: 'stop-gr',
            created: DateTime.fromMillisecondsSinceEpoch(t0),
            updated: DateTime.fromMillisecondsSinceEpoch(t3 + 1000),
          )..favoriteFolderId = remoteR.id;
          await isarB.grenades.putAll([gb, gr]);
          gb.layer.value = layerA2;
          gr.layer.value = layerB2;
          await gb.layer.save();
          await gr.layer.save();
        });
      });

      await HttpOverrides.runWithHttpOverrides(() async {
        List<int>? uploadedBytes;
        final uploadedDone = Completer<void>();
        final server = await tester.runAsync(
          () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
        );
        addTearDown(() async {
          await tester.runAsync(() => server!.close(force: true));
        });

        server!.listen((req) async {
          if (req.uri.path == '/v1/transfer/manifest') {
            await req.drain<void>();
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'ok': true,
                'manifestSchemaVersion': 1,
                'generatedAtMs': DateTime.now().millisecondsSinceEpoch,
                'grenadesByMap': const {},
                'entitiesByType': {
                  'tag': const {},
                  'area': const {},
                  'map': const {},
                  'impactGroup': const {},
                  'favoriteFolder': {
                    buildFavoriteFolderTombstoneKey(
                      mapName: 'MapA',
                      nameKey: 'a',
                    ): {
                      'digest': 'remote-a',
                      'updatedAtMs': t0,
                      'mapName': 'MapA',
                    },
                    buildFavoriteFolderTombstoneKey(
                      mapName: 'MapA',
                      nameKey: 'b',
                    ): {
                      'digest': 'remote-b',
                      'updatedAtMs': t2,
                      'mapName': 'MapA',
                    },
                    buildFavoriteFolderTombstoneKey(
                      mapName: 'MapB',
                      nameKey: 'p',
                    ): {
                      'digest': 'remote-p',
                      'updatedAtMs': t0,
                      'mapName': 'MapB',
                    },
                    buildFavoriteFolderTombstoneKey(
                      mapName: 'MapB',
                      nameKey: 'r',
                    ): {
                      'digest': 'remote-r',
                      'updatedAtMs': t3 + 1000,
                      'mapName': 'MapB',
                    },
                  },
                },
              }),
            );
            await req.response.close();
            return;
          }
          if (req.uri.path == '/v1/transfer/request') {
            await req.drain<void>();
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'ok': true,
                'requestId': 'req-chain-stop-1',
                'status': 'pending',
              }),
            );
            await req.response.close();
            return;
          }
          if (req.uri.path == '/v1/transfer/request_status') {
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'ok': true,
                'requestId': 'req-chain-stop-1',
                'status': uploadedDone.isCompleted ? 'imported' : 'approved',
              }),
            );
            await req.response.close();
            return;
          }
          if (req.uri.path == '/v1/transfer/package') {
            final bytes = <int>[];
            await for (final chunk in req) {
              bytes.addAll(chunk);
            }
            uploadedBytes = bytes;
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({'ok': true, 'syncEnvelopeId': 'env-chain-stop-1'}),
            );
            await req.response.close();
            if (!uploadedDone.isCompleted) {
              uploadedDone.complete();
            }
            return;
          }
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
        });

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isarA)],
            child: MaterialApp(
                home: LanSyncScreen(interfaceLister: _emptyTestInterfaces)),
          ),
        );
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 100));
          if (find.text('增量').evaluate().isNotEmpty &&
              find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
            final ss = tester.widget<LanSyncSendSection>(
              find.byType(LanSyncSendSection),
            );
            if (!ss.isLoadingLocal && !ss.isScanningDevices) break;
          }
        }
        await tester.ensureVisible(find.text('增量'));
        await tester.tap(find.text('增量'));
        await tester.pump();

        final sendSection = tester.widget<LanSyncSendSection>(
          find.byType(LanSyncSendSection),
        );
        sendSection.onSendToHostPort('127.0.0.1', server.port);
        await tester.pump();

        for (var i = 0; i < 360 && !uploadedDone.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 200));
        }

        expect(uploadedDone.isCompleted, isTrue);
        final pkgFile = File(p.join(tmpDir.path, 'uploaded_chain_stop.cs2pkg'))
          ..writeAsBytesSync(uploadedBytes!);
        await tester.runAsync(() async {
          final remoteService = DataService(isarB);
          final preview = await remoteService.previewPackage(
            pkgFile.path,
            mode: ImportPackageMode.lanSync,
          );
          expect(preview, isNotNull);
          final tombs = preview!.entityTombstones;
          expect(
            tombs.map((e) => e.entityKey).toSet(),
            equals({
              buildFavoriteFolderTombstoneKey(mapName: 'MapA', nameKey: 'a'),
              buildFavoriteFolderTombstoneKey(mapName: 'MapB', nameKey: 'p'),
            }),
          );

          await remoteService.importFromPreview(
            preview,
            const {},
            mode: ImportPackageMode.lanSync,
          );

          final mapA2 =
              await isarB.gameMaps.filter().nameEqualTo('MapA').findFirst();
          final mapB2 =
              await isarB.gameMaps.filter().nameEqualTo('MapB').findFirst();
          final foldersA = await isarB.favoriteFolders
              .filter()
              .mapIdEqualTo(mapA2!.id)
              .findAll();
          expect(foldersA.any((f) => f.nameKey == 'b'), isTrue);
          expect(foldersA.any((f) => f.nameKey == 'a'), isFalse);
          final folderB = foldersA.firstWhere((f) => f.nameKey == 'b');
          final gb = await isarB.grenades
              .filter()
              .uniqueIdEqualTo('stop-gb')
              .findFirst();
          expect(gb!.favoriteFolderId, folderB.id);

          final foldersB = await isarB.favoriteFolders
              .filter()
              .mapIdEqualTo(mapB2!.id)
              .findAll();
          expect(foldersB.any((f) => f.nameKey == 'r'), isTrue);
          final folderR = foldersB.firstWhere((f) => f.nameKey == 'r');
          final gr = await isarB.grenades
              .filter()
              .uniqueIdEqualTo('stop-gr')
              .findFirst();
          expect(gr!.favoriteFolderId, folderR.id);
        });

        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 200));
          final currentSection = tester.widget<LanSyncSendSection>(
            find.byType(LanSyncSendSection),
          );
          if (!currentSection.isSendingAll &&
              !currentSection.isScanningDevices) {
            break;
          }
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
        expect(tester.takeException(), isNull);
      }, _DirectHttpOverrides());
    });

    testWidgets(
        'LanSyncScreen._importTaskSilently 在异步 _ensureImportFileExists 窗口期退页卸载不抛 StateError 也不写入虚假失败历史',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final dbDir =
          Directory.systemTemp.createTempSync('gh_lan_silent_disp_db_');
      final tmpDir =
          Directory.systemTemp.createTempSync('gh_lan_silent_disp_tmp_');
      _mockTempPathProvider(tmpDir);
      late Isar isar;
      late List<int> pkgBytes;
      await tester.runAsync(() async {
        isar = await _openTestIsar(
          dbDir,
          'silent_disp_${DateTime.now().microsecondsSinceEpoch}',
        );
        await LanSyncLocalStore().saveReceiveSilentImportEnabled(true);
        final pkgPath = p.join(tmpDir.path, 'silent_dispose_pkg.cs2pkg');
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        await packageFilesInIsolate(
          PackageParams(
            exportDirPath: p.join(tmpDir.path, 'stage_silent_disp'),
            zipPath: pkgPath,
            jsonData: jsonEncode({
              'schemaVersion': lanSyncSchemaVersion,
              'packageType': packageTypeLanSync,
              'grenades': [
                {
                  'uniqueId': 'silent-disp-g1',
                  'title': '静默测试烟',
                  'type': GrenadeType.smoke,
                  'team': TeamType.t,
                  'mapName': 'Mirage',
                  'layerName': 'Default',
                  'x': 0.5,
                  'y': 0.5,
                  'createdAt': nowMs,
                  'updatedAt': nowMs,
                  'steps': const [],
                },
              ],
            }),
            filesToCopy: const [],
            schemaVersion: lanSyncSchemaVersion,
            packageType: packageTypeLanSync,
          ),
        );
        pkgBytes = await File(pkgPath).readAsBytes();
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          await isar.close(deleteFromDisk: true);
          if (await dbDir.exists()) {
            await dbDir.delete(recursive: true);
          }
          if (await tmpDir.exists()) {
            await tmpDir.delete(recursive: true);
          }
        });
      });

      await HttpOverrides.runWithHttpOverrides(() async {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
                home: LanSyncScreen(interfaceLister: _emptyTestInterfaces)),
          ),
        );
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 200));
          if (find.byType(LanSyncReceiveSection).evaluate().isNotEmpty &&
              find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
            final rs = tester.widget<LanSyncReceiveSection>(
              find.byType(LanSyncReceiveSection),
            );
            final ss = tester.widget<LanSyncSendSection>(
              find.byType(LanSyncSendSection),
            );
            if (rs.silentImportEnabled && !ss.isScanningDevices) break;
          }
        }

        final receiveSectionBefore = tester.widget<LanSyncReceiveSection>(
          find.byType(LanSyncReceiveSection),
        );
        expect(receiveSectionBefore.silentImportEnabled, isTrue);
        final controller = receiveSectionBefore.receiveController;
        await tester.runAsync(() => controller.start(preferredPort: 0));
        await tester.pump();
        expect(controller.isRunning, isTrue);
        controller.setRequireAuthForUpload(false);
        final port = controller.port!;

        // 盖上占位页阻止接收包后 addPostFrameCallback 自动消费任务，便于精准在窗口期触发并退页
        final nav = Navigator.of(tester.element(find.byType(LanSyncScreen)));
        unawaited(
          nav.push<void>(
            MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('占位路由')),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        await tester.runAsync(() async {
          final client = HttpClient();
          try {
            final reqResp = await LanSyncTransferClient.requestTransfer(
              host: '127.0.0.1',
              port: port,
              fileName: 'silent_dispose_pkg.cs2pkg',
              sizeBytes: pkgBytes.length,
            );
            expect(reqResp.ok, isTrue);
            await controller.approveIncomingRequest(reqResp.requestId);
            final uploadReq = await client.post(
              InternetAddress.loopbackIPv4.address,
              port,
              controller.uploadPath,
            );
            uploadReq.persistentConnection = false;
            uploadReq.contentLength = pkgBytes.length;
            uploadReq.headers.set('x-transfer-request-id', reqResp.requestId);
            uploadReq.add(pkgBytes);
            final uploadResp = await uploadReq.close();
            await uploadResp.drain<void>();
            expect(uploadResp.statusCode, HttpStatus.ok);
          } finally {
            client.close(force: true);
          }
        });

        nav.pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        final receiveSection = tester.widget<LanSyncReceiveSection>(
          find.byType(LanSyncReceiveSection),
        );
        final pendingTask = controller.tasks
            .firstWhere((e) => e.status == LanReceiveTaskStatus.pending);
        receiveSection.onImportPendingTask!(pendingTask);

        // 紧接着在 _ensureImportFileExists 异步窗口期立即卸载 LanSyncScreen
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 250)),
        );
        for (var i = 0; i < 40; i++) {
          await tester.pump(const Duration(milliseconds: 500));
        }
        expect(tester.takeException(), isNull);

        await tester.runAsync(() async {
          final history = await LanSyncLocalStore().loadHistory();
          expect(
            history.any((item) => item.title == '静默导入失败'),
            isFalse,
          );
        });
      }, _DirectHttpOverrides());
    });
  });

  group('第十一轮局域网增量地图子集兼容、任务移除竞态与纯删除墓碑放行回归', () {
    testWidgets('自定义地图接收端多出楼层时增量同步跳过重复上传，仅楼层摘要变更或缺失时触发发送', (tester) async {
      tester.view.physicalSize = const Size(1280, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final dbDir = Directory.systemTemp.createTempSync('gh_lan_map_sub_db_');
      final tmpDir = Directory.systemTemp.createTempSync('gh_lan_map_sub_tmp_');
      _mockTempPathProvider(tmpDir);
      late Isar isar;
      await tester.runAsync(() async {
        isar = await _openTestIsar(
          dbDir,
          'map_sub_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'CustomArena', backgroundPath: '');
        final floor1 = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
        await isar.writeTxn(() async {
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(floor1);
          floor1.map.value = map;
          await floor1.map.save();
          map.layers.add(floor1);
          await map.layers.save();
        });
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          await isar.close(deleteFromDisk: true);
          if (await dbDir.exists()) {
            await dbDir.delete(recursive: true);
          }
          if (await tmpDir.exists()) {
            await tmpDir.delete(recursive: true);
          }
        });
      });

      final localManifest = await tester.runAsync(
        () => DataService(isar).buildLanSyncManifest(
          mapKeys: {normalizeMapNameKey('CustomArena')},
        ),
      );
      final localMapItem = localManifest!.maps['CustomArena'];
      expect(localMapItem, isNotNull);
      expect(localMapItem!.meta, isNotNull);
      expect(localMapItem.toManifestJson()['meta'], isNotNull);

      await HttpOverrides.runWithHttpOverrides(() async {
        var remoteLayers = <Map<String, dynamic>>[
          {'name': 'upper', 'sortOrder': 0, 'assetDigest': ''},
          {'name': 'Lower', 'sortOrder': 1, 'assetDigest': ''},
        ];
        var requestCount = 0;
        var uploadCount = 0;
        final uploadedPackages = <List<int>>[];
        Completer<void>? uploadCompleter;

        final server = (await tester.runAsync(() async {
          final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          s.listen((req) async {
            if (req.uri.path == '/v1/transfer/manifest') {
              await req.drain<void>();
              req.response.statusCode = HttpStatus.ok;
              req.response.headers.contentType = ContentType.json;
              req.response.write(
                jsonEncode({
                  'ok': true,
                  'manifestSchemaVersion': 1,
                  'generatedAtMs': DateTime.now().millisecondsSinceEpoch,
                  'grenadesByMap': const {},
                  'entitiesByType': {
                    'tag': const {},
                    'area': const {},
                    'favoriteFolder': const {},
                    'impactGroup': const {},
                    'map': {
                      'CustomArena': {
                        'digest': 'remote-superset-digest',
                        'updatedAtMs': 0,
                        'mapName': 'CustomArena',
                        'meta': {
                          'mapName': 'CustomArena',
                          'backgroundDigest': '',
                          'iconDigest': '',
                          'layers': remoteLayers,
                        },
                      },
                    },
                  },
                }),
              );
              await req.response.close();
              return;
            }
            if (req.uri.path == '/v1/transfer/request') {
              requestCount++;
              await req.drain<void>();
              req.response.statusCode = HttpStatus.ok;
              req.response.headers.contentType = ContentType.json;
              req.response.write(
                jsonEncode({
                  'ok': true,
                  'requestId': 'req-map-sub-$requestCount',
                  'status': 'pending',
                }),
              );
              await req.response.close();
              return;
            }
            if (req.uri.path == '/v1/transfer/request_status') {
              req.response.statusCode = HttpStatus.ok;
              req.response.headers.contentType = ContentType.json;
              req.response.write(
                jsonEncode({
                  'ok': true,
                  'requestId': 'req-map-sub-$requestCount',
                  'status': uploadCompleter?.isCompleted == true
                      ? 'imported'
                      : 'approved',
                }),
              );
              await req.response.close();
              return;
            }
            if (req.uri.path == '/v1/transfer/package') {
              final bytes = <int>[];
              await for (final chunk in req) {
                bytes.addAll(chunk);
              }
              uploadCount++;
              uploadedPackages.add(bytes);
              req.response.statusCode = HttpStatus.ok;
              req.response.headers.contentType = ContentType.json;
              req.response.write(
                jsonEncode({
                  'ok': true,
                  'syncEnvelopeId': 'env-map-sub-$uploadCount',
                }),
              );
              await req.response.close();
              if (uploadCompleter != null && !uploadCompleter.isCompleted) {
                uploadCompleter.complete();
              }
              return;
            }
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
          });
          return s;
        }))!;
        addTearDown(() async {
          await tester.runAsync(() => server.close(force: true));
        });

        final remoteManifest = await tester.runAsync(
          () => LanSyncTransferClient.fetchRemoteManifest(
            host: '127.0.0.1',
            port: server.port,
            scopeType: 'all',
          ),
        );
        expect(remoteManifest, isNotNull);
        expect(remoteManifest!.maps['CustomArena']?.meta, isNotNull);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
                home: LanSyncScreen(interfaceLister: _emptyTestInterfaces)),
          ),
        );
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 100));
          if (find.text('增量').evaluate().isNotEmpty) break;
        }
        await tester.tap(find.text('增量'));
        await tester.pump();

        // 1) 接收端含发送端全部楼层并额外多出 Lower 时跳过上传
        var sendSection = tester.widget<LanSyncSendSection>(
          find.byType(LanSyncSendSection),
        );
        sendSection.onSendToHostPort('127.0.0.1', server.port);
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 100));
          final current = tester.widget<LanSyncSendSection>(
            find.byType(LanSyncSendSection),
          );
          if (!current.isSendingAll) break;
        }
        expect(requestCount, 0);
        expect(uploadCount, 0);
        expect(find.text('当前范围没有可同步的增量变更'), findsOneWidget);

        // 2) 当 Upper 楼层 assetDigest 变更时触发增量上传
        remoteLayers = [
          {'name': 'Upper', 'sortOrder': 0, 'assetDigest': 'sha256:changed'},
          {'name': 'Lower', 'sortOrder': 1, 'assetDigest': ''},
        ];
        uploadCompleter = Completer<void>();
        sendSection = tester.widget<LanSyncSendSection>(
          find.byType(LanSyncSendSection),
        );
        sendSection.onSendToHostPort('127.0.0.1', server.port);
        for (var i = 0; i < 80 && !uploadCompleter.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await tester.pump(const Duration(milliseconds: 150));
        }
        expect(uploadCompleter.isCompleted, isTrue);
        expect(uploadCount, 1);

        // 3) 当接收端缺失 Upper 楼层时再次触发增量上传
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 100));
          final current = tester.widget<LanSyncSendSection>(
            find.byType(LanSyncSendSection),
          );
          if (!current.isSendingAll) break;
        }
        remoteLayers = [
          {'name': 'Lower', 'sortOrder': 1, 'assetDigest': ''},
        ];
        uploadCompleter = Completer<void>();
        sendSection = tester.widget<LanSyncSendSection>(
          find.byType(LanSyncSendSection),
        );
        sendSection.onSendToHostPort('127.0.0.1', server.port);
        for (var i = 0; i < 80 && !uploadCompleter.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await tester.pump(const Duration(milliseconds: 150));
        }
        expect(uploadCompleter.isCompleted, isTrue);
        expect(uploadCount, 2);

        final verifyPkg = File(p.join(tmpDir.path, 'map_sub_verify.cs2pkg'))
          ..writeAsBytesSync(uploadedPackages.last);
        final preview = await tester.runAsync(
          () => DataService(isar).previewPackage(
            verifyPkg.path,
            mode: ImportPackageMode.lanSync,
          ),
        );
        expect(preview, isNotNull);
        expect(
          preview!.maps.map((m) => m.mapName),
          contains('CustomArena'),
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
        expect(tester.takeException(), isNull);
      }, _DirectHttpOverrides());
    });

    testWidgets('LanSyncScreen 点击待导入任务移除及导入文件检查期间不因状态先广播引发并发删包异常',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final dbDir = Directory.systemTemp.createTempSync('gh_lan_rm_race_db_');
      final tmpDir = Directory.systemTemp.createTempSync('gh_lan_rm_race_tmp_');
      _mockTempPathProvider(tmpDir);
      late Isar isar;
      late List<int> pkgBytes1;
      late List<int> pkgBytes2;

      await tester.runAsync(() async {
        isar = await _openTestIsar(
          dbDir,
          'rm_race_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isar.writeTxn(() async {
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
        });
        await LanSyncLocalStore().saveReceiveSilentImportEnabled(true);

        final nowMs = DateTime.now().millisecondsSinceEpoch;
        Future<List<int>> buildPkg(
            String name, String uid, String title) async {
          final pkgPath = p.join(tmpDir.path, name);
          await packageFilesInIsolate(
            PackageParams(
              exportDirPath: p.join(tmpDir.path, 'stage_$uid'),
              zipPath: pkgPath,
              jsonData: jsonEncode({
                'schemaVersion': lanSyncSchemaVersion,
                'packageType': packageTypeLanSync,
                'grenades': [
                  {
                    'uniqueId': uid,
                    'title': title,
                    'type': GrenadeType.smoke,
                    'team': TeamType.t,
                    'mapName': 'Mirage',
                    'layerName': 'Default',
                    'x': 0.5,
                    'y': 0.5,
                    'createdAt': nowMs,
                    'updatedAt': nowMs,
                    'steps': const [],
                  },
                ],
              }),
              filesToCopy: const [],
              schemaVersion: lanSyncSchemaVersion,
              packageType: packageTypeLanSync,
            ),
          );
          return File(pkgPath).readAsBytes();
        }

        pkgBytes1 = await buildPkg('pkg_keep.cs2pkg', 'race-g1', '保留导入道具');
        pkgBytes2 = await buildPkg('pkg_remove.cs2pkg', 'race-g2', '手动移除道具');
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          await isar.close(deleteFromDisk: true);
          if (await dbDir.exists()) {
            await dbDir.delete(recursive: true);
          }
          if (await tmpDir.exists()) {
            await tmpDir.delete(recursive: true);
          }
        });
      });

      await HttpOverrides.runWithHttpOverrides(() async {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
                home: LanSyncScreen(interfaceLister: _emptyTestInterfaces)),
          ),
        );
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 100));
          if (find.byType(LanSyncReceiveSection).evaluate().isNotEmpty &&
              find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
            final rs = tester.widget<LanSyncReceiveSection>(
              find.byType(LanSyncReceiveSection),
            );
            final ss = tester.widget<LanSyncSendSection>(
              find.byType(LanSyncSendSection),
            );
            if (rs.silentImportEnabled && !ss.isScanningDevices) break;
          }
        }

        final controller = tester
            .widget<LanSyncReceiveSection>(find.byType(LanSyncReceiveSection))
            .receiveController;
        await tester.runAsync(() => controller.start(preferredPort: 0));
        await tester.pump();
        controller.setRequireAuthForUpload(false);
        final port = controller.port!;

        final nav = Navigator.of(tester.element(find.byType(LanSyncScreen)));
        unawaited(
          nav.push<void>(
            MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('占位路由')),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        late String reqId1;
        late String reqId2;
        await tester.runAsync(() async {
          Future<String> uploadPkg(String fileName, List<int> bytes) async {
            final client = HttpClient();
            try {
              final reqResp = await LanSyncTransferClient.requestTransfer(
                host: '127.0.0.1',
                port: port,
                fileName: fileName,
                sizeBytes: bytes.length,
              );
              await controller.approveIncomingRequest(reqResp.requestId);
              final req = await client.post(
                InternetAddress.loopbackIPv4.address,
                port,
                controller.uploadPath,
              );
              req.persistentConnection = false;
              req.contentLength = bytes.length;
              req.headers.set('x-transfer-request-id', reqResp.requestId);
              req.add(bytes);
              final resp = await req.close();
              await resp.drain<void>();
              expect(resp.statusCode, HttpStatus.ok);
              return reqResp.requestId;
            } finally {
              client.close(force: true);
            }
          }

          reqId1 = await uploadPkg('pkg_keep.cs2pkg', pkgBytes1);
          reqId2 = await uploadPkg('pkg_remove.cs2pkg', pkgBytes2);
        });

        nav.pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        expect(find.text('待导入同步包（2）'), findsOneWidget);
        final taskKeep =
            controller.tasks.firstWhere((e) => e.transferRequestId == reqId1);
        final taskRemove =
            controller.tasks.firstWhere((e) => e.transferRequestId == reqId2);

        // 1) 点击第一个任务卡片的“移除”并并发二次调用回调，均应安全幂等移除且无异常
        await tester.tap(find.text('移除').first);
        await tester.pump();
        final receiveSection = tester.widget<LanSyncReceiveSection>(
          find.byType(LanSyncReceiveSection),
        );
        receiveSection.onRemovePendingTask!(taskRemove.id);
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 50));
          final req2Status = controller.incomingRequests
              .firstWhere((e) => e.id == reqId2)
              .status;
          if (req2Status == LanIncomingTransferRequestStatus.importCancelled &&
              !controller.tasks.any((e) => e.id == taskRemove.id)) {
            break;
          }
        }

        expect(controller.tasks.any((e) => e.id == taskRemove.id), isFalse);
        expect(File(taskRemove.filePath).existsSync(), isFalse);
        final req2State = controller.incomingRequests
            .firstWhere((e) => e.id == reqId2)
            .status;
        expect(req2State, LanIncomingTransferRequestStatus.importCancelled);

        // 2) 对另一任务触发导入后于文件检查窗口立即调用移除，不能并发删包或阻断导入
        receiveSection.onImportPendingTask!(taskKeep);
        await tester.pump();
        receiveSection.onRemovePendingTask!(taskKeep.id);
        expect(File(taskKeep.filePath).existsSync(), isTrue);

        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await tester.pump(const Duration(milliseconds: 150));
          final imported =
              isar.grenades.filter().uniqueIdEqualTo('race-g1').findFirstSync();
          if (imported != null && controller.tasks.isEmpty) break;
        }

        expect(
          isar.grenades.filter().uniqueIdEqualTo('race-g1').findFirstSync(),
          isNotNull,
        );
        expect(
          isar.grenades.filter().uniqueIdEqualTo('race-g2').findFirstSync(),
          isNull,
        );

        await tester.runAsync(() async {
          final history = await LanSyncLocalStore().loadHistory();
          expect(
            history.where((e) => e.title == '取消导入').length,
            1,
          );
          expect(
            history.any((e) => e.title == '静默导入失败'),
            isFalse,
          );
        });

        await tester.runAsync(() => controller.stop());
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 250)),
        );
        for (var i = 0; i < 40; i++) {
          await tester.pump(const Duration(milliseconds: 500));
        }
        expect(tester.takeException(), isNull);
      }, _DirectHttpOverrides());
    });

    testWidgets('收藏夹 A->B 改名后纯删除 B 再重建同名新 B，增量同步下发纯删除墓碑 T(B) 且旧 A 道具不并入新 B',
        (tester) async {
      final dbDirA =
          Directory.systemTemp.createTempSync('gh_lan_del_rebuild_a_');
      final dbDirB =
          Directory.systemTemp.createTempSync('gh_lan_del_rebuild_b_');
      final tmpDir =
          Directory.systemTemp.createTempSync('gh_lan_del_rebuild_tmp_');
      _mockTempPathProvider(tmpDir);
      late Isar isarA;
      late Isar isarB;
      await tester.runAsync(() async {
        final ts = DateTime.now().microsecondsSinceEpoch;
        isarA = await _openTestIsar(dbDirA, 'del_rebuild_a_$ts');
        isarB = await _openTestIsar(dbDirB, 'del_rebuild_b_$ts');
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          await isarA.close(deleteFromDisk: true);
          await isarB.close(deleteFromDisk: true);
          if (await dbDirA.exists()) {
            await dbDirA.delete(recursive: true);
          }
          if (await dbDirB.exists()) {
            await dbDirB.delete(recursive: true);
          }
          if (await tmpDir.exists()) {
            await tmpDir.delete(recursive: true);
          }
        });
      });

      final t0 = DateTime(2026, 11, 25, 10, 0).millisecondsSinceEpoch;
      final t1 = DateTime(2026, 11, 25, 10, 5).millisecondsSinceEpoch;
      final t2 = DateTime(2026, 11, 25, 10, 10).millisecondsSinceEpoch;
      final t3 = DateTime(2026, 11, 25, 10, 15).millisecondsSinceEpoch;

      await tester.runAsync(() async {
        final mapA1 = GameMap(name: 'MapA', backgroundPath: '');
        final layerA1 = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isarA.writeTxn(() async {
          await isarA.gameMaps.put(mapA1);
          await isarA.mapLayers.put(layerA1);
          layerA1.map.value = mapA1;
          await layerA1.map.save();
          mapA1.layers.add(layerA1);
          await mapA1.layers.save();
          await isarA.favoriteFolders.put(
            FavoriteFolder(
              mapId: mapA1.id,
              name: 'B',
              nameKey: 'b',
              sortOrder: 1,
              created: DateTime.fromMillisecondsSinceEpoch(t3),
              updated: DateTime.fromMillisecondsSinceEpoch(t3),
            ),
          );
        });

        await LanSyncLocalStore().upsertEntityTombstones([
          LanSyncEntityTombstoneEntry(
            entityType: LanSyncEntityTombstoneType.favoriteFolder,
            entityKey:
                buildFavoriteFolderTombstoneKey(mapName: 'MapA', nameKey: 'a'),
            mapName: 'MapA',
            deletedAt: t1,
            payload: const {
              'nameKey': 'a',
              'renamedToNameKey': 'b',
              'renamedToName': 'B',
            },
          ),
          LanSyncEntityTombstoneEntry(
            entityType: LanSyncEntityTombstoneType.favoriteFolder,
            entityKey:
                buildFavoriteFolderTombstoneKey(mapName: 'MapA', nameKey: 'b'),
            mapName: 'MapA',
            deletedAt: t2,
            payload: const {
              'nameKey': 'b',
              'renamedToNameKey': '',
              'renamedToName': '',
            },
          ),
        ]);

        // 远端持有旧夹 A 与归属旧夹 A 的道具
        final mapA2 = GameMap(name: 'MapA', backgroundPath: '');
        final layerA2 = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final remoteA = FavoriteFolder(
          mapId: 0,
          name: 'A',
          nameKey: 'a',
          created: DateTime.fromMillisecondsSinceEpoch(t0),
          updated: DateTime.fromMillisecondsSinceEpoch(t0),
        );
        await isarB.writeTxn(() async {
          await isarB.gameMaps.put(mapA2);
          await isarB.mapLayers.put(layerA2);
          layerA2.map.value = mapA2;
          await layerA2.map.save();
          mapA2.layers.add(layerA2);
          await mapA2.layers.save();

          remoteA.mapId = mapA2.id;
          await isarB.favoriteFolders.put(remoteA);
          final oldGrenadeA = Grenade(
            title: '旧A道具',
            type: GrenadeType.smoke,
            xRatio: 0.3,
            yRatio: 0.3,
            isFavorite: true,
            uniqueId: 'old-a-g1',
            created: DateTime.fromMillisecondsSinceEpoch(t0),
            updated: DateTime.fromMillisecondsSinceEpoch(t0),
          )..favoriteFolderId = remoteA.id;
          await isarB.grenades.put(oldGrenadeA);
          oldGrenadeA.layer.value = layerA2;
          await oldGrenadeA.layer.save();
        });
      });

      await HttpOverrides.runWithHttpOverrides(() async {
        List<int>? uploadedBytes;
        final uploadedDone = Completer<void>();
        final server = await tester.runAsync(
          () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
        );
        addTearDown(() async {
          await tester.runAsync(() => server!.close(force: true));
        });

        server!.listen((req) async {
          if (req.uri.path == '/v1/transfer/manifest') {
            await req.drain<void>();
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'ok': true,
                'manifestSchemaVersion': 1,
                'generatedAtMs': DateTime.now().millisecondsSinceEpoch,
                'grenadesByMap': const {},
                'entitiesByType': {
                  'tag': const {},
                  'area': const {},
                  'map': const {},
                  'impactGroup': const {},
                  'favoriteFolder': {
                    buildFavoriteFolderTombstoneKey(
                      mapName: 'MapA',
                      nameKey: 'a',
                    ): {
                      'digest': 'remote-old-a',
                      'updatedAtMs': t0,
                      'mapName': 'MapA',
                    },
                  },
                },
              }),
            );
            await req.response.close();
            return;
          }
          if (req.uri.path == '/v1/transfer/request') {
            await req.drain<void>();
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'ok': true,
                'requestId': 'req-del-rebuild-1',
                'status': 'pending',
              }),
            );
            await req.response.close();
            return;
          }
          if (req.uri.path == '/v1/transfer/request_status') {
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'ok': true,
                'requestId': 'req-del-rebuild-1',
                'status': uploadedDone.isCompleted ? 'imported' : 'approved',
              }),
            );
            await req.response.close();
            return;
          }
          if (req.uri.path == '/v1/transfer/package') {
            final bytes = <int>[];
            await for (final chunk in req) {
              bytes.addAll(chunk);
            }
            uploadedBytes = bytes;
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({'ok': true, 'syncEnvelopeId': 'env-del-rebuild-1'}),
            );
            await req.response.close();
            if (!uploadedDone.isCompleted) {
              uploadedDone.complete();
            }
            return;
          }
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
        });

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isarA)],
            child: MaterialApp(
                home: LanSyncScreen(interfaceLister: _emptyTestInterfaces)),
          ),
        );
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 100));
          if (find.text('增量').evaluate().isNotEmpty &&
              find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
            final ss = tester.widget<LanSyncSendSection>(
              find.byType(LanSyncSendSection),
            );
            if (!ss.isLoadingLocal && !ss.isScanningDevices) break;
          }
        }
        await tester.ensureVisible(find.text('增量'));
        await tester.tap(find.text('增量'));
        await tester.pump();

        final sendSection = tester.widget<LanSyncSendSection>(
          find.byType(LanSyncSendSection),
        );
        sendSection.onSendToHostPort('127.0.0.1', server.port);
        await tester.pump();

        for (var i = 0; i < 360 && !uploadedDone.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 200));
        }

        expect(uploadedDone.isCompleted, isTrue);
        final pkgFile = File(p.join(tmpDir.path, 'uploaded_del_rebuild.cs2pkg'))
          ..writeAsBytesSync(uploadedBytes!);
        await tester.runAsync(() async {
          final remoteService = DataService(isarB);
          final preview = await remoteService.previewPackage(
            pkgFile.path,
            mode: ImportPackageMode.lanSync,
          );
          expect(preview, isNotNull);
          expect(
            preview!.entityTombstones.map((e) => e.entityKey).toSet(),
            equals({
              buildFavoriteFolderTombstoneKey(mapName: 'MapA', nameKey: 'a'),
              buildFavoriteFolderTombstoneKey(mapName: 'MapA', nameKey: 'b'),
            }),
          );

          await remoteService.importFromPreview(
            preview,
            const {},
            mode: ImportPackageMode.lanSync,
          );

          final mapA2 =
              await isarB.gameMaps.filter().nameEqualTo('MapA').findFirst();
          final foldersB = await isarB.favoriteFolders
              .filter()
              .mapIdEqualTo(mapA2!.id)
              .findAll();
          expect(foldersB.any((f) => f.nameKey == 'a'), isFalse);
          expect(foldersB.any((f) => f.nameKey == 'b'), isTrue);
          final newB = foldersB.firstWhere((f) => f.nameKey == 'b');
          expect(newB.updatedAt.millisecondsSinceEpoch, t3);

          final oldG = await isarB.grenades
              .filter()
              .uniqueIdEqualTo('old-a-g1')
              .findFirst();
          expect(oldG, isNotNull);
          expect(oldG!.favoriteFolderId, isNull);
          expect(
            await isarB.grenades
                .filter()
                .favoriteFolderIdEqualTo(newB.id)
                .findAll(),
            isEmpty,
          );
        });

        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 100));
          final currentSection = tester.widget<LanSyncSendSection>(
            find.byType(LanSyncSendSection),
          );
          if (!currentSection.isSendingAll &&
              !currentSection.isScanningDevices) {
            break;
          }
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
        expect(tester.takeException(), isNull);
      }, _DirectHttpOverrides());
    });

    testWidgets(
        '收藏夹 A->B 改名后纯删除 B 再重建同名同序 B，且远端存在旧 B(t1.5 < t2) 时补发重建 B 载荷并保留新归属道具',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final dbDirA =
          Directory.systemTemp.createTempSync('gh_lan_rebuild_same_a_');
      final dbDirB =
          Directory.systemTemp.createTempSync('gh_lan_rebuild_same_b_');
      final tmpDir =
          Directory.systemTemp.createTempSync('gh_lan_rebuild_same_tmp_');
      _mockTempPathProvider(tmpDir);
      late Isar isarA;
      late Isar isarB;
      await tester.runAsync(() async {
        final ts = DateTime.now().microsecondsSinceEpoch;
        isarA = await _openTestIsar(dbDirA, 'rebuild_same_a_$ts');
        isarB = await _openTestIsar(dbDirB, 'rebuild_same_b_$ts');
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          await isarA.close(deleteFromDisk: true);
          await isarB.close(deleteFromDisk: true);
          if (await dbDirA.exists()) {
            await dbDirA.delete(recursive: true);
          }
          if (await dbDirB.exists()) {
            await dbDirB.delete(recursive: true);
          }
          if (await tmpDir.exists()) {
            await tmpDir.delete(recursive: true);
          }
        });
      });

      final t0 = DateTime(2026, 11, 25, 10, 0).millisecondsSinceEpoch;
      final t1 = DateTime(2026, 11, 25, 10, 5).millisecondsSinceEpoch;
      final t1_5 = DateTime(2026, 11, 25, 10, 7).millisecondsSinceEpoch;
      final t2 = DateTime(2026, 11, 25, 10, 10).millisecondsSinceEpoch;
      final t3 = DateTime(2026, 11, 25, 10, 15).millisecondsSinceEpoch;

      late Map<String, dynamic> remoteManifestJson;
      await tester.runAsync(() async {
        final mapA1 = GameMap(name: 'MapA', backgroundPath: '');
        final layerA1 = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isarA.writeTxn(() async {
          await isarA.gameMaps.put(mapA1);
          await isarA.mapLayers.put(layerA1);
          layerA1.map.value = mapA1;
          await layerA1.map.save();
          mapA1.layers.add(layerA1);
          await mapA1.layers.save();
          final rebuiltB = FavoriteFolder(
            mapId: mapA1.id,
            name: 'B',
            nameKey: 'b',
            sortOrder: 1,
            created: DateTime.fromMillisecondsSinceEpoch(t3),
            updated: DateTime.fromMillisecondsSinceEpoch(t3),
          );
          await isarA.favoriteFolders.put(rebuiltB);
          final newGrenadeB = Grenade(
            title: '新B收藏道具',
            type: GrenadeType.smoke,
            xRatio: 0.4,
            yRatio: 0.4,
            isFavorite: true,
            uniqueId: 'new-b-g1',
            created: DateTime.fromMillisecondsSinceEpoch(t3),
            updated: DateTime.fromMillisecondsSinceEpoch(t3),
          )..favoriteFolderId = rebuiltB.id;
          await isarA.grenades.put(newGrenadeB);
          newGrenadeB.layer.value = layerA1;
          await newGrenadeB.layer.save();
        });

        await LanSyncLocalStore().upsertEntityTombstones([
          LanSyncEntityTombstoneEntry(
            entityType: LanSyncEntityTombstoneType.favoriteFolder,
            entityKey:
                buildFavoriteFolderTombstoneKey(mapName: 'MapA', nameKey: 'a'),
            mapName: 'MapA',
            deletedAt: t1,
            payload: const {
              'nameKey': 'a',
              'renamedToNameKey': 'b',
              'renamedToName': 'B',
            },
          ),
          LanSyncEntityTombstoneEntry(
            entityType: LanSyncEntityTombstoneType.favoriteFolder,
            entityKey:
                buildFavoriteFolderTombstoneKey(mapName: 'MapA', nameKey: 'b'),
            mapName: 'MapA',
            deletedAt: t2,
            payload: const {
              'nameKey': 'b',
              'renamedToNameKey': '',
              'renamedToName': '',
            },
          ),
        ]);

        // 远端同时持有旧夹 A 与旧同名同序夹 B(t1.5 < t2)
        final mapA2 = GameMap(name: 'MapA', backgroundPath: '');
        final layerA2 = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isarB.writeTxn(() async {
          await isarB.gameMaps.put(mapA2);
          await isarB.mapLayers.put(layerA2);
          layerA2.map.value = mapA2;
          await layerA2.map.save();
          mapA2.layers.add(layerA2);
          await mapA2.layers.save();

          final remoteA = FavoriteFolder(
            mapId: mapA2.id,
            name: 'A',
            nameKey: 'a',
            sortOrder: 1,
            created: DateTime.fromMillisecondsSinceEpoch(t0),
            updated: DateTime.fromMillisecondsSinceEpoch(t0),
          );
          final remoteOldB = FavoriteFolder(
            mapId: mapA2.id,
            name: 'B',
            nameKey: 'b',
            sortOrder: 1,
            created: DateTime.fromMillisecondsSinceEpoch(t1_5),
            updated: DateTime.fromMillisecondsSinceEpoch(t1_5),
          );
          await isarB.favoriteFolders.putAll([remoteA, remoteOldB]);
          final oldGrenadeA = Grenade(
            title: '旧A道具',
            type: GrenadeType.smoke,
            xRatio: 0.3,
            yRatio: 0.3,
            isFavorite: true,
            uniqueId: 'old-a-g1',
            created: DateTime.fromMillisecondsSinceEpoch(t0),
            updated: DateTime.fromMillisecondsSinceEpoch(t0),
          )..favoriteFolderId = remoteA.id;
          await isarB.grenades.put(oldGrenadeA);
          oldGrenadeA.layer.value = layerA2;
          await oldGrenadeA.layer.save();
        });

        final remoteManifest = await DataService(isarB).buildLanSyncManifest(
          mapKeys: {normalizeMapNameKey('MapA')},
        );
        remoteManifestJson = remoteManifest.toManifestJson();
      });

      await HttpOverrides.runWithHttpOverrides(() async {
        List<int>? uploadedBytes;
        final uploadedDone = Completer<void>();
        final server = await tester.runAsync(
          () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
        );
        addTearDown(() async {
          await tester.runAsync(() => server!.close(force: true));
        });

        server!.listen((req) async {
          if (req.uri.path == '/v1/transfer/manifest') {
            await req.drain<void>();
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(jsonEncode({'ok': true, ...remoteManifestJson}));
            await req.response.close();
            return;
          }
          if (req.uri.path == '/v1/transfer/request') {
            await req.drain<void>();
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'ok': true,
                'requestId': 'req-rebuild-same-1',
                'status': 'pending',
              }),
            );
            await req.response.close();
            return;
          }
          if (req.uri.path == '/v1/transfer/request_status') {
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'ok': true,
                'requestId': 'req-rebuild-same-1',
                'status': uploadedDone.isCompleted ? 'imported' : 'approved',
              }),
            );
            await req.response.close();
            return;
          }
          if (req.uri.path == '/v1/transfer/package') {
            final bytes = <int>[];
            await for (final chunk in req) {
              bytes.addAll(chunk);
            }
            uploadedBytes = bytes;
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({'ok': true, 'syncEnvelopeId': 'env-rebuild-same-1'}),
            );
            await req.response.close();
            if (!uploadedDone.isCompleted) {
              uploadedDone.complete();
            }
            return;
          }
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
        });

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isarA)],
            child: MaterialApp(
                home: LanSyncScreen(interfaceLister: _emptyTestInterfaces)),
          ),
        );
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 100));
          if (find.text('增量').evaluate().isNotEmpty &&
              find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
            final ss = tester.widget<LanSyncSendSection>(
              find.byType(LanSyncSendSection),
            );
            if (!ss.isLoadingLocal && !ss.isScanningDevices) break;
          }
        }
        await tester.ensureVisible(find.text('增量'));
        await tester.tap(find.text('增量'));
        await tester.pump();

        final sendSection = tester.widget<LanSyncSendSection>(
          find.byType(LanSyncSendSection),
        );
        sendSection.onSendToHostPort('127.0.0.1', server.port);
        await tester.pump();

        for (var i = 0; i < 360 && !uploadedDone.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 200));
        }

        expect(uploadedDone.isCompleted, isTrue);
        final pkgFile =
            File(p.join(tmpDir.path, 'uploaded_rebuild_same.cs2pkg'))
              ..writeAsBytesSync(uploadedBytes!);
        await tester.runAsync(() async {
          final remoteService = DataService(isarB);
          final preview = await remoteService.previewPackage(
            pkgFile.path,
            mode: ImportPackageMode.lanSync,
          );
          expect(preview, isNotNull);
          expect(
            preview!.entityTombstones.map((e) => e.entityKey).toSet(),
            equals({
              buildFavoriteFolderTombstoneKey(mapName: 'MapA', nameKey: 'a'),
              buildFavoriteFolderTombstoneKey(mapName: 'MapA', nameKey: 'b'),
            }),
          );
          expect(
            preview.favoriteFolders.where((f) => f.nameKey == 'b').length,
            1,
          );
          expect(
            preview.favoriteFolders
                .firstWhere((f) => f.nameKey == 'b')
                .updatedAt,
            t3,
          );

          await remoteService.importFromPreview(
            preview,
            const {'new-b-g1'},
            mode: ImportPackageMode.lanSync,
          );

          final mapA2 =
              await isarB.gameMaps.filter().nameEqualTo('MapA').findFirst();
          final foldersB = await isarB.favoriteFolders
              .filter()
              .mapIdEqualTo(mapA2!.id)
              .findAll();
          expect(foldersB.any((f) => f.nameKey == 'a'), isFalse);
          final activeB = foldersB.where((f) => f.nameKey == 'b').toList();
          expect(activeB, hasLength(1));
          expect(activeB.single.updatedAt.millisecondsSinceEpoch, t3);

          final newG = await isarB.grenades
              .filter()
              .uniqueIdEqualTo('new-b-g1')
              .findFirst();
          expect(newG, isNotNull);
          expect(newG!.isFavorite, isTrue);
          expect(newG.favoriteFolderId, activeB.single.id);
        });

        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 100));
          final currentSection = tester.widget<LanSyncSendSection>(
            find.byType(LanSyncSendSection),
          );
          if (!currentSection.isSendingAll &&
              !currentSection.isScanningDevices) {
            break;
          }
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
        expect(tester.takeException(), isNull);
      }, _DirectHttpOverrides());
    });

    test('LanSyncReceiveController.removeTask 在待删包文件被占锁抛错时仍移除任务并通知监听',
        () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final tempDir =
            await Directory.systemTemp.createTemp('gh_lan_rm_lock_unit_');
        _mockTempPathProvider(tempDir);
        final isar = await _openTestIsar(tempDir, 'lan_rm_lock_unit');
        final controller = LanSyncReceiveController(
          isar: isar,
          stableNodeId: 'node_rm_lock_unit',
        );
        RandomAccessFile? lockedHandle;
        addTearDown(() async {
          lockedHandle?.closeSync();
          controller.dispose();
          await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        await controller.start(preferredPort: 0);
        controller.setRequireAuthForUpload(false);
        final port = controller.port!;

        final reqResp = await LanSyncTransferClient.requestTransfer(
          host: '127.0.0.1',
          port: port,
          fileName: 'locked_unit.cs2pkg',
          sizeBytes: 4,
        );
        await controller.approveIncomingRequest(reqResp.requestId);
        final client = HttpClient();
        try {
          final req = await client.post(
            InternetAddress.loopbackIPv4.address,
            port,
            controller.uploadPath,
          );
          req.persistentConnection = false;
          req.contentLength = 4;
          req.headers.set('x-transfer-request-id', reqResp.requestId);
          req.add(const [1, 2, 3, 4]);
          final resp = await req.close();
          await resp.drain<void>();
          expect(resp.statusCode, HttpStatus.ok);
        } finally {
          client.close(force: true);
        }

        expect(controller.tasks, hasLength(1));
        final task = controller.tasks.single;
        // 占住写句柄确保 Windows 上 delete() 必抛 FileSystemException
        lockedHandle = File(task.filePath).openSync(mode: FileMode.append);

        var notifyCount = 0;
        controller.addListener(() => notifyCount++);
        await controller.removeTask(task.id, deleteFile: true);

        expect(controller.tasks, isEmpty);
        expect(notifyCount, 1);
      }, _DirectHttpOverrides());
    });

    testWidgets('LanSyncScreen 取消或完成导入遇到包文件删除失败时正常结束且不阻断或覆写为失败',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final dbDir = Directory.systemTemp.createTempSync('gh_lan_lock_ui_db_');
      final tmpDir = Directory.systemTemp.createTempSync('gh_lan_lock_ui_tmp_');
      _mockTempPathProvider(tmpDir);
      late Isar isar;
      late List<int> pkgCancelBytes;
      late List<int> pkgSkipBytes;
      RandomAccessFile? lockCancelHandle;
      RandomAccessFile? lockSkipHandle;

      await tester.runAsync(() async {
        isar = await _openTestIsar(
          dbDir,
          'lock_ui_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final tOld = DateTime(2026, 11, 20, 10);
        final tNew = DateTime(2026, 11, 24, 10);
        await isar.writeTxn(() async {
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          final localNew = Grenade(
            uniqueId: 'lock-skip-g1',
            title: '本地更新版本',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.5,
            yRatio: 0.5,
            created: tOld,
            updated: tNew,
          );
          await isar.grenades.put(localNew);
          localNew.layer.value = layer;
          await localNew.layer.save();
        });
        await LanSyncLocalStore().saveReceiveSilentImportEnabled(true);

        Future<List<int>> buildPkg(
          String name,
          String uid,
          String title,
          DateTime updatedAt,
        ) async {
          final pkgPath = p.join(tmpDir.path, name);
          await packageFilesInIsolate(
            PackageParams(
              exportDirPath: p.join(tmpDir.path, 'stage_$uid'),
              zipPath: pkgPath,
              jsonData: jsonEncode({
                'schemaVersion': lanSyncSchemaVersion,
                'packageType': packageTypeLanSync,
                'grenades': [
                  {
                    'uniqueId': uid,
                    'title': title,
                    'type': GrenadeType.smoke,
                    'team': TeamType.t,
                    'mapName': 'Mirage',
                    'layerName': 'Default',
                    'x': 0.5,
                    'y': 0.5,
                    'createdAt': tOld.millisecondsSinceEpoch,
                    'updatedAt': updatedAt.millisecondsSinceEpoch,
                    'steps': const [],
                  },
                ],
              }),
              filesToCopy: const [],
              schemaVersion: lanSyncSchemaVersion,
              packageType: packageTypeLanSync,
            ),
          );
          return File(pkgPath).readAsBytes();
        }

        pkgCancelBytes = await buildPkg(
            'lock_cancel.cs2pkg', 'lock-cancel-g1', '取消道具', tNew);
        pkgSkipBytes =
            await buildPkg('lock_skip.cs2pkg', 'lock-skip-g1', '较旧跳过道具', tOld);
      });
      addTearDown(() async {
        lockCancelHandle?.closeSync();
        lockSkipHandle?.closeSync();
        await tester.runAsync(() async {
          await isar.close(deleteFromDisk: true);
          if (await dbDir.exists()) {
            await dbDir.delete(recursive: true);
          }
          if (await tmpDir.exists()) {
            await tmpDir.delete(recursive: true);
          }
        });
      });

      await HttpOverrides.runWithHttpOverrides(() async {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
                home: LanSyncScreen(interfaceLister: _emptyTestInterfaces)),
          ),
        );
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 100));
          if (find.byType(LanSyncReceiveSection).evaluate().isNotEmpty &&
              find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
            final rs = tester.widget<LanSyncReceiveSection>(
              find.byType(LanSyncReceiveSection),
            );
            final ss = tester.widget<LanSyncSendSection>(
              find.byType(LanSyncSendSection),
            );
            if (rs.silentImportEnabled && !ss.isScanningDevices) break;
          }
        }

        final controller = tester
            .widget<LanSyncReceiveSection>(find.byType(LanSyncReceiveSection))
            .receiveController;
        await tester.runAsync(() => controller.start(preferredPort: 0));
        await tester.pump();
        controller.setRequireAuthForUpload(false);
        final port = controller.port!;

        final nav = Navigator.of(tester.element(find.byType(LanSyncScreen)));
        unawaited(
          nav.push<void>(
            MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('占位路由')),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        late String reqCancelId;
        late String reqSkipId;
        await tester.runAsync(() async {
          Future<String> uploadPkg(String fileName, List<int> bytes) async {
            final client = HttpClient();
            try {
              final reqResp = await LanSyncTransferClient.requestTransfer(
                host: '127.0.0.1',
                port: port,
                fileName: fileName,
                sizeBytes: bytes.length,
              );
              await controller.approveIncomingRequest(reqResp.requestId);
              final req = await client.post(
                InternetAddress.loopbackIPv4.address,
                port,
                controller.uploadPath,
              );
              req.persistentConnection = false;
              req.contentLength = bytes.length;
              req.headers.set('x-transfer-request-id', reqResp.requestId);
              req.add(bytes);
              final resp = await req.close();
              await resp.drain<void>();
              expect(resp.statusCode, HttpStatus.ok);
              return reqResp.requestId;
            } finally {
              client.close(force: true);
            }
          }

          reqCancelId = await uploadPkg('lock_cancel.cs2pkg', pkgCancelBytes);
          reqSkipId = await uploadPkg('lock_skip.cs2pkg', pkgSkipBytes);
        });

        nav.pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        final taskCancel = controller.tasks
            .firstWhere((e) => e.transferRequestId == reqCancelId);
        final taskSkip = controller.tasks
            .firstWhere((e) => e.transferRequestId == reqSkipId);
        lockCancelHandle =
            File(taskCancel.filePath).openSync(mode: FileMode.append);
        lockSkipHandle =
            File(taskSkip.filePath).openSync(mode: FileMode.append);

        final receiveSection = tester.widget<LanSyncReceiveSection>(
          find.byType(LanSyncReceiveSection),
        );
        receiveSection.onRemovePendingTask!(taskCancel.id);
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 50));
          final status = controller.incomingRequests
              .firstWhere((e) => e.id == reqCancelId)
              .status;
          if (status == LanIncomingTransferRequestStatus.importCancelled &&
              !controller.tasks.any((e) => e.id == taskCancel.id)) {
            break;
          }
        }
        expect(controller.tasks.any((e) => e.id == taskCancel.id), isFalse);
        expect(
          controller.incomingRequests
              .firstWhere((e) => e.id == reqCancelId)
              .status,
          LanIncomingTransferRequestStatus.importCancelled,
        );

        receiveSection.onImportPendingTask!(taskSkip);
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await tester.pump(const Duration(milliseconds: 150));
          final status = controller.incomingRequests
              .firstWhere((e) => e.id == reqSkipId)
              .status;
          if (status == LanIncomingTransferRequestStatus.imported &&
              controller.tasks.isEmpty) {
            break;
          }
        }

        expect(controller.tasks, isEmpty);
        expect(
          controller.incomingRequests
              .firstWhere((e) => e.id == reqSkipId)
              .status,
          LanIncomingTransferRequestStatus.imported,
        );
        late List<LanSyncHistoryEntry> history;
        await tester.runAsync(() async {
          history = await LanSyncLocalStore().loadHistory();
        });
        expect(history.any((e) => e.title == '取消导入' && e.success), isTrue);
        expect(history.any((e) => e.title == '静默导入完成' && e.success), isTrue);
        expect(history.any((e) => !e.success), isFalse);

        await tester.runAsync(() => controller.stop());
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 250)),
        );
        for (var i = 0; i < 40; i++) {
          await tester.pump(const Duration(milliseconds: 500));
        }
        expect(tester.takeException(), isNull);
      }, _DirectHttpOverrides());
    });
  });

  group('第十三轮局域网增量重建、收敛与占锁清理回归', () {
    testWidgets(
      '收藏夹纯删后重建同序与异序同名夹增量同步下发墓碑与实体载荷且第二次单次收敛',
      timeout: const Timeout(Duration(seconds: 60)),
      (tester) async {
      tester.view.physicalSize = const Size(1280, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final dbDirA =
          Directory.systemTemp.createTempSync('gh_lan_fav_recreate_a_');
      final dbDirB =
          Directory.systemTemp.createTempSync('gh_lan_fav_recreate_b_');
      final tmpDir =
          Directory.systemTemp.createTempSync('gh_lan_fav_recreate_tmp_');
      _mockTempPathProvider(tmpDir);
      late Isar isarA;
      late Isar isarB;
      try {
        await tester.runAsync(() async {
          final ts = DateTime.now().microsecondsSinceEpoch;
          isarA = await _openTestIsar(dbDirA, 'fav_recreate_a_$ts');
          isarB = await _openTestIsar(dbDirB, 'fav_recreate_b_$ts');
        });

        final t0 = DateTime(2026, 11, 26, 9, 0).millisecondsSinceEpoch;
        final t1 = DateTime(2026, 11, 26, 9, 5).millisecondsSinceEpoch;
        final t2 = DateTime(2026, 11, 26, 9, 10).millisecondsSinceEpoch;
        late Map<String, dynamic> remoteManifestJson;

        await tester.runAsync(() async {
          final mapSameA = GameMap(name: 'MapSame', backgroundPath: '');
          final layerSameA =
              MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          final mapDiffA = GameMap(name: 'MapDiff', backgroundPath: '');
          final layerDiffA =
              MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isarA.writeTxn(() async {
            await isarA.gameMaps.putAll([mapSameA, mapDiffA]);
            await isarA.mapLayers.putAll([layerSameA, layerDiffA]);
            layerSameA.map.value = mapSameA;
            layerDiffA.map.value = mapDiffA;
            await layerSameA.map.save();
            await layerDiffA.map.save();
            mapSameA.layers.add(layerSameA);
            mapDiffA.layers.add(layerDiffA);
            await mapSameA.layers.save();
            await mapDiffA.layers.save();

            final rebuiltSame = FavoriteFolder(
              mapId: mapSameA.id,
              name: '战术夹',
              nameKey: '战术夹',
              sortOrder: 2,
              created: DateTime.fromMillisecondsSinceEpoch(t2),
              updated: DateTime.fromMillisecondsSinceEpoch(t2),
            );
            final rebuiltDiff = FavoriteFolder(
              mapId: mapDiffA.id,
              name: '战术夹',
              nameKey: '战术夹',
              sortOrder: 9,
              created: DateTime.fromMillisecondsSinceEpoch(t2),
              updated: DateTime.fromMillisecondsSinceEpoch(t2),
            );
            await isarA.favoriteFolders.putAll([rebuiltSame, rebuiltDiff]);
            final gSameNew = Grenade(
              title: '新同序道具',
              type: GrenadeType.smoke,
              xRatio: 0.4,
              yRatio: 0.4,
              isFavorite: true,
              uniqueId: 'same-new-g1',
              created: DateTime.fromMillisecondsSinceEpoch(t2),
              updated: DateTime.fromMillisecondsSinceEpoch(t2),
            )..favoriteFolderId = rebuiltSame.id;
            final gDiffNew = Grenade(
              title: '新异序道具',
              type: GrenadeType.flash,
              xRatio: 0.5,
              yRatio: 0.5,
              isFavorite: true,
              uniqueId: 'diff-new-g1',
              created: DateTime.fromMillisecondsSinceEpoch(t2),
              updated: DateTime.fromMillisecondsSinceEpoch(t2),
            )..favoriteFolderId = rebuiltDiff.id;
            await isarA.grenades.putAll([gSameNew, gDiffNew]);
            gSameNew.layer.value = layerSameA;
            gDiffNew.layer.value = layerDiffA;
            await gSameNew.layer.save();
            await gDiffNew.layer.save();
          });

          await LanSyncLocalStore().upsertEntityTombstones([
            LanSyncEntityTombstoneEntry(
              entityType: LanSyncEntityTombstoneType.favoriteFolder,
              entityKey: buildFavoriteFolderTombstoneKey(
                  mapName: 'MapSame', nameKey: '战术夹'),
              mapName: 'MapSame',
              deletedAt: t1,
              payload: const {
                'nameKey': '战术夹',
                'renamedToNameKey': '',
                'renamedToName': ''
              },
            ),
            LanSyncEntityTombstoneEntry(
              entityType: LanSyncEntityTombstoneType.favoriteFolder,
              entityKey: buildFavoriteFolderTombstoneKey(
                  mapName: 'MapDiff', nameKey: '战术夹'),
              mapName: 'MapDiff',
              deletedAt: t1,
              payload: const {
                'nameKey': '战术夹',
                'renamedToNameKey': '',
                'renamedToName': ''
              },
            ),
          ]);

          final mapSameB = GameMap(name: 'MapSame', backgroundPath: '');
          final layerSameB =
              MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          final mapDiffB = GameMap(name: 'MapDiff', backgroundPath: '');
          final layerDiffB =
              MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isarB.writeTxn(() async {
            await isarB.gameMaps.putAll([mapSameB, mapDiffB]);
            await isarB.mapLayers.putAll([layerSameB, layerDiffB]);
            layerSameB.map.value = mapSameB;
            layerDiffB.map.value = mapDiffB;
            await layerSameB.map.save();
            await layerDiffB.map.save();
            mapSameB.layers.add(layerSameB);
            mapDiffB.layers.add(layerDiffB);
            await mapSameB.layers.save();
            await mapDiffB.layers.save();

            final oldSame = FavoriteFolder(
              mapId: mapSameB.id,
              name: '战术夹',
              nameKey: '战术夹',
              sortOrder: 2,
              created: DateTime.fromMillisecondsSinceEpoch(t0),
              updated: DateTime.fromMillisecondsSinceEpoch(t0),
            );
            final oldDiff = FavoriteFolder(
              mapId: mapDiffB.id,
              name: '战术夹',
              nameKey: '战术夹',
              sortOrder: 2,
              created: DateTime.fromMillisecondsSinceEpoch(t0),
              updated: DateTime.fromMillisecondsSinceEpoch(t0),
            );
            await isarB.favoriteFolders.putAll([oldSame, oldDiff]);
            final gSameOld = Grenade(
              title: '旧同序道具',
              type: GrenadeType.smoke,
              xRatio: 0.2,
              yRatio: 0.2,
              isFavorite: true,
              uniqueId: 'same-old-g1',
              created: DateTime.fromMillisecondsSinceEpoch(t0),
              updated: DateTime.fromMillisecondsSinceEpoch(t0),
            )..favoriteFolderId = oldSame.id;
            final gDiffOld = Grenade(
              title: '旧异序道具',
              type: GrenadeType.flash,
              xRatio: 0.3,
              yRatio: 0.3,
              isFavorite: true,
              uniqueId: 'diff-old-g1',
              created: DateTime.fromMillisecondsSinceEpoch(t0),
              updated: DateTime.fromMillisecondsSinceEpoch(t0),
            )..favoriteFolderId = oldDiff.id;
            await isarB.grenades.putAll([gSameOld, gDiffOld]);
            gSameOld.layer.value = layerSameB;
            gDiffOld.layer.value = layerDiffB;
            await gSameOld.layer.save();
            await gDiffOld.layer.save();
          });

          final remoteManifest = await DataService(isarB).buildLanSyncManifest(
            mapKeys: {
              normalizeMapNameKey('MapSame'),
              normalizeMapNameKey('MapDiff'),
            },
          );
          remoteManifestJson = remoteManifest.toManifestJson();
        });

        await HttpOverrides.runWithHttpOverrides(() async {
          List<int>? uploadedBytes;
          var uploadCount = 0;
          final hitPaths = <String>[];
          final uploadedDone = Completer<void>();
          final server = await tester.runAsync(
            () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
          );
          try {
            server!.listen((req) async {
              hitPaths.add(req.uri.path);
              if (req.uri.path == '/v1/transfer/manifest') {
                await req.drain<void>();
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response
                    .write(jsonEncode({'ok': true, ...remoteManifestJson}));
                await req.response.close();
                return;
              }
              if (req.uri.path == '/v1/transfer/request') {
                await req.drain<void>();
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response.write(
                  jsonEncode({
                    'ok': true,
                    'requestId': 'req-recreate-1',
                    'status': 'pending'
                  }),
                );
                await req.response.close();
                return;
              }
              if (req.uri.path == '/v1/transfer/request_status') {
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response.write(
                  jsonEncode({
                    'ok': true,
                    'requestId': 'req-recreate-1',
                    'status':
                        uploadedDone.isCompleted ? 'imported' : 'approved',
                  }),
                );
                await req.response.close();
                return;
              }
              if (req.uri.path == '/v1/transfer/package') {
                final bytes = <int>[];
                await for (final chunk in req) {
                  bytes.addAll(chunk);
                }
                uploadedBytes = bytes;
                uploadCount++;
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response.write(jsonEncode(
                    {'ok': true, 'syncEnvelopeId': 'env-recreate-1'}));
                await req.response.close();
                if (!uploadedDone.isCompleted) uploadedDone.complete();
                return;
              }
              req.response.statusCode = HttpStatus.notFound;
              await req.response.close();
            });

            await tester.pumpWidget(
              ProviderScope(
                overrides: [isarProvider.overrideWithValue(isarA)],
                child: MaterialApp(
                    home: LanSyncScreen(interfaceLister: _emptyTestInterfaces)),
              ),
            );
            for (var i = 0; i < 60; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 50)));
              await tester.pump(const Duration(milliseconds: 100));
              if (find.text('增量').evaluate().isNotEmpty &&
                  find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
                final ss = tester.widget<LanSyncSendSection>(
                    find.byType(LanSyncSendSection));
                if (!ss.isLoadingLocal && !ss.isScanningDevices) break;
              }
            }
            await tester.ensureVisible(find.text('增量'));
            await tester.tap(find.text('增量'));
            await tester.pump();

            tester
                .widget<LanSyncSendSection>(find.byType(LanSyncSendSection))
                .onSendToHostPort(
                  '127.0.0.1',
                  server.port,
                );
            await tester.pump();

            for (var i = 0; i < 360; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 50)));
              await tester.pump(const Duration(milliseconds: 200));
              final ss = tester
                  .widget<LanSyncSendSection>(find.byType(LanSyncSendSection));
              if ((uploadedDone.isCompleted && !ss.isSendingAll) ||
                  (i > 2 &&
                      !ss.isSendingAll &&
                      hitPaths.contains('/v1/transfer/manifest'))) {
                break;
              }
            }
            final snackTexts = find
                .descendant(
                    of: find.byType(SnackBar), matching: find.byType(Text))
                .evaluate()
                .map((e) => (e.widget as Text).data)
                .toList();
            expect(
              hitPaths,
              contains('/v1/transfer/package'),
              reason: 'hitPaths=$hitPaths snackTexts=$snackTexts',
            );
            expect(uploadedDone.isCompleted, isTrue);
            expect(uploadCount, 1);

            final pkgFile =
                File(p.join(tmpDir.path, 'uploaded_fav_recreate.cs2pkg'))
                  ..writeAsBytesSync(uploadedBytes!);
            await tester.runAsync(() async {
              final remoteService = DataService(isarB);
              final preview = await remoteService.previewPackage(
                pkgFile.path,
                mode: ImportPackageMode.lanSync,
              );
              expect(preview, isNotNull);
              expect(
                preview!.entityTombstones.map((e) => e.entityKey).toSet(),
                equals({
                  buildFavoriteFolderTombstoneKey(
                      mapName: 'MapSame', nameKey: '战术夹'),
                  buildFavoriteFolderTombstoneKey(
                      mapName: 'MapDiff', nameKey: '战术夹'),
                }),
              );
              expect(preview.favoriteFolders, hasLength(2));
              await remoteService.importFromPreview(
                preview,
                const {'same-new-g1', 'diff-new-g1'},
                mode: ImportPackageMode.lanSync,
              );

              final sameOld = await isarB.grenades
                  .filter()
                  .uniqueIdEqualTo('same-old-g1')
                  .findFirst();
              final diffOld = await isarB.grenades
                  .filter()
                  .uniqueIdEqualTo('diff-old-g1')
                  .findFirst();
              expect(sameOld!.isFavorite, isFalse);
              expect(sameOld.favoriteFolderId, isNull);
              expect(diffOld!.isFavorite, isFalse);
              expect(diffOld.favoriteFolderId, isNull);

              final mapSame2 = await isarB.gameMaps
                  .filter()
                  .nameEqualTo('MapSame')
                  .findFirst();
              final mapDiff2 = await isarB.gameMaps
                  .filter()
                  .nameEqualTo('MapDiff')
                  .findFirst();
              final sameFolder = await isarB.favoriteFolders
                  .filter()
                  .mapIdEqualTo(mapSame2!.id)
                  .findFirst();
              final diffFolder = await isarB.favoriteFolders
                  .filter()
                  .mapIdEqualTo(mapDiff2!.id)
                  .findFirst();
              expect(sameFolder!.sortOrder, 2);
              expect(sameFolder.updatedAt.millisecondsSinceEpoch, t2);
              expect(diffFolder!.sortOrder, 9);
              expect(diffFolder.updatedAt.millisecondsSinceEpoch, t2);

              // 刷新接收端最新清单，验证第二次增量同步收敛为空包
              final convergedManifest =
                  await remoteService.buildLanSyncManifest(
                mapKeys: {
                  normalizeMapNameKey('MapSame'),
                  normalizeMapNameKey('MapDiff'),
                },
              );
              remoteManifestJson = convergedManifest.toManifestJson();
            });

            for (var i = 0; i < 40; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 30)));
              await tester.pump(const Duration(milliseconds: 100));
              final ss = tester
                  .widget<LanSyncSendSection>(find.byType(LanSyncSendSection));
              if (!ss.isSendingAll && !ss.isScanningDevices) break;
            }
            ScaffoldMessenger.of(tester.element(find.byType(LanSyncScreen)))
                .clearSnackBars();
            await tester.pump();

            tester
                .widget<LanSyncSendSection>(find.byType(LanSyncSendSection))
                .onSendToHostPort(
                  '127.0.0.1',
                  server.port,
                );
            await tester.pump();
            for (var i = 0; i < 360; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 50)));
              await tester.pump(const Duration(milliseconds: 200));
              final ss = tester
                  .widget<LanSyncSendSection>(find.byType(LanSyncSendSection));
              if (!ss.isSendingAll &&
                  find.text('当前范围没有可同步的增量变更').evaluate().isNotEmpty) {
                break;
              }
            }
            final secondSnacks = find
                .descendant(
                    of: find.byType(SnackBar), matching: find.byType(Text))
                .evaluate()
                .map((e) => (e.widget as Text).data)
                .toList();
            expect(
              find.text('当前范围没有可同步的增量变更'),
              findsOneWidget,
              reason:
                  'uploadCount=$uploadCount secondSnacks=$secondSnacks hitPaths=$hitPaths',
            );
            expect(uploadCount, 1);

            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump(const Duration(seconds: 2));
            expect(tester.takeException(), isNull);
          } finally {
            await tester.runAsync(() async {
              await server?.close(force: true);
            });
          }
        }, _DirectHttpOverrides());
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          if (isarA.isOpen) await isarA.close(deleteFromDisk: true);
          if (isarB.isOpen) await isarB.close(deleteFromDisk: true);
          for (var i = 0; i < 10; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 30));
            final lockedA = await dbDirA.exists() &&
                await dbDirA
                    .list(recursive: true, followLinks: false)
                    .any((e) => e.path.endsWith('.isar-lck'));
            final lockedB = await dbDirB.exists() &&
                await dbDirB
                    .list(recursive: true, followLinks: false)
                    .any((e) => e.path.endsWith('.isar-lck'));
            if (!lockedA && !lockedB) break;
          }
          if (await dbDirA.exists()) await dbDirA.delete(recursive: true);
          if (await dbDirB.exists()) await dbDirB.delete(recursive: true);
          if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
        });
      }
    });

    testWidgets(
      '收藏夹 B->C 改名同时重建 B 增量同步下发完整链并单次收敛，下游断链时精确拦截',
      timeout: const Timeout(Duration(seconds: 60)),
      (tester) async {
      tester.view.physicalSize = const Size(1280, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final dbDirA = Directory.systemTemp.createTempSync('gh_lan_bc_chain_a_');
      final dbDirB = Directory.systemTemp.createTempSync('gh_lan_bc_chain_b_');
      final tmpDir =
          Directory.systemTemp.createTempSync('gh_lan_bc_chain_tmp_');
      _mockTempPathProvider(tmpDir);
      late Isar isarA;
      late Isar isarB;
      try {
        await tester.runAsync(() async {
          final ts = DateTime.now().microsecondsSinceEpoch;
          isarA = await _openTestIsar(dbDirA, 'bc_chain_a_$ts');
          isarB = await _openTestIsar(dbDirB, 'bc_chain_b_$ts');
        });

        final t0 = DateTime(2026, 11, 26, 10, 0).millisecondsSinceEpoch;
        final t1 = DateTime(2026, 11, 26, 10, 5).millisecondsSinceEpoch;
        final t2 = DateTime(2026, 11, 26, 10, 10).millisecondsSinceEpoch;
        late Map<String, dynamic> remoteManifestJson;

        await tester.runAsync(() async {
          final mapA = GameMap(name: 'MapChain', backgroundPath: '');
          final layerA = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isarA.writeTxn(() async {
            await isarA.gameMaps.put(mapA);
            await isarA.mapLayers.put(layerA);
            layerA.map.value = mapA;
            await layerA.map.save();
            mapA.layers.add(layerA);
            await mapA.layers.save();

            final folderC = FavoriteFolder(
              mapId: mapA.id,
              name: 'C',
              nameKey: 'c',
              sortOrder: 1,
              created: DateTime.fromMillisecondsSinceEpoch(t1),
              updated: DateTime.fromMillisecondsSinceEpoch(t1),
            );
            final rebuiltB = FavoriteFolder(
              mapId: mapA.id,
              name: 'B',
              nameKey: 'b',
              sortOrder: 3,
              created: DateTime.fromMillisecondsSinceEpoch(t2),
              updated: DateTime.fromMillisecondsSinceEpoch(t2),
            );
            await isarA.favoriteFolders.putAll([folderC, rebuiltB]);
          });

          await LanSyncLocalStore().upsertEntityTombstones([
            LanSyncEntityTombstoneEntry(
              entityType: LanSyncEntityTombstoneType.favoriteFolder,
              entityKey: buildFavoriteFolderTombstoneKey(
                  mapName: 'MapChain', nameKey: 'b'),
              mapName: 'MapChain',
              deletedAt: t1,
              payload: const {
                'nameKey': 'b',
                'renamedToNameKey': 'c',
                'renamedToName': 'C',
              },
            ),
          ]);

          final mapB = GameMap(name: 'MapChain', backgroundPath: '');
          final layerB = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isarB.writeTxn(() async {
            await isarB.gameMaps.put(mapB);
            await isarB.mapLayers.put(layerB);
            layerB.map.value = mapB;
            await layerB.map.save();
            mapB.layers.add(layerB);
            await mapB.layers.save();
            final remoteB = FavoriteFolder(
              mapId: mapB.id,
              name: 'B',
              nameKey: 'b',
              sortOrder: 1,
              created: DateTime.fromMillisecondsSinceEpoch(t0),
              updated: DateTime.fromMillisecondsSinceEpoch(t0),
            );
            await isarB.favoriteFolders.put(remoteB);
            final oldG = Grenade(
              title: '旧B道具',
              type: GrenadeType.smoke,
              xRatio: 0.25,
              yRatio: 0.25,
              isFavorite: true,
              uniqueId: 'bc-old-g1',
              created: DateTime.fromMillisecondsSinceEpoch(t0),
              updated: DateTime.fromMillisecondsSinceEpoch(t0),
            )..favoriteFolderId = remoteB.id;
            await isarB.grenades.put(oldG);
            oldG.layer.value = layerB;
            await oldG.layer.save();
          });

          remoteManifestJson = (await DataService(isarB).buildLanSyncManifest(
            mapKeys: {normalizeMapNameKey('MapChain')},
          ))
              .toManifestJson();
        });

        await HttpOverrides.runWithHttpOverrides(() async {
          List<int>? uploadedBytes;
          var uploadCount = 0;
          final hitPaths = <String>[];
          final uploadedDone = Completer<void>();
          final server = await tester.runAsync(
            () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
          );
          try {
            server!.listen((req) async {
              hitPaths.add(req.uri.path);
              if (req.uri.path == '/v1/transfer/manifest') {
                await req.drain<void>();
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response
                    .write(jsonEncode({'ok': true, ...remoteManifestJson}));
                await req.response.close();
                return;
              }
              if (req.uri.path == '/v1/transfer/request') {
                await req.drain<void>();
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response.write(
                  jsonEncode({
                    'ok': true,
                    'requestId': 'req-bc-1',
                    'status': 'pending'
                  }),
                );
                await req.response.close();
                return;
              }
              if (req.uri.path == '/v1/transfer/request_status') {
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response.write(
                  jsonEncode({
                    'ok': true,
                    'requestId': 'req-bc-1',
                    'status':
                        uploadedDone.isCompleted ? 'imported' : 'approved',
                  }),
                );
                await req.response.close();
                return;
              }
              if (req.uri.path == '/v1/transfer/package') {
                final bytes = <int>[];
                await for (final chunk in req) {
                  bytes.addAll(chunk);
                }
                uploadedBytes = bytes;
                uploadCount++;
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response.write(
                    jsonEncode({'ok': true, 'syncEnvelopeId': 'env-bc-1'}));
                await req.response.close();
                if (!uploadedDone.isCompleted) uploadedDone.complete();
                return;
              }
              req.response.statusCode = HttpStatus.notFound;
              await req.response.close();
            });

            await tester.pumpWidget(
              ProviderScope(
                overrides: [isarProvider.overrideWithValue(isarA)],
                child: MaterialApp(
                    home: LanSyncScreen(interfaceLister: _emptyTestInterfaces)),
              ),
            );
            for (var i = 0; i < 60; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 50)));
              await tester.pump(const Duration(milliseconds: 100));
              if (find.text('增量').evaluate().isNotEmpty &&
                  find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
                final ss = tester.widget<LanSyncSendSection>(
                    find.byType(LanSyncSendSection));
                if (!ss.isLoadingLocal && !ss.isScanningDevices) break;
              }
            }
            await tester.ensureVisible(find.text('增量'));
            await tester.tap(find.text('增量'));
            await tester.pump();

            tester
                .widget<LanSyncSendSection>(find.byType(LanSyncSendSection))
                .onSendToHostPort(
                  '127.0.0.1',
                  server.port,
                );
            await tester.pump();
            for (var i = 0; i < 160 && !uploadedDone.isCompleted; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 50)));
              await tester.pump(const Duration(milliseconds: 200));
            }
            expect(uploadedDone.isCompleted, isTrue);

            final pkgFile =
                File(p.join(tmpDir.path, 'uploaded_bc_chain.cs2pkg'))
                  ..writeAsBytesSync(uploadedBytes!);
            await tester.runAsync(() async {
              final remoteService = DataService(isarB);
              final preview = await remoteService.previewPackage(
                pkgFile.path,
                mode: ImportPackageMode.lanSync,
              );
              expect(preview, isNotNull);
              expect(
                preview!.entityTombstones.map((e) => e.entityKey).toList(),
                [
                  buildFavoriteFolderTombstoneKey(
                      mapName: 'MapChain', nameKey: 'b')
                ],
              );
              expect(preview.favoriteFolders.map((e) => e.nameKey).toSet(),
                  equals({'c', 'b'}));
              await remoteService.importFromPreview(
                preview,
                const {},
                mode: ImportPackageMode.lanSync,
              );

              final mapB2 = await isarB.gameMaps
                  .filter()
                  .nameEqualTo('MapChain')
                  .findFirst();
              final foldersB = await isarB.favoriteFolders
                  .filter()
                  .mapIdEqualTo(mapB2!.id)
                  .findAll();
              final folderC = foldersB.firstWhere((f) => f.nameKey == 'c');
              final folderB = foldersB.firstWhere((f) => f.nameKey == 'b');
              expect(folderB.sortOrder, 3);
              expect(folderB.updatedAt.millisecondsSinceEpoch, t2);
              final movedG = await isarB.grenades
                  .filter()
                  .uniqueIdEqualTo('bc-old-g1')
                  .findFirst();
              expect(movedG!.favoriteFolderId, folderC.id);

              // 同步 bc-old-g1 更新回发送端，验证第二次增量同步收敛为空
              final syncedRemoteG = await isarA.grenades
                  .filter()
                  .uniqueIdEqualTo('bc-old-g1')
                  .findFirst();
              if (syncedRemoteG == null) {
                await isarA.writeTxn(() async {
                  final layerA = await isarA.mapLayers.where().findFirst();
                  final gCopy = Grenade(
                    title: movedG.title,
                    type: movedG.type,
                    xRatio: movedG.xRatio,
                    yRatio: movedG.yRatio,
                    isFavorite: true,
                    uniqueId: movedG.uniqueId,
                    created: movedG.createdAt,
                    updated: movedG.updatedAt,
                  )..favoriteFolderId = (await isarA.favoriteFolders
                          .filter()
                          .nameKeyEqualTo('c')
                          .findFirst())!
                      .id;
                  await isarA.grenades.put(gCopy);
                  gCopy.layer.value = layerA;
                  await gCopy.layer.save();
                });
              }
              remoteManifestJson = (await remoteService.buildLanSyncManifest(
                mapKeys: {normalizeMapNameKey('MapChain')},
              ))
                  .toManifestJson();
            });

            for (var i = 0; i < 40; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 30)));
              await tester.pump(const Duration(milliseconds: 100));
              final ss = tester
                  .widget<LanSyncSendSection>(find.byType(LanSyncSendSection));
              if (!ss.isSendingAll && !ss.isScanningDevices) break;
            }
            ScaffoldMessenger.of(tester.element(find.byType(LanSyncScreen)))
                .clearSnackBars();
            await tester.pump();
            tester
                .widget<LanSyncSendSection>(find.byType(LanSyncSendSection))
                .onSendToHostPort(
                  '127.0.0.1',
                  server.port,
                );
            await tester.pump();
            for (var i = 0; i < 160; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 50)));
              await tester.pump(const Duration(milliseconds: 100));
              final ss = tester
                  .widget<LanSyncSendSection>(find.byType(LanSyncSendSection));
              if (!ss.isSendingAll &&
                  find.text('当前范围没有可同步的增量变更').evaluate().isNotEmpty) {
                break;
              }
            }
            final secondSnacks = find
                .descendant(
                    of: find.byType(SnackBar), matching: find.byType(Text))
                .evaluate()
                .map((e) => (e.widget as Text).data)
                .toList();
            expect(
              find.text('当前范围没有可同步的增量变更'),
              findsOneWidget,
              reason:
                  'uploadCount=$uploadCount secondSnacks=$secondSnacks hitPaths=$hitPaths',
            );
            expect(uploadCount, 1);

            // 构造损坏的下游改名链：删除 C 使 B->C 悬空且旧夹 B 时间戳早于墓碑，验证整链被拦截不下发
            await tester.runAsync(() async {
              await isarA.writeTxn(() async {
                final c = await isarA.favoriteFolders
                    .filter()
                    .nameKeyEqualTo('c')
                    .findFirst();
                if (c != null) await isarA.favoriteFolders.delete(c.id);
                final b = await isarA.favoriteFolders
                    .filter()
                    .nameKeyEqualTo('b')
                    .findFirst();
                if (b != null) await isarA.favoriteFolders.delete(b.id);
              });
              await isarB.writeTxn(() async {
                final c = await isarB.favoriteFolders
                    .filter()
                    .nameKeyEqualTo('c')
                    .findFirst();
                if (c != null) await isarB.favoriteFolders.delete(c.id);
                final b = await isarB.favoriteFolders
                    .filter()
                    .nameKeyEqualTo('b')
                    .findFirst();
                if (b != null) {
                  b.updatedAt = DateTime.fromMillisecondsSinceEpoch(t0);
                  await isarB.favoriteFolders.put(b);
                }
              });
              remoteManifestJson =
                  (await DataService(isarB).buildLanSyncManifest(
                mapKeys: {normalizeMapNameKey('MapChain')},
              ))
                      .toManifestJson();
            });

            ScaffoldMessenger.of(tester.element(find.byType(LanSyncScreen)))
                .clearSnackBars();
            await tester.pump();
            tester
                .widget<LanSyncSendSection>(find.byType(LanSyncSendSection))
                .onSendToHostPort(
                  '127.0.0.1',
                  server.port,
                );
            await tester.pump();
            for (var i = 0; i < 160; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 50)));
              await tester.pump(const Duration(milliseconds: 100));
              final ss = tester
                  .widget<LanSyncSendSection>(find.byType(LanSyncSendSection));
              if (!ss.isSendingAll &&
                  find.text('当前范围没有可同步的增量变更').evaluate().isNotEmpty) {
                break;
              }
            }
            expect(find.text('当前范围没有可同步的增量变更'), findsOneWidget);
            expect(uploadCount, 1);

            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump(const Duration(seconds: 2));
            expect(tester.takeException(), isNull);
          } finally {
            await tester.runAsync(() async {
              await server?.close(force: true);
            });
          }
        }, _DirectHttpOverrides());
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          if (isarA.isOpen) await isarA.close(deleteFromDisk: true);
          if (isarB.isOpen) await isarB.close(deleteFromDisk: true);
          for (var i = 0; i < 10; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 30));
            final lockedA = await dbDirA.exists() &&
                await dbDirA
                    .list(recursive: true, followLinks: false)
                    .any((e) => e.path.endsWith('.isar-lck'));
            final lockedB = await dbDirB.exists() &&
                await dbDirB
                    .list(recursive: true, followLinks: false)
                    .any((e) => e.path.endsWith('.isar-lck'));
            if (!lockedA && !lockedB) break;
          }
          if (await dbDirA.exists()) await dbDirA.delete(recursive: true);
          if (await dbDirB.exists()) await dbDirB.delete(recursive: true);
          if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
        });
      }
    });

    testWidgets(
      'ImpactGroup、系统标签与默认区域删后重导入重建同键实体增量同步清理接收端黑名单并单次收敛',
      timeout: const Timeout(Duration(seconds: 60)),
      (tester) async {
      tester.view.physicalSize = const Size(1280, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final dbDirA =
          Directory.systemTemp.createTempSync('gh_lan_sys_reimport_a_');
      final dbDirB =
          Directory.systemTemp.createTempSync('gh_lan_sys_reimport_b_');
      final tmpDir =
          Directory.systemTemp.createTempSync('gh_lan_sys_reimport_tmp_');
      _mockTempPathProvider(tmpDir);
      late Isar isarA;
      late Isar isarB;
      try {
        await tester.runAsync(() async {
          final ts = DateTime.now().microsecondsSinceEpoch;
          isarA = await _openTestIsar(dbDirA, 'sys_reimport_a_$ts');
          isarB = await _openTestIsar(dbDirB, 'sys_reimport_b_$ts');
        });

        final t0 = DateTime(2026, 11, 26, 11, 0);
        final t1 = DateTime(2026, 11, 26, 11, 5);
        final t2 = DateTime(2026, 11, 26, 11, 10);
        late GameMap mapA;
        late GameMap mapB;
        late String sysTagUuid;
        late String builtinAreaUuid;
        late String impactEntityKey;
        late Map<String, dynamic> remoteManifestJson;

        await tester.runAsync(() async {
          mapA = GameMap(
            name: 'Mirage',
            backgroundPath: 'assets/maps/mirage.png',
            iconPath: 'assets/icons/mirage_icon.svg',
          );
          final layerA = MapLayer(
            name: 'Default',
            assetPath: 'assets/maps/mirage.png',
            sortOrder: 0,
          );
          await isarA.writeTxn(() async {
            await isarA.gameMaps.put(mapA);
            await isarA.mapLayers.put(layerA);
            layerA.map.value = mapA;
            await layerA.map.save();
            mapA.layers.add(layerA);
            await mapA.layers.save();
          });
          await SystemTagEnsurer(isarA).ensureForAllMaps();
          await TagService(isarA)
              .initializeBuiltinAreaMetadataForAllMaps(forceOverwrite: true);

          final ctTagA =
              (await isarA.tags.filter().mapIdEqualTo(mapA.id).findAll())
                  .firstWhere(
                      (t) => t.isSystem && t.dimension != TagDimension.area);
          final areaA =
              (await isarA.mapAreas.filter().mapIdEqualTo(mapA.id).findAll())
                  .first;
          final areaTagA = (await isarA.tags.get(areaA.tagId))!;
          sysTagUuid = ctTagA.tagUuid;
          builtinAreaUuid = areaTagA.tagUuid;

          final groupA = ImpactGroup(
            name: 'A点过点烟',
            type: GrenadeType.smoke,
            impactXRatio: 0.42,
            impactYRatio: 0.58,
            layerId: layerA.id,
            created: t2,
            updated: t2,
          );
          await isarA.writeTxn(() async {
            await isarA.impactGroups.put(groupA);
            final allTagsA =
                await isarA.tags.filter().mapIdEqualTo(mapA.id).findAll();
            for (final t in allTagsA) {
              t.updatedAt = t2;
            }
            await isarA.tags.putAll(allTagsA);
            final allAreasA =
                await isarA.mapAreas.filter().mapIdEqualTo(mapA.id).findAll();
            for (final a in allAreasA) {
              a.updatedAt = t2;
            }
            await isarA.mapAreas.putAll(allAreasA);
          });

          impactEntityKey = buildImpactGroupTombstoneKey(
            mapName: 'Mirage',
            layerName: 'Default',
            type: GrenadeType.smoke,
            name: 'A点过点烟',
            impactXRatio: 0.42,
            impactYRatio: 0.58,
          );

          // B 端先占位一个无关地图使 Mirage 的 mapId != 1，隔离 SharedPreferences 黑名单键
          final dummyMap = GameMap(name: 'DummySpacer', backgroundPath: '');
          mapB = GameMap(
            name: 'Mirage',
            backgroundPath: 'assets/maps/mirage.png',
            iconPath: 'assets/icons/mirage_icon.svg',
          );
          final layerB = MapLayer(
            name: 'Default',
            assetPath: 'assets/maps/mirage.png',
            sortOrder: 0,
          );
          await isarB.writeTxn(() async {
            await isarB.gameMaps.putAll([dummyMap, mapB]);
            await isarB.mapLayers.put(layerB);
            layerB.map.value = mapB;
            await layerB.map.save();
            mapB.layers.add(layerB);
            await mapB.layers.save();
          });
          await SystemTagEnsurer(isarB).ensureForAllMaps();
          await TagService(isarB)
              .initializeBuiltinAreaMetadataForAllMaps(forceOverwrite: true);
          // 接收端完成初始化后再写入发送端墓碑，避免同进程共享 SharedPreferences 反冲清空墓碑
          await LanSyncLocalStore().upsertEntityTombstones([
            LanSyncEntityTombstoneEntry(
              entityType: LanSyncEntityTombstoneType.tag,
              entityKey: sysTagUuid,
              mapName: 'Mirage',
              deletedAt: t1.millisecondsSinceEpoch,
              payload: {
                'tagUuid': sysTagUuid,
                'tagName': ctTagA.name,
                'dimension': ctTagA.dimension
              },
            ),
            LanSyncEntityTombstoneEntry(
              entityType: LanSyncEntityTombstoneType.area,
              entityKey: buildAreaTombstoneKey(
                  tagUuid: builtinAreaUuid, layerName: 'Default'),
              mapName: 'Mirage',
              deletedAt: t1.millisecondsSinceEpoch,
              payload: {'tagUuid': builtinAreaUuid, 'layerName': 'Default'},
            ),
            LanSyncEntityTombstoneEntry(
              entityType: LanSyncEntityTombstoneType.impactGroup,
              entityKey: impactEntityKey,
              mapName: 'Mirage',
              deletedAt: t1.millisecondsSinceEpoch,
              payload: {
                'layerName': 'Default',
                'name': 'A点过点烟',
                'type': GrenadeType.smoke,
                'impactXRatio': 0.42,
                'impactYRatio': 0.58,
              },
            ),
          ]);
          await isarB.writeTxn(() async {
            await isarB.impactGroups.put(
              ImpactGroup(
                name: 'A点过点烟',
                type: GrenadeType.smoke,
                impactXRatio: 0.42,
                impactYRatio: 0.58,
                layerId: layerB.id,
                created: t0,
                updated: t0,
              ),
            );
            final tagsB =
                await isarB.tags.filter().mapIdEqualTo(mapB.id).findAll();
            for (final t in tagsB) {
              t.updatedAt = t0;
            }
            await isarB.tags.putAll(tagsB);
            final areasB =
                await isarB.mapAreas.filter().mapIdEqualTo(mapB.id).findAll();
            for (final a in areasB) {
              a.updatedAt = t0;
            }
            await isarB.mapAreas.putAll(areasB);
          });
          // 预先在接收端黑名单记录已删系统标签与默认区域，验证重导入同步后一并清理
          await SystemTagEnsurer(isarB)
              .markDeletedSystemTagUuid(mapB.id, sysTagUuid);
          await SystemTagEnsurer(isarB)
              .markDeletedBuiltinAreaKey(mapB.id, builtinAreaUuid, 'Default');

          remoteManifestJson = (await DataService(isarB).buildLanSyncManifest(
            mapKeys: {normalizeMapNameKey('Mirage')},
          ))
              .toManifestJson();
        });

        await HttpOverrides.runWithHttpOverrides(() async {
          List<int>? uploadedBytes;
          var uploadCount = 0;
          final hitPaths = <String>[];
          final uploadedDone = Completer<void>();
          final server = await tester.runAsync(
            () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
          );
          try {
            server!.listen((req) async {
              hitPaths.add(req.uri.path);
              if (req.uri.path == '/v1/transfer/manifest') {
                await req.drain<void>();
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response
                    .write(jsonEncode({'ok': true, ...remoteManifestJson}));
                await req.response.close();
                return;
              }
              if (req.uri.path == '/v1/transfer/request') {
                await req.drain<void>();
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response.write(
                  jsonEncode({
                    'ok': true,
                    'requestId': 'req-sys-reimp-1',
                    'status': 'pending'
                  }),
                );
                await req.response.close();
                return;
              }
              if (req.uri.path == '/v1/transfer/request_status') {
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response.write(
                  jsonEncode({
                    'ok': true,
                    'requestId': 'req-sys-reimp-1',
                    'status':
                        uploadedDone.isCompleted ? 'imported' : 'approved',
                  }),
                );
                await req.response.close();
                return;
              }
              if (req.uri.path == '/v1/transfer/package') {
                final bytes = <int>[];
                await for (final chunk in req) {
                  bytes.addAll(chunk);
                }
                uploadedBytes = bytes;
                uploadCount++;
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response.write(jsonEncode(
                    {'ok': true, 'syncEnvelopeId': 'env-sys-reimp-1'}));
                await req.response.close();
                if (!uploadedDone.isCompleted) uploadedDone.complete();
                return;
              }
              req.response.statusCode = HttpStatus.notFound;
              await req.response.close();
            });

            await tester.pumpWidget(
              ProviderScope(
                overrides: [isarProvider.overrideWithValue(isarA)],
                child: MaterialApp(
                    home: LanSyncScreen(interfaceLister: _emptyTestInterfaces)),
              ),
            );
            for (var i = 0; i < 60; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 50)));
              await tester.pump(const Duration(milliseconds: 100));
              if (find.text('增量').evaluate().isNotEmpty &&
                  find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
                final ss = tester.widget<LanSyncSendSection>(
                    find.byType(LanSyncSendSection));
                if (!ss.isLoadingLocal && !ss.isScanningDevices) break;
              }
            }
            await tester.ensureVisible(find.text('增量'));
            await tester.tap(find.text('增量'));
            await tester.pump();

            tester
                .widget<LanSyncSendSection>(find.byType(LanSyncSendSection))
                .onSendToHostPort(
                  '127.0.0.1',
                  server.port,
                );
            await tester.pump();
            for (var i = 0; i < 160 && !uploadedDone.isCompleted; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 50)));
              await tester.pump(const Duration(milliseconds: 200));
            }
            expect(uploadedDone.isCompleted, isTrue);

            final pkgFile =
                File(p.join(tmpDir.path, 'uploaded_sys_reimp.cs2pkg'))
                  ..writeAsBytesSync(uploadedBytes!);
            await tester.runAsync(() async {
              final remoteService = DataService(isarB);
              final preview = await remoteService.previewPackage(
                pkgFile.path,
                mode: ImportPackageMode.lanSync,
              );
              expect(preview, isNotNull);
              expect(
                preview!.entityTombstones.map((e) => e.entityType).toSet(),
                containsAll({
                  LanSyncEntityTombstoneType.tag,
                  LanSyncEntityTombstoneType.area,
                  LanSyncEntityTombstoneType.impactGroup,
                }),
              );
              expect(
                preview.entityTombstones.map((e) => e.entityKey),
                contains(impactEntityKey),
              );
              expect(preview.tags.any((t) => t.tagUuid == sysTagUuid), isTrue);
              expect(preview.areas.any((a) => a.tagUuid == builtinAreaUuid),
                  isTrue);
              expect(
                  preview.impactGroups.any((g) => g.name == 'A点过点烟'), isTrue);

              await remoteService.importFromPreview(
                preview,
                const {},
                mode: ImportPackageMode.lanSync,
              );

              final ensurerB = SystemTagEnsurer(isarB);
              final deletedSysTags =
                  await ensurerB.loadDeletedSystemTagUuids(mapB.id);
              final deletedAreas =
                  await ensurerB.loadDeletedBuiltinAreaKeys(mapB.id);
              expect(deletedSysTags,
                  isNot(contains(sysTagUuid.trim().toLowerCase())));
              expect(
                deletedAreas,
                isNot(contains(SystemTagEnsurer.buildDeletedBuiltinAreaKey(
                    builtinAreaUuid, 'Default'))),
              );
              final restoredTag = await isarB.tags
                  .filter()
                  .mapIdEqualTo(mapB.id)
                  .and()
                  .tagUuidEqualTo(sysTagUuid)
                  .findFirst();
              expect(restoredTag, isNotNull);
              expect(restoredTag!.updatedAt.millisecondsSinceEpoch,
                  t2.millisecondsSinceEpoch);

              final restoredGroup = await isarB.impactGroups
                  .filter()
                  .nameEqualTo('A点过点烟')
                  .findFirst();
              expect(restoredGroup, isNotNull);
              expect(restoredGroup!.updatedAt.millisecondsSinceEpoch,
                  t2.millisecondsSinceEpoch);

              remoteManifestJson = (await remoteService.buildLanSyncManifest(
                mapKeys: {normalizeMapNameKey('Mirage')},
              ))
                  .toManifestJson();
            });

            for (var i = 0; i < 40; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 30)));
              await tester.pump(const Duration(milliseconds: 100));
              final ss = tester
                  .widget<LanSyncSendSection>(find.byType(LanSyncSendSection));
              if (!ss.isSendingAll && !ss.isScanningDevices) break;
            }
            ScaffoldMessenger.of(tester.element(find.byType(LanSyncScreen)))
                .clearSnackBars();
            await tester.pump();
            tester
                .widget<LanSyncSendSection>(find.byType(LanSyncSendSection))
                .onSendToHostPort(
                  '127.0.0.1',
                  server.port,
                );
            await tester.pump();
            for (var i = 0; i < 160; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 50)));
              await tester.pump(const Duration(milliseconds: 100));
              final ss = tester
                  .widget<LanSyncSendSection>(find.byType(LanSyncSendSection));
              if (!ss.isSendingAll &&
                  find.text('当前范围没有可同步的增量变更').evaluate().isNotEmpty) {
                break;
              }
            }
            final secondSnacks = find
                .descendant(
                    of: find.byType(SnackBar), matching: find.byType(Text))
                .evaluate()
                .map((e) => (e.widget as Text).data)
                .toList();
            expect(
              find.text('当前范围没有可同步的增量变更'),
              findsOneWidget,
              reason:
                  'uploadCount=$uploadCount secondSnacks=$secondSnacks hitPaths=$hitPaths',
            );
            expect(uploadCount, 1);

            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump(const Duration(seconds: 2));
            expect(tester.takeException(), isNull);
          } finally {
            await tester.runAsync(() async {
              await server?.close(force: true);
            });
          }
        }, _DirectHttpOverrides());
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          if (isarA.isOpen) await isarA.close(deleteFromDisk: true);
          if (isarB.isOpen) await isarB.close(deleteFromDisk: true);
          for (var i = 0; i < 10; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 30));
            final lockedA = await dbDirA.exists() &&
                await dbDirA
                    .list(recursive: true, followLinks: false)
                    .any((e) => e.path.endsWith('.isar-lck'));
            final lockedB = await dbDirB.exists() &&
                await dbDirB
                    .list(recursive: true, followLinks: false)
                    .any((e) => e.path.endsWith('.isar-lck'));
            if (!lockedA && !lockedB) break;
          }
          if (await dbDirA.exists()) await dbDirA.delete(recursive: true);
          if (await dbDirB.exists()) await dbDirB.delete(recursive: true);
          if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
        });
      }
    });

    testWidgets('LanSyncScreen 发送失败且临时包文件被 Windows 写锁占用删除抛错时正常复位发送状态',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final dbDir = Directory.systemTemp.createTempSync('gh_lan_send_lock_db_');
      final tmpDir =
          Directory.systemTemp.createTempSync('gh_lan_send_lock_tmp_');
      _mockTempPathProvider(tmpDir);
      late Isar isar;
      RandomAccessFile? lockedTempPkg;
      try {
        await tester.runAsync(() async {
          final ts = DateTime.now().microsecondsSinceEpoch;
          isar = await _openTestIsar(dbDir, 'send_lock_$ts');
          final map = GameMap(name: 'Mirage', backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isar.writeTxn(() async {
            await isar.gameMaps.put(map);
            await isar.mapLayers.put(layer);
            layer.map.value = map;
            await layer.map.save();
            map.layers.add(layer);
            await map.layers.save();
            final g = Grenade(
              title: '占锁测试烟',
              type: GrenadeType.smoke,
              xRatio: 0.5,
              yRatio: 0.5,
              uniqueId: 'send-lock-g1',
            );
            await isar.grenades.put(g);
            g.layer.value = layer;
            await g.layer.save();
          });
        });

        await HttpOverrides.runWithHttpOverrides(() async {
          final failedDone = Completer<void>();
          final hitPaths = <String>[];
          final server = await tester.runAsync(
            () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
          );
          try {
            server!.listen((req) async {
              hitPaths.add(req.uri.path);
              if (req.uri.path == '/v1/transfer/request') {
                await req.drain<void>();
                // 在发送失败前对临时目录刚构建的同步包加写锁，模拟 Windows 无法删临时包文件
                final pkgFiles = tmpDir
                    .listSync(recursive: true)
                    .whereType<File>()
                    .where((f) => f.path.toLowerCase().endsWith('.cs2pkg'))
                    .toList();
                if (pkgFiles.isNotEmpty && lockedTempPkg == null) {
                  lockedTempPkg =
                      pkgFiles.first.openSync(mode: FileMode.append);
                }
                req.response.statusCode = HttpStatus.internalServerError;
                req.response.write('simulated request failure');
                await req.response.close();
                if (!failedDone.isCompleted) failedDone.complete();
                return;
              }
              req.response.statusCode = HttpStatus.notFound;
              await req.response.close();
            });

            await tester.pumpWidget(
              ProviderScope(
                overrides: [isarProvider.overrideWithValue(isar)],
                child: MaterialApp(
                    home: LanSyncScreen(interfaceLister: _emptyTestInterfaces)),
              ),
            );
            for (var i = 0; i < 60; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 50)));
              await tester.pump(const Duration(milliseconds: 100));
              if (find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
                final ss = tester.widget<LanSyncSendSection>(
                    find.byType(LanSyncSendSection));
                if (!ss.isLoadingLocal && !ss.isScanningDevices) break;
              }
            }
            ScaffoldMessenger.of(tester.element(find.byType(LanSyncScreen)))
                .clearSnackBars();
            await tester.pump();

            tester
                .widget<LanSyncSendSection>(find.byType(LanSyncSendSection))
                .onSendToHostPort(
                  '127.0.0.1',
                  server.port,
                );
            await tester.pump();

            for (var i = 0; i < 160; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 50)));
              await tester.pump(const Duration(milliseconds: 200));
              final ss = tester
                  .widget<LanSyncSendSection>(find.byType(LanSyncSendSection));
              if (failedDone.isCompleted && !ss.isSendingAll) break;
            }

            final sendSectionAfter = tester.widget<LanSyncSendSection>(
              find.byType(LanSyncSendSection),
            );
            final snackTexts = find
                .descendant(
                    of: find.byType(SnackBar), matching: find.byType(Text))
                .evaluate()
                .map((e) => (e.widget as Text).data)
                .toList();
            expect(hitPaths, contains('/v1/transfer/request'),
                reason: 'snackTexts=$snackTexts');
            expect(lockedTempPkg, isNotNull);
            expect(sendSectionAfter.isSendingAll, isFalse);
            expect(find.textContaining('发送失败'), findsOneWidget);

            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump(const Duration(seconds: 2));
            expect(tester.takeException(), isNull);
          } finally {
            await tester.runAsync(() async {
              await server?.close(force: true);
            });
          }
        }, _DirectHttpOverrides());
      } finally {
        lockedTempPkg?.closeSync();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 200));
        await tester.runAsync(() async {
          await isar.close(deleteFromDisk: true);
          if (await dbDir.exists()) await dbDir.delete(recursive: true);
          if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
        });
      }
    });

    testWidgets('收藏夹往返改名链 P->A(t1)->B(t2)->A(t3) 含远端并发 B 时按本地真相收敛且不误删并发 B',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final dbDirA =
          Directory.systemTemp.createTempSync('gh_lan_roundtrip_chain_a_');
      final dbDirB =
          Directory.systemTemp.createTempSync('gh_lan_roundtrip_chain_b_');
      final tmpDir =
          Directory.systemTemp.createTempSync('gh_lan_roundtrip_chain_tmp_');
      _mockTempPathProvider(tmpDir);
      late Isar isarA;
      late Isar isarB;
      try {
        await tester.runAsync(() async {
          final ts = DateTime.now().microsecondsSinceEpoch;
          isarA = await _openTestIsar(dbDirA, 'roundtrip_a_$ts');
          isarB = await _openTestIsar(dbDirB, 'roundtrip_b_$ts');
        });

        final t0 = DateTime(2026, 11, 26, 12, 0).millisecondsSinceEpoch;
        final t1 = DateTime(2026, 11, 26, 12, 5).millisecondsSinceEpoch;
        final t2 = DateTime(2026, 11, 26, 12, 10).millisecondsSinceEpoch;
        final t3 = DateTime(2026, 11, 26, 12, 15).millisecondsSinceEpoch;
        late Map<String, dynamic> remoteManifestJson;

        await tester.runAsync(() async {
          final mapA = GameMap(name: 'MapRoundTrip', backgroundPath: '');
          final layerA = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isarA.writeTxn(() async {
            await isarA.gameMaps.put(mapA);
            await isarA.mapLayers.put(layerA);
            layerA.map.value = mapA;
            await layerA.map.save();
            mapA.layers.add(layerA);
            await mapA.layers.save();

            // 发送端本地最终仅保留往返合法终点 A(t3)
            final folderA = FavoriteFolder(
              mapId: mapA.id,
              name: 'A',
              nameKey: 'a',
              sortOrder: 5,
              created: DateTime.fromMillisecondsSinceEpoch(t3),
              updated: DateTime.fromMillisecondsSinceEpoch(t3),
            );
            await isarA.favoriteFolders.put(folderA);
          });

          await LanSyncLocalStore().upsertEntityTombstones([
            LanSyncEntityTombstoneEntry(
              entityType: LanSyncEntityTombstoneType.favoriteFolder,
              entityKey: buildFavoriteFolderTombstoneKey(
                  mapName: 'MapRoundTrip', nameKey: 'p'),
              mapName: 'MapRoundTrip',
              deletedAt: t1,
              payload: const {
                'nameKey': 'p',
                'renamedToNameKey': 'a',
                'renamedToName': 'A',
              },
            ),
            LanSyncEntityTombstoneEntry(
              entityType: LanSyncEntityTombstoneType.favoriteFolder,
              entityKey: buildFavoriteFolderTombstoneKey(
                  mapName: 'MapRoundTrip', nameKey: 'a'),
              mapName: 'MapRoundTrip',
              deletedAt: t2,
              payload: const {
                'nameKey': 'a',
                'renamedToNameKey': 'b',
                'renamedToName': 'B',
              },
            ),
            LanSyncEntityTombstoneEntry(
              entityType: LanSyncEntityTombstoneType.favoriteFolder,
              entityKey: buildFavoriteFolderTombstoneKey(
                  mapName: 'MapRoundTrip', nameKey: 'b'),
              mapName: 'MapRoundTrip',
              deletedAt: t3,
              payload: const {
                'nameKey': 'b',
                'renamedToNameKey': 'a',
                'renamedToName': 'A',
              },
            ),
          ]);

          final mapB = GameMap(name: 'MapRoundTrip', backgroundPath: '');
          final layerB = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isarB.writeTxn(() async {
            await isarB.gameMaps.put(mapB);
            await isarB.mapLayers.put(layerB);
            layerB.map.value = mapB;
            await layerB.map.save();
            mapB.layers.add(layerB);
            await mapB.layers.save();

            final remoteP = FavoriteFolder(
              mapId: mapB.id,
              name: 'P',
              nameKey: 'p',
              sortOrder: 1,
              created: DateTime.fromMillisecondsSinceEpoch(t0),
              updated: DateTime.fromMillisecondsSinceEpoch(t0),
            );
            // 远端并发存在更新的 B(t3) 干扰，不应被旧中间跳 A->B 拦截或破坏
            final remoteConcurrentB = FavoriteFolder(
              mapId: mapB.id,
              name: 'B',
              nameKey: 'b',
              sortOrder: 8,
              created: DateTime.fromMillisecondsSinceEpoch(t3),
              updated: DateTime.fromMillisecondsSinceEpoch(t3),
            );
            await isarB.favoriteFolders.putAll([remoteP, remoteConcurrentB]);

            final gFromP = Grenade(
              title: '旧P道具',
              type: GrenadeType.smoke,
              xRatio: 0.2,
              yRatio: 0.2,
              isFavorite: true,
              uniqueId: 'rt-g-p',
              created: DateTime.fromMillisecondsSinceEpoch(t0),
              updated: DateTime.fromMillisecondsSinceEpoch(t0),
            )..favoriteFolderId = remoteP.id;
            final gConcurrentB = Grenade(
              title: '远端并发B道具',
              type: GrenadeType.flash,
              xRatio: 0.6,
              yRatio: 0.6,
              isFavorite: true,
              uniqueId: 'rt-g-b',
              created: DateTime.fromMillisecondsSinceEpoch(t3),
              updated: DateTime.fromMillisecondsSinceEpoch(t3),
            )..favoriteFolderId = remoteConcurrentB.id;
            await isarB.grenades.putAll([gFromP, gConcurrentB]);
            gFromP.layer.value = layerB;
            gConcurrentB.layer.value = layerB;
            await gFromP.layer.save();
            await gConcurrentB.layer.save();
          });

          remoteManifestJson = (await DataService(isarB).buildLanSyncManifest(
            mapKeys: {normalizeMapNameKey('MapRoundTrip')},
          ))
              .toManifestJson();
        });

        await HttpOverrides.runWithHttpOverrides(() async {
          List<int>? uploadedBytes;
          var uploadCount = 0;
          final uploadedDone = Completer<void>();
          final server = await tester.runAsync(
            () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
          );
          try {
            server!.listen((req) async {
              if (req.uri.path == '/v1/transfer/manifest') {
                await req.drain<void>();
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response
                    .write(jsonEncode({'ok': true, ...remoteManifestJson}));
                await req.response.close();
                return;
              }
              if (req.uri.path == '/v1/transfer/request') {
                await req.drain<void>();
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response.write(jsonEncode({
                  'ok': true,
                  'requestId': 'req-rt-1',
                  'status': 'pending',
                }));
                await req.response.close();
                return;
              }
              if (req.uri.path == '/v1/transfer/request_status') {
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response.write(jsonEncode({
                  'ok': true,
                  'requestId': 'req-rt-1',
                  'status': uploadedDone.isCompleted ? 'imported' : 'approved',
                }));
                await req.response.close();
                return;
              }
              if (req.uri.path == '/v1/transfer/package') {
                final bytes = <int>[];
                await for (final chunk in req) {
                  bytes.addAll(chunk);
                }
                uploadedBytes = bytes;
                uploadCount++;
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response.write(
                    jsonEncode({'ok': true, 'syncEnvelopeId': 'env-rt-1'}));
                await req.response.close();
                if (!uploadedDone.isCompleted) uploadedDone.complete();
                return;
              }
              req.response.statusCode = HttpStatus.notFound;
              await req.response.close();
            });

            await tester.pumpWidget(
              ProviderScope(
                overrides: [isarProvider.overrideWithValue(isarA)],
                child: MaterialApp(
                    home: LanSyncScreen(interfaceLister: _emptyTestInterfaces)),
              ),
            );
            for (var i = 0; i < 60; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 50)));
              await tester.pump(const Duration(milliseconds: 100));
              if (find.text('增量').evaluate().isNotEmpty &&
                  find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
                final ss = tester.widget<LanSyncSendSection>(
                    find.byType(LanSyncSendSection));
                if (!ss.isLoadingLocal && !ss.isScanningDevices) break;
              }
            }
            await tester.ensureVisible(find.text('增量'));
            await tester.tap(find.text('增量'));
            await tester.pump();

            tester
                .widget<LanSyncSendSection>(find.byType(LanSyncSendSection))
                .onSendToHostPort('127.0.0.1', server.port);
            await tester.pump();
            for (var i = 0; i < 160 && !uploadedDone.isCompleted; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 50)));
              await tester.pump(const Duration(milliseconds: 200));
            }
            expect(uploadedDone.isCompleted, isTrue);
            expect(uploadCount, 1);

            final pkgFile =
                File(p.join(tmpDir.path, 'uploaded_roundtrip.cs2pkg'))
                  ..writeAsBytesSync(uploadedBytes!);
            await tester.runAsync(() async {
              final remoteService = DataService(isarB);
              final preview = await remoteService.previewPackage(
                pkgFile.path,
                mode: ImportPackageMode.lanSync,
              );
              expect(preview, isNotNull);
              // 仅下发 P->A，本地已落地最终 A(t3) 后不再追踪旧中间跳 A->B
              expect(
                preview!.entityTombstones.map((e) => e.entityKey).toList(),
                [
                  buildFavoriteFolderTombstoneKey(
                      mapName: 'MapRoundTrip', nameKey: 'p')
                ],
              );
              expect(preview.favoriteFolders.map((e) => e.nameKey).toSet(),
                  equals({'a'}));

              await remoteService.importFromPreview(
                preview,
                const {},
                mode: ImportPackageMode.lanSync,
              );

              final mapB2 = await isarB.gameMaps
                  .filter()
                  .nameEqualTo('MapRoundTrip')
                  .findFirst();
              final foldersB = await isarB.favoriteFolders
                  .filter()
                  .mapIdEqualTo(mapB2!.id)
                  .findAll();
              expect(foldersB.any((f) => f.nameKey == 'p'), isFalse);
              final folderA = foldersB.firstWhere((f) => f.nameKey == 'a');
              final folderB = foldersB.firstWhere((f) => f.nameKey == 'b');
              expect(folderA.sortOrder, 5);
              expect(folderA.updatedAt.millisecondsSinceEpoch, t3);
              expect(folderB.sortOrder, 8);
              final movedG = await isarB.grenades
                  .filter()
                  .uniqueIdEqualTo('rt-g-p')
                  .findFirst();
              final keptG = await isarB.grenades
                  .filter()
                  .uniqueIdEqualTo('rt-g-b')
                  .findFirst();
              expect(movedG!.favoriteFolderId, folderA.id);
              expect(keptG!.favoriteFolderId, folderB.id);

              remoteManifestJson = (await remoteService.buildLanSyncManifest(
                mapKeys: {normalizeMapNameKey('MapRoundTrip')},
              ))
                  .toManifestJson();
            });

            for (var i = 0; i < 40; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 30)));
              await tester.pump(const Duration(milliseconds: 100));
              final ss = tester
                  .widget<LanSyncSendSection>(find.byType(LanSyncSendSection));
              if (!ss.isSendingAll && !ss.isScanningDevices) break;
            }
            ScaffoldMessenger.of(tester.element(find.byType(LanSyncScreen)))
                .clearSnackBars();
            await tester.pump();
            tester
                .widget<LanSyncSendSection>(find.byType(LanSyncSendSection))
                .onSendToHostPort('127.0.0.1', server.port);
            await tester.pump();
            for (var i = 0; i < 160; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 50)));
              await tester.pump(const Duration(milliseconds: 100));
              final ss = tester
                  .widget<LanSyncSendSection>(find.byType(LanSyncSendSection));
              if (!ss.isSendingAll &&
                  find.text('当前范围没有可同步的增量变更').evaluate().isNotEmpty) {
                break;
              }
            }
            expect(find.text('当前范围没有可同步的增量变更'), findsOneWidget);
            expect(uploadCount, 1);

            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump(const Duration(seconds: 2));
            expect(tester.takeException(), isNull);
          } finally {
            await tester.runAsync(() async {
              await server?.close(force: true);
            });
          }
        }, _DirectHttpOverrides());
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          if (isarA.isOpen) await isarA.close(deleteFromDisk: true);
          if (isarB.isOpen) await isarB.close(deleteFromDisk: true);
          for (var i = 0; i < 10; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 30));
            final lockedA = await dbDirA.exists() &&
                await dbDirA
                    .list(recursive: true, followLinks: false)
                    .any((e) => e.path.endsWith('.isar-lck'));
            final lockedB = await dbDirB.exists() &&
                await dbDirB
                    .list(recursive: true, followLinks: false)
                    .any((e) => e.path.endsWith('.isar-lck'));
            if (!lockedA && !lockedB) break;
          }
          if (await dbDirA.exists()) await dbDirA.delete(recursive: true);
          if (await dbDirB.exists()) await dbDirB.delete(recursive: true);
          if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
        });
      }
    });

    testWidgets('收藏夹悬空改名起点被拦截，且下游链路 localFolder 为 null 时不再短路漏检远端目标冲突',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final dbDirA =
          Directory.systemTemp.createTempSync('gh_lan_dangling_null_a_');
      final dbDirB =
          Directory.systemTemp.createTempSync('gh_lan_dangling_null_b_');
      final tmpDir =
          Directory.systemTemp.createTempSync('gh_lan_dangling_null_tmp_');
      _mockTempPathProvider(tmpDir);
      late Isar isarA;
      late Isar isarB;
      try {
        await tester.runAsync(() async {
          final ts = DateTime.now().microsecondsSinceEpoch;
          isarA = await _openTestIsar(dbDirA, 'dangling_null_a_$ts');
          isarB = await _openTestIsar(dbDirB, 'dangling_null_b_$ts');
        });

        final t0 = DateTime(2026, 11, 26, 13, 0).millisecondsSinceEpoch;
        final t1 = DateTime(2026, 11, 26, 13, 5).millisecondsSinceEpoch;
        final t2 = DateTime(2026, 11, 26, 13, 10).millisecondsSinceEpoch;
        final t3 = DateTime(2026, 11, 26, 13, 15).millisecondsSinceEpoch;
        late Map<String, dynamic> remoteManifestJson;

        await tester.runAsync(() async {
          final mapA = GameMap(name: 'MapConflict', backgroundPath: '');
          final layerA = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isarA.writeTxn(() async {
            await isarA.gameMaps.put(mapA);
            await isarA.mapLayers.put(layerA);
            layerA.map.value = mapA;
            await layerA.map.save();
            mapA.layers.add(layerA);
            await mapA.layers.save();
          });
          // 先测悬空起点 X->Y：本地既无 X 也无 Y
          await LanSyncLocalStore().upsertEntityTombstones([
            LanSyncEntityTombstoneEntry(
              entityType: LanSyncEntityTombstoneType.favoriteFolder,
              entityKey: buildFavoriteFolderTombstoneKey(
                  mapName: 'MapConflict', nameKey: 'x'),
              mapName: 'MapConflict',
              deletedAt: t1,
              payload: const {
                'nameKey': 'x',
                'renamedToNameKey': 'y',
                'renamedToName': 'Y',
              },
            ),
          ]);

          final mapB = GameMap(name: 'MapConflict', backgroundPath: '');
          final layerB = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isarB.writeTxn(() async {
            await isarB.gameMaps.put(mapB);
            await isarB.mapLayers.put(layerB);
            layerB.map.value = mapB;
            await layerB.map.save();
            mapB.layers.add(layerB);
            await mapB.layers.save();
            final remoteX = FavoriteFolder(
              mapId: mapB.id,
              name: 'X',
              nameKey: 'x',
              sortOrder: 1,
              created: DateTime.fromMillisecondsSinceEpoch(t0),
              updated: DateTime.fromMillisecondsSinceEpoch(t0),
            );
            await isarB.favoriteFolders.put(remoteX);
          });
          remoteManifestJson = (await DataService(isarB).buildLanSyncManifest(
            mapKeys: {normalizeMapNameKey('MapConflict')},
          ))
              .toManifestJson();
        });

        await HttpOverrides.runWithHttpOverrides(() async {
          List<int>? uploadedBytes;
          var uploadCount = 0;
          final uploadedDone = Completer<void>();
          final server = await tester.runAsync(
            () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
          );
          try {
            server!.listen((req) async {
              if (req.uri.path == '/v1/transfer/manifest') {
                await req.drain<void>();
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response
                    .write(jsonEncode({'ok': true, ...remoteManifestJson}));
                await req.response.close();
                return;
              }
              if (req.uri.path == '/v1/transfer/request') {
                await req.drain<void>();
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response.write(jsonEncode({
                  'ok': true,
                  'requestId': 'req-dn-1',
                  'status': 'pending',
                }));
                await req.response.close();
                return;
              }
              if (req.uri.path == '/v1/transfer/request_status') {
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response.write(jsonEncode({
                  'ok': true,
                  'requestId': 'req-dn-1',
                  'status': uploadedDone.isCompleted ? 'imported' : 'approved',
                }));
                await req.response.close();
                return;
              }
              if (req.uri.path == '/v1/transfer/package') {
                final bytes = <int>[];
                await for (final chunk in req) {
                  bytes.addAll(chunk);
                }
                uploadedBytes = bytes;
                uploadCount++;
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response.write(
                    jsonEncode({'ok': true, 'syncEnvelopeId': 'env-dn-1'}));
                await req.response.close();
                if (!uploadedDone.isCompleted) uploadedDone.complete();
                return;
              }
              req.response.statusCode = HttpStatus.notFound;
              await req.response.close();
            });

            await tester.pumpWidget(
              ProviderScope(
                overrides: [isarProvider.overrideWithValue(isarA)],
                child: MaterialApp(
                    home: LanSyncScreen(interfaceLister: _emptyTestInterfaces)),
              ),
            );
            for (var i = 0; i < 60; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 50)));
              await tester.pump(const Duration(milliseconds: 100));
              if (find.text('增量').evaluate().isNotEmpty &&
                  find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
                final ss = tester.widget<LanSyncSendSection>(
                    find.byType(LanSyncSendSection));
                if (!ss.isLoadingLocal && !ss.isScanningDevices) break;
              }
            }
            await tester.ensureVisible(find.text('增量'));
            await tester.tap(find.text('增量'));
            await tester.pump();

            tester
                .widget<LanSyncSendSection>(find.byType(LanSyncSendSection))
                .onSendToHostPort('127.0.0.1', server.port);
            await tester.pump();
            for (var i = 0; i < 160; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 50)));
              await tester.pump(const Duration(milliseconds: 100));
              final ss = tester
                  .widget<LanSyncSendSection>(find.byType(LanSyncSendSection));
              if (!ss.isSendingAll &&
                  find.text('当前范围没有可同步的增量变更').evaluate().isNotEmpty) {
                break;
              }
            }
            expect(find.text('当前范围没有可同步的增量变更'), findsOneWidget);
            expect(uploadCount, 0);

            // 场景2：M->N(t1)->Q(t2) 且本地仅存活 Q(t3)，无 M/N(localFolder==null)，远端有 M(t0) 与并发 Q(t3)
            await tester.runAsync(() async {
              final mapA = (await isarA.gameMaps
                  .filter()
                  .nameEqualTo('MapConflict')
                  .findFirst())!;
              await isarA.writeTxn(() async {
                final folderQ = FavoriteFolder(
                  mapId: mapA.id,
                  name: 'Q',
                  nameKey: 'q',
                  sortOrder: 4,
                  created: DateTime.fromMillisecondsSinceEpoch(t3),
                  updated: DateTime.fromMillisecondsSinceEpoch(t3),
                );
                await isarA.favoriteFolders.put(folderQ);
              });
              await LanSyncLocalStore().upsertEntityTombstones([
                LanSyncEntityTombstoneEntry(
                  entityType: LanSyncEntityTombstoneType.favoriteFolder,
                  entityKey: buildFavoriteFolderTombstoneKey(
                      mapName: 'MapConflict', nameKey: 'm'),
                  mapName: 'MapConflict',
                  deletedAt: t1,
                  payload: const {
                    'nameKey': 'm',
                    'renamedToNameKey': 'n',
                    'renamedToName': 'N',
                  },
                ),
                LanSyncEntityTombstoneEntry(
                  entityType: LanSyncEntityTombstoneType.favoriteFolder,
                  entityKey: buildFavoriteFolderTombstoneKey(
                      mapName: 'MapConflict', nameKey: 'n'),
                  mapName: 'MapConflict',
                  deletedAt: t2,
                  payload: const {
                    'nameKey': 'n',
                    'renamedToNameKey': 'q',
                    'renamedToName': 'Q',
                  },
                ),
              ]);

              final mapB = (await isarB.gameMaps
                  .filter()
                  .nameEqualTo('MapConflict')
                  .findFirst())!;
              await isarB.writeTxn(() async {
                await isarB.favoriteFolders.clear();
                final remoteM = FavoriteFolder(
                  mapId: mapB.id,
                  name: 'M',
                  nameKey: 'm',
                  sortOrder: 1,
                  created: DateTime.fromMillisecondsSinceEpoch(t0),
                  updated: DateTime.fromMillisecondsSinceEpoch(t0),
                );
                final remoteQ = FavoriteFolder(
                  mapId: mapB.id,
                  name: 'Q',
                  nameKey: 'q',
                  sortOrder: 9,
                  created: DateTime.fromMillisecondsSinceEpoch(t3),
                  updated: DateTime.fromMillisecondsSinceEpoch(t3),
                );
                await isarB.favoriteFolders.putAll([remoteM, remoteQ]);
              });
              remoteManifestJson =
                  (await DataService(isarB).buildLanSyncManifest(
                mapKeys: {normalizeMapNameKey('MapConflict')},
              ))
                      .toManifestJson();
            });

            ScaffoldMessenger.of(tester.element(find.byType(LanSyncScreen)))
                .clearSnackBars();
            await tester.pump();
            tester
                .widget<LanSyncSendSection>(find.byType(LanSyncSendSection))
                .onSendToHostPort('127.0.0.1', server.port);
            await tester.pump();
            for (var i = 0; i < 160 && !uploadedDone.isCompleted; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 50)));
              await tester.pump(const Duration(milliseconds: 200));
            }
            expect(uploadedDone.isCompleted, isTrue);
            expect(uploadCount, 1);

            final pkgFile =
                File(p.join(tmpDir.path, 'uploaded_null_downstream.cs2pkg'))
                  ..writeAsBytesSync(uploadedBytes!);
            await tester.runAsync(() async {
              final preview = await DataService(isarB).previewPackage(
                pkgFile.path,
                mode: ImportPackageMode.lanSync,
              );
              expect(preview, isNotNull);
              // 下游 N->Q 因 remoteTarget(Q.t3 >= t2) 被拦截，不因 localFolder(N)==null 短路漏检
              expect(
                preview!.entityTombstones.map((e) => e.entityKey).toList(),
                [
                  buildFavoriteFolderTombstoneKey(
                      mapName: 'MapConflict', nameKey: 'm')
                ],
              );
            });

            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump(const Duration(seconds: 2));
            expect(tester.takeException(), isNull);
          } finally {
            await tester.runAsync(() async {
              await server?.close(force: true);
            });
          }
        }, _DirectHttpOverrides());
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          if (isarA.isOpen) await isarA.close(deleteFromDisk: true);
          if (isarB.isOpen) await isarB.close(deleteFromDisk: true);
          for (var i = 0; i < 10; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 30));
            final lockedA = await dbDirA.exists() &&
                await dbDirA
                    .list(recursive: true, followLinks: false)
                    .any((e) => e.path.endsWith('.isar-lck'));
            final lockedB = await dbDirB.exists() &&
                await dbDirB
                    .list(recursive: true, followLinks: false)
                    .any((e) => e.path.endsWith('.isar-lck'));
            if (!lockedA && !lockedB) break;
          }
          if (await dbDirA.exists()) await dbDirA.delete(recursive: true);
          if (await dbDirB.exists()) await dbDirB.delete(recursive: true);
          if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
        });
      }
    });
  });

  group('第十五轮默认夹迁入链补发与轮询异常自愈/失效快退回归', () {
    testWidgets('自定义夹 moveToDefault 后再删默认夹向无默认夹对端增量同步追踪补发默认夹墓碑',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final dbDirA =
          Directory.systemTemp.createTempSync('gh_lan_move_def_chain_a_');
      final dbDirB =
          Directory.systemTemp.createTempSync('gh_lan_move_def_chain_b_');
      final tmpDir =
          Directory.systemTemp.createTempSync('gh_lan_move_def_chain_tmp_');
      _mockTempPathProvider(tmpDir);
      late Isar isarA;
      late Isar isarB;
      try {
        await tester.runAsync(() async {
          final ts = DateTime.now().microsecondsSinceEpoch;
          isarA = await _openTestIsar(dbDirA, 'move_def_a_$ts');
          isarB = await _openTestIsar(dbDirB, 'move_def_b_$ts');
        });

        final t0 = DateTime(2026, 11, 27, 8, 0).millisecondsSinceEpoch;
        final t1 = DateTime(2026, 11, 27, 8, 5).millisecondsSinceEpoch;
        final t2 = DateTime(2026, 11, 27, 8, 10).millisecondsSinceEpoch;
        final defNameKey =
            normalizeFolderNameKey(FavoriteFolderService.defaultFolderName);
        final customNameKey = normalizeFolderNameKey('战术A');
        late Map<String, dynamic> remoteManifestJson;

        await tester.runAsync(() async {
          final mapA = GameMap(name: 'MapMoveDef', backgroundPath: '');
          final layerA = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isarA.writeTxn(() async {
            await isarA.gameMaps.put(mapA);
            await isarA.mapLayers.put(layerA);
            layerA.map.value = mapA;
            await layerA.map.save();
            mapA.layers.add(layerA);
            await mapA.layers.save();
          });

          // B 端仅保留未同步删除的旧自定义夹，且本地无默认夹
          final mapB = GameMap(name: 'MapMoveDef', backgroundPath: '');
          final layerB = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isarB.writeTxn(() async {
            await isarB.gameMaps.put(mapB);
            await isarB.mapLayers.put(layerB);
            layerB.map.value = mapB;
            await layerB.map.save();
            mapB.layers.add(layerB);
            await mapB.layers.save();
            await isarB.favoriteFolders.put(
              FavoriteFolder(
                mapId: mapB.id,
                name: '战术A',
                nameKey: customNameKey,
                sortOrder: 1,
                created: DateTime.fromMillisecondsSinceEpoch(t0),
                updated: DateTime.fromMillisecondsSinceEpoch(t0),
              ),
            );
          });
          remoteManifestJson = (await DataService(isarB).buildLanSyncManifest(
            mapKeys: {normalizeMapNameKey('MapMoveDef')},
          ))
              .toManifestJson();

          await LanSyncLocalStore().upsertEntityTombstones([
            LanSyncEntityTombstoneEntry(
              entityType: LanSyncEntityTombstoneType.favoriteFolder,
              entityKey: buildFavoriteFolderTombstoneKey(
                mapName: 'MapMoveDef',
                nameKey: customNameKey,
              ),
              mapName: 'MapMoveDef',
              deletedAt: t1,
              payload: {
                'nameKey': customNameKey,
                'deleteStrategy':
                    FavoriteFolderDeleteStrategy.moveToDefault.name,
              },
            ),
            LanSyncEntityTombstoneEntry(
              entityType: LanSyncEntityTombstoneType.favoriteFolder,
              entityKey: buildFavoriteFolderTombstoneKey(
                mapName: 'MapMoveDef',
                nameKey: defNameKey,
              ),
              mapName: 'MapMoveDef',
              deletedAt: t2,
              payload: {
                'nameKey': defNameKey,
                'deleteStrategy': FavoriteFolderDeleteStrategy.unfavorite.name,
              },
            ),
          ]);
        });

        await HttpOverrides.runWithHttpOverrides(() async {
          List<int>? uploadedBytes;
          final uploadedDone = Completer<void>();
          final server = await tester.runAsync(
            () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
          );
          try {
            server!.listen((req) async {
              if (req.uri.path == '/v1/transfer/manifest') {
                await req.drain<void>();
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response
                    .write(jsonEncode({'ok': true, ...remoteManifestJson}));
                await req.response.close();
                return;
              }
              if (req.uri.path == '/v1/transfer/request') {
                await req.drain<void>();
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response.write(jsonEncode({
                  'ok': true,
                  'requestId': 'req-move-def-1',
                  'status': 'pending',
                }));
                await req.response.close();
                return;
              }
              if (req.uri.path == '/v1/transfer/request_status') {
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response.write(jsonEncode({
                  'ok': true,
                  'requestId': 'req-move-def-1',
                  'status': uploadedDone.isCompleted ? 'imported' : 'approved',
                }));
                await req.response.close();
                return;
              }
              if (req.uri.path == '/v1/transfer/package') {
                final bytes = <int>[];
                await for (final chunk in req) {
                  bytes.addAll(chunk);
                }
                uploadedBytes = bytes;
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response.write(
                    jsonEncode({'ok': true, 'syncEnvelopeId': 'env-md-1'}));
                await req.response.close();
                if (!uploadedDone.isCompleted) uploadedDone.complete();
                return;
              }
              req.response.statusCode = HttpStatus.notFound;
              await req.response.close();
            });

            await tester.pumpWidget(
              ProviderScope(
                overrides: [isarProvider.overrideWithValue(isarA)],
                child: MaterialApp(
                    home: LanSyncScreen(interfaceLister: _emptyTestInterfaces)),
              ),
            );
            for (var i = 0; i < 60; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 50)));
              await tester.pump(const Duration(milliseconds: 100));
              if (find.text('增量').evaluate().isNotEmpty &&
                  find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
                final ss = tester.widget<LanSyncSendSection>(
                    find.byType(LanSyncSendSection));
                if (!ss.isLoadingLocal && !ss.isScanningDevices) break;
              }
            }
            await tester.ensureVisible(find.text('增量'));
            await tester.tap(find.text('增量'));
            await tester.pump();

            tester
                .widget<LanSyncSendSection>(find.byType(LanSyncSendSection))
                .onSendToHostPort('127.0.0.1', server.port);
            await tester.pump();
            for (var i = 0; i < 160 && !uploadedDone.isCompleted; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 50)));
              await tester.pump(const Duration(milliseconds: 200));
            }
            expect(uploadedDone.isCompleted, isTrue);

            final pkgFile =
                File(p.join(tmpDir.path, 'uploaded_move_def.cs2pkg'))
                  ..writeAsBytesSync(uploadedBytes!);
            await tester.runAsync(() async {
              final preview = await DataService(isarB).previewPackage(
                pkgFile.path,
                mode: ImportPackageMode.lanSync,
              );
              final keys =
                  preview!.entityTombstones.map((e) => e.entityKey).toSet();
              expect(
                keys,
                containsAll({
                  buildFavoriteFolderTombstoneKey(
                    mapName: 'MapMoveDef',
                    nameKey: customNameKey,
                  ),
                  buildFavoriteFolderTombstoneKey(
                    mapName: 'MapMoveDef',
                    nameKey: defNameKey,
                  ),
                }),
              );
            });

            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump(const Duration(seconds: 2));
            expect(tester.takeException(), isNull);
          } finally {
            await tester.runAsync(() async {
              await server?.close(force: true);
            });
          }
        }, _DirectHttpOverrides());
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          if (isarA.isOpen) await isarA.close(deleteFromDisk: true);
          if (isarB.isOpen) await isarB.close(deleteFromDisk: true);
          if (await dbDirA.exists()) await dbDirA.delete(recursive: true);
          if (await dbDirB.exists()) await dbDirB.delete(recursive: true);
          if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
        });
      }
    });

    testWidgets(
      'LanSyncScreen 轮询遇单次网络异常自愈成功，遇 expired 或 404 立即终止解锁发送界面',
      timeout: const Timeout(Duration(seconds: 60)),
      (tester) async {
      tester.view.physicalSize = const Size(1280, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final dbDir = Directory.systemTemp.createTempSync('gh_lan_poll_heal_');
      final tmpDir = Directory.systemTemp.createTempSync('gh_lan_poll_tmp_');
      _mockTempPathProvider(tmpDir);
      late Isar isar;
      try {
        await tester.runAsync(() async {
          isar = await _openTestIsar(
            dbDir,
            'poll_heal_${DateTime.now().microsecondsSinceEpoch}',
          );
          final map = GameMap(name: 'Mirage', backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isar.writeTxn(() async {
            await isar.gameMaps.put(map);
            await isar.mapLayers.put(layer);
            layer.map.value = map;
            await layer.map.save();
            map.layers.add(layer);
            await map.layers.save();
            final g = Grenade(
              title: '轮询烟',
              type: GrenadeType.smoke,
              xRatio: 0.5,
              yRatio: 0.5,
              uniqueId: 'poll-g1',
            );
            await isar.grenades.put(g);
            g.layer.value = layer;
            await g.layer.save();
          });
        });

        await HttpOverrides.runWithHttpOverrides(() async {
          var statusCalls = 0;
          var phase = 'heal';
          var uploaded = false;
          final server = await tester.runAsync(
            () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
          );
          try {
            server!.listen((req) async {
              if (req.uri.path == '/v1/transfer/request') {
                await req.drain<void>();
                statusCalls = 0;
                uploaded = false;
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response.write(jsonEncode({
                  'ok': true,
                  'requestId': 'req-poll-$phase',
                  'status': 'pending',
                }));
                await req.response.close();
                return;
              }
              if (req.uri.path == '/v1/transfer/request_status') {
                statusCalls++;
                if (phase == 'heal') {
                  if (statusCalls == 1) {
                    final socket = await req.response.detachSocket();
                    socket.destroy();
                    return;
                  }
                  req.response.statusCode = HttpStatus.ok;
                  req.response.headers.contentType = ContentType.json;
                  req.response.write(jsonEncode({
                    'ok': true,
                    'requestId': 'req-poll-heal',
                    'status': uploaded ? 'imported' : 'approved',
                  }));
                  await req.response.close();
                  return;
                }
                if (phase == 'expired') {
                  req.response.statusCode = HttpStatus.ok;
                  req.response.headers.contentType = ContentType.json;
                  req.response.write(jsonEncode({
                    'ok': true,
                    'requestId': 'req-poll-expired',
                    'status': 'expired',
                  }));
                  await req.response.close();
                  return;
                }
                req.response.statusCode = HttpStatus.notFound;
                req.response.headers.contentType = ContentType.json;
                req.response.write(jsonEncode({
                  'ok': false,
                  'message': '请求不存在',
                }));
                await req.response.close();
                return;
              }
              if (req.uri.path == '/v1/transfer/package') {
                await req.drain<void>();
                uploaded = true;
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response.write(jsonEncode({
                  'ok': true,
                  'syncEnvelopeId': 'env-poll-1',
                }));
                await req.response.close();
                return;
              }
              req.response.statusCode = HttpStatus.notFound;
              await req.response.close();
            });

            await tester.pumpWidget(
              ProviderScope(
                overrides: [isarProvider.overrideWithValue(isar)],
                child: MaterialApp(
                    home: LanSyncScreen(interfaceLister: _emptyTestInterfaces)),
              ),
            );
            for (var i = 0; i < 60; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 50)));
              await tester.pump(const Duration(milliseconds: 100));
              if (find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
                final ss = tester.widget<LanSyncSendSection>(
                    find.byType(LanSyncSendSection));
                if (!ss.isLoadingLocal && !ss.isScanningDevices) break;
              }
            }

            // 1) 首轮状态查询断开连接自愈，继续批准并导入成功
            tester
                .widget<LanSyncSendSection>(find.byType(LanSyncSendSection))
                .onSendToHostPort('127.0.0.1', server.port);
            await tester.pump();
            for (var i = 0; i < 160; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 50)));
              await tester.pump(const Duration(milliseconds: 200));
              final ss = tester
                  .widget<LanSyncSendSection>(find.byType(LanSyncSendSection));
              if (uploaded && !ss.isSendingAll) break;
            }
            expect(uploaded, isTrue);
            expect(
              tester
                  .widget<LanSyncSendSection>(find.byType(LanSyncSendSection))
                  .isSendingAll,
              isFalse,
            );
            ScaffoldMessenger.of(tester.element(find.byType(LanSyncScreen)))
                .clearSnackBars();
            await tester.pump();

            // 2) expired 立即终止轮询并解锁发送界面报错
            phase = 'expired';
            tester
                .widget<LanSyncSendSection>(find.byType(LanSyncSendSection))
                .onSendToHostPort('127.0.0.1', server.port);
            await tester.pump();
            for (var i = 0; i < 360; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 50)));
              await tester.pump(const Duration(milliseconds: 200));
              final ss = tester
                  .widget<LanSyncSendSection>(find.byType(LanSyncSendSection));
              if (statusCalls >= 1 && !ss.isSendingAll) break;
            }
            expect(
              tester
                  .widget<LanSyncSendSection>(find.byType(LanSyncSendSection))
                  .isSendingAll,
              isFalse,
            );
            expect(find.textContaining('已过期'), findsOneWidget);
            ScaffoldMessenger.of(tester.element(find.byType(LanSyncScreen)))
                .clearSnackBars();
            await tester.pump();

            // 3) HTTP 404 立即终止轮询并解锁发送界面报错
            phase = 'not_found';
            tester
                .widget<LanSyncSendSection>(find.byType(LanSyncSendSection))
                .onSendToHostPort('127.0.0.1', server.port);
            await tester.pump();
            for (var i = 0; i < 360; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 50)));
              await tester.pump(const Duration(milliseconds: 200));
              final ss = tester
                  .widget<LanSyncSendSection>(find.byType(LanSyncSendSection));
              if (statusCalls >= 1 && !ss.isSendingAll) break;
            }
            expect(
              tester
                  .widget<LanSyncSendSection>(find.byType(LanSyncSendSection))
                  .isSendingAll,
              isFalse,
            );
            expect(find.textContaining('请求不存在'), findsOneWidget);

            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump(const Duration(seconds: 2));
            expect(tester.takeException(), isNull);
          } finally {
            await tester.runAsync(() async {
              await server?.close(force: true);
            });
          }
        }, _DirectHttpOverrides());
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          if (isar.isOpen) await isar.close(deleteFromDisk: true);
          if (await dbDir.exists()) await dbDir.delete(recursive: true);
          if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
        });
      }
    });

    testWidgets('LanSyncScreen 发送打包或解析主机期间销毁页面不会外发传输请求且清理临时包', (tester) async {
      tester.view.physicalSize = const Size(1280, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final dbDir =
          Directory.systemTemp.createTempSync('gh_lan_dispose_send_db_');
      final tmpDir =
          Directory.systemTemp.createTempSync('gh_lan_dispose_send_tmp_');
      var holdTempDir = false;
      final pkgTempRequested = Completer<void>();
      final pkgTempResume = Completer<void>();
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getTemporaryDirectory' ||
            call.method == 'getApplicationDocumentsDirectory' ||
            call.method == 'getApplicationSupportDirectory') {
          if (call.method == 'getTemporaryDirectory' && holdTempDir) {
            holdTempDir = false;
            if (!pkgTempRequested.isCompleted) {
              pkgTempRequested.complete();
            }
            await pkgTempResume.future;
          }
          return tmpDir.path;
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      late Isar isar;
      try {
        await tester.runAsync(() async {
          isar = await _openTestIsar(
            dbDir,
            'dispose_send_${DateTime.now().microsecondsSinceEpoch}',
          );
          final map = GameMap(name: 'Mirage', backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isar.writeTxn(() async {
            await isar.gameMaps.put(map);
            await isar.mapLayers.put(layer);
            layer.map.value = map;
            await layer.map.save();
            map.layers.add(layer);
            await map.layers.save();
            final g = Grenade(
              title: '销毁中止烟',
              type: GrenadeType.smoke,
              xRatio: 0.5,
              yRatio: 0.5,
              uniqueId: 'dispose-send-g1',
            );
            await isar.grenades.put(g);
            g.layer.value = layer;
            await g.layer.save();
          });
        });

        await HttpOverrides.runWithHttpOverrides(() async {
          final hitPaths = <String>[];
          final server = await tester.runAsync(
            () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
          );
          try {
            server!.listen((req) async {
              hitPaths.add(req.uri.path);
              await req.drain<void>();
              req.response.statusCode = HttpStatus.ok;
              await req.response.close();
            });

            // 1) 主机解析挂起期间退出页面，不触发后续清单/传输请求
            await tester.pumpWidget(
              ProviderScope(
                overrides: [isarProvider.overrideWithValue(isar)],
                child: MaterialApp(
                    home: LanSyncScreen(interfaceLister: _emptyTestInterfaces)),
              ),
            );
            for (var i = 0; i < 60; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 50)));
              await tester.pump(const Duration(milliseconds: 100));
              if (find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
                final ss = tester.widget<LanSyncSendSection>(
                    find.byType(LanSyncSendSection));
                if (!ss.isLoadingLocal && !ss.isScanningDevices) break;
              }
            }
            await tester.ensureVisible(find.text('增量'));
            await tester.tap(find.text('增量'));
            await tester.pump();

            tester
                .widget<LanSyncSendSection>(find.byType(LanSyncSendSection))
                .onSendToHostPort('localhost', server.port);
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump(const Duration(seconds: 2));
            await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 300)));
            expect(hitPaths, isEmpty);
            expect(tester.takeException(), isNull);

            // 2) 全量打包挂起期间退出页面，打包完成后不发起 requestTransfer 且清理临时包
            await tester.pumpWidget(
              ProviderScope(
                overrides: [isarProvider.overrideWithValue(isar)],
                child: MaterialApp(
                    home: LanSyncScreen(interfaceLister: _emptyTestInterfaces)),
              ),
            );
            for (var i = 0; i < 60; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 50)));
              await tester.pump(const Duration(milliseconds: 100));
              if (find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
                final ss = tester.widget<LanSyncSendSection>(
                    find.byType(LanSyncSendSection));
                if (!ss.isLoadingLocal && !ss.isScanningDevices) break;
              }
            }

            holdTempDir = true;
            tester
                .widget<LanSyncSendSection>(find.byType(LanSyncSendSection))
                .onSendToHostPort('127.0.0.1', server.port);
            await tester.pump();
            for (var i = 0; i < 120 && !pkgTempRequested.isCompleted; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 50)));
              await tester.pump(const Duration(milliseconds: 50));
            }
            expect(pkgTempRequested.isCompleted, isTrue);

            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump();
            pkgTempResume.complete();
            for (var i = 0; i < 20; i++) {
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 50)));
              await tester.pump(const Duration(milliseconds: 50));
            }

            final leftoverPkgs = tmpDir
                .listSync(recursive: true)
                .whereType<File>()
                .where((f) => f.path.toLowerCase().endsWith('.cs2pkg'))
                .toList();
            expect(hitPaths, isEmpty);
            expect(leftoverPkgs, isEmpty);
            final history = await tester.runAsync(
              () => LanSyncLocalStore().loadHistory(),
            );
            expect(
              history!.where((e) => e.category == 'send'),
              isEmpty,
            );
            expect(tester.takeException(), isNull);
          } finally {
            if (!pkgTempResume.isCompleted) {
              pkgTempResume.complete();
            }
            await tester.runAsync(() async {
              await server?.close(force: true);
            });
          }
        }, _DirectHttpOverrides());
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          if (isar.isOpen) await isar.close(deleteFromDisk: true);
          if (await dbDir.exists()) await dbDir.delete(recursive: true);
          if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
        });
      }
    });

    test('LAN-01/03/06: refreshLocalIps 过滤链路本地地址、stop 清理活跃请求与临时任务、队列满百优先淘汰终态',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_lan_ctrl_fixes_');
      _mockTempPathProvider(tempDir);
      final isar = await _openTestIsar(tempDir, 'lan_ctrl_fixes');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final controller = LanSyncReceiveController(
        isar: isar,
        stableNodeId: 'node_ctrl_fixes',
        interfaceLister: () async => [
          _FakeNetworkInterface(
            name: 'eth0',
            index: 1,
            addresses: [
              InternetAddress('169.254.10.20'),
              InternetAddress('192.168.10.5'),
              InternetAddress('127.0.0.1'),
              InternetAddress('fe80::1'),
            ],
          ),
        ],
      );
      addTearDown(controller.dispose);

      await controller.refreshLocalIps();
      expect(controller.localIps, equals(['192.168.10.5']));

      await HttpOverrides.runWithHttpOverrides(() async {
        await controller.start(preferredPort: 0);
        controller.setRequireAuthForUpload(false);
        final port = controller.port!;

        final reqPending = await LanSyncTransferClient.requestTransfer(
          host: '127.0.0.1',
          port: port,
          fileName: 'p1.cs2pkg',
          sizeBytes: 10,
        );
        final reqApproved = await LanSyncTransferClient.requestTransfer(
          host: '127.0.0.1',
          port: port,
          fileName: 'p2.cs2pkg',
          sizeBytes: 10,
        );
        final reqUploading = await LanSyncTransferClient.requestTransfer(
          host: '127.0.0.1',
          port: port,
          fileName: 'p3.cs2pkg',
          sizeBytes: 10,
        );
        final reqImported = await LanSyncTransferClient.requestTransfer(
          host: '127.0.0.1',
          port: port,
          fileName: 'p4.cs2pkg',
          sizeBytes: 10,
        );
        await controller.approveIncomingRequest(reqApproved.requestId);
        await controller.markIncomingRequestStatus(
          reqUploading.requestId,
          LanIncomingTransferRequestStatus.uploading,
        );
        await controller.markIncomingRequestStatus(
          reqImported.requestId,
          LanIncomingTransferRequestStatus.imported,
          message: '导入完成',
        );

        final client = HttpClient();
        addTearDown(() => client.close(force: true));
        Future<LanReceivedPackageTask> uploadSampleTask(String name) async {
          final req = await LanSyncTransferClient.requestTransfer(
            host: '127.0.0.1',
            port: port,
            fileName: name,
            sizeBytes: 4,
          );
          await controller.approveIncomingRequest(req.requestId);
          final up = await client.post(
            InternetAddress.loopbackIPv4.address,
            port,
            controller.uploadPath,
          );
          up.contentLength = 4;
          up.headers.set('x-transfer-request-id', req.requestId);
          up.add(const [1, 2, 3, 4]);
          final resp = await up.close();
          await resp.drain<void>();
          return controller.tasks.first;
        }

        final receivingTask = await uploadSampleTask('receiving.cs2pkg');
        final failedTask = await uploadSampleTask('failed.cs2pkg');
        final pendingTask = await uploadSampleTask('pending.cs2pkg');
        await controller.markTaskStatus(
          receivingTask.id,
          LanReceiveTaskStatus.receiving,
        );
        await controller.markTaskStatus(
          failedTask.id,
          LanReceiveTaskStatus.failed,
        );

        await controller.stop();
        expect(controller.isRunning, isFalse);
        expect(
          controller.incomingRequests
              .firstWhere((e) => e.id == reqPending.requestId)
              .status,
          LanIncomingTransferRequestStatus.rejected,
        );
        expect(
          controller.incomingRequests
              .firstWhere((e) => e.id == reqPending.requestId)
              .message,
          '接收方已关闭接收模式',
        );
        expect(
          controller.incomingRequests
              .firstWhere((e) => e.id == reqApproved.requestId)
              .status,
          LanIncomingTransferRequestStatus.rejected,
        );
        expect(
          controller.incomingRequests
              .firstWhere((e) => e.id == reqUploading.requestId)
              .status,
          LanIncomingTransferRequestStatus.rejected,
        );
        expect(
          controller.incomingRequests
              .firstWhere((e) => e.id == reqImported.requestId)
              .status,
          LanIncomingTransferRequestStatus.imported,
        );
        expect(controller.tasks.any((e) => e.id == receivingTask.id), isFalse);
        expect(controller.tasks.any((e) => e.id == failedTask.id), isFalse);
        expect(controller.tasks.any((e) => e.id == pendingTask.id), isTrue);
        expect(File(receivingTask.filePath).existsSync(), isFalse);
        expect(File(failedTask.filePath).existsSync(), isFalse);
        expect(File(pendingTask.filePath).existsSync(), isTrue);

        // 重启接收服务验证满 100 条淘汰优先移除终态以保护活跃请求
        await controller.start(preferredPort: 0);
        final restartedPort = controller.port!;
        final activeResp = await LanSyncTransferClient.requestTransfer(
          host: '127.0.0.1',
          port: restartedPort,
          fileName: 'active_protected.cs2pkg',
          sizeBytes: 10,
        );
        for (var i = 0; i < 105; i++) {
          final resp = await LanSyncTransferClient.requestTransfer(
            host: '127.0.0.1',
            port: restartedPort,
            fileName: 'filler_$i.cs2pkg',
            sizeBytes: 10,
          );
          await controller.markIncomingRequestStatus(
            resp.requestId,
            LanIncomingTransferRequestStatus.imported,
          );
        }
        expect(controller.incomingRequests.length, 100);
        expect(
          controller.incomingRequests.any((e) => e.id == activeResp.requestId),
          isTrue,
        );
      }, _DirectHttpOverrides());
    });

    test('LAN-04/06: 请求超限拦截、Content-Length 与超额流拦截、进度节流、大写签名校验及发送取消令牌',
        () async {
      final dbDir =
          await Directory.systemTemp.createTemp('gh_lan_router_04_db_');
      final tmpDir =
          await Directory.systemTemp.createTemp('gh_lan_router_04_tmp_');
      _mockTempPathProvider(tmpDir);
      final isar = await _openTestIsar(dbDir, 'lan_router_04');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await dbDir.exists()) await dbDir.delete(recursive: true);
        if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
      });

      await HttpOverrides.runWithHttpOverrides(() async {
        // 1) 签名校验统一小写兼容大写十六进制请求头
        final verifier = LanReceiveSignatureVerifier();
        final sigServer =
            await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => sigServer.close(force: true));
        final sigResults = <String?>[];
        sigServer.listen((req) async {
          await req.drain<void>();
          sigResults.add(
            verifier.verifyUploadSignatureWithBodyHash(
              method: req.method,
              path: req.uri.path,
              actualBodySha256Hex:
                  LanSyncAuth.sha256Hex(utf8.encode('upper-hex-body')),
              headers: req.headers,
              trustedPeerSecrets: const {'peer-upper': 'secret-upper'},
            ),
          );
          req.response.statusCode = HttpStatus.ok;
          await req.response.close();
        });
        final sigClient = HttpClient();
        addTearDown(() => sigClient.close(force: true));
        final lowerHash = LanSyncAuth.sha256Hex(utf8.encode('upper-hex-body'));
        final ts = DateTime.now().millisecondsSinceEpoch.toString();
        final nonce = 'nonce-upper-1';
        final lowerSign = LanSyncAuth.hmacSha256Hex(
          secret: 'secret-upper',
          payload: LanSyncAuth.buildSigningPayload(
            method: 'POST',
            path: '/v1/transfer/package',
            timestampMs: ts,
            nonce: nonce,
            bodySha256: lowerHash,
            peerId: 'peer-upper',
          ),
        );
        final sigReq = await sigClient.post(
          InternetAddress.loopbackIPv4.address,
          sigServer.port,
          '/v1/transfer/package',
        );
        sigReq.headers
          ..set('x-lan-peer-id', 'peer-upper')
          ..set('x-lan-ts', ts)
          ..set('x-lan-nonce', nonce)
          ..set('x-lan-body-sha256', lowerHash.toUpperCase())
          ..set('x-lan-sign', lowerSign.toUpperCase());
        final sigResp = await sigReq.close();
        await sigResp.drain<void>();
        expect(sigResults, [null]);

        // 2) LanReceiveRequestRouter 大小限制、Content-Length 校验、流超限及节流
        final delegate = _CountingRouterDelegate(isar);
        final router = LanReceiveRequestRouter(delegate);
        final routerServer =
            await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        delegate.boundPort = routerServer.port;
        routerServer.listen(router.handleRequest);
        addTearDown(() => routerServer.close(force: true));

        final oversizeResp = await LanSyncTransferClient.requestTransfer(
          host: '127.0.0.1',
          port: routerServer.port,
          fileName: 'huge.cs2pkg',
          sizeBytes: maxImportPackageSizeBytes + 1,
        );
        expect(oversizeResp.ok, isFalse);
        expect(oversizeResp.statusCode, HttpStatus.requestEntityTooLarge);
        expect(jsonDecode(oversizeResp.body)['error'], 'file_too_large');

        final clReqResp = await LanSyncTransferClient.requestTransfer(
          host: '127.0.0.1',
          port: routerServer.port,
          fileName: 'mismatch.cs2pkg',
          sizeBytes: 10,
        );
        expect(clReqResp.ok, isTrue);
        delegate.requests[clReqResp.requestId] = delegate
            .requests[clReqResp.requestId]!
            .copyWith(status: LanIncomingTransferRequestStatus.approved);

        final client = HttpClient();
        addTearDown(() => client.close(force: true));
        final mismatchReq = await client.post(
          InternetAddress.loopbackIPv4.address,
          routerServer.port,
          LanReceiveRequestRouter.uploadPath,
        );
        mismatchReq.contentLength = 5;
        mismatchReq.headers.set('x-transfer-request-id', clReqResp.requestId);
        mismatchReq.add(const [1, 2, 3, 4, 5]);
        final mismatchResp = await mismatchReq.close();
        final mismatchBody =
            jsonDecode(await utf8.decodeStream(mismatchResp)) as Map;
        expect(mismatchResp.statusCode, HttpStatus.badRequest);
        expect(mismatchBody['error'], 'content_length_mismatch');
        expect(
          delegate.requests[clReqResp.requestId]!.status,
          LanIncomingTransferRequestStatus.importFailed,
        );

        // 流超限中断写入且不恢复 approved
        final exceedReqResp = await LanSyncTransferClient.requestTransfer(
          host: '127.0.0.1',
          port: routerServer.port,
          fileName: 'exceed.cs2pkg',
          sizeBytes: 8,
        );
        delegate.requests[exceedReqResp.requestId] = delegate
            .requests[exceedReqResp.requestId]!
            .copyWith(status: LanIncomingTransferRequestStatus.approved);
        final exceedReq = await client.post(
          InternetAddress.loopbackIPv4.address,
          routerServer.port,
          LanReceiveRequestRouter.uploadPath,
        );
        exceedReq.headers.set('x-transfer-request-id', exceedReqResp.requestId);
        exceedReq.add(List<int>.filled(16, 7));
        final exceedResp = await exceedReq.close();
        final exceedBody =
            jsonDecode(await utf8.decodeStream(exceedResp)) as Map;
        expect(exceedResp.statusCode, HttpStatus.badRequest);
        expect(exceedBody['error'], 'size_exceeded');
        expect(
          delegate.requests[exceedReqResp.requestId]!.status,
          LanIncomingTransferRequestStatus.importFailed,
        );
        expect(
          File(delegate.createdTaskFilePaths.last).existsSync(),
          isFalse,
        );

        // 节流：多块连续上传 256KB，进度回调远少于总块数且最终刷新满字节
        const chunkedTotal = 256 * 1024;
        final throttleReqResp = await LanSyncTransferClient.requestTransfer(
          host: '127.0.0.1',
          port: routerServer.port,
          fileName: 'throttle.cs2pkg',
          sizeBytes: chunkedTotal,
        );
        delegate.requests[throttleReqResp.requestId] = delegate
            .requests[throttleReqResp.requestId]!
            .copyWith(status: LanIncomingTransferRequestStatus.approved);
        delegate.progressUpdateCount = 0;
        final throttleReq = await client.post(
          InternetAddress.loopbackIPv4.address,
          routerServer.port,
          LanReceiveRequestRouter.uploadPath,
        );
        throttleReq.headers
            .set('x-transfer-request-id', throttleReqResp.requestId);
        for (var i = 0; i < 32; i++) {
          throttleReq.add(List<int>.filled(8 * 1024, i % 251));
          await throttleReq.flush();
        }
        final throttleResp = await throttleReq.close();
        await throttleResp.drain<void>();
        expect(throttleResp.statusCode, HttpStatus.ok);
        expect(delegate.progressUpdateCount, lessThan(32));
        expect(delegate.lastBytesReceived, chunkedTotal);

        // 3) LanSyncTransferClient.sendPackage 设置 contentLength 且支持 cancelToken 中止
        final uploadFile = File(p.join(tmpDir.path, 'cancel_send.cs2pkg'))
          ..writeAsBytesSync(List<int>.filled(4096, 9));
        int? observedContentLength;
        final holdResponseGate = Completer<void>();
        final requestReceived = Completer<void>();
        final cancelServer =
            await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() async {
          if (!holdResponseGate.isCompleted) holdResponseGate.complete();
          await cancelServer.close(force: true);
        });
        cancelServer.listen((req) async {
          observedContentLength = req.contentLength;
          await req.drain<void>();
          if (!requestReceived.isCompleted) requestReceived.complete();
          await holdResponseGate.future;
        });

        final cancelToken = LanSyncCancelToken();
        final sendFuture = LanSyncTransferClient.sendPackage(
          host: '127.0.0.1',
          port: cancelServer.port,
          filePath: uploadFile.path,
          transferRequestId: 'req-cancel-1',
          cancelToken: cancelToken,
        );
        await requestReceived.future;
        expect(observedContentLength, 4096);
        cancelToken.cancel();
        await expectLater(sendFuture, throwsA(anything));
      }, _DirectHttpOverrides());
    });

    testWidgets(
        'LAN-02/03/05 & PAGE-01: 接收未运行不展示僵尸待确认卡、审批弹窗自动消失、approved 超时清理、IPv6拦截与预览失败回传及子地图返回',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final dbDir = Directory.systemTemp.createTempSync('gh_lan_ui_fixes_db_');
      final tmpDir =
          Directory.systemTemp.createTempSync('gh_lan_ui_fixes_tmp_');
      _mockTempPathProvider(tmpDir);
      late Isar isar;
      late String multiMapPkgPath;
      await tester.runAsync(() async {
        isar = await _openTestIsar(
          dbDir,
          'lan_ui_fixes_${DateTime.now().microsecondsSinceEpoch}',
        );
        final mapA = GameMap(name: 'Mirage', backgroundPath: '');
        final mapB = GameMap(name: 'Inferno', backgroundPath: '');
        final layerA = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final layerB = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isar.writeTxn(() async {
          await isar.gameMaps.putAll([mapA, mapB]);
          await isar.mapLayers.putAll([layerA, layerB]);
          layerA.map.value = mapA;
          layerB.map.value = mapB;
          await layerA.map.save();
          await layerB.map.save();
          mapA.layers.add(layerA);
          mapB.layers.add(layerB);
          await mapA.layers.save();
          await mapB.layers.save();
        });
        multiMapPkgPath = p.join(tmpDir.path, 'multi_back.cs2pkg');
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        await packageFilesInIsolate(
          PackageParams(
            exportDirPath: p.join(tmpDir.path, 'stage_multi_back'),
            zipPath: multiMapPkgPath,
            jsonData: jsonEncode({
              'schemaVersion': exportSchemaVersion,
              'packageType': packageTypeExport,
              'maps': [
                {'mapName': 'Mirage', 'backgroundPath': '', 'iconPath': ''},
                {'mapName': 'Inferno', 'backgroundPath': '', 'iconPath': ''},
              ],
              'grenades': [
                {
                  'uniqueId': 'mb-g1',
                  'mapName': 'Mirage',
                  'layerName': 'Default',
                  'title': 'Mirage烟',
                  'type': GrenadeType.smoke,
                  'team': TeamType.t,
                  'x': 0.3,
                  'y': 0.3,
                  'createdAt': nowMs,
                  'updatedAt': nowMs,
                  'steps': const <Map<String, dynamic>>[],
                },
                {
                  'uniqueId': 'mb-g2',
                  'mapName': 'Inferno',
                  'layerName': 'Default',
                  'title': 'Inferno闪',
                  'type': GrenadeType.flash,
                  'team': TeamType.ct,
                  'x': 0.5,
                  'y': 0.5,
                  'createdAt': nowMs,
                  'updatedAt': nowMs,
                  'steps': const <Map<String, dynamic>>[],
                },
              ],
            }),
            filesToCopy: const [],
            schemaVersion: exportSchemaVersion,
            packageType: packageTypeExport,
          ),
        );
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() async {
          if (isar.isOpen) await isar.close(deleteFromDisk: true);
          if (await dbDir.exists()) await dbDir.delete(recursive: true);
          if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
        });
      });

      // 1) PAGE-01: ImportPreviewScreen 在多地图子视图触发系统返回时退回选图列表而不关闭页面
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            home: Builder(
              builder: (ctx) => Scaffold(
                body: ElevatedButton(
                  onPressed: () {
                    Navigator.push(
                      ctx,
                      MaterialPageRoute(
                        builder: (_) =>
                            ImportPreviewScreen(filePath: multiMapPkgPath),
                      ),
                    );
                  },
                  child: const Text('打开多图预览'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('打开多图预览'));
      for (var i = 0; i < 60; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 50));
        if (find.byType(ImportPreviewMapSelectionView).evaluate().isNotEmpty) {
          break;
        }
      }
      await tester.tap(find.text('Mirage'));
      await tester.pumpAndSettle();
      expect(find.text('Mirage烟'), findsOneWidget);
      final detailScope = tester.widget<PopScope>(find.byType(PopScope).last);
      expect(detailScope.canPop, isFalse);

      await Navigator.maybePop(
        tester.element(find.byType(ImportPreviewScreen)),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ImportPreviewScreen), findsOneWidget);
      expect(find.byType(ImportPreviewMapSelectionView), findsOneWidget);

      final listScope = tester.widget<PopScope>(find.byType(PopScope).last);
      expect(listScope.canPop, isTrue);
      await Navigator.maybePop(
        tester.element(find.byType(ImportPreviewScreen)),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ImportPreviewScreen), findsNothing);

      await HttpOverrides.runWithHttpOverrides(() async {
        // 2) LanSyncScreen 弹窗状态随 expired/rejected 自动移除、approved 超时清理、IPv6 拒绝、坏包记失败
        var simulatedIps = <InternetAddress>[
          InternetAddress('192.168.50.10'),
          InternetAddress('169.254.5.5'),
        ];
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              home: LanSyncScreen(
                incomingRequestTimeout: const Duration(milliseconds: 250),
                interfaceLister: () async => [
                  _FakeNetworkInterface(
                    name: 'wlan0',
                    index: 2,
                    addresses: simulatedIps,
                  ),
                ],
              ),
            ),
          ),
        );
        for (var i = 0; i < 120; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 100));
          if (find.byType(LanSyncReceiveSection).evaluate().isNotEmpty &&
              find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
            final ss = tester.widget<LanSyncSendSection>(
              find.byType(LanSyncSendSection),
            );
            if (!ss.isLoadingLocal && !ss.isScanningDevices) break;
          }
        }

        final controller = tester
            .widget<LanSyncReceiveSection>(find.byType(LanSyncReceiveSection))
            .receiveController;
        expect(controller.localIps, equals(['192.168.50.10']));
        // 切换为仅链路本地 IP 后再次扫描，应刷新清空 localIps 并提示无局域网 IP
        simulatedIps = <InternetAddress>[InternetAddress('169.254.9.9')];
        tester
            .widget<LanSyncSendSection>(find.byType(LanSyncSendSection))
            .onScanDevices();
        await tester.pump();
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 50));
          final ss = tester.widget<LanSyncSendSection>(
            find.byType(LanSyncSendSection),
          );
          if (controller.localIps.isEmpty && !ss.isScanningDevices) break;
        }
        expect(controller.localIps, isEmpty);
        ScaffoldMessenger.of(tester.element(find.byType(LanSyncScreen)))
            .clearSnackBars();
        await tester.pump();
        await tester.runAsync(() => controller.start(preferredPort: 0));
        await tester.pump();
        controller.setRequireAuthForUpload(false);
        final port = controller.port!;

        final reqResp = await tester.runAsync(
          () => LanSyncTransferClient.requestTransfer(
            host: '127.0.0.1',
            port: port,
            fileName: 'auto_dismiss.cs2pkg',
            sizeBytes: 32,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('收到传输请求'), findsOneWidget);

        // 等待 250ms 超时触发 expired，弹窗应自动移除且卡片不残留
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 320)),
        );
        await tester.pump(const Duration(milliseconds: 350));
        await tester.pumpAndSettle();
        expect(find.text('收到传输请求'), findsNothing);
        expect(
          controller.incomingRequests
              .firstWhere((e) => e.id == reqResp!.requestId)
              .status,
          LanIncomingTransferRequestStatus.expired,
        );

        // 同意后长期未开始上传的 approved 请求也应超时清理为 expired
        final approvedResp = await tester.runAsync(
          () => LanSyncTransferClient.requestTransfer(
            host: '127.0.0.1',
            port: port,
            fileName: 'approved_timeout.cs2pkg',
            sizeBytes: 32,
          ),
        );
        await controller.approveIncomingRequest(approvedResp!.requestId);
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 320)),
        );
        await tester.pump(const Duration(milliseconds: 350));
        expect(
          controller.incomingRequests
              .firstWhere((e) => e.id == approvedResp.requestId)
              .status,
          LanIncomingTransferRequestStatus.expired,
        );

        // 验证 LAN-03: 接收未运行时 LanSyncReceiveSection 不展示待确认卡
        final reqStopResp = await tester.runAsync(
          () => LanSyncTransferClient.requestTransfer(
            host: '127.0.0.1',
            port: port,
            fileName: 'stop_hide.cs2pkg',
            sizeBytes: 32,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('收到传输请求'), findsOneWidget);
        await tester.runAsync(() => controller.stop());
        await tester.pump();
        await tester.pumpAndSettle();
        expect(find.text('收到传输请求'), findsNothing);
        expect(find.text('待确认请求（1）'), findsNothing);
        expect(
          controller.incomingRequests
              .firstWhere((e) => e.id == reqStopResp!.requestId)
              .status,
          LanIncomingTransferRequestStatus.rejected,
        );

        // 验证 LAN-05: 带 % 的 IPv6 字面量应友好报错而不触发 Uri 异常
        await tester.pump(const Duration(seconds: 2));
        tester
            .widget<LanSyncSendSection>(find.byType(LanSyncSendSection))
            .onSendToHostPort('fe80::1%12', 39527);
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 50));
          if (find.textContaining('IPv6').evaluate().isNotEmpty) break;
        }
        expect(find.textContaining('IPv6'), findsOneWidget);
        expect(tester.takeException(), isNull);
        ScaffoldMessenger.of(tester.element(find.byType(LanSyncScreen)))
            .clearSnackBars();
        await tester.pump();

        // 验证 LAN-05: 上传无效/未签名的坏包导致预览失败退出时记 importFailed 而非 importCancelled
        await tester.runAsync(() => controller.start(preferredPort: 0));
        final port2 = controller.port!;
        final badReqResp = await tester.runAsync(
          () => LanSyncTransferClient.requestTransfer(
            host: '127.0.0.1',
            port: port2,
            fileName: 'corrupted_pkg.cs2pkg',
            sizeBytes: 12,
          ),
        );
        await controller.approveIncomingRequest(badReqResp!.requestId);
        await tester.runAsync(() async {
          final client = HttpClient();
          try {
            final upReq = await client.post(
              InternetAddress.loopbackIPv4.address,
              port2,
              controller.uploadPath,
            );
            upReq.contentLength = 12;
            upReq.headers.set('x-transfer-request-id', badReqResp.requestId);
            upReq.add(utf8.encode('not-a-zip123'));
            final upResp = await upReq.close();
            await upResp.drain<void>();
            expect(upResp.statusCode, HttpStatus.ok);
          } finally {
            client.close(force: true);
          }
        });
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 100));
          if (find.byType(ImportPreviewScreen).evaluate().isNotEmpty &&
              find.text('返回').evaluate().isNotEmpty) {
            break;
          }
        }
        expect(find.byType(ImportPreviewScreen), findsOneWidget);
        await tester.tap(find.text('返回'));
        await tester.pump();
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 100));
          final status = controller.incomingRequests
              .firstWhere((e) => e.id == badReqResp.requestId)
              .status;
          if (status == LanIncomingTransferRequestStatus.importFailed) break;
        }
        expect(
          controller.incomingRequests
              .firstWhere((e) => e.id == badReqResp.requestId)
              .status,
          LanIncomingTransferRequestStatus.importFailed,
        );
        final hist =
            await tester.runAsync(() => LanSyncLocalStore().loadHistory());
        final failHist = hist!
            .where((e) => e.category == 'import' && e.title == '导入失败')
            .toList();
        expect(failHist, isNotEmpty);
        expect(failHist.first.success, isFalse);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
        expect(tester.takeException(), isNull);
      }, _DirectHttpOverrides());
    });
  });

  group('R10-S3 容错与上传任务竞态清理回归', () {
    test('pruneRawTombstoneMap 与存储模型/基线读取安全跳过脏类型及非有限数值', () async {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final pruned = LanSyncStoreCodec.pruneRawTombstoneMap(
        {
          'bad-str': {
            'uniqueId': 'u1',
            'mapName': 'mirage',
            'deletedAt': '123'
          },
          'bad-bool': {
            'uniqueId': 'u2',
            'mapName': 'mirage',
            'deletedAt': true
          },
          'bad-nan': {
            'uniqueId': 'u3',
            'mapName': 'mirage',
            'deletedAt': double.nan,
          },
          'bad-inf': {
            'uniqueId': 'u4',
            'mapName': 'mirage',
            'deletedAt': double.infinity,
          },
          'bad-nonmap': 'corrupted',
          'ok-double': {
            'uniqueId': 'u5',
            'mapName': 'mirage',
            'deletedAt': (nowMs - 1000).toDouble(),
          },
          'ok-int': {
            'uniqueId': 'u6',
            'mapName': 'mirage',
            'deletedAt': nowMs,
          },
        },
        maxEntries: 2,
      );
      expect(pruned.keys.toList(), ['ok-int', 'ok-double']);
      expect((pruned['ok-double'] as Map)['deletedAt'], nowMs - 1000);

      final dirtyPeer = LanSyncPeerEntry.fromJson({
        'id': 123,
        'name': true,
        'host': ['bad'],
        'port': '39527',
        'isPaired': 1,
        'lastUsedAt': 999,
      });
      expect(dirtyPeer.id, '');
      expect(dirtyPeer.port, 39527);
      expect(dirtyPeer.isPaired, isFalse);
      expect(dirtyPeer.lastUsedAt, isNull);

      final dirtyHistory = LanSyncHistoryEntry.fromJson({
        'id': 'h1',
        'category': 123,
        'title': false,
        'detail': {'k': 'v'},
        'success': 'yes',
      });
      expect(dirtyHistory.id, 'h1');
      expect(dirtyHistory.category, 'system');
      expect(dirtyHistory.success, isTrue);

      final dirtyGrenadeTombstone = LanSyncGrenadeTombstoneEntry.fromJson({
        'uniqueId': 42,
        'mapName': null,
        'deletedAt': 'bad',
      });
      expect(dirtyGrenadeTombstone.uniqueId, '');
      expect(dirtyGrenadeTombstone.deletedAt, greaterThan(0));

      final dirtyEntityTombstone = LanSyncEntityTombstoneEntry.fromJson({
        'entityType': 'tag',
        'entityKey': 'k1',
        'mapName': 'mirage',
        'deletedAt': double.nan,
        'payload': 'not-a-map',
      });
      expect(dirtyEntityTombstone.payload, isEmpty);
      expect(dirtyEntityTombstone.deletedAt, greaterThan(0));

      SharedPreferences.setMockInitialValues({
        'lan_sync_peers_v1': jsonEncode([
          {'id': 1, 'host': 'bad'},
          {
            'id': 'p-ok',
            'name': 'Valid',
            'host': '127.0.0.1',
            'port': 39527.0,
            'isPaired': 'wrong-bool',
            'createdAt': DateTime(2026, 1, 1).toIso8601String(),
            'updatedAt': DateTime(2026, 1, 2).toIso8601String(),
          },
        ]),
        'lan_sync_history_v1': jsonEncode([
          {'id': true, 'title': 123},
          {
            'id': 'h-ok',
            'category': 'send',
            'title': 'OK',
            'detail': 'Done',
            'success': true,
            'createdAt': DateTime(2026, 1, 1).toIso8601String(),
          },
        ]),
        'lan_sync_grenade_tombstones_v1': jsonEncode({
          'dirty': {'uniqueId': 'dirty', 'mapName': 'mirage', 'deletedAt': 'x'},
          'g-ok': {'uniqueId': 'g-ok', 'mapName': 'mirage', 'deletedAt': nowMs},
        }),
        'lan_sync_entity_tombstones_v1': jsonEncode({
          'dirty': {
            'entityType': 'tag',
            'entityKey': 't1',
            'mapName': 'mirage',
            'deletedAt': false,
          },
          'tag|t-ok': {
            'entityType': 'tag',
            'entityKey': 't-ok',
            'mapName': 'mirage',
            'deletedAt': nowMs,
            'payload': 'bad-payload',
          },
        }),
        'lan_sync_acked_map_baselines_v1': jsonEncode({
          'peer-1': {
            'mirage': {'baselineId': 123, 'updatedAtMs': 'bad'},
            'dust2': {'baselineId': 'bl-2', 'updatedAtMs': 1700000000000.0},
          },
        }),
        'lan_sync_map_baseline_snapshots_v1': jsonEncode({
          'peer-1': {
            'dust2': {
              'baselineId': 'bl-2',
              'updatedAtMs': 'bad',
              'grenadeDigests': {'g1': 123, 'g2': 'digest-2'},
            },
          },
        }),
        'lan_sync_receive_silent_import_enabled_v1': 'not-a-bool',
      });

      final store = LanSyncLocalStore();
      final peers = await store.loadPeers();
      expect(peers.map((e) => e.id).toList(), ['p-ok']);
      expect(peers.single.port, 39527);
      expect(peers.single.isPaired, isFalse);

      final history = await store.loadHistory();
      expect(history.map((e) => e.id).toList(), ['h-ok']);

      final grenadeTombstones = await store.loadGrenadeTombstones();
      expect(grenadeTombstones.keys.toList(), ['g-ok']);

      final entityTombstones = await store.loadEntityTombstones();
      expect(entityTombstones.keys.toList(), ['tag|t-ok']);
      expect(entityTombstones['tag|t-ok']!.payload, isEmpty);

      final stats = await store.loadTombstoneStats();
      expect(stats.grenadeCount, 1);
      expect(stats.entityCount, 1);

      final acked = await store.loadAckedMapBaselineEntries(
        peerNodeId: 'peer-1',
        mapKeys: const ['mirage', 'dust2'],
      );
      expect(acked.keys.toList(), ['dust2']);
      expect(acked['dust2']!.baselineId, 'bl-2');

      final snapshots = await store.loadMapBaselineSnapshots(
        peerNodeId: 'peer-1',
        mapKeys: const ['dust2'],
      );
      expect(snapshots['dust2'], {'g2': 'digest-2'});

      final debugPeers = await store.loadBaselineDebugPeers();
      expect(debugPeers, hasLength(1));
      expect(await store.loadReceiveSilentImportEnabled(), isFalse);
    });

    test('_handlePackageUpload 在停止/取消竞态下不遗留临时文件或 receiving 僵尸任务', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        SharedPreferences.setMockInitialValues({});
        final tempDir =
            await Directory.systemTemp.createTemp('gh_lan_s3_02_race_');
        _mockTempPathProvider(tempDir);
        final dbDir = Directory(p.join(tempDir.path, 'db'))..createSync();
        final isar = await _openTestIsar(
          dbDir,
          'lan_s3_02_${DateTime.now().microsecondsSinceEpoch}',
        );
        final delegate = _RaceDisposingRouterDelegate(isar);
        final router = LanReceiveRequestRouter(delegate);
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        delegate.boundPort = server.port;
        server.listen(router.handleRequest);
        addTearDown(() async {
          await server.close(force: true);
          await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        final pkgBytes = utf8.encode('payload-for-r10-s3-02-race');
        final inboxDir = Directory(p.join(tempDir.path, 'lan_sync_inbox'));
        final client = HttpClient();
        addTearDown(() => client.close(force: true));

        // 1) _getInboxDir 之后变为 !isRunning（未 dispose）应返回 503 且不创建任务或临时文件
        delegate.isDisposed = false;
        delegate.isRunning = true;
        delegate.stopOnUpdateIncoming = true;
        delegate.requests['req_stop_before_task'] = LanIncomingTransferRequest(
          id: 'req_stop_before_task',
          fileName: 'stop_before_task.cs2pkg',
          sizeBytes: pkgBytes.length,
          requestedAt: DateTime.now(),
          status: LanIncomingTransferRequestStatus.approved,
        );
        final stopReq = await client.post(
          InternetAddress.loopbackIPv4.address,
          server.port,
          LanReceiveRequestRouter.uploadPath,
        );
        stopReq.headers.set('x-transfer-request-id', 'req_stop_before_task');
        stopReq.add(pkgBytes);
        final stopResp = await stopReq.close();
        await stopResp.drain<void>();
        expect(stopResp.statusCode, HttpStatus.serviceUnavailable);
        expect(delegate.createdTaskIds, isEmpty);
        if (inboxDir.existsSync()) {
          expect(inboxDir.listSync(), isEmpty);
        }

        // 2) _getInboxDir 之后请求被拒绝（状态非 uploading）应返回 403 且不创建任务或临时文件
        delegate.stopOnUpdateIncoming = false;
        delegate.rejectOnUpdateIncoming = true;
        delegate.isRunning = true;
        delegate.requests['req_reject_before_task'] =
            LanIncomingTransferRequest(
          id: 'req_reject_before_task',
          fileName: 'reject_before_task.cs2pkg',
          sizeBytes: pkgBytes.length,
          requestedAt: DateTime.now(),
          status: LanIncomingTransferRequestStatus.approved,
        );
        final rejectEarlyReq = await client.post(
          InternetAddress.loopbackIPv4.address,
          server.port,
          LanReceiveRequestRouter.uploadPath,
        );
        rejectEarlyReq.headers
            .set('x-transfer-request-id', 'req_reject_before_task');
        rejectEarlyReq.add(pkgBytes);
        final rejectEarlyResp = await rejectEarlyReq.close();
        final rejectEarlyBody =
            jsonDecode(await utf8.decodeStream(rejectEarlyResp)) as Map;
        expect(rejectEarlyResp.statusCode, HttpStatus.forbidden);
        expect(rejectEarlyBody['error'], 'request_rejected');
        expect(delegate.createdTaskIds, isEmpty);

        // 3) 流式写盘期间请求被拒绝，应删文件、返回 403 并将任务状态复位为 failed
        delegate.rejectOnUpdateIncoming = false;
        delegate.rejectRequestIdOnUpdateTask = 'req_reject_mid_stream';
        delegate.requests['req_reject_mid_stream'] = LanIncomingTransferRequest(
          id: 'req_reject_mid_stream',
          fileName: 'reject_mid_stream.cs2pkg',
          sizeBytes: pkgBytes.length,
          requestedAt: DateTime.now(),
          status: LanIncomingTransferRequestStatus.approved,
        );
        final rejectMidReq = await client.post(
          InternetAddress.loopbackIPv4.address,
          server.port,
          LanReceiveRequestRouter.uploadPath,
        );
        rejectMidReq.headers
            .set('x-transfer-request-id', 'req_reject_mid_stream');
        rejectMidReq.add(pkgBytes);
        final rejectMidResp = await rejectMidReq.close();
        final rejectMidBody =
            jsonDecode(await utf8.decodeStream(rejectMidResp)) as Map;
        expect(rejectMidResp.statusCode, HttpStatus.forbidden);
        expect(rejectMidBody['error'], 'request_rejected');
        expect(delegate.createdTaskIds, hasLength(1));
        final midTaskId = delegate.createdTaskIds.single;
        expect(delegate.taskStatusById[midTaskId], LanReceiveTaskStatus.failed);
        expect(delegate.taskMessageById[midTaskId], '上传期间已拒绝');
        expect(File(delegate.createdTaskFilePaths.last).existsSync(), isFalse);

        // 4) 流式写盘期间请求被队列淘汰（findIncomingRequest == null），应删文件、返回 403 且复位为 failed
        delegate.rejectRequestIdOnUpdateTask = null;
        delegate.evictRequestIdOnUpdateTask = 'req_evict_mid_stream';
        delegate.requests['req_evict_mid_stream'] = LanIncomingTransferRequest(
          id: 'req_evict_mid_stream',
          fileName: 'evict_mid_stream.cs2pkg',
          sizeBytes: pkgBytes.length,
          requestedAt: DateTime.now(),
          status: LanIncomingTransferRequestStatus.approved,
        );
        final evictMidReq = await client.post(
          InternetAddress.loopbackIPv4.address,
          server.port,
          LanReceiveRequestRouter.uploadPath,
        );
        evictMidReq.headers
            .set('x-transfer-request-id', 'req_evict_mid_stream');
        evictMidReq.add(pkgBytes);
        final evictMidResp = await evictMidReq.close();
        final evictMidBody =
            jsonDecode(await utf8.decodeStream(evictMidResp)) as Map;
        expect(evictMidResp.statusCode, HttpStatus.forbidden);
        expect(evictMidBody['error'], 'request_rejected');
        expect(delegate.createdTaskIds, hasLength(2));
        final evictTaskId = delegate.createdTaskIds.last;
        expect(
          delegate.taskStatusById[evictTaskId],
          LanReceiveTaskStatus.failed,
        );
        expect(delegate.taskMessageById[evictTaskId], '传输请求已取消');
        expect(File(delegate.createdTaskFilePaths.last).existsSync(), isFalse);

        // 5) 真实控制器流式上传期间拒绝请求，应删除临时文件并将任务复位为 failed
        final controller = LanSyncReceiveController(
          isar: isar,
          stableNodeId: 'receiver-s3-02-real',
        );
        addTearDown(controller.dispose);
        await controller.start(preferredPort: 0);
        controller.setRequireAuthForUpload(false);
        final ctrlPort = controller.port!;
        final reqResp = await LanSyncTransferClient.requestTransfer(
          host: '127.0.0.1',
          port: ctrlPort,
          fileName: 'real_reject_mid.cs2pkg',
          sizeBytes: 32,
        );
        expect(reqResp.ok, isTrue);
        await controller.approveIncomingRequest(reqResp.requestId);
        final upReq = await client.post(
          InternetAddress.loopbackIPv4.address,
          ctrlPort,
          controller.uploadPath,
        );
        upReq.headers.set('x-transfer-request-id', reqResp.requestId);
        upReq.add(List<int>.filled(16, 5));
        await upReq.flush();
        for (var i = 0; i < 40 && controller.tasks.isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(controller.tasks, hasLength(1));
        await controller.rejectIncomingRequest(
          reqResp.requestId,
          message: '接收方主动拒绝',
        );
        upReq.add(List<int>.filled(16, 6));
        final upResp = await upReq.close();
        await upResp.drain<void>();
        expect(upResp.statusCode, HttpStatus.forbidden);
        expect(controller.tasks.single.status, LanReceiveTaskStatus.failed);
        expect(controller.tasks.single.message, '接收方主动拒绝');
        expect(File(controller.tasks.single.filePath).existsSync(), isFalse);
      }, _DirectHttpOverrides());
    });
  });

  group('R11-S3 选点刷新与存储编解码容错回归', () {
    test('updatePeerScopedMap 在 SharedPreferences 存在非 String 脏数据时安全回退写入',
        () async {
      SharedPreferences.setMockInitialValues({
        'dirty_int': 42,
        'dirty_bool': true,
        'dirty_list': ['corrupt'],
      });
      final prefs = await SharedPreferences.getInstance();

      for (final key in ['dirty_int', 'dirty_bool', 'dirty_list']) {
        await LanSyncStoreCodec.updatePeerScopedMap(
          prefs,
          storageKey: key,
          peerKey: 'peer-1',
          update: (peerMap) {
            peerMap['mirage'] = {'baselineId': 'bl-1', 'updatedAtMs': 100};
          },
        );
        final decoded =
            jsonDecode(prefs.getString(key)!) as Map<String, dynamic>;
        expect(
          decoded['peer-1'],
          {
            'mirage': {'baselineId': 'bl-1', 'updatedAtMs': 100},
          },
        );
      }
    });

    testWidgets('LanSyncScreen _pickGrenadesForSend 取消或确认后均按数据库存活结果刷新已选列表',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues({});
      late Directory tempDir;
      late Isar isar;
      late Grenade g1;
      late Grenade g2;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_lan_r11_pick_');
        _mockTempPathProvider(tempDir);
        isar = await _openTestIsar(
          tempDir,
          'lan_r11_pick_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        g1 = Grenade(
          uniqueId: 'r11-pick-g1',
          title: '留存烟雾',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.3,
          yRatio: 0.3,
        );
        g2 = Grenade(
          uniqueId: 'r11-pick-g2',
          title: '将被删闪光',
          type: GrenadeType.flash,
          team: TeamType.t,
          xRatio: 0.5,
          yRatio: 0.5,
        );
        await isar.writeTxn(() async {
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(layer);
          map.layers.add(layer);
          await map.layers.save();
          await isar.grenades.putAll([g1, g2]);
          g1.layer.value = layer;
          g2.layer.value = layer;
          await g1.layer.save();
          await g2.layer.save();
        });
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
              home: LanSyncScreen(interfaceLister: _emptyTestInterfaces)),
        ),
      );
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
        if (find.text('选择道具').evaluate().isNotEmpty) break;
      }

      await tester.ensureVisible(find.text('选择道具'));
      await tester.tap(find.text('选择道具'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.text('留存烟雾'));
      await tester.tap(find.text('将被删闪光'));
      await tester.pump();
      await tester.tap(find.textContaining('确认选择'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('已选 2 个道具'), findsOneWidget);
      expect(find.text('当前发送范围：按道具（2 个）'), findsOneWidget);

      // 1) 再次进入选人页，库中删掉 g2 后直接返回取消（result == null）仍刷新为存活列表
      await tester.ensureVisible(find.text('已选 2 个道具'));
      await tester.tap(find.text('已选 2 个道具'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byType(LanSyncGrenadePickerScreen), findsOneWidget);

      await tester.runAsync(() async {
        await isar.writeTxn(() async {
          await isar.grenades.delete(g2.id);
        });
      });
      Navigator.of(tester.element(find.byType(LanSyncGrenadePickerScreen)))
          .pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('已选 1 个道具'), findsOneWidget);
      expect(find.text('当前发送范围：按道具（1 个）'), findsOneWidget);

      // 2) 再次进入选人页，库中删掉 g1 后点击确认选择（result != null）按 isar 重查清空
      await tester.ensureVisible(find.text('已选 1 个道具'));
      await tester.tap(find.text('已选 1 个道具'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byType(LanSyncGrenadePickerScreen), findsOneWidget);

      await tester.runAsync(() async {
        await isar.writeTxn(() async {
          await isar.grenades.delete(g1.id);
        });
      });
      await tester.tap(find.textContaining('确认选择'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(
        find.widgetWithText(OutlinedButton, '选择道具'),
        findsOneWidget,
      );
      expect(find.text('当前发送范围：按道具（0 个）'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.takeException(), isNull);
    });

    testWidgets('LanSyncScreen 导入完成收尾时刷新已选地图与已选道具，移除已删目标', (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues({});
      late Directory tmpDir;
      late Directory dbDir;
      late Isar isar;
      late GameMap customMap;
      late List<int> pkgBytes;

      await tester.runAsync(() async {
        tmpDir = await Directory.systemTemp.createTemp('gh_lan_r11_import_');
        _mockTempPathProvider(tmpDir);
        dbDir = Directory(p.join(tmpDir.path, 'db'))..createSync();
        isar = await _openTestIsar(
          dbDir,
          'lan_r11_imp_${DateTime.now().microsecondsSinceEpoch}',
        );
        final mirage = GameMap(name: 'Mirage', backgroundPath: '');
        final mirageLayer =
            MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        customMap = GameMap(name: 'CustomArena', backgroundPath: '');
        final customLayer =
            MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final gTarget = Grenade(
          uniqueId: 'r11-imp-del-g1',
          title: '导入墓碑删除烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.4,
          yRatio: 0.4,
        );
        await isar.writeTxn(() async {
          await isar.gameMaps.putAll([mirage, customMap]);
          await isar.mapLayers.putAll([mirageLayer, customLayer]);
          mirage.layers.add(mirageLayer);
          customMap.layers.add(customLayer);
          await mirage.layers.save();
          await customMap.layers.save();
          await isar.grenades.put(gTarget);
          gTarget.layer.value = mirageLayer;
          await gTarget.layer.save();
        });
        await LanSyncLocalStore().saveReceiveSilentImportEnabled(true);

        final nowMs = DateTime.now().millisecondsSinceEpoch;
        final pkgPath = p.join(tmpDir.path, 'r11_tombstone_import.cs2pkg');
        await packageFilesInIsolate(
          PackageParams(
            exportDirPath: p.join(tmpDir.path, 'stage_r11_imp'),
            zipPath: pkgPath,
            jsonData: jsonEncode({
              'schemaVersion': lanSyncSchemaVersion,
              'packageType': packageTypeLanSync,
              'grenades': const [],
              'grenadeTombstones': [
                {
                  'uniqueId': 'r11-imp-del-g1',
                  'mapName': 'Mirage',
                  'deletedAt': nowMs + 60000,
                },
              ],
            }),
            filesToCopy: const [],
            schemaVersion: lanSyncSchemaVersion,
            packageType: packageTypeLanSync,
          ),
        );
        pkgBytes = await File(pkgPath).readAsBytes();
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          await isar.close(deleteFromDisk: true);
          if (await dbDir.exists()) {
            await dbDir.delete(recursive: true);
          }
          if (await tmpDir.exists()) {
            await tmpDir.delete(recursive: true);
          }
        });
      });

      await HttpOverrides.runWithHttpOverrides(() async {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
                home: LanSyncScreen(interfaceLister: _emptyTestInterfaces)),
          ),
        );
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 100));
          if (find.byType(LanSyncReceiveSection).evaluate().isNotEmpty &&
              find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
            final rs = tester.widget<LanSyncReceiveSection>(
              find.byType(LanSyncReceiveSection),
            );
            final ss = tester.widget<LanSyncSendSection>(
              find.byType(LanSyncSendSection),
            );
            if (rs.silentImportEnabled && !ss.isScanningDevices) break;
          }
        }

        // 先分别选中自定义地图与待删道具，并切到按地图视图观察两者状态
        await tester.ensureVisible(find.text('选择地图'));
        await tester.tap(find.text('选择地图'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        await tester.tap(find.text('CustomArena'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text('当前发送范围：地图：CustomArena'), findsOneWidget);

        await tester.ensureVisible(find.text('选择道具'));
        await tester.tap(find.text('选择道具'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        await tester.tap(find.text('导入墓碑删除烟'));
        await tester.pump();
        await tester.tap(find.textContaining('确认选择'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text('已选 1 个道具'), findsOneWidget);

        await tester.ensureVisible(find.text('按地图'));
        await tester.tap(find.text('按地图'));
        await tester.pump();
        expect(find.text('当前发送范围：地图：CustomArena'), findsOneWidget);
        expect(find.text('已选 1 个道具'), findsOneWidget);

        final controller = tester
            .widget<LanSyncReceiveSection>(find.byType(LanSyncReceiveSection))
            .receiveController;
        await tester.runAsync(() => controller.start(preferredPort: 0));
        await tester.pump();
        controller.setRequireAuthForUpload(false);
        final port = controller.port!;

        await tester.runAsync(() async {
          await isar.writeTxn(() async {
            await isar.gameMaps.delete(customMap.id);
          });
          final client = HttpClient();
          try {
            final reqResp = await LanSyncTransferClient.requestTransfer(
              host: '127.0.0.1',
              port: port,
              fileName: 'r11_tombstone_import.cs2pkg',
              sizeBytes: pkgBytes.length,
            );
            expect(reqResp.ok, isTrue);
            await controller.approveIncomingRequest(reqResp.requestId);
            final upReq = await client.post(
              InternetAddress.loopbackIPv4.address,
              port,
              controller.uploadPath,
            );
            upReq.persistentConnection = false;
            upReq.contentLength = pkgBytes.length;
            upReq.headers.set('x-transfer-request-id', reqResp.requestId);
            upReq.add(pkgBytes);
            final upResp = await upReq.close();
            await upResp.drain<void>();
            expect(upResp.statusCode, HttpStatus.ok);
          } finally {
            client.close(force: true);
          }
        });

        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 200));
          if (find.text('选择道具').evaluate().isNotEmpty &&
              find.text('当前发送范围：按地图（未选择）').evaluate().isNotEmpty) {
            break;
          }
        }

        expect(find.text('当前发送范围：按地图（未选择）'), findsOneWidget);
        expect(find.text('选择道具'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 50));
        expect(tester.takeException(), isNull);
      }, _DirectHttpOverrides());
    });
  });

  group('R12-S3 窄屏选择页与矮视口弹窗防溢出回归', () {
    testWidgets('300px 窄屏 LanSyncGrenadePickerScreen 选择栏与地图下拉不发生溢出',
        (tester) async {
      tester.view.physicalSize = const Size(300, 700);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar isar;
      late List<Grenade> grenades;
      const mapNameA = 'Mirage';
      const mapNameB = 'Dust2';

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_lan_r12_picker_');
        _mockTempPathProvider(tempDir);
        isar = await _openTestIsar(
          tempDir,
          'lan_r12_picker_${DateTime.now().microsecondsSinceEpoch}',
        );
        final mapA = GameMap(name: mapNameA, backgroundPath: '');
        final layerA = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final mapB = GameMap(name: mapNameB, backgroundPath: '');
        final layerB = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final g1 = Grenade(
          uniqueId: 'r12-pick-g1',
          title: '超窄屏测试烟雾弹_超长标题验证截断与布局安全',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.3,
          yRatio: 0.3,
        );
        final g2 = Grenade(
          uniqueId: 'r12-pick-g2',
          title: '超窄屏测试闪光弹',
          type: GrenadeType.flash,
          team: TeamType.ct,
          xRatio: 0.6,
          yRatio: 0.6,
        );
        await isar.writeTxn(() async {
          await isar.gameMaps.putAll([mapA, mapB]);
          await isar.mapLayers.putAll([layerA, layerB]);
          mapA.layers.add(layerA);
          mapB.layers.add(layerB);
          await mapA.layers.save();
          await mapB.layers.save();
          await isar.grenades.putAll([g1, g2]);
          g1.layer.value = layerA;
          g2.layer.value = layerB;
          await g1.layer.save();
          await g2.layer.save();
        });
        grenades = [g1, g2];
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      List<int>? pickedIds;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () async {
                      pickedIds = await Navigator.push<List<int>>(
                        context,
                        MaterialPageRoute(
                          builder: (_) => LanSyncGrenadePickerScreen(
                            grenades: grenades,
                            initialSelectedIds: {grenades.first.id},
                          ),
                        ),
                      );
                    },
                    child: const Text('打开选人页'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开选人页'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byType(LanSyncGrenadePickerScreen), findsOneWidget);
      expect(find.text('当前筛选全选 (1/2)'), findsOneWidget);
      expect(find.text('总计已选 1 个'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 切换地图下拉框筛选并校验窄屏选中态不溢出
      await tester.tap(find.byType(DropdownButtonFormField<String?>));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);

      await tester.tap(find.text(mapNameA).last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('当前筛选全选 (1/1)'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.tap(find.textContaining('确认选择'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(pickedIds, [grenades.first.id]);
      expect(tester.takeException(), isNull);
    });

    testWidgets('窄屏 LanSyncGrenadePickerScreen 超长地图名下拉框截断且不溢出', (tester) async {
      tester.view.physicalSize = const Size(380, 700);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar isar;
      late List<Grenade> grenades;
      const longMapName =
          'UltraLongCustomMapNameForDropdownEllipsisAndOverflowRegressionCheck_0123456789';

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_lan_r12_map_');
        _mockTempPathProvider(tempDir);
        isar = await _openTestIsar(
          tempDir,
          'lan_r12_map_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: longMapName, backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final g1 = Grenade(
          uniqueId: 'r12-map-g1',
          title: '长地图名测试道具',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.4,
          yRatio: 0.4,
        );
        await isar.writeTxn(() async {
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(layer);
          map.layers.add(layer);
          await map.layers.save();
          await isar.grenades.put(g1);
          g1.layer.value = layer;
          await g1.layer.save();
        });
        grenades = [g1];
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            home: LanSyncGrenadePickerScreen(
              grenades: grenades,
              initialSelectedIds: const {},
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);

      await tester.tap(find.byType(DropdownButtonFormField<String?>));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);

      await tester.tap(find.text(longMapName).last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
    });

    testWidgets('矮视口下同步冲突、传输审批与手动发送弹窗可滚动且不溢出', (tester) async {
      tester.view.physicalSize = const Size(420, 320);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late BuildContext hostContext;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) {
                hostContext = ctx;
                return const SizedBox.expand();
              },
            ),
          ),
        ),
      );

      // 1) 校验 showLanImportConflictNoticeDialog 矮视口滚动与确认返回
      final noticeItems = List.generate(
        5,
        (i) => GrenadePreviewItem(
          rawData: const {},
          uniqueId: 'notice-$i',
          title: '冲突道具_$i',
          type: GrenadeType.smoke,
          mapName: 'Mirage',
          layerName: 'Default',
          status: ImportStatus.skip,
          updatedAt: DateTime(2026, 1, 1),
        ),
      );
      final noticeFuture = showLanImportConflictNoticeDialog(
        hostContext,
        ImportConflictNotice(
          newerLocalGrenades: noticeItems,
          newerLocalDeleteConflicts: noticeItems.take(3).toList(),
          newerLocalFavoriteFolderDeletes: const ['默认夹', '常用烟雾'],
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('发现同步冲突'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('继续导入'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(await noticeFuture, isTrue);

      // 2) 校验 showLanTagConflictDialog（_showLanResolutionConflictDialog）矮视口滚动与批量勾选
      final tagFuture = showLanTagConflictDialog(
        hostContext,
        TagConflictItem(
          type: TagConflictType.uuidMismatch,
          sharedTag: const PackageTagData(
            tagUuid: 'tag-uuid-r12',
            mapName: 'Mirage',
            name: '分享侧标签名',
            dimension: TagDimension.area,
            colorValue: 0xFF2196F3,
            isSystem: false,
            updatedAt: 1700000000000,
          ),
          localTag: Tag(
            tagUuid: 'tag-uuid-r12',
            name: '本地侧标签名',
            colorValue: 0xFFFF9800,
            dimension: TagDimension.area,
            mapId: 1,
          ),
        ),
        index: 1,
        total: 2,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('标签冲突 1/2'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(find.text('接下来的冲突也一样操作'));
      await tester.tap(find.text('接下来的冲突也一样操作'));
      await tester.pump();
      await tester.tap(find.text('用分享'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final tagRes = await tagFuture;
      expect(tagRes?.resolution, ImportTagConflictResolution.shared);
      expect(tagRes?.applyToRemaining, isTrue);

      // 3) 校验 showLanAreaConflictDialog 矮视口无溢出
      final areaFuture = showLanAreaConflictDialog(
        hostContext,
        const AreaConflictGroup(
          tagUuid: 'area-uuid-r12',
          tagName: 'A区入口',
          mapName: 'Mirage',
          layers: ['1F', '2F', 'B1'],
        ),
        index: 1,
        total: 1,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('区域冲突 1/1'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('本地保留'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final areaRes = await areaFuture;
      expect(areaRes?.resolution, ImportAreaConflictResolution.keepLocal);

      // 4) 校验 buildLanIncomingTransferApprovalDialog 矮视口滚动与同意返回
      final approvalFuture = showLanIncomingTransferApprovalDialog(
        hostContext,
        LanIncomingTransferRequest(
          id: 'req-r12-s3',
          fileName: 'long_transfer_package_for_short_viewport_check.cs2pkg',
          sizeBytes: 2048,
          requestedAt: DateTime(2026, 1, 1),
          status: LanIncomingTransferRequestStatus.pending,
          senderName: '测试发送端设备',
          scopeSummary: '按地图（多张地图）',
          scopeMapKeys: const ['Mirage', 'Inferno', 'Dust2'],
          remoteAddress: '192.168.1.88',
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('收到传输请求'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('同意'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(await approvalFuture, isTrue);

      // 5) 校验 _LanManualSendDialog（showLanManualSendDialog）矮视口滚动与提交
      final manualFuture = showLanManualSendDialog(
        hostContext,
        initialHost: '192.168.1.50',
        initialPort: '',
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('手动输入IP地址和端口'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('连接并发送'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(await manualFuture, ('192.168.1.50', 39527));
      expect(tester.takeException(), isNull);
    });

    testWidgets('矮视口与放大字体下 showLanSendModeHelpDialog 可滚动且不溢出', (tester) async {
      tester.view.physicalSize = const Size(420, 320);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late BuildContext hostContext;
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: const TextScaler.linear(1.8),
            ),
            child: child!,
          ),
          home: Scaffold(
            body: Builder(
              builder: (ctx) {
                hostContext = ctx;
                return const SizedBox.expand();
              },
            ),
          ),
        ),
      );

      final helpFuture = showLanSendModeHelpDialog(hostContext);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('同步模式说明'), findsOneWidget);
      expect(find.text('全量模式'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(SingleChildScrollView),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);

      // 滚动查看底部说明并点击关闭，确认大字号矮视口下完整可达
      await tester.ensureVisible(find.textContaining('manifest'));
      await tester.pump();
      expect(tester.takeException(), isNull);

      await tester.tap(find.text('我知道了'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await helpFuture;
      expect(find.text('同步模式说明'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('LanSyncScreen 快速连点手动输入与同步模式说明仅弹单层弹窗且关闭后可重开', (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues({});
      late Directory tempDir;
      late Isar isar;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_lan_r16_dialog_');
        _mockTempPathProvider(tempDir);
        isar = await _openTestIsar(
          tempDir,
          'lan_r16_dialog_${DateTime.now().microsecondsSinceEpoch}',
        );
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            home: LanSyncScreen(interfaceLister: _emptyTestInterfaces),
          ),
        ),
      );
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
        if (find.text('手动输入').evaluate().isNotEmpty) break;
      }

      // 同帧快速连点手动输入，应只弹出一层手动发送弹窗
      await tester.ensureVisible(find.text('手动输入'));
      await tester.tap(find.text('手动输入'));
      await tester.tap(find.text('手动输入'), warnIfMissed: false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('手动输入IP地址和端口'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('手动输入IP地址和端口'), findsNothing);

      // 关闭弹窗释放锁后可再次打开手动输入弹窗
      await tester.tap(find.text('手动输入'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('手动输入IP地址和端口'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // 同帧快速连点同步模式说明，应只弹出一层说明弹窗且关闭后可再次打开
      final helpFinder = find.byTooltip('同步模式说明');
      await tester.ensureVisible(helpFinder);
      await tester.tap(helpFinder);
      await tester.tap(helpFinder, warnIfMissed: false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('同步模式说明'), findsOneWidget);
      await tester.tap(find.text('我知道了'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('同步模式说明'), findsNothing);

      await tester.tap(helpFinder);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('同步模式说明'), findsOneWidget);
      await tester.tap(find.text('我知道了'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.takeException(), isNull);
    });

    testWidgets('LanSyncGrenadePickerScreen 快速连点确认选择仅弹出自身不连带弹出底层页面',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues({});
      late Directory tempDir;
      late Isar isar;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_lan_r16_picker_');
        _mockTempPathProvider(tempDir);
        isar = await _openTestIsar(
          tempDir,
          'lan_r16_picker_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final g1 = Grenade(
          uniqueId: 'r16-pick-g1',
          title: '快速确认烟雾',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.4,
          yRatio: 0.4,
        );
        await isar.writeTxn(() async {
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(layer);
          map.layers.add(layer);
          await map.layers.save();
          await isar.grenades.put(g1);
          g1.layer.value = layer;
          await g1.layer.save();
        });
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) => Center(
                  child: ElevatedButton(
                    onPressed: () {
                      Navigator.of(ctx).push(
                        MaterialPageRoute(
                          builder: (_) => LanSyncScreen(
                            interfaceLister: _emptyTestInterfaces,
                          ),
                        ),
                      );
                    },
                    child: const Text('进入同步页'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('进入同步页'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
        if (find.text('选择道具').evaluate().isNotEmpty) break;
      }

      await tester.ensureVisible(find.text('选择道具'));
      await tester.tap(find.text('选择道具'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byType(LanSyncGrenadePickerScreen), findsOneWidget);

      await tester.tap(find.text('快速确认烟雾'));
      await tester.pump();

      // 同帧与退场动画窗口连续点击确认选择，只应弹出选择器自身并保留底层 LanSyncScreen
      final confirmFinder = find.textContaining('确认选择');
      await tester.tap(confirmFinder);
      await tester.tap(confirmFinder, warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(confirmFinder, warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();

      expect(find.byType(LanSyncGrenadePickerScreen), findsNothing);
      expect(find.byType(LanSyncScreen), findsOneWidget);
      expect(find.text('已选 1 个道具'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.takeException(), isNull);
    });

    testWidgets('6个LAN同步弹窗同帧连点及onSubmitted同帧点击仅关闭弹窗不弹出底层页面', (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late BuildContext hostContext;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (rootCtx) => Center(
                child: ElevatedButton(
                  onPressed: () {
                    Navigator.of(rootCtx).push(
                      MaterialPageRoute<void>(
                        builder: (_) => Scaffold(
                          body: Builder(
                            builder: (ctx) {
                              hostContext = ctx;
                              return const Center(child: Text('LAN_HOST_PAGE'));
                            },
                          ),
                        ),
                      ),
                    );
                  },
                  child: const Text('OPEN_HOST'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('OPEN_HOST'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('LAN_HOST_PAGE'), findsOneWidget);
      expect(Navigator.of(hostContext).canPop(), isTrue);

      // 1) _LanManualSendDialog：取消按钮同帧连点不弹出底层页
      final manualCancelFuture = showLanManualSendDialog(
        hostContext,
        initialHost: '192.168.1.20',
        initialPort: '39527',
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final cancelBtn = find.text('取消');
      await tester.tap(cancelBtn);
      await tester.tap(cancelBtn, warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(cancelBtn, warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 350));
      expect(await manualCancelFuture, isNull);
      expect(find.text('LAN_HOST_PAGE'), findsOneWidget);
      expect(Navigator.of(hostContext).canPop(), isTrue);

      // 1b) _LanManualSendDialog：无效端口校验失败后不锁死，修正后 onSubmitted 同帧点击只关闭弹窗
      final manualSubmitFuture = showLanManualSendDialog(
        hostContext,
        initialHost: '192.168.1.21',
        initialPort: 'bad',
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('连接并发送'));
      await tester.pump();
      expect(find.text('手动输入IP地址和端口'), findsOneWidget);

      await tester.enterText(find.byType(TextField).last, '39528');
      await tester.tap(find.byType(TextField).last);
      await tester.pump();
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.tap(find.text('连接并发送'), warnIfMissed: false);
      await tester.tap(find.text('取消'), warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.text('连接并发送'), warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 350));
      expect(await manualSubmitFuture, ('192.168.1.21', 39528));
      expect(find.text('LAN_HOST_PAGE'), findsOneWidget);
      expect(Navigator.of(hostContext).canPop(), isTrue);

      // 2) showLanMapPickerDialog：同帧连点地图选项
      final maps = [
        GameMap(name: 'Mirage', backgroundPath: ''),
        GameMap(name: 'Inferno', backgroundPath: ''),
      ];
      final mapFuture = showLanMapPickerDialog(hostContext, maps);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('Mirage'));
      await tester.tap(find.text('Inferno'), warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.text('Mirage'), warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 350));
      expect((await mapFuture)?.name, 'Mirage');
      expect(find.text('LAN_HOST_PAGE'), findsOneWidget);
      expect(Navigator.of(hostContext).canPop(), isTrue);

      // 3) showLanSendModeHelpDialog：同帧连点“我知道了”
      final helpFuture = showLanSendModeHelpDialog(hostContext);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('我知道了'));
      await tester.tap(find.text('我知道了'), warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.text('我知道了'), warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 350));
      await helpFuture;
      expect(find.text('LAN_HOST_PAGE'), findsOneWidget);
      expect(Navigator.of(hostContext).canPop(), isTrue);

      // 4) buildLanIncomingTransferApprovalDialog：经 DialogRoute 弹出并同帧连点
      final approvalReq = LanIncomingTransferRequest(
        id: 'req-r17-s3',
        fileName: 'sync_pkg.cs2pkg',
        sizeBytes: 1024,
        requestedAt: DateTime(2026, 1, 1),
        status: LanIncomingTransferRequestStatus.pending,
      );
      final approvalFuture =
          Navigator.of(hostContext, rootNavigator: true).push(
        DialogRoute<bool>(
          context: hostContext,
          barrierDismissible: false,
          builder: (ctx) =>
              buildLanIncomingTransferApprovalDialog(ctx, approvalReq),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('同意'));
      await tester.tap(find.text('拒绝'), warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.text('同意'), warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 350));
      expect(await approvalFuture, isTrue);
      expect(find.text('LAN_HOST_PAGE'), findsOneWidget);
      expect(Navigator.of(hostContext).canPop(), isTrue);

      // 5) showLanImportConflictNoticeDialog：同帧连点“继续导入”与“取消”
      final noticeFuture = showLanImportConflictNoticeDialog(
        hostContext,
        ImportConflictNotice(
          newerLocalFavoriteFolderDeletes: const ['默认收藏夹'],
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('继续导入'));
      await tester.tap(find.text('取消'), warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.text('继续导入'), warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 350));
      expect(await noticeFuture, isTrue);
      expect(find.text('LAN_HOST_PAGE'), findsOneWidget);
      expect(Navigator.of(hostContext).canPop(), isTrue);

      // 6a) _showLanResolutionConflictDialog（标签冲突）：同帧连点多个决策按钮
      final tagFuture = showLanTagConflictDialog(
        hostContext,
        TagConflictItem(
          type: TagConflictType.uuidMismatch,
          sharedTag: const PackageTagData(
            tagUuid: 'tag-r17-s3',
            mapName: 'Mirage',
            name: '远端标签',
            dimension: TagDimension.area,
            colorValue: 0xFF2196F3,
            isSystem: false,
            updatedAt: 1700000000000,
          ),
          localTag: Tag(
            tagUuid: 'tag-r17-s3',
            name: '本地标签',
            colorValue: 0xFFFF9800,
            dimension: TagDimension.area,
            mapId: 1,
          ),
        ),
        index: 1,
        total: 1,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('用分享'));
      await tester.tap(find.text('用本地'), warnIfMissed: false);
      await tester.tap(find.text('取消导入'), warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.text('用分享'), warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 350));
      expect((await tagFuture)?.resolution, ImportTagConflictResolution.shared);
      expect(find.text('LAN_HOST_PAGE'), findsOneWidget);
      expect(Navigator.of(hostContext).canPop(), isTrue);

      // 6b) _showLanResolutionConflictDialog（区域冲突）：同帧连点取消与保留本地
      final areaFuture = showLanAreaConflictDialog(
        hostContext,
        const AreaConflictGroup(
          tagUuid: 'area-r17-s3',
          tagName: 'A区',
          mapName: 'Mirage',
          layers: ['1F'],
        ),
        index: 1,
        total: 1,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('本地保留'));
      await tester.tap(find.text('分享覆盖'), warnIfMissed: false);
      await tester.tap(find.text('取消导入'), warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.text('本地保留'), warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 350));
      expect(
        (await areaFuture)?.resolution,
        ImportAreaConflictResolution.keepLocal,
      );
      expect(find.text('LAN_HOST_PAGE'), findsOneWidget);
      expect(Navigator.of(hostContext).canPop(), isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets('buildLanIncomingTransferApprovalDialog 父级重建调用builder时不重置闭合锁',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final textScaleNotifier = ValueNotifier<double>(1.0);
      addTearDown(textScaleNotifier.dispose);
      late BuildContext hostContext;
      var dialogBuildCount = 0;

      await tester.pumpWidget(
        ValueListenableBuilder<double>(
          valueListenable: textScaleNotifier,
          builder: (context, scale, _) => MaterialApp(
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: TextScaler.linear(scale),
              ),
              child: child!,
            ),
            home: Scaffold(
              body: Builder(
                builder: (rootCtx) => Center(
                  child: ElevatedButton(
                    onPressed: () {
                      Navigator.of(rootCtx).push(
                        MaterialPageRoute<void>(
                          builder: (_) => Scaffold(
                            body: Builder(
                              builder: (ctx) {
                                hostContext = ctx;
                                return const Center(
                                    child: Text('LAN_HOST_PAGE'));
                              },
                            ),
                          ),
                        ),
                      );
                    },
                    child: const Text('OPEN_HOST'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('OPEN_HOST'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      final req = LanIncomingTransferRequest(
        id: 'req-rebuild-lock',
        fileName: 'rebuild.cs2pkg',
        sizeBytes: 512,
        requestedAt: DateTime(2026, 1, 1),
        status: LanIncomingTransferRequestStatus.pending,
      );
      final approvalFuture =
          Navigator.of(hostContext, rootNavigator: true).push(
        DialogRoute<bool>(
          context: hostContext,
          barrierDismissible: false,
          builder: (ctx) {
            MediaQuery.of(ctx);
            dialogBuildCount++;
            return buildLanIncomingTransferApprovalDialog(ctx, req);
          },
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final initialBuildCount = dialogBuildCount;

      // 首次点击“同意”进入退场后，触发外层 Overlay/MediaQuery 重建再次调用 builder，锁仍应生效
      await tester.tap(find.text('同意'));
      textScaleNotifier.value = 1.2;
      await tester.pump(const Duration(milliseconds: 40));
      expect(dialogBuildCount, greaterThan(initialBuildCount));

      await tester.tap(find.text('拒绝'), warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 350));

      expect(await approvalFuture, isTrue);
      expect(find.text('LAN_HOST_PAGE'), findsOneWidget);
      expect(Navigator.of(hostContext).canPop(), isTrue);
      expect(tester.takeException(), isNull);
    });
  });

  group('R24-S3 局域网同步 Isar 关库安全回归', () {
    test('LanReceiveRequestRouter /v1/transfer/manifest 在 Isar 关库时返回 503 且不抛异常',
        () async {
      final zoneErrors = <Object>[];
      await runZonedGuarded(() async {
        await HttpOverrides.runWithHttpOverrides(() async {
          final tempDir =
              await Directory.systemTemp.createTemp('gh_lan_r24_manifest_');
          final isar = await _openTestIsar(
            tempDir,
            'lan_r24_manifest_${DateTime.now().microsecondsSinceEpoch}',
          );
          final delegate = _RaceDisposingRouterDelegate(isar);
          final router = LanReceiveRequestRouter(delegate);
          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          delegate.boundPort = server.port;
          server.listen(router.handleRequest);
          addTearDown(() async {
            await server.close(force: true);
            if (isar.isOpen) {
              await isar.close(deleteFromDisk: true);
            }
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });

          await isar.close(deleteFromDisk: true);
          expect(isar.isOpen, isFalse);
          expect(delegate.isDisposed, isFalse);

          final client = HttpClient();
          try {
            final req = await client.post(
              InternetAddress.loopbackIPv4.address,
              server.port,
              LanReceiveRequestRouter.transferManifestPath,
            );
            req.headers.contentType = ContentType.json;
            req.write(jsonEncode({
              'manifestSchemaVersion': 1,
              'scopeMapKeys': const <String>[],
            }));
            final resp = await req.close();
            final body = jsonDecode(await utf8.decodeStream(resp)) as Map;
            expect(resp.statusCode, HttpStatus.serviceUnavailable);
            expect(body['ok'], isFalse);
            expect(body['error'], 'receiver_disposed');
          } finally {
            client.close(force: true);
          }
        }, _DirectHttpOverrides());
      }, (error, stack) {
        zoneErrors.add(error);
      });
      expect(zoneErrors, isEmpty);
    });

    testWidgets('LanSyncScreen._importTaskSilently 在 Isar 关库时回退空闲状态且不删除接收包',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final dbDir =
          Directory.systemTemp.createTempSync('gh_lan_r24_silent_db_');
      final tmpDir =
          Directory.systemTemp.createTempSync('gh_lan_r24_silent_tmp_');
      _mockTempPathProvider(tmpDir);
      late Isar isar;
      late List<int> pkgBytes;
      await tester.runAsync(() async {
        isar = await _openTestIsar(
          dbDir,
          'r24_silent_${DateTime.now().microsecondsSinceEpoch}',
        );
        await LanSyncLocalStore().saveReceiveSilentImportEnabled(true);
        final pkgPath = p.join(tmpDir.path, 'r24_silent_pkg.cs2pkg');
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        await packageFilesInIsolate(
          PackageParams(
            exportDirPath: p.join(tmpDir.path, 'stage_r24_silent'),
            zipPath: pkgPath,
            jsonData: jsonEncode({
              'schemaVersion': lanSyncSchemaVersion,
              'packageType': packageTypeLanSync,
              'grenades': [
                {
                  'uniqueId': 'r24-silent-g1',
                  'title': '关库保留测试烟',
                  'type': GrenadeType.smoke,
                  'team': TeamType.t,
                  'mapName': 'Mirage',
                  'layerName': 'Default',
                  'x': 0.5,
                  'y': 0.5,
                  'createdAt': nowMs,
                  'updatedAt': nowMs,
                  'steps': const [],
                },
              ],
            }),
            filesToCopy: const [],
            schemaVersion: lanSyncSchemaVersion,
            packageType: packageTypeLanSync,
          ),
        );
        pkgBytes = await File(pkgPath).readAsBytes();
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          if (isar.isOpen) {
            await isar.close(deleteFromDisk: true);
          }
          if (await dbDir.exists()) {
            await dbDir.delete(recursive: true);
          }
          if (await tmpDir.exists()) {
            await tmpDir.delete(recursive: true);
          }
        });
      });

      await HttpOverrides.runWithHttpOverrides(() async {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              home: LanSyncScreen(interfaceLister: _emptyTestInterfaces),
            ),
          ),
        );
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 200));
          if (find.byType(LanSyncReceiveSection).evaluate().isNotEmpty &&
              find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
            final rs = tester.widget<LanSyncReceiveSection>(
              find.byType(LanSyncReceiveSection),
            );
            final ss = tester.widget<LanSyncSendSection>(
              find.byType(LanSyncSendSection),
            );
            if (rs.silentImportEnabled && !ss.isScanningDevices) break;
          }
        }

        final receiveSectionBefore = tester.widget<LanSyncReceiveSection>(
          find.byType(LanSyncReceiveSection),
        );
        final controller = receiveSectionBefore.receiveController;
        await tester.runAsync(() => controller.start(preferredPort: 0));
        await tester.pump();
        controller.setRequireAuthForUpload(false);
        final port = controller.port!;

        // 压栈占位路由，待包上传完成后再回到同步页手工触发静默导入并在窗口期关库
        final nav = Navigator.of(tester.element(find.byType(LanSyncScreen)));
        unawaited(
          nav.push<void>(
            MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('R24占位路由')),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        late String transferRequestId;
        await tester.runAsync(() async {
          final client = HttpClient();
          try {
            final reqResp = await LanSyncTransferClient.requestTransfer(
              host: '127.0.0.1',
              port: port,
              fileName: 'r24_silent_pkg.cs2pkg',
              sizeBytes: pkgBytes.length,
            );
            expect(reqResp.ok, isTrue);
            transferRequestId = reqResp.requestId;
            await controller.approveIncomingRequest(transferRequestId);
            final uploadReq = await client.post(
              InternetAddress.loopbackIPv4.address,
              port,
              controller.uploadPath,
            );
            uploadReq.persistentConnection = false;
            uploadReq.contentLength = pkgBytes.length;
            uploadReq.headers.set('x-transfer-request-id', transferRequestId);
            uploadReq.add(pkgBytes);
            final uploadResp = await uploadReq.close();
            await uploadResp.drain<void>();
            expect(uploadResp.statusCode, HttpStatus.ok);
          } finally {
            client.close(force: true);
          }
        });

        nav.pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        final receiveSection = tester.widget<LanSyncReceiveSection>(
          find.byType(LanSyncReceiveSection),
        );
        final pendingTask = controller.tasks
            .firstWhere((e) => e.status == LanReceiveTaskStatus.pending);
        expect(File(pendingTask.filePath).existsSync(), isTrue);

        receiveSection.onImportPendingTask!(pendingTask);

        // 在静默导入异步解析窗口期内立即关闭 Isar，验证任务回退空闲态且不删包
        await tester.runAsync(() => isar.close(deleteFromDisk: true));
        expect(isar.isOpen, isFalse);

        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(tester.takeException(), isNull);
        expect(File(pendingTask.filePath).existsSync(), isTrue);

        final currentTask = controller.tasks.firstWhere(
          (e) => e.id == pendingTask.id,
        );
        expect(currentTask.status, LanReceiveTaskStatus.pending);
        final currentReq = controller.incomingRequests.firstWhere(
          (e) => e.id == transferRequestId,
        );
        expect(
          currentReq.status,
          LanIncomingTransferRequestStatus.uploadedWaitImport,
        );

        await tester.runAsync(() async {
          final history = await LanSyncLocalStore().loadHistory();
          expect(
            history.any((item) => item.title == '静默导入失败'),
            isFalse,
          );
        });

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 50));
        expect(tester.takeException(), isNull);
      }, _DirectHttpOverrides());
    });

    testWidgets(
        'LanSyncGrenadePickerScreen 与 LanSyncScreen 选图选人发送在 Isar 关库及导航恢复后不抛异常',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues({});
      late Directory tempDir;
      late Isar isar;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_lan_r24_pick_');
        _mockTempPathProvider(tempDir);
        isar = await _openTestIsar(
          tempDir,
          'lan_r24_pick_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final grenade = Grenade(
          uniqueId: 'r24-pick-g1',
          title: '关库选择器测试烟',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.3,
          yRatio: 0.3,
        );
        await isar.writeTxn(() async {
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(layer);
          map.layers.add(layer);
          await map.layers.save();
          await isar.grenades.put(grenade);
          grenade.layer.value = layer;
          await grenade.layer.save();
        });
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          if (isar.isOpen) {
            await isar.close(deleteFromDisk: true);
          }
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            home: LanSyncScreen(interfaceLister: _emptyTestInterfaces),
          ),
        ),
      );
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
        if (find.text('选择道具').evaluate().isNotEmpty) break;
      }

      await tester.ensureVisible(find.text('选择道具'));
      await tester.tap(find.text('选择道具'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byType(LanSyncGrenadePickerScreen), findsOneWidget);

      // 选定地图筛选后再关闭 Isar，验证选择器 rebuild 不触发 loadSync 崩溃或下拉断言
      await tester.tap(find.text('全部地图'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      await tester.tap(find.text('Mirage').last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      await tester.runAsync(() => isar.close(deleteFromDisk: true));
      await tester.pump();
      expect(find.byType(LanSyncGrenadePickerScreen), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 弹出选择器返回 _pickGrenadesForSend 恢复点并继续触发选图与发送，均应安全早退
      Navigator.of(
        tester.element(find.byType(LanSyncGrenadePickerScreen)),
      ).pop(<int>[1]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byType(LanSyncScreen), findsOneWidget);
      expect(tester.takeException(), isNull);

      final sendSection = tester.widget<LanSyncSendSection>(
        find.byType(LanSyncSendSection),
      );
      sendSection.onPickMapForSend();
      sendSection.onPickGrenadesForSend();
      sendSection.onSendToHostPort('127.0.0.1', 39527);
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.takeException(), isNull);
    });
  });

  group('R26-S3 非静默导入预览关库回退与待导入移除回归', () {
    Future<void> runPreviewClosedRecoveryScenario(
      WidgetTester tester, {
      required String tempPrefix,
      required String fileName,
      required String uniqueId,
      required Future<void> Function({
        required Isar isar,
        required LanSyncReceiveController controller,
        required LanReceivedPackageTask pendingTask,
        required String transferRequestId,
      }) onRecovered,
    }) async {
      tester.view.physicalSize = const Size(1280, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final dbDir = Directory.systemTemp.createTempSync('${tempPrefix}_db_');
      final tmpDir = Directory.systemTemp.createTempSync('${tempPrefix}_tmp_');
      _mockTempPathProvider(tmpDir);
      late Isar isar;
      late List<int> pkgBytes;
      await tester.runAsync(() async {
        isar = await _openTestIsar(
          dbDir,
          '${tempPrefix}_${DateTime.now().microsecondsSinceEpoch}',
        );
        await LanSyncLocalStore().saveReceiveSilentImportEnabled(false);
        final pkgPath = p.join(tmpDir.path, fileName);
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        await packageFilesInIsolate(
          PackageParams(
            exportDirPath: p.join(tmpDir.path, 'stage_$tempPrefix'),
            zipPath: pkgPath,
            jsonData: jsonEncode({
              'schemaVersion': lanSyncSchemaVersion,
              'packageType': packageTypeLanSync,
              'grenades': [
                {
                  'uniqueId': uniqueId,
                  'title': '关库预览回退测试烟',
                  'type': GrenadeType.smoke,
                  'team': TeamType.t,
                  'mapName': 'Mirage',
                  'layerName': 'Default',
                  'x': 0.5,
                  'y': 0.5,
                  'createdAt': nowMs,
                  'updatedAt': nowMs,
                  'steps': const [],
                },
              ],
            }),
            filesToCopy: const [],
            schemaVersion: lanSyncSchemaVersion,
            packageType: packageTypeLanSync,
          ),
        );
        pkgBytes = await File(pkgPath).readAsBytes();
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          if (isar.isOpen) {
            await isar.close(deleteFromDisk: true);
          }
          if (await dbDir.exists()) {
            await dbDir.delete(recursive: true);
          }
          if (await tmpDir.exists()) {
            await tmpDir.delete(recursive: true);
          }
        });
      });

      await HttpOverrides.runWithHttpOverrides(() async {
        var previewRoutePushed = false;
        final routeObserver = _CallbackNavigatorObserver(
          onPushed: (route) {
            if (route is MaterialPageRoute<String>) {
              previewRoutePushed = true;
            }
          },
        );
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              navigatorObservers: [routeObserver],
              home: LanSyncScreen(interfaceLister: _emptyTestInterfaces),
            ),
          ),
        );
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 200));
          if (find.byType(LanSyncReceiveSection).evaluate().isNotEmpty &&
              find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
            final rs = tester.widget<LanSyncReceiveSection>(
              find.byType(LanSyncReceiveSection),
            );
            final ss = tester.widget<LanSyncSendSection>(
              find.byType(LanSyncSendSection),
            );
            if (!rs.silentImportEnabled && !ss.isScanningDevices) break;
          }
        }

        final controller = tester
            .widget<LanSyncReceiveSection>(find.byType(LanSyncReceiveSection))
            .receiveController;
        await tester.runAsync(() => controller.start(preferredPort: 0));
        await tester.pump();
        controller.setRequireAuthForUpload(false);
        final port = controller.port!;

        final nav = Navigator.of(tester.element(find.byType(LanSyncScreen)));
        unawaited(
          nav.push<void>(
            MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('R26占位路由')),
            ),
          ),
        );
        await tester.pumpAndSettle();

        late String transferRequestId;
        await tester.runAsync(() async {
          final client = HttpClient();
          try {
            final reqResp = await LanSyncTransferClient.requestTransfer(
              host: '127.0.0.1',
              port: port,
              fileName: fileName,
              sizeBytes: pkgBytes.length,
            );
            expect(reqResp.ok, isTrue);
            transferRequestId = reqResp.requestId;
            await controller.approveIncomingRequest(transferRequestId);
            final uploadReq = await client.post(
              InternetAddress.loopbackIPv4.address,
              port,
              controller.uploadPath,
            );
            uploadReq.persistentConnection = false;
            uploadReq.contentLength = pkgBytes.length;
            uploadReq.headers.set('x-transfer-request-id', transferRequestId);
            uploadReq.add(pkgBytes);
            final uploadResp = await uploadReq.close();
            await uploadResp.drain<void>();
            expect(uploadResp.statusCode, HttpStatus.ok);
          } finally {
            client.close(force: true);
          }
        });

        nav.pop();
        await tester.pumpAndSettle();

        final receiveSection = tester.widget<LanSyncReceiveSection>(
          find.byType(LanSyncReceiveSection),
        );
        final pendingTask = controller.tasks
            .firstWhere((e) => e.status == LanReceiveTaskStatus.pending);
        expect(File(pendingTask.filePath).existsSync(), isTrue);

        // 推进 _ensureImportFileExists 并通过 idle() 触发 Navigator.push，在 initState 前关库避免 Isar 查询互锁
        previewRoutePushed = false;
        receiveSection.onImportPendingTask!(pendingTask);
        for (var i = 0; i < 60 && !previewRoutePushed; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.idle();
        }
        expect(previewRoutePushed, isTrue);
        await tester.runAsync(() => isar.close(deleteFromDisk: true));
        expect(isar.isOpen, isFalse);

        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
          if (find.byType(ImportPreviewScreen).evaluate().isNotEmpty &&
              find.text('返回').evaluate().isNotEmpty) {
            break;
          }
        }
        expect(find.byType(ImportPreviewScreen), findsOneWidget);
        expect(find.text('返回'), findsOneWidget);
        await tester.pumpAndSettle();
        await tester.tap(find.text('返回'));
        await tester.pumpAndSettle();

        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 100));
          final currentTask = controller.tasks.firstWhere(
            (e) => e.id == pendingTask.id,
          );
          if (find.byType(ImportPreviewScreen).evaluate().isEmpty &&
              currentTask.status == LanReceiveTaskStatus.pending) {
            break;
          }
        }

        expect(find.byType(LanSyncScreen), findsOneWidget);
        await onRecovered(
          isar: isar,
          controller: controller,
          pendingTask: pendingTask,
          transferRequestId: transferRequestId,
        );

        await tester.runAsync(() => controller.stop());
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 50));
        expect(tester.takeException(), isNull);
      }, _DirectHttpOverrides());
    }

    testWidgets('LanSyncScreen._openImportPreview 在预览失败返回与关库入口均回退任务且保留同步包',
        (tester) async {
      await runPreviewClosedRecoveryScenario(
        tester,
        tempPrefix: 'gh_lan_r26_s3_01',
        fileName: 'r26_preview_pkg.cs2pkg',
        uniqueId: 'r26-preview-g1',
        onRecovered: ({
          required isar,
          required controller,
          required pendingTask,
          required transferRequestId,
        }) async {
          expect(isar.isOpen, isFalse);
          expect(File(pendingTask.filePath).existsSync(), isTrue);
          final recoveredTask = controller.tasks.firstWhere(
            (e) => e.id == pendingTask.id,
          );
          expect(recoveredTask.status, LanReceiveTaskStatus.pending);
          final recoveredReq = controller.incomingRequests.firstWhere(
            (e) => e.id == transferRequestId,
          );
          expect(
            recoveredReq.status,
            LanIncomingTransferRequestStatus.uploadedWaitImport,
          );

          await tester.runAsync(() async {
            final history = await LanSyncLocalStore().loadHistory();
            expect(history.any((item) => item.title == '导入失败'), isFalse);
            expect(history.any((item) => item.title == '取消导入'), isFalse);
          });

          // 关库后从入口再次触发非静默导入，也应安全回退、不删包且不锁死状态
          final receiveSectionAfter = tester.widget<LanSyncReceiveSection>(
            find.byType(LanSyncReceiveSection),
          );
          receiveSectionAfter.onImportPendingTask!(recoveredTask);
          await tester.pump();
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 100));

          expect(find.byType(ImportPreviewScreen), findsNothing);
          expect(File(pendingTask.filePath).existsSync(), isTrue);
          expect(
            controller.tasks.firstWhere((e) => e.id == pendingTask.id).status,
            LanReceiveTaskStatus.pending,
          );
          expect(
            controller.incomingRequests
                .firstWhere((e) => e.id == transferRequestId)
                .status,
            LanIncomingTransferRequestStatus.uploadedWaitImport,
          );
          await tester.runAsync(() async {
            final history = await LanSyncLocalStore().loadHistory();
            expect(history.any((item) => item.title == '导入失败'), isFalse);
            expect(history.any((item) => item.title == '取消导入'), isFalse);
          });
        },
      );
    });

    testWidgets('LanSyncScreen 关库回退进入 _handledImportTaskIds 后点击待导入任务移除按钮仍可正常删除',
        (tester) async {
      await runPreviewClosedRecoveryScenario(
        tester,
        tempPrefix: 'gh_lan_r26_s3_02',
        fileName: 'r26_remove_pkg.cs2pkg',
        uniqueId: 'r26-remove-g1',
        onRecovered: ({
          required isar,
          required controller,
          required pendingTask,
          required transferRequestId,
        }) async {
          expect(isar.isOpen, isFalse);
          expect(File(pendingTask.filePath).existsSync(), isTrue);
          expect(find.text('移除'), findsOneWidget);

          await tester.ensureVisible(find.text('移除'));
          await tester.tap(find.text('移除'));
          await tester.pump();

          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 50));
            final reqStatus = controller.incomingRequests
                .firstWhere((e) => e.id == transferRequestId)
                .status;
            if (reqStatus == LanIncomingTransferRequestStatus.importCancelled &&
                !controller.tasks.any((e) => e.id == pendingTask.id)) {
              break;
            }
          }

          expect(
            controller.tasks.any((e) => e.id == pendingTask.id),
            isFalse,
          );
          expect(File(pendingTask.filePath).existsSync(), isFalse);
          expect(
            controller.incomingRequests
                .firstWhere((e) => e.id == transferRequestId)
                .status,
            LanIncomingTransferRequestStatus.importCancelled,
          );
          await tester.runAsync(() async {
            final history = await LanSyncLocalStore().loadHistory();
            expect(
              history.where((item) => item.title == '取消导入').length,
              1,
            );
            expect(history.any((item) => item.title == '导入失败'), isFalse);
          });
        },
      );
    });
  });

  group('R31-07 LAN 接收端 stop 与在途控制请求启停竞态回归', () {
    test(
        'LanReceiveRequestRouter 在 stop() 发生于 /v1/pair/request 与 /v1/transfer/request 读取请求体异步间隙及入口时返回 503 且不保存密钥或残留 pending 请求',
        () async {
      final zoneErrors = <Object>[];
      await runZonedGuarded(() async {
        await HttpOverrides.runWithHttpOverrides(() async {
          final tempDir =
              await Directory.systemTemp.createTemp('gh_lan_r31_07_router_');
          final isar = await _openTestIsar(
            tempDir,
            'lan_r31_07_${DateTime.now().microsecondsSinceEpoch}',
          );
          final delegate = _RaceDisposingRouterDelegate(isar)
            ..expectedPairCode = '123456';
          final router = LanReceiveRequestRouter(delegate);
          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          delegate.boundPort = server.port;
          server.listen(router.handleRequest);
          addTearDown(() async {
            await server.close(force: true);
            await isar.close(deleteFromDisk: true);
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });

          Future<String> sendSplitJsonAndReadResponse({
            required String path,
            required String firstHalf,
            required String secondHalf,
            required VoidCallback beforeSecondHalf,
          }) async {
            final fullBytes = utf8.encode('$firstHalf$secondHalf');
            final sock = await Socket.connect(
              InternetAddress.loopbackIPv4,
              server.port,
            );
            try {
              sock.write(
                'POST $path HTTP/1.1\r\n'
                'Host: 127.0.0.1:${server.port}\r\n'
                'Content-Type: application/json\r\n'
                'Content-Length: ${fullBytes.length}\r\n'
                'Connection: close\r\n\r\n',
              );
              sock.add(utf8.encode(firstHalf));
              await sock.flush();
              await Future<void>.delayed(const Duration(milliseconds: 25));
              beforeSecondHalf();
              sock.add(utf8.encode(secondHalf));
              await sock.flush();
              return await utf8.decodeStream(sock);
            } finally {
              sock.destroy();
            }
          }

          Future<void> expectStopped503OnPost(
            String path,
            Map<String, dynamic> payload,
          ) async {
            final client = HttpClient();
            try {
              final req = await client.post(
                InternetAddress.loopbackIPv4.address,
                server.port,
                path,
              );
              req.headers.contentType = ContentType.json;
              req.write(jsonEncode(payload));
              final resp = await req.close();
              final body = jsonDecode(await utf8.decodeStream(resp)) as Map;
              expect(resp.statusCode, HttpStatus.serviceUnavailable);
              expect(body['ok'], isFalse);
              expect(body['error'], 'receiver_disposed');
            } finally {
              client.close(force: true);
            }
          }

          delegate.isRunning = true;
          final pairRaceResp = await sendSplitJsonAndReadResponse(
            path: LanReceiveRequestRouter.pairPath,
            firstHalf: '{"pairCode":"123456"',
            secondHalf: ',"peerId":"peer-race","deviceName":"RacePeer"}',
            beforeSecondHalf: () => delegate.isRunning = false,
          );
          expect(pairRaceResp, contains('503'));
          expect(pairRaceResp, contains('receiver_disposed'));
          expect(delegate.savedTrustedPeerSecrets, isEmpty);
          expect(delegate.clearPairCodeCount, 0);

          delegate.isRunning = true;
          final transferRaceResp = await sendSplitJsonAndReadResponse(
            path: LanReceiveRequestRouter.transferRequestPath,
            firstHalf: '{"fileName":"race_stop.cs2pkg"',
            secondHalf: ',"sizeBytes":256}',
            beforeSecondHalf: () => delegate.isRunning = false,
          );
          expect(transferRaceResp, contains('503'));
          expect(transferRaceResp, contains('receiver_disposed'));
          expect(delegate.requests, isEmpty);
          expect(delegate.prependIncomingRequestCount, 0);

          delegate.isRunning = false;
          await expectStopped503OnPost(LanReceiveRequestRouter.pairPath, const {
            'pairCode': '123456',
            'peerId': 'peer-entry',
            'deviceName': 'EntryPeer',
          });
          expect(delegate.savedTrustedPeerSecrets, isEmpty);
          expect(delegate.clearPairCodeCount, 0);

          await expectStopped503OnPost(
            LanReceiveRequestRouter.transferRequestPath,
            const {'fileName': 'entry_stop.cs2pkg', 'sizeBytes': 128},
          );
          expect(delegate.requests, isEmpty);
          expect(delegate.prependIncomingRequestCount, 0);
        }, _DirectHttpOverrides());
      }, (error, stack) {
        zoneErrors.add(error);
      });
      expect(zoneErrors, isEmpty);
    });

    testWidgets(
        'LanSyncScreen 在 stop() 与在途 /v1/transfer/request 或恢复前台竞态时不残留 pending 且不误弹收到传输请求弹窗',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await HttpOverrides.runWithHttpOverrides(() async {
        SharedPreferences.setMockInitialValues({});
        final tempDir =
            Directory.systemTemp.createTempSync('gh_lan_r31_07_screen_');
        _mockTempPathProvider(tempDir);
        late Isar isar;
        await tester.runAsync(() async {
          isar = await _openTestIsar(
            tempDir,
            'lan_r31_07_screen_${DateTime.now().microsecondsSinceEpoch}',
          );
        });
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (isar.isOpen) {
              await isar.close(deleteFromDisk: true);
            }
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        });

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              home: LanSyncScreen(interfaceLister: _emptyTestInterfaces),
            ),
          ),
        );
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 200));
          if (find.byType(LanSyncReceiveSection).evaluate().isNotEmpty &&
              find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
            final ss = tester.widget<LanSyncSendSection>(
              find.byType(LanSyncSendSection),
            );
            if (!ss.isLoadingLocal && !ss.isScanningDevices) break;
          }
        }
        expect(find.byType(LanSyncReceiveSection), findsOneWidget);
        ScaffoldMessenger.of(tester.element(find.byType(LanSyncScreen)))
            .clearSnackBars();
        await tester.pump();

        final controller = tester
            .widget<LanSyncReceiveSection>(find.byType(LanSyncReceiveSection))
            .receiveController;

        // 1) 在途 /v1/transfer/request 读取请求体间隙调用 stop()，不残留 pending 且不弹窗
        await tester.runAsync(() => controller.start(preferredPort: 0));
        await tester.pump();
        final port = controller.port!;
        await tester.runAsync(() async {
          const firstHalf = '{"fileName":"inflight_stop.cs2pkg"';
          const secondHalf = ',"sizeBytes":64}';
          final fullBytes = utf8.encode('$firstHalf$secondHalf');
          final sock = await Socket.connect(InternetAddress.loopbackIPv4, port);
          try {
            sock.write(
              'POST ${LanReceiveRequestRouter.transferRequestPath} HTTP/1.1\r\n'
              'Host: 127.0.0.1:$port\r\n'
              'Content-Type: application/json\r\n'
              'Content-Length: ${fullBytes.length}\r\n'
              'Connection: close\r\n\r\n',
            );
            sock.add(utf8.encode(firstHalf));
            await sock.flush();
            await Future<void>.delayed(const Duration(milliseconds: 25));
            await controller.stop();
            try {
              sock.add(utf8.encode(secondHalf));
              await sock.flush();
              await sock.drain<void>();
            } catch (_) {}
          } finally {
            sock.destroy();
          }
        });
        await tester.pumpAndSettle();
        expect(controller.isRunning, isFalse);
        expect(
          controller.incomingRequests.any(
            (req) => req.status == LanIncomingTransferRequestStatus.pending,
          ),
          isFalse,
        );
        expect(find.text('收到传输请求'), findsNothing);

        // 2) 非顶层路由遮挡期间收到请求后先 stop()，返回前台触发 _maybeShowPendingApprovalDialog 不应误弹
        await tester.runAsync(() => controller.start(preferredPort: 0));
        await tester.pump();
        final port2 = controller.port!;
        tester
            .widget<LanSyncSendSection>(find.byType(LanSyncSendSection))
            .onShowSendModeHelp();
        await tester.pumpAndSettle();
        await tester.runAsync(
          () => LanSyncTransferClient.requestTransfer(
            host: '127.0.0.1',
            port: port2,
            fileName: 'covered_then_stop.cs2pkg',
            sizeBytes: 64,
          ),
        );
        await tester.pump();
        expect(find.text('收到传输请求'), findsNothing);

        await tester.runAsync(() => controller.stop());
        await tester.pump();
        await tester.tap(find.text('我知道了'));
        await tester.pumpAndSettle();

        expect(controller.isRunning, isFalse);
        expect(find.text('收到传输请求'), findsNothing);
        expect(tester.takeException(), isNull);
      }, _DirectHttpOverrides());
    });
  });

  group('R36-S3 协议安全头、JSON容错与坏墓碑防御回归', () {
    test('R36-S3-01 重复请求头返回400/401且inbox异常不卡死uploading或污染lastError', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        SharedPreferences.setMockInitialValues({});
        final tempDir =
            await Directory.systemTemp.createTemp('gh_lan_r36_s3_01_');
        _mockTempPathProvider(tempDir);
        final dbDir = Directory(p.join(tempDir.path, 'db'))..createSync();
        final isar = await _openTestIsar(
          dbDir,
          'lan_r36_s3_01_${DateTime.now().microsecondsSinceEpoch}',
        );
        final delegate = _RaceDisposingRouterDelegate(isar);
        final router = LanReceiveRequestRouter(delegate);
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        delegate.boundPort = server.port;
        server.listen(router.handleRequest);
        addTearDown(() async {
          await server.close(force: true);
          await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        Future<({int statusCode, Map<String, dynamic> body})> sendRawHttp(
          String rawRequest,
        ) async {
          final sock =
              await Socket.connect(InternetAddress.loopbackIPv4, server.port);
          try {
            sock.write(rawRequest);
            await sock.flush();
            final rawResp = await utf8.decoder.bind(sock).join();
            final splitIdx = rawResp.indexOf('\r\n\r\n');
            final headerPart = rawResp.substring(0, splitIdx);
            final bodyPart = rawResp.substring(splitIdx + 4);
            final statusCode =
                int.parse(headerPart.split('\r\n').first.split(' ')[1]);
            final jsonStart = bodyPart.indexOf('{');
            final jsonEnd = bodyPart.lastIndexOf('}');
            final jsonBody = jsonDecode(
              bodyPart.substring(jsonStart, jsonEnd + 1),
            ) as Map<String, dynamic>;
            return (statusCode: statusCode, body: jsonBody);
          } finally {
            sock.destroy();
          }
        }

        // 1) 重复 x-transfer-request-id 返回 400 且不污染 reportedErrors
        final dupReqIdResp = await sendRawHttp(
          'POST ${LanReceiveRequestRouter.uploadPath} HTTP/1.1\r\n'
          'Host: 127.0.0.1:${server.port}\r\n'
          'x-transfer-request-id: req_1\r\n'
          'x-transfer-request-id: req_2\r\n'
          'Content-Length: 0\r\n'
          'Connection: close\r\n\r\n',
        );
        expect(dupReqIdResp.statusCode, HttpStatus.badRequest);
        expect(dupReqIdResp.body['error'], 'duplicate_header');
        expect(delegate.reportedErrors, isEmpty);

        // 准备已批准的传输请求与签名凭据
        const reqId = 'req_r36_s3_01_ok';
        delegate.savedTrustedPeerSecrets['peer-1'] = 'secret-1';
        delegate.requests[reqId] = LanIncomingTransferRequest(
          id: reqId,
          fileName: 'ok.cs2pkg',
          sizeBytes: 4,
          requestedAt: DateTime.now(),
          status: LanIncomingTransferRequestStatus.approved,
        );

        // 2) 重复签名头返回 401 duplicate_signature_headers，且不进入 uploading
        final dupSignResp = await sendRawHttp(
          'POST ${LanReceiveRequestRouter.uploadPath} HTTP/1.1\r\n'
          'Host: 127.0.0.1:${server.port}\r\n'
          'x-transfer-request-id: $reqId\r\n'
          'x-lan-peer-id: peer-1\r\n'
          'x-lan-ts: ${DateTime.now().millisecondsSinceEpoch}\r\n'
          'x-lan-nonce: nonce-1\r\n'
          'x-lan-body-sha256: abcd\r\n'
          'x-lan-sign: sig1\r\n'
          'x-lan-sign: sig2\r\n'
          'Content-Length: 4\r\n'
          'Connection: close\r\n\r\n'
          'test',
        );
        expect(dupSignResp.statusCode, HttpStatus.unauthorized);
        expect(dupSignResp.body['error'], 'duplicate_signature_headers');
        expect(
          delegate.requests[reqId]!.status,
          LanIncomingTransferRequestStatus.approved,
        );

        // 3) 重复 x-file-name 返回 400 duplicate_header，且不卡死在 uploading
        final dupFileNameResp = await sendRawHttp(
          'POST ${LanReceiveRequestRouter.uploadPath} HTTP/1.1\r\n'
          'Host: 127.0.0.1:${server.port}\r\n'
          'x-transfer-request-id: $reqId\r\n'
          'x-file-name: a.cs2pkg\r\n'
          'x-file-name: b.cs2pkg\r\n'
          'Content-Length: 4\r\n'
          'Connection: close\r\n\r\n'
          'test',
        );
        expect(dupFileNameResp.statusCode, HttpStatus.badRequest);
        expect(dupFileNameResp.body['error'], 'duplicate_header');
        expect(
          delegate.requests[reqId]!.status,
          LanIncomingTransferRequestStatus.approved,
        );
        expect(delegate.reportedErrors, isEmpty);

        // 4) LanReceiveSignatureVerifier 直接拦截重复签名头
        final verifier = LanReceiveSignatureVerifier();
        String? verifierError;
        final verifyServer =
            await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => verifyServer.close(force: true));
        verifyServer.listen((req) async {
          verifierError = verifier.verifyUploadSignatureWithBodyHash(
            method: req.method,
            path: req.uri.path,
            actualBodySha256Hex: LanSyncAuth.sha256Hex(utf8.encode('test')),
            headers: req.headers,
            trustedPeerSecrets: const {'peer-1': 'secret-1'},
          );
          req.response.statusCode = HttpStatus.ok;
          await req.response.close();
        });
        final verifySock = await Socket.connect(
          InternetAddress.loopbackIPv4,
          verifyServer.port,
        );
        verifySock.write(
          'POST /v1/transfer/package HTTP/1.1\r\n'
          'Host: 127.0.0.1:${verifyServer.port}\r\n'
          'x-lan-peer-id: peer-1\r\n'
          'x-lan-peer-id: peer-2\r\n'
          'x-lan-ts: ${DateTime.now().millisecondsSinceEpoch}\r\n'
          'x-lan-nonce: nonce-2\r\n'
          'x-lan-body-sha256: abcd\r\n'
          'x-lan-sign: sig\r\n'
          'Content-Length: 0\r\n'
          'Connection: close\r\n\r\n',
        );
        await verifySock.flush();
        await verifySock.drain<void>();
        verifySock.destroy();
        expect(verifierError, 'duplicate_signature_headers');

        // 5) _getInboxDir 抛异常时返回 500 inbox_unavailable，状态保持 approved 且不污染 reportedErrors，恢复后可正常上传
        const channel = MethodChannel('plugins.flutter.io/path_provider');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
          throw PlatformException(code: 'unavailable', message: 'no temp');
        });
        final failInboxResp = await sendRawHttp(
          'POST ${LanReceiveRequestRouter.uploadPath} HTTP/1.1\r\n'
          'Host: 127.0.0.1:${server.port}\r\n'
          'x-transfer-request-id: $reqId\r\n'
          'Content-Length: 4\r\n'
          'Connection: close\r\n\r\n'
          'test',
        );
        expect(failInboxResp.statusCode, HttpStatus.internalServerError);
        expect(failInboxResp.body['error'], 'inbox_unavailable');
        expect(
          delegate.requests[reqId]!.status,
          LanIncomingTransferRequestStatus.approved,
        );
        expect(delegate.reportedErrors, isEmpty);

        // 恢复 path_provider 后同一请求可完成上传
        _mockTempPathProvider(tempDir);
        final okUploadResp = await sendRawHttp(
          'POST ${LanReceiveRequestRouter.uploadPath} HTTP/1.1\r\n'
          'Host: 127.0.0.1:${server.port}\r\n'
          'x-transfer-request-id: $reqId\r\n'
          'Content-Length: 4\r\n'
          'Connection: close\r\n\r\n'
          'test',
        );
        expect(okUploadResp.statusCode, HttpStatus.ok);
        expect(okUploadResp.body['ok'], isTrue);
        expect(
          delegate.requests[reqId]!.status,
          LanIncomingTransferRequestStatus.uploadedWaitImport,
        );
      }, _DirectHttpOverrides());
    });

    test('R36-S3-02 路由 JSON 字段类型不匹配返回 400 bad_request 且不污染 lastError',
        () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        SharedPreferences.setMockInitialValues({});
        final tempDir =
            await Directory.systemTemp.createTemp('gh_lan_r36_s3_02_');
        _mockTempPathProvider(tempDir);
        final dbDir = Directory(p.join(tempDir.path, 'db'))..createSync();
        final isar = await _openTestIsar(
          dbDir,
          'lan_r36_s3_02_${DateTime.now().microsecondsSinceEpoch}',
        );
        final delegate = _RaceDisposingRouterDelegate(isar);
        final router = LanReceiveRequestRouter(delegate);
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        delegate.boundPort = server.port;
        server.listen(router.handleRequest);
        final client = HttpClient();
        addTearDown(() async {
          client.close(force: true);
          await server.close(force: true);
          await isar.close(deleteFromDisk: true);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        Future<({int statusCode, Map<String, dynamic> body})> postJson(
          String path,
          Map<String, dynamic> payload,
        ) async {
          final req = await client.post(
            InternetAddress.loopbackIPv4.address,
            server.port,
            path,
          );
          req.headers.contentType = ContentType.json;
          req.write(jsonEncode(payload));
          final resp = await req.close();
          final body =
              jsonDecode(await utf8.decodeStream(resp)) as Map<String, dynamic>;
          return (statusCode: resp.statusCode, body: body);
        }

        final badPair = await postJson(LanReceiveRequestRouter.pairPath, {
          'pairCode': 123456,
          'peerId': 'peer-1',
        });
        expect(badPair.statusCode, HttpStatus.badRequest);
        expect(badPair.body['error'], 'bad_request');

        final badTransferSize = await postJson(
          LanReceiveRequestRouter.transferRequestPath,
          {'fileName': 'a.cs2pkg', 'sizeBytes': '64'},
        );
        expect(badTransferSize.statusCode, HttpStatus.badRequest);
        expect(badTransferSize.body['error'], 'bad_request');

        final badTransferScope = await postJson(
          LanReceiveRequestRouter.transferRequestPath,
          {
            'fileName': 'a.cs2pkg',
            'sizeBytes': 64,
            'scopeMapKeys': ['mirage', 123],
          },
        );
        expect(badTransferScope.statusCode, HttpStatus.badRequest);
        expect(badTransferScope.body['error'], 'bad_request');

        final badTransferBaselineMap = await postJson(
          LanReceiveRequestRouter.transferRequestPath,
          {
            'fileName': 'a.cs2pkg',
            'sizeBytes': 64,
            'baseMapBaselineIds': {'mirage': 1},
          },
        );
        expect(badTransferBaselineMap.statusCode, HttpStatus.badRequest);
        expect(badTransferBaselineMap.body['error'], 'bad_request');

        final badManifestVersion = await postJson(
          LanReceiveRequestRouter.transferManifestPath,
          {'manifestSchemaVersion': '1'},
        );
        expect(badManifestVersion.statusCode, HttpStatus.badRequest);
        expect(badManifestVersion.body['error'], 'bad_request');

        final badManifestScope = await postJson(
          LanReceiveRequestRouter.transferManifestPath,
          {
            'manifestSchemaVersion': 1,
            'scopeMapKeys': 'mirage',
          },
        );
        expect(badManifestScope.statusCode, HttpStatus.badRequest);
        expect(badManifestScope.body['error'], 'bad_request');

        expect(delegate.reportedErrors, isEmpty);
      }, _DirectHttpOverrides());
    });

    test('R36-S3-03 客户端与设备发现兼容 num/降级辅助字段而不拖垮整包', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((req) async {
          req.response.headers.contentType = ContentType.json;
          if (req.uri.path == LanSyncDiscoveryService.healthPath) {
            req.response.write(jsonEncode({
              'ok': true,
              'service': 'grenade_helper_lan_sync_receiver',
              'port': server.port.toDouble(),
              'nodeId': 123,
              'deviceId': 'fallback-node-id',
              'displayName': false,
              'deviceName': 'FallbackDevice',
              'requireAuthForUpload': 'yes',
              'trustedPeerCount': 3.0,
            }));
          } else if (req.uri.path ==
              LanSyncTransferClient.transferRequestPath) {
            req.response.write(jsonEncode({
              'ok': true,
              'requestId': 'req-lenient-1',
              'status': 'pending',
              'message': 404,
              'syncMode': 'delta',
              'scopeType': 'maps',
              'scopeMapKeys': 'mirage',
              'syncEnvelopeId': 'env-1',
              'importSummary': 'not-a-map',
            }));
          } else if (req.uri.path ==
              LanSyncTransferClient.transferManifestPath) {
            req.response.write(jsonEncode({
              'ok': true,
              'manifestSchemaVersion': 1.0,
              'generatedAtMs': 1700000000000.0,
              'grenadesByMap': {
                'mirage': {
                  'g-ok': {
                    'digest': 'd-ok',
                    'updatedAtMs': 1700000000123.0,
                    'mapName': 999,
                    'meta': 'not-a-map',
                  },
                  'g-bad-digest': {
                    'digest': 456,
                    'updatedAtMs': 1700000000124,
                  },
                },
              },
              'entitiesByType': {
                'tag': {
                  't-ok': {
                    'digest': 'tag-d',
                    'updatedAtMs': 1700000000500.0,
                    'mapName': 'mirage',
                  },
                },
              },
            }));
          }
          await req.response.close();
        });

        final reqResp = await LanSyncTransferClient.requestTransfer(
          host: '127.0.0.1',
          port: server.port,
          fileName: 'sync.cs2pkg',
          sizeBytes: 32,
        );
        expect(reqResp.ok, isTrue);
        expect(reqResp.requestId, 'req-lenient-1');
        expect(reqResp.message, isNull);
        expect(reqResp.scopeMapKeys, isEmpty);
        expect(reqResp.importSummary, isNull);

        final manifestResp = await LanSyncTransferClient.fetchRemoteManifest(
          host: '127.0.0.1',
          port: server.port,
          scopeType: 'all',
        );
        expect(manifestResp.ok, isTrue);
        expect(manifestResp.manifestSchemaVersion, 1);
        expect(manifestResp.generatedAtMs, 1700000000000);
        expect(manifestResp.grenades.keys.toList(), ['g-ok']);
        expect(manifestResp.grenades['g-ok']!.updatedAtMs, 1700000000123);
        expect(manifestResp.grenades['g-ok']!.mapName, 'mirage');
        expect(manifestResp.grenades['g-ok']!.meta, isNull);
        expect(manifestResp.tags.keys.toList(), ['t-ok']);

        final discovery = LanSyncDiscoveryService();
        final devices = await discovery.scan(
          localIps: const ['127.0.0.2'],
          port: server.port,
          concurrency: 254,
        );
        expect(devices, hasLength(1));
        expect(devices.single.port, server.port);
        expect(devices.single.nodeId, 'fallback-node-id');
        expect(devices.single.displayName, 'FallbackDevice');
        expect(devices.single.requireAuthForUpload, isFalse);
        expect(devices.single.trustedPeerCount, 3);
      }, _DirectHttpOverrides());
    });

    test('R36-S3-04 upsert/removeEntityTombstones 解析前丢弃坏墓碑且不破坏 fromJson',
        () async {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final store = LanSyncLocalStore();

      // 保持 LanSyncEntityTombstoneEntry.fromJson 契约：损坏 deletedAt 返回 > 0
      final directParsed = LanSyncEntityTombstoneEntry.fromJson({
        'entityType': 'tag',
        'entityKey': 'k-direct',
        'mapName': 'mirage',
        'deletedAt': 'corrupt',
      });
      expect(directParsed.deletedAt, greaterThan(0));

      // 1) upsertEntityTombstones 不应将持久化中的坏墓碑续命写回
      SharedPreferences.setMockInitialValues({
        'lan_sync_entity_tombstones_v1': jsonEncode({
          'tag|corrupt_upsert': {
            'entityType': 'tag',
            'entityKey': 'corrupt_upsert',
            'mapName': 'mirage',
            'deletedAt': 'bad-ts',
          },
          'tag|valid_existing': {
            'entityType': 'tag',
            'entityKey': 'valid_existing',
            'mapName': 'mirage',
            'deletedAt': nowMs - 5000,
          },
        }),
      });
      await store.upsertEntityTombstones([
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.tag,
          entityKey: 'new_tag',
          mapName: 'mirage',
          deletedAt: nowMs,
        ),
      ]);
      final prefsAfterUpsert = await SharedPreferences.getInstance();
      final rawAfterUpsert = jsonDecode(
        prefsAfterUpsert.getString('lan_sync_entity_tombstones_v1')!,
      ) as Map<String, dynamic>;
      expect(rawAfterUpsert.containsKey('tag|corrupt_upsert'), isFalse);
      expect(
          rawAfterUpsert.keys.toSet(), {'tag|valid_existing', 'tag|new_tag'});

      // 2) removeEntityTombstones 遇到坏墓碑不应因续命大于 cutoff 而逃避清理
      SharedPreferences.setMockInitialValues({
        'lan_sync_entity_tombstones_v1': jsonEncode({
          'tag|corrupt_remove': {
            'entityType': 'tag',
            'entityKey': 'corrupt_remove',
            'mapName': 'mirage',
            'deletedAt': false,
          },
          'tag|future_keep': {
            'entityType': 'tag',
            'entityKey': 'future_keep',
            'mapName': 'mirage',
            'deletedAt': nowMs + 60000,
          },
        }),
      });
      await store.removeEntityTombstones(
        const [
          (
            entityType: LanSyncEntityTombstoneType.tag,
            entityKey: 'corrupt_remove',
            mapName: 'mirage',
          ),
          (
            entityType: LanSyncEntityTombstoneType.tag,
            entityKey: 'future_keep',
            mapName: 'mirage',
          ),
        ],
        maxDeletedAtMs: nowMs,
      );
      final prefsAfterRemove = await SharedPreferences.getInstance();
      final rawAfterRemove = jsonDecode(
        prefsAfterRemove.getString('lan_sync_entity_tombstones_v1')!,
      ) as Map<String, dynamic>;
      expect(rawAfterRemove.containsKey('tag|corrupt_remove'), isFalse);
      expect(rawAfterRemove.keys.toSet(), {'tag|future_keep'});
    });
  });

  group('R38-S3-01 增量地图元数据容错回归', () {
    test(
        'R38-S3-01 shouldSendIncrementalMapForTest 遇到远端异常类型与非有限数值不抛 TypeError 并保守返回 true',
        () {
      const localItem = LanSyncManifestItem(
        key: 'CustomArena',
        mapName: 'CustomArena',
        digest: 'local-map-digest',
        updatedAtMs: 1000,
        rawData: {'name': 'CustomArena'},
        meta: {
          'mapName': 'CustomArena',
          'backgroundDigest': '',
          'iconDigest': '',
          'layers': [
            {'name': 'Upper', 'sortOrder': 0, 'assetDigest': ''},
          ],
        },
      );

      LanSyncRemoteManifestItem buildRemote(Map<String, dynamic> meta) =>
          LanSyncRemoteManifestItem(
            digest: 'remote-map-digest',
            updatedAtMs: 2000,
            mapName: 'CustomArena',
            meta: meta,
          );

      // 合法子集与有限浮点数 sortOrder 应正常跳过发送
      expect(
        LanSyncScreen.shouldSendIncrementalMapForTest(
          localItem,
          buildRemote({
            'backgroundDigest': '',
            'iconDigest': '',
            'layers': [
              {'name': 'upper', 'sortOrder': 0.0, 'assetDigest': ''},
              {'name': 'Lower', 'sortOrder': 1, 'assetDigest': ''},
            ],
          }),
        ),
        isFalse,
      );

      final malformedCases = <Map<String, dynamic>>[
        {
          'backgroundDigest': 123,
          'iconDigest': '',
          'layers': [
            {'name': 'Upper', 'sortOrder': 0, 'assetDigest': ''},
          ],
        },
        {
          'backgroundDigest': '',
          'iconDigest': true,
          'layers': [
            {'name': 'Upper', 'sortOrder': 0, 'assetDigest': ''},
          ],
        },
        {
          'backgroundDigest': '',
          'iconDigest': '',
          'layers': 'invalid-list',
        },
        {
          'backgroundDigest': '',
          'iconDigest': '',
        },
        {
          'backgroundDigest': '',
          'iconDigest': '',
          'layers': [123],
        },
        {
          'backgroundDigest': '',
          'iconDigest': '',
          'layers': [
            {1: 'Upper'},
          ],
        },
        {
          'backgroundDigest': '',
          'iconDigest': '',
          'layers': [
            {'name': 99, 'sortOrder': 0, 'assetDigest': ''},
          ],
        },
        {
          'backgroundDigest': '',
          'iconDigest': '',
          'layers': [
            {'name': 'Upper', 'sortOrder': '0', 'assetDigest': ''},
          ],
        },
        {
          'backgroundDigest': '',
          'iconDigest': '',
          'layers': [
            {'name': 'Upper', 'sortOrder': double.nan, 'assetDigest': ''},
          ],
        },
        {
          'backgroundDigest': '',
          'iconDigest': '',
          'layers': [
            {'name': 'Upper', 'sortOrder': double.infinity, 'assetDigest': ''},
          ],
        },
        {
          'backgroundDigest': '',
          'iconDigest': '',
          'layers': [
            {'name': 'Upper', 'sortOrder': 0, 'assetDigest': false},
          ],
        },
      ];

      for (final meta in malformedCases) {
        expect(
          LanSyncScreen.shouldSendIncrementalMapForTest(
            localItem,
            buildRemote(meta),
          ),
          isTrue,
        );
      }
    });

    testWidgets(
        'R38-S3-01 LanSyncScreen 增量同步遇到远端地图 meta 畸形字段不抛 TypeError 且安全触发上传',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory dbDir;
      late Directory tmpDir;
      late Isar isar;
      await tester.runAsync(() async {
        dbDir = await Directory.systemTemp.createTemp('gh_lan_r38_s3_db_');
        tmpDir = await Directory.systemTemp.createTemp('gh_lan_r38_s3_tmp_');
        _mockTempPathProvider(tmpDir);
        isar = await _openTestIsar(
          dbDir,
          'r38_s3_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'CustomArena', backgroundPath: '');
        final floor1 = MapLayer(name: 'Upper', assetPath: '', sortOrder: 0);
        await isar.writeTxn(() async {
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(floor1);
          floor1.map.value = map;
          await floor1.map.save();
          map.layers.add(floor1);
          await map.layers.save();
        });
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          await isar.close(deleteFromDisk: true);
          if (await dbDir.exists()) {
            await dbDir.delete(recursive: true);
          }
          if (await tmpDir.exists()) {
            await tmpDir.delete(recursive: true);
          }
        });
      });

      await HttpOverrides.runWithHttpOverrides(() async {
        Map<String, dynamic> remoteMeta = {
          'mapName': 'CustomArena',
          'backgroundDigest': 123,
          'iconDigest': true,
          'layers': 'not-a-list',
        };
        var requestCount = 0;
        var uploadCount = 0;
        Completer<void>? uploadCompleter;

        final server = (await tester.runAsync(() async {
          final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          s.listen((req) async {
            if (req.uri.path == '/v1/transfer/manifest') {
              await req.drain<void>();
              req.response.statusCode = HttpStatus.ok;
              req.response.headers.contentType = ContentType.json;
              req.response.write(
                jsonEncode({
                  'ok': true,
                  'manifestSchemaVersion': 1,
                  'generatedAtMs': DateTime.now().millisecondsSinceEpoch,
                  'grenadesByMap': const {},
                  'entitiesByType': {
                    'tag': const {},
                    'area': const {},
                    'favoriteFolder': const {},
                    'impactGroup': const {},
                    'map': {
                      'CustomArena': {
                        'digest': 'remote-malformed-digest',
                        'updatedAtMs':
                            DateTime.now().millisecondsSinceEpoch + 60000,
                        'mapName': 'CustomArena',
                        'meta': remoteMeta,
                      },
                    },
                  },
                }),
              );
              await req.response.close();
              return;
            }
            if (req.uri.path == '/v1/transfer/request') {
              requestCount++;
              await req.drain<void>();
              req.response.statusCode = HttpStatus.ok;
              req.response.headers.contentType = ContentType.json;
              req.response.write(
                jsonEncode({
                  'ok': true,
                  'requestId': 'req-r38-s3-$requestCount',
                  'status': 'pending',
                }),
              );
              await req.response.close();
              return;
            }
            if (req.uri.path == '/v1/transfer/request_status') {
              req.response.statusCode = HttpStatus.ok;
              req.response.headers.contentType = ContentType.json;
              req.response.write(
                jsonEncode({
                  'ok': true,
                  'requestId': 'req-r38-s3-$requestCount',
                  'status': uploadCompleter?.isCompleted == true
                      ? 'imported'
                      : 'approved',
                }),
              );
              await req.response.close();
              return;
            }
            if (req.uri.path == '/v1/transfer/package') {
              await req.drain<void>();
              uploadCount++;
              req.response.statusCode = HttpStatus.ok;
              req.response.headers.contentType = ContentType.json;
              req.response.write(
                jsonEncode({
                  'ok': true,
                  'syncEnvelopeId': 'env-r38-s3-$uploadCount',
                }),
              );
              await req.response.close();
              if (uploadCompleter != null && !uploadCompleter.isCompleted) {
                uploadCompleter.complete();
              }
              return;
            }
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
          });
          return s;
        }))!;
        addTearDown(() async {
          await tester.runAsync(() => server.close(force: true));
        });

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              home: LanSyncScreen(interfaceLister: _emptyTestInterfaces),
            ),
          ),
        );
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 100));
          if (find.text('增量').evaluate().isNotEmpty) break;
        }
        await tester.tap(find.text('增量'));
        await tester.pump();

        Future<void> waitSendIdle() async {
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 30)),
            );
            await tester.pump(const Duration(milliseconds: 100));
            final current = tester.widget<LanSyncSendSection>(
              find.byType(LanSyncSendSection),
            );
            if (!current.isSendingAll) break;
          }
        }

        // 1) 顶层摘要与 layers 列表类型异常时保守触发上传
        uploadCompleter = Completer<void>();
        tester
            .widget<LanSyncSendSection>(find.byType(LanSyncSendSection))
            .onSendToHostPort('127.0.0.1', server.port);
        for (var i = 0; i < 80 && !uploadCompleter.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await tester.pump(const Duration(milliseconds: 150));
        }
        expect(uploadCompleter.isCompleted, isTrue);
        expect(uploadCount, 1);
        await waitSendIdle();

        // 2) layers 条目内部字段类型异常时同样安全触发上传
        remoteMeta = {
          'mapName': 'CustomArena',
          'backgroundDigest': '',
          'iconDigest': '',
          'layers': [
            {'name': 'Upper', 'sortOrder': 'bad-order', 'assetDigest': 999},
          ],
        };
        uploadCompleter = Completer<void>();
        tester
            .widget<LanSyncSendSection>(find.byType(LanSyncSendSection))
            .onSendToHostPort('127.0.0.1', server.port);
        for (var i = 0; i < 80 && !uploadCompleter.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await tester.pump(const Duration(milliseconds: 150));
        }
        expect(uploadCompleter.isCompleted, isTrue);
        expect(uploadCount, 2);
        await waitSendIdle();

        // 3) 恢复合规子集后正常跳过重复上传
        remoteMeta = {
          'mapName': 'CustomArena',
          'backgroundDigest': '',
          'iconDigest': '',
          'layers': [
            {'name': 'upper', 'sortOrder': 0, 'assetDigest': ''},
            {'name': 'Lower', 'sortOrder': 1, 'assetDigest': ''},
          ],
        };
        tester
            .widget<LanSyncSendSection>(find.byType(LanSyncSendSection))
            .onSendToHostPort('127.0.0.1', server.port);
        await waitSendIdle();
        expect(requestCount, 2);
        expect(uploadCount, 2);
        expect(find.text('当前范围没有可同步的增量变更'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
        expect(tester.takeException(), isNull);
      }, _DirectHttpOverrides());
    });
  });

  group('R42-S3 接收任务列表有界容量回归', () {
    test('R42-S3-01 连续高频失败上传仅保留有界旧终态任务且不丢失活跃与待导入任务', () async {
      final dbDir = await Directory.systemTemp.createTemp('gh_lan_r42_s3_db_');
      final tmpDir =
          await Directory.systemTemp.createTemp('gh_lan_r42_s3_tmp_');
      _mockTempPathProvider(tmpDir);
      final isar = await _openTestIsar(dbDir, 'lan_r42_s3');
      addTearDown(() async {
        await isar.close(deleteFromDisk: true);
        if (await dbDir.exists()) await dbDir.delete(recursive: true);
        if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
      });

      await HttpOverrides.runWithHttpOverrides(() async {
        final controller = LanSyncReceiveController(
          isar: isar,
          stableNodeId: 'r42-s3-receiver',
          interfaceLister: _emptyTestInterfaces,
        );
        addTearDown(controller.dispose);
        await controller.start(preferredPort: 0);
        final port = controller.port!;

        final client = HttpClient();
        addTearDown(() => client.close(force: true));

        Future<LanReceivedPackageTask> uploadSuccessTask(String name) async {
          final req = await LanSyncTransferClient.requestTransfer(
            host: '127.0.0.1',
            port: port,
            fileName: name,
            sizeBytes: 4,
          );
          await controller.approveIncomingRequest(req.requestId);
          final up = await client.post(
            InternetAddress.loopbackIPv4.address,
            port,
            controller.uploadPath,
          );
          up.contentLength = 4;
          up.headers.set('x-transfer-request-id', req.requestId);
          up.add(const [1, 2, 3, 4]);
          final resp = await up.close();
          await resp.drain<void>();
          return controller.tasks.first;
        }

        Future<LanReceivedPackageTask> uploadFailedTask(String name) async {
          final req = await LanSyncTransferClient.requestTransfer(
            host: '127.0.0.1',
            port: port,
            fileName: name,
            sizeBytes: 10,
          );
          await controller.approveIncomingRequest(req.requestId);
          final up = await client.post(
            InternetAddress.loopbackIPv4.address,
            port,
            controller.uploadPath,
          );
          up.contentLength = 4;
          up.headers.set('x-transfer-request-id', req.requestId);
          up.add(const [1, 2, 3, 4]);
          final resp = await up.close();
          await resp.drain<void>();
          expect(resp.statusCode, HttpStatus.badRequest);
          return controller.tasks.first;
        }

        // 先构造位于队尾的终态已导入任务与 3 个活跃/待导入非终态任务
        final oldImportedTask = await uploadSuccessTask('old_imported.cs2pkg');
        await controller.markTaskStatus(
          oldImportedTask.id,
          LanReceiveTaskStatus.imported,
        );
        final pendingTask = await uploadSuccessTask('keep_pending.cs2pkg');
        final importingTask = await uploadSuccessTask('keep_importing.cs2pkg');
        await controller.markTaskStatus(
          importingTask.id,
          LanReceiveTaskStatus.importing,
        );
        final receivingTask = await uploadSuccessTask('keep_receiving.cs2pkg');
        await controller.markTaskStatus(
          receivingTask.id,
          LanReceiveTaskStatus.receiving,
        );

        final failedIds = <String>[];
        for (var i = 0; i < 110; i++) {
          final task = await uploadFailedTask('fail_$i.cs2pkg');
          expect(task.status, LanReceiveTaskStatus.failed);
          failedIds.add(task.id);
        }

        // 容量上限 100：保留 3 个非终态任务与最新的 97 条失败任务
        expect(controller.tasks.length, 100);
        expect(
          controller.tasks.any((e) => e.id == oldImportedTask.id),
          isFalse,
        );
        expect(controller.tasks.any((e) => e.id == pendingTask.id), isTrue);
        expect(controller.tasks.any((e) => e.id == importingTask.id), isTrue);
        expect(controller.tasks.any((e) => e.id == receivingTask.id), isTrue);

        final retainedFailedIds = controller.tasks
            .where((e) => e.status == LanReceiveTaskStatus.failed)
            .map((e) => e.id)
            .toSet();
        expect(retainedFailedIds.length, 97);
        for (var i = 0; i < 13; i++) {
          expect(retainedFailedIds.contains(failedIds[i]), isFalse);
        }
        for (var i = 13; i < 110; i++) {
          expect(retainedFailedIds.contains(failedIds[i]), isTrue);
        }

        // 全部转为非终态后继续新增非终态任务，验证绝不裁掉任何活跃或待导入记录
        for (final task in controller.tasks) {
          if (task.status == LanReceiveTaskStatus.failed) {
            await controller.markTaskStatus(
              task.id,
              LanReceiveTaskStatus.pending,
            );
          }
        }
        final extraPendingTask =
            await uploadSuccessTask('extra_pending_101.cs2pkg');
        expect(controller.tasks.length, 101);
        expect(controller.tasks.any((e) => e.id == pendingTask.id), isTrue);
        expect(controller.tasks.any((e) => e.id == importingTask.id), isTrue);
        expect(controller.tasks.any((e) => e.id == receivingTask.id), isTrue);
        expect(
          controller.tasks.any((e) => e.id == extraPendingTask.id),
          isTrue,
        );
      }, _DirectHttpOverrides());
    });
  });

  group('R45 favoriteFolder 墓碑 payload 畸形字段容错回归', () {
    testWidgets(
        'R45-01 _prepareIncrementalSyncPayload 遇到 favoriteFolder 墓碑非字符串 payload 字段不抛 TypeError 并正常完成构建',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final dbDirA = Directory.systemTemp.createTempSync('gh_lan_r45_a_');
      final dbDirB = Directory.systemTemp.createTempSync('gh_lan_r45_b_');
      final tmpDir = Directory.systemTemp.createTempSync('gh_lan_r45_tmp_');
      _mockTempPathProvider(tmpDir);
      late Isar isarA;
      late Isar isarB;
      try {
        await tester.runAsync(() async {
          final ts = DateTime.now().microsecondsSinceEpoch;
          isarA = await _openTestIsar(dbDirA, 'r45_a_$ts');
          isarB = await _openTestIsar(dbDirB, 'r45_b_$ts');
        });

        final now = DateTime.now();
        final t0 =
            now.subtract(const Duration(minutes: 10)).millisecondsSinceEpoch;
        final t1 =
            now.subtract(const Duration(minutes: 5)).millisecondsSinceEpoch;
        final t2 =
            now.subtract(const Duration(minutes: 2)).millisecondsSinceEpoch;
        final defNameKey =
            normalizeFolderNameKey(FavoriteFolderService.defaultFolderName);
        late Map<String, dynamic> remoteManifestJson;

        await tester.runAsync(() async {
          final mapA = GameMap(name: 'MapMalformed', backgroundPath: '');
          final layerA = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isarA.writeTxn(() async {
            await isarA.gameMaps.put(mapA);
            await isarA.mapLayers.put(layerA);
            layerA.map.value = mapA;
            await layerA.map.save();
            mapA.layers.add(layerA);
            await mapA.layers.save();
          });

          final mapB = GameMap(name: 'MapMalformed', backgroundPath: '');
          final layerB = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isarB.writeTxn(() async {
            await isarB.gameMaps.put(mapB);
            await isarB.mapLayers.put(layerB);
            layerB.map.value = mapB;
            await layerB.map.save();
            mapB.layers.add(layerB);
            await mapB.layers.save();
            await isarB.favoriteFolders.putAll([
              FavoriteFolder(
                mapId: mapB.id,
                name: 'folder_bad',
                nameKey: 'folder_bad',
                sortOrder: 1,
                created: DateTime.fromMillisecondsSinceEpoch(t0),
                updated: DateTime.fromMillisecondsSinceEpoch(t0),
              ),
              FavoriteFolder(
                mapId: mapB.id,
                name: 'folder_chain_a',
                nameKey: 'folder_chain_a',
                sortOrder: 2,
                created: DateTime.fromMillisecondsSinceEpoch(t0),
                updated: DateTime.fromMillisecondsSinceEpoch(t0),
              ),
              FavoriteFolder(
                mapId: mapB.id,
                name: 'folder_chain_c',
                nameKey: 'folder_chain_c',
                sortOrder: 3,
                created: DateTime.fromMillisecondsSinceEpoch(t0),
                updated: DateTime.fromMillisecondsSinceEpoch(t0),
              ),
              FavoriteFolder(
                mapId: mapB.id,
                name: 'folder_move_def',
                nameKey: 'folder_move_def',
                sortOrder: 4,
                created: DateTime.fromMillisecondsSinceEpoch(t0),
                updated: DateTime.fromMillisecondsSinceEpoch(t0),
              ),
            ]);
          });

          remoteManifestJson = (await DataService(isarB).buildLanSyncManifest(
            mapKeys: {normalizeMapNameKey('MapMalformed')},
          ))
              .toManifestJson();

          // 构造包含 int/bool/List/Map 非字符串字段的 favoriteFolder 墓碑，覆盖起点、链校验、追链与排序分支
          await LanSyncLocalStore().upsertEntityTombstones([
            LanSyncEntityTombstoneEntry(
              entityType: LanSyncEntityTombstoneType.favoriteFolder,
              entityKey: buildFavoriteFolderTombstoneKey(
                mapName: 'MapMalformed',
                nameKey: 'folder_bad',
              ),
              mapName: 'MapMalformed',
              deletedAt: t1,
              payload: const {
                'nameKey': 123,
                'renamedToNameKey': ['bad'],
                'deleteStrategy': {'bad': true},
              },
            ),
            LanSyncEntityTombstoneEntry(
              entityType: LanSyncEntityTombstoneType.favoriteFolder,
              entityKey: buildFavoriteFolderTombstoneKey(
                mapName: 'MapMalformed',
                nameKey: 'folder_chain_a',
              ),
              mapName: 'MapMalformed',
              deletedAt: t1,
              payload: {
                'nameKey': 'folder_chain_a',
                'renamedToNameKey': 'folder_chain_b',
                'deleteStrategy':
                    FavoriteFolderDeleteStrategy.moveToDefault.name,
              },
            ),
            LanSyncEntityTombstoneEntry(
              entityType: LanSyncEntityTombstoneType.favoriteFolder,
              entityKey: buildFavoriteFolderTombstoneKey(
                mapName: 'MapMalformed',
                nameKey: 'folder_chain_b',
              ),
              mapName: 'MapMalformed',
              deletedAt: t2,
              payload: const {
                'nameKey': true,
                'renamedToNameKey': 456,
                'deleteStrategy': ['bad'],
              },
            ),
            LanSyncEntityTombstoneEntry(
              entityType: LanSyncEntityTombstoneType.favoriteFolder,
              entityKey: buildFavoriteFolderTombstoneKey(
                mapName: 'MapMalformed',
                nameKey: 'folder_chain_c',
              ),
              mapName: 'MapMalformed',
              deletedAt: t1,
              payload: {
                'nameKey': 'folder_chain_c',
                'renamedToNameKey': 'folder_chain_d',
                'deleteStrategy':
                    FavoriteFolderDeleteStrategy.moveToDefault.name,
              },
            ),
            LanSyncEntityTombstoneEntry(
              entityType: LanSyncEntityTombstoneType.favoriteFolder,
              entityKey: buildFavoriteFolderTombstoneKey(
                mapName: 'MapMalformed',
                nameKey: 'folder_chain_d',
              ),
              mapName: 'MapMalformed',
              deletedAt: t2,
              payload: const {
                'nameKey': 'folder_chain_d',
                'renamedToNameKey': 999,
                'deleteStrategy': false,
              },
            ),
            LanSyncEntityTombstoneEntry(
              entityType: LanSyncEntityTombstoneType.favoriteFolder,
              entityKey: buildFavoriteFolderTombstoneKey(
                mapName: 'MapMalformed',
                nameKey: 'folder_move_def',
              ),
              mapName: 'MapMalformed',
              deletedAt: t1,
              payload: {
                'nameKey': 'folder_move_def',
                'deleteStrategy':
                    FavoriteFolderDeleteStrategy.moveToDefault.name,
              },
            ),
            LanSyncEntityTombstoneEntry(
              entityType: LanSyncEntityTombstoneType.favoriteFolder,
              entityKey: buildFavoriteFolderTombstoneKey(
                mapName: 'MapMalformed',
                nameKey: defNameKey,
              ),
              mapName: 'MapMalformed',
              deletedAt: t2,
              payload: const {
                'nameKey': {'bad': 1},
                'renamedToNameKey': false,
                'deleteStrategy': 0,
              },
            ),
          ]);
        });

        await HttpOverrides.runWithHttpOverrides(() async {
          List<int>? uploadedBytes;
          final uploadedDone = Completer<void>();
          final server = await tester.runAsync(
            () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
          );
          try {
            server!.listen((req) async {
              if (req.uri.path == '/v1/transfer/manifest') {
                await req.drain<void>();
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response
                    .write(jsonEncode({'ok': true, ...remoteManifestJson}));
                await req.response.close();
                return;
              }
              if (req.uri.path == '/v1/transfer/request') {
                await req.drain<void>();
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response.write(jsonEncode({
                  'ok': true,
                  'requestId': 'req-r45-1',
                  'status': 'pending',
                }));
                await req.response.close();
                return;
              }
              if (req.uri.path == '/v1/transfer/request_status') {
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response.write(jsonEncode({
                  'ok': true,
                  'requestId': 'req-r45-1',
                  'status': uploadedDone.isCompleted ? 'imported' : 'approved',
                }));
                await req.response.close();
                return;
              }
              if (req.uri.path == '/v1/transfer/package') {
                final bytes = <int>[];
                await for (final chunk in req) {
                  bytes.addAll(chunk);
                }
                uploadedBytes = bytes;
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response.write(
                    jsonEncode({'ok': true, 'syncEnvelopeId': 'env-r45'}));
                await req.response.close();
                if (!uploadedDone.isCompleted) uploadedDone.complete();
                return;
              }
              req.response.statusCode = HttpStatus.notFound;
              await req.response.close();
            });

            await tester.pumpWidget(
              ProviderScope(
                overrides: [isarProvider.overrideWithValue(isarA)],
                child: MaterialApp(
                  home: LanSyncScreen(interfaceLister: _emptyTestInterfaces),
                ),
              ),
            );
            for (var i = 0; i < 60; i++) {
              await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 50)),
              );
              await tester.pump(const Duration(milliseconds: 100));
              if (find.text('增量').evaluate().isNotEmpty &&
                  find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
                final ss = tester.widget<LanSyncSendSection>(
                  find.byType(LanSyncSendSection),
                );
                if (!ss.isLoadingLocal && !ss.isScanningDevices) break;
              }
            }
            await tester.ensureVisible(find.text('增量'));
            await tester.tap(find.text('增量'));
            await tester.pump();

            tester
                .widget<LanSyncSendSection>(find.byType(LanSyncSendSection))
                .onSendToHostPort('127.0.0.1', server.port);
            await tester.pump();
            for (var i = 0; i < 160 && !uploadedDone.isCompleted; i++) {
              await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 50)),
              );
              await tester.pump(const Duration(milliseconds: 200));
            }
            expect(uploadedDone.isCompleted, isTrue);

            final pkgFile =
                File(p.join(tmpDir.path, 'uploaded_r45_malformed.cs2pkg'))
                  ..writeAsBytesSync(uploadedBytes!);
            await tester.runAsync(() async {
              final preview = await DataService(isarB).previewPackage(
                pkgFile.path,
                mode: ImportPackageMode.lanSync,
              );
              expect(preview, isNotNull);
              final tombKeys =
                  preview!.entityTombstones.map((e) => e.entityKey).toList();
              final badKey = buildFavoriteFolderTombstoneKey(
                mapName: 'MapMalformed',
                nameKey: 'folder_bad',
              );
              final chainCKey = buildFavoriteFolderTombstoneKey(
                mapName: 'MapMalformed',
                nameKey: 'folder_chain_c',
              );
              final chainDKey = buildFavoriteFolderTombstoneKey(
                mapName: 'MapMalformed',
                nameKey: 'folder_chain_d',
              );
              final moveDefKey = buildFavoriteFolderTombstoneKey(
                mapName: 'MapMalformed',
                nameKey: 'folder_move_def',
              );
              expect(
                tombKeys,
                containsAll([badKey, chainCKey, chainDKey, moveDefKey]),
              );
              expect(
                tombKeys,
                isNot(
                  contains(
                    buildFavoriteFolderTombstoneKey(
                      mapName: 'MapMalformed',
                      nameKey: 'folder_chain_a',
                    ),
                  ),
                ),
              );
              expect(
                tombKeys,
                isNot(
                  contains(
                    buildFavoriteFolderTombstoneKey(
                      mapName: 'MapMalformed',
                      nameKey: defNameKey,
                    ),
                  ),
                ),
              );
              expect(tombKeys.indexOf(chainCKey),
                  lessThan(tombKeys.indexOf(badKey)));
              expect(tombKeys.indexOf(badKey),
                  lessThan(tombKeys.indexOf(chainDKey)));
            });

            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump(const Duration(seconds: 2));
            expect(tester.takeException(), isNull);
          } finally {
            await tester.runAsync(() async {
              await server?.close(force: true);
            });
          }
        }, _DirectHttpOverrides());
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          if (isarA.isOpen) await isarA.close(deleteFromDisk: true);
          if (isarB.isOpen) await isarB.close(deleteFromDisk: true);
          if (await dbDirA.exists()) await dbDirA.delete(recursive: true);
          if (await dbDirB.exists()) await dbDirB.delete(recursive: true);
          if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
        });
      }
    });
  });

  group('R50-G5 LAN 裁剪、接收状态机、大包验签时间窗与静默取消保包回归', () {
    test('Bug #15: buildLanSyncBundle/buildLanSyncPackageToTemp 按道具范围裁剪无关标签与区域',
        () async {
      final rootDir = await Directory.systemTemp.createTemp('gh_r50_g5_bug15_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final tmpDir = Directory(p.join(rootDir.path, 'tmp'))..createSync();
      _mockTempPathProvider(tmpDir);
      final isar = await _openTestIsar(dbDir, 'r50_g5_bug15');
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await rootDir.exists()) await rootDir.delete(recursive: true);
      });

      final now = DateTime(2026, 12, 1, 10);
      late GameMap map;
      late Tag usedAreaTag;
      late Tag unusedAreaTag;
      late Tag unusedCustomTag;
      late Grenade pickedGrenade;
      await isar.writeTxn(() async {
        map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        layer.map.value = map;
        await layer.map.save();
        map.layers.add(layer);
        await map.layers.save();

        usedAreaTag = Tag(
          tagUuid: 'used-area-u1',
          name: 'A包点',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.area,
          mapId: map.id,
          updated: now,
        );
        unusedAreaTag = Tag(
          tagUuid: 'unused-area-u2',
          name: 'B包点',
          colorValue: 0xFF2196F3,
          dimension: TagDimension.area,
          mapId: map.id,
          updated: now,
        );
        unusedCustomTag = Tag(
          tagUuid: 'unused-custom-u3',
          name: '无关自定义',
          colorValue: 0xFF9E9E9E,
          dimension: TagDimension.custom,
          mapId: map.id,
          updated: now,
        );
        await isar.tags.putAll([usedAreaTag, unusedAreaTag, unusedCustomTag]);
        await isar.mapAreas.putAll([
          MapArea(
            name: 'A包点',
            colorValue: 0xFF4CAF50,
            strokes: '[{"points":[{"x":0.2,"y":0.2}]}]',
            mapId: map.id,
            layerId: layer.id,
            tagId: usedAreaTag.id,
            createdAt: now,
            updated: now,
          ),
          MapArea(
            name: 'B包点',
            colorValue: 0xFF2196F3,
            strokes: '[{"points":[{"x":0.8,"y":0.8}]}]',
            mapId: map.id,
            layerId: layer.id,
            tagId: unusedAreaTag.id,
            createdAt: now,
            updated: now,
          ),
        ]);

        pickedGrenade = Grenade(
          title: '被选道具',
          type: GrenadeType.smoke,
          team: TeamType.t,
          xRatio: 0.3,
          yRatio: 0.4,
          uniqueId: 'r50-bug15-picked',
          created: now,
          updated: now,
        );
        await isar.grenades.put(pickedGrenade);
        pickedGrenade.layer.value = layer;
        await pickedGrenade.layer.save();
        layer.grenades.add(pickedGrenade);
        await layer.grenades.save();
        await isar.grenadeTags.put(
          GrenadeTag(grenadeId: pickedGrenade.id, tagId: usedAreaTag.id),
        );
      });

      final builder = LanSyncPackageBuilder(isar, PackageExportEngine(isar));
      final unrestricted = await builder.buildLanSyncBundle([pickedGrenade]);
      expect(unrestricted.tags, hasLength(3));
      expect(unrestricted.areas, hasLength(2));

      final restricted = await builder.buildLanSyncBundle(
        [pickedGrenade],
        restrictMetadataToGrenades: true,
      );
      expect(
          restricted.tags.map((e) => e['tagUuid']).toList(), ['used-area-u1']);
      expect(
        restricted.areas.map((e) => e['tagUuid']).toList(),
        ['used-area-u1'],
      );

      final singlePkgPath = await builder.buildLanSyncPackageToTemp(
        scopeType: 0,
        singleGrenade: pickedGrenade,
      );
      final grenadesPkgPath = await builder.buildLanSyncPackageToTemp(
        scopeType: 2,
        explicitGrenades: [pickedGrenade],
      );
      final mapPkgPath = await builder.buildLanSyncPackageToTemp(
        scopeType: 1,
        singleMap: map,
      );
      final dataService = DataService(isar);
      final singlePreview = await dataService.previewPackage(
        singlePkgPath,
        mode: ImportPackageMode.lanSync,
      );
      final grenadesPreview = await dataService.previewPackage(
        grenadesPkgPath,
        mode: ImportPackageMode.lanSync,
      );
      final mapPreview = await dataService.previewPackage(
        mapPkgPath,
        mode: ImportPackageMode.lanSync,
      );
      expect(
        singlePreview!.tags.map((e) => e.tagUuid).toList(),
        ['used-area-u1'],
      );
      expect(
        singlePreview.areas.map((e) => e.tagUuid).toList(),
        ['used-area-u1'],
      );
      expect(
        grenadesPreview!.tags.map((e) => e.tagUuid).toList(),
        ['used-area-u1'],
      );
      expect(
        grenadesPreview.areas.map((e) => e.tagUuid).toList(),
        ['used-area-u1'],
      );
      expect(mapPreview!.tags, hasLength(3));
      expect(mapPreview.areas, hasLength(2));
    });

    test('Bug #16: 接收状态机守卫、manifest 503、大包验签时间窗与墓碑单调递增', () async {
      final rootDir =
          await Directory.systemTemp.createTemp('gh_r50_g5_bug16_api_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final isar = await _openTestIsar(dbDir, 'r50_g5_bug16_api');
      SharedPreferences.setMockInitialValues({});
      addTearDown(() async {
        if (isar.isOpen) await isar.close(deleteFromDisk: true);
        if (await rootDir.exists()) await rootDir.delete(recursive: true);
      });

      await HttpOverrides.runWithHttpOverrides(() async {
        final controller = LanSyncReceiveController(
          isar: isar,
          stableNodeId: 'bug16-ctrl',
        );
        addTearDown(controller.dispose);
        await controller.start(preferredPort: 0);
        final port = controller.port!;

        final reqExpired = await LanSyncTransferClient.requestTransfer(
          host: '127.0.0.1',
          port: port,
          fileName: 'exp.cs2pkg',
          sizeBytes: 16,
        );
        final reqFailed = await LanSyncTransferClient.requestTransfer(
          host: '127.0.0.1',
          port: port,
          fileName: 'fail.cs2pkg',
          sizeBytes: 16,
        );
        final reqCancelled = await LanSyncTransferClient.requestTransfer(
          host: '127.0.0.1',
          port: port,
          fileName: 'cancel.cs2pkg',
          sizeBytes: 16,
        );
        final reqPending = await LanSyncTransferClient.requestTransfer(
          host: '127.0.0.1',
          port: port,
          fileName: 'pend.cs2pkg',
          sizeBytes: 16,
        );
        await controller.markIncomingRequestStatus(
          reqExpired.requestId,
          LanIncomingTransferRequestStatus.expired,
        );
        await controller.markIncomingRequestStatus(
          reqFailed.requestId,
          LanIncomingTransferRequestStatus.importFailed,
        );
        await controller.markIncomingRequestStatus(
          reqCancelled.requestId,
          LanIncomingTransferRequestStatus.importCancelled,
        );

        await controller.approveIncomingRequest(reqExpired.requestId);
        await controller.rejectIncomingRequest(reqExpired.requestId);
        await controller.approveIncomingRequest(reqFailed.requestId);
        await controller.rejectIncomingRequest(reqFailed.requestId);
        await controller.approveIncomingRequest(reqCancelled.requestId);
        await controller.rejectIncomingRequest(reqCancelled.requestId);
        expect(
          controller.incomingRequests
              .firstWhere((e) => e.id == reqExpired.requestId)
              .status,
          LanIncomingTransferRequestStatus.expired,
        );
        expect(
          controller.incomingRequests
              .firstWhere((e) => e.id == reqFailed.requestId)
              .status,
          LanIncomingTransferRequestStatus.importFailed,
        );
        expect(
          controller.incomingRequests
              .firstWhere((e) => e.id == reqCancelled.requestId)
              .status,
          LanIncomingTransferRequestStatus.importCancelled,
        );

        await controller.stop();
        await controller.approveIncomingRequest(reqPending.requestId);
        expect(
          controller.incomingRequests
              .firstWhere((e) => e.id == reqPending.requestId)
              .status,
          LanIncomingTransferRequestStatus.rejected,
        );

        final delegate = _RaceDisposingRouterDelegate(isar)..isRunning = false;
        final router = LanReceiveRequestRouter(delegate);
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((req) => unawaited(router.handleRequest(req)));

        final client = HttpClient();
        addTearDown(() => client.close(force: true));
        Future<int> postManifest() async {
          final r = await client.post(
            InternetAddress.loopbackIPv4.address,
            server.port,
            LanReceiveRequestRouter.transferManifestPath,
          );
          r.headers.contentType = ContentType.json;
          r.write(jsonEncode({'manifestSchemaVersion': 1, 'scopeMapKeys': []}));
          final resp = await r.close();
          await resp.drain<void>();
          return resp.statusCode;
        }

        expect(await postManifest(), HttpStatus.serviceUnavailable);
        delegate.isRunning = true;
        await isar.close(deleteFromDisk: true);
        expect(await postManifest(), HttpStatus.serviceUnavailable);
      }, _DirectHttpOverrides());

      // 大包流式上传超 5 分钟后使用 verifiedAtMs 仍应验签通过
      final verifier = LanReceiveSignatureVerifier();
      final headerServer =
          await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => headerServer.close(force: true));
      late HttpHeaders capturedHeaders;
      final headerDone = Completer<void>();
      headerServer.listen((req) async {
        capturedHeaders = req.headers;
        req.response.statusCode = HttpStatus.ok;
        await req.response.close();
        headerDone.complete();
      });
      await HttpOverrides.runWithHttpOverrides(() async {
        final c = HttpClient();
        addTearDown(() => c.close(force: true));
        final startMs = DateTime.now()
            .subtract(const Duration(minutes: 8))
            .millisecondsSinceEpoch;
        final bodyBytes = utf8.encode('large-stream-payload');
        final bodySha = LanSyncAuth.sha256Hex(bodyBytes);
        final signPayload = LanSyncAuth.buildSigningPayload(
          method: 'POST',
          path: LanReceiveRequestRouter.uploadPath,
          timestampMs: '$startMs',
          nonce: 'n-large-1',
          bodySha256: bodySha,
          peerId: 'peer-1',
        );
        final sign = LanSyncAuth.hmacSha256Hex(
          secret: 'sec-1',
          payload: signPayload,
        );
        final req = await c.post(
          InternetAddress.loopbackIPv4.address,
          headerServer.port,
          LanReceiveRequestRouter.uploadPath,
        );
        req.headers.set('x-lan-peer-id', 'peer-1');
        req.headers.set('x-lan-ts', '$startMs');
        req.headers.set('x-lan-nonce', 'n-large-1');
        req.headers.set('x-lan-body-sha256', bodySha);
        req.headers.set('x-lan-sign', sign);
        final resp = await req.close();
        await resp.drain<void>();
        await headerDone.future;

        expect(
          verifier.verifyUploadSignatureWithBodyHash(
            method: 'POST',
            path: LanReceiveRequestRouter.uploadPath,
            actualBodySha256Hex: bodySha,
            headers: capturedHeaders,
            trustedPeerSecrets: const {'peer-1': 'sec-1'},
          ),
          'timestamp_out_of_range',
        );
        expect(
          verifier.verifyUploadSignatureWithBodyHash(
            method: 'POST',
            path: LanReceiveRequestRouter.uploadPath,
            actualBodySha256Hex: bodySha,
            headers: capturedHeaders,
            trustedPeerSecrets: const {'peer-1': 'sec-1'},
            verifiedAtMs: startMs + 1000,
          ),
          isNull,
        );
      }, _DirectHttpOverrides());

      // 墓碑存储 deletedAt 单调递增不降级
      const store = LanSyncTombstoneBaselineStore();
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final tHigh = nowMs - 2000;
      final tLow = nowMs - 5000;
      await store.upsertGrenadeTombstones([
        LanSyncGrenadeTombstoneEntry(
          uniqueId: 'mono-g1',
          mapName: 'Mirage',
          deletedAt: tHigh,
        ),
      ]);
      await store.upsertGrenadeTombstones([
        LanSyncGrenadeTombstoneEntry(
          uniqueId: 'mono-g1',
          mapName: 'Mirage',
          deletedAt: tLow,
        ),
      ]);
      final gTombs = await store.loadGrenadeTombstones(uniqueIds: ['mono-g1']);
      expect(gTombs['mono-g1']?.deletedAt, tHigh);

      final eHigh = nowMs - 1000;
      final eLow = nowMs - 4000;
      await store.upsertEntityTombstones([
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.tag,
          entityKey: 'mono-t1',
          mapName: 'Mirage',
          deletedAt: eHigh,
          payload: const {'tagUuid': 'mono-t1'},
        ),
      ]);
      await store.upsertEntityTombstones([
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.tag,
          entityKey: 'mono-t1',
          mapName: 'Mirage',
          deletedAt: eLow,
          payload: const {'tagUuid': 'mono-t1'},
        ),
      ]);
      final eTombs = await store.loadEntityTombstones(entityKeys: ['mono-t1']);
      expect(eTombs.values.single.deletedAt, eHigh);
    });

    testWidgets('Bug #16: LanSyncGrenadePickerScreen 全选 Checkbox 支持三态显示',
        (tester) async {
      final rootDir =
          Directory.systemTemp.createTempSync('gh_r50_g5_picker_tri_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      late Isar isar;
      late List<Grenade> grenades;
      await tester.runAsync(() async {
        isar = await _openTestIsar(dbDir, 'r50_g5_picker_tri');
        final now = DateTime(2026, 12, 1, 10);
        await isar.writeTxn(() async {
          final map = GameMap(name: 'Mirage', backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          final g1 = Grenade(
            title: 'G1',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.2,
            yRatio: 0.2,
            uniqueId: 'tri-1',
            created: now,
            updated: now,
          );
          final g2 = Grenade(
            title: 'G2',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.4,
            yRatio: 0.4,
            uniqueId: 'tri-2',
            created: now,
            updated: now,
          );
          await isar.grenades.putAll([g1, g2]);
          g1.layer.value = layer;
          g2.layer.value = layer;
          await g1.layer.save();
          await g2.layer.save();
          grenades = [g1, g2];
        });
      });
      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              home: LanSyncGrenadePickerScreen(
                grenades: grenades,
                initialSelectedIds: {grenades.first.id},
              ),
            ),
          ),
        );
        await tester.pump();
        final partialCheckbox =
            tester.widget<Checkbox>(find.byType(Checkbox).first);
        expect(partialCheckbox.tristate, isTrue);
        expect(partialCheckbox.value, isNull);

        await tester.tap(find.byType(Checkbox).first);
        await tester.pump();
        final allCheckbox =
            tester.widget<Checkbox>(find.byType(Checkbox).first);
        expect(allCheckbox.value, isTrue);

        await tester.tap(find.byType(Checkbox).first);
        await tester.pump();
        final noneCheckbox =
            tester.widget<Checkbox>(find.byType(Checkbox).first);
        expect(noneCheckbox.value, isFalse);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() async {
          if (isar.isOpen) await isar.close(deleteFromDisk: true);
          if (await rootDir.exists()) await rootDir.delete(recursive: true);
        });
      }
    });

    testWidgets('Bug #16: LanSyncScreen 静默冲突取消及路由不在栈顶时保留包并转为待手动预览',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues({});
      await LanSyncLocalStore().saveReceiveSilentImportEnabled(true);
      final rootDir =
          Directory.systemTemp.createTempSync('gh_r50_g5_silent_keep_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final tmpDir = Directory(p.join(rootDir.path, 'tmp'))..createSync();
      _mockTempPathProvider(tmpDir);
      late Isar isar;
      late String conflictPkgPath;
      final tOld = DateTime(2026, 11, 20, 10);
      final tNew = DateTime(2026, 11, 25, 10);

      await tester.runAsync(() async {
        isar = await _openTestIsar(dbDir, 'r50_g5_silent_keep');
        await isar.writeTxn(() async {
          final map = GameMap(name: 'Mirage', backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          final local = Grenade(
            title: '本地更新版本',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.2,
            yRatio: 0.2,
            uniqueId: 'silent-keep-g1',
            created: tOld,
            updated: tNew,
          );
          await isar.grenades.put(local);
          local.layer.value = layer;
          await local.layer.save();
          layer.grenades.add(local);
          await layer.grenades.save();
        });

        conflictPkgPath = p.join(rootDir.path, 'conflict_pkg.cs2pkg');
        await packageFilesInIsolate(
          PackageParams(
            exportDirPath: p.join(rootDir.path, 'stage'),
            zipPath: conflictPkgPath,
            jsonData: jsonEncode({
              'schemaVersion': lanSyncSchemaVersion,
              'packageType': packageTypeLanSync,
              'grenades': [
                {
                  'uniqueId': 'silent-new-g2',
                  'title': '同图新道具触发冲突弹窗',
                  'type': GrenadeType.flash,
                  'team': TeamType.ct,
                  'mapName': 'Mirage',
                  'layerName': 'Default',
                  'x': 0.3,
                  'y': 0.3,
                  'createdAt': tOld.millisecondsSinceEpoch,
                  'updatedAt': tNew.millisecondsSinceEpoch,
                  'steps': const [],
                },
              ],
              'grenadeTombstones': [
                {
                  'uniqueId': 'silent-keep-g1',
                  'mapName': 'Mirage',
                  'deletedAt': tOld.millisecondsSinceEpoch,
                },
              ],
            }),
            filesToCopy: const [],
            schemaVersion: lanSyncSchemaVersion,
            packageType: packageTypeLanSync,
          ),
        );
      });
      try {
        await HttpOverrides.runWithHttpOverrides(() async {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                home: LanSyncScreen(interfaceLister: _emptyTestInterfaces),
              ),
            ),
          );
          for (var i = 0; i < 80; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 30)),
            );
            await tester.pump(const Duration(milliseconds: 50));
            if (find.byType(LanSyncReceiveSection).evaluate().isNotEmpty &&
                find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
              final rs = tester.widget<LanSyncReceiveSection>(
                find.byType(LanSyncReceiveSection),
              );
              final ss = tester.widget<LanSyncSendSection>(
                find.byType(LanSyncSendSection),
              );
              if (rs.silentImportEnabled &&
                  !ss.isLoadingLocal &&
                  !ss.isScanningDevices) {
                break;
              }
            }
          }

          final controller = tester
              .widget<LanSyncReceiveSection>(find.byType(LanSyncReceiveSection))
              .receiveController;
          await tester.runAsync(() => controller.start(preferredPort: 0));
          controller.setRequireAuthForUpload(false);
          final port = controller.port!;

          Future<({String reqId, String filePath})> uploadConflictPkg(
            String name,
          ) async {
            final bytes = File(conflictPkgPath).readAsBytesSync();
            final req = await LanSyncTransferClient.requestTransfer(
              host: '127.0.0.1',
              port: port,
              fileName: name,
              sizeBytes: bytes.length,
            );
            await controller.approveIncomingRequest(req.requestId);
            final client = HttpClient();
            try {
              final up = await client.post(
                InternetAddress.loopbackIPv4.address,
                port,
                controller.uploadPath,
              );
              up.contentLength = bytes.length;
              up.headers.set('x-transfer-request-id', req.requestId);
              up.add(bytes);
              final resp = await up.close();
              await resp.drain<void>();
            } finally {
              client.close(force: true);
            }
            final task = controller.tasks
                .firstWhere((e) => e.transferRequestId == req.requestId);
            return (reqId: req.requestId, filePath: task.filePath);
          }

          // 1) 点击冲突弹窗「取消」时保留临时包并保留任务为 pending
          late ({String reqId, String filePath}) up1;
          await tester.runAsync(() async {
            up1 = await uploadConflictPkg('keep_on_cancel.cs2pkg');
          });
          for (var i = 0; i < 60; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
            await tester.pump(const Duration(milliseconds: 50));
            if (find.text('取消').evaluate().isNotEmpty) break;
          }
          expect(find.text('取消'), findsWidgets);
          await tester.tap(find.text('取消').last);
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 50));
            final t = controller.tasks
                .where((e) => e.transferRequestId == up1.reqId)
                .firstOrNull;
            if (t != null && t.status == LanReceiveTaskStatus.pending) break;
          }
          final keptTask1 = controller.tasks
              .firstWhere((e) => e.transferRequestId == up1.reqId);
          expect(keptTask1.status, LanReceiveTaskStatus.pending);
          expect(File(up1.filePath).existsSync(), isTrue);
          expect(
            controller.incomingRequests
                .firstWhere((e) => e.id == up1.reqId)
                .status,
            LanIncomingTransferRequestStatus.uploadedWaitImport,
          );

          // 2) 路由不在栈顶时手工触发静默导入，冲突前安全中止且保留包文件
          late ({String reqId, String filePath}) up2;
          await tester.runAsync(() async {
            up2 = await uploadConflictPkg('keep_off_route.cs2pkg');
          });
          await tester.pump();
          final task2 = controller.tasks
              .firstWhere((e) => e.transferRequestId == up2.reqId);
          final nav = Navigator.of(tester.element(find.byType(LanSyncScreen)));
          nav.push(
            MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('top-route')),
            ),
          );
          await tester.pump();
          final receiveSection = tester.widget<LanSyncReceiveSection>(
            find.byType(LanSyncReceiveSection),
          );
          receiveSection.onImportPendingTask!(task2);
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 50));
            final t = controller.tasks
                .where((e) => e.transferRequestId == up2.reqId)
                .firstOrNull;
            if (t != null && t.status == LanReceiveTaskStatus.pending) break;
          }
          expect(File(up2.filePath).existsSync(), isTrue);

          await tester.runAsync(() => controller.stop());
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 200)),
          );
        }, _DirectHttpOverrides());
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() async {
          if (isar.isOpen) await isar.close(deleteFromDisk: true);
          if (await rootDir.exists()) await rootDir.delete(recursive: true);
        });
      }
    });

    testWidgets(
        'R51-3: LanSyncScreen 静默导入挂起期间销毁页面时清理临时包且不回写 uploadedWaitImport',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues({});
      await LanSyncLocalStore().saveReceiveSilentImportEnabled(true);
      final rootDir =
          Directory.systemTemp.createTempSync('gh_r51_3_silent_dispose_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final tmpDir = Directory(p.join(rootDir.path, 'tmp'))..createSync();
      _mockTempPathProvider(tmpDir);
      late Isar isar;
      late String conflictPkgPath;
      late String cleanPkgPath;
      final tOld = DateTime(2026, 11, 20, 10);
      final tNew = DateTime(2026, 11, 25, 10);

      await tester.runAsync(() async {
        isar = await _openTestIsar(dbDir, 'r51_3_silent_dispose');
        await isar.writeTxn(() async {
          final map = GameMap(name: 'Mirage', backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          final local = Grenade(
            title: '本地更新版本',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.2,
            yRatio: 0.2,
            uniqueId: 'r51-keep-g1',
            created: tOld,
            updated: tNew,
          );
          await isar.grenades.put(local);
          local.layer.value = layer;
          await local.layer.save();
          layer.grenades.add(local);
          await layer.grenades.save();
        });

        conflictPkgPath = p.join(rootDir.path, 'r51_conflict_pkg.cs2pkg');
        await packageFilesInIsolate(
          PackageParams(
            exportDirPath: p.join(rootDir.path, 'stage_conflict'),
            zipPath: conflictPkgPath,
            jsonData: jsonEncode({
              'schemaVersion': lanSyncSchemaVersion,
              'packageType': packageTypeLanSync,
              'grenades': [
                {
                  'uniqueId': 'r51-new-g2',
                  'title': '同图新道具触发冲突弹窗',
                  'type': GrenadeType.flash,
                  'team': TeamType.ct,
                  'mapName': 'Mirage',
                  'layerName': 'Default',
                  'x': 0.3,
                  'y': 0.3,
                  'createdAt': tOld.millisecondsSinceEpoch,
                  'updatedAt': tNew.millisecondsSinceEpoch,
                  'steps': const [],
                },
              ],
              'grenadeTombstones': [
                {
                  'uniqueId': 'r51-keep-g1',
                  'mapName': 'Mirage',
                  'deletedAt': tOld.millisecondsSinceEpoch,
                },
              ],
            }),
            filesToCopy: const [],
            schemaVersion: lanSyncSchemaVersion,
            packageType: packageTypeLanSync,
          ),
        );

        cleanPkgPath = p.join(rootDir.path, 'r51_clean_pkg.cs2pkg');
        await packageFilesInIsolate(
          PackageParams(
            exportDirPath: p.join(rootDir.path, 'stage_clean'),
            zipPath: cleanPkgPath,
            jsonData: jsonEncode({
              'schemaVersion': lanSyncSchemaVersion,
              'packageType': packageTypeLanSync,
              'grenades': [
                {
                  'uniqueId': 'r51-clean-g3',
                  'title': '无冲突快速路径道具',
                  'type': GrenadeType.smoke,
                  'team': TeamType.ct,
                  'mapName': 'Mirage',
                  'layerName': 'Default',
                  'x': 0.4,
                  'y': 0.4,
                  'createdAt': tOld.millisecondsSinceEpoch,
                  'updatedAt': tNew.millisecondsSinceEpoch,
                  'steps': const [],
                },
              ],
            }),
            filesToCopy: const [],
            schemaVersion: lanSyncSchemaVersion,
            packageType: packageTypeLanSync,
          ),
        );
      });

      try {
        await HttpOverrides.runWithHttpOverrides(() async {
          final navigatorKey = GlobalKey<NavigatorState>();
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                navigatorKey: navigatorKey,
                home: const Scaffold(body: Text('home-root')),
              ),
            ),
          );
          await tester.pump();
          navigatorKey.currentState!.push(
            MaterialPageRoute<void>(
              builder: (_) => LanSyncScreen(
                interfaceLister: () async => [
                  _FakeNetworkInterface(
                    name: 'wlan0',
                    index: 1,
                    addresses: [InternetAddress('192.168.50.10')],
                  ),
                ],
              ),
            ),
          );

          for (var i = 0; i < 80; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 30)),
            );
            await tester.pump(const Duration(milliseconds: 50));
            if (find.byType(LanSyncReceiveSection).evaluate().isNotEmpty &&
                find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
              final rs = tester.widget<LanSyncReceiveSection>(
                find.byType(LanSyncReceiveSection),
              );
              final ss = tester.widget<LanSyncSendSection>(
                find.byType(LanSyncSendSection),
              );
              if (rs.silentImportEnabled &&
                  !ss.isLoadingLocal &&
                  !ss.isScanningDevices) {
                break;
              }
            }
          }

          final controller = tester
              .widget<LanSyncReceiveSection>(find.byType(LanSyncReceiveSection))
              .receiveController;
          await tester.runAsync(() => controller.start(preferredPort: 0));
          controller.setRequireAuthForUpload(false);
          final port = controller.port!;

          Future<({String reqId, String filePath})> uploadPkg(
            String pkgPath,
            String name,
          ) async {
            final bytes = File(pkgPath).readAsBytesSync();
            final req = await LanSyncTransferClient.requestTransfer(
              host: '127.0.0.1',
              port: port,
              fileName: name,
              sizeBytes: bytes.length,
            );
            await controller.approveIncomingRequest(req.requestId);
            final client = HttpClient();
            try {
              final up = await client.post(
                InternetAddress.loopbackIPv4.address,
                port,
                controller.uploadPath,
              );
              up.contentLength = bytes.length;
              up.headers.set('x-transfer-request-id', req.requestId);
              up.add(bytes);
              final resp = await up.close();
              await resp.drain<void>();
            } finally {
              client.close(force: true);
            }
            final task = controller.tasks
                .firstWhere((e) => e.transferRequestId == req.requestId);
            return (reqId: req.requestId, filePath: task.filePath);
          }

          // 1) 被二级页面遮挡时，无冲突包手工触发静默导入仍可正常完成
          navigatorKey.currentState!.push(
            MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('top-route')),
            ),
          );
          await tester.pump();
          late ({String reqId, String filePath}) cleanUp;
          await tester.runAsync(() async {
            cleanUp = await uploadPkg(cleanPkgPath, 'clean_off_route.cs2pkg');
          });
          await tester.pump();
          final cleanTask = controller.tasks
              .firstWhere((e) => e.transferRequestId == cleanUp.reqId);
          final receiveSection = tester.widget<LanSyncReceiveSection>(
            find.byType(LanSyncReceiveSection),
          );
          receiveSection.onImportPendingTask!(cleanTask);
          for (var i = 0; i < 60; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
            await tester.pump(const Duration(milliseconds: 50));
            final req = controller.incomingRequests
                .firstWhere((e) => e.id == cleanUp.reqId);
            if (req.status == LanIncomingTransferRequestStatus.imported) break;
          }
          expect(
            controller.incomingRequests
                .firstWhere((e) => e.id == cleanUp.reqId)
                .status,
            LanIncomingTransferRequestStatus.imported,
          );

          // 2) 回到同步页并上传冲突包，冲突弹窗挂起期间直接销毁同步页
          navigatorKey.currentState!.pop();
          await tester.pump();
          late ({String reqId, String filePath}) conflictUp;
          await tester.runAsync(() async {
            conflictUp =
                await uploadPkg(conflictPkgPath, 'dispose_mid_silent.cs2pkg');
          });
          for (var i = 0; i < 60; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
            await tester.pump(const Duration(milliseconds: 50));
            if (find.text('取消').evaluate().isNotEmpty) break;
          }
          expect(find.text('取消'), findsWidgets);
          expect(File(conflictUp.filePath).existsSync(), isTrue);

          navigatorKey.currentState!.popUntil((route) => route.isFirst);
          for (var i = 0; i < 50; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
            await tester.pump(const Duration(milliseconds: 50));
            final screenGone = find.byType(LanSyncScreen).evaluate().isEmpty;
            final pkgExists = File(conflictUp.filePath).existsSync();
            final hasTask = controller.tasks
                .any((e) => e.transferRequestId == conflictUp.reqId);
            if (screenGone && !pkgExists && !hasTask) break;
          }

          expect(find.byType(LanSyncScreen), findsNothing);
          expect(File(conflictUp.filePath).existsSync(), isFalse);
          expect(
            controller.tasks
                .where((e) => e.transferRequestId == conflictUp.reqId),
            isEmpty,
          );
          expect(
            controller.incomingRequests
                .firstWhere((e) => e.id == conflictUp.reqId)
                .status,
            LanIncomingTransferRequestStatus.importCancelled,
          );

          await tester.runAsync(() => controller.stop());
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 200)),
          );
        }, _DirectHttpOverrides());
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() async {
          if (isar.isOpen) await isar.close(deleteFromDisk: true);
          if (await rootDir.exists()) await rootDir.delete(recursive: true);
        });
      }
    });
  });

  group('R52-3 非静默导入预览 flush 期间失活与非栈顶路由防护回归', () {
    Future<void> runFlushGuardScenario(
      WidgetTester tester, {
      required String tempPrefix,
      required String fileName,
      required String uniqueId,
      required Future<void> Function({
        required Isar isar,
        required GlobalKey<NavigatorState> navigatorKey,
        required LanSyncReceiveController controller,
        required LanReceivedPackageTask pendingTask,
        required String transferRequestId,
        required Completer<void> flushGate,
        required bool Function() isPreviewPushed,
        required Future<void> Function() flusher,
      }) onDuringFlush,
    }) async {
      tester.view.physicalSize = const Size(1280, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues({});
      await LanSyncLocalStore().saveReceiveSilentImportEnabled(false);
      final rootDir = Directory.systemTemp.createTempSync('${tempPrefix}_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final tmpDir = Directory(p.join(rootDir.path, 'tmp'))..createSync();
      _mockTempPathProvider(tmpDir);
      late Isar isar;
      late List<int> pkgBytes;
      final flushStarted = Completer<void>();
      final flushGate = Completer<void>();
      Future<void> flusher() async {
        if (!flushStarted.isCompleted) flushStarted.complete();
        await flushGate.future;
      }

      await tester.runAsync(() async {
        isar = await _openTestIsar(
          dbDir,
          '${tempPrefix}_${DateTime.now().microsecondsSinceEpoch}',
        );
        final pkgPath = p.join(tmpDir.path, fileName);
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        await packageFilesInIsolate(
          PackageParams(
            exportDirPath: p.join(tmpDir.path, 'stage'),
            zipPath: pkgPath,
            jsonData: jsonEncode({
              'schemaVersion': lanSyncSchemaVersion,
              'packageType': packageTypeLanSync,
              'grenades': [
                {
                  'uniqueId': uniqueId,
                  'title': 'R52防叠压预览烟',
                  'type': GrenadeType.smoke,
                  'team': TeamType.t,
                  'mapName': 'Mirage',
                  'layerName': 'Default',
                  'x': 0.5,
                  'y': 0.5,
                  'createdAt': nowMs,
                  'updatedAt': nowMs,
                  'steps': const [],
                },
              ],
            }),
            filesToCopy: const [],
            schemaVersion: lanSyncSchemaVersion,
            packageType: packageTypeLanSync,
          ),
        );
        pkgBytes = await File(pkgPath).readAsBytes();
      });

      try {
        await HttpOverrides.runWithHttpOverrides(() async {
          var previewRoutePushed = false;
          final navigatorKey = GlobalKey<NavigatorState>();
          final routeObserver = _CallbackNavigatorObserver(
            onPushed: (route) {
              if (route is MaterialPageRoute<String>) {
                previewRoutePushed = true;
              }
            },
          );
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                navigatorKey: navigatorKey,
                navigatorObservers: [routeObserver],
                home: const Scaffold(body: Text('r52-home-root')),
              ),
            ),
          );
          await tester.pump();
          unawaited(
            navigatorKey.currentState!.push<void>(
              MaterialPageRoute<void>(
                builder: (_) => LanSyncScreen(
                  interfaceLister: _emptyTestInterfaces,
                ),
              ),
            ),
          );

          for (var i = 0; i < 60; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 30)),
            );
            await tester.pump(const Duration(milliseconds: 100));
            if (find.byType(LanSyncReceiveSection).evaluate().isNotEmpty &&
                find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
              final rs = tester.widget<LanSyncReceiveSection>(
                find.byType(LanSyncReceiveSection),
              );
              final ss = tester.widget<LanSyncSendSection>(
                find.byType(LanSyncSendSection),
              );
              if (!rs.silentImportEnabled && !ss.isScanningDevices) break;
            }
          }

          final controller = tester
              .widget<LanSyncReceiveSection>(find.byType(LanSyncReceiveSection))
              .receiveController;
          await tester.runAsync(() => controller.start(preferredPort: 0));
          await tester.pump();
          controller.setRequireAuthForUpload(false);
          final port = controller.port!;

          unawaited(
            navigatorKey.currentState!.push<void>(
              MaterialPageRoute<void>(
                builder: (_) => const Scaffold(body: Text('R52占位路由')),
              ),
            ),
          );
          await tester.pumpAndSettle();

          late String transferRequestId;
          await tester.runAsync(() async {
            final client = HttpClient();
            try {
              final reqResp = await LanSyncTransferClient.requestTransfer(
                host: '127.0.0.1',
                port: port,
                fileName: fileName,
                sizeBytes: pkgBytes.length,
              );
              expect(reqResp.ok, isTrue);
              transferRequestId = reqResp.requestId;
              await controller.approveIncomingRequest(transferRequestId);
              final uploadReq = await client.post(
                InternetAddress.loopbackIPv4.address,
                port,
                controller.uploadPath,
              );
              uploadReq.persistentConnection = false;
              uploadReq.contentLength = pkgBytes.length;
              uploadReq.headers.set('x-transfer-request-id', transferRequestId);
              uploadReq.add(pkgBytes);
              final uploadResp = await uploadReq.close();
              await uploadResp.drain<void>();
              expect(uploadResp.statusCode, HttpStatus.ok);
            } finally {
              client.close(force: true);
            }
          });

          navigatorKey.currentState!.pop();
          await tester.pumpAndSettle();

          final receiveSection = tester.widget<LanSyncReceiveSection>(
            find.byType(LanSyncReceiveSection),
          );
          final pendingTask = controller.tasks
              .firstWhere((e) => e.status == LanReceiveTaskStatus.pending);
          expect(File(pendingTask.filePath).existsSync(), isTrue);

          MapManagementService.registerPendingDeleteFlusher(isar, flusher);
          receiveSection.onImportPendingTask!(pendingTask);
          for (var i = 0; i < 60 && !flushStarted.isCompleted; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 10)),
            );
            await tester.pump(const Duration(milliseconds: 20));
          }
          expect(flushStarted.isCompleted, isTrue);
          expect(previewRoutePushed, isFalse);

          await onDuringFlush(
            isar: isar,
            navigatorKey: navigatorKey,
            controller: controller,
            pendingTask: pendingTask,
            transferRequestId: transferRequestId,
            flushGate: flushGate,
            isPreviewPushed: () => previewRoutePushed,
            flusher: flusher,
          );

          await tester.runAsync(() => controller.stop());
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 50));
          expect(tester.takeException(), isNull);
        }, _DirectHttpOverrides());
      } finally {
        MapManagementService.unregisterPendingDeleteFlusher(isar, flusher);
        if (!flushGate.isCompleted) flushGate.complete();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() async {
          if (isar.isOpen) await isar.close(deleteFromDisk: true);
          if (await rootDir.exists()) await rootDir.delete(recursive: true);
        });
      }
    }

    testWidgets('R52-3: flushRegisteredPendingDeletes 挂起期间销毁页面时安全中止且不误记导入失败',
        (tester) async {
      await runFlushGuardScenario(
        tester,
        tempPrefix: 'gh_r52_3_dispose',
        fileName: 'r52_dispose_pkg.cs2pkg',
        uniqueId: 'r52-dispose-g1',
        onDuringFlush: ({
          required isar,
          required navigatorKey,
          required controller,
          required pendingTask,
          required transferRequestId,
          required flushGate,
          required isPreviewPushed,
          required flusher,
        }) async {
          navigatorKey.currentState!.popUntil((route) => route.isFirst);
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            if (find.byType(LanSyncScreen).evaluate().isEmpty) break;
          }
          expect(find.byType(LanSyncScreen), findsNothing);
          expect(File(pendingTask.filePath).existsSync(), isFalse);

          flushGate.complete();
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            final req = controller.incomingRequests
                .firstWhere((e) => e.id == transferRequestId);
            if (!controller.tasks.any((e) => e.id == pendingTask.id) &&
                req.status ==
                    LanIncomingTransferRequestStatus.importCancelled) {
              break;
            }
          }

          expect(isPreviewPushed(), isFalse);
          expect(find.byType(ImportPreviewScreen), findsNothing);
          expect(File(pendingTask.filePath).existsSync(), isFalse);
          expect(
            controller.tasks.where((e) => e.id == pendingTask.id),
            isEmpty,
          );
          expect(
            controller.incomingRequests
                .firstWhere((e) => e.id == transferRequestId)
                .status,
            LanIncomingTransferRequestStatus.importCancelled,
          );
          await tester.runAsync(() async {
            final history = await LanSyncLocalStore().loadHistory();
            expect(history.any((item) => item.title == '导入失败'), isFalse);
          });
        },
      );
    });

    testWidgets('R52-3: flushRegisteredPendingDeletes 挂起期间推入上层路由时不叠压预览且可再次点击导入',
        (tester) async {
      await runFlushGuardScenario(
        tester,
        tempPrefix: 'gh_r52_3_overlay',
        fileName: 'r52_overlay_pkg.cs2pkg',
        uniqueId: 'r52-overlay-g1',
        onDuringFlush: ({
          required isar,
          required navigatorKey,
          required controller,
          required pendingTask,
          required transferRequestId,
          required flushGate,
          required isPreviewPushed,
          required flusher,
        }) async {
          unawaited(
            navigatorKey.currentState!.push<void>(
              MaterialPageRoute<void>(
                builder: (_) => const Scaffold(body: Text('R52顶层遮挡页')),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(find.text('R52顶层遮挡页'), findsOneWidget);

          MapManagementService.unregisterPendingDeleteFlusher(isar, flusher);
          flushGate.complete();
          for (var i = 0; i < 20; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)),
            );
            await tester.pump(const Duration(milliseconds: 30));
          }

          expect(isPreviewPushed(), isFalse);
          expect(find.byType(ImportPreviewScreen), findsNothing);
          expect(find.text('R52顶层遮挡页'), findsOneWidget);
          expect(File(pendingTask.filePath).existsSync(), isTrue);
          final recoveredTask =
              controller.tasks.firstWhere((e) => e.id == pendingTask.id);
          expect(recoveredTask.status, LanReceiveTaskStatus.pending);
          expect(
            controller.incomingRequests
                .firstWhere((e) => e.id == transferRequestId)
                .status,
            LanIncomingTransferRequestStatus.uploadedWaitImport,
          );
          await tester.runAsync(() async {
            final history = await LanSyncLocalStore().loadHistory();
            expect(history.any((item) => item.title == '导入失败'), isFalse);
            expect(history.any((item) => item.title == '取消导入'), isFalse);
          });

          navigatorKey.currentState!.pop();
          await tester.pumpAndSettle();
          final receiveSectionAfter = tester.widget<LanSyncReceiveSection>(
            find.byType(LanSyncReceiveSection),
          );
          receiveSectionAfter.onImportPendingTask!(recoveredTask);
          for (var i = 0; i < 80; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
            await tester.pump(const Duration(milliseconds: 50));
            if (find.byType(ImportPreviewScreen).evaluate().isNotEmpty &&
                find.text('R52防叠压预览烟').evaluate().isNotEmpty) {
              break;
            }
          }
          expect(isPreviewPushed(), isTrue);
          expect(find.byType(ImportPreviewScreen), findsOneWidget);
          expect(find.text('R52防叠压预览烟'), findsOneWidget);
          navigatorKey.currentState!.pop();
          await tester.pumpAndSettle();
          for (var i = 0; i < 30; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            if (find.byType(ImportPreviewScreen).evaluate().isEmpty &&
                !controller.tasks.any((e) => e.id == pendingTask.id)) {
              break;
            }
          }
        },
      );
    });

    testWidgets(
        'R52-3: flushRegisteredPendingDeletes 挂起期间销毁页面并关库时优先按失活收尾且不回写 uploadedWaitImport',
        (tester) async {
      await runFlushGuardScenario(
        tester,
        tempPrefix: 'gh_r52_3_dispose_closed',
        fileName: 'r52_dispose_closed_pkg.cs2pkg',
        uniqueId: 'r52-dispose-closed-g1',
        onDuringFlush: ({
          required isar,
          required navigatorKey,
          required controller,
          required pendingTask,
          required transferRequestId,
          required flushGate,
          required isPreviewPushed,
          required flusher,
        }) async {
          navigatorKey.currentState!.popUntil((route) => route.isFirst);
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            if (find.byType(LanSyncScreen).evaluate().isEmpty) break;
          }
          await tester.runAsync(() => isar.close(deleteFromDisk: true));
          expect(isar.isOpen, isFalse);

          flushGate.complete();
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            final req = controller.incomingRequests
                .firstWhere((e) => e.id == transferRequestId);
            if (!controller.tasks.any((e) => e.id == pendingTask.id) &&
                req.status ==
                    LanIncomingTransferRequestStatus.importCancelled) {
              break;
            }
          }

          expect(isPreviewPushed(), isFalse);
          expect(File(pendingTask.filePath).existsSync(), isFalse);
          expect(
            controller.tasks.where((e) => e.id == pendingTask.id),
            isEmpty,
          );
          expect(
            controller.incomingRequests
                .firstWhere((e) => e.id == transferRequestId)
                .status,
            LanIncomingTransferRequestStatus.importCancelled,
          );
        },
      );
    });
  });

  group('R53-E1 局域网导入失活优先于关库及预览失败失活保护回归', () {
    testWidgets(
        'R53-E1: _importTaskSilently 挂起期间销毁页面并关库时优先按失活取消且不回写 uploadedWaitImport',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues({});
      await LanSyncLocalStore().saveReceiveSilentImportEnabled(true);
      final rootDir = Directory.systemTemp.createTempSync('gh_r53_e1_silent_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final tmpDir = Directory(p.join(rootDir.path, 'tmp'))..createSync();
      _mockTempPathProvider(tmpDir);
      late Isar isar;
      late List<int> pkgBytes;
      final flushStarted = Completer<void>();
      final flushGate = Completer<void>();
      Future<void> flusher() async {
        if (!flushStarted.isCompleted) flushStarted.complete();
        await flushGate.future;
      }

      await tester.runAsync(() async {
        isar = await _openTestIsar(
          dbDir,
          'r53_e1_silent_${DateTime.now().microsecondsSinceEpoch}',
        );
        final pkgPath = p.join(tmpDir.path, 'r53_silent.cs2pkg');
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        await packageFilesInIsolate(
          PackageParams(
            exportDirPath: p.join(tmpDir.path, 'stage'),
            zipPath: pkgPath,
            jsonData: jsonEncode({
              'schemaVersion': lanSyncSchemaVersion,
              'packageType': packageTypeLanSync,
              'grenades': [
                {
                  'uniqueId': 'r53-silent-g1',
                  'title': 'R53静默并发烟',
                  'type': GrenadeType.smoke,
                  'team': TeamType.t,
                  'mapName': 'Mirage',
                  'layerName': 'Default',
                  'x': 0.5,
                  'y': 0.5,
                  'createdAt': nowMs,
                  'updatedAt': nowMs,
                  'steps': const [],
                },
              ],
            }),
            filesToCopy: const [],
            schemaVersion: lanSyncSchemaVersion,
            packageType: packageTypeLanSync,
          ),
        );
        pkgBytes = await File(pkgPath).readAsBytes();
      });

      try {
        await HttpOverrides.runWithHttpOverrides(() async {
          final navigatorKey = GlobalKey<NavigatorState>();
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                navigatorKey: navigatorKey,
                home: const Scaffold(body: Text('r53-home-root')),
              ),
            ),
          );
          await tester.pump();
          unawaited(
            navigatorKey.currentState!.push<void>(
              MaterialPageRoute<void>(
                builder: (_) => LanSyncScreen(
                  interfaceLister: _emptyTestInterfaces,
                ),
              ),
            ),
          );

          for (var i = 0; i < 60; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 30)),
            );
            await tester.pump(const Duration(milliseconds: 100));
            if (find.byType(LanSyncReceiveSection).evaluate().isNotEmpty &&
                find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
              final rs = tester.widget<LanSyncReceiveSection>(
                find.byType(LanSyncReceiveSection),
              );
              final ss = tester.widget<LanSyncSendSection>(
                find.byType(LanSyncSendSection),
              );
              if (rs.silentImportEnabled && !ss.isScanningDevices) break;
            }
          }

          final controller = tester
              .widget<LanSyncReceiveSection>(find.byType(LanSyncReceiveSection))
              .receiveController;
          await tester.runAsync(() => controller.start(preferredPort: 0));
          await tester.pump();
          controller.setRequireAuthForUpload(false);
          final port = controller.port!;

          unawaited(
            navigatorKey.currentState!.push<void>(
              MaterialPageRoute<void>(
                builder: (_) => const Scaffold(body: Text('R53占位路由')),
              ),
            ),
          );
          await tester.pumpAndSettle();

          late String transferRequestId;
          await tester.runAsync(() async {
            final client = HttpClient();
            try {
              final reqResp = await LanSyncTransferClient.requestTransfer(
                host: '127.0.0.1',
                port: port,
                fileName: 'r53_silent.cs2pkg',
                sizeBytes: pkgBytes.length,
              );
              transferRequestId = reqResp.requestId;
              await controller.approveIncomingRequest(transferRequestId);
              final up = await client.post(
                InternetAddress.loopbackIPv4.address,
                port,
                controller.uploadPath,
              );
              up.persistentConnection = false;
              up.contentLength = pkgBytes.length;
              up.headers.set('x-transfer-request-id', transferRequestId);
              up.add(pkgBytes);
              final resp = await up.close();
              await resp.drain<void>();
              expect(resp.statusCode, HttpStatus.ok);
            } finally {
              client.close(force: true);
            }
          });

          navigatorKey.currentState!.pop();
          await tester.pumpAndSettle();

          final receiveSection = tester.widget<LanSyncReceiveSection>(
            find.byType(LanSyncReceiveSection),
          );
          final pendingTask = controller.tasks
              .firstWhere((e) => e.status == LanReceiveTaskStatus.pending);
          expect(File(pendingTask.filePath).existsSync(), isTrue);

          MapManagementService.registerPendingDeleteFlusher(isar, flusher);
          receiveSection.onImportPendingTask!(pendingTask);
          for (var i = 0; i < 60 && !flushStarted.isCompleted; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 10)),
            );
            await tester.pump(const Duration(milliseconds: 20));
          }
          expect(flushStarted.isCompleted, isTrue);

          // 关库与销毁页面并发发生在 flush 恢复点前
          await tester.runAsync(() => isar.close(deleteFromDisk: true));
          expect(isar.isOpen, isFalse);
          navigatorKey.currentState!.popUntil((route) => route.isFirst);
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            if (find.byType(LanSyncScreen).evaluate().isEmpty) break;
          }

          flushGate.complete();
          for (var i = 0; i < 50; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            final req = controller.incomingRequests
                .firstWhere((e) => e.id == transferRequestId);
            if (!controller.tasks.any((e) => e.id == pendingTask.id) &&
                !File(pendingTask.filePath).existsSync() &&
                req.status ==
                    LanIncomingTransferRequestStatus.importCancelled) {
              break;
            }
          }

          expect(find.byType(LanSyncScreen), findsNothing);
          expect(File(pendingTask.filePath).existsSync(), isFalse);
          expect(
            controller.tasks.where((e) => e.id == pendingTask.id),
            isEmpty,
          );
          expect(
            controller.incomingRequests
                .firstWhere((e) => e.id == transferRequestId)
                .status,
            LanIncomingTransferRequestStatus.importCancelled,
          );
          await tester.runAsync(() async {
            final history = await LanSyncLocalStore().loadHistory();
            expect(history.any((item) => item.title == '静默导入失败'), isFalse);
            expect(history.any((item) => item.title == '导入失败'), isFalse);
            expect(history.any((item) => item.title == '取消自动导入'), isFalse);
          });

          await tester.runAsync(() => controller.stop());
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 50));
          expect(tester.takeException(), isNull);
        }, _DirectHttpOverrides());
      } finally {
        MapManagementService.unregisterPendingDeleteFlusher(isar, flusher);
        if (!flushGate.isCompleted) flushGate.complete();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() async {
          if (isar.isOpen) await isar.close(deleteFromDisk: true);
          if (await rootDir.exists()) await rootDir.delete(recursive: true);
        });
      }
    });

    testWidgets('R53-E1: _openImportPreview 预览失败后销毁页面并关库时优先按失活取消且不误记导入失败',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues({});
      await LanSyncLocalStore().saveReceiveSilentImportEnabled(false);
      final rootDir = Directory.systemTemp.createTempSync('gh_r53_e1_preview_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final tmpDir = Directory(p.join(rootDir.path, 'tmp'))..createSync();
      _mockTempPathProvider(tmpDir);
      late Isar isar;

      await tester.runAsync(() async {
        isar = await _openTestIsar(
          dbDir,
          'r53_e1_preview_${DateTime.now().microsecondsSinceEpoch}',
        );
      });

      try {
        await HttpOverrides.runWithHttpOverrides(() async {
          final navigatorKey = GlobalKey<NavigatorState>();
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                navigatorKey: navigatorKey,
                home: const Scaffold(body: Text('r53-preview-root')),
              ),
            ),
          );
          await tester.pump();
          unawaited(
            navigatorKey.currentState!.push<void>(
              MaterialPageRoute<void>(
                builder: (_) => LanSyncScreen(
                  interfaceLister: _emptyTestInterfaces,
                ),
              ),
            ),
          );

          for (var i = 0; i < 60; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 30)),
            );
            await tester.pump(const Duration(milliseconds: 100));
            if (find.byType(LanSyncReceiveSection).evaluate().isNotEmpty &&
                find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
              final rs = tester.widget<LanSyncReceiveSection>(
                find.byType(LanSyncReceiveSection),
              );
              final ss = tester.widget<LanSyncSendSection>(
                find.byType(LanSyncSendSection),
              );
              if (!rs.silentImportEnabled && !ss.isScanningDevices) break;
            }
          }

          final controller = tester
              .widget<LanSyncReceiveSection>(find.byType(LanSyncReceiveSection))
              .receiveController;
          await tester.runAsync(() => controller.start(preferredPort: 0));
          await tester.pump();
          controller.setRequireAuthForUpload(false);
          final port = controller.port!;

          unawaited(
            navigatorKey.currentState!.push<void>(
              MaterialPageRoute<void>(
                builder: (_) => const Scaffold(body: Text('R53预览占位路由')),
              ),
            ),
          );
          await tester.pumpAndSettle();

          final brokenBytes = utf8.encode('corrupted-cs2pkg-payload');
          late String transferRequestId;
          await tester.runAsync(() async {
            final client = HttpClient();
            try {
              final reqResp = await LanSyncTransferClient.requestTransfer(
                host: '127.0.0.1',
                port: port,
                fileName: 'r53_broken.cs2pkg',
                sizeBytes: brokenBytes.length,
              );
              transferRequestId = reqResp.requestId;
              await controller.approveIncomingRequest(transferRequestId);
              final up = await client.post(
                InternetAddress.loopbackIPv4.address,
                port,
                controller.uploadPath,
              );
              up.persistentConnection = false;
              up.contentLength = brokenBytes.length;
              up.headers.set('x-transfer-request-id', transferRequestId);
              up.add(brokenBytes);
              final resp = await up.close();
              await resp.drain<void>();
              expect(resp.statusCode, HttpStatus.ok);
            } finally {
              client.close(force: true);
            }
          });

          navigatorKey.currentState!.pop();
          await tester.pumpAndSettle();

          final receiveSection = tester.widget<LanSyncReceiveSection>(
            find.byType(LanSyncReceiveSection),
          );
          final pendingTask = controller.tasks
              .firstWhere((e) => e.status == LanReceiveTaskStatus.pending);
          expect(File(pendingTask.filePath).existsSync(), isTrue);

          receiveSection.onImportPendingTask!(pendingTask);
          for (var i = 0; i < 60; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            if (find.byType(ImportPreviewScreen).evaluate().isNotEmpty &&
                find.text('返回').evaluate().isNotEmpty) {
              break;
            }
          }
          expect(find.byType(ImportPreviewScreen), findsOneWidget);
          expect(find.text('返回'), findsOneWidget);
          await tester.pumpAndSettle();

          // 先关库再连同预览页与同步页一起退栈，触发 previewError 非空时的失活+关库恢复
          await tester.runAsync(() => isar.close(deleteFromDisk: true));
          expect(isar.isOpen, isFalse);
          navigatorKey.currentState!.popUntil((route) => route.isFirst);
          for (var i = 0; i < 50; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 40));
            final req = controller.incomingRequests
                .firstWhere((e) => e.id == transferRequestId);
            if (find.byType(LanSyncScreen).evaluate().isEmpty &&
                !controller.tasks.any((e) => e.id == pendingTask.id) &&
                !File(pendingTask.filePath).existsSync() &&
                req.status ==
                    LanIncomingTransferRequestStatus.importCancelled) {
              break;
            }
          }

          expect(find.byType(LanSyncScreen), findsNothing);
          expect(File(pendingTask.filePath).existsSync(), isFalse);
          expect(
            controller.tasks.where((e) => e.id == pendingTask.id),
            isEmpty,
          );
          expect(
            controller.incomingRequests
                .firstWhere((e) => e.id == transferRequestId)
                .status,
            LanIncomingTransferRequestStatus.importCancelled,
          );
          await tester.runAsync(() async {
            final history = await LanSyncLocalStore().loadHistory();
            expect(history.any((item) => item.title == '导入失败'), isFalse);
          });

          await tester.runAsync(() => controller.stop());
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 50));
          expect(tester.takeException(), isNull);
        }, _DirectHttpOverrides());
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() async {
          if (isar.isOpen) await isar.close(deleteFromDisk: true);
          if (await rootDir.exists()) await rootDir.delete(recursive: true);
        });
      }
    });
  });

  group('R60 ImportPreviewScreen 关库防卡死与不误报失败历史回归', () {
    testWidgets('R60-01 入口关库与 flush 期间关库均结束加载并显示返回按钮且不触发 onPreviewFailed',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      final rootDir = Directory.systemTemp.createTempSync('gh_r60_01_');
      final dbDir1 = Directory(p.join(rootDir.path, 'db1'))..createSync();
      final dbDir2 = Directory(p.join(rootDir.path, 'db2'))..createSync();
      final pkgPath = p.join(rootDir.path, 'r60_valid.cs2pkg');
      late Isar isarClosedBeforeOpen;
      late Isar isarClosedDuringFlush;
      await tester.runAsync(() async {
        isarClosedBeforeOpen = await _openTestIsar(
          dbDir1,
          'r60_closed_before_${DateTime.now().microsecondsSinceEpoch}',
        );
        isarClosedDuringFlush = await _openTestIsar(
          dbDir2,
          'r60_closed_flush_${DateTime.now().microsecondsSinceEpoch}',
        );
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        await packageFilesInIsolate(
          PackageParams(
            exportDirPath: p.join(rootDir.path, 'stage'),
            zipPath: pkgPath,
            jsonData: jsonEncode({
              'schemaVersion': lanSyncSchemaVersion,
              'packageType': packageTypeLanSync,
              'grenades': [
                {
                  'uniqueId': 'r60-01-grenade',
                  'title': 'R60 关库预览烟',
                  'type': GrenadeType.smoke,
                  'team': TeamType.t,
                  'mapName': 'Mirage',
                  'layerName': 'Default',
                  'x': 0.5,
                  'y': 0.5,
                  'createdAt': nowMs,
                  'updatedAt': nowMs,
                  'steps': const [],
                },
              ],
            }),
            filesToCopy: const [],
            schemaVersion: lanSyncSchemaVersion,
            packageType: packageTypeLanSync,
          ),
        );
        await isarClosedBeforeOpen.close(deleteFromDisk: true);
      });

      try {
        // 场景一：进入 ImportPreviewScreen 前数据库已关闭
        final previewErrors1 = <String>[];
        String? poppedResult1 = 'unset';
        var resultDone1 = false;
        final navKey1 = GlobalKey<NavigatorState>();
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isarClosedBeforeOpen)],
            child: MaterialApp(
              navigatorKey: navKey1,
              home: const Scaffold(body: Text('r60-home-1')),
            ),
          ),
        );
        await tester.pump();
        unawaited(
          navKey1.currentState!
              .push<String>(
            MaterialPageRoute<String>(
              builder: (_) => ImportPreviewScreen(
                filePath: pkgPath,
                importMode: ImportPackageMode.lanSync,
                requireTrustedPackage: true,
                onPreviewFailed: previewErrors1.add,
              ),
            ),
          )
              .then((value) {
            poppedResult1 = value;
            resultDone1 = true;
          }),
        );
        await tester.pumpAndSettle();

        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(find.text('数据库已关闭'), findsOneWidget);
        expect(find.text('返回'), findsOneWidget);
        expect(previewErrors1, isEmpty);

        await tester.tap(find.text('返回'));
        await tester.pumpAndSettle();
        expect(resultDone1, isTrue);
        expect(poppedResult1, isNull);
        expect(find.text('r60-home-1'), findsOneWidget);

        // 场景二：flushRegisteredPendingDeletes 异步间隙内数据库被关闭
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        final flushStarted = Completer<void>();
        final flushGate = Completer<void>();
        Future<void> flusher() async {
          if (!flushStarted.isCompleted) flushStarted.complete();
          await flushGate.future;
        }

        MapManagementService.registerPendingDeleteFlusher(
          isarClosedDuringFlush,
          flusher,
        );
        try {
          final previewErrors2 = <String>[];
          String? poppedResult2 = 'unset';
          var resultDone2 = false;
          final navKey2 = GlobalKey<NavigatorState>();
          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                isarProvider.overrideWithValue(isarClosedDuringFlush),
              ],
              child: MaterialApp(
                navigatorKey: navKey2,
                home: const Scaffold(body: Text('r60-home-2')),
              ),
            ),
          );
          await tester.pump();
          unawaited(
            navKey2.currentState!
                .push<String>(
              MaterialPageRoute<String>(
                builder: (_) => ImportPreviewScreen(
                  filePath: pkgPath,
                  importMode: ImportPackageMode.lanSync,
                  requireTrustedPackage: true,
                  onPreviewFailed: previewErrors2.add,
                ),
              ),
            )
                .then((value) {
              poppedResult2 = value;
              resultDone2 = true;
            }),
          );
          for (var i = 0; i < 40 && !flushStarted.isCompleted; i++) {
            await tester.pump(const Duration(milliseconds: 20));
          }
          await tester.pump(const Duration(milliseconds: 100));
          expect(flushStarted.isCompleted, isTrue);
          expect(find.byType(CircularProgressIndicator), findsOneWidget);

          await tester.runAsync(
            () => isarClosedDuringFlush.close(deleteFromDisk: true),
          );
          flushGate.complete();
          await tester.pumpAndSettle();

          expect(find.byType(CircularProgressIndicator), findsNothing);
          expect(find.text('数据库已关闭'), findsOneWidget);
          expect(find.text('返回'), findsOneWidget);
          expect(previewErrors2, isEmpty);

          await tester.tap(find.text('返回'));
          await tester.pumpAndSettle();
          expect(resultDone2, isTrue);
          expect(poppedResult2, isNull);
          expect(find.text('r60-home-2'), findsOneWidget);
          expect(tester.takeException(), isNull);
        } finally {
          MapManagementService.unregisterPendingDeleteFlusher(
            isarClosedDuringFlush,
            flusher,
          );
          if (!flushGate.isCompleted) flushGate.complete();
        }
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() async {
          if (isarClosedBeforeOpen.isOpen) {
            await isarClosedBeforeOpen.close(deleteFromDisk: true);
          }
          if (isarClosedDuringFlush.isOpen) {
            await isarClosedDuringFlush.close(deleteFromDisk: true);
          }
          if (await rootDir.exists()) {
            await rootDir.delete(recursive: true);
          }
        });
      }
    });

    testWidgets('R60-02 开库状态下损坏包解析失败仍正常回调 onPreviewFailed 并显示返回按钮',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      final rootDir = Directory.systemTemp.createTempSync('gh_r60_02_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final brokenPath = p.join(rootDir.path, 'r60_broken.cs2pkg');
      late Isar isar;
      await tester.runAsync(() async {
        isar = await _openTestIsar(
          dbDir,
          'r60_broken_${DateTime.now().microsecondsSinceEpoch}',
        );
        await File(brokenPath).writeAsString('not-a-valid-cs2pkg');
      });

      try {
        final previewErrors = <String>[];
        final navKey = GlobalKey<NavigatorState>();
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              navigatorKey: navKey,
              home: const Scaffold(body: Text('r60-open-home')),
            ),
          ),
        );
        await tester.pump();
        unawaited(
          navKey.currentState!.push<String>(
            MaterialPageRoute<String>(
              builder: (_) => ImportPreviewScreen(
                filePath: brokenPath,
                importMode: ImportPackageMode.lanSync,
                requireTrustedPackage: true,
                onPreviewFailed: previewErrors.add,
              ),
            ),
          ),
        );
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('返回').evaluate().isNotEmpty) break;
        }

        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(find.text('无法解析道具包，或包未通过安全校验'), findsOneWidget);
        expect(find.text('返回'), findsOneWidget);
        expect(previewErrors, ['无法解析道具包，或包未通过安全校验']);

        await tester.tap(find.text('返回'));
        await tester.pumpAndSettle();
        expect(find.text('r60-open-home'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() async {
          if (isar.isOpen) await isar.close(deleteFromDisk: true);
          if (await rootDir.exists()) await rootDir.delete(recursive: true);
        });
      }
    });
  });

  group('Goal R2 LanSync 初始化与静默导入竞态回归', () {
    testWidgets('R2-1: _loadLocalState 挂起期间切换静默导入开关，加载完成后保持新值不被旧读覆盖',
        (tester) async {
      final prevPrefs = SharedPreferencesStorePlatform.instance;
      final gate = Completer<void>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
        SharedPreferencesStorePlatform.instance = prevPrefs;
        SharedPreferences.setMockInitialValues({});
      });
      SharedPreferences.setMockInitialValues({});
      final gatedStore = _R2GatedPrefsStore({
        'flutter.lan_sync_receive_silent_import_enabled_v1': false,
      })
        ..onGetAll = () => gate.future;
      SharedPreferencesStorePlatform.instance = gatedStore;

      final rootDir = Directory.systemTemp.createTempSync('gh_r2_lan_silent_');
      late Isar isar;
      await tester.runAsync(() async {
        isar = await _openTestIsar(
          rootDir,
          'r2_lan_silent_${DateTime.now().microsecondsSinceEpoch}',
        );
      });

      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: const MaterialApp(
              home: LanSyncScreen(interfaceLister: _emptyTestInterfaces),
            ),
          ),
        );
        await tester.pump();

        // 在 _loadLocalState 阻塞期间用户点击静默导入开关
        final switchFinder = find.byWidgetPredicate(
          (w) => w is SwitchListTile && w.title is Text,
        );
        final silentSwitch = find.ancestor(
          of: find.text('静默导入'),
          matching: switchFinder,
        );
        await tester.ensureVisible(silentSwitch);
        await tester.tap(silentSwitch);
        await tester.pump();

        expect(tester.widget<SwitchListTile>(silentSwitch).value, isTrue);

        // 放行 _loadLocalState，验证旧读不回退用户切换的新值且磁盘一致
        gate.complete();
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }

        expect(tester.widget<SwitchListTile>(silentSwitch).value, isTrue);
        await tester.runAsync(() async {
          expect(
            await LanSyncLocalStore().loadReceiveSilentImportEnabled(),
            isTrue,
          );
        });
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() async {
          if (isar.isOpen) await isar.close(deleteFromDisk: true);
          if (await rootDir.exists()) await rootDir.delete(recursive: true);
        });
      }
    });
  });

  group('Goal R3 局域网待手动预览与地址胶囊高倍字号换行回归', () {
    testWidgets('R3-2: 静默导入遇冲突取消降级为待手动预览后，保持静默开关开启点击立即导入直达 ImportPreviewScreen',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues({});
      await LanSyncLocalStore().saveReceiveSilentImportEnabled(true);
      final rootDir =
          Directory.systemTemp.createTempSync('gh_r3_manual_preview_');
      final dbDir = Directory(p.join(rootDir.path, 'db'))..createSync();
      final tmpDir = Directory(p.join(rootDir.path, 'tmp'))..createSync();
      _mockTempPathProvider(tmpDir);
      late Isar isar;
      late String conflictPkgPath;
      final tOld = DateTime(2026, 11, 20, 10);
      final tNew = DateTime(2026, 11, 25, 10);

      await tester.runAsync(() async {
        isar = await _openTestIsar(dbDir, 'r3_manual_preview');
        await isar.writeTxn(() async {
          final map = GameMap(name: 'Mirage', backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
          final local = Grenade(
            title: '本地更新版本',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.2,
            yRatio: 0.2,
            uniqueId: 'r3-manual-keep-g1',
            created: tOld,
            updated: tNew,
          );
          await isar.grenades.put(local);
          local.layer.value = layer;
          await local.layer.save();
          layer.grenades.add(local);
          await layer.grenades.save();
        });

        conflictPkgPath = p.join(rootDir.path, 'r3_conflict_pkg.cs2pkg');
        await packageFilesInIsolate(
          PackageParams(
            exportDirPath: p.join(rootDir.path, 'stage'),
            zipPath: conflictPkgPath,
            jsonData: jsonEncode({
              'schemaVersion': lanSyncSchemaVersion,
              'packageType': packageTypeLanSync,
              'grenades': [
                {
                  'uniqueId': 'r3-manual-new-g2',
                  'title': '手动预览新烟',
                  'type': GrenadeType.smoke,
                  'team': TeamType.ct,
                  'mapName': 'Mirage',
                  'layerName': 'Default',
                  'x': 0.3,
                  'y': 0.3,
                  'createdAt': tOld.millisecondsSinceEpoch,
                  'updatedAt': tNew.millisecondsSinceEpoch,
                  'steps': const [],
                },
              ],
              'grenadeTombstones': [
                {
                  'uniqueId': 'r3-manual-keep-g1',
                  'mapName': 'Mirage',
                  'deletedAt': tOld.millisecondsSinceEpoch,
                },
              ],
            }),
            filesToCopy: const [],
            schemaVersion: lanSyncSchemaVersion,
            packageType: packageTypeLanSync,
          ),
        );
      });

      try {
        await HttpOverrides.runWithHttpOverrides(() async {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                home: LanSyncScreen(interfaceLister: _emptyTestInterfaces),
              ),
            ),
          );
          for (var i = 0; i < 80; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 30)),
            );
            await tester.pump(const Duration(milliseconds: 50));
            if (find.byType(LanSyncReceiveSection).evaluate().isNotEmpty &&
                find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
              final rs = tester.widget<LanSyncReceiveSection>(
                find.byType(LanSyncReceiveSection),
              );
              final ss = tester.widget<LanSyncSendSection>(
                find.byType(LanSyncSendSection),
              );
              if (rs.silentImportEnabled &&
                  !ss.isLoadingLocal &&
                  !ss.isScanningDevices) {
                break;
              }
            }
          }

          final controller = tester
              .widget<LanSyncReceiveSection>(find.byType(LanSyncReceiveSection))
              .receiveController;
          await tester.runAsync(() => controller.start(preferredPort: 0));
          controller.setRequireAuthForUpload(false);
          final port = controller.port!;

          late String reqId;
          await tester.runAsync(() async {
            final bytes = File(conflictPkgPath).readAsBytesSync();
            final req = await LanSyncTransferClient.requestTransfer(
              host: '127.0.0.1',
              port: port,
              fileName: 'manual_fallback.cs2pkg',
              sizeBytes: bytes.length,
            );
            reqId = req.requestId;
            await controller.approveIncomingRequest(req.requestId);
            final client = HttpClient();
            try {
              final up = await client.post(
                InternetAddress.loopbackIPv4.address,
                port,
                controller.uploadPath,
              );
              up.contentLength = bytes.length;
              up.headers.set('x-transfer-request-id', req.requestId);
              up.add(bytes);
              final resp = await up.close();
              await resp.drain<void>();
            } finally {
              client.close(force: true);
            }
          });

          // 1) 等待自动静默导入弹出冲突弹窗，点「取消」降级为待手动预览导入
          for (var i = 0; i < 60; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
            await tester.pump(const Duration(milliseconds: 50));
            if (find.text('发现同步冲突').evaluate().isNotEmpty) break;
          }
          expect(find.text('发现同步冲突'), findsOneWidget);
          await tester.tap(find.text('取消').last);
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 50));
            final t = controller.tasks
                .where((e) => e.transferRequestId == reqId)
                .firstOrNull;
            if (t != null && t.status == LanReceiveTaskStatus.pending) break;
          }

          // 2) 保持静默导入开启，通过回调模拟点击「立即导入」应直接推入 ImportPreviewScreen 而非再弹冲突框
          final receiveSection = tester.widget<LanSyncReceiveSection>(
            find.byType(LanSyncReceiveSection),
          );
          final pendingTask =
              controller.tasks.firstWhere((e) => e.transferRequestId == reqId);
          expect(pendingTask.message, '待手动预览导入');
          receiveSection.onImportPendingTask!(pendingTask);
          for (var i = 0; i < 80; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
            await tester.pump(const Duration(milliseconds: 50));
            if (find.byType(ImportPreviewScreen).evaluate().isNotEmpty &&
                find.byType(CircularProgressIndicator).evaluate().isEmpty) {
              break;
            }
          }
          expect(find.byType(ImportPreviewScreen), findsOneWidget);
          expect(find.byType(CircularProgressIndicator), findsNothing);
          expect(find.text('发现同步冲突'), findsNothing);
          expect(tester.takeException(), isNull);

          Navigator.of(
            tester.element(find.byType(ImportPreviewScreen)),
          ).pop();
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 40));
            if (find.byType(ImportPreviewScreen).evaluate().isEmpty &&
                !controller.tasks.any((e) => e.transferRequestId == reqId)) {
              break;
            }
          }
          await tester.runAsync(() => controller.stop());
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 200)),
          );
        }, _DirectHttpOverrides());
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() async {
          if (isar.isOpen) await isar.close(deleteFromDisk: true);
          if (await rootDir.exists()) {
            try {
              await rootDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      }
    });

    testWidgets(
        'R3-3: 360px 窄屏 + 3.0x 字号下 LanReceiveEndpointPanel 地址 Chip 允许换行且无溢出',
        (tester) async {
      final prevOnError = FlutterError.onError;
      final errors = <FlutterErrorDetails>[];
      FlutterError.onError = (details) {
        errors.add(details);
        prevOnError?.call(details);
      };
      addTearDown(() => FlutterError.onError = prevOnError);

      tester.view.physicalSize = const Size(360, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final rootDir = Directory.systemTemp.createTempSync('gh_r3_chip_wrap_');
      late Isar isar;
      await tester.runAsync(() async {
        isar = await _openTestIsar(
          rootDir,
          'r3_chip_wrap_${DateTime.now().microsecondsSinceEpoch}',
        );
      });
      final controller = LanSyncReceiveController(
        isar: isar,
        interfaceLister: () async => [
          _FakeNetworkInterface(
            name: 'wlan0',
            index: 1,
            addresses: [InternetAddress('192.168.100.123')],
          ),
        ],
      );
      await tester.runAsync(() => controller.start(preferredPort: 0));
      addTearDown(() async {
        await tester.runAsync(() async {
          controller.dispose();
          if (isar.isOpen) await isar.close(deleteFromDisk: true);
          if (await rootDir.exists()) await rootDir.delete(recursive: true);
        });
      });

      await tester.pumpWidget(
        MaterialApp(
          builder: (ctx, child) => MediaQuery(
            data: MediaQuery.of(ctx).copyWith(
              textScaler: const TextScaler.linear(3.0),
            ),
            child: child!,
          ),
          home: Scaffold(
            body: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: LanReceiveEndpointPanel(receiveController: controller),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final urlTextFinder = find.textContaining('192.168.100.123');
      expect(urlTextFinder, findsOneWidget);
      final urlText = tester.widget<Text>(urlTextFinder);
      expect(urlText.softWrap, isTrue);
      expect(urlText.maxLines, 3);
      expect(errors, isEmpty);
      expect(tester.takeException(), isNull);
    });
  });

  group('Goal R5 实体墓碑大小写一致与接收同意超时重计时回归', () {
    test(
      'R5-1: 实体墓碑键统一小写归一，混合大小写写入读取清理及增量打包不分裂',
      () async {
        SharedPreferences.setMockInitialValues({});
        final dir = Directory.systemTemp.createTempSync('gh_r5_1_case_');
        final dbA = Directory(p.join(dir.path, 'a'))..createSync();
        final dbB = Directory(p.join(dir.path, 'b'))..createSync();
        final tmp = Directory(p.join(dir.path, 'tmp'))..createSync();
        _mockTempPathProvider(tmp);
        final isarA = await _openTestIsar(dbA, 'r5_1_a');
        final isarB = await _openTestIsar(dbB, 'r5_1_b');
        addTearDown(() async {
          if (isarA.isOpen) await isarA.close(deleteFromDisk: true);
          if (isarB.isOpen) await isarB.close(deleteFromDisk: true);
          if (await dir.exists()) await dir.delete(recursive: true);
        });

        expect(
          LanSyncStoreCodec.entityTombstoneCompositeKey(
            LanSyncEntityTombstoneType.tag,
            '  Tag-UUID-AbC  ',
          ),
          'tag|tag-uuid-abc',
        );
        expect(
          LanSyncStoreCodec.disambiguatedEntityTombstoneKey(
            LanSyncEntityTombstoneType.area,
            'Tag-UUID-AbC|Default',
            '  De_Mirage ',
          ),
          'area|de_mirage|tag-uuid-abc|default',
        );
        expect(
          LanSyncStoreCodec.disambiguatedEntityTombstoneKey(
            LanSyncEntityTombstoneType.impactGroup,
            'GroupKey-1',
            'De_Mirage',
          ),
          startsWith('${LanSyncEntityTombstoneType.impactGroup}|'),
        );

        final store = LanSyncLocalStore();
        final t1 = DateTime.now().millisecondsSinceEpoch;
        final t2 = t1 + 2000;
        await store.upsertEntityTombstones([
          LanSyncEntityTombstoneEntry(
            entityType: LanSyncEntityTombstoneType.tag,
            entityKey: 'UUID-MIXED-1',
            mapName: 'Mirage',
            deletedAt: t1,
          ),
          LanSyncEntityTombstoneEntry(
            entityType: LanSyncEntityTombstoneType.tag,
            entityKey: 'uuid-mixed-1',
            mapName: 'mirage',
            deletedAt: t2,
          ),
        ]);

        final loaded = await store.loadEntityTombstones(
          entityTypes: const [LanSyncEntityTombstoneType.tag],
          entityKeys: const ['Uuid-Mixed-1'],
          mapKeys: const ['Mirage'],
        );
        expect(loaded.length, 1);
        expect(loaded.values.single.deletedAt, t2);

        await store.removeEntityTombstones(
          const [
            (
              entityType: LanSyncEntityTombstoneType.tag,
              entityKey: 'UUID-MIXED-1',
              mapName: 'Mirage',
            ),
          ],
          entityUpdatedAtMsByScopedKey: {'tag|mirage|UUID-MIXED-1': t1},
        );
        expect(
          await store.loadEntityTombstones(
            entityTypes: const [LanSyncEntityTombstoneType.tag],
            entityKeys: const ['uuid-mixed-1'],
          ),
          hasLength(1),
        );
        await store.removeEntityTombstones(
          const [
            (
              entityType: LanSyncEntityTombstoneType.tag,
              entityKey: 'uuid-mixed-1',
              mapName: 'Mirage',
            ),
          ],
          entityUpdatedAtMsByScopedKey: {'tag|mirage|UUID-MIXED-1': t2},
        );
        expect(
          await store.loadEntityTombstones(
            entityTypes: const [LanSyncEntityTombstoneType.tag],
            entityKeys: const ['uuid-mixed-1'],
          ),
          isEmpty,
        );

        final tOld = t1 - 5000;
        await isarA.writeTxn(() async {
          final mA = GameMap(name: 'Mirage', backgroundPath: '');
          await isarA.gameMaps.put(mA);
          await isarA.tags.put(
            Tag(
              tagUuid: 'UPPER-ALIVE-UUID',
              name: 'AliveTag',
              colorValue: 0xFF4CAF50,
              dimension: TagDimension.custom,
              mapId: mA.id,
              updated: DateTime.fromMillisecondsSinceEpoch(tOld),
            ),
          );
        });
        await isarB.writeTxn(() async {
          final mB = GameMap(name: 'Mirage', backgroundPath: '');
          await isarB.gameMaps.put(mB);
          await isarB.tags.put(
            Tag(
              tagUuid: 'CASE-DEL-UUID',
              name: 'ToDeleteTag',
              colorValue: 0xFF2196F3,
              dimension: TagDimension.custom,
              mapId: mB.id,
              updated: DateTime.fromMillisecondsSinceEpoch(tOld),
            ),
          );
        });

        await store.upsertEntityTombstones([
          LanSyncEntityTombstoneEntry(
            entityType: LanSyncEntityTombstoneType.tag,
            entityKey: 'case-del-uuid',
            mapName: 'Mirage',
            deletedAt: t2,
            payload: const {
              'tagUuid': 'CASE-DEL-UUID',
              'tagName': 'ToDeleteTag',
              'dimension': TagDimension.custom,
            },
          ),
        ]);

        final remoteManifestJson =
            (await DataService(isarB).buildLanSyncManifest(
          mapKeys: const {'mirage'},
        ))
                .toManifestJson();
        late IncrementalSyncPayload payload;
        await HttpOverrides.runWithHttpOverrides(() async {
          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          server.listen((req) async {
            await req.drain<void>();
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({'ok': true, ...remoteManifestJson}),
            );
            await req.response.close();
          });
          try {
            payload = await prepareLanIncrementalSyncPayload(
              dataService: DataService(isarA),
              localStore: store,
              sendScope: LanSendScope.all,
              host: '127.0.0.1',
              port: server.port,
              scopeMapKeys: const {'mirage'},
              scopeMapList: const ['Mirage'],
              senderNodeId: 'node-a',
              peerNodeId: 'node-b',
            );
          } finally {
            await server.close(force: true);
          }
        }, _DirectHttpOverrides());
        expect(
          payload.entityTombstones
              .any((e) => e.entityKey.toLowerCase() == 'case-del-uuid'),
          isTrue,
        );

        final pkgPath = p.join(dir.path, 'r5_1_tomb.cs2pkg');
        await packageFilesInIsolate(
          PackageParams(
            exportDirPath: tmp.path,
            zipPath: pkgPath,
            jsonData: jsonEncode({
              'schemaVersion': lanSyncSchemaVersion,
              'packageType': packageTypeLanSync,
              'maps': const [],
              'entityTombstones': [
                {
                  'entityType': LanSyncEntityTombstoneType.tag,
                  'entityKey': 'case-del-uuid',
                  'mapName': 'Mirage',
                  'deletedAt': t2,
                  'payload': const {
                    'tagUuid': 'case-del-uuid',
                    'tagName': 'ToDeleteTag',
                    'dimension': TagDimension.custom,
                  },
                },
              ],
            }),
            filesToCopy: const [],
            schemaVersion: lanSyncSchemaVersion,
            packageType: packageTypeLanSync,
          ),
        );
        final dataServiceB = DataService(isarB);
        final preview = await dataServiceB.previewPackage(
          pkgPath,
          mode: ImportPackageMode.lanSync,
        );
        await dataServiceB.importFromPreview(
          preview!,
          const <String>{},
          mode: ImportPackageMode.lanSync,
        );
        final leftoverTag = await isarB.tags
            .filter()
            .tagUuidEqualTo('CASE-DEL-UUID', caseSensitive: false)
            .findFirst();
        expect(leftoverTag, isNull);
      },
    );

    testWidgets(
      'R5-7: LanSyncScreen 同意请求后按 approvedAt 重计超时窗口，不会临近请求超时即立即过期',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 1800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues({});
        late Directory dir;
        late Isar isar;
        await tester.runAsync(() async {
          dir = Directory.systemTemp.createTempSync('gh_r5_7_timeout_');
          isar = await _openTestIsar(dir, 'r5_7_timeout');
        });
        addTearDown(() async {
          await tester.runAsync(() async {
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
            if (await dir.exists()) await dir.delete(recursive: true);
          });
        });

        await HttpOverrides.runWithHttpOverrides(() async {
          try {
            await tester.pumpWidget(
              ProviderScope(
                overrides: [isarProvider.overrideWithValue(isar)],
                child: MaterialApp(
                  home: LanSyncScreen(
                    incomingRequestTimeout: const Duration(milliseconds: 800),
                    interfaceLister: () async => [
                      _FakeNetworkInterface(
                        name: 'wlan0',
                        index: 3,
                        addresses: [InternetAddress('192.168.50.22')],
                      ),
                    ],
                  ),
                ),
              ),
            );

            for (var i = 0; i < 120; i++) {
              await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 50)),
              );
              await tester.pump(const Duration(milliseconds: 100));
              if (find.byType(LanSyncReceiveSection).evaluate().isNotEmpty &&
                  find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
                final ss = tester.widget<LanSyncSendSection>(
                  find.byType(LanSyncSendSection),
                );
                if (!ss.isLoadingLocal && !ss.isScanningDevices) break;
              }
            }
            final controller = tester
                .widget<LanSyncReceiveSection>(
                  find.byType(LanSyncReceiveSection),
                )
                .receiveController;
            await tester.runAsync(() => controller.start(preferredPort: 0));
            await tester.pump();
            controller.setRequireAuthForUpload(false);
            final port = controller.port!;

            final reqResp = await tester.runAsync(
              () => LanSyncTransferClient.requestTransfer(
                host: '127.0.0.1',
                port: port,
                fileName: 'r5_7_approve_window.cs2pkg',
                sizeBytes: 64,
              ),
            );
            expect(reqResp!.ok, isTrue);
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 300));
            expect(find.text('收到传输请求'), findsOneWidget);

            // 先消耗 350ms（尚未超过 800ms 请求超时），再点击弹窗内同意触发 approveIncomingRequest
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 350)),
            );
            await tester.pump();
            await tester.tap(
              find.descendant(
                of: find.byType(AlertDialog),
                matching: find.text('同意'),
              ),
            );
            await tester.pump();
            for (var i = 0; i < 40; i++) {
              await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 10)),
              );
              await tester.pump(const Duration(milliseconds: 25));
              if (controller.incomingRequests
                      .firstWhere((e) => e.id == reqResp.requestId)
                      .status ==
                  LanIncomingTransferRequestStatus.approved) {
                break;
              }
            }

            final approvedReq = controller.incomingRequests
                .firstWhere((e) => e.id == reqResp.requestId);
            expect(
              approvedReq.status,
              LanIncomingTransferRequestStatus.approved,
            );
            expect(approvedReq.approvedAt, isNotNull);
            expect(
              approvedReq.approvedAt!
                  .difference(approvedReq.requestedAt)
                  .inMilliseconds,
              greaterThanOrEqualTo(250),
            );

            // 再等 500ms：距 requestedAt 已超过 800ms，但距 approvedAt 不足 800ms，强制触发超时检查后仍保持 approved
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 500)),
            );
            await tester.pump(const Duration(milliseconds: 900));
            final stillApproved = controller.incomingRequests
                .firstWhere((e) => e.id == reqResp.requestId);
            expect(
              stillApproved.status,
              LanIncomingTransferRequestStatus.approved,
            );

            // 再等 400ms：距 approvedAt 超过 800ms，触发超时检查后转为 expired 且写明原因
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 400)),
            );
            await tester.pump(const Duration(milliseconds: 900));
            final expiredReq = controller.incomingRequests
                .firstWhere((e) => e.id == reqResp.requestId);
            expect(expiredReq.status, LanIncomingTransferRequestStatus.expired);
            expect(expiredReq.message, '已同意但超时未开始上传');
            await tester.runAsync(() => controller.stop());
          } finally {
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump(const Duration(seconds: 2));
          }
        }, _DirectHttpOverrides());
      },
    );

    testWidgets(
      'R6-2: LanSyncReceiveController 从 uploading 回退 approved 时刷新 approvedAt，不被立即判超时',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 1800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues({});
        late Directory dir;
        late Isar isar;
        await tester.runAsync(() async {
          dir = Directory.systemTemp.createTempSync('gh_r6_2_reapprove_');
          isar = await _openTestIsar(dir, 'r6_2_reapprove');
        });
        addTearDown(() async {
          await tester.runAsync(() async {
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
            if (await dir.exists()) await dir.delete(recursive: true);
          });
        });

        await HttpOverrides.runWithHttpOverrides(() async {
          try {
            await tester.pumpWidget(
              ProviderScope(
                overrides: [isarProvider.overrideWithValue(isar)],
                child: MaterialApp(
                  home: LanSyncScreen(
                    incomingRequestTimeout: const Duration(milliseconds: 800),
                    interfaceLister: () async => [
                      _FakeNetworkInterface(
                        name: 'wlan0',
                        index: 4,
                        addresses: [InternetAddress('192.168.50.33')],
                      ),
                    ],
                  ),
                ),
              ),
            );

            for (var i = 0; i < 120; i++) {
              await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 50)),
              );
              await tester.pump(const Duration(milliseconds: 100));
              if (find.byType(LanSyncReceiveSection).evaluate().isNotEmpty &&
                  find.byType(LanSyncSendSection).evaluate().isNotEmpty) {
                final ss = tester.widget<LanSyncSendSection>(
                  find.byType(LanSyncSendSection),
                );
                if (!ss.isLoadingLocal && !ss.isScanningDevices) break;
              }
            }
            final controller = tester
                .widget<LanSyncReceiveSection>(
                  find.byType(LanSyncReceiveSection),
                )
                .receiveController;
            await tester.runAsync(() => controller.start(preferredPort: 0));
            await tester.pump();
            controller.setRequireAuthForUpload(false);
            final port = controller.port!;

            final reqResp = await tester.runAsync(
              () => LanSyncTransferClient.requestTransfer(
                host: '127.0.0.1',
                port: port,
                fileName: 'r6_2_reapprove.cs2pkg',
                sizeBytes: 64,
              ),
            );
            expect(reqResp!.ok, isTrue);
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 300));
            await tester.tap(
              find.descendant(
                of: find.byType(AlertDialog),
                matching: find.text('同意'),
              ),
            );
            await tester.pump();
            for (var i = 0; i < 40; i++) {
              await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 10)),
              );
              await tester.pump(const Duration(milliseconds: 25));
              if (controller.incomingRequests
                      .firstWhere((e) => e.id == reqResp.requestId)
                      .status ==
                  LanIncomingTransferRequestStatus.approved) {
                break;
              }
            }
            final firstApprovedAt = controller.incomingRequests
                .firstWhere((e) => e.id == reqResp.requestId)
                .approvedAt!;

            await controller.markIncomingRequestStatus(
              reqResp.requestId,
              LanIncomingTransferRequestStatus.uploading,
            );
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 900)),
            );
            await controller.markIncomingRequestStatus(
              reqResp.requestId,
              LanIncomingTransferRequestStatus.approved,
              message: '接收流异常',
            );
            // 此时距离初次 approvedAt 已超过 800ms，触发定时检查应保持新 window 且保留异常提示
            await tester.pump(const Duration(milliseconds: 300));
            final recovered = controller.incomingRequests
                .firstWhere((e) => e.id == reqResp.requestId);
            expect(recovered.status, LanIncomingTransferRequestStatus.approved);
            expect(recovered.message, '接收流异常');
            expect(
              recovered.approvedAt!.isAfter(firstApprovedAt),
              isTrue,
            );

            await tester.runAsync(() => controller.stop());
          } finally {
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump(const Duration(seconds: 2));
          }
        }, _DirectHttpOverrides());
      },
    );

    test(
      'R6-3: LanSyncTombstoneBaselineStore 兼容历史同图大小写重复键并严格清理保单调',
      () async {
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        final newerMs = nowMs + 2000;
        final olderMs = nowMs + 1000;
        final legacyDupJson = jsonEncode({
          'tag|tag-case-1': LanSyncEntityTombstoneEntry(
            entityType: LanSyncEntityTombstoneType.tag,
            entityKey: 'tag-case-1',
            mapName: 'Mirage',
            deletedAt: newerMs,
          ).toJson(),
          'tag|DE_MIRAGE|TAG-CASE-1': LanSyncEntityTombstoneEntry(
            entityType: LanSyncEntityTombstoneType.tag,
            entityKey: 'TAG-CASE-1',
            mapName: 'mirage',
            deletedAt: olderMs,
          ).toJson(),
        });
        SharedPreferences.setMockInitialValues({
          'lan_sync_entity_tombstones_v1': legacyDupJson,
        });

        final store = LanSyncLocalStore();
        final loaded = await store.loadEntityTombstones(
          entityTypes: const [LanSyncEntityTombstoneType.tag],
          entityKeys: const ['Tag-Case-1'],
          mapKeys: const ['Mirage'],
        );
        expect(loaded.length, 1);
        expect(loaded.keys.single, 'tag|tag-case-1');
        expect(loaded.values.single.deletedAt, newerMs);

        await store.upsertEntityTombstones([
          LanSyncEntityTombstoneEntry(
            entityType: LanSyncEntityTombstoneType.tag,
            entityKey: 'Tag-Case-1',
            mapName: 'Mirage',
            deletedAt: nowMs + 1500,
          ),
        ]);
        final prefs = await SharedPreferences.getInstance();
        final afterOlderRaw = jsonDecode(
          prefs.getString('lan_sync_entity_tombstones_v1')!,
        ) as Map<String, dynamic>;
        expect(afterOlderRaw.keys.toList(), ['tag|tag-case-1']);
        expect((afterOlderRaw['tag|tag-case-1'] as Map)['deletedAt'], newerMs);

        final newestMs = nowMs + 3000;
        await store.upsertEntityTombstones([
          LanSyncEntityTombstoneEntry(
            entityType: LanSyncEntityTombstoneType.tag,
            entityKey: 'Tag-Case-1',
            mapName: 'Mirage',
            deletedAt: newestMs,
          ),
        ]);
        final afterNewer = await store.loadEntityTombstones(
          entityTypes: const [LanSyncEntityTombstoneType.tag],
          entityKeys: const ['tag-case-1'],
          mapKeys: const ['Mirage'],
        );
        expect(afterNewer.length, 1);
        expect(afterNewer.values.single.deletedAt, newestMs);
      },
    );

    testWidgets(
      'R6-6: 320x568 与 3.0x 字号下 LanSyncGrenadePickerScreen 全页与底栏无溢出',
      (tester) async {
        tester.view.physicalSize = const Size(320, 568);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        late Directory tempDir;
        late Isar isar;
        late List<Grenade> grenades;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r6_6_picker_');
          isar = await _openTestIsar(tempDir, 'r6_6_picker');
          final map = GameMap(name: 'Mirage', backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          final list = <Grenade>[
            for (var i = 0; i < 4; i++)
              Grenade(
                uniqueId: 'r6-6-g$i',
                title: 'R6极端字号测试道具标题_第$i号',
                type: GrenadeType.smoke,
                team: TeamType.t,
                xRatio: 0.3,
                yRatio: 0.4,
              ),
          ];
          await isar.writeTxn(() async {
            await isar.gameMaps.put(map);
            await isar.mapLayers.put(layer);
            layer.map.value = map;
            await layer.map.save();
            map.layers.add(layer);
            await map.layers.save();
            await isar.grenades.putAll(list);
            for (final g in list) {
              g.layer.value = layer;
              await g.layer.save();
            }
          });
          grenades = list;
        });
        addTearDown(() async {
          await tester.runAsync(() async {
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
            if (await tempDir.exists()) await tempDir.delete(recursive: true);
          });
        });

        final flutterErrors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          flutterErrors.add(details);
        };
        try {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                builder: (ctx, child) => MediaQuery(
                  data: MediaQuery.of(ctx).copyWith(
                    size: const Size(320, 568),
                    textScaler: const TextScaler.linear(3.0),
                  ),
                  child: child!,
                ),
                home: LanSyncGrenadePickerScreen(
                  grenades: grenades,
                  initialSelectedIds: {grenades.first.id},
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(find.byType(LanSyncGrenadePickerScreen), findsOneWidget);
          expect(flutterErrors, isEmpty);
          expect(tester.takeException(), isNull);
        } finally {
          FlutterError.onError = prevOnError;
        }
      },
    );

    testWidgets(
      'R14-4 SelectableGrenadeListItem 在 320x568 padded 3.0x 含爆点与穿线徽章时标题不被挤成省略号',
      (tester) async {
        tester.view.physicalSize = const Size(320, 568);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        late Directory tempDir;
        late Isar isar;
        late Grenade impactGrenade;
        late Grenade wallbangGrenade;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r14_4_');
          isar = await _openTestIsar(tempDir, 'r14_4');
          final map = GameMap(name: 'Mirage', backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          impactGrenade = Grenade(
            title: 'A1过点常规烟雾教学',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.3,
            yRatio: 0.4,
          )
            ..impactXRatio = 0.5
            ..impactYRatio = 0.5;
          wallbangGrenade = Grenade(
            title: 'VIP木门穿透点位教学',
            type: GrenadeType.wallbang,
            team: TeamType.ct,
            xRatio: 0.4,
            yRatio: 0.4,
          )
            ..impactXRatio = 0.6
            ..impactYRatio = 0.6;
          await isar.writeTxn(() async {
            await isar.gameMaps.put(map);
            await isar.mapLayers.put(layer);
            layer.map.value = map;
            await layer.map.save();
            map.layers.add(layer);
            await map.layers.save();
            await isar.grenades.putAll([impactGrenade, wallbangGrenade]);
            impactGrenade.layer.value = layer;
            wallbangGrenade.layer.value = layer;
            await impactGrenade.layer.save();
            await wallbangGrenade.layer.save();
          });
        });
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(() async {
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
            if (await tempDir.exists()) await tempDir.delete(recursive: true);
          });
        });

        final flutterErrors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          flutterErrors.add(details);
        };
        try {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                theme: ThemeData.dark(useMaterial3: true).copyWith(
                  materialTapTargetSize: MaterialTapTargetSize.padded,
                ),
                builder: (ctx, child) => MediaQuery(
                  data: MediaQuery.of(ctx).copyWith(
                    size: const Size(320, 568),
                    textScaler: const TextScaler.linear(3.0),
                  ),
                  child: child!,
                ),
                home: Scaffold(
                  body: ListView(
                    padding: const EdgeInsets.all(8),
                    children: [
                      SelectableGrenadeListItem(
                        grenade: impactGrenade,
                        selected: true,
                        onChanged: (_) {},
                        onPreview: () {},
                      ),
                      SelectableGrenadeListItem(
                        grenade: wallbangGrenade,
                        selected: false,
                        onChanged: (_) {},
                        onPreview: () {},
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();

          expect(find.text('爆点'), findsOneWidget);
          expect(find.text('穿线'), findsOneWidget);
          expect(
            tester.getRect(find.text('A1过点常规烟雾教学')).width,
            greaterThanOrEqualTo(100.0),
          );
          expect(
            tester.getRect(find.text('VIP木门穿透点位教学')).width,
            greaterThanOrEqualTo(100.0),
          );
          expect(flutterErrors, isEmpty);
          expect(tester.takeException(), isNull);
        } finally {
          FlutterError.onError = prevOnError;
        }
      },
    );

    testWidgets(
      'R14-5 LanSyncGrenadePickerScreen 与 GrenadeSelectDeleteScreen 在 320x568 padded 3.0x 全选态下标题宽度充足且可取消全选',
      (tester) async {
        tester.view.physicalSize = const Size(320, 568);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        late Directory tempDir;
        late Isar isar;
        late List<Grenade> grenades;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r14_5_');
          isar = await _openTestIsar(tempDir, 'r14_5');
          final map = GameMap(name: 'Mirage', backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          grenades = [
            Grenade(
              uniqueId: 'r14-5-g1',
              title: '全选标题宽度测试道具',
              type: GrenadeType.smoke,
              team: TeamType.t,
              xRatio: 0.3,
              yRatio: 0.4,
            ),
          ];
          await isar.writeTxn(() async {
            await isar.gameMaps.put(map);
            await isar.mapLayers.put(layer);
            layer.map.value = map;
            await layer.map.save();
            map.layers.add(layer);
            await map.layers.save();
            await isar.grenades.putAll(grenades);
            grenades.first.layer.value = layer;
            await grenades.first.layer.save();
          });
        });
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(() async {
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
            if (await tempDir.exists()) await tempDir.delete(recursive: true);
          });
        });

        final flutterErrors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          flutterErrors.add(details);
        };
        try {
          // 1) LanSyncGrenadePickerScreen 初始全选态
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                theme: ThemeData.dark(useMaterial3: true).copyWith(
                  materialTapTargetSize: MaterialTapTargetSize.padded,
                ),
                builder: (ctx, child) => MediaQuery(
                  data: MediaQuery.of(ctx).copyWith(
                    size: const Size(320, 568),
                    textScaler: const TextScaler.linear(3.0),
                  ),
                  child: child!,
                ),
                home: LanSyncGrenadePickerScreen(
                  grenades: grenades,
                  initialSelectedIds: {grenades.first.id},
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          expect(
            tester.getRect(find.text('选择道具')).width,
            greaterThanOrEqualTo(100.0),
          );
          expect(find.byTooltip('取消全选'), findsOneWidget);
          await tester.tap(find.byTooltip('取消全选'));
          await tester.pump();
          expect(find.byTooltip('全选'), findsOneWidget);

          // 2) GrenadeSelectDeleteScreen 点击全选切入取消全选态
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                theme: ThemeData.dark(useMaterial3: true).copyWith(
                  materialTapTargetSize: MaterialTapTargetSize.padded,
                ),
                builder: (ctx, child) => MediaQuery(
                  data: MediaQuery.of(ctx).copyWith(
                    size: const Size(320, 568),
                    textScaler: const TextScaler.linear(3.0),
                  ),
                  child: child!,
                ),
                home: const GrenadeSelectDeleteScreen(),
              ),
            ),
          );
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)),
            );
            await tester.pump(const Duration(milliseconds: 20));
            if (find.byType(DropdownButton<GameMap>).evaluate().isNotEmpty) {
              final dd = tester.widget<DropdownButton<GameMap>>(
                find.byType(DropdownButton<GameMap>),
              );
              if (dd.items != null && dd.items!.isNotEmpty) break;
            }
          }
          await tester.tap(find.byType(DropdownButton<GameMap>));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          await tester.tap(find.text('Mirage').last);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)),
            );
            await tester.pump(const Duration(milliseconds: 20));
            if (find.byTooltip('全选').evaluate().isNotEmpty) break;
          }
          await tester.tap(find.byTooltip('全选'));
          await tester.pump();

          expect(
            tester.getRect(find.text('选择删除道具')).width,
            greaterThanOrEqualTo(120.0),
          );
          expect(find.byTooltip('取消全选'), findsOneWidget);
          await tester.tap(find.byTooltip('取消全选'));
          await tester.pump();
          expect(find.byTooltip('全选'), findsOneWidget);

          expect(flutterErrors, isEmpty);
          expect(tester.takeException(), isNull);
        } finally {
          FlutterError.onError = prevOnError;
        }
      },
    );
  });
}

class _R2GatedPrefsStore extends InMemorySharedPreferencesStore {
  Future<void> Function()? onGetAll;
  bool _gatedOnce = false;

  _R2GatedPrefsStore(super.data) : super.withData();

  @override
  Future<Map<String, Object>> getAllWithParameters(
    GetAllParameters parameters,
  ) async {
    if (!_gatedOnce && onGetAll != null) {
      _gatedOnce = true;
      await onGetAll!();
    }
    return super.getAllWithParameters(parameters);
  }
}

class _FakeInterfaceAddress implements InterfaceAddress {
  final InternetAddress _inner;

  _FakeInterfaceAddress(this._inner);

  @override
  int get prefixLength => _inner.type == InternetAddressType.IPv4 ? 24 : 64;

  @override
  InternetAddress? get broadcast => null;

  @override
  String get address => _inner.address;

  @override
  String get host => _inner.host;

  @override
  bool get isLinkLocal => _inner.isLinkLocal;

  @override
  bool get isLoopback => _inner.isLoopback;

  @override
  bool get isMulticast => _inner.isMulticast;

  @override
  Uint8List get rawAddress => _inner.rawAddress;

  @override
  Future<InternetAddress> reverse() => _inner.reverse();

  @override
  InternetAddressType get type => _inner.type;
}

class _FakeNetworkInterface implements NetworkInterface {
  @override
  final String name;
  @override
  final int index;
  @override
  final List<InterfaceAddress> addresses;

  _FakeNetworkInterface({
    required this.name,
    required this.index,
    required List<InternetAddress> addresses,
  }) : addresses =
            addresses.map(_FakeInterfaceAddress.new).toList(growable: false);
}

class _CountingRouterDelegate extends _RaceDisposingRouterDelegate {
  int progressUpdateCount = 0;
  int lastBytesReceived = 0;

  _CountingRouterDelegate(super.isar);

  @override
  void updateTask(
    String taskId, {
    LanReceiveTaskStatus? status,
    String? message,
    bool clearMessage = false,
    int? sizeBytes,
    int? bytesReceived,
  }) {
    if (status == null && bytesReceived != null) {
      progressUpdateCount++;
      lastBytesReceived = bytesReceived;
    }
    super.updateTask(
      taskId,
      status: status,
      message: message,
      clearMessage: clearMessage,
      sizeBytes: sizeBytes,
      bytesReceived: bytesReceived,
    );
  }
}

class _RaceDisposingRouterDelegate implements LanReceiveRouterDelegate {
  @override
  final Isar isar;
  @override
  bool isRunning = true;
  bool _disposedFlag = false;
  int _disposeAfterChecks = 0;
  int _isDisposedCheckCount = 0;
  int? boundPort;
  bool disposeOnUpdateIncoming = false;
  bool stopOnUpdateIncoming = false;
  bool rejectOnUpdateIncoming = false;
  bool disposeOnUpdateTask = false;
  String? rejectRequestIdOnUpdateTask;
  String? evictRequestIdOnUpdateTask;
  String? expectedPairCode;
  int clearPairCodeCount = 0;
  int prependIncomingRequestCount = 0;
  final Map<String, String> savedTrustedPeerSecrets = {};
  final Map<String, LanIncomingTransferRequest> requests = {};
  final List<String> createdTaskFilePaths = [];
  final List<String> createdTaskIds = [];
  final Map<String, LanReceiveTaskStatus> taskStatusById = {};
  final Map<String, String?> taskMessageById = {};
  final List<String> reportedErrors = [];

  _RaceDisposingRouterDelegate(this.isar);

  set isDisposed(bool value) {
    _disposedFlag = value;
    _disposeAfterChecks = 0;
    _isDisposedCheckCount = 0;
  }

  void resetIsDisposedCheckSchedule({required int checksBeforeDispose}) {
    _disposedFlag = false;
    _disposeAfterChecks = checksBeforeDispose;
    _isDisposedCheckCount = 0;
  }

  @override
  bool get isDisposed {
    if (_disposeAfterChecks > 0) {
      _isDisposedCheckCount++;
      if (_isDisposedCheckCount >= _disposeAfterChecks) {
        _disposedFlag = true;
        _disposeAfterChecks = 0;
      }
    }
    return _disposedFlag;
  }

  @override
  int? get port => boundPort;

  @override
  String get localNodeId => 'race-node';

  @override
  String get localDeviceName => 'RaceDevice';

  @override
  bool get requireAuthForUpload => false;

  @override
  Map<String, String> get trustedPeerSecrets => savedTrustedPeerSecrets;

  @override
  bool verifyPairCode(String code) =>
      expectedPairCode != null && code == expectedPairCode;

  @override
  void clearPairCode() {
    clearPairCodeCount++;
  }

  @override
  void saveTrustedPeerSecret(String peerId, String secret) {
    savedTrustedPeerSecrets[peerId] = secret;
  }

  @override
  LanIncomingTransferRequest? findIncomingRequest(String id) => requests[id];

  @override
  void prependIncomingRequest(LanIncomingTransferRequest incoming) {
    prependIncomingRequestCount++;
    requests[incoming.id] = incoming;
  }

  @override
  void updateIncomingRequest(
    String requestId,
    LanIncomingTransferRequestStatus status, {
    String? message,
    bool clearMessage = false,
    bool clearImportSummary = false,
  }) {
    final existing = requests[requestId];
    if (existing != null) {
      requests[requestId] = existing.copyWith(status: status, message: message);
    }
    if (disposeOnUpdateIncoming) {
      isDisposed = true;
    }
    if (stopOnUpdateIncoming) {
      isRunning = false;
    }
    if (rejectOnUpdateIncoming && existing != null) {
      requests[requestId] = existing.copyWith(
        status: LanIncomingTransferRequestStatus.rejected,
        message: '请求已拒绝',
      );
    }
  }

  @override
  void prependTask(LanReceivedPackageTask task) {
    createdTaskFilePaths.add(task.filePath);
    createdTaskIds.add(task.id);
    taskStatusById[task.id] = task.status;
    taskMessageById[task.id] = task.message;
  }

  @override
  void updateTask(
    String taskId, {
    LanReceiveTaskStatus? status,
    String? message,
    bool clearMessage = false,
    int? sizeBytes,
    int? bytesReceived,
  }) {
    if (status != null) {
      taskStatusById[taskId] = status;
    }
    if (clearMessage) {
      taskMessageById[taskId] = null;
    } else if (message != null) {
      taskMessageById[taskId] = message;
    }
    if (rejectRequestIdOnUpdateTask != null) {
      final id = rejectRequestIdOnUpdateTask!;
      final req = requests[id];
      if (req != null) {
        requests[id] = req.copyWith(
          status: LanIncomingTransferRequestStatus.rejected,
          message: '上传期间已拒绝',
        );
      }
    }
    if (evictRequestIdOnUpdateTask != null) {
      requests.remove(evictRequestIdOnUpdateTask);
    }
    if (disposeOnUpdateTask) {
      isDisposed = true;
    }
  }

  @override
  void reportRequestError(String message) {
    reportedErrors.add(message);
  }
}

class _CallbackNavigatorObserver extends NavigatorObserver {
  final void Function(Route<dynamic> route) onPushed;

  _CallbackNavigatorObserver({required this.onPushed});

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPush(route, previousRoute);
    onPushed(route);
  }
}
