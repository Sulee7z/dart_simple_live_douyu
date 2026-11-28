# 斗鱼模块改造说明

本仓库是 [xiaoyaocz/dart_simple_live](https://github.com/xiaoyaocz/dart_simple_live) 的修改版，改动集中在斗鱼（douyu）站点：

- 取流改为网页端 `getEncryption + getH5PlayV1`（纯 MD5 签名，去掉 quickjs 依赖）
- 房间信息只用 `betard/{rid}`
- 清晰度按服务端返回的真实 `rate` 分组，多线路回退
- 弹幕按网页端双连接实现：gateway(`wsproxy:667x`) 登录/加密握手 + barrage(`danmuproxy:850x`) 收弹幕，支持发送
- 扫码登录（passport `scan/generateCode` + `japi/scan/auth`），带 Cookie 注入与 safeAuth 续期
- App / TV 端账号入口

细节见：

- `docs/douyu_api.md`：接口清单（拉流 / 房间 / 登录 / 弹幕收发送 / 错误码）
- `docs/douyu_improvements.md`：改造点、构建说明、验证结果
- `tools/douyu_ref.py`：与 Dart 同逻辑的可执行参考实现
- `verify_dart/`：Dart 侧验证工程

上游代码与 LICENSE 保持不变，本仓库同样以 GPL-3.0 发布。
