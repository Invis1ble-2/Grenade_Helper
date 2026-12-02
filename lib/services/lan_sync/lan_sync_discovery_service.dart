import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// 局域网发现的接收端设备摘要
class LanDiscoveryDevice {
  final String host;
  final int port;
  final String nodeId;
  final String displayName;
  final bool requireAuthForUpload;
  final int trustedPeerCount;

  const LanDiscoveryDevice({
    required this.host,
    required this.port,
    required this.nodeId,
    required this.displayName,
    required this.requireAuthForUpload,
    required this.trustedPeerCount,
  });

  String get deviceId => nodeId;
  String get deviceName => displayName;
}

/// 局域网同网段服务探测服务
class LanSyncDiscoveryService {
  static const String healthPath = '/v1/health';
  static const String _receiverServiceName = 'grenade_helper_lan_sync_receiver';

  Future<List<LanDiscoveryDevice>> scan({
    required List<String> localIps,
    int port = 39527,
    Duration timeout = const Duration(milliseconds: 450),
    int concurrency = 48,
    bool Function()? isCancelled,
    void Function(void Function() abort)? onRegisterAbort,
  }) async {
    if (isCancelled?.call() ?? false) return const [];
    final candidates = _buildCandidateHosts(localIps);
    if (candidates.isEmpty) return const [];

    final results = <LanDiscoveryDevice>[];
    final client = HttpClient()..connectionTimeout = timeout;
    onRegisterAbort?.call(() => client.close(force: true));
    try {
      for (var i = 0; i < candidates.length; i += concurrency) {
        if (isCancelled?.call() ?? false) break;
        final batch = candidates.skip(i).take(concurrency);
        final found = await Future.wait(
          batch.map((host) => _probeHost(client, host, port, timeout)),
        );
        if (isCancelled?.call() ?? false) break;
        results.addAll(found.whereType<LanDiscoveryDevice>());
      }
    } finally {
      onRegisterAbort?.call(() {});
      client.close(force: true);
    }

    results.sort((a, b) => a.host.compareTo(b.host));
    return results;
  }

  List<String> _buildCandidateHosts(List<String> localIps) {
    final prefixes = <String>{};
    final localSet = localIps.toSet();
    for (final ip in localIps) {
      final parts = ip.split('.');
      if (parts.length != 4) continue;
      prefixes.add('${parts[0]}.${parts[1]}.${parts[2]}.');
    }
    if (prefixes.isEmpty) return const [];

    final candidates = <String>[];
    for (final prefix in prefixes) {
      for (var i = 1; i <= 254; i++) {
        final host = '$prefix$i';
        if (!localSet.contains(host)) {
          candidates.add(host);
        }
      }
    }
    return candidates;
  }

  static String _readTrimmedString(Object? raw) {
    return raw is String ? raw.trim() : '';
  }

  static int? _readFiniteIntOrNull(Object? raw) {
    if (raw is int) return raw;
    if (raw is num && raw.isFinite) return raw.toInt();
    return null;
  }

  Future<LanDiscoveryDevice?> _probeHost(
    HttpClient client,
    String host,
    int port,
    Duration timeout,
  ) async {
    try {
      final uri = Uri(scheme: 'http', host: host, port: port, path: healthPath);
      final req = await client.getUrl(uri).timeout(timeout);
      final resp = await req.close().timeout(timeout);
      if (resp.statusCode != 200) return null;

      final body = await utf8.decoder.bind(resp).join().timeout(timeout);
      final decoded = jsonDecode(body);
      if (decoded is! Map || decoded['ok'] != true) return null;
      final service = _readTrimmedString(decoded['service']);
      if (service != _receiverServiceName) return null;

      final parsedPort = _readFiniteIntOrNull(decoded['port']);
      final resolvedPort =
          (parsedPort != null && parsedPort > 0 && parsedPort <= 65535)
              ? parsedPort
              : port;
      final primaryNodeId = _readTrimmedString(decoded['nodeId']);
      final nodeId = primaryNodeId.isNotEmpty
          ? primaryNodeId
          : _readTrimmedString(decoded['deviceId']);
      final primaryDisplayName = _readTrimmedString(decoded['displayName']);
      final displayName = primaryDisplayName.isNotEmpty
          ? primaryDisplayName
          : _readTrimmedString(decoded['deviceName']);
      final parsedTrustedCount =
          _readFiniteIntOrNull(decoded['trustedPeerCount']);

      return LanDiscoveryDevice(
        host: host,
        port: resolvedPort,
        nodeId: nodeId,
        displayName: displayName,
        requireAuthForUpload: decoded['requireAuthForUpload'] == true,
        trustedPeerCount:
            (parsedTrustedCount != null && parsedTrustedCount >= 0)
                ? parsedTrustedCount
                : 0,
      );
    } catch (_) {
      return null;
    }
  }
}
