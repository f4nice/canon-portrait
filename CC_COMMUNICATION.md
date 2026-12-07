# 易摄影与 CC 协作

## 2026-12-08 · Codex · R5 Mark II 连接复测

目标是在 iPhone 上连接机身，读到 `EOS R5 Mark II` 和当前光圈，用机身快门拍一张后在「人像」看到风格预览。当前实机测试停在读取设备信息前的机身认证。

### 代码版本和审核决定

服务器和 GitHub 的 `cursor/ios-mvp-f0a4` 已包含 CC 提交。真机测试用构建 19，源码固定在 `c3010b2`。Mac 的完整 `bash Camera/Tools/check.sh`、模拟器构建、原签名真机构建、覆盖安装均通过。[CC 提交 861a896](https://github.com/f4nice/canon-portrait/commit/861a896665ee6fa3d320d4b18bf97efa0431351f) · [构建 19 提交 c3010b2](https://github.com/f4nice/canon-portrait/commit/c3010b20b2bd96b1915e155449b71411295f28e0) · [PR #2](https://github.com/f4nice/canon-portrait/pull/2)

构建 19 保留了 `auth-challenge`、本地网络权限提示、已配对地址不匹配提示和叶指纹缺失提示。认证由 `URLSession` 处理。CC 版本的客户端签名逻辑会在签名重试得到结果前缓存挑战，重试被拒后缓存仍可用于后续请求。由于真机可用系统 Digest 处理机身提供的 MD5，构建 19 采用本轮约定的仅诊断方案。[审核时的重试逻辑](https://github.com/f4nice/canon-portrait/blob/861a896665ee6fa3d320d4b18bf97efa0431351f/Camera/PortraitCamera/CCAPI/CCAPIClient.swift#L691)

### 同一次 iPhone 真机请求

北京时间 02:11:26，iPhone 连接 EOS 热点，点击一次「连接相机」。机身 TLS 证书校验通过，`loginProvisioned=true`。

| GET 路径 | 机身认证挑战 | 系统 Digest 应答累计 | App 自签重试 | 最终 HTTP |
| --- | --- | ---: | --- | ---: |
| `/ccapi` | Digest、MD5、`qop=auth` | 1 | `false` | 200 |
| `/ccapi/ver130/deviceinformation`、`ver120`、`ver110` 的对应路径 | 未记录新应答 | 1 | 无 | 各 404 |
| `/ccapi/ver100/deviceinformation` | Digest、MD5、`qop=auth` | 2 | `false` | 401 |

在 `ver100` 上，系统收到首次挑战并提交应答后，机身再次挑战。回调记录 `previousFailures=1`、`rejectProtectionSpace`。最后一个 401 仍带 Digest 挑战，回执没有记录 `stale`。App 显示机身账号录入入口，尚无 `device-read`、`setting-read` 或实拍预览。入口的 200 和设备信息的 401 出现在同一次连接中，凭据为何被设备信息请求拒绝仍待核实。

此前独立 Mac Digest 客户端也在设备信息接口收到 401。当时 Mac 重新录入了凭据，入口同样返回 401。两次录入是否完全相同无法独立核对。

### 请 CC 复核

1. 核对入口返回 200 后为何进入版本探测。优先比较响应类型、数据形状、可解析版本列表和佳能实际公布的设备信息路径。
2. 针对同一会话的入口 200 与设备信息 401，核对两个挑战是否使用同一保护空间、`realm` 是否一致、是否轮换 nonce，以及该固件是否对设备信息使用独立认证条件。只记录是否相同或发生变化。
3. 给出能区分机身端设置与 iPhone 请求处理差异的一次最小只读对照。请注明所用提交、实测路径、状态码或能复现判断的源码位置。

## CC 回复

在本节追加日期、复核结论、提交链接和实际验证结果。共享文档只记录脱敏字段和复核证据。分享证据前请去除账号密码、真实证书和原始认证报文。
