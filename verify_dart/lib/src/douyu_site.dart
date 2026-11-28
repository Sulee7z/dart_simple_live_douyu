import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:html_unescape/html_unescape.dart';

import 'package:simple_live_core/src/common/http_client.dart';
import 'package:simple_live_core/src/danmaku/douyu_danmaku.dart';
import 'package:simple_live_core/src/douyu_login.dart';
import 'package:simple_live_core/src/interface/live_danmaku.dart';
import 'package:simple_live_core/src/interface/live_site.dart';
import 'package:simple_live_core/src/model/live_anchor_item.dart';
import 'package:simple_live_core/src/model/live_category.dart';
import 'package:simple_live_core/src/model/live_category_result.dart';
import 'package:simple_live_core/src/model/live_message.dart';
import 'package:simple_live_core/src/model/live_play_quality.dart';
import 'package:simple_live_core/src/model/live_play_url.dart';
import 'package:simple_live_core/src/model/live_room_detail.dart';
import 'package:simple_live_core/src/model/live_room_item.dart';
import 'package:simple_live_core/src/model/live_search_result.dart';

/// 斗鱼站点实现。
///
/// 拉流走网页端 `getEncryption + getH5PlayV1`：
///   - `getEncryption` 下发签名材料（key / rand_str / enc_time / enc_data）；
///   - `auth` 是可离线复算的 MD5 链，不依赖 quickjs；
///   - `getH5PlayV1` 会按请求的 rate 返回**服务端真实档位**，档位以响应里的
///     `data.rate` 为准（未登录时原画会被降级成蓝光4M）。
///
/// 房间信息走 `betard/{rid}`，一次拿全标题/封面/开播状态/开播时间，不需要签名。
class DouyuSite implements LiveSite {
  @override
  String id = "douyu";

  @override
  String name = "斗鱼直播";

  static const String _desktopUa =
      "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36";

  static const String _origin = "https://www.douyu.com";

  /// 登录 Cookie（可选）。
  ///
  /// 只认 H5 会话：`acf_auth` 与 `acf_jwt_token` 必须同时存在；
  /// 也可只放 `dy_auth`。`dy_did` / `acf_did` 会被强制对齐到本实例的 did，
  /// 否则斗鱼会把登录态当成游客。
  String? cookie;

  /// 32 位十六进制设备号，参与签名，必须与 Cookie 里的 dy_did 一致。
  late String _did = _randomDid();

  /// 扫码登录 / 登录态续期
  late final DouyuLogin login = DouyuLogin(did: () => _did);

  /// 签名材料缓存
  Map<String, dynamic>? _enc;
  int _encFetchedAt = 0;
  String _encDid = "";

  /// 是否已带登录态（本地字段判断，不发请求）
  bool get isLoggedIn => DouyuLogin.hasLogin(cookie ?? "");

  /// 申请登录二维码
  Future<DouyuQRCode> createLoginQr() => login.generateQr();

  /// 轮询扫码状态；成功后自动应用 Cookie
  Future<DouyuLoginResult> pollLogin(String key) async {
    final result = await login.poll(key);
    final value = result.cookie;
    if (value != null && value.isNotEmpty) {
      setCookie(value);
    }
    return result;
  }

  /// 用 passport safeAuth 续期；返回是否成功
  Future<bool> refreshLogin() async {
    final refreshed = await login.refresh(cookie ?? "");
    if (refreshed == null || refreshed.isEmpty) {
      return false;
    }
    setCookie(refreshed);
    return true;
  }

  @override
  LiveDanmaku getDanmaku() => DouyuDanmaku(
        cookieProvider: _socketCookie,
        userAgent: _desktopUa,
      );

  /// 收发弹幕用的完整 Cookie（补上当前 did，保留 acf_auth 等登录字段）
  String _socketCookie() {
    final fields = _parseCookie(cookie ?? "");
    fields["dy_did"] = _did;
    fields["acf_did"] = _did;
    return fields.entries.map((e) => "${e.key}=${e.value}").join("; ");
  }

  /// 设置登录 Cookie。传空串表示退出登录。
  void setCookie(String? raw) {
    cookie = raw;
    final fields = _parseCookie(raw ?? "");
    final did = fields["dy_did"] ?? fields["acf_did"];
    if (did != null && did.isNotEmpty) {
      _did = did;
    }
    _enc = null;
    _encFetchedAt = 0;
    _encDid = "";
  }

  @override
  Future<List<LiveCategory>> getCategores() async {
    List<LiveCategory> categories = [];
    var result = await HttpClient.instance.getJson(
      "https://m.douyu.com/api/cate/list",
    );
    var subCateList = result["data"]["cate2Info"] as List;
    for (var item in result["data"]["cate1Info"]) {
      var cate1Id = item["cate1Id"];
      var cate1Name = item["cate1Name"];
      List<LiveSubCategory> subCategories = [];
      subCateList.where((x) => x["cate1Id"] == cate1Id).forEach((element) {
        subCategories.add(
          LiveSubCategory(
            pic: element["icon"],
            id: element["cate2Id"].toString(),
            parentId: cate1Id.toString(),
            name: element["cate2Name"].toString(),
          ),
        );
      });
      categories.add(
        LiveCategory(
          id: cate1Id.toString(),
          name: cate1Name.toString(),
          children: subCategories,
        ),
      );
    }
    // 根据ID排序
    categories.sort((a, b) => int.parse(a.id).compareTo(int.parse(b.id)));

    return categories;
  }

  @override
  Future<LiveCategoryResult> getCategoryRooms(
    LiveSubCategory category, {
    int page = 1,
  }) async {
    var result = await HttpClient.instance.getJson(
      "https://www.douyu.com/gapi/rkc/directory/mixList/2_${category.id}/$page",
      queryParameters: {},
    );

    var items = <LiveRoomItem>[];
    for (var item in result['data']['rl']) {
      if (item["type"] != 1) {
        continue;
      }
      var roomItem = LiveRoomItem(
        cover: item['rs16'].toString(),
        online: item['ol'],
        roomId: item['rid'].toString(),
        title: item['rn'].toString(),
        userName: item['nn'].toString(),
      );
      items.add(roomItem);
    }
    var hasMore = page < result['data']['pgcnt'];
    return LiveCategoryResult(hasMore: hasMore, items: items);
  }

  @override
  Future<LiveCategoryResult> getRecommendRooms({int page = 1}) async {
    var result = await HttpClient.instance.getJson(
      "https://www.douyu.com/japi/weblist/apinc/allpage/6/$page",
      queryParameters: {},
    );

    var items = <LiveRoomItem>[];
    for (var item in result['data']['rl']) {
      if (item["type"] != 1) {
        continue;
      }
      var roomItem = LiveRoomItem(
        cover: item['rs16'].toString(),
        online: item['ol'],
        roomId: item['rid'].toString(),
        title: item['rn'].toString(),
        userName: item['nn'].toString(),
      );
      items.add(roomItem);
    }
    var hasMore = page < result['data']['pgcnt'];
    return LiveCategoryResult(hasMore: hasMore, items: items);
  }

  @override
  Future<LiveRoomDetail> getRoomDetail({required String roomId}) async {
    Map roomInfo = await _getRoomInfo(roomId);
    var biz = roomInfo["room_biz_all"];
    var hot = biz is Map ? biz["hot"] : null;
    var showStatus = _int(roomInfo["show_status"]);
    var videoLoop = _int(roomInfo["videoLoop"]);
    String? showTime = roomInfo["show_time"]?.toString();
    if (showTime == "0") {
      showTime = null;
    }

    return LiveRoomDetail(
      cover: roomInfo["room_pic"]?.toString() ?? "",
      online: int.tryParse(hot?.toString() ?? "") ?? 0,
      roomId: roomInfo["room_id"]?.toString() ?? roomId,
      title: roomInfo["room_name"]?.toString() ?? "",
      userName: roomInfo["owner_name"]?.toString() ?? "",
      userAvatar: roomInfo["owner_avatar"]?.toString() ?? "",
      introduction: roomInfo["show_details"]?.toString() ?? "",
      notice: "",
      status: showStatus == 1 && videoLoop != 1,
      danmakuData: roomInfo["room_id"]?.toString() ?? roomId,
      data: null,
      url: "https://www.douyu.com/$roomId",
      isRecord: videoLoop == 1,
      showTime: showTime,
    );
  }

  @override
  Future<List<LivePlayQuality>> getPlayQualites({
    required LiveRoomDetail detail,
  }) async {
    var data = await _requestPlayData(detail.roomId, -1, "");
    if (data == null) {
      return [];
    }
    var cdns = _parseCdns(data);
    var multirates = data["multirates"] as List? ?? [];

    List<LivePlayQuality> qualities = [];
    for (var item in multirates) {
      var rate = _int(item["rate"]);
      qualities.add(
        LivePlayQuality(
          quality: item["name"]?.toString() ?? "$rate",
          data: DouyuPlayData(rate, cdns),
        ),
      );
    }
    // 兜底：个别房间只给单档
    if (qualities.isEmpty) {
      qualities.add(
        LivePlayQuality(
          quality: "默认",
          data: DouyuPlayData(_int(data["rate"]), cdns),
        ),
      );
    }
    return qualities;
  }

  @override
  Future<LivePlayUrl> getPlayUrls({
    required LiveRoomDetail detail,
    required LivePlayQuality quality,
  }) async {
    var playData = quality.data as DouyuPlayData;
    var rate = playData.rate;
    var cdns = playData.cdns.isEmpty ? [""] : playData.cdns;

    /// 服务端会把请求的 rate 降级成有权档位，所以按「服务端确认的 rate」分组：
    /// 优先取与请求档位一致的那一组，其次取第一组。
    final groups = <int, List<String>>{};
    var matched = <String>[];

    for (var cdn in cdns) {
      var data = await _requestPlayData(detail.roomId, rate, cdn);
      if (data == null) {
        continue;
      }
      var url = _parsePlayUrl(data);
      if (url.isEmpty) {
        continue;
      }
      var applied = _int(data["rate"], fallback: -1);
      if (applied == rate) {
        if (!matched.contains(url)) {
          matched.add(url);
        }
        // 同档位拿到两条不同线路就够做失败了，不再继续请求
        if (matched.length >= 2) {
          break;
        }
      } else {
        var key = applied < 0 ? -2 : applied;
        groups.putIfAbsent(key, () => []);
        if (!groups[key]!.contains(url)) {
          groups[key]!.add(url);
        }
      }
    }

    var urls = matched;
    if (urls.isEmpty) {
      for (var entry in groups.values) {
        if (entry.isNotEmpty) {
          urls = entry;
          break;
        }
      }
    }

    return LivePlayUrl(
      urls: urls,
      headers: {
        "user-agent": _desktopUa,
        "referer": "https://www.douyu.com/",
      },
    );
  }

  @override
  Future<bool> getLiveStatus({required String roomId}) async {
    var roomInfo = await _getRoomInfo(roomId);
    return _int(roomInfo["show_status"]) == 1 &&
        _int(roomInfo["videoLoop"]) != 1;
  }

  @override
  Future<LiveSearchRoomResult> searchRooms(
    String keyword, {
    int page = 1,
  }) async {
    var result = await HttpClient.instance.getJson(
      "https://www.douyu.com/japi/search/api/searchShow",
      queryParameters: {"kw": keyword, "page": page, "pageSize": 20},
      header: _headers(""),
    );
    if (result['error'] != 0) {
      throw Exception(result['msg']);
    }
    var items = <LiveRoomItem>[];
    for (var item in result["data"]["relateShow"]) {
      var roomItem = LiveRoomItem(
        roomId: item["rid"].toString(),
        title: item["roomName"].toString(),
        cover: item["roomSrc"].toString(),
        userName: item["nickName"].toString(),
        online: parseHotNum(item["hot"].toString()),
      );
      items.add(roomItem);
    }
    var hasMore = result["data"]["relateShow"].isNotEmpty;
    return LiveSearchRoomResult(hasMore: hasMore, items: items);
  }

  @override
  Future<LiveSearchAnchorResult> searchAnchors(
    String keyword, {
    int page = 1,
  }) async {
    var result = await HttpClient.instance.getJson(
      "https://www.douyu.com/japi/search/api/searchUser",
      queryParameters: {
        "kw": keyword,
        "page": page,
        "pageSize": 20,
        "filterType": 1,
      },
      header: _headers(""),
    );

    var items = <LiveAnchorItem>[];
    for (var item in result["data"]["relateUser"]) {
      var liveStatus =
          (int.tryParse(item["anchorInfo"]["isLive"].toString()) ?? 0) == 1;
      var roomType = (int.tryParse(item["anchorInfo"]["roomType"].toString()) ?? 0);
      var roomItem = LiveAnchorItem(
        roomId: item["anchorInfo"]["rid"].toString(),
        avatar: item["anchorInfo"]["avatar"].toString(),
        userName: item["anchorInfo"]["nickName"].toString(),
        liveStatus: liveStatus && roomType == 0,
      );
      items.add(roomItem);
    }
    var hasMore = result["data"]["relateUser"].isNotEmpty;
    return LiveSearchAnchorResult(hasMore: hasMore, items: items);
  }

  @override
  Future<List<LiveSuperChatMessage>> getSuperChatMessage({
    required String roomId,
  }) {
    //尚不支持
    return Future.value([]);
  }

  // ------------------------------------------------------------------ 内部实现

  Future<Map> _getRoomInfo(String roomId) async {
    try {
      var result = await HttpClient.instance.getJson(
        "https://www.douyu.com/betard/$roomId",
        queryParameters: {},
        header: _headers(roomId),
      );
      if (result is String) {
        var decoded = json.decode(result);
        return decoded["room"] ?? decoded;
      }
      return result["room"] ?? result;
    } catch (_) {
      // betard 对不存在的房间会返回 HTML，改走 h5room 再试一次
      var result = await HttpClient.instance.getJson(
        "https://www.douyu.com/swf_api/h5room/$roomId",
        queryParameters: {},
        header: _headers(roomId),
      );
      if (result is String) {
        var decoded = json.decode(result);
        if (decoded["error"] != 0) {
          throw Exception("房间不存在: $roomId");
        }
        return decoded["data"];
      }
      if (result["error"] != 0) {
        throw Exception("房间不存在: $roomId");
      }
      return result["data"];
    }
  }

  /// 取签名材料，5 分钟内复用；expire_at 临近或 did 变更时重新取。
  Future<Map<String, dynamic>> _ensureEncryption({bool force = false}) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final cached = _enc;
    if (!force &&
        cached != null &&
        _encDid == _did &&
        now - _encFetchedAt < 300 &&
        _int(cached["expire_at"]) > now + 30 &&
        (cached["enc_data"]?.toString().isNotEmpty ?? false)) {
      return cached;
    }

    var result = await HttpClient.instance.getJson(
      "https://www.douyu.com/wgapi/livenc/liveweb/websec/getEncryption",
      queryParameters: {"did": _did},
      header: _headers(""),
    );
    final data = result["data"];
    if (result["error"] != 0 || data == null) {
      throw Exception("斗鱼签名接口返回异常: ${result["error"]} ${result["msg"]}");
    }
    _enc = Map<String, dynamic>.from(data as Map);
    _encFetchedAt = now;
    _encDid = _did;
    return _enc!;
  }

  Future<Map?> _requestPlayData(String roomId, int rate, String cdn) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final enc = await _ensureEncryption(force: attempt > 0);
        final ts = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        final form = _signForm(enc, roomId, rate, cdn, ts);
        final result = await HttpClient.instance.postJson(
          "https://www.douyu.com/lapi/live/getH5PlayV1/$roomId",
          data: form,
          header: _headers(roomId),
          formUrlEncoded: true,
        );
        if (result is! Map) {
          continue;
        }
        final code = _int(result["error"], fallback: _int(result["code"], fallback: -1));
        if (code != 0) {
          continue;
        }
        final data = result["data"];
        if (data is Map) {
          return Map<String, dynamic>.from(data);
        }
      } catch (_) {
        // 网络抖动或签名过期，换一份签名重试
      }
    }
    return null;
  }

  Map<String, String> _signForm(
    Map<String, dynamic> enc,
    String roomId,
    int rate,
    String cdn,
    int ts,
  ) {
    final key = enc["key"]?.toString() ?? "";
    final randStr = enc["rand_str"]?.toString() ?? "";
    final encTime = _int(enc["enc_time"]);
    final isSpecial = _int(enc["is_special"]);
    final suffix = isSpecial == 1 ? "" : "$roomId$ts";

    var secret = randStr;
    for (var i = 0; i < encTime; i++) {
      secret = _md5("$secret$key");
    }

    return {
      "enc_data": enc["enc_data"]?.toString() ?? "",
      "tt": "$ts",
      "did": _did,
      "auth": _md5("$secret$key$suffix"),
      "cdn": cdn,
      "rate": "$rate",
      "hevc": "0",
      "fa": "0",
      "ive": "0",
      "ver": "Douyu_new",
      "iar": "0",
    };
  }

  /// 线路排序：当前线路置顶，`scdn*` 放最后（边缘节点对海外/部分网络不友好）。
  List<String> _parseCdns(Map data) {
    final cdns = <String>[];
    void add(String? value) {
      final cdn = (value ?? "").trim();
      if (cdn.isEmpty || cdns.contains(cdn)) {
        return;
      }
      cdns.add(cdn);
    }

    for (var item in (data["cdnsWithName"] as List? ?? [])) {
      add(item["cdn"]?.toString());
    }
    final current = data["rtmp_cdn"]?.toString() ?? "";
    if (current.isNotEmpty && !cdns.contains(current)) {
      cdns.insert(0, current);
    }
    cdns.sort((a, b) {
      final aScdn = a.toLowerCase().startsWith("scdn");
      final bScdn = b.toLowerCase().startsWith("scdn");
      if (aScdn == bScdn) {
        return 0;
      }
      return aScdn ? 1 : -1;
    });
    return cdns;
  }

  String _parsePlayUrl(Map data) {
    final unescape = HtmlUnescape();
    final live = unescape.convert(data["rtmp_live"]?.toString() ?? "").trim();
    final base = unescape.convert(data["rtmp_url"]?.toString() ?? "").trim();
    if (live.startsWith("http://") || live.startsWith("https://")) {
      return live;
    }
    if (base.isEmpty || live.isEmpty) {
      return "";
    }
    return "${base.replaceAll(RegExp(r'/+$'), "")}/${live.replaceAll(RegExp(r'^/+'), "")}";
  }

  Map<String, dynamic> _headers(String roomId) {
    final referer = roomId.isEmpty ? "$_origin/" : "$_origin/$roomId";
    return {
      "user-agent": _desktopUa,
      "accept": "application/json, text/plain, */*",
      "origin": _origin,
      "referer": referer,
      "cookie": _requestCookie(),
    };
  }

  /// 登录 Cookie 清洗规则（与斗鱼边缘节点的实际校验一致）：
  /// - H5 会话（acf_auth + acf_jwt_token 同时存在）只发 acf_* 字段；
  /// - 否则只发 dy_auth；
  /// - dy_did / acf_did 始终覆盖成当前 did；LTP0 一律不发。
  String _requestCookie() {
    final fields = _parseCookie(cookie ?? "");
    fields.remove("LTP0");
    fields.remove("dy_did");
    fields.remove("acf_did");

    final h5Session = (fields["acf_auth"] ?? "").isNotEmpty &&
        (fields["acf_jwt_token"] ?? "").isNotEmpty;

    final out = <String>["dy_did=$_did", "acf_did=$_did"];
    if (h5Session) {
      const order = [
        "acf_auth",
        "acf_jwt_token",
        "acf_uid",
        "acf_stk",
        "acf_username",
        "acf_nickname",
      ];
      for (var name in order) {
        final value = fields[name] ?? "";
        if (value.isNotEmpty) {
          out.add("$name=$value");
          fields.remove(name);
        }
      }
      final rest = fields.keys.where((k) => k.startsWith("acf_")).toList()
        ..sort();
      for (var name in rest) {
        final value = fields[name] ?? "";
        if (value.isNotEmpty) {
          out.add("$name=$value");
        }
      }
    } else {
      final webAuth = fields["dy_auth"] ?? "";
      if (webAuth.isNotEmpty) {
        out.add("dy_auth=$webAuth");
      }
    }
    return out.join("; ");
  }

  int parseHotNum(String hn) {
    try {
      var num = double.parse(hn.replaceAll("万", ""));
      if (hn.contains("万")) {
        num *= 10000;
      }
      return num.round();
    } catch (_) {
      return -999;
    }
  }

  int _int(dynamic value, {int fallback = 0}) {
    if (value is int) {
      return value;
    }
    if (value is double) {
      return value.toInt();
    }
    return int.tryParse(value?.toString() ?? "") ?? fallback;
  }

  String _md5(String value) {
    return md5.convert(utf8.encode(value)).toString();
  }

  String _randomDid() {
    final random = Random.secure();
    final buffer = StringBuffer();
    for (var i = 0; i < 32; i++) {
      buffer.write(random.nextInt(16).toRadixString(16));
    }
    return buffer.toString();
  }

  Map<String, String> _parseCookie(String raw) {
    final result = <String, String>{};
    for (var part in raw.split(";")) {
      final index = part.indexOf("=");
      if (index <= 0) {
        continue;
      }
      final name = part.substring(0, index).trim();
      final value = part.substring(index + 1).trim();
      if (name.isEmpty || value.isEmpty) {
        continue;
      }
      result[name] = value;
    }
    return result;
  }
}

/// 清晰度附带的请求参数：rate + 已排好序的线路列表
class DouyuPlayData {
  final int rate;
  final List<String> cdns;
  DouyuPlayData(this.rate, this.cdns);
}
