import 'dart:io';
import 'dart:math' as math;

import '../lan_sync_auth.dart';

/// 局域网上传请求的 HMAC 签名与防重放校验器
class LanReceiveSignatureVerifier {
  static const Duration _maxClockSkew = Duration(minutes: 5);
  static const Duration _nonceTtl = Duration(minutes: 10);

  final Map<String, int> _nonceSeenAt = <String, int>{};

  static ({String? value, bool duplicate}) readSingleHeader(
    HttpHeaders headers,
    String name,
  ) {
    final values = headers[name];
    if (values == null || values.isEmpty) {
      return (value: null, duplicate: false);
    }
    if (values.length > 1) {
      return (value: null, duplicate: true);
    }
    return (value: values.first, duplicate: false);
  }

  static ({
    String? error,
    String peerId,
    String tsRaw,
    String nonce,
    String bodyShaHeader,
    String sign,
    int nowMs,
  }) parseSignedHeaders(
    HttpHeaders headers, {
    int? verifiedAtMs,
  }) {
    const empty = (
      error: null,
      peerId: '',
      tsRaw: '',
      nonce: '',
      bodyShaHeader: '',
      sign: '',
      nowMs: 0,
    );
    final peerIdHeader = readSingleHeader(headers, 'x-lan-peer-id');
    final tsHeader = readSingleHeader(headers, 'x-lan-ts');
    final nonceHeader = readSingleHeader(headers, 'x-lan-nonce');
    final bodyShaRaw = readSingleHeader(headers, 'x-lan-body-sha256');
    final signRaw = readSingleHeader(headers, 'x-lan-sign');
    if (peerIdHeader.duplicate ||
        tsHeader.duplicate ||
        nonceHeader.duplicate ||
        bodyShaRaw.duplicate ||
        signRaw.duplicate) {
      return (
        error: 'duplicate_signature_headers',
        peerId: empty.peerId,
        tsRaw: empty.tsRaw,
        nonce: empty.nonce,
        bodyShaHeader: empty.bodyShaHeader,
        sign: empty.sign,
        nowMs: empty.nowMs,
      );
    }

    final peerId = peerIdHeader.value?.trim() ?? '';
    final tsRaw = tsHeader.value?.trim() ?? '';
    final nonce = nonceHeader.value?.trim() ?? '';
    final bodyShaHeader = (bodyShaRaw.value?.trim() ?? '').toLowerCase();
    final sign = (signRaw.value?.trim() ?? '').toLowerCase();
    if (peerId.isEmpty ||
        tsRaw.isEmpty ||
        nonce.isEmpty ||
        bodyShaHeader.isEmpty ||
        sign.isEmpty) {
      return (
        error: 'missing_signature_headers',
        peerId: peerId,
        tsRaw: tsRaw,
        nonce: nonce,
        bodyShaHeader: bodyShaHeader,
        sign: sign,
        nowMs: 0,
      );
    }

    final ts = int.tryParse(tsRaw);
    if (ts == null) {
      return (
        error: 'invalid_timestamp',
        peerId: peerId,
        tsRaw: tsRaw,
        nonce: nonce,
        bodyShaHeader: bodyShaHeader,
        sign: sign,
        nowMs: 0,
      );
    }
    final now = verifiedAtMs ?? DateTime.now().millisecondsSinceEpoch;
    if ((now - ts).abs() > _maxClockSkew.inMilliseconds) {
      return (
        error: 'timestamp_out_of_range',
        peerId: peerId,
        tsRaw: tsRaw,
        nonce: nonce,
        bodyShaHeader: bodyShaHeader,
        sign: sign,
        nowMs: now,
      );
    }

    return (
      error: null,
      peerId: peerId,
      tsRaw: tsRaw,
      nonce: nonce,
      bodyShaHeader: bodyShaHeader,
      sign: sign,
      nowMs: now,
    );
  }

  void _cleanupNonceCache(int nowMs) {
    final expiryBefore = nowMs - _nonceTtl.inMilliseconds;
    _nonceSeenAt.removeWhere((_, ts) => ts < expiryBefore);
  }

  String? verifyUploadSignature({
    required String method,
    required String path,
    required List<int> bodyBytes,
    required HttpHeaders headers,
    required Map<String, String> trustedPeerSecrets,
  }) {
    return verifyUploadSignatureWithBodyHash(
      method: method,
      path: path,
      actualBodySha256Hex: LanSyncAuth.sha256Hex(bodyBytes),
      headers: headers,
      trustedPeerSecrets: trustedPeerSecrets,
    );
  }

  String? verifyUploadSignatureWithBodyHash({
    required String method,
    required String path,
    required String actualBodySha256Hex,
    required HttpHeaders headers,
    required Map<String, String> trustedPeerSecrets,
    int? verifiedAtMs,
  }) {
    final parsed = parseSignedHeaders(headers, verifiedAtMs: verifiedAtMs);
    if (parsed.error != null) return parsed.error;

    final now = math.max(DateTime.now().millisecondsSinceEpoch, parsed.nowMs);
    final peerId = parsed.peerId;
    final tsRaw = parsed.tsRaw;
    final nonce = parsed.nonce;
    final bodyShaHeader = parsed.bodyShaHeader;
    final sign = parsed.sign;

    _cleanupNonceCache(now);
    final nonceKey = '$peerId|$nonce';
    if (_nonceSeenAt.containsKey(nonceKey)) {
      return 'replayed_nonce';
    }

    final secret = trustedPeerSecrets[peerId];
    if (secret == null || secret.trim().isEmpty) {
      return 'unknown_peer';
    }

    final actualBodySha = actualBodySha256Hex.trim().toLowerCase();
    if (!LanSyncAuth.constantTimeEquals(bodyShaHeader, actualBodySha)) {
      return 'body_hash_mismatch';
    }

    final payload = LanSyncAuth.buildSigningPayload(
      method: method,
      path: path,
      timestampMs: tsRaw,
      nonce: nonce,
      bodySha256: bodyShaHeader,
      peerId: peerId,
    );
    final expectedSign = LanSyncAuth.hmacSha256Hex(
      secret: secret,
      payload: payload,
    ).toLowerCase();
    if (!LanSyncAuth.constantTimeEquals(sign, expectedSign)) {
      return 'bad_signature';
    }

    _nonceSeenAt[nonceKey] = now;
    return null;
  }
}
