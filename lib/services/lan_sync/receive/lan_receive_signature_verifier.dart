import 'dart:io';
import 'dart:math' as math;

import '../lan_sync_auth.dart';

// 已解析的局域网签名请求头结构
class ParsedLanSignedHeaders {
  final String? error;
  final String peerId;
  final String tsRaw;
  final String nonce;
  final String bodyShaHeader;
  final String sign;
  final int nowMs;

  const ParsedLanSignedHeaders({
    this.error,
    this.peerId = '',
    this.tsRaw = '',
    this.nonce = '',
    this.bodyShaHeader = '',
    this.sign = '',
    this.nowMs = 0,
  });
}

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

  static ParsedLanSignedHeaders parseSignedHeaders(
    HttpHeaders headers, {
    int? verifiedAtMs,
  }) {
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
      return const ParsedLanSignedHeaders(error: 'duplicate_signature_headers');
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
      return ParsedLanSignedHeaders(
        error: 'missing_signature_headers',
        peerId: peerId,
        tsRaw: tsRaw,
        nonce: nonce,
        bodyShaHeader: bodyShaHeader,
        sign: sign,
      );
    }

    final ts = int.tryParse(tsRaw);
    if (ts == null) {
      return ParsedLanSignedHeaders(
        error: 'invalid_timestamp',
        peerId: peerId,
        tsRaw: tsRaw,
        nonce: nonce,
        bodyShaHeader: bodyShaHeader,
        sign: sign,
      );
    }
    final now = verifiedAtMs ?? DateTime.now().millisecondsSinceEpoch;
    return ParsedLanSignedHeaders(
      error: (now - ts).abs() > _maxClockSkew.inMilliseconds
          ? 'timestamp_out_of_range'
          : null,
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
