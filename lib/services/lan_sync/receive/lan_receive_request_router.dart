import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../data/data_package_models.dart';
import '../../data/package_sync_helpers.dart';
import '../../data_service.dart';
import '../lan_sync_auth.dart';
import '../lan_sync_local_store.dart';
import 'lan_receive_models.dart';
import 'lan_receive_signature_verifier.dart';

/// 接收请求路由所需控制器状态访问接口
abstract interface class LanReceiveRouterDelegate {
  bool get isDisposed;
  Isar get isar;
  int? get port;
  String get localNodeId;
  String get localDeviceName;
  bool get requireAuthForUpload;
  Map<String, String> get trustedPeerSecrets;
  bool verifyPairCode(String code);
  void clearPairCode();
  void saveTrustedPeerSecret(String peerId, String secret);
  LanIncomingTransferRequest? findIncomingRequest(String id);
  void prependIncomingRequest(LanIncomingTransferRequest incoming);
  void updateIncomingRequest(
    String requestId,
    LanIncomingTransferRequestStatus status, {
    String? message,
    bool clearMessage = false,
    bool clearImportSummary = false,
  });
  void prependTask(LanReceivedPackageTask task);
  void updateTask(
    String taskId, {
    LanReceiveTaskStatus? status,
    String? message,
    bool clearMessage = false,
    int? sizeBytes,
    int? bytesReceived,
  });
  void reportRequestError(String message);
}

/// 局域网接收服务 HTTP 请求路由处理器
class LanReceiveRequestRouter {
  static const int _maxJsonBodyBytes = 2 * 1024 * 1024;
  static const Duration _uploadChunkTimeout = Duration(seconds: 30);
  static const Duration _maxClockSkew = Duration(minutes: 5);
  static const String healthPath = '/v1/health';
  static const String pairPath = '/v1/pair/request';
  static const String transferRequestPath = '/v1/transfer/request';
  static const String transferRequestStatusPath = '/v1/transfer/request_status';
  static const String transferManifestPath = '/v1/transfer/manifest';
  static const String uploadPath = '/v1/transfer/package';
  static int _idSeq = 0;

  final LanReceiveRouterDelegate _delegate;
  final LanReceiveSignatureVerifier _signatureVerifier =
      LanReceiveSignatureVerifier();

  LanReceiveRequestRouter(this._delegate);

  Future<void> handleRequest(HttpRequest request) async {
    try {
      final path = request.uri.path;
      if (request.method == 'GET' && path == healthPath) {
        await _handleHealth(request);
        return;
      }
      if (request.method == 'POST' && path == pairPath) {
        await _handlePairRequest(request);
        return;
      }
      if (request.method == 'POST' && path == transferRequestPath) {
        await _handleTransferRequest(request);
        return;
      }
      if (request.method == 'GET' && path == transferRequestStatusPath) {
        await _handleTransferRequestStatus(request);
        return;
      }
      if (request.method == 'POST' && path == transferManifestPath) {
        await _handleTransferManifest(request);
        return;
      }
      if (request.method == 'POST' && path == uploadPath) {
        await _handlePackageUpload(request);
        return;
      }

      await writeJson(request.response, HttpStatus.notFound, {
        'ok': false,
        'error': 'not_found',
      });
    } catch (e) {
      _delegate.reportRequestError('处理请求失败: $e');
      try {
        await writeJson(request.response, HttpStatus.internalServerError, {
          'ok': false,
          'error': 'internal_error',
          'message': '$e',
        });
      } catch (_) {
        try {
          await request.response.close();
        } catch (_) {}
      }
    }
  }

  Future<void> _handleHealth(HttpRequest request) async {
    // deviceId/deviceName 保留用于兼容旧版客户端健康检查解析
    await writeJson(request.response, HttpStatus.ok, {
      'ok': true,
      'service': 'grenade_helper_lan_sync_receiver',
      'port': _delegate.port,
      'nodeId': _delegate.localNodeId,
      'displayName': _delegate.localDeviceName,
      'deviceId': _delegate.localNodeId,
      'deviceName': _delegate.localDeviceName,
      'requireAuthForUpload': _delegate.requireAuthForUpload,
      'trustedPeerCount': _delegate.trustedPeerSecrets.length,
      'capabilities': {
        'fullSyncV3': true,
        'deltaSyncV6Manifest': true,
        'requestStatusImportAck': true,
      },
      'time': DateTime.now().toIso8601String(),
    });
  }

  Future<void> _handlePairRequest(HttpRequest request) async {
    final body = await _decodeJsonBody(request);
    if (body == null) return;
    if (_delegate.isDisposed) {
      await _writeServiceUnavailable(request.response);
      return;
    }

    final pairCode = (body['pairCode'] as String? ?? '').trim();
    final peerId = (body['peerId'] as String? ?? '').trim();
    final deviceName = (body['deviceName'] as String? ?? '').trim();

    if (pairCode.isEmpty || peerId.isEmpty) {
      await writeJson(request.response, HttpStatus.badRequest, {
        'ok': false,
        'error': 'missing_fields',
      });
      return;
    }
    if (!_delegate.verifyPairCode(pairCode)) {
      await writeJson(request.response, HttpStatus.unauthorized, {
        'ok': false,
        'error': 'invalid_pair_code',
      });
      return;
    }

    final secret = LanSyncAuth.generateSecret(bytes: 24);
    _delegate.saveTrustedPeerSecret(peerId, secret);
    _delegate.clearPairCode();

    await writeJson(request.response, HttpStatus.ok, {
      'ok': true,
      'peerId': peerId,
      'sharedSecret': secret,
      'remoteDeviceId': _delegate.localNodeId,
      'remoteDeviceName': _delegate.localDeviceName,
      'acceptedAt': DateTime.now().toIso8601String(),
      'clientDeviceName': deviceName,
    });
  }

  Future<void> _handleTransferRequest(HttpRequest request) async {
    final body = await _decodeJsonBody(request);
    if (body == null) return;
    if (_delegate.isDisposed) {
      await _writeServiceUnavailable(request.response);
      return;
    }

    final fileName = _normalizePackageFileName(body['fileName'] as String?);
    final sizeBytes = (body['sizeBytes'] as num?)?.toInt() ?? 0;
    if (sizeBytes <= 0) {
      await writeJson(request.response, HttpStatus.badRequest, {
        'ok': false,
        'error': 'invalid_size',
      });
      return;
    }

    final syncMode = (body['syncMode'] as String? ?? 'full').trim();
    final scopeMapKeys = _parseNormalizedStringList(body['scopeMapKeys']);
    final syncEnvelopeId = (body['syncEnvelopeId'] as String? ?? '').trim();
    final baseMapBaselineIds = _parseStringMap(body['baseMapBaselineIds']);
    final id = 'req_${DateTime.now().microsecondsSinceEpoch}_${++_idSeq}';

    final incoming = LanIncomingTransferRequest(
      id: id,
      fileName: fileName,
      sizeBytes: sizeBytes,
      requestedAt: DateTime.now(),
      remoteAddress: request.connectionInfo?.remoteAddress.address,
      senderName: (body['senderName'] as String? ?? '').trim(),
      scopeSummary: (body['scopeSummary'] as String? ?? '').trim(),
      syncMode: syncMode,
      scopeType: (body['scopeType'] as String? ?? 'all').trim(),
      scopeMapKeys: scopeMapKeys,
      syncEnvelopeId: syncEnvelopeId.isEmpty
          ? 'env_${DateTime.now().microsecondsSinceEpoch}_${++_idSeq}'
          : syncEnvelopeId,
      senderNodeId: (body['senderNodeId'] as String? ?? '').trim(),
      receiverNodeId: (body['receiverNodeId'] as String? ?? '').trim(),
      packageSchemaVersion: (body['packageSchemaVersion'] as num?)?.toInt() ??
          (syncMode == 'delta' ? 6 : 3),
      baseMapBaselineIds: baseMapBaselineIds,
      status: LanIncomingTransferRequestStatus.pending,
    );
    _delegate.prependIncomingRequest(incoming);

    await writeJson(request.response, HttpStatus.ok, {
      'ok': true,
      'requestId': id,
      'status': 'pending',
      'syncMode': incoming.syncMode,
      'scopeType': incoming.scopeType,
      'scopeMapKeys': incoming.scopeMapKeys,
      'syncEnvelopeId': incoming.syncEnvelopeId,
    });
  }

  Future<void> _handleTransferManifest(HttpRequest request) async {
    final body = await _decodeJsonBody(request);
    if (body == null) return;
    if (_delegate.isDisposed) {
      await _writeServiceUnavailable(request.response);
      return;
    }

    final manifestSchemaVersion =
        (body['manifestSchemaVersion'] as num?)?.toInt() ?? 0;
    if (manifestSchemaVersion != 1) {
      await writeJson(request.response, HttpStatus.preconditionFailed, {
        'ok': false,
        'error': 'unsupported_manifest_schema',
      });
      return;
    }

    final scopeMapKeys =
        _parseNormalizedStringList(body['scopeMapKeys']).toSet();
    final manifest = await DataService(_delegate.isar).buildLanSyncManifest(
      mapKeys: scopeMapKeys,
    );
    if (_delegate.isDisposed) {
      await _writeServiceUnavailable(request.response);
      return;
    }
    Map<String, dynamic> encodeEntityMap(
      Map<String, LanSyncManifestItem> items,
    ) {
      return {
        for (final entry in items.entries)
          entry.key: {
            ...entry.value.toManifestJson(),
            'mapName': entry.value.mapName,
          },
      };
    }

    final manifestJson = manifest.toManifestJson();
    manifestJson['entitiesByType'] = {
      LanSyncEntityTombstoneType.tag: encodeEntityMap(manifest.tags),
      LanSyncEntityTombstoneType.area: encodeEntityMap(manifest.areas),
      'map': encodeEntityMap(manifest.maps),
      LanSyncEntityTombstoneType.favoriteFolder:
          encodeEntityMap(manifest.favoriteFolders),
      LanSyncEntityTombstoneType.impactGroup:
          encodeEntityMap(manifest.impactGroups),
    };
    await writeJson(request.response, HttpStatus.ok, {
      'ok': true,
      ...manifestJson,
    });
  }

  Future<void> _handleTransferRequestStatus(HttpRequest request) async {
    final id = (request.uri.queryParameters['id'] ?? '').trim();
    if (id.isEmpty) {
      await writeJson(request.response, HttpStatus.badRequest, {
        'ok': false,
        'error': 'missing_id',
      });
      return;
    }
    final incoming = _delegate.findIncomingRequest(id);
    if (incoming == null) {
      await writeJson(request.response, HttpStatus.notFound, {
        'ok': false,
        'error': 'request_not_found',
      });
      return;
    }
    await writeJson(request.response, HttpStatus.ok, {
      'ok': true,
      'requestId': incoming.id,
      'status': incoming.status.name,
      'message': incoming.message,
      'syncMode': incoming.syncMode,
      'scopeType': incoming.scopeType,
      'scopeMapKeys': incoming.scopeMapKeys,
      'syncEnvelopeId': incoming.syncEnvelopeId,
      'importSummary': incoming.importSummary,
    });
  }

  Future<void> _handlePackageUpload(HttpRequest request) async {
    final incomingRequestId =
        (request.headers.value('x-transfer-request-id') ?? '').trim();
    if (incomingRequestId.isEmpty) {
      await writeJson(request.response, HttpStatus.preconditionFailed, {
        'ok': false,
        'error': 'missing_transfer_request_id',
      });
      return;
    }
    final incoming = _delegate.findIncomingRequest(incomingRequestId);
    if (incoming == null) {
      await writeJson(request.response, HttpStatus.notFound, {
        'ok': false,
        'error': 'request_not_found',
      });
      return;
    }
    if (incoming.status == LanIncomingTransferRequestStatus.rejected) {
      await writeJson(request.response, HttpStatus.forbidden, {
        'ok': false,
        'error': 'request_rejected',
        'message': incoming.message,
      });
      return;
    }
    if (incoming.status != LanIncomingTransferRequestStatus.approved) {
      await writeJson(request.response, HttpStatus.preconditionFailed, {
        'ok': false,
        'error': 'request_not_approved',
      });
      return;
    }

    final previousStatus = incoming.status;
    final signedBodyMode = _delegate.requireAuthForUpload ||
        (request.headers.value('x-lan-sign')?.trim().isNotEmpty == true);
    if (signedBodyMode) {
      // 先初验必填签名头、已知 peer 与时间窗，再切换为 uploading
      final precheckError = _precheckSignedUploadHeaders(
        request.headers,
        _delegate.trustedPeerSecrets,
      );
      if (precheckError != null) {
        await writeJson(request.response, HttpStatus.unauthorized, {
          'ok': false,
          'error': precheckError,
        });
        return;
      }
    }

    _delegate.updateIncomingRequest(
      incoming.id,
      LanIncomingTransferRequestStatus.uploading,
      clearMessage: true,
    );

    final queryFileName = request.uri.queryParameters['filename']?.trim();
    final rawFileName = (queryFileName != null && queryFileName.isNotEmpty)
        ? queryFileName
        : _decodeHeaderFileName(request.headers.value('x-file-name'));
    final fileName = _normalizePackageFileName(rawFileName);
    final inboxDir = await _getInboxDir();
    if (_delegate.isDisposed) {
      await _writeServiceUnavailable(request.response);
      return;
    }
    final taskId = '${DateTime.now().microsecondsSinceEpoch}_${++_idSeq}';
    final file = File(p.join(inboxDir.path, '${taskId}_$fileName'));
    final expectedBytes = incoming.sizeBytes > 0
        ? incoming.sizeBytes
        : int.tryParse(
            request.headers.value(HttpHeaders.contentLengthHeader) ?? '',
          );

    _delegate.prependTask(
      LanReceivedPackageTask(
        id: taskId,
        filePath: file.path,
        fileName: fileName,
        sizeBytes: 0,
        bytesReceived: 0,
        expectedBytes: expectedBytes,
        transferRequestId: incomingRequestId,
        syncEnvelopeId: incoming.syncEnvelopeId,
        receivedAt: DateTime.now(),
        remoteAddress: request.connectionInfo?.remoteAddress.address,
        status: LanReceiveTaskStatus.receiving,
        message: '传输中...',
      ),
    );

    if (expectedBytes != null && expectedBytes > maxImportPackageSizeBytes) {
      await _failUpload(
        response: request.response,
        taskId: taskId,
        incomingId: incoming.id,
        statusCode: HttpStatus.requestEntityTooLarge,
        errorCode: 'file_too_large',
        taskMessage: '文件超过大小上限',
      );
      return;
    }

    var receivedBytes = 0;
    Digest? bodyDigest;
    final hashOutput = signedBodyMode
        ? ChunkedConversionSink<Digest>.withCallback((digests) {
            if (digests.isNotEmpty) {
              bodyDigest = digests.single;
            }
          })
        : null;
    final hashInput =
        hashOutput == null ? null : sha256.startChunkedConversion(hashOutput);
    var hashClosed = false;
    IOSink? sink;
    var uploadErrorCode = '';
    var uploadErrorStatus = HttpStatus.badRequest;
    var uploadTaskMessage = '';
    var size = 0;
    try {
      sink = file.openWrite();
      await for (final chunk in request.timeout(
        _uploadChunkTimeout,
        onTimeout: (streamSink) {
          streamSink.addError(TimeoutException('上传数据块接收超时'));
          streamSink.close();
        },
      )) {
        final nextBytes = receivedBytes + chunk.length;
        if (nextBytes > maxImportPackageSizeBytes) {
          uploadErrorCode = 'file_too_large';
          uploadErrorStatus = HttpStatus.requestEntityTooLarge;
          uploadTaskMessage = '文件超过大小上限';
          break;
        }
        sink.add(chunk);
        hashInput?.add(chunk);
        receivedBytes = nextBytes;
        _delegate.updateTask(
          taskId,
          bytesReceived: receivedBytes,
          sizeBytes: receivedBytes,
        );
      }
      if (uploadErrorCode.isEmpty) {
        await sink.flush();
        await sink.close();
        sink = null;
        if (hashInput != null && !hashClosed) {
          hashClosed = true;
          hashInput.close();
        }
        if (signedBodyMode) {
          final verifyError =
              _signatureVerifier.verifyUploadSignatureWithBodyHash(
            method: request.method,
            path: request.uri.path,
            actualBodySha256Hex: bodyDigest?.toString() ?? '',
            headers: request.headers,
            trustedPeerSecrets: _delegate.trustedPeerSecrets,
          );
          if (verifyError != null) {
            uploadErrorCode = verifyError;
            uploadErrorStatus = HttpStatus.unauthorized;
            uploadTaskMessage = verifyError;
          }
        }
      }
      if (uploadErrorCode.isEmpty) {
        size = await file.length();
      }
    } on TimeoutException {
      uploadErrorCode = 'upload_timeout';
      uploadErrorStatus = HttpStatus.requestTimeout;
      uploadTaskMessage = '接收数据超时';
    } catch (e) {
      uploadErrorCode = 'upload_stream_error';
      uploadErrorStatus = HttpStatus.badRequest;
      uploadTaskMessage = '接收流异常: $e';
    } finally {
      if (sink != null) {
        try {
          await sink.close();
        } catch (_) {}
      }
      if (hashInput != null && !hashClosed) {
        try {
          hashClosed = true;
          hashInput.close();
        } catch (_) {}
      }
    }

    if (_delegate.isDisposed) {
      await _deleteFileQuietly(file);
      await _writeServiceUnavailable(request.response);
      return;
    }

    if (uploadErrorCode.isNotEmpty) {
      await _deleteFileQuietly(file);
      final shouldRestoreApproved = uploadErrorCode == 'upload_stream_error' ||
          uploadErrorCode == 'upload_timeout' ||
          uploadErrorStatus == HttpStatus.unauthorized;
      await _failUpload(
        response: request.response,
        taskId: taskId,
        incomingId: incoming.id,
        statusCode: uploadErrorStatus,
        errorCode: uploadErrorCode,
        taskMessage: uploadTaskMessage,
        receivedBytes: receivedBytes,
        incomingStatus: shouldRestoreApproved
            ? previousStatus
            : LanIncomingTransferRequestStatus.importFailed,
      );
      return;
    }

    if (size <= 0) {
      await _deleteFileQuietly(file);
      await _failUpload(
        response: request.response,
        taskId: taskId,
        incomingId: incoming.id,
        statusCode: HttpStatus.badRequest,
        errorCode: 'empty_file',
        taskMessage: '空文件',
      );
      return;
    }
    if (expectedBytes != null && expectedBytes > 0 && size != expectedBytes) {
      await _deleteFileQuietly(file);
      await _failUpload(
        response: request.response,
        taskId: taskId,
        incomingId: incoming.id,
        statusCode: HttpStatus.badRequest,
        errorCode: 'incomplete_upload',
        taskMessage: '文件接收不完整（$size/$expectedBytes 字节）',
        receivedBytes: size,
      );
      return;
    }

    _delegate.updateTask(
      taskId,
      status: LanReceiveTaskStatus.pending,
      message: '等待导入',
      sizeBytes: size,
      bytesReceived: size,
    );
    _delegate.updateIncomingRequest(
      incoming.id,
      LanIncomingTransferRequestStatus.uploadedWaitImport,
      message: '等待导入',
      clearImportSummary: true,
    );

    await writeJson(request.response, HttpStatus.ok, {
      'ok': true,
      'transferRequestId': incomingRequestId,
      'taskId': taskId,
      'syncEnvelopeId': incoming.syncEnvelopeId,
      'fileName': fileName,
      'sizeBytes': size,
      'signed': signedBodyMode,
    });
  }

  String? _precheckSignedUploadHeaders(
    HttpHeaders headers,
    Map<String, String> trustedPeerSecrets,
  ) {
    final peerId = headers.value('x-lan-peer-id')?.trim() ?? '';
    final tsRaw = headers.value('x-lan-ts')?.trim() ?? '';
    final nonce = headers.value('x-lan-nonce')?.trim() ?? '';
    final bodyShaHeader = headers.value('x-lan-body-sha256')?.trim() ?? '';
    final sign = headers.value('x-lan-sign')?.trim() ?? '';
    if (peerId.isEmpty ||
        tsRaw.isEmpty ||
        nonce.isEmpty ||
        bodyShaHeader.isEmpty ||
        sign.isEmpty) {
      return 'missing_signature_headers';
    }
    final ts = int.tryParse(tsRaw);
    if (ts == null) return 'invalid_timestamp';
    final now = DateTime.now().millisecondsSinceEpoch;
    if ((now - ts).abs() > _maxClockSkew.inMilliseconds) {
      return 'timestamp_out_of_range';
    }
    final secret = trustedPeerSecrets[peerId];
    if (secret == null || secret.trim().isEmpty) {
      return 'unknown_peer';
    }
    return null;
  }

  String? _decodeHeaderFileName(String? rawHeader) {
    if (rawHeader == null) return null;
    final trimmed = rawHeader.trim();
    if (trimmed.isEmpty) return null;
    try {
      return Uri.decodeComponent(trimmed);
    } catch (_) {
      return trimmed;
    }
  }

  Future<void> _deleteFileQuietly(File file) async {
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }

  Future<void> _failUpload({
    required HttpResponse response,
    required String taskId,
    required String incomingId,
    required int statusCode,
    required String errorCode,
    required String taskMessage,
    int? receivedBytes,
    LanIncomingTransferRequestStatus incomingStatus =
        LanIncomingTransferRequestStatus.importFailed,
  }) async {
    _delegate.updateTask(
      taskId,
      status: LanReceiveTaskStatus.failed,
      message: taskMessage,
      sizeBytes: receivedBytes,
      bytesReceived: receivedBytes,
    );
    _delegate.updateIncomingRequest(
      incomingId,
      incomingStatus,
      message: taskMessage,
    );
    await writeJson(response, statusCode, {
      'ok': false,
      'error': errorCode,
    });
  }

  Future<Map<String, dynamic>?> _decodeJsonBody(HttpRequest request) async {
    final declaredLength = request.contentLength;
    if (declaredLength > _maxJsonBodyBytes) {
      await writeJson(request.response, HttpStatus.requestEntityTooLarge, {
        'ok': false,
        'error': 'body_too_large',
      });
      return null;
    }
    final builder = BytesBuilder(copy: false);
    try {
      await for (final chunk in request.timeout(
        _uploadChunkTimeout,
        onTimeout: (streamSink) {
          streamSink.addError(TimeoutException('请求体读取超时'));
          streamSink.close();
        },
      )) {
        if (builder.length + chunk.length > _maxJsonBodyBytes) {
          await writeJson(request.response, HttpStatus.requestEntityTooLarge, {
            'ok': false,
            'error': 'body_too_large',
          });
          return null;
        }
        builder.add(chunk);
      }
      final rawBody = utf8.decode(builder.takeBytes());
      final decoded = jsonDecode(rawBody);
      if (decoded is! Map) {
        throw const FormatException('bad_body');
      }
      return Map<String, dynamic>.from(decoded);
    } on TimeoutException {
      await writeJson(request.response, HttpStatus.requestTimeout, {
        'ok': false,
        'error': 'request_timeout',
      });
      return null;
    } catch (_) {
      await writeJson(request.response, HttpStatus.badRequest, {
        'ok': false,
        'error': 'bad_json',
      });
      return null;
    }
  }

  List<String> _parseNormalizedStringList(Object? raw) {
    if (raw is! List) return const [];
    return raw
        .map((e) => '$e'.trim())
        .where((e) => e.isNotEmpty)
        .toList(growable: false);
  }

  Map<String, String> _parseStringMap(Object? raw) {
    if (raw is! Map) return const {};
    final result = <String, String>{};
    for (final entry in Map<String, dynamic>.from(raw).entries) {
      final key = entry.key.trim();
      final value = '${entry.value}'.trim();
      if (key.isNotEmpty && value.isNotEmpty) {
        result[key] = value;
      }
    }
    return result;
  }

  Future<Directory> _getInboxDir() async {
    final tempDir = await getTemporaryDirectory();
    final inbox = Directory(p.join(tempDir.path, 'lan_sync_inbox'));
    if (!await inbox.exists()) {
      await inbox.create(recursive: true);
    }
    return inbox;
  }

  String _normalizePackageFileName(String? fileName) {
    final raw = (fileName ?? '').trim();
    final base =
        raw.isEmpty ? '' : p.posix.basename(raw.replaceAll('\\', '/')).trim();
    return sanitizePackageFileName(
      base,
      fallbackFileName: 'sync_package.cs2pkg',
    );
  }

  Future<void> _writeServiceUnavailable(HttpResponse response) {
    return writeJson(response, HttpStatus.serviceUnavailable, const {
      'ok': false,
      'error': 'receiver_disposed',
    });
  }

  Future<void> writeJson(
    HttpResponse response,
    int statusCode,
    Map<String, dynamic> body,
  ) async {
    try {
      response.statusCode = statusCode;
      response.headers.contentType = ContentType.json;
      response.write(jsonEncode(body));
      await response.close();
    } catch (_) {}
  }
}
