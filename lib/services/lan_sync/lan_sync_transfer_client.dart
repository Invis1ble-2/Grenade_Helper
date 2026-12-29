import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'lan_sync_auth.dart';
import 'store/lan_sync_store_codec.dart';

/// 同步包上传响应
class LanSyncTransferResponse {
  final int statusCode;
  final String body;

  const LanSyncTransferResponse({
    required this.statusCode,
    required this.body,
  });

  bool get isSuccess => statusCode >= 200 && statusCode < 300;
}

/// 配对请求响应
class LanSyncPairResponse {
  final bool ok;
  final int statusCode;
  final String body;
  final String peerId;
  final String sharedSecret;
  final String remoteDeviceId;
  final String remoteDeviceName;

  const LanSyncPairResponse({
    required this.ok,
    required this.statusCode,
    required this.body,
    this.peerId = '',
    this.sharedSecret = '',
    this.remoteDeviceId = '',
    this.remoteDeviceName = '',
  });
}

/// 传输申请与状态查询响应
class LanSyncTransferRequestResponse {
  final bool ok;
  final int statusCode;
  final String body;
  final String requestId;
  final String status;
  final String? message;
  final String syncMode;
  final String scopeType;
  final List<String> scopeMapKeys;
  final String syncEnvelopeId;
  final Map<String, dynamic>? importSummary;

  const LanSyncTransferRequestResponse({
    required this.ok,
    required this.statusCode,
    required this.body,
    this.requestId = '',
    this.status = '',
    this.message,
    this.syncMode = '',
    this.scopeType = '',
    this.scopeMapKeys = const [],
    this.syncEnvelopeId = '',
    this.importSummary,
  });
}

/// 远端同步清单条目摘要
class LanSyncRemoteManifestItem {
  final String digest;
  final int updatedAtMs;
  final String mapName;
  final Map<String, dynamic>? meta;

  const LanSyncRemoteManifestItem({
    required this.digest,
    required this.updatedAtMs,
    required this.mapName,
    this.meta,
  });
}

/// 远端增量清单响应
class LanSyncRemoteManifestResponse {
  final bool ok;
  final int statusCode;
  final String body;
  final int manifestSchemaVersion;
  final int generatedAtMs;
  final Map<String, LanSyncRemoteManifestItem> grenades;
  final Map<String, LanSyncRemoteManifestItem> tags;
  final Map<String, LanSyncRemoteManifestItem> areas;
  final Map<String, LanSyncRemoteManifestItem> maps;
  final Map<String, LanSyncRemoteManifestItem> favoriteFolders;
  final Map<String, LanSyncRemoteManifestItem> impactGroups;

  const LanSyncRemoteManifestResponse({
    required this.ok,
    required this.statusCode,
    required this.body,
    this.manifestSchemaVersion = 0,
    this.generatedAtMs = 0,
    this.grenades = const {},
    this.tags = const {},
    this.areas = const {},
    this.maps = const {},
    this.favoriteFolders = const {},
    this.impactGroups = const {},
  });
}

/// 局域网传输取消令牌
class LanSyncCancelToken {
  bool _isCancelled = false;
  final List<void Function()> _listeners = [];

  bool get isCancelled => _isCancelled;

  void cancel() {
    if (_isCancelled) return;
    _isCancelled = true;
    final callbacks = List<void Function()>.from(_listeners);
    _listeners.clear();
    for (final cb in callbacks) {
      try {
        cb();
      } catch (_) {}
    }
  }

  void _addListener(void Function() listener) {
    if (_isCancelled) {
      listener();
      return;
    }
    _listeners.add(listener);
  }

  void _removeListener(void Function() listener) {
    _listeners.remove(listener);
  }
}

/// 局域网同步 HTTP 客户端
class LanSyncTransferClient {
  static const String pairPath = LanSyncProtocol.pairPath;
  static const String transferRequestPath = LanSyncProtocol.transferRequestPath;
  static const String transferRequestStatusPath =
      LanSyncProtocol.transferRequestStatusPath;
  static const String transferManifestPath =
      LanSyncProtocol.transferManifestPath;
  static const String uploadPath = LanSyncProtocol.uploadPath;
  static const Duration _connectTimeout = Duration(seconds: 10);
  static const Duration _idleTimeout = Duration(seconds: 15);
  static const Duration _controlTimeout = Duration(seconds: 15);
  static const Duration _manifestTimeout = Duration(seconds: 30);
  static const Duration _uploadResponseTimeout = Duration(minutes: 2);

  static Future<T> _withClient<T>(
    Future<T> Function(HttpClient client) action,
  ) async {
    final client = HttpClient()
      ..connectionTimeout = _connectTimeout
      ..idleTimeout = _idleTimeout;
    try {
      return await action(client);
    } finally {
      client.close(force: true);
    }
  }

  static Future<(int statusCode, String body)> _closeAndReadUtf8Body(
    HttpClientRequest request, {
    Duration closeTimeout = _controlTimeout,
    Duration bodyTimeout = _controlTimeout,
  }) async {
    final response = await request.close().timeout(closeTimeout);
    final body = await utf8.decoder.bind(response).join().timeout(bodyTimeout);
    return (response.statusCode, body);
  }

  static Future<(int statusCode, String body)> _postJson(
    HttpClient client,
    Uri uri,
    Map<String, dynamic> payload, {
    Duration timeout = _controlTimeout,
  }) async {
    final request = await client.postUrl(uri).timeout(timeout);
    request.headers.contentType = ContentType.json;
    request.write(jsonEncode(payload));
    return _closeAndReadUtf8Body(
      request,
      closeTimeout: timeout,
      bodyTimeout: timeout,
    );
  }

  static List<String> _normalizeStringList(Iterable<Object?> items) {
    return items
        .map((e) => '$e'.trim())
        .where((e) => e.isNotEmpty)
        .toList(growable: false);
  }

  static List<String> _readStringListSafe(Object? raw) {
    if (raw is! List) return const [];
    return _normalizeStringList(raw.whereType<String>());
  }

  static Map<String, dynamic>? _toStringKeyMapOrNull(Object? raw) {
    if (raw is! Map) return null;
    return LanSyncStoreCodec.toStringKeyMap(raw);
  }

  static LanSyncTransferRequestResponse _decodeTransferRequestResponse(
    int statusCode,
    String body,
  ) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map) {
        return LanSyncTransferRequestResponse(
          ok: (decoded['ok'] == true) && statusCode >= 200 && statusCode < 300,
          statusCode: statusCode,
          body: body,
          requestId: LanSyncStoreCodec.readTrimmedString(decoded['requestId']),
          status: LanSyncStoreCodec.readTrimmedString(decoded['status']),
          message: LanSyncStoreCodec.readStringOrNull(decoded['message']),
          syncMode: LanSyncStoreCodec.readTrimmedString(decoded['syncMode']),
          scopeType: LanSyncStoreCodec.readTrimmedString(decoded['scopeType']),
          scopeMapKeys: _readStringListSafe(decoded['scopeMapKeys']),
          syncEnvelopeId:
              LanSyncStoreCodec.readTrimmedString(decoded['syncEnvelopeId']),
          importSummary: _toStringKeyMapOrNull(decoded['importSummary']),
        );
      }
    } catch (_) {}
    return LanSyncTransferRequestResponse(
      ok: false,
      statusCode: statusCode,
      body: body,
    );
  }

  static Future<LanSyncPairResponse> pairRequest({
    required String host,
    required int port,
    required String pairCode,
    required String localPeerId,
    required String localDeviceName,
    String path = pairPath,
  }) {
    final uri = Uri(scheme: 'http', host: host, port: port, path: path);
    return _withClient((client) async {
      final (statusCode, body) = await _postJson(client, uri, {
        'pairCode': pairCode,
        'peerId': localPeerId,
        'deviceName': localDeviceName,
      });
      if (statusCode < 200 || statusCode >= 300) {
        return LanSyncPairResponse(
          ok: false,
          statusCode: statusCode,
          body: body,
        );
      }
      try {
        final map = jsonDecode(body);
        if (map is Map) {
          return LanSyncPairResponse(
            ok: true,
            statusCode: statusCode,
            body: body,
            peerId: LanSyncStoreCodec.readTrimmedString(map['peerId']),
            sharedSecret:
                LanSyncStoreCodec.readTrimmedString(map['sharedSecret']),
            remoteDeviceId:
                LanSyncStoreCodec.readTrimmedString(map['remoteDeviceId']),
            remoteDeviceName:
                LanSyncStoreCodec.readTrimmedString(map['remoteDeviceName']),
          );
        }
      } catch (_) {}
      return LanSyncPairResponse(
        ok: false,
        statusCode: statusCode,
        body: body,
      );
    });
  }

  static Future<LanSyncTransferResponse> sendPackage({
    required String host,
    required int port,
    required String filePath,
    String path = uploadPath,
    String? peerId,
    String? sharedSecret,
    String? transferRequestId,
    void Function(int sentBytes, int totalBytes)? onSendProgress,
    LanSyncCancelToken? cancelToken,
  }) async {
    final file = File(filePath);
    if (!await file.exists()) {
      throw StateError('同步包不存在: $filePath');
    }

    final totalBytes = await file.length();
    final trimmedPeerId = peerId?.trim() ?? '';
    final trimmedSecret = sharedSecret?.trim() ?? '';
    final shouldSign = trimmedPeerId.isNotEmpty && trimmedSecret.isNotEmpty;
    final bodySha =
        shouldSign ? await LanSyncAuth.sha256FileHex(filePath) : null;
    if (cancelToken?.isCancelled == true) {
      throw const HttpException('传输已取消');
    }

    final fileName = p.basename(filePath);
    final uri = Uri(
      scheme: 'http',
      host: host,
      port: port,
      path: path,
      queryParameters: {'filename': fileName},
    );

    return _withClient((client) async {
      void onCancel() => client.close(force: true);
      cancelToken?._addListener(onCancel);
      try {
        if (cancelToken?.isCancelled == true) {
          throw const HttpException('传输已取消');
        }
        final request = await client.postUrl(uri).timeout(_connectTimeout);
        request.contentLength = totalBytes;
        request.headers.contentType = ContentType.binary;
        request.headers.set('x-file-name', Uri.encodeComponent(fileName));
        request.headers.set('x-sync-schema', '3');
        if (transferRequestId != null && transferRequestId.trim().isNotEmpty) {
          request.headers
              .set('x-transfer-request-id', transferRequestId.trim());
        }
        if (shouldSign && bodySha != null) {
          final ts = DateTime.now().millisecondsSinceEpoch.toString();
          final nonce = LanSyncAuth.generateNonce();
          final payload = LanSyncAuth.buildSigningPayload(
            method: 'POST',
            path: uri.path,
            timestampMs: ts,
            nonce: nonce,
            bodySha256: bodySha,
            peerId: trimmedPeerId,
          );
          final sign = LanSyncAuth.hmacSha256Hex(
            secret: trimmedSecret,
            payload: payload,
          );
          request.headers
            ..set('x-lan-peer-id', trimmedPeerId)
            ..set('x-lan-ts', ts)
            ..set('x-lan-nonce', nonce)
            ..set('x-lan-body-sha256', bodySha)
            ..set('x-lan-sign', sign);
        }
        var sentBytes = 0;
        var unflushedBytes = 0;
        await for (final chunk in file.openRead()) {
          if (cancelToken?.isCancelled == true) {
            throw const HttpException('传输已取消');
          }
          request.add(chunk);
          sentBytes += chunk.length;
          unflushedBytes += chunk.length;
          onSendProgress?.call(sentBytes, totalBytes);
          if (unflushedBytes >= 1024 * 1024) {
            await request.flush().timeout(_controlTimeout);
            unflushedBytes = 0;
          }
        }

        final (statusCode, body) = await _closeAndReadUtf8Body(
          request,
          closeTimeout: _uploadResponseTimeout,
        );
        return LanSyncTransferResponse(
          statusCode: statusCode,
          body: body,
        );
      } finally {
        cancelToken?._removeListener(onCancel);
      }
    });
  }

  static Future<LanSyncTransferRequestResponse> requestTransfer({
    required String host,
    required int port,
    required String fileName,
    required int sizeBytes,
    String senderName = '',
    String scopeSummary = '',
    String syncMode = 'full',
    String scopeType = 'all',
    List<String> scopeMapKeys = const [],
    String? syncEnvelopeId,
    String? senderNodeId,
    String? receiverNodeId,
    int packageSchemaVersion = 3,
    String path = transferRequestPath,
  }) {
    final uri = Uri(scheme: 'http', host: host, port: port, path: path);
    return _withClient((client) async {
      final (statusCode, body) = await _postJson(client, uri, {
        'fileName': fileName,
        'sizeBytes': sizeBytes,
        'senderName': senderName,
        'scopeSummary': scopeSummary,
        'syncMode': syncMode,
        'scopeType': scopeType,
        'scopeMapKeys': _normalizeStringList(scopeMapKeys),
        'syncEnvelopeId': (syncEnvelopeId ?? '').trim(),
        'senderNodeId': (senderNodeId ?? '').trim(),
        'receiverNodeId': (receiverNodeId ?? '').trim(),
        'packageSchemaVersion': packageSchemaVersion,
      });
      return _decodeTransferRequestResponse(statusCode, body);
    });
  }

  static Map<String, LanSyncRemoteManifestItem> _decodeManifestItemMap(
    Object? raw, {
    String? defaultMapName,
  }) {
    if (raw is! Map) return const {};
    final result = <String, LanSyncRemoteManifestItem>{};
    for (final entry in raw.entries) {
      if (entry.key is! String || entry.value is! Map) continue;
      final key = (entry.key as String).trim();
      if (key.isEmpty) continue;
      final value = LanSyncStoreCodec.toStringKeyMap(entry.value);
      final digest = LanSyncStoreCodec.readTrimmedString(value['digest']);
      if (digest.isEmpty) continue;
      final rawMapName = LanSyncStoreCodec.readStringOrNull(value['mapName']);
      result[key] = LanSyncRemoteManifestItem(
        digest: digest,
        updatedAtMs: LanSyncStoreCodec.readFiniteInt(
          value['updatedAtMs'],
          fallback: 0,
        ),
        mapName: (rawMapName ?? defaultMapName ?? '').trim(),
        meta: _toStringKeyMapOrNull(value['meta']),
      );
    }
    return result;
  }

  static Future<LanSyncRemoteManifestResponse> fetchRemoteManifest({
    required String host,
    required int port,
    required String scopeType,
    List<String> scopeMapKeys = const [],
    String? senderNodeId,
    String? receiverNodeId,
    int manifestSchemaVersion = 1,
    String path = transferManifestPath,
  }) {
    final uri = Uri(scheme: 'http', host: host, port: port, path: path);
    return _withClient((client) async {
      final (statusCode, body) = await _postJson(
        client,
        uri,
        {
          'scopeType': scopeType.trim(),
          'scopeMapKeys': _normalizeStringList(scopeMapKeys),
          'senderNodeId': (senderNodeId ?? '').trim(),
          'receiverNodeId': (receiverNodeId ?? '').trim(),
          'manifestSchemaVersion': manifestSchemaVersion,
        },
        timeout: _manifestTimeout,
      );
      final isOk = statusCode >= 200 && statusCode < 300;
      try {
        final decoded = jsonDecode(body);
        if (decoded is Map) {
          final grenades = <String, LanSyncRemoteManifestItem>{};
          final grenadesByMap =
              LanSyncStoreCodec.toStringKeyMap(decoded['grenadesByMap']);
          for (final mapEntry in grenadesByMap.entries) {
            grenades.addAll(_decodeManifestItemMap(
              mapEntry.value,
              defaultMapName: mapEntry.key.trim(),
            ));
          }
          final entities =
              LanSyncStoreCodec.toStringKeyMap(decoded['entitiesByType']);
          return LanSyncRemoteManifestResponse(
            ok: (decoded['ok'] == true) && isOk,
            statusCode: statusCode,
            body: body,
            manifestSchemaVersion: LanSyncStoreCodec.readFiniteInt(
              decoded['manifestSchemaVersion'],
              fallback: 0,
            ),
            generatedAtMs: LanSyncStoreCodec.readFiniteInt(
              decoded['generatedAtMs'],
              fallback: 0,
            ),
            grenades: grenades,
            tags: _decodeManifestItemMap(entities['tag']),
            areas: _decodeManifestItemMap(entities['area']),
            maps: _decodeManifestItemMap(entities['map']),
            favoriteFolders: _decodeManifestItemMap(entities['favoriteFolder']),
            impactGroups: _decodeManifestItemMap(entities['impactGroup']),
          );
        }
      } catch (_) {}
      return LanSyncRemoteManifestResponse(
        ok: false,
        statusCode: statusCode,
        body: body,
      );
    });
  }

  static Future<LanSyncTransferRequestResponse> getTransferRequestStatus({
    required String host,
    required int port,
    required String requestId,
    String path = transferRequestStatusPath,
  }) {
    final uri = Uri(
      scheme: 'http',
      host: host,
      port: port,
      path: path,
      queryParameters: {'id': requestId},
    );
    return _withClient((client) async {
      final request = await client.getUrl(uri).timeout(_controlTimeout);
      final (statusCode, body) = await _closeAndReadUtf8Body(request);
      return _decodeTransferRequestResponse(statusCode, body);
    });
  }
}
