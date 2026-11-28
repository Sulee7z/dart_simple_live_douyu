# 斗鱼 8.2.5.0 (10825010) 直播 / 登录 / 弹幕 接口清单

本文全部结论来自对 `app_douyu_8.2.5.0_10825010_market.apk` 的反编译与线上实测。
反编译产物在 `work/jadx_src/sources`，原始 dex 字符串在 `work/strings`，实测脚本在 `work/probe_*.py`。
每条接口都标注了 APK 里的出处（`classesN.dex` 对应类名），便于复核。

---

## 0. 结论速览

| 能力 | APK 走的通道 | 第三方能否纯 HTTP 复刻 | 推荐做法 |
| --- | --- | --- | --- |
| 房间信息 | `www.douyu.com/betard/{rid}`、`swf_api/*` | 能 | `betard` 一次拿全 |
| 清晰度/码流 | `playclient.douyucdn.cn/lapi/live/appGetPlayer/*` | 否，需 native 签名 | `www.douyu.com/lapi/live/getH5PlayV1/{rid}` |
| 账号登录 | `passport.douyu.com/mgapi/member/passport/*` | 否，账号需 native 加密 + 签名 | 浏览器/Web 登录后注入 Cookie |
| 弹幕 | 自研 IM + STT | 能 | 明文 TCP `danmuproxy.douyu.com:8601/8602` |

关键差异只有一条：**APK 的所有业务请求都带一个由 `libmakeurl4.0.1.so` 现算的 `auth` 签名**。
没有这个签名，app 侧的 `lapi/live/*` 一律返回 `{"error":2005,"msg":"鉴权失败"}`。
而网页侧 `getH5PlayV1` 用的是另一套可离线复算的 MD5 链签名，输出的是同一批官方线路与同一批码率。

---

## 1. 域名 / Host 常量

`com/douyu/sdk/net/DYHostAPI.java`（classes12.dex）：

| 常量 | 值 | 用途 |
| --- | --- | --- |
| `F0` | `https://playclient.douyucdn.cn` | 拉流（appGetPlayer） |
| `f195707H` | `https://passport.douyu.com` | 登录 / SSO |
| `f195752n` | `https://apiv2.douyucdn.cn` | 房间业务 |
| `f195769s1` | `https://apiv3.douyucdn.cn` | 房间业务 v3 |
| `f195764r` | `https://capi.douyucdn.cn/api/v1` | 老 openapi |
| `L` | `https://www.douyu.com` | web/H5 通道 |
| `B0` | `https://playclient.douyucdn.cn` | 同 F0 |
| `S0` | `https://openapi.douyu.com` | 开放平台 |
| `f195711a0` | `https://vdot.douyucdn.cn/vodStream.do` | 点播 |

弹幕：`danmuproxy.douyu.com`。IM（私信/房间消息长连）：`msg.douyu.com/v3/`、`msg.douyu.com/v4/`。

---

## 2. 统一请求签名（APK 侧，复刻不了）

`com/douyu/sdk/net/interceptor/RequestInterceptor.java`：

1. 请求 URL 模板是 `https://tmd/<path>`，实际 host 由 query 里的 `host` 参数替换（`n()`）。
2. 自动追加 `client_sys=android`；剔除 `host / retryTimes / name_time / auth_position / get_params_order`。
3. 自动加头：`User-Device`（设备ID）、`aid`（`android1`）、`channel`、`volcanoSsid`、`volcanoDid`、`Jwt-Token`。
4. 自动加 `time` 与 `auth` 两个头（默认 `auth_position_header`）：

```
auth = MakeUrlClient.i(context, encrypt_url, keys[], values[], bodyKeys[], bodyValues[], ..., 1)
```

`encrypt_url` = 完整 URL 去掉前 12 个字符，即 `lapi/live/appGetPlayer/room/123?`（保留结尾 `?`）。
`keys/values` = query 参数 + `aid` + `client_sys` + `time`（`DYEncryptionUtil.b`）。

`auth` 的实现在 `libmakeurl4.0.1.so`（`com/douyu/lib/http/JniMakeUrl`，导出 `makeUtf8HttpUrl` / `native_skinHttpAuth`）。
该 so 做了二次加载与字符串混淆（`smipt`、`dlopen/dlsym`），静态还原成本高。

实测（`work/probe_play5.py`、`work/probe_auth2.py`）：

```
GET /lapi/live/appGetPlayer/room/138243?...                   -> {"error":2002,"msg":"参数错误"}
GET /lapi/live/appGetPlayer/room/138243?... + 伪造 time/auth   -> {"error":2005,"msg":"鉴权失败"}
GET /lapi/live/appGetPlayer/room/138243?... + md5 猜测签名     -> {"error":2002,"msg":"参数错误"}
```

即服务端确实校验 `auth`，且 key 不是 web 的 `zNzMV1y4EMxOHS6I5WKm`（web `/api/v1` 用的那个）。

> 结论：`appGetPlayer*` 不通过 native 调用无法直接使用。下面第 3 节给出等价且可离线复算的官方通道。

---

## 3. 拉流（APK 侧原始接口，供对照）

`com/douyu/sdk/playerframework/business/live/liveuser/rtmp/net/PlayerApi.java`（classes12.dex）：

| 方法 | 路径 | 参数 |
| --- | --- | --- |
| e / g / j | `GET lapi/live/appGetPlayer/room/{roomId}` | host, token, rate, cdn, txdw, um, sm |
| h | `GET lapi/live/appGetPlayer/stream/{roomId}` | host + QueryMap |
| a / d / f / i | `GET lapi/live/audio/stream/{roomId}` | host, token, cptl, csign, name_time, txdw, amd |
| m (MPlayerApi.A) | `POST lapi/live/appGetPlayerList` | host, FieldMap, name_time, amd |
| k / l | `GET mgapi/live/mroom/info(v1)` | rid, host, clientVer, … |

`PlayerRequest.a()` 组装参数（classes12.dex）：

```
token  房间 token（未登录为空串）
rate   清晰度请求码，-1 = 让服务端选
cdn    线路 id，空 = 默认
txdw   固定 "1"
hevc   PlayerFrameworkConfig.e()  —— H265 开关
cptl / csign   libmakeurl 现算（stream 通道）
device 设备型号
name_time     时间戳（毫秒）
iar    清晰度确认码（-1 时取 CheckRate）
ilow  1=低流量模式
net    wifi/4g
amd    libmakeurl 的全量签名串
```

响应模型 `RoomRtmpInfo`：`rtmp_url` + `rtmp_live` 拼出播放地址，另有 `multirates`（可选）、`rate`（服务端实际给到的档位）。

`MultiRtmpLoader$RtmpRequester.v()` 是完整实现：先 `EncryptionUtil.b(roomId, keys, values)` 拿到 `cptl/csign/name_time/amd`，再走 `appGetPlayer/stream`。
`EncryptionUtil.b()` 内部就是 `MakeUrlClient.f(...)`，同样是 native。

---

## 4. 拉流（web 通道，本仓库采用）

### 4.1 取签名材料

```
GET https://www.douyu.com/wgapi/livenc/liveweb/websec/getEncryption?did={did}
```

`did` 为 32 位十六进制设备号（随机即可）。响应（实测）：

```json
{"error":0,"msg":"ok","data":{
  "key":"PmZi4yaVOpNLSZtnQS9p789321",
  "rand_str":"542XoRck0eNL9fGL",
  "enc_time":1,
  "expire_at":1795609055,
  "is_special":0,
  "cpp":{"danmu":{"key_ver":"1.0","key":"MKy68tTD41YmvJZwgVKQ"},
         "heartbeat":{"key_ver":"1.1","key":"68rdVozmeLwhgPoaGABH"}},
  "enc_data":"<base64 JSON>"
}}
```

`enc_data` 必须原样回传；`expire_at` 是秒级过期时间，缓存 5 分钟即可。

### 4.2 计算 auth

```
suffix = is_special == 1 ? "" : roomId + tt
secret = rand_str
repeat enc_time 次: secret = md5(secret + key)
auth   = md5(secret + key + suffix)
```

`tt` 为秒级时间戳。

### 4.3 取流

```
POST https://www.douyu.com/lapi/live/getH5PlayV1/{rid}
Content-Type: application/x-www-form-urlencoded
Referer: https://www.douyu.com/{rid}

enc_data=<enc_data>&tt=<tt>&did=<did>&auth=<auth>&cdn=<cdn>&rate=<rate>
&hevc=0&fa=0&ive=0&ver=Douyu_new&iar=0
```

`rate=-1` + `cdn=` 空时，返回全部档位与线路（用于构建清晰度列表）。
指定 `rate` 时服务端会给「最接近且有权」的档位，**真实档位以响应里的 `data.rate` 为准**。

实测（`work/test_v1.py`，房间 138243）：

| 请求 rate | 响应 rate | 文件名位率 | 说明 |
| --- | --- | --- | --- |
| -1 | 4 | — | 列表：原画1080P60(0/15168) 蓝光4M(4/4000) 超清(3/2000) 高清(2/900) |
| 0 | 4 | `_4000.flv` | 未登录拿不到原画，被降到蓝光4M |
| 4 | 4 | `_4000.flv` | |
| 3 | 3 | `_2000.flv` | |
| 2 | 2 | `_900.flv` | |

线路：`scdncmccgudst`（边缘，`re-weight` 最大）、`hw-h5`、`hs-h5`；`scdn*` 放最后更稳。
播放地址 = `rtmp_url` + `/` + `rtmp_live`（`rtmp_live` 已含 query，需 HTML unescape）。

> 未登录可到 蓝光4M；原画1080P60 需要登录 Cookie。

### 4.4 旧接口（已不必要）

`POST https://www.douyu.com/lapi/live/getH5Play/{rid}` 需要 `sign`，`sign` 由 `swf_api/homeH5Enc?rids=` 下发的混淆 JS（`ub98484234`）现算，dart_simple_live 现状就是 `dart_quickjs` 跑这段 JS。
该接口会**忽略** rate 请求（实测请求 0/3/4 全部返回同一个档位），已被 `getH5PlayV1` 取代。

---

## 5. 房间信息 / 列表 / 搜索（web）

| 用途 | 接口 | 说明 |
| --- | --- | --- |
| 房间详情 | `GET https://www.douyu.com/betard/{rid}` | `room` 节点：`room_name`、`room_pic`、`owner_name`、`owner_avatar`、`show_details`、`show_status`、`videoLoop`、`show_time`、`room_biz_all.hot` |
| 房间详情（备） | `GET https://www.douyu.com/swf_api/h5room/{rid}` | 含 `servers`、`cdnsWithName`、`wsproxy`、`h5_wsproxy` |
| 房间详情（备） | `GET https://www.douyu.com/swf_api/room/{rid}` | 老 flash 接口，含 `multirates`，但 `rtmp_url` 已为空 |
| 分类树 | `GET https://m.douyu.com/api/cate/list` | `cate1Info` / `cate2Info` |
| 分类房间 | `GET https://www.douyu.com/gapi/rkc/directory/mixList/2_{cate2Id}/{page}` | `data.rl`、`data.pgcnt` |
| 推荐 | `GET https://www.douyu.com/japi/weblist/apinc/allpage/6/{page}` | |
| 搜索房间 | `GET https://www.douyu.com/japi/search/api/searchShow` | `kw/page/pageSize` + Cookie `dy_did/acf_did` |
| 搜索主播 | `GET https://www.douyu.com/japi/search/api/searchUser` | 同上，`filterType=1` |
| web 三分类 | `GET https://capi.douyucdn.cn/api/v1/getThreeCate?tag_id=...&client_sys=android` | |

`show_status == 1` 且 `videoLoop != 1` 才算真在播；`videoLoop == 1` 是轮播。

---

## 6. 登录（APK 侧）

`com/douyu/module/user/p/login/common/MUserApi.java`、`login2/net/LoginNetApi.java`（classes11.dex）。
Host：`https://passport.douyu.com`，所有接口都带 `auth_position=auth_position_url`（即需要第 2 节那套 native 签名）。

| 用途 | 接口 |
| --- | --- |
| 账号密码登录 | `POST mgapi/member/passport/login?auth_position=auth_position_url` |
| 免密/长 token 登录 | `POST mgapi/member/passport/memoryLogin?auth_position=auth_position_url` |
| 登出 | `POST mgapi/member/passport/memoryLogout?auth_position=auth_position_url` |
| 短 token | `POST mgapi/member/passport/getShortToken?auth_position=auth_position_url` |
| 短信验证码 | `POST mgapi/member/passport/remotelogin/sendphonecaptcha?auth_position=auth_position_url` |
| 异地登录验证 | `POST mgapi/member/passport/remotelogin/verify/multi?auth_position=auth_position_url` |
| 扫码登录确认 | `POST scan/loginConfirm?auth_position=auth_position_url` |
| 扫码结果轮询 | `POST scan/checkLogin?auth_position=auth_position_url` |
| 用户信息 | `POST my_info` |

登录表单字段（`MUserAPIHelper.c()`）：

```
type=1
nicknameOrPhoneEncrypt  账号（native 加密，MakeUrlClient.d）
password                md5(明文密码)
biz_type=12
geetest_challenge / geetest_validate / geetest_seccode   极验 v3
client_id=12
device_name / device_model / forceBind
```

请求头：`User-Device: base64(did|v8.2.5)`、`aid: android1`、`channel: <渠道>`。
`DouyuLoginProcessor.DouyuLoginBundle.e(account, pwd)` 里 `pwd` 走 `DYMD5Utils.e`；账号走 native 加密。

> 因为账号字段是 native 加密 + 全站 `auth` 签名，纯 HTTP 无法完成 app 登录流程。
> 客户端要拿登录态，走 Web 登录拿 Cookie 更省事（见 6.1）。

### 6.1 播放侧认识的 Cookie
实测与 `getH5PlayV1` 的行为：

- `dy_did` / `acf_did` **必须与签名用的 `did` 一致**，否则会被当成游客。
- H5 会话需要 `acf_auth` + `acf_jwt_token` **同时存在**才生效；只带其中一个会 403。
- `dy_auth` 与 `acf_*` 混发会被边缘直接 403，需二选一（H5 优先）。
- `LTP0` 只用于 passport 续期，不要发给业务接口。

### 6.2 扫码登录（第三方可用）

passport 网页端的扫码流程不需要任何签名，实测可用：

```
POST https://passport.douyu.com/scan/generateCode
     client_id=1&isMultiAccount=0
     Cookie: dy_did=<did>; acf_did=<did>
     -> {"error":0,"data":{"code":"...","url":"https://m.douyu.com/topic/scan-login-middle-page?scan_code=...","expire":300}}

GET  https://passport.douyu.com/japi/scan/auth?time=<毫秒>&code=<code>
     -> error -2 未扫码 / 1 已扫码 / 0 已确认 / -1 失效
     -> error=0 时 data.url 为登录回调地址

GET  <data.url>?callback=appClient_json_callback&_=<毫秒>
     -> JSONP + Set-Cookie（dy_auth / acf_auth / acf_jwt_token / acf_uid ...）

GET  https://passport.douyu.com/lapi/passport/iframe/safeAuth?client_id=1
     Referer: https://www.douyu.com/directory/myFollow
     X-Requested-With: XMLHttpRequest
     Cookie: <登录后的完整 Cookie>
     -> error=0 并用 Set-Cookie 续期（斗鱼 Web 登录态约 7 天）
```

`did` 必须与取流签名使用的 did 相同，否则登录态绑在别的设备号上，取流仍按游客降档。
参考实现：`simple_live_core/lib/src/douyu_login.dart`。

---

## 7. 弹幕（APK 与 web 的差异）

- APK 用自研 IM（`libdy_im_sdk.so`、protobuf、`msg.douyu.com`），不适合第三方复刻。
- 老方案 `wss://danmuproxy.douyu.com:8506/` **已不可用**：实测 8501–8506 的 TLS 握手被拒，`ws://` 升级也无响应。
- 现在可用：**明文 TCP** `danmuproxy.douyu.com:8601`、`:8602`（8603 实测超时），协议仍是 STT。

帧结构（小端）：

| 偏移 | 大小 | 字段 |
| --- | --- | --- |
| 0 | 4 | 长度 = bodyLen + 9（**不含自身 4 字节**） |
| 4 | 4 | 长度重复 |
| 8 | 2 | 689 客户端→服务器 / 690 服务器→客户端 |
| 10 | 1 | 加密位，0 |
| 11 | 1 | 保留，0 |
| 12 | N | STT 文本，`\0` 结尾 |

STT 序列化：`key@=value/`，`@`→`@A`、`/`→`@S`。

最小交互（实测可收弹幕，脚本 `work/test_tcp_danmu.py`）：

```
type@=loginreq/roomid@={rid}/
type@=joingroup/rid@={rid}/gid@=1/
type@=mrkl/                      每 45s 心跳
```

服务端会下发 `type@=pingreq/tick@=.../`，必须回 `mrkl` 否则被断开。
`chatmsg` 关键字段：`nn`（昵称）、`txt`（内容）、`col`（调色板索引 1–7，不是 RGB）、`level`、`uid`、`rid`。

### 7.0 网页端的收弹幕链路（登录态按这个走）

登录态下网页并不直接用 8601 匿名流，而是：

```
gateway wss://wsproxy.douyu.com:667x/   （登录 + 加密握手）
  loginreq -> loginres
  livreq(alg_ver,key_ver) -> livres(nonce,its)
  lsigreq(sig,ts)
  服务端随后下发：
    setmsggroup/rid/gid        -> 记录 gid（通常为 1）
    msgrepeaterproxylist       -> 弹幕服列表（danmuproxy:8501..8505）

barrage wss://danmuproxy.douyu.com:850x/
  loginreq(roomid, username=uid, uid, ver=20220825, aver=218101901, ct=0)
  joingroup/rid/gid            -> 之后收 chatmsg / hischatmsg
```

网页进房会把 `hischatmsg`（历史弹幕）一起渲染，所以“弹幕数量”与匿名 8601 流不一致；
现在客户端在登录态下按上面两条连接走，未登录才退回 8601 匿名流。

### 7.1 发送弹幕

发送走网关 `wss://wsproxy.douyu.com:667x/`（`6671`–`6675`），不是接收用的 8601/8602。
网关地址从接口拿：

```
POST https://www.douyu.com/lapi/live/gateway/web/{rid}?isH5=1
  -> {"data":{"gateway":[{"ip":"...","port":8012},...],
              "wss":[{"domain":"wsproxy.douyu.com","port":6671},...]}}
```

连接 `wss` 后按顺序握手（frames 仍是 STT 689 帧）：

```
1) loginreq
   type@=loginreq/roomid@=<rid>/dfl@=
   /username@=<acf_username>
   /password@=<acf_auth_wl>
   /ltkid@=<acf_ltkid>
   /biz@=<acf_biz>
   /stk@=<acf_stk>
   /devid@=<did>
   /ct@=0/pt@=2/cvr@=0/tvr@=7/apd@=
   /jwt@=<acf_dmjwt_token>
   /rt@=<秒>/vk@=md5(rt + "r5*^5;}2#${XF[h+;'./.Q'1;,-]f'p[" + did)
   /ver@=20220825/aver@=218101901/dmbt@=chrome/dmbv@=152
2) 收到 loginres 后：
   type@=livreq/alg_ver@=1.0/key_ver@=<cpp.danmu.key_ver>
3) 收到 livres（含 nonce、its）：
   # 网页里 n = its || key.enc_time，its=0 时用 enc_time，不能直接按 0 次算
   secret = md5^max(its, enc_time)(nonce + cpp.danmu.key)
   sig    = md5(secret + cpp.danmu.key + rid + did + ts)
   type@=lsigreq/sig@=<sig>/ts@=<ts>
4) 发弹幕：
   type@=chatmessage/pe@=0/content@=<文本>/col@=0/dy@=<did>/sender@=<uid>
   /ifs@=0/nc@=0/dat@=0/rev@=0/tts@=<秒>/admzq@=0/cst@=<毫秒>
```

回执：`chatres` 或 `error`（`error/code@=...`）。
匿名连接不会带 `stk/jwt`，网关会直接 `error/code@=401000206` 并断开，所以**发弹幕必须登录**。
另外 `rt/vk/ver/aver/dmbt/dmbv` 不能省：缺了会返回 `error/code@=51`（登录失败）。
实测带上这些字段后 `loginres` 返回 `userid@=722249183/nickname@=SLEET1617`，即网关登录成功。
实测抓到的真实发送帧（页面内拦截，未落到服务端）：

```
pe@=0/content@=.../col@=0/type@=chatmessage/dy@=1ba149bd.../sender@=722249183
/ifs@=0/nc@=0/dat@=0/rev@=0/tts@=1795617287/admzq@=0/cst@=1795617298093/
```

---

## 8. 错误码（实测）

| code | 含义 | 触发条件 |
| --- | --- | --- |
| 0 | 成功 | |
| -9 | 时间戳错误 | `getH5Play*` 缺 `tt` |
| 2002 | 参数错误 | 缺必填参数 / 缺 time+auth |
| 2005 | 鉴权失败 | `auth` 校验不通过 |
| 999999 | 系统错误 | 老接口参数不全 |

响应体是 GBK 还是 UTF-8 不稳定，解码时请容错。

---

## 9. 与 APK 体验的差距

能对齐的：房间详情、清晰度档位与真实码率、多线路、播放地址、弹幕、分类/推荐/搜索。
对不齐的只有两处，且都不影响「看直播」：

1. **APK 的拉流接口签名**：需要 native；web 通道给出的是同一批线路，码率上限也一样（未登录蓝光4M，登录原画）。
2. **APK 账号密码登录**：需要 native 加密 + 极验 + 签名；替代方案是 Cookie 注入。

APK 独有的低延迟/P2P（`libdyplayer`、`libmgtvp2p`、`libtquic_jni`）属于播放器私有协议，客户端层面无法等价复刻，也不影响正常观看。
