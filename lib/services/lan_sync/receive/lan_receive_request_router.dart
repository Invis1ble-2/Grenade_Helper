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
import 'lan_receive_models.dart';
import 'lan_receive_signature_verifier.dart';

/// 接收请求路由所需控制器状态访问接口
abstract interface class LanReceiveRouterDelegate {
  bool get isDisposed;
  bool get isRunning;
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
  static const String healthPath = LanSyncProtocol.healthPath;
  static const String pairPath = LanSyncProtocol.pairPath;
  static const String transferRequestPath = LanSyncProtocol.transferRequestPath;
  static const String transferRequestStatusPath =
      LanSyncProtocol.transferRequestStatusPath;
  static const String transferManifestPath =
      LanSyncProtocol.transferManifestPath;
  static const String uploadPath = LanSyncProtocol.uploadPath;
  static int _idSeq = 0;

  final LanReceiveRouterDelegate _delegate;
  final LanReceiveSignatureVerifier _signatureVerifier =
      LanReceiveSignatureVerifier();

  static String _nextId([String prefix = '']) {
    final body = '${DateTime.now().microsecondsSinceEpoch}_${++_idSeq}';
    return prefix.isEmpty ? body : '${prefix}_$body';
  }

  Stream<List<int>> _timeoutStream(HttpRequest request, String message) =>
      request.timeout(
        _uploadChunkTimeout,
        onTimeout: (streamSink) {
          streamSink.addError(TimeoutException(message));
          streamSink.close();
        },
      );

  Future<({String? value, bool rejected})> _readSingleHeaderOrReject(
    HttpResponse response,
    HttpHeaders headers,
    String name,
  ) async {
    final header = LanReceiveSignatureVerifier.readSingleHeader(headers, name);
    if (header.duplicate) {
      await _writeDuplicateHeader(response, name);
      return (value: null, rejected: true);
    }
    return (value: header.value, rejected: false);
  }

  Map<String, dynamic> _buildRequestStatusPayload(
    LanIncomingTransferRequest incoming, {
    bool includeDetails = false,
  }) =>
      {
        'ok': true,
        'requestId': incoming.id,
        'status': incoming.status.name,
        if (includeDetails) 'message': incoming.message,
        'syncMode': incoming.syncMode,
        'scopeType': incoming.scopeType,
        'scopeMapKeys': incoming.scopeMapKeys,
        'syncEnvelopeId': incoming.syncEnvelopeId,
        if (includeDetails) 'importSummary': incoming.importSummary,
      };

  Future<bool> _ensureStillUploadingOrReject(
    HttpResponse response,
    String incomingId, {
    String? taskId,
    File? file,
  }) async {
    final current = _delegate.findIncomingRequest(incomingId);
    if (current != null &&
        current.status == LanIncomingTransferRequestStatus.uploading) {
      return true;
    }
    await deleteFileQuietly(file?.path);
    if (taskId != null) {
      _delegate.updateTask(
        taskId,
        status: LanReceiveTaskStatus.failed,
        message: current?.message ?? '传输请求已取消',
      );
    }
    await _writeError(
      response,
      HttpStatus.forbidden,
      'request_rejected',
      message: current?.message,
      includeMessageField: true,
    );
    return false;
  }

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
      'service': LanSyncProtocol.receiverServiceName,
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
    final body = await _decodeActiveJsonBody(request);
    if (body == null) return;

    final pairCodeField = _readOptionalString(body['pairCode']);
    final peerIdField = _readOptionalString(body['peerId']);
    final deviceNameField = _readOptionalString(body['deviceName']);
    if (!pairCodeField.valid || !peerIdField.valid || !deviceNameField.valid) {
      await _writeBadRequest(request.response);
      return;
    }

    final pairCode = (pairCodeField.value ?? '').trim();
    final peerId = (peerIdField.value ?? '').trim();
    final deviceName = (deviceNameField.value ?? '').trim();

    if (pairCode.isEmpty || peerId.isEmpty) {
      await _writeError(
        request.response,
        HttpStatus.badRequest,
        'missing_fields',
      );
      return;
    }
    if (!_delegate.verifyPairCode(pairCode)) {
      await _writeError(
        request.response,
        HttpStatus.unauthorized,
        'invalid_pair_code',
      );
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
    final body = await _decodeActiveJsonBody(request);
    if (body == null) return;

    final fileNameField = _readOptionalString(body['fileName']);
    final sizeBytesField = _readOptionalInt(body['sizeBytes']);
    final syncModeField = _readOptionalString(body['syncMode']);
    final scopeMapKeysField = _readOptionalStringList(body['scopeMapKeys']);
    final syncEnvelopeIdField = _readOptionalString(body['syncEnvelopeId']);
    final baseMapBaselineIdsField =
        _readOptionalStringMap(body['baseMapBaselineIds']);
    final senderNameField = _readOptionalString(body['senderName']);
    final scopeSummaryField = _readOptionalString(body['scopeSummary']);
    final scopeTypeField = _readOptionalString(body['scopeType']);
    final senderNodeIdField = _readOptionalString(body['senderNodeId']);
    final receiverNodeIdField = _readOptionalString(body['receiverNodeId']);
    final schemaVersionField = _readOptionalInt(body['packageSchemaVersion']);
    if (!fileNameField.valid ||
        !sizeBytesField.valid ||
        !syncModeField.valid ||
        !scopeMapKeysField.valid ||
        !syncEnvelopeIdField.valid ||
        !baseMapBaselineIdsField.valid ||
        !senderNameField.valid ||
        !scopeSummaryField.valid ||
        !scopeTypeField.valid ||
        !senderNodeIdField.valid ||
        !receiverNodeIdField.valid ||
        !schemaVersionField.valid) {
      await _writeBadRequest(request.response);
      return;
    }

    final fileName = _normalizePackageFileName(fileNameField.value);
    final sizeBytes = sizeBytesField.value ?? 0;
    if (sizeBytes <= 0) {
      await _writeError(
        request.response,
        HttpStatus.badRequest,
        'invalid_size',
      );
      return;
    }
    if (sizeBytes > maxImportPackageSizeBytes) {
      await _writeError(
        request.response,
        HttpStatus.requestEntityTooLarge,
        'file_too_large',
      );
      return;
    }

    final syncMode = (syncModeField.value ?? 'full').trim();
    final scopeMapKeys = scopeMapKeysField.value;
    final syncEnvelopeId = (syncEnvelopeIdField.value ?? '').trim();
    final baseMapBaselineIds = baseMapBaselineIdsField.value;
    final id = _nextId('req');

    final incoming = LanIncomingTransferRequest(
      id: id,
      fileName: fileName,
      sizeBytes: sizeBytes,
      requestedAt: DateTime.now(),
      remoteAddress: request.connectionInfo?.remoteAddress.address,
      senderName: (senderNameField.value ?? '').trim(),
      scopeSummary: (scopeSummaryField.value ?? '').trim(),
      syncMode: syncMode,
      scopeType: (scopeTypeField.value ?? 'all').trim(),
      scopeMapKeys: scopeMapKeys,
      syncEnvelopeId: syncEnvelopeId.isEmpty ? _nextId('env') : syncEnvelopeId,
      senderNodeId: (senderNodeIdField.value ?? '').trim(),
      receiverNodeId: (receiverNodeIdField.value ?? '').trim(),
      packageSchemaVersion:
          schemaVersionField.value ?? (syncMode == 'delta' ? 6 : 3),
      baseMapBaselineIds: baseMapBaselineIds,
      status: LanIncomingTransferRequestStatus.pending,
    );
    _delegate.prependIncomingRequest(incoming);

    await writeJson(
      request.response,
      HttpStatus.ok,
      _buildRequestStatusPayload(incoming),
    );
  }

  Future<void> _handleTransferManifest(HttpRequest request) async {
    final body = await _decodeActiveJsonBody(request, requireOpenIsar: true);
    if (body == null) return;

    final schemaVersionField = _readOptionalInt(body['manifestSchemaVersion']);
    final scopeMapKeysField = _readOptionalStringList(body['scopeMapKeys']);
    if (!schemaVersionField.valid || !scopeMapKeysField.valid) {
      await _writeBadRequest(request.response);
      return;
    }

    final manifestSchemaVersion = schemaVersionField.value ?? 0;
    if (manifestSchemaVersion != 1) {
      await _writeError(
        request.response,
        HttpStatus.preconditionFailed,
        'unsupported_manifest_schema',
      );
      return;
    }

    if (!_isServiceAvailable(requireOpenIsar: true)) {
      await _writeServiceUnavailable(request.response);
      return;
    }
    final scopeMapKeys = scopeMapKeysField.value.toSet();
    try {
      final manifest = await DataService(_delegate.isar).buildLanSyncManifest(
        mapKeys: scopeMapKeys,
      );
      if (!_isServiceAvailable(requireOpenIsar: true)) {
        await _writeServiceUnavailable(request.response);
        return;
      }
      await writeJson(request.response, HttpStatus.ok, {
        'ok': true,
        ...manifest.toManifestJson(),
      });
    } on IsarError {
      if (!_isServiceAvailable(requireOpenIsar: true)) {
        await _writeServiceUnavailable(request.response);
        return;
      }
      rethrow;
    }
  }

  Future<void> _handleTransferRequestStatus(HttpRequest request) async {
    final id = (request.uri.queryParameters['id'] ?? '').trim();
    if (id.isEmpty) {
      await _writeError(request.response, HttpStatus.badRequest, 'missing_id');
      return;
    }
    final incoming = _delegate.findIncomingRequest(id);
    if (incoming == null) {
      await _writeError(
        request.response,
        HttpStatus.notFound,
        'request_not_found',
      );
      return;
    }
    await writeJson(
      request.response,
      HttpStatus.ok,
      _buildRequestStatusPayload(incoming, includeDetails: true),
    );
  }

  Future<void> _handlePackageUpload(HttpRequest request) async {
    final requestIdHeader = await _readSingleHeaderOrReject(
      request.response,
      request.headers,
      'x-transfer-request-id',
    );
    if (requestIdHeader.rejected) return;
    final incomingRequestId = (requestIdHeader.value ?? '').trim();
    if (incomingRequestId.isEmpty) {
      await _writeError(
        request.response,
        HttpStatus.preconditionFailed,
        'missing_transfer_request_id',
      );
      return;
    }
    final incoming = await _ensureApprovedForUpload(
      request.response,
      incomingRequestId,
      missingAsNotFound: true,
    );
    if (incoming == null) return;

    final previousStatus = incoming.status;
    final signHeader = LanReceiveSignatureVerifier.readSingleHeader(
      request.headers,
      'x-lan-sign',
    );
    final signedBodyMode = _delegate.requireAuthForUpload ||
        signHeader.duplicate ||
        (signHeader.value?.trim().isNotEmpty == true);
    int? headerVerifiedAtMs;
    if (signedBodyMode) {
      // 先初验必填签名头、已知 peer 与时间窗，再切换为 uploading
      final precheck = _precheckSignedUploadHeaders(
        request.headers,
        _delegate.trustedPeerSecrets,
      );
      if (precheck.error != null) {
        await _writeError(
          request.response,
          HttpStatus.unauthorized,
          precheck.error!,
        );
        return;
      }
      headerVerifiedAtMs = precheck.verifiedAtMs;
    }

    final fileNameHeader = await _readSingleHeaderOrReject(
      request.response,
      request.headers,
      'x-file-name',
    );
    if (fileNameHeader.rejected) return;
    final contentLengthHeader = await _readSingleHeaderOrReject(
      request.response,
      request.headers,
      HttpHeaders.contentLengthHeader,
    );
    if (contentLengthHeader.rejected) return;

    final queryFileName = request.uri.queryParameters['filename']?.trim();
    final rawFileName = (queryFileName != null && queryFileName.isNotEmpty)
        ? queryFileName
        : _decodeHeaderFileName(fileNameHeader.value);
    final fileName = _normalizePackageFileName(rawFileName);
    final rawContentLength = contentLengthHeader.value?.trim();
    int? declaredContentLength;
    var hasInvalidContentLength = false;
    if (rawContentLength != null && rawContentLength.isNotEmpty) {
      final parsed = int.tryParse(rawContentLength);
      if (parsed == null || parsed < 0) {
        hasInvalidContentLength = true;
      } else {
        declaredContentLength = parsed;
      }
    } else if (request.contentLength >= 0) {
      declaredContentLength = request.contentLength;
    }

    late final Directory inboxDir;
    try {
      inboxDir = await _getInboxDir();
    } catch (_) {
      if (!_isServiceAvailable()) {
        await _writeServiceUnavailable(request.response);
        return;
      }
      await _writeError(
        request.response,
        HttpStatus.internalServerError,
        'inbox_unavailable',
      );
      return;
    }

    if (!_isServiceAvailable()) {
      await _writeServiceUnavailable(request.response);
      return;
    }
    if (await _ensureApprovedForUpload(request.response, incoming.id) == null) {
      return;
    }

    _delegate.updateIncomingRequest(
      incoming.id,
      LanIncomingTransferRequestStatus.uploading,
      clearMessage: true,
    );

    String? taskId;
    File? file;
    try {
      if (!_isServiceAvailable()) {
        _restoreUploadingStatusIfNeeded(incoming.id, previousStatus);
        await _writeServiceUnavailable(request.response);
        return;
      }
      if (!await _ensureStillUploadingOrReject(request.response, incoming.id)) {
        return;
      }

      final nextTaskId = _nextId();
      final nextFile = File(p.join(inboxDir.path, '${nextTaskId}_$fileName'));
      taskId = nextTaskId;
      file = nextFile;
      final expectedBytes =
          incoming.sizeBytes > 0 ? incoming.sizeBytes : declaredContentLength;

      _delegate.prependTask(
        LanReceivedPackageTask(
          id: nextTaskId,
          filePath: nextFile.path,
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

      if (hasInvalidContentLength) {
        await _failUpload(
          response: request.response,
          taskId: nextTaskId,
          incomingId: incoming.id,
          statusCode: HttpStatus.badRequest,
          errorCode: 'invalid_content_length',
          taskMessage: '请求头 Content-Length 无效',
        );
        return;
      }
      final sizeExceedsLimit = (declaredContentLength != null &&
              declaredContentLength > maxImportPackageSizeBytes) ||
          (expectedBytes != null && expectedBytes > maxImportPackageSizeBytes);
      if (declaredContentLength != null &&
          declaredContentLength <= maxImportPackageSizeBytes &&
          incoming.sizeBytes > 0 &&
          declaredContentLength != incoming.sizeBytes) {
        if (declaredContentLength <= 1024 * 1024) {
          try {
            await request.drain<void>().timeout(const Duration(seconds: 2));
          } catch (_) {}
        }
        await _failUpload(
          response: request.response,
          taskId: nextTaskId,
          incomingId: incoming.id,
          statusCode: HttpStatus.badRequest,
          errorCode: 'content_length_mismatch',
          taskMessage:
              '上传长度与声明大小不一致（$declaredContentLength/${incoming.sizeBytes} 字节）',
        );
        return;
      }
      if (sizeExceedsLimit) {
        await _failUpload(
          response: request.response,
          taskId: nextTaskId,
          incomingId: incoming.id,
          statusCode: HttpStatus.requestEntityTooLarge,
          errorCode: 'file_too_large',
          taskMessage: '文件超过大小上限',
        );
        return;
      }

      const progressMinDeltaBytes = 64 * 1024;
      const progressMinIntervalMs = 80;
      const maxDiscardBytesOnError = 64 * 1024;
      var lastProgressNotifyAtMs = 0;
      var lastNotifiedBytes = 0;
      var receivedBytes = 0;
      var discardedBytesAfterError = 0;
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
        sink = nextFile.openWrite();
        await for (final chunk in _timeoutStream(request, '上传数据块接收超时')) {
          if (uploadErrorCode.isNotEmpty) {
            discardedBytesAfterError += chunk.length;
            if (discardedBytesAfterError > maxDiscardBytesOnError) {
              break;
            }
            continue;
          }
          final nextBytes = receivedBytes + chunk.length;
          if (nextBytes > maxImportPackageSizeBytes) {
            uploadErrorCode = 'file_too_large';
            uploadErrorStatus = HttpStatus.requestEntityTooLarge;
            uploadTaskMessage = '文件超过大小上限';
            await sink?.close();
            sink = null;
            discardedBytesAfterError += chunk.length;
            continue;
          }
          if (expectedBytes != null &&
              expectedBytes > 0 &&
              nextBytes > expectedBytes) {
            uploadErrorCode = 'size_exceeded';
            uploadErrorStatus = HttpStatus.badRequest;
            uploadTaskMessage = '上传数据超出声明大小（$nextBytes/$expectedBytes 字节）';
            await sink?.close();
            sink = null;
            discardedBytesAfterError += chunk.length;
            continue;
          }
          sink!.add(chunk);
          hashInput?.add(chunk);
          receivedBytes = nextBytes;
          final nowMs = DateTime.now().millisecondsSinceEpoch;
          if (lastNotifiedBytes == 0 ||
              (receivedBytes - lastNotifiedBytes >= progressMinDeltaBytes &&
                  nowMs - lastProgressNotifyAtMs >= progressMinIntervalMs)) {
            lastNotifiedBytes = receivedBytes;
            lastProgressNotifyAtMs = nowMs;
            _delegate.updateTask(
              nextTaskId,
              bytesReceived: receivedBytes,
              sizeBytes: receivedBytes,
            );
          }
        }
        if (uploadErrorCode.isEmpty && receivedBytes != lastNotifiedBytes) {
          lastNotifiedBytes = receivedBytes;
          _delegate.updateTask(
            nextTaskId,
            bytesReceived: receivedBytes,
            sizeBytes: receivedBytes,
          );
        }
        if (uploadErrorCode.isEmpty) {
          await sink?.flush();
          await sink?.close();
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
              verifiedAtMs: headerVerifiedAtMs,
            );
            if (verifyError != null) {
              uploadErrorCode = verifyError;
              uploadErrorStatus = HttpStatus.unauthorized;
              uploadTaskMessage = verifyError;
            }
          }
        }
        if (uploadErrorCode.isEmpty) {
          size = await nextFile.length();
        }
      } on TimeoutException {
        if (uploadErrorCode.isEmpty) {
          uploadErrorCode = 'upload_timeout';
          uploadErrorStatus = HttpStatus.requestTimeout;
          uploadTaskMessage = '接收数据超时';
        }
      } catch (e) {
        if (uploadErrorCode.isEmpty) {
          uploadErrorCode = 'upload_stream_error';
          uploadErrorStatus = HttpStatus.badRequest;
          uploadTaskMessage = '接收流异常: $e';
        }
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

      if (!_isServiceAvailable()) {
        await _abortUploadOnServiceStopped(
          response: request.response,
          incomingId: incoming.id,
          previousStatus: previousStatus,
          taskId: nextTaskId,
          file: nextFile,
        );
        return;
      }

      if (!await _ensureStillUploadingOrReject(
        request.response,
        incoming.id,
        taskId: nextTaskId,
        file: nextFile,
      )) {
        return;
      }

      if (uploadErrorCode.isNotEmpty) {
        final shouldRestoreApproved =
            uploadErrorCode == 'upload_stream_error' ||
                uploadErrorCode == 'upload_timeout' ||
                uploadErrorStatus == HttpStatus.unauthorized;
        await _failUpload(
          response: request.response,
          taskId: nextTaskId,
          incomingId: incoming.id,
          statusCode: uploadErrorStatus,
          errorCode: uploadErrorCode,
          taskMessage: uploadTaskMessage,
          receivedBytes: receivedBytes,
          incomingStatus: shouldRestoreApproved
              ? previousStatus
              : LanIncomingTransferRequestStatus.importFailed,
          file: nextFile,
        );
        return;
      }

      if (size <= 0) {
        await _failUpload(
          response: request.response,
          taskId: nextTaskId,
          incomingId: incoming.id,
          statusCode: HttpStatus.badRequest,
          errorCode: 'empty_file',
          taskMessage: '空文件',
          file: nextFile,
        );
        return;
      }
      if (expectedBytes != null && expectedBytes > 0 && size != expectedBytes) {
        await _failUpload(
          response: request.response,
          taskId: nextTaskId,
          incomingId: incoming.id,
          statusCode: HttpStatus.badRequest,
          errorCode: 'incomplete_upload',
          taskMessage: '文件接收不完整（$size/$expectedBytes 字节）',
          receivedBytes: size,
          file: nextFile,
        );
        return;
      }

      _delegate.updateTask(
        nextTaskId,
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
        'taskId': nextTaskId,
        'syncEnvelopeId': incoming.syncEnvelopeId,
        'fileName': fileName,
        'sizeBytes': size,
        'signed': signedBodyMode,
      });
    } catch (e) {
      if (!_isServiceAvailable()) {
        await _abortUploadOnServiceStopped(
          response: request.response,
          incomingId: incoming.id,
          previousStatus: previousStatus,
          taskId: taskId,
          file: file,
        );
        return;
      }
      if (taskId != null) {
        await _failUpload(
          response: request.response,
          taskId: taskId,
          incomingId: incoming.id,
          statusCode: HttpStatus.internalServerError,
          errorCode: 'upload_failed',
          taskMessage: '上传处理异常: $e',
          incomingStatus: previousStatus,
          file: file,
        );
        return;
      }
      await deleteFileQuietly(file?.path);
      _restoreUploadingStatusIfNeeded(incoming.id, previousStatus);
      await _writeError(
        request.response,
        HttpStatus.internalServerError,
        'upload_failed',
      );
    }
  }

  bool _isServiceAvailable({bool requireOpenIsar = false}) {
    if (_delegate.isDisposed || !_delegate.isRunning) return false;
    return !requireOpenIsar || _delegate.isar.isOpen;
  }

  Future<Map<String, dynamic>?> _decodeActiveJsonBody(
    HttpRequest request, {
    bool requireOpenIsar = false,
  }) async {
    if (!_isServiceAvailable(requireOpenIsar: requireOpenIsar)) {
      await _writeServiceUnavailable(request.response);
      return null;
    }
    final body = await _decodeJsonBody(request);
    if (body == null) return null;
    if (!_isServiceAvailable(requireOpenIsar: requireOpenIsar)) {
      await _writeServiceUnavailable(request.response);
      return null;
    }
    return body;
  }

  Future<LanIncomingTransferRequest?> _ensureApprovedForUpload(
    HttpResponse response,
    String requestId, {
    bool missingAsNotFound = false,
  }) async {
    final incoming = _delegate.findIncomingRequest(requestId);
    if (incoming == null) {
      if (missingAsNotFound) {
        await _writeError(response, HttpStatus.notFound, 'request_not_found');
      } else {
        await _writeError(
          response,
          HttpStatus.forbidden,
          'request_rejected',
          includeMessageField: true,
        );
      }
      return null;
    }
    if (incoming.status == LanIncomingTransferRequestStatus.rejected) {
      await _writeError(
        response,
        HttpStatus.forbidden,
        'request_rejected',
        message: incoming.message,
        includeMessageField: true,
      );
      return null;
    }
    if (incoming.status != LanIncomingTransferRequestStatus.approved) {
      await _writeError(
        response,
        HttpStatus.preconditionFailed,
        'request_not_approved',
      );
      return null;
    }
    return incoming;
  }

  Future<void> _abortUploadOnServiceStopped({
    required HttpResponse response,
    required String incomingId,
    required LanIncomingTransferRequestStatus previousStatus,
    String? taskId,
    File? file,
  }) async {
    await deleteFileQuietly(file?.path);
    if (!_delegate.isDisposed) {
      if (taskId != null) {
        _delegate.updateTask(
          taskId,
          status: LanReceiveTaskStatus.failed,
          message: '接收服务已停止',
        );
      }
      _restoreUploadingStatusIfNeeded(incomingId, previousStatus);
    }
    await _writeServiceUnavailable(response);
  }

  Future<void> _writeError(
    HttpResponse response,
    int statusCode,
    String errorCode, {
    String? message,
    bool includeMessageField = false,
  }) {
    final body = <String, dynamic>{
      'ok': false,
      'error': errorCode,
      if (includeMessageField || message != null) 'message': message,
    };
    return writeJson(response, statusCode, body);
  }

  void _restoreUploadingStatusIfNeeded(
    String incomingId,
    LanIncomingTransferRequestStatus previousStatus,
  ) {
    if (_delegate.isDisposed) return;
    final current = _delegate.findIncomingRequest(incomingId);
    if (current != null &&
        current.status == LanIncomingTransferRequestStatus.uploading) {
      _delegate.updateIncomingRequest(incomingId, previousStatus);
    }
  }

  ({String? error, int? verifiedAtMs}) _precheckSignedUploadHeaders(
    HttpHeaders headers,
    Map<String, String> trustedPeerSecrets,
  ) {
    final parsed = LanReceiveSignatureVerifier.parseSignedHeaders(headers);
    if (parsed.error != null) {
      return (error: parsed.error, verifiedAtMs: null);
    }
    final secret = trustedPeerSecrets[parsed.peerId];
    if (secret == null || secret.trim().isEmpty) {
      return (error: 'unknown_peer', verifiedAtMs: null);
    }
    return (error: null, verifiedAtMs: parsed.nowMs);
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
    File? file,
  }) async {
    await deleteFileQuietly(file?.path);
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
    response.persistentConnection = false;
    await _writeError(response, statusCode, errorCode);
  }

  Future<Map<String, dynamic>?> _decodeJsonBody(HttpRequest request) async {
    final declaredLength = request.contentLength;
    if (declaredLength > _maxJsonBodyBytes) {
      await _writeError(
        request.response,
        HttpStatus.requestEntityTooLarge,
        'body_too_large',
      );
      return null;
    }
    final builder = BytesBuilder(copy: false);
    try {
      await for (final chunk in _timeoutStream(request, '请求体读取超时')) {
        if (builder.length + chunk.length > _maxJsonBodyBytes) {
          await _writeError(
            request.response,
            HttpStatus.requestEntityTooLarge,
            'body_too_large',
          );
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
      await _writeError(
        request.response,
        HttpStatus.requestTimeout,
        'request_timeout',
      );
      return null;
    } catch (_) {
      await _writeError(request.response, HttpStatus.badRequest, 'bad_json');
      return null;
    }
  }

  ({bool valid, String? value}) _readOptionalString(Object? raw) {
    if (raw == null) return (valid: true, value: null);
    if (raw is String) return (valid: true, value: raw);
    return (valid: false, value: null);
  }

  ({bool valid, int? value}) _readOptionalInt(Object? raw) {
    if (raw == null) return (valid: true, value: null);
    if (raw is int) return (valid: true, value: raw);
    if (raw is num && raw.isFinite && raw == raw.toInt()) {
      return (valid: true, value: raw.toInt());
    }
    return (valid: false, value: null);
  }

  ({bool valid, List<String> value}) _readOptionalStringList(Object? raw) {
    if (raw == null) return (valid: true, value: const []);
    if (raw is! List) return (valid: false, value: const []);
    final result = <String>[];
    for (final item in raw) {
      if (item is! String) return (valid: false, value: const []);
      final trimmed = item.trim();
      if (trimmed.isNotEmpty) {
        result.add(trimmed);
      }
    }
    return (valid: true, value: List<String>.unmodifiable(result));
  }

  ({bool valid, Map<String, String> value}) _readOptionalStringMap(
      Object? raw) {
    if (raw == null) return (valid: true, value: const {});
    if (raw is! Map) return (valid: false, value: const {});
    final result = <String, String>{};
    for (final entry in raw.entries) {
      if (entry.key is! String || entry.value is! String) {
        return (valid: false, value: const {});
      }
      final key = (entry.key as String).trim();
      final value = (entry.value as String).trim();
      if (key.isNotEmpty && value.isNotEmpty) {
        result[key] = value;
      }
    }
    return (valid: true, value: result);
  }

  Future<void> _writeBadRequest(HttpResponse response) {
    return writeJson(response, HttpStatus.badRequest, const {
      'ok': false,
      'error': 'bad_request',
    });
  }

  Future<void> _writeDuplicateHeader(HttpResponse response, String headerName) {
    return writeJson(response, HttpStatus.badRequest, {
      'ok': false,
      'error': 'duplicate_header',
      'header': headerName,
    });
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
