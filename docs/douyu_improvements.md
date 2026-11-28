# dart_simple_live 斗鱼板块改造说明

对照基线：`xiaoyaocz/dart_simple_live` master 的
`simple_live_core/lib/src/douyu_site.dart`、`lib/src/danmaku/douyu_danmaku.dart`、`lib/src/scripts/douyu_sign.dart`。

---

## 1. 现状的 6 个问题（都能复现）

| # | 位置 | 问题 | 后果 |
| --- | --- | --- | --- |
| 1 | `douyu_site.dart` `getPlayQualites/getPlayUrl` | 走旧接口 `lapi/live/getH5Play/{rid}`，靠 `homeH5Enc` 下发 JS + quickjs 现算 `sign` | 依赖 JS 引擎；且该接口现在**忽略请求的 rate**，实测请求 0/3/4 全返回同一档位 |
| 2 | `getPlayUrls` | 对每个 cdn 都发一次请求，把拿到的 URL 直接塞进所请求档位 | 服务端降级时（未登录请求原画 → 实际给蓝光4M）会把低档地址标成「原画」 |
| 3 | `getRoomDetail` | `betard` + `swf_api/h5room` + `swf_api/homeH5Enc` 三个请求，其中 `h5room` 只为取 `show_time` | 进房慢；`betard` 本身就带 `show_time` |
| 4 | `douyu_danmaku.dart` | 连 `wss://danmuproxy.douyu.com:8506` | 实测 8501–8506 的 TLS 握手被拒、`ws://` 升级无响应，**弹幕一条都收不到** |
| 5 | 全局 | 没有登录 Cookie 通道 | 匿名最高只有蓝光4M，原画1080P60 拿不到（现已补扫码登录） |
| 6 | `douyu_danmaku.dart` `getColor` | 把 `col` 当 RGB 用 | `col=4` 渲染成 `#000004`，彩色弹幕全黑 |

第 1、4 条是功能性故障，第 2、3、5、6 条是体验差距。

---

## 2. 改法

### 2.1 取流：`getH5Play` + quickjs → `getH5PlayV1` + MD5

新链路（详见 `docs/douyu_api.md` 第 4 节）：

```
GET  /wgapi/livenc/liveweb/websec/getEncryption?did={did}   -> key/rand_str/enc_time/enc_data
auth = md5( md5^(enc_time)(rand_str + key) + key + (is_special==1 ? "" : rid+tt) )
POST /lapi/live/getH5PlayV1/{rid}
     enc_data & tt & did & auth & cdn & rate & hevc=0 & fa=0 & ive=0 & ver=Douyu_new & iar=0
```

- 纯 Dart：`package:crypto` 的 `md5`（`simple_live_core` 已有该依赖），**不再需要 `dart_quickjs` 算斗鱼签名**。
- 签名材料缓存 5 分钟，`expire_at` 临近或换 did 时重取；失败强制刷新一次重试。
- `rate=-1` 拿全量 `multirates` + `cdnsWithName`，房间进一次就有清晰度列表。

### 2.2 清晰度：按服务端确认的 `data.rate` 分组

服务端会把请求降级，所以每个 (rate, cdn) 的响应都要看 `data.rate`：

- 与请求一致 → 收进「命中组」，凑够 2 条线路即停（够做失败切换）；
- 不一致 → 按实际 rate 归档；
- 命中组为空时退回第一组，避免「选了原画却拿不到任何地址」。

### 2.3 房间详情：只请求 `betard`

`betard/{rid}` 一次给到 `room_name / room_pic / owner_name / owner_avatar / show_details / show_status / videoLoop / show_time / room_biz_all.hot`。
`show_status==1 && videoLoop!=1` 才算在播；`videoLoop==1` 标记 `isRecord`。
`LiveRoomDetail.data` 不再需要签名串（置 null），`getPlayQualites` 自己取签名。

### 2.4 弹幕：WebSocket → 明文 TCP 8601/8602

- `Socket.connect('danmuproxy.douyu.com', 8601)`（备 8602），同一套 STT 帧；
- 裸 TCP 必须按长度字段切包（一个 read 可能是半个包或多个包）；
- 服务端会下发 `type@=pingreq`，必须回 `mrkl`，否则被断开；另每 45s 主动 `mrkl`；
- `col` 按调色板映射（1–7），不再当 RGB；
- 断线在 8601/8602 之间轮换重连，最多 6 次。

> 注意：`dart:io` 的 `Socket` 在 Web 端不可用。simple_live 的移动/桌面端不受影响。

### 2.5 登录：扫码登录 + Cookie 注入

app 侧的账号密码登录做不了（账号字段 native 加密 + 极验 + 全局 `auth` 签名），
但 passport 的**扫码登录**是纯 HTTP，可以直接实现：

```
POST https://passport.douyu.com/scan/generateCode      client_id=1&isMultiAccount=0
GET  https://passport.douyu.com/japi/scan/auth?time=<ms>&code=<code>
     error: -2 未扫码 / 1 已扫码 / 0 已确认 / -1 失效
     error=0 时 data.url 是登录回调地址
GET  <data.url>?callback=appClient_json_callback&_=<ms>   从 Set-Cookie 拿登录态
GET  https://passport.douyu.com/lapi/passport/iframe/safeAuth?client_id=1   续期
```

请求必须带 `cookie: dy_did=<did>; acf_did=<did>`，且 did 要和取流签名一致，
否则登录态会绑到另一个设备号上，取流仍按游客降档。

落地：

- `simple_live_core/lib/src/douyu_login.dart`：`DouyuLogin`，负责申请二维码、轮询、
  回调收 Cookie、safeAuth 续期；`DouyuLogin.hasLogin()` 判断
  `acf_auth + acf_jwt_token` 成对或存在 `dy_auth`。
- `DouyuSite` 增加 `isLoggedIn` / `createLoginQr()` / `pollLogin(key)` / `refreshLogin()`；
  登录成功后自动 `setCookie()`（对齐 did、清签名缓存）。
- App 侧：`DouyuAccountService` 落盘 Cookie 并回填站点；账号管理页的斗鱼项从
  「无需登录」改为可点击——支持扫码登录（`qr_flutter`）与手动粘贴 Cookie、退出登录。
  TV 端设置页的「斗鱼账号」同样接入了扫码登录。

内置 Cookie 注入接口仍然保留（`DouyuSite.setCookie(raw)`），供第三方接入：

- 从 Cookie 里读 `dy_did`/`acf_did` 对齐签名用的 `did`（不一致会被当游客）；
- H5 会话（`acf_auth` + `acf_jwt_token` 同时存在）只发 `acf_*`；
- 否则只发 `dy_auth`；两者混发会被边缘 403；
- `LTP0` 不发给业务接口；
- 换 Cookie 会清空签名缓存。

匿名 → 蓝光4M；带有效 H5 Cookie → 原画1080P60。

### 2.6 发弹幕 / 收弹幕（网页端链路）

登录态下不再用 8601 匿名流，改成网页端那两条连接：

- `wss://wsproxy.douyu.com:667x/`：`loginreq`（含 `rt/vk/ver/aver/dmbt/dmbv`）→ `livreq` → `livres(nonce,its)` → `lsigreq`；
- `wss://danmuproxy.douyu.com:850x/`：`loginreq(username=uid, uid, ver, aver, ct)` → `joingroup(rid, gid)`，gid 取自网关的 `setmsggroup`；
- 收弹幕时把 `hischatmsg`（历史）和 `chatmsg` 一起渲染，和网页端数量一致；
- 发弹幕走网关的 `chatmessage`。

未登录时仍退回 `danmuproxy:8601/8602` 匿名流，只收不发。

实测（网页登录态，`verify_dart/bin/test_web_danmu.dart`）：15 秒收到 10 条（含历史），`ready` 正常触发；
发送（`test_send_web.dart`，发到停播房间 999999）返回 ok、无 error 回执。

> 关键点：`livres` 的 `its` 为 0 时，网页端按 `its || key.enc_time` 处理，不能当 0 次 MD5。之前发不出去就是这里算错。

---

## 3. 文件对应关系

| 本仓库文件 | 目标仓库路径 | 处理 |
| --- | --- | --- |
| `patch/simple_live_core/lib/simple_live_core.dart` | `simple_live_core/lib/simple_live_core.dart` | 增加 `douyu_login.dart` 导出 |
| `patch/simple_live_core/lib/src/douyu_site.dart` | `simple_live_core/lib/src/douyu_site.dart` | 整体替换 |
| `patch/simple_live_core/lib/src/douyu_login.dart` | `simple_live_core/lib/src/douyu_login.dart` | 新增（扫码登录） |
| `patch/simple_live_core/lib/src/danmaku/douyu_danmaku.dart` | `simple_live_core/lib/src/danmaku/douyu_danmaku.dart` | 整体替换 |
| `patch/simple_live_core/lib/src/scripts/douyu_sign.dart` | 同路径 | 可删除（已无引用） |
| `patch/simple_live_app/lib/main.dart` | `simple_live_app/lib/main.dart` | 注册 `DouyuAccountService` |
| `patch/simple_live_app/lib/routes/route_path.dart` | 同路径 | 增加 `kDouyuQRLogin` |
| `patch/simple_live_app/lib/routes/app_pages.dart` | 同路径 | 注册扫码登录页 |
| `patch/simple_live_app/lib/services/local_storage_service.dart` | 同路径 | 增加 `kDouyuCookie` |
| `patch/simple_live_app/lib/services/douyu_account_service.dart` | 同路径 | 新增（登录态管理） |
| `patch/simple_live_app/lib/modules/mine/account/account_controller.dart` | 同路径 | 增加斗鱼登录入口 |
| `patch/simple_live_app/lib/modules/mine/account/account_page.dart` | 同路径 | 斗鱼项改为可点击 |
| `patch/simple_live_app/lib/modules/mine/account/douyu/qr_login_controller.dart` | 同路径 | 新增 |
| `patch/simple_live_app/lib/modules/mine/account/douyu/qr_login_page.dart` | 同路径 | 新增 |
| `patch/simple_live_tv_app/lib/...` | `simple_live_tv_app/lib/...` | TV 端：服务注册、设置页斗鱼入口、扫码登录页 |
| `patch/simple_live_console` | — | 未改 |

`pubspec.yaml` 不需要改：`crypto`、`html_unescape` 已在 core 依赖里，`qr_flutter`
已在 app 依赖里。

---

## 4. 实测验证（`tools/douyu_ref.py`，逻辑与 Dart 版一致）

房间 138243：

```
清晰度: 原画1080P60(rate=0,bit=15203), 蓝光4M(rate=4,bit=4000), 超清(rate=3,bit=2000), 高清(rate=2,bit=900)
线路: hw-h5, hs-h5, scdncmccgudst

请求 rate=0 -> 服务端 rate=4 (蓝光4M)   # 匿名被降级，符合预期
请求 rate=4 -> 服务端 rate=4 (蓝光4M)
请求 rate=3 -> 服务端 rate=3 (超清)
请求 rate=2 -> 服务端 rate=2 (高清)
```

拉流地址实测可播：

```
HTTP 200, content-type: video/x-flv, 首 4 字节 46 4c 56 01 ("FLV\x01")
```

弹幕实测（`tools/douyu_ref.py danmaku 138243`）：

```
[danmaku] connected danmuproxy.douyu.com:8601
[danmaku] type@=loginres/...
   有丶小气呀: 其实很正常，单排和v5不一样的
         太阳不要升起: 666
```

同样的逻辑跑 Dart 版（`verify_dart/bin/test_douyu.dart`，Dart 3.14.1 VM）：

```
房间: 欢乐时光已经开始了 | 主播: 洞主丨歌神洞庭湖 | 在播: true
清晰度: 原画1080P60 rate=0 / 蓝光4M rate=4 / 超清 rate=3 / 高清 rate=2
播放地址(蓝光4M) 数量=2
拉流: status=200 type=video/x-flv first=[70, 76, 86, 1]
--- 弹幕 12s ---  共收到 40 条 chatmsg
```

`dart analyze lib` 无告警；`verify_dart` 里的模型/接口文件与上游一致，可直接复跑。

扫码登录（`verify_dart/bin/test_login.dart`）：
```
qr url: https://m.douyu.com/topic/scan-login-middle-page?scan_code=...
qr key: 49ae924b... expire: 300s
poll: DouyuLoginStatus.pending 客户端还未扫码      # 未扫码状态正确
refresh(fake cookie): false                        # 失效 Cookie 走兜底不抛异常
```

另外把补丁覆盖进上游 `simple_live_core` 后跑 `dart test -n douyu`：
推荐/分类/分类房间/搜索房间/房间详情/清晰度/取流/弹幕 8 项通过（`searchAnchors` 失败是本地测试文件被编码改坏，单独复跑返回 20 条正常数据）。

App / TV 端补丁用 Flutter 3.50.1 校验：

```
simple_live_app      flutter analyze --no-pub  ->  无 error / warning（80 条历史 info）
simple_live_tv_app   flutter analyze --no-pub  ->  无 error / warning（41 条历史 info）
```

发弹幕守卫（`verify_dart/bin/test_send_guard.dart`）：

```
send rejected as expected: Exception: 请先在账号管理里登录斗鱼
```

---

## 5. 仍然做不到的部分

1. **APK 自己的 `appGetPlayer` 拉流**：`auth` 由 `libmakeurl4.0.1.so` 现算（二次加载 + 字符串混淆），第三方无法离线复刻；服务端校验严格（伪造 → `2005 鉴权失败`）。
2. **APK 的账号密码 / 短信登录**：账号字段走 native 加密，且要过极验 v3 + 全局 `auth`。已用 passport 扫码登录替代（见 2.5），登录态与网页端等价。
3. **APK 的 P2P/低延迟私有链路**（`libdyplayer`、`libmgtvp2p`、`libtquic_jni`）：播放器层协议，客户端无法等价实现。

前两条不影响「看直播」：web 通道用的是同一批官方线路，档位上限也一样（登录后同样能到原画1080P60）。
