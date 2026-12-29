// 解析后的语义化版本结构
class ParsedSemVer {
  final List<int> coreParts;
  final List<String> prereleaseParts;

  const ParsedSemVer(this.coreParts, this.prereleaseParts);
}

final RegExp _digitsOnlyRegex = RegExp(r'^\d+$');

// 解析语义化版本号，非法输入返回 null
ParsedSemVer? parseSemVer(String version) {
  var normalized = version.trim();
  if (normalized.isEmpty) return null;
  if (normalized.startsWith('v') || normalized.startsWith('V')) {
    normalized = normalized.substring(1).trim();
  }
  final buildIndex = normalized.indexOf('+');
  if (buildIndex != -1) {
    normalized = normalized.substring(0, buildIndex);
  }
  if (normalized.isEmpty) return null;

  final dashIndex = normalized.indexOf('-');
  final String coreRaw;
  final List<String> prereleaseParts;
  if (dashIndex != -1) {
    coreRaw = normalized.substring(0, dashIndex);
    final preRaw = normalized.substring(dashIndex + 1);
    if (preRaw.isEmpty) return null;
    prereleaseParts = preRaw.split('.');
    if (prereleaseParts.any((part) => part.isEmpty)) return null;
  } else {
    coreRaw = normalized;
    prereleaseParts = const [];
  }

  if (coreRaw.isEmpty) return null;
  final coreParts = <int>[];
  for (final part in coreRaw.split('.')) {
    if (!_digitsOnlyRegex.hasMatch(part)) return null;
    final parsed = int.tryParse(part);
    if (parsed == null) return null;
    coreParts.add(parsed);
  }
  return ParsedSemVer(coreParts, prereleaseParts);
}

// 比较两个已解析的语义化版本，返回 -1 / 0 / 1
int compareParsedSemVer(ParsedSemVer a, ParsedSemVer b) {
  final maxCoreLen = a.coreParts.length > b.coreParts.length
      ? a.coreParts.length
      : b.coreParts.length;
  for (var i = 0; i < maxCoreLen; i++) {
    final p1 = i < a.coreParts.length ? a.coreParts[i] : 0;
    final p2 = i < b.coreParts.length ? b.coreParts[i] : 0;
    if (p1 != p2) return p1 > p2 ? 1 : -1;
  }

  final pre1 = a.prereleaseParts;
  final pre2 = b.prereleaseParts;
  if (pre1.isEmpty && pre2.isEmpty) return 0;
  if (pre1.isEmpty) return 1;
  if (pre2.isEmpty) return -1;

  final minPreLen = pre1.length < pre2.length ? pre1.length : pre2.length;
  for (var i = 0; i < minPreLen; i++) {
    final seg1 = pre1[i];
    final seg2 = pre2[i];
    final isNum1 = _digitsOnlyRegex.hasMatch(seg1);
    final isNum2 = _digitsOnlyRegex.hasMatch(seg2);
    if (isNum1 && isNum2) {
      final cmp = BigInt.parse(seg1).compareTo(BigInt.parse(seg2));
      if (cmp != 0) return cmp > 0 ? 1 : -1;
    } else if (isNum1 != isNum2) {
      return isNum1 ? -1 : 1;
    } else {
      final cmp = seg1.compareTo(seg2);
      if (cmp != 0) return cmp > 0 ? 1 : -1;
    }
  }
  return pre1.length.compareTo(pre2.length).sign;
}

// 比较两个版本字符串，无法解析的版本视作最小
int compareSemVerStrings(String v1, String v2) {
  final parsed1 = parseSemVer(v1);
  final parsed2 = parseSemVer(v2);
  if (parsed1 == null && parsed2 == null) return 0;
  if (parsed1 == null) return -1;
  if (parsed2 == null) return 1;
  return compareParsedSemVer(parsed1, parsed2);
}

// 仅当双方均合法且 latest 严格高于 current 时返回 true
bool isNewerSemVer(String latest, String current) {
  final latestParsed = parseSemVer(latest);
  final currentParsed = parseSemVer(current);
  if (latestParsed == null || currentParsed == null) return false;
  return compareParsedSemVer(latestParsed, currentParsed) > 0;
}
