import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:simple_live_core/src/common/http_client.dart';

/// 斗鱼扫码登录 / 登录态维护。
///
/// 协议（与斗鱼 passport 网页端一致）：
///  1. `POST /scan/generateCode` 拿 `code` 与二维码内容；
///  2. 轮询 `GET /japi/scan/auth?time=&code=`：
///     `error=-2` 未扫码，`1` 已扫码，`0` 已确认，`-1` 失效/取消；
///  3. 已确认时 `data.url` 是登录回调地址，带 `callback=appClient_json_callback`
///     再请求一次，从 `Set-Cookie` 里拿登录态；
///  4. `GET /lapi/passport/iframe/safeAuth?client_id=1` 用于续期。
///
/// 注意：二维码请求必须带 `dy_did`/`acf_did`，且这个 did 要与后续取流签名用的
/// did 一致，否则服务端按游客处理（原画档位拿不到）。
class DouyuLogin {
  DouyuLogin({
    required this.did,
    this.userAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
        "(KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36",
  });

  /// 当前设备 did（与 [DouyuSite] 共用）
  final String Function() did;

  final String userAgent;

  static const String _passport = "https://passport.douyu.com";
  static const String _loginReferer =
      "https://passport.douyu.com/index/login?type=login&client_id=1";

  Map<String, String> _headers({String? cookie}) {
    return {
      "user-agent": userAgent,
      "accept": "application/json, text/plain, */*",
      "accept-language": "zh-CN,zh;q=0.9,en;q=0.7",
      "origin": _passport,
      "referer": _loginReferer,
      "cookie": cookie ?? "dy_did=${did()}; acf_did=${did()}",
    };
  }

  /// 申请二维码
  Future<DouyuQRCode> generateQr() async {
    final response = await HttpClient.instance.dio.post(
      "$_passport/scan/generateCode",
      data: {"client_id": "1", "isMultiAccount": "0"},
      options: Options(
        headers: _headers(),
        contentType: Headers.formUrlEncodedContentType,
        responseType: ResponseType.plain,
        validateStatus: (_) => true,
      ),
    );
    final payload = _decode(response.data);
    if (payload["error"] != 0 || payload["data"] is! Map) {
      throw Exception("申请登录二维码失败: ${payload["error"]} ${payload["msg"]}");
    }
    final data = payload["data"] as Map;
    final code = data["code"]?.toString() ?? "";
    final url = data["url"]?.toString() ?? "";
    if (code.isEmpty || url.isEmpty) {
      throw Exception("登录二维码内容为空");
    }
    return DouyuQRCode(
      url: url,
      key: code,
      expiresIn: _int(data["expire"], 300),
    );
  }

  /// 查询扫码状态；确认后自动完成回调并返回登录 Cookie
  Future<DouyuLoginResult> poll(String key) async {
    if (key.isEmpty) {
      return DouyuLoginResult(DouyuLoginStatus.error, "缺少扫码 code");
    }
    final response = await HttpClient.instance.dio.get(
      "$_passport/japi/scan/auth",
      queryParameters: {
        "time": DateTime.now().millisecondsSinceEpoch.toString(),
        "code": key,
      },
      options: Options(
        headers: _headers(),
        responseType: ResponseType.plain,
        validateStatus: (_) => true,
      ),
    );
    final payload = _decode(response.data);
    final error = _int(payload["error"], -99);
    final message = payload["msg"]?.toString() ?? "";
    switch (error) {
      case 0:
        final data = payload["data"];
        if (data is! Map || (data["url"]?.toString() ?? "").isEmpty) {
          return DouyuLoginResult(DouyuLoginStatus.error, "登录未返回回调地址");
        }
        return _finishLogin(data["url"].toString(), _parseSetCookie(response));
      case 1:
        return DouyuLoginResult(
          DouyuLoginStatus.scanned,
          message.isEmpty ? "已扫码，请在手机上确认" : message,
        );
      case -2:
        return DouyuLoginResult(
          DouyuLoginStatus.pending,
          message.isEmpty ? "等待手机扫码" : message,
        );
      case -1:
        return DouyuLoginResult(
          DouyuLoginStatus.expired,
          message.isEmpty ? "二维码已失效" : message,
        );
      default:
        return DouyuLoginResult(
          DouyuLoginStatus.error,
          message.isEmpty ? "扫码登录失败($error)" : message,
        );
    }
  }

  Future<DouyuLoginResult> _finishLogin(
    String rawUrl,
    Map<String, String> pollCookies,
  ) async {
    final loginUrl = _callbackUrl(rawUrl);
    final response = await HttpClient.instance.dio.get(
      loginUrl,
      options: Options(
        headers: _headers(),
        responseType: ResponseType.plain,
        validateStatus: (_) => true,
        // 回调经常是 3xx + Set-Cookie，必须自己接住，不能交给 dio 跟随
        followRedirects: false,
      ),
    );

    final fields = <String, String>{};
    fields.addAll(pollCookies);
    fields.addAll(_parseSetCookie(response));
    if ((fields["dy_did"] ?? "").isEmpty) {
      fields["dy_did"] = did();
    }
    if ((fields["acf_did"] ?? "").isEmpty) {
      fields["acf_did"] = did();
    }

    Map<String, dynamic> payload = {};
    var status = response.statusCode ?? 0;
    dynamic body = response.data;

    if (status >= 300 && status < 400) {
      final location = response.headers.value("location") ?? "";
      if (location.isNotEmpty) {
        final next = location.startsWith("//")
            ? "https:$location"
            : (location.startsWith("http")
                ? location
                : "$_passport${location.startsWith("/") ? "" : "/"}$location");
        final follow = await HttpClient.instance.dio.get(
          next,
          options: Options(
            headers: _headers(cookie: _buildCookie(fields)),
            responseType: ResponseType.plain,
            validateStatus: (_) => true,
            followRedirects: false,
          ),
        );
        fields.addAll(_parseSetCookie(follow));
        body = follow.data;
        status = follow.statusCode ?? 0;
      }
    }

    if (status >= 200 && status < 300) {
      payload = _decodeJsonp(body);
      if (_int(payload["error"], 0) != 0) {
        return DouyuLoginResult(
          DouyuLoginStatus.error,
          payload["msg"]?.toString().isNotEmpty == true
              ? payload["msg"].toString()
              : "登录失败",
        );
      }
    }

    if ((fields["dy_did"] ?? "").isEmpty) {
      fields["dy_did"] = did();
    }
    if ((fields["acf_did"] ?? "").isEmpty) {
      fields["acf_did"] = did();
    }

    final cookie = _buildCookie(fields);
    if (!hasLogin(cookie)) {
      return DouyuLoginResult(DouyuLoginStatus.error, "登录成功但未拿到有效 Cookie");
    }

    String? userName = _cookieValue(cookie, "acf_nickname");
    if (userName == null || userName.isEmpty) {
      userName = _cookieValue(cookie, "acf_username");
    }
    return DouyuLoginResult(
      DouyuLoginStatus.success,
      "登录成功",
      cookie: cookie,
      userName: userName,
    );
  }

  /// 用 passport safeAuth 续期登录 Cookie；失败返回 null。
  Future<String?> refresh(String cookie) async {
    if (!hasLogin(cookie)) {
      return null;
    }
    try {
      final response = await HttpClient.instance.dio.get(
        "$_passport/lapi/passport/iframe/safeAuth",
        queryParameters: {"client_id": "1"},
        options: Options(
          headers: {
            "user-agent": userAgent,
            "accept": "application/json, text/plain, */*",
            "accept-language": "zh-CN,zh;q=0.9,en;q=0.7",
            "referer": "https://www.douyu.com/directory/myFollow",
            "x-requested-with": "XMLHttpRequest",
            "cookie": cookie,
          },
          responseType: ResponseType.plain,
          validateStatus: (_) => true,
        ),
      );
      final payload = _decode(response.data);
      if (_int(payload["error"], -1) != 0) {
        return null;
      }
      final fields = _parseCookie(cookie)..addAll(_parseSetCookie(response));
      if ((fields["dy_did"] ?? "").isEmpty) {
        fields["dy_did"] = did();
      }
      if ((fields["acf_did"] ?? "").isEmpty) {
        fields["acf_did"] = did();
      }
      final merged = _buildCookie(fields);
      return hasLogin(merged) ? merged : null;
    } catch (_) {
      return null;
    }
  }

  /// 是否包含可用登录态：H5 会话要求 acf_auth + acf_jwt_token 成对，
  /// 或存在 Web 的 dy_auth。
  static bool hasLogin(String cookie) {
    final fields = _parseCookie(cookie);
    final h5 = (fields["acf_auth"] ?? "").isNotEmpty &&
        (fields["acf_jwt_token"] ?? "").isNotEmpty;
    return h5 || (fields["dy_auth"] ?? "").isNotEmpty;
  }

  // ------------------------------------------------------------------ 工具

  String _callbackUrl(String raw) {
    var url = raw.trim();
    if (url.startsWith("//")) {
      url = "https:$url";
    } else if (!url.startsWith("http://") && !url.startsWith("https://")) {
      url = "$_passport/${url.replaceAll(RegExp(r'^/+'), "")}";
    }
    final separator = url.contains("?") ? "&" : "?";
    final ts = DateTime.now().millisecondsSinceEpoch;
    return "$url${separator}callback=appClient_json_callback&_=$ts";
  }

  Map<String, dynamic> _decode(dynamic data) {
    if (data is Map) {
      return Map<String, dynamic>.from(data);
    }
    try {
      final text = data?.toString() ?? "";
      final start = text.indexOf("{");
      final end = text.lastIndexOf("}");
      if (start >= 0 && end > start) {
        return _decodeJsonp(text);
      }
      final decoded = json.decode(text);
      return decoded is Map ? Map<String, dynamic>.from(decoded) : {};
    } catch (_) {
      return {};
    }
  }

  Map<String, dynamic> _decodeJsonp(dynamic data) {
    final text = data?.toString() ?? "";
    final start = text.indexOf("{");
    final end = text.lastIndexOf("}");
    if (start < 0 || end <= start) {
      return {};
    }
    try {
      final decoded = json.decode(text.substring(start, end + 1));
      return decoded is Map ? Map<String, dynamic>.from(decoded) : {};
    } catch (_) {
      return {};
    }
  }

  Map<String, String> _parseSetCookie(Response response) {
    final result = <String, String>{};
    final raws = response.headers.map["set-cookie"];
    if (raws == null) {
      return result;
    }
    for (var raw in raws) {
      final pair = raw.split(";").first;
      final index = pair.indexOf("=");
      if (index <= 0) {
        continue;
      }
      final name = pair.substring(0, index).trim();
      final value = pair.substring(index + 1).trim();
      if (name.isEmpty || value.isEmpty) {
        continue;
      }
      result[name] = value;
    }
    return result;
  }

  static Map<String, String> _parseCookie(String raw) {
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

  static String _buildCookie(Map<String, String> fields) {
    const order = [
      "dy_auth",
      "acf_auth",
      "acf_jwt_token",
      "dy_did",
      "acf_did",
      "LTP0",
      "acf_uid",
      "acf_stk",
      "acf_username",
      "acf_nickname",
    ];
    final parts = <String>[];
    final used = <String>{};
    for (var name in order) {
      final value = fields[name] ?? "";
      if (value.isEmpty) {
        continue;
      }
      parts.add("$name=$value");
      used.add(name);
    }
    final rest = fields.keys.where((k) => !used.contains(k)).toList()..sort();
    for (var name in rest) {
      final value = fields[name] ?? "";
      if (value.isNotEmpty) {
        parts.add("$name=$value");
      }
    }
    return parts.join("; ");
  }

  static String? _cookieValue(String cookie, String name) {
    return _parseCookie(cookie)[name];
  }

  int _int(dynamic value, int fallback) {
    if (value is int) {
      return value;
    }
    return int.tryParse(value?.toString() ?? "") ?? fallback;
  }
}

enum DouyuLoginStatus { pending, scanned, expired, success, error }

class DouyuQRCode {
  final String url;
  final String key;
  final int expiresIn;

  DouyuQRCode({required this.url, required this.key, required this.expiresIn});
}

class DouyuLoginResult {
  final DouyuLoginStatus status;
  final String message;
  final String? cookie;
  final String? userName;

  DouyuLoginResult(
    this.status,
    this.message, {
    this.cookie,
    this.userName,
  });

  bool get success => status == DouyuLoginStatus.success;
}
