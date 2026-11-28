import 'package:get/get.dart';
import 'package:simple_live_app/app/constant.dart';
import 'package:simple_live_app/app/sites.dart';
import 'package:simple_live_app/services/local_storage_service.dart';
import 'package:simple_live_core/simple_live_core.dart';

/// 斗鱼登录态管理。
///
/// Cookie 里的 `dy_did` 必须和取流签名用的 did 一致，否则斗鱼会把登录态
/// 当成游客（原画只能拿到蓝光4M）。[DouyuSite.setCookie] 负责对齐 did 并
/// 清空签名缓存，所以这里只要保证 Cookie 落盘 + 回填站点即可。
class DouyuAccountService extends GetxService {
  static DouyuAccountService get instance =>
      Get.find<DouyuAccountService>();

  /// 当前登录 Cookie（空串表示未登录）
  var cookie = "";

  /// 是否已登录（本地字段判断）
  var logined = false.obs;

  /// 昵称（从 acf_nickname 取，可能为空）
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

  /// 用 passport safeAuth 续期（失败保持原 Cookie）
  Future<bool> refresh() async {
    final ok = await _site.refreshLogin();
    if (ok) {
      setCookie(_site.cookie ?? "");
    }
    return ok;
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
