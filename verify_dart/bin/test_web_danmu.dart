import 'dart:io';

import 'package:simple_live_core/src/danmaku/douyu_danmaku.dart';
import 'package:simple_live_core/src/douyu_site.dart';

const cookie =
    "dy_did=1ba149bd8cb5258b06f3eb1400061701; acf_did=1ba149bd8cb5258b06f3eb1400061701; "
    "acf_username=722249183; acf_uid=722249183; acf_ltkid=12415163; acf_biz=1; acf_ct=0; "
    "acf_stk=8c95aa32a50e10a1; "
    "acf_dmjwt_token=eyJ0eXAiOiJKV1QiLCJhbGciOiJtZDUifQ.eyJ1aWQiOjcyMjI0OTE4MywiY3QiOjAsInN1YiI6InN0IiwiYXVkIjpbImRtIiwibm9uZSJdLCJiaXoiOjEsImx0a2lkIjoxMjQxNTE2Mywic3RrIjoiOGM5NWFhMzJhNTBlMTBhMSIsImV4cCI6MTc5NjIyMTE3MywiaWF0IjoxNzk1NjE2MzczLCJrZXkiOiJkeS1qd3QtbWQ1In0.M2FmNWM5MTVjNDJjYjQyNDgzNTYzOTI1Y2FmMzMyNzE";

Future<void> main() async {
  final site = DouyuSite();
  site.setCookie(cookie);
  final danmaku = site.getDanmaku() as DouyuDanmaku;
  var count = 0;
  danmaku.onReady = () => print("ready");
  danmaku.onClose = (m) => print("close: $m");
  danmaku.onMessage = (m) {
    count++;
    if (count <= 5) {
      print("${m.userName}: ${m.message}");
    }
  };
  await danmaku.start("6979222");
  await Future.delayed(const Duration(seconds: 15));
  print("total chat in 15s: $count");
  await danmaku.stop();
  exit(0);
}
