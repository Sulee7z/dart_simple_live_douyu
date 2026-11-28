import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:simple_live_core/simple_live_core.dart';
import 'package:simple_live_core/src/common/http_client.dart';

/// 斗鱼弹幕：按网页端（live-next / common_1adb227.js）链路实现。
///
/// 登录态：
///   gateway `wss://wsproxy.douyu.com:667x/`：loginreq -> livreq -> lsigreq
///   然后连 barrage `wss://danmuproxy.douyu.com:850x/`：loginreq -> joingroup
///   发送弹幕走 gateway 的 `chatmessage`。
///
/// 未登录：退回匿名 TCP（danmuproxy:8601/8602），只收不发。
class DouyuDanmaku implements LiveDanmaku {
  DouyuDanmaku({this.cookieProvider, this.userAgent = _defaultUa});

  static const String _defaultUa =
      "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36";
  static const String _origin = "https://www.douyu.com";
  static const String _vkKey = r"r5*^5;}2#${XF[h+;'./.Q'1;,-]f'p[";
  static const String _loginVer = "20220825";
  static const String _countVer = "218101901";

  static const List<int> _barragePorts = [8501, 8502, 8503, 8504, 8505];
  static const List<String> _tcpServers = [
    "danmuproxy.douyu.com:8601",
    "danmuproxy.douyu.com:8602",
  ];

  final String Function()? cookieProvider;
  final String userAgent;

  @override
  int heartbeatTime = 45 * 1000;

  @override
  Function(LiveMessage msg)? onMessage;
  @override
  Function(String msg)? onClose;
  @override
  Function()? onReady;

  // 匿名接收
  Socket? _socket;
  StreamSubscription<Uint8List>? _subscription;
  final BytesBuilder _buffer = BytesBuilder(copy: false);

  // 网页链路
  WebSocket? _gateway;
  WebSocket? _barrage;
  final List<Map<String, dynamic>> _gatewayQueue = [];
  final List<Map<String, dynamic>> _barrageQueue = [];
  Completer<void>? _gatewayNotify;
  Completer<void>? _barrageNotify;

  String _roomId = "";
  String _uid = "";
  String _gid = "1";
  String _did = "";
  String _cdn = "";
  Map<String, dynamic>? _encCache;
  int _encTime = 0;
  bool _webMode = false;

  int _serverIndex = 0;
  int _retry = 0;
  bool _stopped = true;
  Timer? _heartbeatTimer;
  Timer? _reconnectTimer;

  bool get canSend => _cookieFields().isNotEmpty;

  @override
  Future start(dynamic args) async {
    _roomId = args.toString();
    _stopped = false;
    _retry = 0;
    final fields = _cookieFields();
    if (fields.isNotEmpty) {
      _webMode = true;
      await _startWeb(fields);
    } else {
      _webMode = false;
      await _connectTcp();
    }
  }

  @override
  Future stop() async {
    _stopped = true;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    await _closeAll();
    onMessage = null;
    onClose = null;
    onReady = null;
  }

  Future<void> _closeAll() async {
    await _subscription?.cancel();
    _subscription = null;
    _socket?.destroy();
    _socket = null;
    try {
      await _gateway?.close();
    } catch (_) {}
    _gateway = null;
    try {
      await _barrage?.close();
    } catch (_) {}
    _barrage = null;
    _gatewayQueue.clear();
    _barrageQueue.clear();
    _gatewayNotify = null;
    _barrageNotify = null;
  }

  @override
  void heartbeat() {
    if (_webMode) {
      _webHeartbeat();
    } else {
      _sendTcp("type@=mrkl/");
    }
  }

  Future<void> send(String message) async {
    final text = message.trim();
    if (text.isEmpty) {
      return;
    }
    if (!_webMode || _gateway == null) {
      throw Exception("请先在账号管理里登录斗鱼");
    }
    _gateway!.add(_encode(_stt(<String, dynamic>{
      "pe": 0,
      "content": text,
      "col": 0,
      "type": "chatmessage",
      "dy": _did,
      "sender": _uid,
      "ifs": 0,
      "nc": 0,
      "dat": 0,
      "rev": 0,
      "tts": DateTime.now().millisecondsSinceEpoch ~/ 1000,
      "admzq": 0,
      "cst": DateTime.now().millisecondsSinceEpoch,
    })));
    final res = await _take(_gatewayQueue, {"chatres", "error", "chatmsgres"},
        const Duration(seconds: 3));
    if (res != null && res["type"] == "error") {
      throw Exception("发送失败：code=${res["code"] ?? "?"}");
    }
  }

  // ------------------------------------------------------------------ 网页链路

  Future<void> _startWeb(Map<String, String> fields) async {
    _did = fields["acf_did"] ?? fields["dy_did"] ?? "";
    _uid = fields["acf_username"] ?? fields["acf_uid"] ?? "";
    try {
      await _connectGateway();
      await _loginGateway(fields);
      await _gatewayHandshake(fields);

      final gidMsg = await _take(_gatewayQueue, {"setmsggroup"},
          const Duration(seconds: 3));
      if (gidMsg != null && (gidMsg["gid"]?.toString().isNotEmpty ?? false)) {
        _gid = gidMsg["gid"].toString();
      }

      await _connectBarrage();
      _startHeartbeat();
      _retry = 0;
      onReady?.call();
    } catch (e) {
      onClose?.call("弹幕连接失败：$e");
    }
  }

  Future<void> _connectGateway() async {
    final dynamic raw = await HttpClient.instance.postJson(
      "$_origin/lapi/live/gateway/web/$_roomId?isH5=1",
      queryParameters: {},
      header: {
        "user-agent": userAgent,
        "referer": "$_origin/$_roomId",
        "cookie": _cookieHeader(),
      },
    );
    final response = _asMap(raw);
    final dynamic data = response?["data"];
    final dynamic list = data is Map ? data["wss"] : null;
    if (list is! List || list.isEmpty) {
      throw Exception("获取弹幕网关失败");
    }
    for (final dynamic item in list) {
      if (item is! Map) {
        continue;
      }
      final url = "wss://${item["domain"]}:${item["port"]}/";
      try {
        final ws = await WebSocket.connect(
          url,
          headers: {
            "Cookie": _cookieHeader(),
            "User-Agent": userAgent,
            "Origin": _origin,
          },
        ).timeout(const Duration(seconds: 8));
        ws.listen(
          (data) => _onWsData(data, _gatewayQueue, true),
          onDone: _onWsClosed,
          onError: (_) => _onWsClosed(),
        );
        _gateway = ws;
        return;
      } catch (_) {
        continue;
      }
    }
    throw Exception("连接弹幕网关失败");
  }

  Future<void> _loginGateway(Map<String, String> fields) async {
    final rt = "${DateTime.now().millisecondsSinceEpoch ~/ 1000}";
    final vk = _md5("$rt$_vkKey$_did");
    _gateway!.add(_encode(_stt(<String, dynamic>{
      "type": "loginreq",
      "roomid": _roomId,
      "dfl": "",
      "username": fields["acf_username"] ?? fields["acf_uid"] ?? "",
      "password": fields["acf_auth_wl"] ?? "",
      "ltkid": fields["acf_ltkid"] ?? "",
      "biz": fields["acf_biz"] ?? "1",
      "stk": fields["acf_stk"] ?? "",
      "devid": _did,
      "ct": fields["acf_ct"] ?? "0",
      "pt": "2",
      "cvr": "0",
      "tvr": "7",
      "apd": "",
      "jwt": fields["acf_dmjwt_token"] ?? "",
      "rt": rt,
      "vk": vk,
      "ver": _loginVer,
      "aver": _countVer,
      "dmbt": "chrome",
      "dmbv": "128",
    })));
    final login = await _take(_gatewayQueue, {"loginres", "error"},
        const Duration(seconds: 8));
    if (login == null) {
      throw Exception("弹幕登录超时");
    }
    if (login["type"] == "error") {
      throw Exception("弹幕登录失败：code=${login["code"] ?? "?"}");
    }
    final uid = login["userid"]?.toString() ?? "";
    if (uid.isNotEmpty && uid != "0") {
      _uid = uid;
    }
  }

  Future<void> _gatewayHandshake(Map<String, String> fields) async {
    try {
      final enc = await _encryption(fields);
      final dynamic cpp = enc["cpp"];
      final dynamic danmu = cpp is Map ? cpp["danmu"] : null;
      final key = danmu is Map ? danmu["key"]?.toString() ?? "" : "";
      final keyVer = danmu is Map ? danmu["key_ver"]?.toString() ?? "1.0" : "1.0";
      if (key.isEmpty) {
        return;
      }
      _gateway!.add(_encode(_stt(<String, dynamic>{
        "type": "livreq",
        "alg_ver": "1.0",
        "key_ver": keyVer,
      })));
      final livres = await _take(_gatewayQueue, {"livres", "error"},
          const Duration(seconds: 6));
      if (livres == null || livres["type"] == "error") {
        return;
      }
      final nonce = livres["nonce"]?.toString() ?? "";
      final itsRaw = int.tryParse(livres["its"]?.toString() ?? "") ?? 0;
      final its = itsRaw > 0 ? itsRaw : _int(enc["enc_time"], fallback: 1);
      final ts = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      var secret = nonce;
      for (var i = 0; i < its; i++) {
        secret = _md5("$secret$key");
      }
      final sig = _md5("$secret$key$_roomId$_did$ts");
      _gateway!.add(_encode(_stt(<String, dynamic>{
        "type": "lsigreq",
        "sig": sig,
        "ts": "$ts",
      })));
    } catch (_) {}
  }

  Future<void> _connectBarrage() async {
    for (final port in _barragePorts) {
      try {
        final ws = await WebSocket.connect(
          "wss://danmuproxy.douyu.com:$port/",
          headers: {
            "Cookie": _cookieHeader(),
            "User-Agent": userAgent,
            "Origin": _origin,
          },
        ).timeout(const Duration(seconds: 8));
        ws.listen(
          (data) => _onWsData(data, _barrageQueue, false),
          onDone: _onWsClosed,
          onError: (_) => _onWsClosed(),
        );
        _barrage = ws;
        await _loginBarrage(ws);
        return;
      } catch (_) {
        continue;
      }
    }
    throw Exception("连接弹幕服务器失败");
  }

  Future<void> _loginBarrage(WebSocket ws) async {
    ws.add(_encode(_stt(<String, dynamic>{
      "type": "loginreq",
      "roomid": _roomId,
      "dfl": "",
      "username": _uid,
      "uid": _uid,
      "ver": _loginVer,
      "aver": _countVer,
      "ct": 0,
    })));
    final login = await _take(_barrageQueue, {"loginres", "error"},
        const Duration(seconds: 6));
    if (login == null || login["type"] == "error") {
      throw Exception("弹幕服务器登录失败");
    }
    ws.add(_encode(_stt(<String, dynamic>{
      "type": "joingroup",
      "rid": _roomId,
      "gid": _gid,
    })));
  }

  void _onWsClosed() {
    if (_stopped) {
      return;
    }
    onClose?.call("与弹幕服务器断开连接，正在尝试重连");
    _reconnectTimer?.cancel();
    if (_retry >= 5) {
      return;
    }
    _retry++;
    _reconnectTimer = Timer(const Duration(seconds: 3), () async {
      if (_stopped) {
        return;
      }
      await _closeAll();
      final fields = _cookieFields();
      if (fields.isNotEmpty) {
        _webMode = true;
        await _startWeb(fields);
      } else {
        _webMode = false;
        await _connectTcp();
      }
    });
  }

  Future<void> _webHeartbeat() async {
    try {
      final fields = _cookieFields();
      final enc = await _encryption(fields);
      final dynamic cpp = enc["cpp"];
      final dynamic hb = cpp is Map ? cpp["heartbeat"] : null;
      final key = hb is Map ? hb["key"]?.toString() ?? "" : "";
      final keyVer = hb is Map ? hb["key_ver"]?.toString() ?? "1.1" : "1.1";
      final tick = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      var secret = enc["rand_str"]?.toString() ?? "";
      final times = _int(enc["enc_time"], fallback: 1);
      for (var i = 0; i < times; i++) {
        secret = _md5("$secret$key");
      }
      final sig = _md5("$secret$key$_roomId$_did$tick");
      _gateway?.add(_encode(_stt(<String, dynamic>{
        "type": "keeplive",
        "vbw": "0",
        "cdn": _cdn,
        "tick": "$tick",
        "kd": "",
        "alg_ver": "1.0",
        "key_ver": keyVer,
        "sig": sig,
      })));
    } catch (_) {}
    _barrage?.add(_encode("type@=mrkl/"));
  }

  void _startHeartbeat() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = Timer.periodic(
      Duration(milliseconds: heartbeatTime),
      (_) => heartbeat(),
    );
  }

  // ------------------------------------------------------------------ 接收解析

  void _onWsData(dynamic data, List<Map<String, dynamic>> queue, bool isGateway) {
    Uint8List bytes;
    if (data is String) {
      bytes = Uint8List.fromList(utf8.encode(data));
    } else if (data is Uint8List) {
      bytes = data;
    } else if (data is List<int>) {
      bytes = Uint8List.fromList(data);
    } else {
      return;
    }

    var offset = 0;
    while (bytes.length - offset >= 4) {
      final view = ByteData.view(bytes.buffer, bytes.offsetInBytes + offset);
      final declared = view.getUint32(0, Endian.little);
      if (declared < 8 || declared > 1 << 20) {
        return;
      }
      final total = declared + 4;
      if (bytes.length - offset < total) {
        return;
      }
      final body = utf8.decode(
        bytes.sublist(offset + 12, offset + total - 1),
        allowMalformed: true,
      );
      offset += total;
      final msg = _parseStt(body);
      queue.add(msg);
      final notify = isGateway ? _gatewayNotify : _barrageNotify;
      if (notify != null && !notify.isCompleted) {
        notify.complete();
      }
      _handleMessage(msg);
    }
  }

  void _handleMessage(Map<String, dynamic> msg) {
    switch (msg["type"]) {
      case "chatmsg":
      case "hischatmsg":
        final txt = msg["txt"]?.toString() ?? "";
        if (txt.isEmpty) {
          return;
        }
        onMessage?.call(
          LiveMessage(
            type: LiveMessageType.chat,
            userName: msg["nn"]?.toString() ?? "",
            message: txt,
            color: _color(_int(msg["col"])),
            data: null,
          ),
        );
        break;
      case "pingreq":
        _barrage?.add(_encode("type@=mrkl/"));
        break;
      case "keeplive":
        _cdn = msg["cdn"]?.toString() ?? _cdn;
        break;
    }
  }

  Future<Map<String, dynamic>?> _take(
    List<Map<String, dynamic>> queue,
    Set<String> types,
    Duration timeout,
  ) async {
    final isGateway = identical(queue, _gatewayQueue);
    final end = DateTime.now().add(timeout);
    while (true) {
      for (var i = 0; i < queue.length; i++) {
        if (types.contains(queue[i]["type"])) {
          return queue.removeAt(i);
        }
      }
      final remain = end.difference(DateTime.now());
      if (remain <= Duration.zero) {
        return null;
      }
      final completer = Completer<void>();
      if (isGateway) {
        _gatewayNotify = completer;
      } else {
        _barrageNotify = completer;
      }
      try {
        await completer.future.timeout(remain);
      } on TimeoutException {
        return null;
      }
    }
  }

  // ------------------------------------------------------------------ 匿名 TCP

  Future<void> _connectTcp() async {
    if (_stopped) {
      return;
    }
    _buffer.clear();
    final server = _tcpServers[_serverIndex % _tcpServers.length];
    final parts = server.split(":");
    try {
      final socket = await Socket.connect(
        parts[0],
        int.parse(parts[1]),
        timeout: const Duration(seconds: 10),
      );
      socket.setOption(SocketOption.tcpNoDelay, true);
      _socket = socket;
      _subscription = socket.listen(
        _onTcpData,
        onError: (e) => _onTcpDisconnected(e.toString()),
        onDone: () => _onTcpDisconnected("连接已断开"),
        cancelOnError: true,
      );
      _sendTcp("type@=loginreq/roomid@=$_roomId/");
      _sendTcp("type@=joingroup/rid@=$_roomId/gid@=-9999/");
      _startHeartbeat();
      _retry = 0;
      onReady?.call();
    } catch (e) {
      _onTcpDisconnected("连接弹幕服务器失败: $e");
    }
  }

  void _onTcpDisconnected(String message) {
    _subscription?.cancel();
    _subscription = null;
    _heartbeatTimer?.cancel();
    _socket?.destroy();
    _socket = null;
    if (_stopped) {
      return;
    }
    onClose?.call(message);
    if (_retry >= 5) {
      return;
    }
    _retry++;
    _serverIndex++;
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(const Duration(seconds: 3), _connectTcp);
  }

  void _sendTcp(String body) {
    try {
      _socket?.add(_encode(body));
    } catch (_) {}
  }

  void _onTcpData(Uint8List data) {
    _buffer.add(data);
    final bytes = _buffer.takeBytes();
    var offset = 0;
    while (bytes.length - offset >= 4) {
      final view = ByteData.view(bytes.buffer, bytes.offsetInBytes + offset);
      final declared = view.getUint32(0, Endian.little);
      if (declared < 8 || declared > 1 << 20) {
        return;
      }
      final total = declared + 4;
      if (bytes.length - offset < total) {
        break;
      }
      final body = utf8.decode(
        bytes.sublist(offset + 12, offset + total - 1),
        allowMalformed: true,
      );
      offset += total;
      final msg = _parseStt(body);
      if (msg["type"] == "pingreq") {
        _sendTcp("type@=mrkl/");
      } else if (msg["type"] == "chatmsg" || msg["type"] == "hischatmsg") {
        _handleMessage(msg);
      }
    }
    if (offset < bytes.length) {
      _buffer.add(bytes.sublist(offset));
    }
  }

  // ------------------------------------------------------------------ 工具

  Future<Map<String, dynamic>> _encryption(Map<String, String> fields) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (_encCache != null && now - _encTime < 300) {
      return _encCache!;
    }
    final did = fields["acf_did"] ?? fields["dy_did"] ?? "";
    final dynamic raw = await HttpClient.instance.getJson(
      "$_origin/wgapi/livenc/liveweb/websec/getEncryption",
      queryParameters: {"did": did},
      header: {
        "user-agent": userAgent,
        "referer": "$_origin/$_roomId",
      },
    );
    final result = _asMap(raw);
    final dynamic data = result?["data"];
    if (data is! Map) {
      throw Exception("获取弹幕签名失败");
    }
    _encCache = Map<String, dynamic>.from(data);
    _encTime = now;
    return _encCache!;
  }

  Map<String, dynamic>? _asMap(dynamic value) {
    if (value is Map) {
      return Map<String, dynamic>.from(value);
    }
    if (value is String) {
      try {
        final decoded = jsonDecode(value);
        return decoded is Map ? Map<String, dynamic>.from(decoded) : null;
      } catch (_) {
        return null;
      }
    }
    return null;
  }

  Map<String, String> _cookieFields() {
    final raw = cookieProvider?.call() ?? "";
    final fields = <String, String>{};
    for (var part in raw.split(";")) {
      final index = part.indexOf("=");
      if (index <= 0) {
        continue;
      }
      final name = part.substring(0, index).trim();
      final value = part.substring(index + 1).trim();
      if (name.isNotEmpty && value.isNotEmpty) {
        fields[name] = value;
      }
    }
    if ((fields["acf_stk"] ?? "").isEmpty ||
        ((fields["acf_username"] ?? "").isEmpty &&
            (fields["acf_uid"] ?? "").isEmpty)) {
      return {};
    }
    return fields;
  }

  String _cookieHeader() {
    final fields = <String, String>{};
    final raw = cookieProvider?.call() ?? "";
    for (var part in raw.split(";")) {
      final index = part.indexOf("=");
      if (index <= 0) {
        continue;
      }
      fields[part.substring(0, index).trim()] = part.substring(index + 1).trim();
    }
    return fields.entries.map((e) => "${e.key}=${e.value}").join("; ");
  }

  List<int> _encode(String body) {
    final bodyBytes = utf8.encode(body);
    final declared = bodyBytes.length + 9;
    final data = Uint8List(declared + 4);
    final view = ByteData.view(data.buffer);
    view.setUint32(0, declared, Endian.little);
    view.setUint32(4, declared, Endian.little);
    view.setUint16(8, 689, Endian.little);
    view.setUint8(10, 0);
    view.setUint8(11, 0);
    data.setRange(12, 12 + bodyBytes.length, bodyBytes);
    data[data.length - 1] = 0;
    return data;
  }

  String _stt(Map<String, dynamic> params) {
    final buffer = StringBuffer();
    params.forEach((key, value) {
      buffer.write(key.replaceAll("@", "@A").replaceAll("/", "@S"));
      buffer.write("@=");
      buffer.write(value.toString().replaceAll("@", "@A").replaceAll("/", "@S"));
      buffer.write("/");
    });
    return "$buffer\0";
  }

  Map<String, dynamic> _parseStt(String content) {
    final result = <String, dynamic>{};
    for (var field in content.split("/")) {
      if (field.isEmpty) {
        continue;
      }
      final index = field.indexOf("@=");
      if (index <= 0) {
        continue;
      }
      final key = field.substring(0, index);
      final value = field
          .substring(index + 2)
          .replaceAll("@S", "/")
          .replaceAll("@A", "@");
      result[key] = value;
    }
    return result;
  }

  int _int(dynamic value, {int fallback = 0}) {
    if (value is int) {
      return value;
    }
    return int.tryParse(value?.toString() ?? "") ?? fallback;
  }

  String _md5(String value) => md5.convert(utf8.encode(value)).toString();

  LiveMessageColor _color(int col) {
    switch (col) {
      case 1:
        return LiveMessageColor(255, 46, 46);
      case 2:
        return LiveMessageColor(0, 204, 255);
      case 3:
        return LiveMessageColor(102, 255, 0);
      case 4:
        return LiveMessageColor(255, 102, 0);
      case 5:
        return LiveMessageColor(204, 0, 255);
      case 6:
        return LiveMessageColor(246, 68, 127);
      case 7:
        return LiveMessageColor(255, 132, 246);
      default:
        return LiveMessageColor.white;
    }
  }
}
