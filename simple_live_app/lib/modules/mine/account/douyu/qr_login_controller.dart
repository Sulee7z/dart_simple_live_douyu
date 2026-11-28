import 'dart:async';

import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:simple_live_app/app/constant.dart';
import 'package:simple_live_app/app/log.dart';
import 'package:simple_live_app/app/sites.dart';
import 'package:simple_live_app/services/douyu_account_service.dart';
import 'package:simple_live_core/simple_live_core.dart';

enum DouyuQRStatus {
  loading,
  unscanned,
  scanned,
  expired,
  failed,
  success,
}

class DouyuQRLoginController extends GetxController {
  DouyuSite get _site =>
      Sites.allSites[Constant.kDouyu]!.liveSite as DouyuSite;

  Timer? _timer;
  String _key = "";

  var qrcodeUrl = "".obs;
  var status = DouyuQRStatus.loading.obs;
  var message = "".obs;

  @override
  void onInit() {
    loadQRCode();
    super.onInit();
  }

  Future<void> loadQRCode() async {
    _timer?.cancel();
    status.value = DouyuQRStatus.loading;
    message.value = "";
    try {
      final qr = await _site.createLoginQr();
      _key = qr.key;
      qrcodeUrl.value = qr.url;
      status.value = DouyuQRStatus.unscanned;
      _timer = Timer.periodic(const Duration(seconds: 2), (_) => poll());
    } catch (e) {
      Log.logPrint(e);
      status.value = DouyuQRStatus.failed;
      message.value = e.toString();
    }
  }

  Future<void> poll() async {
    if (_key.isEmpty) {
      return;
    }
    try {
      final result = await _site.pollLogin(_key);
      switch (result.status) {
        case DouyuLoginStatus.success:
          _timer?.cancel();
          _timer = null;
          status.value = DouyuQRStatus.success;
          message.value = "登录成功";
          DouyuAccountService.instance.setCookie(result.cookie ?? "");
          SmartDialog.showToast("斗鱼登录成功");
          await Future.delayed(const Duration(milliseconds: 600));
          Get.back();
          break;
        case DouyuLoginStatus.scanned:
          status.value = DouyuQRStatus.scanned;
          message.value = result.message;
          break;
        case DouyuLoginStatus.expired:
          _timer?.cancel();
          _timer = null;
          status.value = DouyuQRStatus.expired;
          message.value = result.message;
          break;
        case DouyuLoginStatus.pending:
          status.value = DouyuQRStatus.unscanned;
          message.value = result.message;
          break;
        case DouyuLoginStatus.error:
          status.value = DouyuQRStatus.failed;
          message.value = result.message;
          break;
      }
    } catch (e) {
      // 网络抖动不直接判失败，交给下一轮
      Log.logPrint(e);
    }
  }

  @override
  void onClose() {
    _timer?.cancel();
    super.onClose();
  }
}
