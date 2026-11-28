import 'dart:io';

import 'package:simple_live_core/src/danmaku/douyu_danmaku.dart';
import 'package:simple_live_core/src/douyu_site.dart';

Future<void> main() async {
  final site = DouyuSite();
  final danmaku = site.getDanmaku() as DouyuDanmaku;
  await danmaku.start("138243");
  await Future.delayed(const Duration(seconds: 3));
  try {
    await danmaku.send("测试");
    print("send: unexpectedly ok");
  } catch (e) {
    print("send rejected as expected: $e");
  }
  await danmaku.stop();
  exit(0);
}
