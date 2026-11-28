import 'package:get/get.dart';
import 'package:simple_live_tv_app/app/constant.dart';
import 'package:simple_live_tv_app/app/sites.dart';
import 'package:simple_live_tv_app/services/local_storage_service.dart';
import 'package:simple_live_core/simple_live_core.dart';

/// 斗鱼登录态管理（TV 端）。
class DouyuAccountService extends GetxService {
  static DouyuAccountService get instance =>
      Get.find<DouyuAccountService>();

  var cookie = "";
  var logined = false.obs;
  var name = "未登录".obs;

  @override
  void onInit() {
    cookie = LocalStorageService.instance
        .getValue(LocalStorageService.kDouyuCookie, "");
    logined.value = DouyuLogin.hasLogin(cookie);
    name.value = _readName(cookie);
    setSite();
    super.onInit();
  }

  DouyuSite get _site =>
      Sites.allSites[Constant.kDouyu]!.liveSite as DouyuSite;

  void setSite() {
    _site.setCookie(cookie);
  }

  void setCookie(String cookie) {
    this.cookie = cookie;
    LocalStorageService.instance
        .setValue(LocalStorageService.kDouyuCookie, cookie);
    logined.value = DouyuLogin.hasLogin(cookie);
    name.value = _readName(cookie);
    setSite();
  }

  void clearCookie() {
    setCookie("");
  }

  String _readName(String cookie) {
    if (cookie.isEmpty) {
      return "未登录";
    }
    for (var part in cookie.split(";")) {
      final index = part.indexOf("=");
      if (index <= 0) {
        continue;
      }
      final key = part.substring(0, index).trim();
      final value = part.substring(index + 1).trim();
      if (key != "acf_nickname" && key != "acf_username") {
        continue;
      }
      if (value.isEmpty) {
        continue;
      }
      try {
        return Uri.decodeComponent(value);
      } catch (_) {
        return value;
      }
    }
    return "已登录";
  }
}
