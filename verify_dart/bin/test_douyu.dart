import 'dart:async';
import 'dart:io';

import 'package:simple_live_core/src/douyu_site.dart';

Future<void> main(List<String> args) async {
  final roomId = args.isNotEmpty ? args[0] : "138243";
  final site = DouyuSite();

  final detail = await site.getRoomDetail(roomId: roomId);
  print("房间: ${detail.title} | 主播: ${detail.userName} | 在播: ${detail.status} | 开播: ${detail.showTime}");
  print("封面: ${detail.cover}");

  final qualities = await site.getPlayQualites(detail: detail);
  for (var q in qualities) {
    final d = q.data as DouyuPlayData;
    print("清晰度: ${q.quality} rate=${d.rate} cdns=${d.cdns.join(",")}");
  }

  if (qualities.isNotEmpty) {
    final target = qualities.firstWhere(
      (q) => q.quality.contains("蓝光"),
      orElse: () => qualities.first,
    );
    final urls = await site.getPlayUrls(detail: detail, quality: target);
    print("播放地址(${target.quality}) 数量=${urls.urls.length}");
    for (var u in urls.urls) {
      print("  ${u.substring(0, u.length > 110 ? 110 : u.length)}");
    }
    if (urls.urls.isNotEmpty) {
      final client = HttpClient();
      final req = await client.getUrl(Uri.parse(urls.urls.first));
      req.headers.set("User-Agent", "Mozilla/5.0");
      final resp = await req.close();
      final first = await resp.first.timeout(
        const Duration(seconds: 10),
        onTimeout: () => <int>[],
      );
      print("拉流: status=${resp.statusCode} type=${resp.headers.contentType} "
          "first=${first.take(4).toList()}");
      client.close(force: true);
    }
  }

  print("--- 弹幕 12s ---");
  final danmaku = site.getDanmaku();
  var count = 0;
  danmaku.onReady = () => print("弹幕已连接");
  danmaku.onClose = (m) => print("弹幕断开: $m");
  danmaku.onMessage = (m) {
    count++;
    if (count <= 8) {
      print("${m.userName}: ${m.message}");
    }
  };
  await danmaku.start(roomId);
  await Future.delayed(const Duration(seconds: 12));
  print("共收到 $count 条 chatmsg");
  await danmaku.stop();
  exit(0);
}
