class AreaTagSyncSummary {
  final int processedGrenades;
  final int matchedGrenades;
  final int addedLinks;
  final int removedLinks;

  const AreaTagSyncSummary({
    required this.processedGrenades,
    required this.matchedGrenades,
    required this.addedLinks,
    required this.removedLinks,
  });
}

class AutoTagSummary extends AreaTagSyncSummary {
  final Map<String, int> areaMatches;

  const AutoTagSummary({
    required super.processedGrenades,
    required super.matchedGrenades,
    required super.addedLinks,
    required super.removedLinks,
    required this.areaMatches,
  });
}
