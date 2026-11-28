import 'dart:io';

import 'package:simple_live_core/src/douyu_site.dart';

Future<void> main() async {
  final site = DouyuSite();
  final anchors = await site.searchAnchors("联盟");
  print("anchors=${anchors.items.length} hasMore=${anchors.hasMore}");
  for (var a in anchors.items.take(3)) {
    print("  ${a.userName} ${a.roomId} live=${a.liveStatus}");
  }
  final rooms = await site.searchRooms("英雄联盟");
  print("rooms=${rooms.items.length}");
  for (var r in rooms.items.take(3)) {
    print("  ${r.userName}: ${r.title}");
  }
  exit(0);
}
