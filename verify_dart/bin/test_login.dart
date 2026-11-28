import 'dart:io';

import 'package:simple_live_core/src/douyu_login.dart';
import 'package:simple_live_core/src/douyu_site.dart';

Future<void> main() async {
  final site = DouyuSite();
  final qr = await site.createLoginQr();
  print("qr url: ${qr.url}");
  print("qr key: ${qr.key} expire: ${qr.expiresIn}s");
  print("isLoggedIn: ${site.isLoggedIn}");

  final poll = await site.pollLogin(qr.key);
  print("poll1: ${poll.status} ${poll.message}");

  // 伪造 Cookie 续期应失败而不是抛异常
  site.setCookie("acf_auth=fake; acf_jwt_token=fake; dy_did=0123456789abcdef0123456789abcdef");
  print("isLoggedIn: ${site.isLoggedIn}");
  final refreshed = await site.refreshLogin();
  print("refresh(fake): $refreshed");

  await Future.delayed(const Duration(seconds: 2));
  final poll2 = await site.pollLogin(qr.key);
  print("poll2: ${poll2.status} ${poll2.message}");
  exit(0);
}
