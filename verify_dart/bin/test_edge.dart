import 'dart:io';

import 'package:simple_live_core/src/douyu_site.dart';

Future<void> main() async {
  final site = DouyuSite();

  final detail = await site.getRoomDetail(roomId: "138243");
  final qualities = await site.getPlayQualites(detail: detail);
  final origin = qualities.firstWhere((q) => q.quality.contains("原画"));
  final urls = await site.getPlayUrls(detail: detail, quality: origin);
  final tag = urls.urls.isEmpty
      ? "-"
      : (urls.urls.first.contains("_4000") ? "4000(降级)" : "other");
  print("原画请求 -> ${urls.urls.length} 条, 档位=$tag");

  for (final rid in ["9999", "1"]) {
    try {
      final d = await site.getRoomDetail(roomId: rid);
      print("房间 $rid: ${d.title} status=${d.status} record=${d.isRecord}");
      final q = await site.getPlayQualites(detail: d);
      print("  qualities=${q.length}");
      if (q.isNotEmpty) {
        final u = await site.getPlayUrls(detail: d, quality: q.first);
        print("  urls=${u.urls.length}");
      }
    } catch (e) {
      print("房间 $rid 异常: $e");
    }
  }
  exit(0);
}
