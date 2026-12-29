import '../models/overlay_snapshot.dart';

class GrenadeCluster {
  const GrenadeCluster(this.members);

  final List<OverlayGrenadeItem> members;

  OverlayGrenadeItem get anchor => members.first;

  bool containsGrenade(int grenadeId) {
    return members.any((grenade) => grenade.id == grenadeId);
  }
}

// 提供悬浮窗道具点位确定性排序与邻近聚类分组能力
class GrenadeClusterService {
  static const double defaultThreshold = 0.03;

  static int compareGrenades(OverlayGrenadeItem a, OverlayGrenadeItem b) {
    final byY = a.yRatio.compareTo(b.yRatio);
    if (byY != 0) return byY;

    final byX = a.xRatio.compareTo(b.xRatio);
    if (byX != 0) return byX;

    return a.id.compareTo(b.id);
  }

  static List<OverlayGrenadeItem> sortGrenades(
    Iterable<OverlayGrenadeItem> grenades,
  ) {
    final sorted = grenades.toList()..sort(compareGrenades);
    return sorted;
  }

  // 按排序顺序贪心聚类，仅将平方距离严格小于阈值平方的点位并入同一锚点簇
  static List<GrenadeCluster> buildClusters(
    Iterable<OverlayGrenadeItem> grenades, {
    double threshold = defaultThreshold,
  }) {
    final sorted = sortGrenades(grenades);
    if (sorted.isEmpty) return const [];

    final thresholdSq = threshold * threshold;
    final clusters = <GrenadeCluster>[];
    final used = List<bool>.filled(sorted.length, false);

    for (var i = 0; i < sorted.length; i++) {
      if (used[i]) continue;

      final anchor = sorted[i];
      final members = <OverlayGrenadeItem>[anchor];
      used[i] = true;

      for (var j = i + 1; j < sorted.length; j++) {
        if (used[j]) continue;

        final candidate = sorted[j];
        final dx = anchor.xRatio - candidate.xRatio;
        final dy = anchor.yRatio - candidate.yRatio;
        if (dx * dx + dy * dy < thresholdSq) {
          members.add(candidate);
          used[j] = true;
        }
      }

      clusters.add(GrenadeCluster(List.unmodifiable(members)));
    }

    return List.unmodifiable(clusters);
  }

  static GrenadeCluster? findClusterForGrenade(
    Iterable<GrenadeCluster> clusters,
    OverlayGrenadeItem? grenade,
  ) {
    if (grenade == null) return null;
    for (final cluster in clusters) {
      if (cluster.containsGrenade(grenade.id)) {
        return cluster;
      }
    }
    return null;
  }
}
