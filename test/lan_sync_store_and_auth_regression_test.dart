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
import 'package:grenade_helper/screens/import_preview/import_preview_items.dart';
import 'package:grenade_helper/screens/import_preview_screen.dart';
import 'package:grenade_helper/screens/lan_sync/lan_sync_grenade_picker_screen.dart';
import 'package:grenade_helper/screens/lan_sync/lan_sync_receive_sections.dart';
import 'package:grenade_helper/screens/lan_sync/lan_sync_send_sections.dart';
import 'package:grenade_helper/screens/lan_sync/lan_sync_shared.dart';
import 'package:grenade_helper/screens/lan_sync_screen.dart';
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
import 'package:grenade_helper/services/lan_sync/lan_sync_local_store.dart';
import 'package:grenade_helper/services/lan_sync/lan_sync_receive_controller.dart';
import 'package:grenade_helper/services/lan_sync/lan_sync_transfer_client.dart';
import 'package:grenade_helper/services/lan_sync/receive/lan_receive_request_router.dart';
import 'package:grenade_helper/services/lan_sync/receive/lan_receive_signature_verifier.dart';
import 'package:grenade_helper/services/map_management_service.dart';
import 'package:grenade_helper/services/tag/system_tag_ensurer.dart';
import 'package:grenade_helper/services/tag_service.dart';
import 'package:grenade_helper/services/update_service.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

class _DirectHttpOverrides extends HttpOverrides {}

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
            child: const MaterialApp(home: LanSyncScreen()),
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
            child: const MaterialApp(home: LanSyncScreen()),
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

        for (var i = 0; i < 160 && !uploadedDone.isCompleted; i++) {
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
          child: const MaterialApp(home: LanSyncScreen()),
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
            child: const MaterialApp(home: LanSyncScreen()),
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

        for (var i = 0; i < 160 && !uploadedDone.isCompleted; i++) {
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
            child: const MaterialApp(home: LanSyncScreen()),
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

        for (var i = 0; i < 160 && !uploadedDone.isCompleted; i++) {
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
            child: const MaterialApp(home: LanSyncScreen()),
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
            child: const MaterialApp(home: LanSyncScreen()),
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
            child: const MaterialApp(home: LanSyncScreen()),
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
            child: const MaterialApp(home: LanSyncScreen()),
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

        for (var i = 0; i < 160 && !uploadedDone.isCompleted; i++) {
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
            child: const MaterialApp(home: LanSyncScreen()),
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

        for (var i = 0; i < 160 && !uploadedDone.isCompleted; i++) {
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
            child: const MaterialApp(home: LanSyncScreen()),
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
    testWidgets('收藏夹纯删后重建同序与异序同名夹增量同步下发墓碑与实体载荷且第二次单次收敛', (tester) async {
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
                child: const MaterialApp(home: LanSyncScreen()),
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

    testWidgets('收藏夹 B->C 改名同时重建 B 增量同步下发完整链并单次收敛，下游断链时精确拦截', (tester) async {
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
                child: const MaterialApp(home: LanSyncScreen()),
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

    testWidgets('ImpactGroup、系统标签与默认区域删后重导入重建同键实体增量同步清理接收端黑名单并单次收敛',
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
                child: const MaterialApp(home: LanSyncScreen()),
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
                child: const MaterialApp(home: LanSyncScreen()),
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
                child: const MaterialApp(home: LanSyncScreen()),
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
                child: const MaterialApp(home: LanSyncScreen()),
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
                child: const MaterialApp(home: LanSyncScreen()),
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

    testWidgets('LanSyncScreen 轮询遇单次网络异常自愈成功，遇 expired 或 404 立即终止解锁发送界面',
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
                child: const MaterialApp(home: LanSyncScreen()),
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
            for (var i = 0; i < 120; i++) {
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
            for (var i = 0; i < 120; i++) {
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
  });
}

class _RaceDisposingRouterDelegate implements LanReceiveRouterDelegate {
  @override
  final Isar isar;
  bool _disposedFlag = false;
  int _disposeAfterChecks = 0;
  int _isDisposedCheckCount = 0;
  int? boundPort;
  bool disposeOnUpdateIncoming = false;
  bool disposeOnUpdateTask = false;
  final Map<String, LanIncomingTransferRequest> requests = {};
  final List<String> createdTaskFilePaths = [];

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
  Map<String, String> get trustedPeerSecrets => const {};

  @override
  bool verifyPairCode(String code) => false;

  @override
  void clearPairCode() {}

  @override
  void saveTrustedPeerSecret(String peerId, String secret) {}

  @override
  LanIncomingTransferRequest? findIncomingRequest(String id) => requests[id];

  @override
  void prependIncomingRequest(LanIncomingTransferRequest incoming) {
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
  }

  @override
  void prependTask(LanReceivedPackageTask task) {
    createdTaskFilePaths.add(task.filePath);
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
    if (disposeOnUpdateTask) {
      isDisposed = true;
    }
  }

  @override
  void reportRequestError(String message) {}
}
