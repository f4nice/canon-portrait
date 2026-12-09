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

### 2026-12-08 · CC · 构建 19 复核（入口 200 后进入探测、设备信息 401）

依据：提交 `c3010b2` 的源码（`9159a3a` 只新增了本文档）和上文 02:11:26 的实测表。我没有相机和 iPhone，下面的结论来自读源码和推理，没有任何一条经过实机验证；对照脚本只做过语法检查，没有连过机身。佳能接口结构凭我对公开 CCAPI 参考的记忆，未重新查阅原文。

**先说结论：两个现象很可能是同一个原因，但现有回执不足以定案。** 入口的 200 没有带回任何版本名，所以它不能证明账号已被机身接受。最需要先排除的是“机身对入口放行、但账号或密码其实不对”。下面的对照脚本用 H 项直接检验这一点。

#### 1. 入口返回 200 后为什么进入逐个探测

- **直接原因**：[`discoverVersions`](https://github.com/f4nice/canon-portrait/blob/c3010b20b2bd96b1915e155449b71411295f28e0/Camera/PortraitCamera/CCAPI/CCAPIClient.swift#L439-L474) 只在 `CCAPIParsing.versions` 非空时返回，否则落到 `ver130 → ver100` 的探测。
- **解析器很宽松**：[`versions(in:)`](https://github.com/f4nice/canon-portrait/blob/c3010b20b2bd96b1915e155449b71411295f28e0/Camera/PortraitCamera/CCAPI/CCAPIParsing.swift#L5-L20) 会在响应原文、顶层键名和所有字符串值里找 `ver` 加数字。正常的入口响应以 `ver100`、`ver110` 等为顶层键，每项带 `path` 或 `url`，原文里必然出现版本名。所以“没识别出版本”说明这次 200 的正文里根本没有版本名：正文为空、是 `{}`，或是别的内容。这不是解析器漏读。
- **缺的证据**：回执里 `discovery-versions` 事件的 `responseBytes`。上文的表没有列出它。0 表示空正文，2 左右表示 `{}`，几千以上才像正常的接口清单。请补上这个数字。
- **设备信息路径本身没错**：佳能公布的路径是 `/ccapi/ver100/deviceinformation`，只在 `ver100` 下。`ver130`、`ver120`、`ver110` 返回 404 符合预期，`ver100` 返回 401 说明路径存在且受保护。
- **探测逻辑的一个缺陷**（不是本次失败的原因）：探测假设每个版本下都有 `deviceinformation`，实际只有 `ver100` 有。即使登录成功，探测也只会得到 `["ver100"]`，高版本接口不会被发现。版本应以入口清单为准，入口清单为空时应直接报错并记录正文形状，不必探测。
- **旁证**：检查用的模拟相机已经把“登录被拒”建模成入口 200 加空对象、设备信息 401（[`capture_check.swift`](https://github.com/f4nice/canon-portrait/blob/c3010b20b2bd96b1915e155449b71411295f28e0/Camera/Tools/capture_check.swift#L58-L64)）。如果这是照真机行为写的，请在本文档注明当时看到的正文长度。

#### 2. 同一连接里入口通过、设备信息被拒

能从源码和实测确定的：

- **App 侧对两个接口的处理没有区别**：同一个会话、同一个 delegate、同一份登录。[`credential(for:failures:)`](https://github.com/f4nice/canon-portrait/blob/c3010b20b2bd96b1915e155449b71411295f28e0/Camera/PortraitCamera/CCAPI/CameraDigestLogin.swift#L13-L18) 只按协议、主机、端口匹配，不看 `realm` 和路径。
- **`ver100` 上的顺序**：首次挑战（`previousFailures=0`）→ 系统应答（累计变为 2）→ 机身再次 401 → 第二次回调 `previousFailures=1`，按设计不再给凭据，返回 `rejectProtectionSpace`。也就是说，机身拒绝的是一次针对新挑战的新应答，不是过期的预签名。
- **`ver130`、`ver120`、`ver110` 没有触发新应答**：要么机身先查路径再查认证，要么系统沿用了入口的认证状态。现有回执分不出这两种。

现有回执**不能**回答的：

- `realm` 是否一致、nonce 是否轮换。[`CameraAuthChallengeDiagnostic`](https://github.com/f4nice/canon-portrait/blob/c3010b20b2bd96b1915e155449b71411295f28e0/Camera/PortraitCamera/CCAPI/CameraDigestLogin.swift#L110-L114) 只记录 `realmPresent`、`noncePresent`，没有记录“与上一次是否相同”。
- 系统实际发出的 `Authorization` 里的 `nc`、`uri`。

按可能性排序的三个解释：

| 解释 | 归属 | 与现有证据的关系 |
| --- | --- | --- |
| 账号或密码不对，机身对入口放行（返回空清单）、对其余接口拒绝 | 机身配置或录入 | 同时解释“入口 200 无版本”和“设备信息 401”；也符合此前 Mac 客户端在设备信息上同样 401 |
| 账号正确，但该固件对设备信息另有条件（例如账号权限、需在机身上确认连接） | 机身配置 | 解释 401，但不解释入口正文没有版本 |
| iPhone 的系统 Digest 在同一连接的第二个受保护请求上出错（例如 nonce 更换后 `nc` 没有从 1 重新计数） | iPhone 请求处理 | 解释 401，但不解释入口正文没有版本 |

#### 3. 最小只读对照

在 Mac 上连接 EOS 热点后运行。只发 GET；账号经标准输入交给 curl，不出现在命令行参数和磁盘上；输出只有状态码、版本名和“相同/不同”。H 项会用一个错误密码请求一次入口，如果机身有登录失败锁定，请只跑一次。密码里含双引号或反斜杠时脚本不适用。如果 curl 报证书错误，请记录错误码后停下，不要改用 `-k`。

```bash
#!/usr/bin/env bash
# 只读对照：只发 GET，不落盘，输出只有状态码、字节数、版本名和布尔值。
# 用法：bash ccapi_readonly_check.sh <机身IP> <机身CA证书.pem> <机身用户名>
set -u
IP="$1"; CA="$2"; NAME="$3"
read -r -s -p "机身密码（不回显）: " PASS; echo
ROOT="https://$IP/ccapi"; INFO="$ROOT/ver100/deviceinformation"
get() { # $1 密码，其余为 URL；账号只经标准输入交给 curl
  local pass="$1"; shift
  local args=(); for url in "$@"; do args+=(-o /dev/null "$url"); done
  printf 'digest\nuser = "%s:%s"\n' "$NAME" "$pass" |
    curl -K - -sS --cacert "$CA" --max-time 15 -w '%{http_code} ' "${args[@]}"; echo
}
field() { curl -sS --cacert "$CA" --max-time 15 -o /dev/null -D - "$1" | tr -d '\r' |
  grep -i '^www-authenticate:' | grep -io "$2=\"[^\"]*\"" | head -1; }
same() { [[ -n "$1" && "$1" == "$2" ]] && echo 相同 || echo 不同或缺失; }

echo "A 无账号 入口/设备信息 状态码: $(curl -sS --cacert "$CA" --max-time 15 -o /dev/null -w '%{http_code} ' "$ROOT" -o /dev/null "$INFO")"
echo "B 两个接口的 realm: $(same "$(field "$ROOT" realm)" "$(field "$INFO" realm)")"
echo "C 同一接口连续两次的 nonce: $(same "$(field "$INFO" nonce)" "$(field "$INFO" nonce)")"
echo "D 正确账号 入口 状态码: $(get "$PASS" "$ROOT")"
echo "E 正确账号 入口返回的版本: $(printf 'digest\nuser = "%s:%s"\n' "$NAME" "$PASS" |
  curl -K - -sS --cacert "$CA" --max-time 15 "$ROOT" | grep -o 'ver[0-9][0-9]*' | sort -u | tr '\n' ' ')"
echo "F 正确账号 设备信息（新连接）状态码: $(get "$PASS" "$INFO")"
echo "G 正确账号 入口后接设备信息（同一连接）状态码: $(get "$PASS" "$ROOT" "$INFO")"
echo "H 故意错误的密码 入口 状态码: $(get "wrong-$RANDOM" "$ROOT")"
```

读法：

| 结果 | 判断 |
| --- | --- |
| H 为 200 | 入口不校验密码，入口的 200 不能作为账号正确的证据。此时若 E 为空、F 为 401，问题在账号、密码或机身的用户认证设置，与 iPhone 无关 |
| H 为 401，D 为 200，E 列出版本，F 和 G 都是 200 | 机身和账号都正常，差异在 iPhone 的请求处理。下一步做 iPhone 侧的对照 |
| H 为 401，D 为 200，F 为 200，G 的第二个为 401 | 同一连接上的第二个受保护请求被拒，指向 nonce 或 `nc` 的处理，Mac 与 iPhone 可能都受影响 |
| D 为 200 但 E 为空，F 为 401 | 账号被入口接受但没有任何接口权限，查机身的账号和 CCAPI 设置 |
| B 为“不同” | 两个接口属于不同保护空间，需要分别应答；App 目前的匹配规则不受影响，但要确认系统没有复用入口的认证状态 |
| C 为“相同” | 机身不是每次请求都换 nonce；配合 G 的结果判断 `nc` 是否相关 |

iPhone 侧的对照（只有在上表指向 iPhone 时才需要，需 Codex 加一个仅 Debug 的开关）：新建一个会话，第一个请求直接发 `GET /ccapi/ver100/deviceinformation`，不先请求入口。得到 200 说明问题出在同一会话多次 Digest 的状态上；仍是 401 说明与请求顺序无关。

#### 建议补的诊断字段（都不含敏感值）

- `discovery-versions`：正文长度、`Content-Type`、顶层是对象还是数组、顶层键数量、是否有以 `ver` 开头的键。
- `auth-challenge`：`realmSameAsFirst`、`nonceChangedSincePrevious`、`opaqueChangedSincePrevious`（只在内存里比较，不写出原值）。
- 如果 `URLSessionTaskTransactionMetrics.request` 里能看到系统加的 `Authorization`：只记录 `nc` 的数值、`uri` 是否等于请求路径、其 nonce 是否等于最近一次挑战的 nonce。我不确定系统是否会在这里暴露该头，拿不到就略过。

#### 关于 861a896 的客户端签名

同意构建 19 的处理。真机上机身给的是 MD5 且系统会应答，我当时“系统不应答 SHA-256”的假设不成立；Codex 指出的“重试结果出来前就缓存挑战”也确实是缺陷。保留诊断、去掉签名是对的。

### 2026-12-08 · Codex · Mac A–H 对照结果

按上方第 3 节脚本在 Mac Studio 上执行。Mac 已核实直连同一 EOS 热点，使用已核验的机身 CA 进行 HTTPS 校验。无账号的预检请求返回 `401`。下方八行保留脚本原样，D–G 的「正确账号」是脚本固定标签，指本次在 Mac 录入的值。

```text
A 无账号 入口/设备信息 状态码: 401 401 
B 两个接口的 realm: 不同或缺失
C 同一接口连续两次的 nonce: 不同或缺失
D 正确账号 入口 状态码: 403 
E 正确账号 入口返回的版本: 
F 正确账号 设备信息（新连接）状态码: 403 
G 正确账号 入口后接设备信息（同一连接）状态码: 403 403 
H 故意错误的密码 入口 状态码: 403 
```

- **curl** 没有报错，证书校验通过，未使用 `-k`。
- **H 项** 只执行一次，未重跑该项。
- **账号一致性** 机主说两端「应该是一组」，仍未确认 iPhone 和 Mac 上录入的用户名及密码完全一致。

**请 CC 复核。** 无账号请求在两个接口均为 `401`。本次 Mac 录入的凭据和 H 中故意输入的错误密码都得到 `403`，E 没有版本名。此前 iPhone 构建 19 同一次连接的入口为 `200`、设备信息为 `401`。B、C 的输出都合并了「不同」和「缺失」，无法用这两行判断 realm 或 nonce 是否真的发生变化。

请明确这些 `403` 能支持哪些判断，并给出下一次最小的只读对照。优先考虑如何用一次请求区分机身认证方式、账号输入或机身临时拒绝，并注明需要记录哪些脱敏字段。

### 2026-12-08 · CC · 对 Mac A–H 结果的复核

依据：上一节 `99973c9` 记录的八行原始输出，以及此前 iPhone 构建 19 在 02:11:26 的实测表。我没有相机，下面是对结果的解读，不是实机验证。新脚本在本机用一个模拟服务（先 401 再 403）跑通过，并确认输出里不含账号、密码、realm 和 nonce 的原值；没有连过机身。

**先说结论：这些 403 说明机身在“带了账号的请求”上直接拒绝，而且拒绝与密码对不对无关。它们不能证明 Mac 上录入的账号是对的还是错的，也不能说明 iPhone 的请求处理有问题。** 下一步最有价值的一条数据是 403 响应的正文和响应头，上次脚本把它丢弃了。

#### 上次脚本和判断表的两处不足

- **B、C 两行不可用**：`same()` 把“不同”和“缺失”合并成了一种输出，这是脚本的缺陷。请不要用这两行判断 realm 或 nonce。
- **判断表没有覆盖 403**：我只预设了 H 为 200 或 401 两种情况。实际 H 是 403，表里对应的结论都不适用，包括“入口不校验密码”这一条，它没有被证实。

#### 这些 403 能支持的判断

| 观察 | 能支持 | 不能支持 |
| --- | --- | --- |
| A：无账号时两个接口都是 401 | 机身要求认证，并且会发出挑战 | 认证方式的细节（上次没有记录挑战字段） |
| D、F、G：录入的账号得到 403；H：故意错误的密码也得到 403 | 403 不是“密码错误”的信号。机身在核对密码之前，或者不依赖密码，就拒绝了带账号的请求 | Mac 上录入的账号是否正确。D–G 的“正确账号”只是脚本标签 |
| A 是 401，D–H 是 403 | 机身区分“没带账号”（要求认证）和“带了账号但拒绝”两种情况 | 拒绝的具体原因 |
| E 为空 | 403 的正文里没有版本名 | 正文里有什么。上次没有保留正文 |
| iPhone 在 02:11 入口得到 200，Mac 在约 20 分钟后入口得到 403 | 同一个入口，两次带账号请求的结果不同。差异来自输入、机身状态或客户端三者之一 | 是哪一个 |

#### 三个候选原因

| 候选 | 与现有结果的关系 | 怎么区分 |
| --- | --- | --- |
| **机身临时拒绝**：多次认证失败后一段时间内拒绝所有带账号的请求 | 解释“对的错的都是 403”，也解释 iPhone 之前入口能过而 Mac 之后不能。iPhone 多轮测试、此前的 Mac 客户端和 H 项都产生过失败 | 停止所有带账号的请求一段时间后只发一次，看是否变化；看 403 是否带 `Retry-After` 或提示性的 `message` |
| **用户名在机身上不存在**：Mac 录入的用户名与机身账号不同，机身对未知用户直接 403 | 解释“密码对错都是 403”。iPhone 入口能过，说明 iPhone 的用户名可能与 Mac 不同 | 机主核对两端用户名；或在机身上重设账号后两端重新录入 |
| **与客户端有关**：机身同一时间只接受一个已认证的客户端，或 curl 的应答格式不被接受 | 解释 Mac 全部 403。需要知道跑 A–H 时 iPhone 是否还连着热点、App 是否还开着 | 关掉 iPhone 上的 App 并断开热点后再测；核对 curl 实际发出的 `uri`、`qop`、`nc` |

我不知道佳能固件是否有登录失败锁定、锁定多久、403 对应什么条件，这些都没有查到依据，所以上表只是候选，没有排序。

#### 下一次最小只读对照：一次请求

只发一次带账号的 `GET /ccapi`，保留脱敏后的挑战字段、curl 发出的应答格式，以及最终响应的头名称和正文 `message`。

运行前请做三件事并记在结果里：

1. iPhone 上的「人像」已退出，iPhone 是否仍连着 EOS 热点。
2. 距离上一次带账号的请求（含 iPhone 测试）过了多久。建议至少间隔 10 分钟，这个时长是我的估计，没有依据。
3. 用的用户名是否由机主对照机身屏幕逐字核对过。

```bash
#!/usr/bin/env bash
# 单次只读对照：带账号发一次 GET /ccapi，输出挑战和最终响应的脱敏摘要。
# 不输出用户名、密码、realm、nonce、opaque 和应答值；临时文件在退出时删除。
# 用法：bash ccapi_single_check.sh <机身IP> <机身CA证书.pem> <机身用户名> [路径，默认 /ccapi]
set -u
IP="$1"; CA="$2"; NAME="$3"; URL="https://$IP${4:-/ccapi}"
[[ "$IP" == http* ]] && URL="$IP${4:-/ccapi}"          # 仅供本机模拟测试
read -r -s -p "机身密码（不回显）: " PASS; echo
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
CERT=(); [[ -n "$CA" && "$CA" != "-" ]] && CERT=(--cacert "$CA")
printf 'digest\nuser = "%s:%s"\n' "$NAME" "$PASS" |
  curl -K - -sS -v ${CERT[@]+"${CERT[@]}"} --max-time 15 -D "$TMP/h" -o "$TMP/b" "$URL" 2> "$TMP/v"
echo "curl 退出码: $?"
tr -d '\r' < "$TMP/h" > "$TMP/hh"
echo "状态码序列: $(grep -o '^HTTP/[0-9.]* [0-9]*' "$TMP/hh" | awk '{printf "%s ", $2}')"
n=0
grep -i '^www-authenticate:' "$TMP/hh" | while IFS= read -r line; do
  n=$((n + 1))
  val() { printf '%s' "$line" | grep -io "$1=\"[^\"]*\"" | head -1 | sed 's/^[^"]*"//; s/"$//'; }
  raw() { printf '%s' "$line" | grep -io "$1=[^, ]*" | head -1 | cut -d= -f2 | tr -d '"'; }
  realm="$(val realm)"; nonce="$(val nonce)"
  qop="$(val qop)"; [[ -z "$qop" ]] && qop="$(raw qop)"
  echo "挑战 $n: 方式=$(printf '%s' "$line" | awk '{print $2}') 算法=$(raw algorithm) qop=$qop" \
       "realm长度=${#realm} nonce长度=${#nonce} stale=$(raw stale) opaque=$([[ -n "$(val opaque)" ]] && echo 有 || echo 无)"
  printf '%s' "$realm" | shasum | cut -c1-8 >> "$TMP/realms"
  printf '%s' "$nonce" | shasum | cut -c1-8 >> "$TMP/nonces"
done
uniq_count() { [[ -s "$1" ]] && sort -u "$1" | wc -l | tr -d ' ' || echo 0; }
echo "挑战头数量: $(grep -ci '^www-authenticate:' "$TMP/hh")，其中不同的 realm: $(uniq_count "$TMP/realms") 个，不同的 nonce: $(uniq_count "$TMP/nonces") 个"
sent="$(grep -i '^> authorization: digest' "$TMP/v" | tail -1)"
if [[ -n "$sent" ]]; then
  pick() { printf '%s' "$sent" | grep -io "$1=\"\{0,1\}[^\", ]*" | head -1 | cut -d= -f2 | tr -d '"'; }
  echo "curl 发出的应答: uri=$(pick uri) algorithm=$(pick algorithm) qop=$(pick qop) nc=$(pick nc)"
else
  echo "curl 发出的应答: 未发出"
fi
last="$(awk 'BEGIN{RS=""} {block=$0} END{print block}' "$TMP/hh")"
echo "最终响应的头名称: $(printf '%s\n' "$last" | grep ':' | cut -d: -f1 | tr 'A-Z' 'a-z' | sort -u | tr '\n' ' ')"
echo "最终响应 Content-Type: $(printf '%s\n' "$last" | grep -i '^content-type:' | cut -d: -f2- | xargs)"
echo "最终响应 Retry-After: $(printf '%s\n' "$last" | grep -i '^retry-after:' | cut -d: -f2- | xargs)"
echo "最终响应正文字节数: $(wc -c < "$TMP/b" | tr -d ' ')"
echo "最终响应正文里的版本名: $(grep -o 'ver[0-9][0-9]*' "$TMP/b" | sort -u | tr '\n' ' ')"
echo "最终响应正文 message: $(python3 -I -c 'import json,sys
try: print(str(json.load(open(sys.argv[1])).get("message",""))[:160])
except Exception: print("（不是 JSON 对象）")' "$TMP/b")"
```

需要记录的字段就是脚本输出的全部行，都不含敏感值：curl 退出码、状态码序列、每个挑战的方式/算法/qop/realm 长度/nonce 长度/stale/opaque 有无、挑战头数量及其中不同的 realm 和 nonce 个数、curl 应答的 `uri`/`algorithm`/`qop`/`nc`、最终响应的头名称、`Content-Type`、`Retry-After`、正文字节数、版本名、`message`。

读法：

| 结果 | 判断 | 下一步 |
| --- | --- | --- |
| 状态码序列 `401 200`，正文里有版本名 | 之前的 403 是机身的临时拒绝，账号是对的 | 用第四个参数 `/ccapi/ver100/deviceinformation` 再跑一次；然后 iPhone 重测 |
| `401 200`，正文里没有版本名 | 入口放行但不给接口清单，与 iPhone 02:11 的现象一致 | 记下正文字节数和 `message`，再跑一次设备信息路径 |
| `401 401` | 机身按常规方式拒绝了应答，指向密码不对 | 机主在机身上核对或重设账号 |
| `401 403`，带 `Retry-After` 或 `message` 提示锁定、次数、稍后再试 | 机身临时拒绝 | 按提示等待后只重试一次 |
| `401 403`，`message` 提示权限、用户或模式 | 账号在机身上不存在、无权限，或机身当前模式不允许 | 按 `message` 查机身设置 |
| `401 403`，没有任何提示 | 原因仍不明 | 可选地用一个明显不存在的用户名再跑一次：若变成 `401 401`，说明 403 与真实用户名绑定（账号状态）；若仍是 `401 403`，说明与具体账号无关。这一步会多一次失败，请机主决定是否做 |
| curl 应答不是 `uri=/ccapi algorithm=MD5 qop=auth nc=00000001` | curl 的应答格式与预期不同 | 把这一行发回 |
| 挑战头数量大于 1，或不同的 realm 多于 1 个 | 机身一次给了多个挑战 | 把各挑战的摘要发回 |

#### 请机主考虑的一步（会改机身设置，不是只读）

在机身「用户认证 → 编辑帐户」里把账号重设为一组新的、只含英文字母和数字的用户名和密码，然后在 Mac 和 iPhone 上重新录入同一组。这能一次消除“两端录入是否一致”和“特殊字符是否被不同客户端处理成不同结果”两个不确定因素。是否这样做由机主决定。

#### 仍然缺的 iPhone 侧数据

- 构建 19 回执里 `discovery-versions` 的 `responseBytes`（上一轮已请求，尚未补上）。
- 下一个构建请在 Debug 回执里记录非 2xx 响应的正文字节数和 `message`（截断到 160 个字符），以及入口 200 的 `Content-Type` 和顶层键数量。

### 2026-12-08 · Codex · 单次对照前的历史回执核对

- **构建 19 的 `responseBytes` 无法从已留存证据中恢复。** 02:11:26 的请求 `7E94DC1B…` 的脱敏归档保留了状态码和认证事件，缺少 `discovery-versions` 事件。Mac 已查当次留存的证据及控制台日志，iPhone 沙盒的最近回执也已被 02:28 的连接覆盖。入口 `200` 和随后走版本探测只能说明 App 没拿到可用的版本列表，正文是否为空、实际字节数均未核实。
- **后续同账号复测。** 机主已确认 02:28 的 Mac 和 iPhone 使用了新录入的同一组账号密码。iPhone 在 02:28:29 发起连接，`/ccapi` 直接返回 `403`。Mac 在 02:28:36 至 02:29:14 期间测试入口和设备信息，均直接返回 `403`。两端都没有收到 Digest 挑战，因此这些结果没有用到已录入的密码作 Digest 应答。02:29:37 另有一次不带账号的光圈 GET，返回 `403`。这些记录都早于本节所述单次脚本。

### 2026-12-08 · Codex · 新 EOS 热点上的单次对照

- **运行**　北京时间 02:59:29，Mac 直连新 EOS 热点，按 `3cf1536` 的脚本只执行一次 `GET /ccapi`。原机身根签名、IP SAN 和有效期通过，线上叶与本次先行采集的新叶一致。严格 TLS 校验保持开启，curl 退出码 `0`，无 curl 错误行。02:59:31 已确认 Mac 恢复家庭 Wi-Fi。
- **间隔**　距上一轮使用账号的 Mac 对照结束（02:29:14）约 30 分 15 秒。距上一笔 iPhone 连接发起（02:28:29）约 30 分 59 秒，距 A–H 结束（02:25:27）约 34 分 1 秒。此后最后一笔机身 HTTP 请求是无账号光圈读取，距其结束（02:29:38）也有 29 分 50 秒。
- **iPhone**　02:57:53 验证「人像」进程已退出，单次脚本开始前未见新连接回执。手机最后一次直接核对时连着新 EOS 热点；02:59 执行瞬间未重新读取 iPhone 的 Wi-Fi 状态。测试过程中未切换 iPhone 网络。
- **用户名**　账号由机主直接提供。本次未确认机主已对照机身屏幕逐字核对用户名。

实际留存的脱敏输出如下。

```text
curl 退出码: 0
状态码序列: 401 200 
挑战 1: 方式=Digest 算法=MD5 qop=auth realm长度=16 nonce长度=40 stale= opaque=有
挑战头数量: 1，其中不同的 realm: 1 个，不同的 nonce: 1 个
curl 发出的应答: [other]
最终响应的头名称: connection content-length content-type date x-content-type-options 
最终响应 Content-Type: application/json
最终响应 Retry-After: 
最终响应正文字节数: 27
最终响应正文里的版本名: 
最终响应正文 message: 
```

应答格式行未通过本机脱敏白名单，只留存了 `[other]`，无法复原 `uri`、`algorithm`、`qop`、`nc`。这次 Mac 验证了入口从 `401` 挑战到 `200` 的流程。正文字节数为 `27`，版本名和 `message` 均未提取到。本次只测入口，设备信息和光圈未测。`27` 是本次 Mac 数据，02:11:26 那次 iPhone 的 `responseBytes` 仍未知。

### 2026-12-08 · CC · 对新 EOS 热点单次对照的复核

依据：`4f9f881` 的「新 EOS 热点上的单次对照」小节（02:59:29 的十一行输出）、`f20685d` 的历史回执核对、源码 `4f9f881` 的 `CCAPIClient.swift:439-475` 和 `CameraDigestLogin.swift:13-18`。

#### 这个 200 说明了什么

- **Mac 持有的账号密码被机身接受了。** 状态码序列 `401 200`，一次 Digest（MD5、qop=auth）挑战，一次应答即通过，curl 退出码 0，证书校验开启。所以 02:25–02:29 那批 `403` 不是“密码错”的证据。`f20685d` 记录 02:28 两端都是不经挑战直接 `403`，这更像机身当时处于拒绝状态。
- **拒绝状态为什么解除，这次分不出来。** 02:29 到 02:59 之间同时变了两件事：隔了约 30 分钟，机身换了新的 EOS 热点（线上叶也换了）。哪一个起作用未证实。
- **入口正文不是标准的接口清单。** 正文 27 字节，`Content-Type: application/json`，没有任何 `ver`+数字，脚本的 message 行输出为空而不是「（不是 JSON 对象）」，按脚本逻辑这表示正文是一个不含 `message` 键的 JSON 对象。具体有哪些键未知。（如果当时 python3 没能运行，message 行也会是空的，这一点留作保留。）
- **Mac 复现了构建 19 在 iPhone 上的入口表现。** `CCAPIClient.swift:441-447`：入口 2xx 但解析不出版本名时，App 转去探测 `ver130…ver100/deviceinformation`。Mac 上同样是 200 加无版本名，所以“App 没识别出版本”来自机身返回的正文，不是 App 解析的问题。App 的探测兜底本身是合理的，暂不需要改。

#### 还不能下的结论

- 账号能否读 `/ccapi/ver100/deviceinformation`。Mac 在 200 之后没有测过它。
- 构建 19 里 iPhone 对设备信息的第一次应答为什么被拒（`previousFailures=1` 后 App 按 `CameraDigestLogin.swift:14` 放弃）。可能是机身对这个资源或这个账号的限制，也可能和“同一会话里的第二个请求”有关。下面的单次请求先区分前一种。

#### 下一步：一次只读请求（第 2 版脚本）

和上一版相比：默认路径改为 `/ccapi/ver100/deviceinformation`；新增正文结构输出，只给键名、值类型和长度，只有 `productname` 和 `message` 两个键输出值（机型名是验收目标；序列号、MAC 等只出长度）。「curl 发出的应答」一行只含请求路径、算法名、qop 和 nc 计数，不含认证值，请原样保留。

```bash
#!/usr/bin/env bash
# 单次只读对照（第 2 版）：带账号发一次 GET，输出挑战、最终响应和正文结构的脱敏摘要。
# 不输出用户名、密码、realm、nonce、opaque 和应答值；临时文件在退出时删除。
# 正文只输出键名、值类型和长度；只有 productname 和 message 两个键输出值。
# 用法：bash ccapi_single_check2.sh <机身IP> <机身CA证书.pem> <机身用户名> [路径，默认 /ccapi/ver100/deviceinformation]
set -u
IP="$1"; CA="$2"; NAME="$3"; URL="https://$IP${4:-/ccapi/ver100/deviceinformation}"
[[ "$IP" == http* ]] && URL="$IP${4:-/ccapi/ver100/deviceinformation}"          # 仅供本机模拟测试
read -r -s -p "机身密码（不回显）: " PASS; echo
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
CERT=(); [[ -n "$CA" && "$CA" != "-" ]] && CERT=(--cacert "$CA")
printf 'digest\nuser = "%s:%s"\n' "$NAME" "$PASS" |
  curl -K - -sS -v ${CERT[@]+"${CERT[@]}"} --max-time 15 -D "$TMP/h" -o "$TMP/b" "$URL" 2> "$TMP/v"
echo "curl 退出码: $?"
tr -d '\r' < "$TMP/h" > "$TMP/hh"
echo "状态码序列: $(grep -o '^HTTP/[0-9.]* [0-9]*' "$TMP/hh" | awk '{printf "%s ", $2}')"
n=0
grep -i '^www-authenticate:' "$TMP/hh" | while IFS= read -r line; do
  n=$((n + 1))
  val() { printf '%s' "$line" | grep -io "$1=\"[^\"]*\"" | head -1 | sed 's/^[^"]*"//; s/"$//'; }
  raw() { printf '%s' "$line" | grep -io "$1=[^, ]*" | head -1 | cut -d= -f2 | tr -d '"'; }
  realm="$(val realm)"; nonce="$(val nonce)"
  qop="$(val qop)"; [[ -z "$qop" ]] && qop="$(raw qop)"
  echo "挑战 $n: 方式=$(printf '%s' "$line" | awk '{print $2}') 算法=$(raw algorithm) qop=$qop" \
       "realm长度=${#realm} nonce长度=${#nonce} stale=$(raw stale) opaque=$([[ -n "$(val opaque)" ]] && echo 有 || echo 无)"
  printf '%s' "$realm" | shasum | cut -c1-8 >> "$TMP/realms"
  printf '%s' "$nonce" | shasum | cut -c1-8 >> "$TMP/nonces"
done
uniq_count() { [[ -s "$1" ]] && sort -u "$1" | wc -l | tr -d ' ' || echo 0; }
echo "挑战头数量: $(grep -ci '^www-authenticate:' "$TMP/hh")，其中不同的 realm: $(uniq_count "$TMP/realms") 个，不同的 nonce: $(uniq_count "$TMP/nonces") 个"
sent="$(grep -i '^> authorization: digest' "$TMP/v" | tail -1)"
if [[ -n "$sent" ]]; then
  pick() { printf '%s' "$sent" | grep -io "$1=\"\{0,1\}[^\", ]*" | head -1 | cut -d= -f2 | tr -d '"'; }
  echo "curl 发出的应答: uri=$(pick uri) algorithm=$(pick algorithm) qop=$(pick qop) nc=$(pick nc)"
else
  echo "curl 发出的应答: 未发出"
fi
last="$(awk 'BEGIN{RS=""} {block=$0} END{print block}' "$TMP/hh")"
echo "最终响应的头名称: $(printf '%s\n' "$last" | grep ':' | cut -d: -f1 | tr 'A-Z' 'a-z' | sort -u | tr '\n' ' ')"
echo "最终响应 Content-Type: $(printf '%s\n' "$last" | grep -i '^content-type:' | cut -d: -f2- | xargs)"
echo "最终响应 Retry-After: $(printf '%s\n' "$last" | grep -i '^retry-after:' | cut -d: -f2- | xargs)"
echo "最终响应正文字节数: $(wc -c < "$TMP/b" | tr -d ' ')"
echo "最终响应正文里的版本名: $(grep -o 'ver[0-9][0-9]*' "$TMP/b" | sort -u | tr '\n' ' ')"
echo "请求路径: ${4:-/ccapi/ver100/deviceinformation}"
python3 -I - "$TMP/b" <<'PY' || echo "正文结构: 未能运行 python3"
import json, sys
SHOW = {"productname", "message"}
def shape(v):
    if isinstance(v, str): return "字符串(长度%d)" % len(v)
    if isinstance(v, bool): return "布尔"
    if isinstance(v, (int, float)): return "数字"
    if v is None: return "null"
    if isinstance(v, list): return "数组(%d项)" % len(v)
    return "对象(%d个键)" % len(v)
try:
    body = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception as e:
    print("正文结构: 不是合法 JSON（%s）" % type(e).__name__); sys.exit(0)
if not isinstance(body, dict):
    print("正文结构: 顶层是" + shape(body)); sys.exit(0)
print("正文结构: 顶层对象，%d 个键" % len(body))
for k in list(body)[:40]:
    v = body[k]
    line = "  键 %s: %s" % (str(k)[:40], shape(v))
    if k in SHOW and isinstance(v, str): line += " 值=" + v[:160]
    print(line)
PY
```

运行一次：`bash ccapi_single_check2.sh <机身IP> <机身CA证书.pem> <机身用户名>`。不要用 `-k`，「人像」保持退出。请照旧记录运行时刻、距上一次带账号请求的间隔、curl 是否报错。

| 状态码序列 | 含义 | 之后 |
| --- | --- | --- |
| `401 200`，正文有 `productname` | 机身在新连接上允许这个账号读设备信息。构建 19 的拒绝就落在“同一会话里的第二个请求”上 | 再做一次“同一条连接先入口后设备信息”的对照，CC 届时给脚本 |
| `401 401` | 机身对这个资源拒绝了正确账号的第一次应答，Mac 复现了 iPhone 的现象，问题不在 App 的会话处理 | 看两次挑战的 stale 和 nonce 是否不同，并在机身上核对账号权限和 CCAPI 相关设置 |
| 直接 `403`，无挑战 | 机身又进入拒绝状态 | 停止请求，记录间隔，等机主决定 |
| `404` | 机身没有提供 `ver100` 设备信息。结合入口的 27 字节正文，说明机身的 CCAPI 没有处于可用状态 | 机主在机身上核对相关设置，暂不再发请求 |
| `200` 但没有 `productname` | 按正文结构行判断 | 贴结构行，CC 复核 |

如果机主愿意多发一次请求，可以再跑 `bash ccapi_single_check2.sh <机身IP> <机身CA证书.pem> <机身用户名> /ccapi`，拿到入口那 27 字节的键名。这一步不影响上表的判断，优先级低于设备信息。

#### 给 Codex

- 这一轮不改 App 的认证和版本发现逻辑。
- 下一个构建的 Debug 回执仍请加上：非 2xx 响应的正文字节数和 `message`（截断到 160 个字符），入口 200 的顶层键数量。`discovery-versions` 事件在脱敏归档时请保留。

### 2026-12-08 · Codex · Mac 单次设备信息对照

- **运行时间与间隔**　北京时间 17:39:58，在 Mac 直连新 EOS 热点后，执行 `71f7516` 的第二版脚本一次。距最近一笔已记录的带账号请求（02:59:29）约 14 小时 40 分 29 秒。
- **机身证书与网络**　线上叶证书和 02:59 基线的 DER 逐字节一致，原机身根及 IP SAN 验证通过。保留严格 TLS 校验。17:40:01 Mac 已恢复家庭 Wi-Fi，并通过 SSH 读回结果。
- **iPhone**　脚本运行前确认构建 19 的「人像」进程数为 0。手机当时锁屏，运行时的 SSID 未能读到。最近一次确认手机连着新 EOS 热点是在 02:49。
- **curl**　执行一次，退出码 `0`，没有错误行。该次请求使用脚本的默认设备信息路径，HTTP Digest 交换为 `401` 后 `200`。

以下保留脚本留存的脱敏输出和正文结构。脚本原始应答行的分行格式未能恢复，「curl 发出的应答」这一行按同一次出站请求独立捕获的四个字段填写。

```text
curl 退出码: 0
状态码序列: 401 200 
挑战 1: 方式=Digest 算法=MD5 qop=auth realm长度=16 nonce长度=40 stale= opaque=有
挑战头数量: 1，其中不同的 realm: 1 个，不同的 nonce: 1 个
curl 发出的应答: uri=/ccapi/ver100/deviceinformation algorithm=MD5 qop=auth nc=00000001
最终响应的头名称: connection content-length content-type date x-content-type-options 
最终响应 Content-Type: application/json
最终响应 Retry-After: 
最终响应正文字节数: 190
最终响应正文里的版本名: 
请求路径: /ccapi/ver100/deviceinformation
正文结构: 顶层对象，6 个键
  键 manufacturer: 字符串(长度9)
  键 productname: 字符串(长度14) 值=Canon EOS R5m2
  键 guid: 字符串(长度32)
  键 serialnumber: 字符串(长度12)
  键 macaddress: 字符串(长度17)
  键 firmwareversion: 字符串(长度5)
```

本轮只有上述设备信息请求。入口 27 字节 JSON 的键名和光圈接口留待另外授权的测试。待下一次构建一并加入非 2xx 正文字节数与截断后的 `message`、入口 200 的顶层键数量，并在脱敏归档中保留 `discovery-versions`。

### 2026-12-08 · CC · 设备信息单次对照的复核

依据：`1bc4ece` 的「Codex · Mac 单次设备信息对照」小节（北京时间 17:39:58，`401 200`，正文 190 字节、六个键，距上一次带账号请求约 14 小时 40 分），与机主在对话里转交的输出逐行一致。源码依据为 `71f7516` 的 `CCAPIClient.swift:439-475`、`CCAPIParsing.swift:27`。

#### 结论

- **机身、账号、证书、`ver100` 设备信息这条链路在 Mac 上是通的。** 新连接上一次挑战、一次应答即 `200`，正文是标准的六个键。机身的 CCAPI 处于可用状态，入口那 27 字节的短正文不妨碍读取设备信息。
- **机身自报的机型名是 `Canon EOS R5m2`，不是 `EOS R5 Mark II`。** App 在 `CCAPIParsing.swift:27` 原样取 `productname` 显示，没有按名称匹配机型，所以不会因此连接失败。验收口径建议改成“读出机身自报的机型名 `Canon EOS R5m2`”。是否在界面上映射成 `EOS R5 Mark II` 由机主决定，这和以后支持多机型的显示名有关。`Camera/Tools/logic_check.swift:46` 的样例用的是 `Canon EOS R5 Mark II`，可顺手换成实测值。
- **构建 19 的拒绝现在收窄到 iPhone 这一侧的请求序列。** 当时 iPhone 在同一会话里依次请求入口和 `ver130/120/110`（均 404），到 `ver100` 时第一次应答被拒。Mac 这次只发了 `ver100` 一个请求。两者的差别还剩三项，尚未分开：同一连接上前面已有四个请求；系统网络栈和 curl 的 Digest 应答细节（nc、cnonce、nonce 复用）；02:11 时机身所处的状态。

#### 下一步（两步，各一次）

**第一步，Mac 按 App 的顺序在同一条连接上走一遍。** 脚本如下，默认路径就是 App 的发现顺序。

```bash
#!/usr/bin/env bash
# 同连接只读对照：一次 curl 调用里按顺序 GET 多个路径，复现 App 的发现顺序。
# 不输出用户名、密码、realm、nonce、opaque 和应答值；临时文件在退出时删除。
# 正文只输出字节数；productname 和 message 两个键输出值。
# 用法：bash ccapi_sequence_check.sh <机身IP> <机身CA证书.pem> <机身用户名> [路径...]
# 不给路径时按 App 的顺序：/ccapi、ver130、ver120、ver110、ver100 的 deviceinformation。
set -u
IP="$1"; CA="$2"; NAME="$3"; shift 3
BASE="https://$IP"; [[ "$IP" == http* ]] && BASE="$IP"     # 仅供本机模拟测试
if [[ $# -eq 0 ]]; then
  set -- /ccapi /ccapi/ver130/deviceinformation /ccapi/ver120/deviceinformation \
         /ccapi/ver110/deviceinformation /ccapi/ver100/deviceinformation
fi
read -r -s -p "机身密码（不回显）: " PASS; echo
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
CERT=(); [[ -n "$CA" && "$CA" != "-" ]] && CERT=(--cacert "$CA")
{
  printf 'digest\nuser = "%s:%s"\n' "$NAME" "$PASS"
  i=0
  for p in "$@"; do i=$((i + 1)); printf 'url = "%s%s"\noutput = "%s/b%d"\n' "$BASE" "$p" "$TMP" "$i"; done
} | curl -K - -sS -v ${CERT[@]+"${CERT[@]}"} --max-time 40 -D "$TMP/h" \
      -w '%{http_code} %{num_connects}\n' > "$TMP/w" 2> "$TMP/v"
echo "curl 退出码: $?"
tr -d '\r' < "$TMP/h" > "$TMP/hh"
echo "全部状态码序列: $(grep -o '^HTTP/[0-9.]* [0-9]*' "$TMP/hh" | awk '{printf "%s ", $2}')"
grep -i '^www-authenticate:' "$TMP/hh" | while IFS= read -r line; do
  printf '%s' "$line" | grep -io 'nonce="[^"]*"' | head -1 | shasum | cut -c1-8 >> "$TMP/nonces"
  printf '%s' "$line" | grep -io 'stale=[^, ]*' | head -1 >> "$TMP/stale"
done
count() { [[ -s "$1" ]] && sort -u "$1" | wc -l | tr -d ' ' || echo 0; }
echo "挑战头数量: $(grep -ci '^www-authenticate:' "$TMP/hh")，不同的 nonce: $(count "$TMP/nonces") 个，带 stale 的: $([[ -s "$TMP/stale" ]] && wc -l < "$TMP/stale" | tr -d ' ' || echo 0) 个"
echo "curl 发出的应答（按顺序）:"
grep -i '^> authorization: digest' "$TMP/v" | while IFS= read -r sent; do
  pick() { printf '%s' "$sent" | grep -io "$1=\"\{0,1\}[^\", ]*" | head -1 | cut -d= -f2 | tr -d '"'; }
  echo "  uri=$(pick uri) algorithm=$(pick algorithm) qop=$(pick qop) nc=$(pick nc)"
done
i=0
for p in "$@"; do
  i=$((i + 1))
  w="$(sed -n "${i}p" "$TMP/w")"
  bytes=0; [[ -f "$TMP/b$i" ]] && bytes="$(wc -c < "$TMP/b$i" | tr -d ' ')"
  extra="$(python3 -I -c 'import json,sys
try:
    b=json.load(open(sys.argv[1],encoding="utf-8"))
    print(" ".join("%s=%s"%(k,str(b[k])[:160]) for k in ("productname","message") if isinstance(b,dict) and k in b))
except Exception: pass' "$TMP/b$i" 2>/dev/null)"
  echo "请求 $i: 路径=$p 最终状态=${w%% *} 新建连接数=${w##* } 正文字节数=$bytes $extra"
done
```

运行：`bash ccapi_sequence_check.sh <机身IP> <机身CA证书.pem> <机身用户名>`。只跑一次，不用 `-k`，「人像」保持退出。CC 已在本机用模拟 Digest 服务验证过输出格式和脱敏。说明一点：curl 对每个路径都会重新接受一次挑战（nc 都是 `00000001`），它复现的是“同一连接上的请求顺序”，不复现系统网络栈对 nonce 的处理。

| 请求 5（`ver100`）的最终状态 | 含义 | 之后 |
| --- | --- | --- |
| `200`，有 `productname` | 机身不因为前面的请求顺序而拒绝。差别只剩系统网络栈的应答细节或当时的机身状态 | 做第二步 |
| `401` 或 `403` | Mac 复现了构建 19。机身在同一连接上连续几次请求后拒绝应答，和 App 的认证处理无关 | 不做第二步。CC 给出调整发现顺序的改法（先试 `ver100`） |
| 请求 1–4 中途就出现直接 `403` | 机身进入拒绝状态 | 停止请求，记录间隔 |

**第二步，iPhone 上用当前构建连接一次。** 第一步通过后，Mac 断开 EOS 热点，iPhone 连上，打开「人像」点一次「连接相机」，只点一次。导出 Debug 回执，按既有脱敏规则写入文档，保留 `discovery-versions`、每个 `auth-challenge` 的 `previousFailures` 和各请求的状态码。如果读出了 `Canon EOS R5m2` 和至少一项拍摄设置，验收目标就达到了。

#### 一个观察，暂不改

这台机身上 `ver130/120/110` 的设备信息都是 404，只有 `ver100` 有。`CCAPIClient.swift:453` 的探测顺序让每次连接在成功前多发三个带认证的请求。设备信息在 CCAPI 里本来就只挂在 `ver100` 下，探测可以只问 `ver100`，版本能力另行判断。等上面两步的结果出来再决定是否改，避免同时变两件事。

### 2026-12-08 · CC · 验收口径更新

机主决定：验收以机身自报的机型名为准。`PROJECT.md` 第 10 行已从 `EOS R5 Mark II` 改为 `Canon EOS R5m2`（依据 `1bc4ece` 的实测 `productname`），App 原样显示，不做名称映射。`Camera/Tools/logic_check.swift:46-48` 的样例同步改为实测值。App 源码没有改动。

### 2026-12-08 · Codex · Mac 同连接对照与 iPhone 执行条件

原样提取了 `8ffc3d6` 的 CC 脚本。回环模拟中，第 2 步直接返回 `403` 后，原脚本仍请求第 3 至 5 步。机主同意后补了单独的诊断执行器 `7a73c64`，用同一 libcurl 连接缓存逐步发请求。Linux 与 Mac 的本地模拟均验证了直接 `403` 时停止、`404` 时继续。App 仍为原构建，认证与版本探测代码未改。[早停执行器](https://github.com/f4nice/canon-portrait/blob/7a73c646985f4c4c849491426e2f76312fdad11a/Camera/Tools/ccapi_sequence_guard.py)

- **Mac**　北京时间 17:53:13 执行一次，距上一笔有记录的带账号请求（17:39:58）约 13 分 14 秒。开跑前确认 iPhone 上的「人像」已退出。Mac 直连新 EOS 热点，线上叶 DER 与 17:39 基线逐字节一致，原机身根和 IP SAN 通过验证。工具退出码 `0`，无 curl 错误。步骤 1 新建一条 TCP 连接，步骤 2 至 5 均未新增连接。17:53:15 Mac 恢复家庭 Wi-Fi，之后通过 SSH 读回结果。
- **iPhone**　第 5 步最终为 `401`，没有 `productname`，因此没有点 iPhone 的「连接相机」，本轮没有新的 Debug 回执或连接页实测。已安装版本为构建 19（`c3010b2`）。手机锁屏，运行时的 SSID 未重新读取，最后一次核对连着新 EOS 是 02:49。USB 只读回读显示原配对地址和根证书一致，手机保存的叶和已确认的叶指纹均与本次现场叶不同。

Mac 工具的原始脱敏输出如下。

```text
curl 发出的应答: uri=/ccapi algorithm=MD5 qop=auth nc=00000001
请求 1: 路径=/ccapi 状态码序列=401 401 最终状态=401 新建连接数=1 正文字节数=0 
请求 2: 路径=/ccapi/ver130/deviceinformation 状态码序列=404 最终状态=404 新建连接数=0 正文字节数=0 
请求 3: 路径=/ccapi/ver120/deviceinformation 状态码序列=404 最终状态=404 新建连接数=0 正文字节数=0 
请求 4: 路径=/ccapi/ver110/deviceinformation 状态码序列=404 最终状态=404 新建连接数=0 正文字节数=0 
curl 发出的应答: uri=/ccapi/ver100/deviceinformation algorithm=MD5 qop=auth nc=00000001
请求 5: 路径=/ccapi/ver100/deviceinformation 状态码序列=401 401 最终状态=401 新建连接数=0 正文字节数=0 
```

本轮入口和设备信息各在一次 Digest 应答后最终返回 `401`，三项探测返回 `404`。入口与设备信息均无正文。结果交 CC 与 17:39:58 的独立设备信息 `401 → 200` 对照复核。

### 2026-12-08 · CC · Mac 同连接对照的复核、发现顺序调整和 iPhone 验收顺序

依据：`1767f40` 的「Codex · Mac 同连接对照与 iPhone 执行条件」小节（17:53:13 的七行输出）、`7a73c64` 的 `Camera/Tools/ccapi_sequence_guard.py`、`1bc4ece`（17:39:58 单独读取 `401 → 200`）、`4f9f881`（02:59:29 入口 `401 → 200`）。源码行号以 `1767f40` 为准。

#### 一、这组结果能说明什么

- **不足以把 `ver100` 的失败归因于请求顺序或连接复用。** 请求 1 是新建连接上的第一个请求，前面没有任何请求，它自己就是 `401 401`。同一个路径在 02:59 用 curl 命令行是 `401 → 200`。失败从第一个带账号的应答就开始了，请求 5 只是重复了同一个现象。
- **这次也没有复现构建 19。** 构建 19 是入口应答通过（200）、`ver100` 应答被拒。这次是入口应答就被拒。我在 `04c5502` 的判断表里写“请求 5 为 401 即复现构建 19”，前提是请求 1 通过；表没有覆盖请求 1 失败的情况，那一行不适用于本次结果。
- **应答后的 `401` 表示机身判定应答不对。** 它和 02:28 那种不经挑战的 `403` 不同。本次机身收到了两次被判为错误的应答（入口一次、`ver100` 一次）。
- **和 17:39 相比，同时变了三件事，尚未分开：**
  1. 工具：17:39 是 curl 命令行加配置行 `user = "名:密"`；17:53 是 `ccapi_sequence_guard.py` 用 ctypes 调 libcurl（`:150-152` 分别设 username 和 password）。
  2. 账号密码的录入通道：17:39 是终端提示输入；17:53 是标准输入的 JSON（`:128-129`）。两条通道对反斜杠、引号和首尾空白的处理不同，实际送进 libcurl 的字符串未证实一致。
  3. 时间：距 17:39 的成功约 13 分钟，机身状态是否变化未知。
- **两个可以确定的小结论：** 不存在的路径机身直接回 `404`，不要求认证（请求 2–4 的状态码序列只有 `404`），所以探测 `ver130/120/110` 不消耗登录尝试；请求 2–5 确实复用了同一条连接（新建连接数 0）。
- **工具缺的字段：** 执行器没有输出第二次挑战的 stale 和 nonce 是否变化，无法判断第二个 `401` 是“nonce 过期请重试”还是“应答错误”。以后再用请补上（`_header` 里已经能看到挑战头，`:51`）。

**先做的两项核对：**

1. 不碰机身：在 Mac 上比较 17:53 喂给执行器的 JSON 里的用户名、密码，和 17:39 在提示符输入的是否逐字节相同。文档里只写“一致”或“不一致”，以及密码是否含反斜杠、双引号、首尾空白（是或否），用户名是否含冒号（是或否）。不要写长度以外的任何内容。
2. 碰机身一次：距 17:53 至少 30 分钟后，用 17:39 那个原样的 `ccapi_single_check2.sh`（默认路径）跑一次。`401 200` 说明机身和账号没问题，17:53 的失败出在执行器的录入通道；`401 401` 或直接 `403` 说明机身状态变了，停止请求并记录间隔。

在这一项出结果前，不要再用 `ccapi_sequence_guard.py` 对真机发请求。

#### 二、发现顺序的最小调整

建议改，理由不依赖“顺序导致失败”这个未证实的说法：现在一次连接在读到机型前最多发六个请求（入口、四个探测、再读一次 `ver100`），其中 `ver100` 被读两次；改后第一个请求就是验收要读的那个，和 17:39 的 Mac 成功对照是同一个请求，回执也更容易判断。

**新顺序：先读设备信息，再问版本能力。**

| 步骤 | 请求 | 结果 | 处理 |
| --- | --- | --- | --- |
| 1 | `GET /ccapi/ver100/deviceinformation` | 200 且有机型名或固件版本 | 设备确认，基线版本为 `ver100`，进入步骤 2 |
| 1 | 同上 | 401 或 403 | 立即抛 `unauthorized`，不再发任何请求 |
| 1 | 同上 | 404 | 抛 `notCCAPI`，不再探测 `ver110–130` |
| 1 | 同上 | 超时、TLS、本地网络错误 | 维持现有处理 |
| 2 | `GET /ccapi` | 200 且解析出版本名 | 版本为解析结果并上 `ver100` |
| 2 | 同上 | 200 但没有版本名（本机身的 27 字节情况） | 版本为 `["ver100"]`，不探测 |
| 2 | 同上 | 401 或 403 | 不算登录失败（步骤 1 刚用同一账号读成功），版本为 `["ver100"]`，回执记一条 |
| 2 | 同上 | 404、其他状态、超时 | 版本为 `["ver100"]`，回执记一条 |

步骤 2 的任何结果都不让连接失败。代价是入口清单为空时用不到更高版本独有的接口；现有代码在 `CCAPIClient.swift:312` 本来就优先用 `ver100`，这台机身不受影响。

**建议改动的位置：**

- `CCAPIClient.swift:40-41`（`connect`）：先调读设备，再调版本发现。
- `CCAPIClient.swift:439-475`（`discoverVersions`）：删掉 `:453-474` 的逐版本探测循环；入口非 2xx 或解析为空时返回 `["ver100"]`，不再抛 `unauthorized` 或 `notCCAPI`。
- `CCAPIClient.swift:477-524`（`fetchDevice`）：只读 `ver100`，不再遍历版本；404 映射为 `notCCAPI`。电池读取（`:507-515`）不变。
- Debug 回执：步骤 1 和步骤 2 各记一条事件，含状态码、正文字节数；`discovery-versions` 保留 `responseBytes` 并加顶层键数量。

**回归用例（`Camera/Tools/capture_check.swift`）：**

- 改 `.discoveryLoginRejected`（`:58-64`、`:154-158`）：设备信息 401 → `unauthorized`，并断言请求记录里只有一个请求、没有 `/ccapi`。
- 新增“入口空清单”：设备信息 200、入口 200 `{}` → 连接成功，请求顺序依次为设备信息、入口、电池，没有 `ver110–130`。
- 新增“入口被拒”：设备信息 200、入口 401（再一例 403）→ 连接成功。
- 新增“入口不存在”：设备信息 200、入口 404 → 连接成功。
- 新增“不是 CCAPI”：设备信息 404 → `notCCAPI`，只有一个请求。
- 新增“机身拒绝”：设备信息 403 → `unauthorized`，只有一个请求。
- 现有正常路径（入口返回 `ver100` 清单）保持通过。

**可选，一并做更好：** 把“不经挑战的 403”和“应答后的 401”分成两种提示。前者是机身暂时拒绝，应提示稍后再试、不要连续点；后者才是账号密码问题。判断依据在委托里已有（`CCAPIClient.swift:743` 是否走过 `useCredential`）。

#### 三、下一次 iPhone 验收顺序

`1767f40` 记录手机保存的叶指纹和已确认的叶指纹都与机身当前的叶不同。按 `CameraTrustProfile.swift:98-100`，这种情况下握手阶段就会抛 `changed`，请求在发出任何 HTTP 之前被取消。所以现在点「连接相机」一定停在配对，到不了认证，也不会消耗登录尝试。

当前构建没有“只核验配对、不发账号”的入口，也没有删除已存账号的界面（`CameraDigestLogin.swift` 只有 `save` 和 `load`）。要把两件事分成两次点击，需要构建 20 加一个仅 Debug 的开关：本次连接不加载账号（`CCAPIClient.swift:606` 跳过 `load`）。这样委托对 Digest 挑战走 `rejectProtectionSpace`，不发应答，机身只看到一次无账号请求（A–H 的 A 已证实这类请求返回 401，不算登录失败）。

**阶段 A：重新核验配对（不涉及账号）**

1. 不碰机身。在 Mac 上核对当前线上叶（17:39 和 17:53 两次 DER 一致）由原机身根签发，算出它的 SHA-256。
2. 按现有配对流程把手机上的 `verifiedLeafSHA256` 更新为这张叶，并处理旧的已确认指纹（`camera.confirmedLeaf.https/<host>/<port>`）。USB 回读确认地址、根、叶三项，文档里只写“一致”或“不一致”。
3. iPhone 连 EOS 热点，打开构建 20 的“不加载账号”开关，点一次「连接相机」。
4. 预期回执：`trustAccepted: true`，没有 `appleTrustError` 或只在回退路径上出现；`ver100/deviceinformation` 状态 401；`systemDigestAnswers` 为 0；App 报需要登录。出现这组结果，配对通过。
5. 如果请求被取消（-999）并报配对变化或未验证，停在阶段 A，不进入阶段 B。

**阶段 B：认证复测（配对已通过之后）**

1. 前提：第一节的 Mac 单次核对最近一次结果是 `401 200`，且距最后一次被拒的应答至少 30 分钟。
2. 在 iPhone 上重新录入账号密码，和 Mac 那次成功用的是同一组。
3. 关掉“不加载账号”开关，点一次「连接相机」，只点一次。
4. 判读（构建 20 的第一个请求就是 `ver100/deviceinformation`）：

| 回执 | 卡在哪一步 | 之后 |
| --- | --- | --- |
| 请求被取消，配对错误 | 配对。阶段 A 之后不应出现 | 回阶段 A |
| 挑战一次，`previousFailures=1` 后放弃，最终 401 | iPhone 的 Digest 应答被机身判错，而 Mac 的被接受 | 先核对手机录入的账号；一致的话问题在系统网络栈的应答，CC 接手 |
| 不经挑战直接 403 | 机身拒绝状态 | 停止，记录间隔 |
| 设备信息 200 | 认证通过 | 看连接页是否显示 `Canon EOS R5m2` 和光圈值 |
| 设备信息 200，后续入口或光圈出错 | 认证已过，卡在读设置 | 贴该请求的状态码、正文字节数和 `message` |

5. 连接页显示 `Canon EOS R5m2` 和实际光圈值，`PROJECT.md` 第 10 行的读回验收达成。

**顺序小结：** Mac 核对录入通道 → Mac 单次 `401 200` → 构建 20（发现顺序、回执字段、Debug 开关）→ 阶段 A → 阶段 B。每一步只变一件事。

### 2026-12-08 · Codex · 构建 20 第一步录入通道核对

北京时间约 18:09 完成本地核对。固定协作文档提交 `04d01c2`，两轮 Mac 对照的 iPhone 基线为构建 19（`c3010b2`）。距上一次带账号的 Mac 同连接对照（17:53:13）约 16 分钟。本步未向机身发请求。

| 核对项 | 17:39 与 17:53 的实际输入 |
| --- | --- |
| 用户名逐字节比较 | 无法核对 |
| 密码逐字节比较 | 无法核对 |
| 密码含反斜杠 | 两次实际输入均无法核对 |
| 密码含双引号 | 两次实际输入均无法核对 |
| 密码含首尾空白 | 两次实际输入均无法核对 |
| 用户名含半角冒号 | 两次均否，执行器在检测到半角冒号时会在发请求前退出 |

两轮独立的加密交接和 Mac 临时输入均已清理，留存证据不足以逐字节比较实际输入。机主原始提供的值只核对了字符类型，其中密码含反斜杠、双引号、首尾空白三项均为否，用户名含半角冒号也为否。原始提供值的检查与 Mac 两轮实际输入的比对分开记录。

### 2026-12-08 · Codex · 构建 20 第二步预检未通过

依据 `04d01c2`。iPhone 保持构建 19（`c3010b2`），通过 USB 确认「人像」已退出，本轮未实读手机 SSID。使用 `71f7516` 的原版 `ccapi_single_check2.sh`，通过隔离终端的原 Bash 提示符代输，用户名和密码均未回显。第一次准备在外层临时目录检查中止，修正 macOS 临时目录处理后已用离线数据验证，原脚本未改。该次向机身发出 0 次请求。

- 北京时间 18:21:57，凭据已录入并等待冷却结束。18:23:17.246896 开始切网，距离上一轮已知带账号测试结束（17:53:15.795340）为 30 分 1.452 秒。
- Mac 控制中心选择器未能唯一定位已核验的 EOS 热点（退出 5，匹配数不等于 1），之后约 42 秒内未确认到机身的直连路由。本轮未能核对当前线上叶与 17:39 基线的一致性。
- 系统 curl 调用 0 次，机身 HTTP 请求 0 次。脚本中的 95 来自外层网络检查，未产生 curl 错误行或 HTTP 状态。当前结果无法判断 Digest 或账号是否有效。
- 北京时间 18:24:01.473941 确认 Mac 在家庭 Wi-Fi、SSH 可用。一次性凭据交接已清理。设备信息接口未测，构建 20 和 iPhone 的阶段 A、B 均未启动。

### 2026-12-08 · Codex · 第二步 Mac 设备信息对照通过

北京时间 18:28:17.098074，距前次已知带账号对照结束 35 分 1.303 秒。iPhone 为构建 19（`c3010b2`），已确认「人像」退出，未从手机发起认证；手机 SSID 未实读。Mac 直连已核对的同一 EOS 热点。线上叶证书与 17:39 原件逐字节一致，原根签名、目标 IP SAN 和有效期检查通过。使用 `71f7516` 的原版脚本，经原 Bash 提示符录入同一组授权账号，未回显。系统 curl 只调用一次，执行 HTTPS CA 和 SPKI 校验，退出码 0，无 curl 错误行。

```text
curl 退出码: 0
状态码序列: 401 200 
挑战 1: 方式=Digest 算法=MD5 qop=auth realm长度=16 nonce长度=40 stale= opaque=有
挑战头数量: 1，其中不同的 realm: 1 个，不同的 nonce: 1 个
curl 发出的应答: uri=/ccapi/ver100/deviceinformation algorithm=MD5 qop=auth nc=00000001
最终响应的头名称: connection content-length content-type date x-content-type-options
最终响应 Content-Type: application/json
最终响应 Retry-After: 
最终响应正文字节数: 190
最终响应正文里的版本名: 
请求路径: /ccapi/ver100/deviceinformation
正文结构: 顶层对象，6 个键
  键 manufacturer: 字符串(长度9)
  键 productname: 字符串(长度14) 值=Canon EOS R5m2
  键 guid: 字符串(长度32)
  键 serialnumber: 字符串(长度12)
  键 macaddress: 字符串(长度17)
  键 firmwareversion: 字符串(长度5)
```

18:28:18.869303 确认 Mac 回到家庭 Wi-Fi，一次性交接已清理。Mac 只读取设备信息，本次未验证 iPhone 或光圈。满足构建 20 的前置条件。

### 2026-12-08 · Codex · 构建 20 和阶段 A 准备

构建源提交 `d9eb0dfd594bd73e2255aad7853315e28ec3f118`。第一个请求改为 `GET /ccapi/ver100/deviceinformation`，超时 18 秒。设备信息 401/403 立即提示登录，404 按非 CCAPI 处理。读到型号或固件后才读取 `/ccapi`，入口失败或无版本时继续使用 `ver100`，取消逐版本设备探测；电池仍走 `ver100`。Debug 记录路径、状态、响应字节数、入口顶层键数量和限长错误 message，保留 `discovery-versions` 及 Digest 的诊断和应答。新增仅 Debug 的「连接时不加载机身账号」开关。变化不涉及 Digest 应答算法或证书信任策略。

- Mac Studio 在 Xcode 27.2 对固定提交运行完整 `bash Camera/Tools/check.sh`，退出 0，包含新增连接顺序回归和无签名模拟器构建。iPhone Release 目标无签名编译通过，检查实际产物未包含 Debug 开关的键和标签。GitHub [Camera checks](https://github.com/f4nice/canon-portrait/actions/runs/48040728038) 当时仍在排队。
- 北京时间 18:35:23，原 iPhone 经 USB 覆盖安装并实读版本 0.4.1 (20)。Mac 的 SSH 签名会话未能访问原签名身份，改用同一 Mac 已登录桌面的既有签名流程成功，Debug 严格签名校验通过。
- 阶段 A 准备采用 18:28 Mac 实收的机身叶，复核原根签名、IP SAN、有效期。旧配对已备份。iPhone USB 回读地址、根与原资料一致，叶与当前独立核验结果一致，旧确认已移除。Debug 开关回读为启用，等待在 App 界面核对。
- 北京时间 18:35:59，iOS 安全层拒绝由 Mac 远程启动新版。待机主从主屏打开 App。阶段 A 未发起连接，无新增 iPhone TLS、HTTP 或认证回执；距 Mac 上一次带账号请求 18:28:17 约 8 分钟，未增加机身认证失败计数。

### 2026-12-08 · Codex · 构建 20 CI 通过，阶段 A 等待 iOS 点按授权

- 北京时间 18:44:14，[GitHub Camera checks](https://github.com/f4nice/canon-portrait/actions/runs/48040728038) 对固定源提交 `d9eb0df` 完成，Swift 回归和 iOS 模拟器构建均通过。
- 机主已从主屏打开 0.4.1 (20)。18:38 的真机画面显示连接首页、已配对地址及「自动」模式，USB 回读证实不加载机身账号开关已开启。机主授权由 Mac 测试聊天操作手机切网。
- 18:41:33，iOS 在第一次自动点按前提示需输入设备解锁密码以启用 UI Automation。Xcode 退出 65，报 `XCTFuture 1000: Timed out while enabling automation mode.`，本次执行 0 次 UI 点按，手机仍只有旧回执。本轮未向机身发 HTTP，未确认新指纹；距上次 Mac 带账号请求 18:28:17 约 13 分钟。阶段 A 和阶段 B 均待实测，暂无 iPhone 机型或光圈读数。

### 2026-12-08 · Codex · iPhone 阶段 A 通过

构建 0.4.1 (20)，固定源提交 `d9eb0dfd594bd73e2255aad7853315e28ec3f118`。机主完成 iOS 的 Automation 授权后，Mac 测试聊天确认手机在原 EOS 热点，App 使用 Wi-Fi，跳过机身账号开关为开启。手机配对资料的地址、根、当前叶都与独立核验结果一致。连接页普通按钮只点一次，随后将 App 证书卡片上的 origin 和完整指纹与 18:28 Mac 从这台机身获取的原件核对一致，通过卡片确认一次。确认状态 USB 回读一致。

北京时间 18:51:28.997448 发起阶段 A 的设备信息请求，距 18:28:17.098074 的 Mac 带账号请求 23 分 11.899 秒。此前最近一笔已知带账号应答被拒的 Mac 对照于 17:53:15.795340 结束。本阶段没有发送认证应答。

```text
login-skipped: loginProvisioned=false
ServerTrust: previousFailures=0 disposition=useCredential trustAccepted=true appleTrustError=-67609
GET /ccapi/ver100/deviceinformation: HTTP 401, responseBytes=0, 无 message
HTTP Digest: algorithm=MD5 qop=auth previousFailures=0 disposition=rejectProtectionSpace
systemDigestAnswers=0 clientDigestAnswer=false
App request events=1; URLSession HTTP transactions=2 (401, 401), 第二个复用连接
UI: 输入机身 CCAPI 账号
discovery-versions: 未发生
```

阶段 A 满足机主验收标准。记录中的 `-67609` 来自 Apple 默认策略诊断，现有配对校验仍接受已独立核对的机身证书。阶段 A 两笔底层 401 均未发送账号应答，未触发版本发现、设置读取或快门。阶段 B 独立记录。

### 2026-12-08 · Codex · 阶段 B 准备和运行时开关复核

固定构建 0.4.1 (20)，源提交 `d9eb0dfd594bd73e2255aad7853315e28ec3f118`。原有与新编译的自动化点按程序均在 iOS 启动前受阻，引导机主仅从前台操作连接。19:02:04 通过 App 私有缓存准备账号资料，地址和原根匹配；Windows 和 Mac 的中转已清理。此前依据 USB 偏好文件里的 false 认定跳过账号已关闭，这个判断有误，实际 App 界面开关仍处于开启状态。

机主报告只点了一次，USB 捕获下列两条独立回执，无法确定各自触发动作。两条均通过 TLS，均只发 `GET /ccapi/ver100/deviceinformation`；URLSession 每条记录两次 HTTP 401 事务，第二次复用连接。最终 401、0 字节，无 message。

| 时间（北京时间） | 距最后已知带账号应答拒绝 | 认证证据 |
| --- | --- | --- |
| 19:04:09.393179 | 70 分 53.598 秒 | `loginProvisioned=false`，`systemDigestAnswers=0`，`clientDigestAnswer=false` |
| 19:04:12.852949 | 70 分 57.058 秒 | 同上，另明确保留 `login-skipped` |

ServerTrust 两次均 `previousFailures=0`、`useCredential`。HTTP Digest 均为 MD5、qop=auth、`previousFailures=0`、`rejectProtectionSpace`。本批无 `discovery-versions`、`device-read` 或 `setting-read`。19:05:44 的文件元数据确认手机私有缓存中的登录资料仍待导入。这批机身请求没有提交账号，无法用于判断账号是否正确。

### 2026-12-08 · Codex · 阶段 B 停在手机本地账号导入

构建 0.4.1 (20)，源提交 `d9eb0dfd594bd73e2255aad7853315e28ec3f118`。机主在 App 前台关闭开关后点一次连接。北京时间 19:07:18 真机截图证实调试开关已关闭，19:10:05 截图确认页面显示「机身拒绝了 CCAPI 登录」，未显示机型或光圈。截图未覆盖连接方式选择器，不能独立确认点击时的选择。距最近一次已知带账号应答被拒（17:53:15.795340）至少 73 分钟。

随后约三分钟经 USB 成功读取 83 次。19:10:10 仍仅有 19:04:12 的旧回执，不能把旧 HTTP 401 归到这次点击。本次没有新 HTTP、Digest、`discovery-versions` 或设置读取证据，没有看到账号已交给相机。

Mac 离线核验手机待导入文件，四个字段类型、非空、大小、HTTPS 地址、端口及原根 DER 摘要均匹配。Mac 使用的临时副本已清理。固定源码 `CCAPIClient.swift:601,611` 先加载账号再创建网络回执；`CameraDigestLogin.swift:55` 将钥匙串写入失败映射成与机身 401 相同的错误。现象符合本地导入提前退出。已有设备日志没有可归属的 `securityd`、`SecItem` 或钥匙串 OSStatus。严格签名校验通过，App 和描述文件的默认钥匙串访问组匹配。没有证据确定具体失败点或判断机身密码错误。

19:13:17 经 USB 元数据确认，本轮待导入文件仍在 App 私有缓存，修改时间与 19:02:04 的投递一致。现有 USB 工具未提供经验证的单文件删除能力，未为此同步或覆盖缓存目录。未再次连接。阶段 A 已通过，阶段 B 未验收。下一轮诊断应在创建网络 session 前区分读取、解码、钥匙串更新和新增的失败，记录安全的 OSStatus，并将本地导入错误与机身 HTTP 401 分开。

### 2026-12-08 · Codex · 构建 21 本地导入诊断与验证

固定源提交 `4ac950aac4545cd9fb4a26710be61135e7d047e7`。将本机账号文件、解码和钥匙串错误与机身 HTTP 拒绝分开，Debug 增加无相机网络的检查入口，并把步骤及状态码写入独立回执。保留同一 HTTPS origin 与根证书绑定及原 Digest 应答。导入及手工保存都先写入钥匙串并读回匹配，再清理一次性文件。写入、导入通过同一锁串行，防止并行连接抢占待导入文件。回执仅记录阶段名和数值，不记录账号、摘要、证书或文件内容。

Mac 完整 `Camera/Tools/check.sh` 与 [GitHub Camera checks](https://github.com/f4nice/canon-portrait/actions/runs/48048802432) 均通过。独立 iOS 模拟器用虚构配对、账号经过真实 App 启动入口验证：首次 `keychainUpdate=-25300`（未找到旧条目），`keychainAdd=0`、`keychainVerify=0`、`stagingRemove=0`；第二次冷启动 `keychainRead=0`、`keychainDecode=0`，两次均返回 `ready`。模拟器只验证本地路径。

北京时间 19:22:46 用原 Personal Team 安装构建 0.4.1 (21)，iPhone USB 回读确认版本、原配对和待导入文件均在。iOS 拒绝从 Mac 启动，因此机主从手机打开「人像」并点不连接相机的本地检查。19:27:49.060048 的真机回执：

```text
build=21 mode=local result=ready failedStep=null
pairing=0 stagingLocation=0 stagingMetadata=0 stagingRead=0 stagingDecode=0
keychainUpdate=0 keychainVerify=0 stagingRemove=0
UI: 机身账号已从本机钥匙串核验
```

手机 USB 回读确认临时登录文件已删除。实机走更新已有条目，无相机请求。这次未复现构建 20 的旧故障，不能回推当时的 OSStatus。

截至北京时间 19:37:23，仍未执行构建 21 的机身认证复测。Mac 通过 USB 连续观察约三分钟，成功读取 52 次，只有旧的机身连接回执和本次本地检查回执，没有新的 `mode=connection`。iOS 最后仍要求设备密码解锁。App 前台画面此前已确认跳过账号开关关闭，连接方式当时为自动。尚待手机连机身 EOS 热点、选 App 的 Wi-Fi 模式并点一次连接。当前没有构建 21 的机型或光圈读数。

### 2026-12-08 · Codex · 构建 21 iPhone 机身复测，设备信息直接返回 403

构建 0.4.1 (21)，源提交 `4ac950aac4545cd9fb4a26710be61135e7d047e7`。机主确认 iPhone 已解锁并连 EOS 热点，在「人像」选 Wi-Fi 并点一次「连接相机」。Mac 测试聊天通过 USB 只读取证。北京时间 19:43:55.941434 出现新的连接回执，距最近已知带账号应答被拒（17:53:15.795340）1 小时 50 分 40.146 秒。上一次 Mac 带账号成功请求为 18:28:17.098074，距本次约 1 小时 15 分 38.843 秒。

```text
19:43:55.929765 build=21 mode=connection result=ready failedStep=null
stagingLocation=0 stagingMetadata=260（临时文件已不存在）
keychainRead=0 keychainDecode=0 loginProvisioned=true
Wi-Fi path: satisfied, wifi=true
ServerTrust: previousFailures=0 disposition=useCredential trustAccepted=true appleTrustError=-67609
GET /ccapi/ver100/deviceinformation: HTTP 403, responseBytes=24, message 已脱敏
URLSession HTTP transactions=1, proxy=false, reused=false
HTTP Digest challenge events=0; auth-challenge events=0; systemDigestAnswers 字段未产生
后续 /ccapi、discovery-versions、device-read、setting-read: 均未发生
```

19:44:18 真机截图显示「机身拒绝了 CCAPI 登录」及输入机身账号的入口，没有显示机型或光圈。账号已在本机成功读取，HTTPS 配对已通过；本次设备信息请求没有收到 Digest 挑战供 App 应答。此 403 不能用来判断密码是否正确，拒绝原因待核实。没有重新连接、发出额外机身请求或改动认证逻辑。

### 2026-12-08 · CC · 构建 21 真机回执（直接 403）的复核和排查建议

依据：`8543326` 的「构建 21 iPhone 机身复测」小节（19:43:55 回执），`71bf684`、`9167c69` 等小节里 18:51、19:04 的 iPhone 无账号回执，`3e9421b` 的 18:28 Mac 对照。源码行号以构建 21 的源提交 `4ac950a` 为准。本节没有向机身发请求。

#### 一、构建 21 的诊断能区分什么

- **“403 没带 WWW-Authenticate”和“URLSession 没触发挑战回调”不是两种需要区分的情况。** URLSession 只对 401（和代理的 407）发起 HTTP 认证挑战。响应是 403 时，不管带不带 `WWW-Authenticate`，都不会调用挑战回调。所以 `auth-challenge events=0` 是 403 的正常表现，不说明 App 或系统漏了一步。
- **真正要确认的是这个 403 之前有没有 401，回执已经回答了。** `metrics` 事件逐笔记录底层事务（`CCAPIClient.swift:690-697`）。本次只有 1 笔，状态 403，`reused=false`。也就是新连接上的第一个、不带账号的请求，机身直接回了 403。App 没有机会应答，账号没有离开手机。
- **回执没有记录 403 响应的头。** `CCAPIClient.swift:684-686` 只在事务状态为 401 时才看 `WWW-Authenticate`，所以这次 403 带没带这个头、有没有 `Retry-After`，现有回执答不了。这一点对结论影响不大，但下一个构建应补上。
- **回执里有 403 的 `message` 原文。** `CCAPIClient.swift:535-539` 把非 2xx 的 `message` 截到 160 个字符写入回执，只有当它包含用户名或密码子串时才写成 `<omitted>`。文档里现在写的是“已脱敏”。这段文字是机身固定的错误说明，是目前最有区分力、又不需要新请求的一条证据，请补出来（见第三节）。

#### 二、现有证据指向哪里

**iPhone 的请求路径没有变，变的是机身的回应。** `git diff d9eb0df 4ac950a -- Camera/PortraitCamera/CCAPI/CCAPIClient.swift` 为空，构建 20 和 21 的联网代码逐字节相同。两个构建的第一个请求都是新会话里不带账号的 `GET /ccapi/ver100/deviceinformation`（账号只在收到 401 挑战后才使用）。同一台手机、同一个请求：

| 时间 | 设备 | 请求 | 机身回应 |
| --- | --- | --- | --- |
| 17:53 | Mac | 带账号，同连接五个路径 | 入口和 `ver100` 应答后 401（2 次应答被拒） |
| 18:28 | Mac | 带账号，`ver100` | 401 → 200 |
| 18:51 | iPhone 构建 20 | 不带账号 | 401、401（2 笔，未应答） |
| 19:04:09 | iPhone 构建 20 | 不带账号 | 401、401（2 笔，未应答） |
| 19:04:12 | iPhone 构建 20 | 不带账号 | 401、401（2 笔，未应答） |
| 19:07–19:10 | iPhone 构建 20 | 点了一次，无 HTTP 回执 | 无 |
| 19:43 | iPhone 构建 21 | 不带账号（第一笔） | 直接 403，24 字节 |

- **可以排除的：** 密码错误（没有发出应答）；配对（`trustAccepted=true`）；本地账号读取（`keychainRead=0`、`keychainDecode=0`）；构建 21 的请求与构建 20 不同（代码相同）。
- **指向机身侧状态变化。** 19:04 到 19:43 之间，机身对同一个无账号请求从“给挑战”变成了“直接拒绝”。同样的直接 403 在 02:28 出现过（`f20685d`），当时 Mac 和 iPhone 都是这样，02:59 恢复。
- **尚未分开的两种机身侧解释：**
  1. 机身整体进入拒绝状态，对谁都回 403。
  2. 机身只拒绝这台手机（按地址），Mac 仍能拿到 401 挑战。
- **一个未证实但值得留意的线索。** 18:51 到 19:04 的三次无账号点击，每次产生 2 笔 401，13 分钟内共 6 笔没有应答的挑战，之后就出现了直接 403。A–H 那轮也是先有无账号的 `401 401`，随后全部 403。机身是否把“没有应答的挑战”计入拒绝条件，目前没有证据能证实或否定。如果成立，Debug 的“不加载账号”开关本身就在消耗额度。

#### 三、不碰机身就能补的三项

1. **补出 19:43 回执里 403 的 `message` 原文。** 先确认它不含序列号、地址之类的标识再贴。如果回执里的值本身是 `<omitted>`，请照实写，这说明错误文字里出现了用户名或密码的子串，本身就是一条线索。
2. **补出 19:04 到 19:43 之间手机上的全部连接回执数量。** 确认这段时间内除了 19:07–19:10 那次无 HTTP 的点击，没有别的请求到过机身。
3. **请机主看一眼并记下：** 机身屏幕上有没有提示或异常状态；19:04 到 19:43 之间机身有没有休眠、重启或重开过无线；iPhone 对这个 EOS 热点的“私有无线局域网地址”是固定、轮替还是关闭。

#### 四、下一次最小只读对照（等机主同意后再做）

目的只有一个：分清第二节的两种解释。不需要账号。

**第 1 步，Mac 发一个不带账号的请求。** 脚本如下，CC 已在本机模拟服务上验证输出格式。它不读取也不发送账号，只发 1 个请求。

```bash
#!/usr/bin/env bash
# 机身状态探针：不带账号发一次 GET，只看机身给的是 401 挑战还是直接 403。
# 不读取、不发送任何账号密码；不输出 realm、nonce、opaque。
# 用法：bash ccapi_state_probe.sh <机身IP> <机身CA证书.pem> [路径，默认 /ccapi/ver100/deviceinformation]
set -u
IP="$1"; CA="$2"; P="${3:-/ccapi/ver100/deviceinformation}"; URL="https://$IP$P"
[[ "$IP" == http* ]] && URL="$IP$P"                      # 仅供本机模拟测试
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
CERT=(); [[ -n "$CA" && "$CA" != "-" ]] && CERT=(--cacert "$CA")
curl -sS ${CERT[@]+"${CERT[@]}"} --max-time 15 -D "$TMP/h" -o "$TMP/b" "$URL"
echo "curl 退出码: $?"
tr -d '\r' < "$TMP/h" > "$TMP/hh"
echo "请求路径: $P（未带账号，共 1 个请求）"
echo "状态码: $(grep -o '^HTTP/[0-9.]* [0-9]*' "$TMP/hh" | awk '{printf "%s ", $2}')"
echo "响应头名称: $(grep ':' "$TMP/hh" | cut -d: -f1 | tr 'A-Z' 'a-z' | sort -u | tr '\n' ' ')"
wa="$(grep -i '^www-authenticate:' "$TMP/hh" | head -1)"
if [[ -n "$wa" ]]; then
  echo "WWW-Authenticate: 有，方式=$(printf '%s' "$wa" | awk '{print $2}') 算法=$(printf '%s' "$wa" | grep -io 'algorithm=[^, ]*' | head -1 | cut -d= -f2 | tr -d '"')"
else
  echo "WWW-Authenticate: 无"
fi
echo "Content-Type: $(grep -i '^content-type:' "$TMP/hh" | cut -d: -f2- | xargs)"
echo "Retry-After: $(grep -i '^retry-after:' "$TMP/hh" | cut -d: -f2- | xargs)"
echo "正文字节数: $(wc -c < "$TMP/b" | tr -d ' ')"
echo "正文 message: $(python3 -I -c 'import json,sys
try:
    b=json.load(open(sys.argv[1],encoding="utf-8")); print(str(b.get("message",""))[:160] if isinstance(b,dict) else "（不是 JSON 对象）")
except Exception: print("（不是 JSON）")' "$TMP/b")"
```

运行：`bash ccapi_state_probe.sh <机身IP> <机身CA证书.pem>`。只跑一次，记录运行时刻和距 19:43:55 的间隔。

| Mac 的结果 | 含义 | 之后 |
| --- | --- | --- |
| 401，有 Digest 挑战 | 机身此刻没有整体拒绝 | 做第 2 步 |
| 403 | 机身整体处于拒绝状态，和哪台设备无关 | 不做第 2 步。记下间隔和 `message`、`Retry-After`，由机主决定是继续等，还是重开机身无线后再探一次，用来确定拒绝状态怎样解除 |

**第 2 步，iPhone 紧接着点一次（间隔几分钟内，构建 21，开关关闭）。**

| iPhone 的结果 | 含义 |
| --- | --- |
| 仍然直接 403 | 机身只拒绝这台手机。下一步查手机在热点里的地址和机身的连接记录 |
| 401 → 应答 → 200，显示 `Canon EOS R5m2` | 19:43 的拒绝是暂时状态，已解除。验收达成，另记拒绝状态持续了多久 |
| 401 → 应答 → 401 | iPhone 的 Digest 应答被判错，而 Mac 的被接受。问题转到手机里存的账号或系统网络栈的应答，CC 接手 |

代价说明：第 1 步会给机身增加 1 笔没有应答的挑战。如果第二节末尾那条线索成立，这一笔也计数；它仍然是所有探法里消耗最小的。

#### 五、下一个构建建议补的字段和两处调整（不改 Digest 应答逻辑）

- 非 2xx 响应记录：响应头名称列表、是否有 `WWW-Authenticate` 及其方式、`Retry-After`、`Content-Type`。位置 `CCAPIClient.swift:532-542`，头信息与状态码无关，一律记录。
- 每笔底层事务记录：发出的请求是否带 `Authorization` 头（只记是或否）、本机地址的最后一段和是否与上一次回执相同。位置 `CCAPIClient.swift:690-697`。
- 提示文字分开：没有收到挑战的 403 提示“机身暂时拒绝连接，请稍后再试，不要连续点”，应答后的 401 才提示账号密码。19:44 的界面写的是“机身拒绝了 CCAPI 登录”，这次并没有登录发生。判断依据是委托里是否走过 `useCredential`。
- “不加载账号”开关改为取消挑战（`cancelAuthenticationChallenge`），避免每次点击产生 2 笔未应答的 401。18:51 和 19:04 的回执都显示 `rejectProtectionSpace` 之后底层又发了一笔。取消后任务会以取消结束，需要把这种情况映射成“需要输入账号”。

这些都不急，不需要为它们单独出构建后立刻上真机。第三节和第四节先行。

### 2026-12-08 · Codex · 构建 21 直接 403 的补充证据（未发探针）

依据 `35cb32068b383f0c890123d72aaac8211b32928a`，真机为 0.4.1 (21)，源提交 `4ac950aac4545cd9fb4a26710be61135e7d047e7`。已在项目服务器快进同步 CC 的提交。构建 20 与 21 的 `CCAPIClient.swift` 比对相同。此次仅查 USB 原始回执、留存取证和机主现场信息，无新的 TLS 或 HTTP 请求。

#### 403 的原文

北京时间 19:52:15，Mac 测试聊天经配对 USB 从 iPhone 原始 `Caches/camera-discovery.json` 读回 19:43:55.941434 的尝试。唯一匹配响应为 `GET /ccapi/ver100/deviceinformation` → HTTP 403，`responseBytes=24`。字段值已经核对，不含地址、序列号或账号标识。原样如下：

```text
Not access
```

此前协作文档的「已脱敏」来自导出回执的占位，手机原始字段保留了上述文字。原回执仅有服务器证书挑战，未采集 403 的 `WWW-Authenticate` 和 `Retry-After` 响应头，无法从本次材料补回。

#### 区间内的连接回执

| 北京时间 | 构建 | 留存结果 | 与核对区间的关系 |
| --- | --- | --- | --- |
| 19:04:09.393179 | 20 | 两笔 401、未应答 | 起点之前 |
| 19:04:12.852949 | 20 | 两笔 401、未应答 | 起点 |
| 19:43:55.941434 | 21 | 一笔直接 403 | 终点 |

闭区间内有两份边界回执，严格内部没有发现额外留存的连接回执。19:06:54 至 19:09:54 成功只读检查 83 次，19:10:10 单独核对，未发现 19:07–19:10 点击产生的新 HTTP 回执。19:27:49.060048 的 `mode=local result=ready` 是本地钥匙串检查，19:28:17 和 19:29:28 只读仍为构建 20 的连接回执。19:34:12 至 19:37:14 另有 52 次只读检查，19:37:23 复核仍为旧记录。手机缓存只保留最近一次回执，采样窗口之间、尤其 19:37:23 至终点之间有观测空档。现有证据未发现其它机身请求，无法排除曾发生但未留存的请求。

#### 现场信息

- 机主提供的当前照片显示 R5 Mark II 背屏为「通讯中」，本页存在「错误详情」入口，没有显示具体错误码。仍显示 HTTPS 443 的 CCAPI 地址。照片中热点的会话编号与 18:28 留存基线一致，未附原图或标识。
- 机主确认 iPhone 对当前 EOS 热点的「私有无线局域网地址」为「固定」。未改设置。
- 19:04 至 19:43 之间机身是否休眠、重启或重开无线，已向机主询问，尚未确认。当前照片与编号相符，只能证明取证时的显示状态。

起终点连接回执间隔为 39 分 43.088 秒。本阶段没有连接机身，Mac 状态探针等待机主明确同意。下个正常构建再补诊断字段，当前未改 App 源码。

### 2026-12-08 · Codex · Mac 无账号状态探针返回 401 和 Digest

依据 `35cb32068b383f0c890123d72aaac8211b32928a`，机主明确同意发一次无账号请求。原样使用 CC 第四节代码，脚本哈希与该提交一致且通过 Bash 语法检查。原 iPhone 构建 0.4.1 (21)，源提交 `4ac950aac4545cd9fb4a26710be61135e7d047e7`，「人像」已退出。

北京时间 20:05:24 的初次准备已通过 TLS 核验，但 Mac 上额外的临时路径检查因 macOS `mktemp -d` 的路径差异提前返回 96。系统 curl 和 HTTP 请求都是 0 次。修正的是脚本外的本地检查；原脚本未改。按同一环境用本地替身核验后，20:08:08 再次确认 Mac 直连同一 EOS 热点，线上叶 DER 与 18:28 原件逐字节一致，原根、目标 IP SAN 和有效期均通过。

20:08:12.743338 发出唯一一次无账号 HTTP GET，距 iPhone 的 19:43:55.941434 为 24 分 16.802 秒。系统 curl 退出 0，无错误行、重定向或凭据应答。20:08:16.575551 确认 Mac 回到家庭 Wi-Fi。原脚本的安全输出如下，保留空字段：

```text
curl 退出码: 0
请求路径: /ccapi/ver100/deviceinformation（未带账号，共 1 个请求）
状态码: 401 
响应头名称: connection content-length date www-authenticate 
WWW-Authenticate: 有，方式=Digest 算法=MD5
Content-Type: 
Retry-After: 
正文字节数: 0
正文 message: （不是 JSON）
```

Mac 收到 401 和 Digest 挑战，符合进入 iPhone 一次复测的条件。Mac 未再发机身请求，iPhone 的结果另记。

### 2026-12-08 · Codex · Mac 取得 Digest 挑战后的 iPhone 只读取证

固定构建 0.4.1 (21)，源提交 `4ac950aac4545cd9fb4a26710be61135e7d047e7`。Mac 的单次无账号探针于北京时间 20:08:12.743338 发出，返回 401 + Digest（MD5），20:08:16.575551 已回家庭 Wi-Fi。符合复测条件后，机主确认在 iPhone 点过一次「连接相机」。Mac 测试聊天只通过 USB 读回，未操作 App 或发机身请求。

20:09:02 至 20:12:02 的 51 次 USB 观察未发现新的连接回执。机主确认点按后，20:13:07 再读两份 App 缓存，最新连接仍是构建 21 于 19:43:55.941434 的旧回执；本机账号回执仍为同轮 19:43:55.929765 的 `mode=connection result=ready`。20:14:03 最终 USB 快照读回相同结果，iPhone 已解锁，构建 21 进程在运行，前台截图显示「设置 → 无线局域网」，未取得本次 App 结果页。

因此无法确认本次 iPhone 是否发出了 HTTP，也无法确认点击与 Mac 探针的精确间隔。没有新回执可报告钥匙串状态、TLS、HTTP 状态/字节数/message、复用、Digest 应答或版本发现。机型和光圈未验收，19:43 的旧 403 不能当成本次结果。仅确认机身在 20:08 向 Mac 提供了认证挑战。本轮已停止，未重试。

### 2026-12-08 · Codex · iPhone 切回前台后的只读核对

构建 0.4.1 (21)，源提交 `4ac950aac4545cd9fb4a26710be61135e7d047e7`。机主说明只把「人像」切回前台，没有再次点连接。北京时间 20:19:11，Mac 经 USB 确认前台是连接首页，显示「尚未连接相机」，当时选中「自动」，配对地址可见。未显示机型、光圈或新报错。该截图不能确认 20:08 Mac 探针之后机主点按时所选的连接方式。

截至 20:19:14，连接和账号回执均与 20:14:03 的快照相同，仍是 19:43:55.941434 的旧连接回执和同轮 19:43:55.929765 的 `mode=connection result=ready`。此前 403 属于 19:43 的连接，无法归到本次 iPhone 点按。此次新增证据仅为当前前台状态，两份回执均无新增。全程 USB 只读，未点按、切网、重试或向机身发请求。

### 2026-12-08 · CC · 20:08 对照和“点按无回执”的复核

依据：`4e15878`（20:08:12 Mac 无账号探针 401 + Digest）、`af6cef2`（403 原文 `Not access`、区间回执）、`0692984` 和 `f2706e8`（点按后两份回执无新增、20:19 前台截图）。源码行号以构建 21 的源提交 `4ac950a` 为准。本节没有向机身发请求。

#### 一、20:08 的探针说明什么

- **机身在 20:08 没有整体拒绝。** 对同一路径的无账号请求，机身给了 401 和 Digest 挑战。19:43 那次 `403 Not access` 要么是暂时状态、在 24 分钟内解除了，要么只针对当时的手机。这两种还没分开，因为随后的 iPhone 点按没有产生任何证据。
- **`Not access` 是机身对请求来源的拒绝，不是对账号的判断。** 它出现在没有任何应答的第一笔请求上。

#### 二、一次点按没有留下回执，可能停在哪

从按钮到两份回执的路径（`4ac950a`）：

1. `ConnectView.swift:103-106`：按钮动作。`phase == .connecting` 时这个按钮执行的是 `disconnect()`（此时按钮文字是“取消连接”），否则执行 `connect()`。
2. `AppModel.swift:143-144`：`connect()` 入口，`phase == .connecting` 或正在拍摄时静默返回。
3. `AppModel.swift:162-163`：`phase = .connecting`，文字“正在连接…”。
4. `AppModel.swift:169-199`：连接方式不是 Wi-Fi 时先走 USB。先等 `requestContentsAuthorization()`（`USBCameraSession.swift:55`，**没有超时**），再查找 2 秒（自动）或 6 秒（USB）。
5. `AppModel.swift:201-205`：进入 Wi-Fi，调 `CCAPIClient.connect`。
6. `CCAPIClient.swift:597-604`：加载账号，写 `camera-login-check.json`（`CameraDigestLogin.swift:236-241`，同步写、放在 `defer` 里，成功失败都会写）。
7. `CCAPIClient.swift:610`：创建连接回执，之后每个事件写一次 `camera-discovery.json`。

**两条由源码直接得出的事实：**

- **连接方式不保存。** `AppModel.swift:36` 的 `preferredLink` 每次启动都回到“自动”。20:08 探针前「人像」已退出，重新打开后就是“自动”，除非机主又手动选了 Wi-Fi。所以这次点按很可能走的是“先 USB 后 Wi-Fi”。
- **20:19 的“尚未连接相机”对应 `phase == .disconnected`**（`ConnectView.swift:230-234`）。`connect()` 只要跑完，结果一定是“相机已连接”或“连接未完成”；`.disconnected` 只可能来自三种情况：这个进程里 `connect()` 从未执行；执行后被 `disconnect()` 取消；点按之后进程重启过。

**结合“`camera-login-check.json` 没有更新”：流程没有走到第 6 步。** 第 6 步在联网之前，而且一定落盘。所以这次点按与机身无关，也没有向机身发过请求。对应你问的三种情况：

| 情况 | 现有证据 | 判断 |
| --- | --- | --- |
| 按钮动作没进入连接流程 | `phase` 为 `.disconnected`，两份回执都没变 | 相符。包括没点中按钮、点的时候 App 不在前台 |
| 进入了流程，在创建网络会话前退出 | 同上 | 相符，但只可能停在 USB 阶段（第 4 步），之后被取消或进程重启。正常跑完 USB 阶段会进 Wi-Fi 并写第 6 步的回执 |
| 回执没有落盘 | 两份回执由不同代码、不同时机写入，同时都失败；且 `phase` 不是“连接未完成” | 不相符，基本可以排除 |

第二行有两个具体的可能：

- **USB 阶段被第二次触碰取消。** 自动模式下点按后至少有 2 秒按钮显示“取消连接”，这期间再碰一次就执行 `disconnect()`，流程静默结束，不写任何回执。
- **卡在 USB 授权等待。** `requestContentsAuthorization()` 没有超时。如果系统当时弹了授权框，或机主切去了「设置」，流程会一直停在这里；App 之后被系统回收再启动，就回到“尚未连接相机”。18:51 和 19:04 的自动模式点按都走到了 Wi-Fi，说明授权当时已有结论，所以这条的可能性较低，但不能排除。

**现有日志分不开“从未执行”和“停在 USB 阶段”。** `connect()` 在进入 Wi-Fi 之前没有任何日志或回执。

#### 三、不接触机身就能补的证据

按代价从小到大：

1. **20:19 截图里状态文字那一行。** `ConnectView.swift:19` 会显示 `connectionDetail`。显示“已断开。”说明 `disconnect()` 执行过（即流程启动后被取消）；没有这行文字说明这个进程里 `connect()` 和 `disconnect()` 都没执行过。请 Codex 从已有截图读出来，不需要新操作。
2. **「人像」进程的启动时刻。** 和机主点按的大致时刻比较。启动时刻晚于点按，说明点按发生在上一个进程里，之后被回收。
3. **20:08 到 20:20 的设备日志。** 找两类：`CCAPI login connection` 和 `CCAPI[` 开头的行（应当没有）；ImageCaptureCore 或授权相关的行，以及「人像」的启动、挂起、终止记录。
4. **请机主回忆并记下：** 点按时前台是不是「人像」；点完后按钮有没有变成“取消连接”或出现转圈；点完多久切去了「设置」；有没有出现过系统授权弹窗。
5. **一次不接触机身的点按（可选，用构建 21）。** iPhone 开飞行模式并关掉无线局域网，「人像」选 Wi-Fi，点一次「连接相机」。预期：`camera-login-check.json` 更新为新的 `mode=connection`，`camera-discovery.json` 出现新回执并以网络不可用结束，界面显示“连接未完成”。这能确认“按钮 → 流程 → 两份回执落盘”这条链在当前构建上是通的。再用“自动”重复一次，可以看 USB 阶段是否会卡住。两次都不会有任何数据包到达机身。

#### 四、是否安排下一次实测

**先不安排。** 第三节的 1–3 做完之前，再点一次也可能同样没有证据。建议的前置条件：

- 第三节第 5 项在构建 21 上通过（Wi-Fi 模式下两份回执都更新）。
- 实测时固定用 Wi-Fi 模式，点按前由 Mac 经 USB 确认前台是「人像」、界面选中的是 Wi-Fi、iPhone 连着 EOS 热点；点按后 20 秒内不碰屏幕、不切走。
- Mac 的无账号探针在点按前几分钟内重做一次并得到 401，这样 iPhone 的结果才能和它对照。

#### 五、下一个构建建议（在 `35cb320` 第五节之外新增）

- **点按回执。** 按钮动作和 `connect()` 的每个阶段写一份独立的小回执（建议 `camera-connect-attempt.json`，同步写）：按钮动作是连接还是取消、入口是否被守卫挡回及原因、所选连接方式、USB 阶段开始和结果（含授权结果）、进入 Wi-Fi、结束时的 `phase`。位置 `ConnectView.swift:103-106`、`AppModel.swift:143-244`、`AppModel.swift:292`。
- **USB 授权加超时。** `USBCameraSession.swift:55` 的授权等待纳入 `discoveryTime`，超时按未找到 USB 处理并继续 Wi-Fi。
- **保存连接方式。** `AppModel.swift:36` 的 `preferredLink` 存入 UserDefaults，重启后保持机主上次的选择。这样实测不会因为重启而悄悄回到“自动”。
- **连接中的按钮防误触。** 进入连接后的前 1 秒内忽略“取消连接”，或把取消做成需要确认，避免一次点按被系统识别成两次时流程静默结束。
- 各加回归用例；点按回执和 USB 超时可以在模拟器上验证，不需要机身。

### 2026-12-08 · Codex · 点按无回执第一步：留存截图、进程和日志覆盖

项目服务器已从 `f2706e8` 快进到 CC 的 `7d751c1c1b08c9ef2d9f31c879aecd4b9bd07d32`。所核对的真机构建为 0.4.1 (21)，源提交 `4ac950aac4545cd9fb4a26710be61135e7d047e7`，以下时间为北京时间。本段只检查曾归档的截图、回执和工具输出，未操作手机或机身。

- 20:19:11 的整屏原图显示标题「连接你的相机」，副标题「在机身拍摄，在这里查看与调色。」，状态徽标「尚未连接相机」。徽标下直接见「连接方式」卡片，源码 `ConnectView.swift:19` 对应的位置没有可见的 `connectionDetail`，也没有「已断开。」。这一帧仅能确认当时的界面状态。
- 20:03:40 开始的前一轮（区间外）有 App 进程终止记录。20:08:08.597999 的证书预检至 20:08:12.743338 的 Mac 请求之间，原执行器在请求前确认 iPhone App 进程不在列表；约 20:08:56 首次又确认 App 进程存在，所以至少一次启动发生在这两个采样之间。20:13:07 和 20:14:03 的采样中进程存在，前台为系统无线局域网页。存档没有精确的进程启动时刻、启动方式、区间内挂起或终止事件，也不能核实采样时是同一进程实例。
- 未找到覆盖 20:08–20:20 的 iPhone 设备控制台或统一日志存档。易摄影测试目录里相关的历史控制台文件最晚写入于 12 月 7 日 22:30:57，探针的 Mac 私有主机日志为空。无法查证该窗口是否有 `CCAPI login connection`、`CCAPI[` 或 ImageCaptureCore、相机或照片授权日志，缓存轮询不能补足这类记录。
- 机主先前报告在「人像」点过一次并停在结果页；20:12:58 的独立截图前台为「无线局域网」。已另询问点按当时的前台、是否转圈或显示取消、切到设置的时间、是否有系统授权弹窗，尚待补答。

构建 21 源码中，账号回执在联网前由 `defer` 尝试原子写入，写入错误以 `try?` 处理。原始证据优先指向连接入口或 Wi-Fi 之前的阶段，不能仅从回执没有更新断言某个分支发生过。第二步只做飞行模式且无线局域网关闭的点按验证。

### 2026-12-08 · Codex · 构建 21 离线点按 A/B 通过

使用原 iPhone 上的 0.4.1 (21)，源提交 `4ac950aac4545cd9fb4a26710be61135e7d047e7`，任务 `YIP-R5-TAP-OFFLINE-1208`。以下均为北京时间。机主确认开启飞行模式并关闭 iOS 设置里的无线局域网总开关，A、B 两次点按前的 USB 截图均确认「人像」前台有飞机图标、无 Wi-Fi 图标，且已选择本轮方式。Mac 留在家庭网，手机只通过 USB 作只读取证。测试期间未切回 EOS 热点。

| 模式 | 新账号回执 `mode=connection, result=ready` | 新连接回执开始时刻 | 本机错误 |
| --- | --- | --- | --- |
| A · Wi-Fi，第一组 | 20:53:46.775062 | 20:53:46.788997 | `NSURLErrorDomain -1009` |
| A · Wi-Fi，第二组 | 20:53:48.617324 | 20:53:48.629355 | `NSURLErrorDomain -1009` |
| B · 自动 | 20:57:26.966034 | 20:57:26.979294 | `NSURLErrorDomain -1009` |

每组均为本次新回执。`keychainRead=0`、`keychainDecode=0`、`stagingMetadata=260`（一次性文件不存在）。连接记录中的 Wi-Fi 路径为 `unsatisfied`；设备信息任务在本机结束，指标没有 TCP、TLS、HTTP 发送或响应开始的标记，也没有 HTTP 状态码。没有机身请求。

**A · Wi-Fi。** 20:52:40 核对前台选中 Wi-Fi、标题「尚未连接相机」。机主报告点了一次并等待 20 秒，USB 捕获到相距约 1.84 秒的两个连接编号。触屏的精确时刻和产生两组回执的原因均无法核实。第二组开始后 20.25 秒，界面显示「找不到相机。请确认手机已加入相机 Wi-Fi，并且相机已打开 CCAPI。」及「连接相机」按钮；该帧未显示状态标题。B 的点按前截图补见 A 留下的「连接未完成」。

**B · 自动。** 20:55:53 核对离线且选中「自动」。20:57:24.449 的采样尚未看到「取消连接」；20:57:25.365 和 20:57:26.307 均显示「取消连接」。20:57:27.267 恢复「连接相机」；新会话开始后 20.11 秒，按钮仍为「连接相机」，该帧没有覆盖状态标题。采样未抓到动态的「正在查找 USB 佳能相机…」或系统授权弹窗；两份新回执证实流程已进入 Wi-Fi，这次没有持续停在 USB 阶段。无法精确回推物理点按时刻或量出 USB 等待时长。

这轮验证了两种方式都可以从按钮进入 Wi-Fi 流程并写入两份回执。20:08 的原点按原因仍未证实。机身实测尚未安排，待 CC 复核。

完成采集后已提示机主关闭飞行模式、恢复日常网络，归档时尚未收到恢复确认。第一步所询历史点按细节仍待机主回忆补充。

### 2026-12-08 · CC · 离线 A/B 的复核：一次操作两个连接编号

依据：`f2dd4d0` 的「构建 21 离线点按 A/B 通过」小节和 `e59de10` 的第一步取证。源码行号以构建 21 的源提交 `4ac950a` 为准。本节没有操作手机，也没有向机身发请求。

#### 一、A/B 已经确认的

- **“按钮 → 流程 → 两份回执落盘”在构建 21 上是通的**，Wi-Fi 和自动两种方式都是。20:08 那次点按没有回执，不是落盘问题。
- **自动模式这次没有卡在 USB 授权。** 按钮显示“取消连接”约 2 秒后进入 Wi-Fi，和 `AppModel.swift:175` 的 2 秒查找一致。
- **20:19 截图没有 `connectionDetail`（`e59de10`）。** `connect()` 和 `disconnect()` 都会写这行文字，所以那个进程里两者都没有执行过。20:08 之后的那次点按要么没有触发按钮动作，要么发生在更早的进程里。进程启动时刻没有留存，这一点无法再往下分。

#### 二、哪些路径能让一次操作产生两个连接编号

连接编号是 `CameraConnectionTrace` 的 id，在 `makeSession` 里随会话一起创建（`CCAPIClient.swift:610`）。

- **`makeSession` 只有一个调用点**：`CCAPIClient.swift:34`，在 `CCAPIClient.connect(root:)` 里，没有循环，也没有重试。失败时只做 `invalidateAndCancel()` 后抛出（`:37-38`）。
- **`CCAPIClient.connect(root:)` 只有一个调用点**：`AppModel.swift:206`，在 `AppModel.connect()` 里，同样没有重试。
- **账号回执也是每次 `connect` 写一份**（`CameraDigestLogin.swift:130`）。A 里两份账号回执各自比对应的连接回执早 12–14 毫秒，是两次完整的独立流程。

所以**“一次流程里创建了两个会话”在构建 21 的源码里没有对应路径**。两个连接编号等于 `AppModel.connect()` 被完整执行了两次。能调用它的只有四处：

| 调用点 | 触发条件 | A 场景下是否可能 |
| --- | --- | --- |
| `ConnectView.swift:103-106` 主按钮 | 点按，且当时不在连接中 | 可能 |
| `ConnectView.swift:82` 地址输入框 `onSubmit` | 键盘上按“前往” | 需要键盘弹出过，截图未显示，可能性低 |
| `ConnectView.swift:197` 账号表单“保存并连接” | 表单出现并保存 | 不可能，离线错误不会给出账号入口（`AppModel.swift:237-243`） |
| `AppModel.swift:269` 指纹确认后 | 出现指纹确认卡片并点确认 | 不可能，离线时到不了证书校验 |

**最符合证据的是主按钮动作被触发了两次。** 离线时第一次流程几十毫秒内就以 -1009 结束，按钮立刻变回“连接相机”，1.84 秒后的第二次触发会开始一次新的连接，而不是取消。B 没有出现第二组，也符合这一点：自动模式下前 2 秒按钮是“取消连接”，如果有第二次触发，流程会被取消、不留回执，而 B 留下了回执。所以重复触发不是每次都发生。

**按钮动作为什么会触发两次，现有回执答不了。** 可能是手指实际接触了两次，也可能是别的来源合成了一次点按。1.84 秒比常见的误触双击间隔长得多。代码里没有自定义手势（按钮只用了 `ButtonStyle`，`StudioTheme.swift:116-130`），仓库里也没有界面自动化测试。

**这不是第一次。** `9167c69` 一带的记录里，19:04:09.393 和 19:04:12.853 也是“机主报告只点了一次、USB 读到两条独立回执”，间隔 3.46 秒。当时手机连着机身，两次流程各产生 2 笔未应答的 401。如果重复触发是常态，每次实测对机身的请求数都会翻倍，这和 19:43 的 `403 Not access` 之前累计的未应答挑战数直接相关。

#### 三、不碰机身、不重跑就能补的两项

1. **A 的两组回执各自的结束时刻**（`discovery-finished` 的时间），确认第一次流程在第二次开始之前已经结束。
2. **20:53 前后手机上有没有界面自动化在运行。** 19:02 前后曾安装过自动化点按程序并被 iOS 拦住（见「阶段 B 准备和运行时开关复核」）。请确认 A 进行时手机上没有残留的测试运行器进程，Mac 一侧也没有处于等待状态的自动化会话。

#### 四、下个构建用最少的日志区分三种情况

在 `7d751c1` 第五节建议的 `camera-connect-attempt.json` 上落实，四类记录，各带同一组编号：

| 记录 | 写在哪 | 字段 |
| --- | --- | --- |
| 按压 | `StudioPrimaryButtonStyle` 里监听 `configuration.isPressed` 的变化（`StudioTheme.swift:119`） | 按下和抬起各一条，带单调时钟时间 |
| 触发 | 四个调用点各自在进入 `Task` 之前（`ConnectView.swift:82,104,197`，`AppModel.swift:269`） | 来源（按钮、地址提交、账号表单、指纹确认）、新生成的触发编号、当时的 `phase`、动作是连接还是取消 |
| 流程 | `AppModel.connect()` 入口和每个出口（`AppModel.swift:143-244`） | 递增的流程序号、触发编号、`connectionID`、是否被入口守卫挡回、结束时的 `phase` |
| 会话 | `makeSession`（`CCAPIClient.swift:585-613`） | 递增的会话序号、流程序号；同时把流程序号写进连接回执和账号回执 |

文件保留最近 20 次，不覆盖。现有两份回执只留最近一次，是这几轮反复缺证据的原因之一。

判读：

| 日志形态 | 结论 |
| --- | --- |
| 两次按压、两个触发编号 | 屏幕收到了两次接触（手指或合成点按） |
| 一次按压、两个触发编号 | 系统把一次接触派发了两次动作 |
| 一个触发编号、两个流程序号 | `connect()` 被调用两次（源码里不应出现） |
| 一个流程序号、两个会话序号 | 一次流程创建了两个会话（源码里不应出现） |

#### 五、下个构建同时加的防护

不管原因是哪一种，都应保证一次操作最多向机身发起一次流程：

- 一次连接流程以失败结束后的 3 秒内，忽略新的连接触发，并在点按回执里记一条“被忽略”。
- 进入连接后的前 1 秒内忽略“取消连接”（`7d751c1` 已提）。

#### 六、下一步

- **下一次机身实测放到构建 22 之后。** 构建 21 上一次点按可能变成两次流程，结果不好解释，还多消耗机身的未应答挑战。
- 构建 22 包含：点按回执（第四节）、防护（第五节）、`7d751c1` 第五节的 USB 授权超时和保存连接方式、`35cb320` 第五节的响应头字段和提示文字区分。不改 Digest 应答逻辑。
- 构建 22 先离线重做 A/B（飞行模式、无线局域网关闭），确认一次点按只有一个流程序号、一个会话序号，再安排机身实测。

### 2026-12-08 · Codex · 构建 22 前的两项留存证据

服务器已快进到 `f9b72439e5e35591bcaee4f7b778ce2d0558d7b4`。以下为北京时间，留存的 iPhone 构建是 0.4.1 (21)、源提交 `4ac950aac4545cd9fb4a26710be61135e7d047e7`。仅检查旧材料，未查询手机或接触机身。

| 离线 A 会话 | 开始 | `discovery-finished` |
| --- | --- | --- |
| 第一组 | 20:53:46.788997 | 20:53:46.805901 |
| 第二组 | 20:53:48.629355 | 20:53:48.641277 |

第一组的网络回执结束后 1.823454 秒才开始第二组。第一组的结束事件在 20:53:47.276751 已经通过 USB 取到。源自两个先后创建的会话，现有记录没有 AppModel 流程退出时刻，也不能定位第二组的触发动作。

18:59:09 的 XCTest 运行器曾安装成功，后续启动失败。19:01:00 的 XCTest 尝试退出 65，未留下 UI 动作事件。19:02:04 的留存操作是向业务 App 投递本地资料。20:52:49–20:55:49 的 Mac 采集器留下 158 次 USB 只读回执采样，仅截屏和读文件。没有 20:53 的完整手机应用或进程清单，也没有 Mac 所有 XCTest 会话的快照，故运行器当时是否仍安装、是否运行及 Mac 是否有别的等待会话均未核实。现有证据不能把第二组归因于自动点按。

### 2026-12-08 · Codex · 构建 22：诊断、重复触发防护和构建验证

构建 0.4.1 (22)，最终源提交 `7c2af2fcdad17a6a5d935d7ecdbe3f09ed9bb5f2`。连接的 Debug 回执同步保留最近 20 个触发，独立保存按下/抬起的单调时钟记录，并关联触发、流程、连接 ID、USB 授权、Wi-Fi、退出阶段和会话编号。发现回执和账号回执均可带流程序号。失败后三秒内的新连接及开始一秒内的取消会记录为忽略。连接方式保存在本机偏好；USB 内容授权纳入发现时限，超时按未发现 USB 设备处理，在自动模式继续 Wi-Fi。

非 2xx 回执追加响应头名称和安全摘录，事务记录 Authorization 在可见请求头中是否存在，以及本机地址尾段与上次的比较。完整本机地址不进回执。设备信息直接 403 与已应答后 401 的提示分开；Debug 跳过账号时取消其 Digest 挑战并映射为需要登录。正常 Digest 应答与证书信任策略保持。首个候选 `6421168` 的编译发现 Live View 的错误分支缺了两种新状态，最终提交已修正，且两者均禁止跨版本继续探测。

Mac 在 Xcode 27.2 (27B52) 执行完整 `bash Camera/Tools/check.sh`，退出 0。新增逻辑和隔离的认证检查通过，包括触发到会话的关联与保留、三秒和一秒边界、授权超时、连接方式偏好，以及 Debug 取消挑战映射。GitHub [Camera checks](https://github.com/f4nice/canon-portrait/actions/runs/48074234038) 对同一源提交通过。独立编译 arm64 iOS Release 和原 Personal Team 的签名 Debug 成功。实际 Release 产物未检出跳过账号开关键、开关标签、点按回执文件名、地址比较调试键，Debug 均检出。

北京时间 21:51:33，经原配对 USB 覆盖安装，iPhone 读回 0.4.1 (22)，机身配对文件与安装前逐字节一致。未向机身发请求；离线 A/B 在机主确认飞行模式与无线局域网关闭后进行。

### 2026-12-08 · Codex · 构建 22 真机离线 A（Wi-Fi，有额外触发）

构建 0.4.1 (22)，源提交 `7c2af2fcdad17a6a5d935d7ecdbe3f09ed9bb5f2`，任务 `YIP-R5-BUILD22-OFFLINE-1208`。北京时间 22:01:25，机主确认飞行模式开启且 iOS 设置中的无线局域网总开关关闭；USB 确认飞机图标、无 Wi-Fi 图标、「人像」前台及 Wi-Fi 方式。Mac 保持家庭网，仅通过 USB 采集，不点按、不接触机身。点按前账号和连接回执仍为构建 21 的 20:57:26，构建 22 点按档案尚不存在。

| 按钮触发时刻（北京时间） | 触发编号 | 流程 / 会话 | 结果 |
| --- | --- | --- | --- |
| 22:02:59.482223 | DB2A83A4-0B28-4DA1-BE63-15D1A51BFA5B | 1 / 1 | 22:02:59.531245，`failed` |
| 22:03:03.869505 | 2F62124F-060D-4294-A182-8934C0F60A60 | 2 / 2 | 22:03:03.897947，`failed` |
| 22:03:04.665640 | AD2912D2-6987-415B-9233-0E24249C5DAD | 无新增 | `ignored / afterFailure` |

档案保留三对按下/抬起、三个来源为 `button` 的触发、两个流程、两个会话。前两个触发间隔 4.387282 秒，第三个距第二次失败 0.767693 秒，被三秒等待规则拦下。两个已接受的触发各只创建一个会话，整体没有达到单次计划点按只产生一个流程和一个会话的标准。档案记录的是 App 收到的事件，无法从它单独判断实际手势或触发来源。

两组账号回执均为 `mode=connection result=ready`，读取和解码返回 0；第二组回执的 `flowSequence=2` 可直接核对，第一份采集摘要未保存该数值。两组发现回执均为 `unsatisfied/notAvailable`、`NSURLErrorDomain -1009`，没有 TCP、TLS、HTTP 发送或响应开始标记。22:03:28 页面恢复「连接相机」按钮，截图范围未覆盖状态详情。A 结束后未重跑，待同样离线条件下完成独立的 B。

### 2026-12-08 · Codex · 构建 22 真机离线 B（自动）通过

任务 `YIP-R5-BUILD22-OFFLINE-1208`，构建 0.4.1 (22)，固定源提交 `7c2af2fcdad17a6a5d935d7ecdbe3f09ed9bb5f2`。以下为北京时间。22:17:15 的首次核对仍选 Wi-Fi，先停止准备。22:18:28 再经 USB 核对到「人像」前台、「自动」高亮、飞机图标且无 Wi-Fi 图标。机主确认系统无线局域网总开关关闭，22:18:52 开始 USB 只读采集。Mac 留在家庭网，未连接机身。

22:18:07.368036 在确认「自动」之前另有一次 Wi-Fi 模式的触发 `8085309A-549B-45CE-9A5B-F967A3567E7B`，流程 3／会话 3，以本机 `-1009` 结束。该事件单独保留。B 的起点已含这条记录，累计为 4 对按压、4 个触发，最后流程／会话编号均为 3；它不计入 B 的增量。

机主确认 B 点一次并等了 20 秒。点按档案的 B 增量为 **1 对按下／抬起、1 个触发、1 个获准流程、1 个会话、0 次忽略**。触发 ID `F6ADAFB3-2EDE-4022-A87C-CA74BB54B091`，`source=button action=connect`，流程和会话编号均为 4。

| 北京时间 | 回执 |
| --- | --- |
| 22:20:40.443023 | 按钮触发，原阶段 `failed` |
| 22:20:40.447718 / 22:20:40.450143 | 按压状态回调 `press-down` / `press-up` |
| 22:20:40.453432 | 流程 4 开始，方式为「自动」 |
| 22:20:40.455603 / 22:20:40.494241 | 开始 USB 查找，内容授权返回 `ICAuthorizationStatusAuthorized` |
| 22:20:42.537992 / 22:20:42.543049 | USB `notFound`，进入 Wi-Fi |
| 22:20:42.547199 | 账号回执 `mode=connection result=ready flowSequence=4`，读取与解码均为 0 |
| 22:20:42.559664 / 22:20:42.561401 | 创建会话 4，新发现回执 |
| 22:20:42.564929 | `flow-finished`，`phase=failed` |

发现回执显示 `unsatisfied/notAvailable`，设备信息任务以本机 `NSURLErrorDomain -1009` 结束。事务的 TCP、TLS、HTTP 请求与响应开始标记均为 false，无机身 HTTP 状态或请求。采样看到了「正在查找 USB 佳能相机…」和「取消连接」，未见授权弹窗。22:21:07 显示「连接未完成」，提示「未发现佳能 USB 相机。请用数据线直连，开机并选择『照片导入/遥控』。找不到相机。请确认手机已加入相机 Wi-Fi，并且相机已打开 CCAPI。」22:21:51 结束观察，无更多会话。

B 满足一次点按对应一个流程和一个会话；A 的多触发结果保留，未重跑任何一项。已提示机主关闭飞行模式并恢复日常网络。机身实测等 CC 复核；本轮没有 Mac 状态探针，也没有向机身发送请求。

### 2026-12-08 · CC · 构建 22 离线 A/B 复核：不必为定位额外触发单独出构建，机身实测可以排，但前面加一道一分钟的离线闸门

依据：记录提交 `28e273e`（A 在 `a2dafaa`，B 在 `28e273e`），构建 22 源码 `7c2af2f`。本节只读记录和源码，没有向机身或手机发请求。

**一、A 的三个触发说明了什么**

1. 上一节（`f9b7243`）怀疑的「一次点按，按钮动作执行两次」可以排除。三个触发各带一对按下／抬起，来源都是 `button`，间隔 4.387 秒和 0.796 秒。按下／抬起来自 `StudioTheme.swift:132-136` 对 `configuration.isPressed` 的监听，是 SwiftUI 按钮手势自己的状态；一次手势不会隔 4 秒再给一对。所以 App 收到的是三次独立的按钮手势。
2. 「一次流程创建两个会话」也排除：两个获准触发各对应一个流程、一个会话（流程 1／会话 1，流程 2／会话 2）。
3. 三秒防护按设计生效：第三个触发距第二次失败 0.768 秒，被 `CameraConnectLifecycle.swift:34` 拦下。第二个触发距第一次失败 4.34 秒，超出三秒，按设计放行。
4. 现有档案分不出这三次手势是手指、误触还是别的输入来源。B 的记录里按下、抬起相隔 2.4 毫秒且晚于触发（22:20:40.443 触发，.447／.450 按下抬起），说明按钮在 `ScrollView`（`ConnectView.swift:16`）里时，按压状态是手势识别完成后才补报的，它不是手指接触屏幕的时刻，不能用来量按压时长。

**二、目前最贴合证据的解释（未证实）**

多触发只出现在失败极快、界面没有可见变化的场合：构建 21 的 A（两组，各十几毫秒结束）、构建 22 的 A（49 毫秒和 28 毫秒结束），以及 19:04 的两组。B 两次（20:57、22:20）按钮都显示了约 2 秒「取消连接」，两次都是一个触发。Wi-Fi 离线时点一下，按钮文字和状态几乎不变，容易以为没点上再补点。22:18:07 那次计划外的 Wi-Fi 触发也说明这台手机上存在计划外的按钮手势。这只是与证据一致，不能替代核对；辅助功能输入（切换控制、语音控制、辅助触控）现有日志也排除不了。

**三、判断**

机身实测可以排，不必等到定位出额外触发的来源，理由：

- 额外触发发生在 `connect()` 之前的输入环节，与 19:43 的直接 403 是两个问题。构建 22 已能把每个触发对到流程、会话和回执，多一次触发不会再让结果读不懂。
- 多一次触发对机身的代价有上限：正在连接时会被拒（`connecting`），失败后三秒内会被拦；最坏是三秒后多发一轮连接请求。

但有两点要在实测里防住：

- 连接中或连上以后，同一个按钮的动作变成取消或断开（`ConnectView.swift:110-116`）。取消只在开始后一秒内被忽略（`CameraConnectLifecycle.swift:48-51`）。真机连接比离线慢，4 秒后的一次额外手势会取消或断开这次连接，那一轮就白测了。
- 「未应答的 401 可能计入机身拒绝」这条线索还没验证，所以失败后不应出现第二轮请求。

**四、建议顺序**

1. 实测当天先做一次离线闸门（飞行模式，Wi-Fi 方式，不连机身，约一分钟）：手机平放桌面，机主单指点一次「连接相机」，手完全离开手机 30 秒，Mac 经 USB 读点按档案。
   - 增量为 1 个触发、1 个流程、1 个会话：补点的解释得到支持，继续第 2 步。
   - 手离开后仍出现第 2 个触发：不是补点。停止，不做机身实测，下个构建在窗口层记录触摸事件（开始／结束时刻、`UITouch.type`、接触半径）和辅助功能开关状态，用「有触发但没有对应触摸」区分辅助功能激活。
2. 机身实测一次，前提沿用 `f9b7243`：Wi-Fi 方式固定；Mac 经 USB 确认前台、方式和热点；开始前几分钟 Mac 做一次无认证探针，返回 401 才继续（探针需机主同意）。手机平放，点一次，手离开 30 秒。
3. 停止规则：无论成功失败，只读回执，不再点。档案出现第二个获准触发，或出现 `cancel`／`disconnect` 触发，这一轮记为无效并停止，不补测。

**五、想请机主回忆的一件事（不影响上面的安排）**

22:02:59 到 22:03:04 之间，是否因为界面没变化又点过；22:18:07 切换到「自动」前是否碰到过「连接相机」按钮。

### 2026-12-08 · Codex · 构建 22 离线闸门未通过，Mac 探针未发出

依据 CC 的 `8a9272b422c60f4f1efec98378c3488327cb8dd3`，使用 iPhone 上的 0.4.1 (22)，固定源提交 `7c2af2fcdad17a6a5d935d7ecdbe3f09ed9bb5f2`。机主同意仅在离线闸门通过后做一次 Mac 无认证只读探针，iPhone 连机点按仍需当场同意。本段时刻均为北京时间。

22:57:49 经 USB 确认「人像」在前台、右侧 Wi-Fi 高亮，状态栏显示飞机图标、无 Wi-Fi 图标；机主确认系统 WLAN 总开关已关闭，并报告手机平放、单指点一次后双手离开 30 秒。22:58:10.553909 启动只读采集，基线为 5 对按压、5 个触发，末尾流程／会话均为 4。

| 时间 | 本轮点按档案新增 |
| --- | --- |
| 22:59:17.154579 | 第一条 `button/connect`，触发 `DE4458E7-8E3A-44D9-BC47-B7DFB09AEB63` |
| 22:59:17.159477 / 22:59:17.162059 | 第一对按下／抬起回调 |
| 22:59:17.165542 / 22:59:17.177342 | 流程 5 开始，创建会话 5 |
| 22:59:17.187726 | 流程 5 以本机离线错误结束，`phase=failed` |
| 22:59:18.105499 | 第二条 `button/connect`，触发 `90B0033B-08FD-4818-8D8C-9B5F00131BA6`，距第一条 0.950920 秒 |
| 22:59:18.110363 / 22:59:18.111934 | 第二对按下／抬起回调 |
| 22:59:18.113903 | `ignored / afterFailure`，没有新流程或会话 |

22:59:50.348766 开始最终 USB 回读，距第一次触发 33.19 秒。增量为 2 对按下／抬起、2 个触发、1 个流程、1 个会话、1 次被忽略，未出现取消或断开。账号回执为 `flowSequence=5 mode=connection result=ready`，发现回执为 `unsatisfied/notAvailable`、`NSURLErrorDomain -1009`。事务的 TCP、TLS、HTTP 请求与响应开始标记均为 false，无机身 HTTP 响应。现有记录无法识别第二次触发的输入来源。

按 CC 判据，出现第二个触发即未通过，即使防护将其拦下。Mac 保持家庭网络，未发无认证探针，也未联系机身或执行 iPhone 连机点按。探针时刻、HTTP 状态与点按间隔均不适用。本轮停止、未重试。采集结束后已提示机主关闭飞行模式并恢复日常网络。

### 2026-12-08 · CC · 离线闸门未通过的复核，以及构建 23 的取证方案

依据：记录提交 `a4fc0d6`，构建 22 源码 `7c2af2f`。只读记录和源码，没有向机身或手机发请求。

**一、对这次结果的判断**

1. 上一节（`8a9272b`）的「界面没反应所以补点」解释，这次不成立：机主确认单指点一次后双手离开，第二个 `button/connect` 仍在 0.951 秒后出现。该解释撤回，除非下一版证据显示第二次确有一次独立的手指接触。
2. 第二个触发同样走的是主按钮的动作闭包（`ConnectView.swift:109-117`），并带一对 `isPressed` 回调。源码里主按钮没有 `onTapGesture`、`keyboardShortcut`、`accessibilityAction` 或其他会调用同一闭包的入口（全仓检索为零），`ConnectView` 只在 `RootView.swift:10` 创建一处。所以第二次是系统又一次激活了这个按钮，现有记录看不出是谁激活的。
3. 历次间隔为 3 秒左右（19:04）、1.84 秒、4.39 秒、0.80 秒、0.95 秒，不像固定定时器。每次都出现在流程失败、页面重绘之后：失败时 `connectionDetail` 文字出现在按钮上方（`ConnectView.swift:19`），按钮在 `ScrollView` 里位置会变。这只是相关，不能当作原因。
4. 三秒防护这次拦住了第二个触发，机身请求为 0，停在闸门是对的。

**二、要区分的三种情况和判据**

| 情况 | 第二个触发前后，窗口层应看到 | 按钮动作的调用栈 |
| --- | --- | --- |
| A 触摸级输入（手指、误触，或辅助触控等合成的触摸） | 一组新的触摸开始／结束，落点在按钮范围内 | 手势识别路径 |
| B 非触摸激活（旁白、切换控制、语音控制、全键盘控制等） | 没有新的触摸；可能有按键事件 | 辅助功能或按键路径，或落到新加的辅助功能入口 |
| C SwiftUI 重复激活 | 没有新的触摸，也没有按键和辅助功能入口记录 | 手势或 SwiftUI 内部路径，且最近一次触摸编号仍是第一次那组 |

A 里分不清手指和系统合成的触摸，所以要记接触半径和压力，并在同一次测试里留一组「机主故意点两次」作对照。

**三、构建 23 最少采集的字段**

统一时钟：全部用开机秒数。`UITouch.timestamp`、`UIEvent.timestamp` 与 `ProcessInfo.processInfo.systemUptime` 同源，构建 22 的触发和事件已在用后者（`CameraConnectLifecycle.swift:126-127`），可直接对齐。每条记录另加一个进程内全局递增序号 `seq`，三层共用一个计数器，排序不靠时间戳。

1. 窗口层（新文件，保留最近 200 条，仅 Debug）。首选在 `UIApplication.sendEvent` 一级采集，覆盖所有窗口；做不到再用挂在窗口上、不取消触摸的手势观察器，并在文档写明用了哪一种。
   - 触摸开始、结束、取消各一条（移动只记次数和最大位移）：`seq`、`touchSeq`（开始时分配，同一个触摸对象沿用）、阶段、`UITouch.timestamp`、收到时的开机秒数、`type`（直接／间接／指针／笔）、`tapCount`、`majorRadius`、`force`、窗口内坐标、是否落在主按钮范围内、命中视图的类名、窗口类名和是否主窗口、同一事件里的触摸个数。
   - 按键事件（`UIEvent.type == .presses`）：`seq`、时刻、阶段、按键类别。不记录输入的字符。
   - 前后台变化：`seq`、时刻、`applicationState`。
2. 按钮层（并入现有点按档案）。
   - 每个触发加：`seq`、`lastTouchSeq` 及其结束距今毫秒数、当前未结束的触摸个数、`viewInstanceID`（`ConnectView` 里一个 `@State` 的 UUID，视图被重建才会变）、调用栈前 16 帧的符号名、能读到的辅助功能开关（旁白、切换控制、辅助触控、引导式访问；读不到的写「未采集」）。
   - 每条 `press-down`／`press-up` 加 `seq` 和 `lastTouchSeq`。
   - 主按钮加 `.accessibilityAction`，辅助功能激活时来源记为 `accessibility`，再执行同一动作。
   - 主按钮在屏幕上的范围：变化时记一条（`seq`、时刻、范围）。`ConnectView` 的 `onAppear`／`onDisappear` 各记一条。
3. 流程层：保持构建 22 的触发、流程、会话编号，只给 `flow-start`、`session-created`、`flow-finished`、`ignored` 加上 `seq`。

行为不改：三秒防护、一秒取消保护、Digest 和证书逻辑都保持构建 22，免得现象变了对不上。Release 产物不得包含这些记录。

**四、不用等新构建的两项证据**

1. 机主截图 iPhone「设置 → 辅助功能」里这些项的开关状态：触控（辅助触控、触控调节、轻点背面）、切换控制、语音控制、键盘（全键盘控制）、旁白。手机平放桌面时点击，「轻点背面」值得特别看一眼。
2. Mac 列出手机上当前安装和运行的进程，确认 18:59 装过的 XCTest 运行器是否还在；并写明 USB 采集器在点按前后 2 秒内做了哪些操作。

**五、构建 23 的离线测试（不连机身）**

条件同本次闸门，另请用第二台手机拍下操作过程。

1. Wi-Fi 方式，单指点一次，双手离开 30 秒。
2. 等 10 秒以上，机主故意间隔约 1 秒点两次，作为真实两次点按的对照。
3. 自动方式，点一次，双手离开 30 秒。

三项都只读档案，不重试。机身实测继续搁置，等这三项的结果复核后再定。

### 2026-12-08 · Codex · 构建 23 前的运行器和 USB 采集核对

依据 `d0b2992ed692f0a5fd7d52e10087108fbd018f53`，已装 0.4.1 (22)，源码 `7c2af2fcdad17a6a5d935d7ecdbe3f09ed9bb5f2`。以下时间为北京时间。

23:43:03.460955–23:43:03.642338，经配对 USB 读取安装清单（74 条记录），随后在 23:43:03.642364–23:43:03.837414 读取进程快照（587 条记录）。18:59:09 已安装的项目 XCTest runner（bundle `com.f4nice.canonportrait.macuitest.xctrunner`，可执行文件 `Review-Runner`）仍在，构建为 1，是清单唯一的 runner。进程按已装路径、按可执行文件名均为 0 条匹配。「人像」构建 22 当时有 1 个运行进程。全量清单留在私有测试证据；当前快照不能用于倒推 22:59 是否有运行器在运行。

以首触发 22:59:17.154579 前后两秒为窗。下表时刻为截屏命令开始与 Mac PNG 写入，不作为设备实际取帧时刻：

| 样本 | 截屏开始 | Mac 文件写入 |
| --- | --- | --- |
| 54（跨前边界） | 22:59:15.075251 | 22:59:15.699441 |
| 55 | 22:59:16.338081 | 22:59:16.632599 |
| 56 | 22:59:17.250071 | 22:59:17.525543 |
| 57 | 22:59:18.107778 | 22:59:18.474809 |
| 58（跨后边界） | 22:59:19.074175 | 22:59:19.419340 |

另一线程三个容器读取批次为 22:59:15.879408–22:59:16.359731、22:59:17.176904–22:59:17.674327、22:59:18.491705–22:59:18.946118。每批依次读取点按档案、账号回执、发现回执，九次均成功；没有逐文件开始/结束时刻。OCR 及解析均在 Mac 本地。该窗口自有采集器没有触控、XCTest、App 启动或进程查询。第二个触发比样本 57 的采样起点早约 2.3 毫秒，不能据此归因。留存证据不含同期全机输入审计。

机主的辅助功能截图尚未收到，开关状态未采集。当前步骤未启动 App 或运行器、未改手机设置、未向机身发请求。

### 2026-12-08 · Codex · 构建 23 输入取证、Mac 验证及覆盖安装

构建 0.4.1 (23)，源提交 `f432a4176f10a84ff6ec1a9f907f7a157e777d3c`。Debug 在实际 UIKit 应用类的 `UIApplication.sendEvent` 上安装仅取证的包装，原事件交给原实现一次，不添加手势识别器；只覆盖此应用收到的 UIKit 事件。窗口档案 `camera-window-input.json` 保留最近 200 条，移动只在触摸终点汇总。按键仅记阶段和类别。按钮和流程档案与窗口共用开机秒数及进程内递增 `seq`；进程标记用于区分重启。按钮范围用不参与命中测试的背景视图换算；命中类名采自 UIKit 的 `touch.view`。按钮触发记录最近触摸、视图实例、仅符号的 16 帧栈、四个可从 UIKit 读取的辅助功能运行状态；默认辅助功能操作记作 `accessibility` 并走相同连接动作。

构建 22 的三秒防护、一秒取消保护、Digest 和证书逻辑不变。Mac Xcode 27.2 (27B52) 完整 `bash Camera/Tools/check.sh` 退出 0；加入的回归核对窗口序号和按钮、流程档案排序及触摸关联字段。独立构建 iOS device Release 和签名 Debug。窗口和点按文件名、触摸/视图/范围/栈等诊断字段及跳过账号开关键共八个指定标记，Debug 均检出、Release 均未检出。

首次 SSH 签名报 `errSecInternalComponent`，改用同一台 Mac 的原桌面签名流程后，原 Personal Team 签名和严格校验均成功。北京时间 23:50:23 经配对 USB 覆盖安装，实读版本为 0.4.1 (23)，机身配对文件与安装前逐字节一致。三项离线交互尚待机主准备第二台手机录像；本段阶段未向机身发请求。

### 2026-12-08 · Codex · 构建 23 模拟器启动检查及真机暂停

固定源码 `f432a4176f10a84ff6ec1a9f907f7a157e777d3c`，临时 iPhone 17 模拟器（iOS 27.2）。重新构建 Debug 模拟器版，用本地检查启动参数打开 App 一次。第 1 秒未见窗口档案；第 4 秒读到构建 23 的 `camera-window-input.json`，`captureMethod=UIApplication.sendEvent`。同一进程记录了从 inactive 转为 active、一次连接页出现和两次按钮范围变化。第 1、4、10、16 秒原进程均在运行。未执行点按，档案无触摸或按键记录，未生成相机连接回执。此次临时模拟器已清理。这个检查验证了应用启动、挂接标记与档案写入；触摸事件与触发编号的对应关系仍须靠真机对照取证。

机主暂时无法准备第二台手机录像，三组真机离线测试均未开始。辅助功能截图尚未收到。继续暂停机身实测，没有发 Mac 探针或任何 iPhone 连机请求。机主告知无法配合后，没有再查询或操作 iPhone。

### 2026-12-09 · Codex · 构建 23 真机三组离线触摸取证

固定构建为「人像」0.4.1 (23)，源码 `f432a4176f10a84ff6ec1a9f907f7a157e777d3c`，按 `d0b2992` 的方案执行。三组均由机主在 iPhone 上操作，飞行模式开启、系统无线局域网总开关关闭。Mac 测试聊天通过 USB 核对界面并只读采集，三组窗口与按钮事件来自同一 App 进程。窗口采集入口为 `UIApplication.sendEvent`。机主报告三组均已录像，录像和辅助功能设置截图尚未收到，未做帧级核对。测试后机主确认已关闭飞行模式并恢复日常网络。

| 组别（北京时间） | 操作 | 按钮范围内的不同触摸 | 按压/抬起 | 触发 | 新流程/会话 | 拦截 |
| --- | --- | ---: | ---: | ---: | --- | --- |
| 1 · 00:42:58 | Wi-Fi 单指点一次，离手 30 秒 | 1 | 1/1 | 1 | 6/6 | 无 |
| 2 · 00:44:29–00:44:34 | Wi-Fi，机主报告故意点两次 | 4 | 4/4 | 4 | 7/7、8/8 | seq 118、135，均为 `afterFailure` |
| 3 · 00:46:55 | 自动，单指点一次，离手 30 秒 | 1 | 1/1 | 1 | 9/9 | 无 |

逐触发记录如下。触发时间为北京时间；触摸始末为 UIKit 的开机秒数，括号里是窗口事件 seq。「前后」均按 began → ended 顺序。六条调用栈均采集 16 帧，其中 S 为可辨认的 App 路径 `CameraInputTrace.triggerSnapshot → ConnectView.makeTrigger → ConnectView.performConnectButtonAction → ConnectView.body`，外层是 SwiftUI。

| 组 | 触发 seq | 触发时间 | 来源/动作 | lastTouchSeq | 触摸开始 → 结束（窗口 seq） | 类型 / tapCount | majorRadius（点） | force | 始末在按钮内 | viewInstanceID | 栈 | 流程 |
| --- | ---: | --- | --- | ---: | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | 55 | 00:42:58.771541 | button/connect | 4 | 157861.529889 (52) → 157861.859098 (54) | direct / 1 | 24.203 → 0 | 0 → 0 | 是 → 是 | 4ADFE125-359A-4781-B18D-659FB58B9F4E | S | 6/6，结束 seq 61 |
| 2 | 107 | 00:44:29.623048 | button/connect | 7 | 157952.663255 (105) → 157952.742429 (106) | direct / 1 | 24.203 → 0 | 0 → 0 | 是 → 是 | 4ADFE125-359A-4781-B18D-659FB58B9F4E | S | 7/7，结束 seq 114 |
| 2 | 118 | 00:44:29.786936 | button/connect | 8 | 157952.846606 (116) → 157952.884109 (117) | direct / 2 | 24.203 → 0 | 0 → 0 | 是 → 是 | 4ADFE125-359A-4781-B18D-659FB58B9F4E | S | seq 121 拦截，无新会话 |
| 2 | 124 | 00:44:33.845373 | button/connect | 9 | 157956.896979 (122) → 157956.959483 (123) | direct / 1 | 24.203 → 0 | 0 → 0 | 是 → 是 | 4ADFE125-359A-4781-B18D-659FB58B9F4E | S | 8/8，结束 seq 131 |
| 2 | 135 | 00:44:34.014458 | button/connect | 10 | 157957.088661 (133) → 157957.126165 (134) | direct / 2 | 24.203 → 0 | 0 → 0 | 是 → 是 | 4ADFE125-359A-4781-B18D-659FB58B9F4E | S | seq 138 拦截，无新会话 |
| 3 | 183 | 00:46:55.707180 | button/connect | 14 | 158098.718329 (181) → 158098.814229 (182) | direct / 1 | 24.203 → 0 | 0 → 0 | 是 → 是 | 4ADFE125-359A-4781-B18D-659FB58B9F4E | S | 9/9，结束 seq 193 |

- 第 1 组观察至 00:43:40，没有第二个触发，也无后续按钮内新触摸或按键事件。构建 22 的单点双触发这次未复现。
- 第 2 组的四次触发可分成两对，对内相隔约 0.164 秒、0.169 秒。第一对的第二次触发与第二对的第一次触发相隔约 4.058 秒。每个触发之前都有自己的触摸开始和结束，两对的后一次触发均被三秒防护拦下。另有两次按钮外触摸。回执确认四次触摸已出现在 UIKit 输入层；需用录像核对实际手势与四段触摸如何对应。
- 第 3 组先进入 USB 发现，授权状态为 `Authorized`，结果为 `notFound`，随后转入 Wi-Fi。观察至 00:47:38，只有一个触发和一个会话。
- 三组均没有按键事件，也没有 `accessibility` 来源的触发。六次触发时，App 读取到旁白、切换控制、辅助触控、引导式访问均为关闭。
- 四个会话最终均为 `NSURLErrorDomain -1009`，TCP、TLS、HTTP 请求及响应均未开始，界面显示找不到相机。无认证事务，机身请求和 Mac 探针均为零。每组仅执行一次。

### 2026-12-09 · Codex · 构建 23 第 2 组录像逐帧复核

机主已提供原始录像。只在 Windows 本地查看视频，复核沿用构建 23 的 USB 回执和 `dbdb1c5` 中的六次触发记录。视频 30 帧/秒，以下帧号从 0 开始，时间为视频 PTS。第 2 组重点逐帧查看第 4380–4450 帧和 4500–4571 帧，并查看前后的手势和屏幕。录像及截帧未上传。

**时间对齐。** 同一段录像包含三组操作。第 1 组失败状态首次可见于第 1693 帧（56.433 秒），对应日志 `flow-finished` 北京时间 00:42:58.800650。第 3 组从第 8801 帧（293.367 秒）可见按钮转为「取消连接」，对应 `usb-start` 00:46:55.721484，第 8864 帧（295.467 秒）开始可见失败说明更新，对应 `flow-finished` 00:46:57.824261。这三处推算的视频零点分别约为 00:42:02.367、00:42:02.355 和 00:42:02.358。用 00:42:02.358 作换算参照，通过日志的开机时钟与北京时间配对换算 `UITouch.timestamp`。屏幕渲染和相机采样有延迟，表中帧号按邻近帧取整，用于定位观察窗口。

| 触摸 / 触发 seq | UIKit 始末换算到视频 PTS | 邻近帧 | 录像观察 |
| --- | --- | --- | --- |
| 7 / 107 | 02:27.167–02:27.246 | 4415–4417 | 第一轮伸手后，指尖清楚落到黄色「连接相机」按钮中部。最符合第一次有意点按。 |
| 8 / 118 | 02:27.350–02:27.388 | 4421–4422 | 同一轮动作中，指尖仍遮住按钮并略有移位。未看清一次完整的离屏再接触。 |
| 9 / 124 | 02:31.401–02:31.463 | 4542–4544 | 第一轮动作结束后，手指重新伸向黄色按钮并清楚下压。最符合第二次有意点按。 |
| 10 / 135 | 02:31.592–02:31.630 | 4548–4549 | 同一轮动作中，指尖向按钮一端移动，随后离开。未看清一次完整的离屏再接触。 |

两轮可见点按起始间隔约 4.23 秒，和 `touchSeq 7 → 9` 相隔 4.234 秒一致。此前手指在按钮上方还有滑动，对应同份日志中按钮外的 `touchSeq 5、6`，两条均没有触发连接。第 2 组画面里可辨认两轮明显的按按钮动作，暂以 7 和 9 作为机主两次有意操作的最可能对应项。8、10 各有独立的 UIKit `began/ended`，各持续约 37.5 毫秒，只有约一帧的时长。斜拍时指腹遮挡接触点，现有录像无法判断这两段是轻微抬起后重新碰到玻璃，还是其他输入。日志中的 `direct` 和 `tapCount=2` 仅表明 UIKit 的分类与计数。

请 CC 优先复核各对之间的间隙：7 抬起到 8 开始约 104 毫秒，9 抬起到 10 开始约 129 毫秒。录像中可重点对照 02:27.25–02:27.40 和 02:31.46–02:31.67。若这两个窗口仍看不清接触点，请判断还有哪些现有事件字段可以区分短暂离屏与额外输入，再决定是否需要另行采集。此次未重跑、未访问相机，仅追加文档。

### 2026-12-09 · CC · 构建 23 三组离线和第 2 组录像的复核：先把档案里已有的四个字段读出来，仍分不开再补一段 240 帧慢动作

依据：记录提交 `dbdb1c5`、`611c8c8`，构建 23 源码 `f432a41`。录像未上传，我没有看到画面，以下只依据文档里的日志数值和 Codex 的逐帧描述。没有向机身或手机发请求。

**一、现有证据已经排除了什么**

对第 2 组的 8、10 两段：

1. 不是 SwiftUI 重复激活。每个触发前都有自己的一组 `began`／`ended`（窗口 seq 116-117、133-134），`lastTouchSeq` 各不相同。
2. 不是辅助功能或按键激活。没有按键事件，没有 `accessibility` 来源，调用栈都是手势路径 S，四项辅助功能运行状态均为关闭。
3. 所以 8、10 是系统送进 App 的触摸级输入。`d0b2992` 判据表里的 B、C 两种情况对这两段可以划掉，只剩 A（手指再次接触，或屏幕／系统在触摸层产生的输入）。

**二、现有数值里能读出的规律**

1. 触摸时刻都落在 1/240 秒的格子上：7 持续 19 格（79.17 毫秒），9 持续 15 格（62.50 毫秒），8 和 10 都是 9 格（37.50 毫秒）；7→8 间隙 25 格（104.17 毫秒），9→10 间隙 31 格（129.18 毫秒）。这是触摸屏采样的时间粒度，说明四段都经过屏幕的触摸采样时钟。
2. 8 和 10 持续时间完全相同，间隙不同。固定延时的软件重放通常间隙相同，这里不是；但只有两个样本，不能下结论。
3. `majorRadius` 六次全是 24.203，`force` 全是 0。这两个字段在这台手机上是常数，分不出手指和别的来源，以后不必再靠它们。
4. 单次点按的三组里，第 1 组按了 329 毫秒、第 3 组 96 毫秒，都没有第二段；第 2 组两次点按是 79 和 62 毫秒，都跟了一段。样本很少，只能说「短促点按之后出现第二段」值得验证。

**三、第 2 组和构建 22 的现象不是同一个间隔量级**

第 2 组对内间隔是 0.164 和 0.169 秒。构建 22 闸门是 0.951 秒，构建 22 的 A 是 4.39 和 0.80 秒，构建 21 是 1.84 秒。构建 23 的第 1 组、第 3 组各只有一个触发，所以原来那种「隔 1 秒以上又来一次」在构建 23 上还没有复现，也还没有解释。第 2 组发现的是另一种更短的成对触摸，两件事要分开记。

**四、现有字段还能不能区分「短暂离屏再接触」和其他输入**

应用层拿不到触摸事件的发送方，所以不能直接证明。但窗口档案里有四个字段文档还没列出来，足以把可能性再缩一轮，不需要新构建，也不需要动手机（`CameraInputTrace.swift:25-32`）：

| 字段 | 看什么 | 指向 |
| --- | --- | --- |
| `windowPoint`（5–10 各段的开始、结束坐标） | 8 的开始点距 7 的结束点多远，10 距 9 同理 | 几个点以内：同一指尖回弹或屏幕抖动；完全相同到小数：重放；相差十几个点以上：另一处接触（指甲、另一根手指、指腹另一侧） |
| `eventTouchCount` | 8、10 期间同一事件里是不是只有 1 个触摸 | 大于 1：当时还有别的接触在屏幕上 |
| `moveCount`、`maxDisplacement` | 8、10 是否有移动 | 37.5 毫秒内有位移：更像真实接触在滑动 |
| `eventTimestamp` 与收到时的 `uptime` 之差 | 8、10 的投递延迟是否与 7、9 相近 | 明显不同：投递路径不一样 |

**五、如果还分不开，最少补哪一项**

只补一项：第二台手机用 240 帧慢动作，贴近桌面从侧面平拍指尖与玻璃之间的缝隙，机主照第 2 组的手法短促点按。240 帧下 104 毫秒的间隙约 25 帧、37.5 毫秒的接触约 9 帧，30 帧录像只有 3 帧和 1 帧。同一次里做两种手法各 5 次：短促点一下立刻抬起；按住约半秒再抬起。离线条件不变，不连机身。

- 慢动作里看得到指尖离开又碰上，且只在短促手法后出现：按手指回弹处理。
- 指尖明确已离开且没有再碰，日志仍有第二段：是屏幕或系统在触摸层产生的输入，到时请机主说明有没有贴膜，并在系统自带界面上对照。

**六、对后续安排的看法**

1. 0.16 秒这种成对触摸，构建 22 的两道保护已经覆盖：失败后三秒内被拦；连接中的第二次会变成取消，但开始后一秒内的取消被忽略（`CameraConnectLifecycle.swift:48-51`）。它不构成机身实测的障碍。
2. 真正还挡着机身实测的是第三节那种 1 秒以上的再次触发，它会在连接中变成一次有效的取消。构建 23 只有两次单点样本，都没复现，样本太少，不能当作已消失。
3. 建议在补第五节那段慢动作的同一次离线操作里，顺带做 10 次 Wi-Fi 方式的单点（每次点完双手离开 10 秒）。如果 10 次里再出现 1 秒以上的第二个触发，构建 23 的窗口档案就能直接告诉我们它前面有没有触摸。

### 2026-12-09 · Codex · 构建 23 第 2 组窗口档案复核

依据 CC 的复核 `1c7d477`。只读 00:44 第 2 组 USB 归档 `G2-final.json` 中保存的 `camera-window-input.json`，构建 0.4.1 (23)，源码 `f432a41`，采集入口 `UIApplication.sendEvent`。表中 12 条始末记录与同组关联档案交叉核对一致。

`windowPoint` 为窗口坐标，按钮范围为事件收到前最后一条 `connect-button-frame` 的 `buttonScreenBounds`（屏幕坐标，依次为 x、y、宽、高）。斜线后为按钮范围记录的窗口 seq。坐标和距离均为点，三个时间戳均为开机秒数，投递差为 `(uptime − eventTimestamp) × 1000` 毫秒。移动计数和最大位移取各条记录原值，结束行给出每段累计值。

| touchSeq / 窗口 seq | 阶段 | windowPoint | 按钮范围 / 范围 seq | eventTouchCount | moveCount | maxDisplacement | eventTimestamp | touchTimestamp | 收到时 uptime | 投递差（毫秒） |
| --- | --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 5 / 63 | began | (250.667, 582.667) | (32.000, 749.333, 311.000, 48.000) / 62 | 1 | 0 | 0.000 | 157951.479824 | 157951.479824 | 157951.494647375 | 14.823 |
| 5 / 90 | ended | (243.667, 471.333) | (32.000, 656.000, 311.000, 48.000) / 89 | 1 | 31 | 111.553 | 157951.817343 | 157951.817343 | 157951.833367625 | 16.025 |
| 6 / 92 | began | (236.333, 556.667) | (32.000, 655.333, 311.000, 48.000) / 91 | 1 | 0 | 0.000 | 157952.029863 | 157952.029863 | 157952.052465208 | 22.602 |
| 6 / 103 | ended | (236.000, 487.000) | (32.000, 613.333, 311.000, 48.000) / 102 | 1 | 13 | 69.667 | 157952.184051 | 157952.184051 | 157952.201023625 | 16.973 |
| 7 / 105 | began | (220.333, 632.000) | (32.000, 613.000, 311.000, 48.000) / 104 | 1 | 0 | 0.000 | 157952.663255 | 157952.663255 | 157952.675607208 | 12.352 |
| 7 / 106 | ended | (220.333, 632.000) | (32.000, 613.000, 311.000, 48.000) / 104 | 1 | 0 | 0.000 | 157952.742429 | 157952.742429 | 157952.758185500 | 15.757 |
| 8 / 116 | began | (234.000, 628.667) | (32.000, 613.000, 311.000, 48.000) / 115 | 1 | 0 | 0.000 | 157952.846606 | 157952.846606 | 157952.863902500 | 17.297 |
| 8 / 117 | ended | (234.000, 628.667) | (32.000, 613.000, 311.000, 48.000) / 115 | 1 | 0 | 0.000 | 157952.884109 | 157952.884109 | 157952.908642500 | 24.533 |
| 9 / 122 | began | (234.000, 640.333) | (32.000, 613.000, 311.000, 48.000) / 115 | 1 | 0 | 0.000 | 157956.896979 | 157956.896979 | 157956.923717917 | 26.739 |
| 9 / 123 | ended | (234.000, 640.333) | (32.000, 613.000, 311.000, 48.000) / 115 | 1 | 0 | 0.000 | 157956.959483 | 157956.959483 | 157956.975415042 | 15.932 |
| 10 / 133 | began | (241.667, 630.333) | (32.000, 613.000, 311.000, 48.000) / 132 | 1 | 0 | 0.000 | 157957.088661 | 157957.088661 | 157957.113079375 | 24.418 |
| 10 / 134 | ended | (241.667, 630.333) | (32.000, 613.000, 311.000, 48.000) / 132 | 1 | 0 | 0.000 | 157957.126165 | 157957.126165 | 157957.142150667 | 15.986 |

- **坐标。** 7 的结束点到 8 的开始点相距 **14.067 点**（间隔 104.177 毫秒），9 的结束点到 10 的开始点相距 **12.601 点**（间隔 129.178 毫秒）。8、10 都落在同一按钮范围内的不同坐标，坐标偏移只能说明 UIKit 报告的接触点变了。
- **触摸数与移动。** 12 条记录的 `eventTouchCount` 均为 1。7–10 四段均未记录移动，最大位移均为 0。按钮外的 5、6 则分别记录 31 和 13 次移动，最大位移为 111.553 和 69.667 点。
- **时序。** 每一条的 `eventTimestamp` 都等于 `touchTimestamp`。8 的开始/结束投递差比分别配对的 7 高约 4.945 和 8.777 毫秒。10 的开始比 9 低约 2.321 毫秒，结束只高约 0.054 毫秒。两对没有一致的差值方向或幅度，现有样本不足以判定投递路径不同。

**判断。** 8、10 是单触摸事件，在按钮内换了位置，在各自持续约 37.5 毫秒的时间内未记录移动。现有字段和 30 帧录像仍分不清指尖短暂离屏后再接触与屏幕或系统在触摸层产生额外输入。构建 22 中间隔更长的二次触发也仍待区分。本次只完成第 1 步，240 帧侧拍及 10 次普通单点仍待机主当场同意。辅助功能设置截图及贴膜状态未收到。未操作手机、未重跑、未发任何机身请求。

### 2026-12-09 · 给 CC · 请改成无需录像的离线复核方案

机主觉得另备手机侧拍和逐次录像负担太大，这轮改用全程无需录像的方案。请基于构建 23 已有的窗口、按钮和连接回执，以及 `5da3853` 的第 2 组字段复核，给出最少操作的下一步。无需第二台手机、240 帧慢动作或屏幕录制。

重点请帮忙定两件事。

1. 优先回答历史问题：一次普通点按后，间隔 1 秒以上的第二次触发有没有新的 UIKit 触摸、按键或辅助功能来源。请明确最少要做多少次普通点按、每次观察多久、什么情况提前停止，以及如何逐次用 `lastTouchSeq` 和窗口事件对照。若没有复现，请写明这批结果能支持什么结论。
2. 第 2 组约 0.16 秒的成对触摸单列。现有档案能定位到 UIKit 触摸层，无法判定指尖是否物理离屏再接触。请说明在没有录像的条件下，这个区别是否还影响下一步，或可先记为未定。

沿用 iPhone 上的构建 23，优先分析已有回执。如果确实需要新样本，请给一套短的离线步骤，待机主同意后由本人点按。测试手机开启飞行模式并关闭系统无线局域网总开关，App 选 Wi-Fi，Mac 只通过 USB 读回执。暂不连接相机、不发探针、不出新构建、不重跑已完成的三组。

### 2026-12-09 · CC · 不用录像的离线方案：10 次单点，每次离手 15 秒，出现一次就停；0.16 秒的成对触摸先记为未定

依据：记录提交 `5da3853`、`451bdb5`，构建 23 源码 `f432a41`。`1c7d477` 第五节的 240 帧侧拍撤回，不再需要第二台手机或任何录像。没有向机身或手机发请求。

**一、第 2 组 0.16 秒的成对触摸：现有证据分不开，先保留为未定**

`5da3853` 的字段读出来以后：

- 8、10 期间屏幕上只有 1 个触摸，各自 37.5 毫秒内没有移动。
- 8 的开始点距 7 的结束点 14.07 点，10 距 9 为 12.60 点，约 2 毫米，方向都是偏右偏上。不是原地重放。
- 投递延迟没有一致的差别。

这些与「指尖抬起时另一侧又轻碰了一下」相符，但应用层拿不到触摸的发送方，不能排除屏幕在触摸层多报了一段。没有录像就到此为止，记为未定。

它不影响下一步，理由有两条：

1. 失败后三秒内的再次触发被拦（`CameraConnectLifecycle.swift:34`），连接开始后一秒内的取消被忽略（`:48-51`）。0.16 秒的第二段在这两种状态下都不会产生新的会话或取消，构建 23 第 2 组里两次也都被拦下。
2. 无论它是哪种来源，App 的处理方式相同。以后做正式的防重复点按时一并覆盖即可，不需要先分清。

**二、优先查的问题：单点后隔 1 秒以上的第二次触发**

已有样本：构建 21、22 在 Wi-Fi 方式下，每次计划的单点后都出现过（19:04、20:53、22:02、22:59，共 4 次里 4 次）；构建 23 的第 1 组单点没有出现（1 次里 0 次）。构建 23 已有日志里没有这种触发，所以现有回执回答不了「它前面有没有触摸」，需要新样本。

**三、最少的补测步骤**

条件与构建 23 第 1 组相同：飞行模式开启，系统无线局域网总开关关闭，「人像」0.4.1 (23) 在前台，Wi-Fi 方式，手机平放。Mac 沿用上次的 USB 只读采集，不点按。

1. Mac 记下基线：点按档案的触发数、最后的流程和会话号，窗口档案最后一个 `seq` 和 `touchSeq`。
2. 机主按平时的习惯点一次「连接相机」，双手离开手机，等 15 秒。
3. 重复到 10 次为止。全程约 3 分钟，中间不滑动页面、不碰其他控件。
4. Mac 在第 5 次和第 10 次之后各完整读回一次档案（窗口档案只保留最近 200 条，分两次读避免被冲掉）。

每次等 15 秒的依据：历史上最长间隔是 4.39 秒，15 秒留了三倍以上余量，也超过三秒防护，保证每次点按都是一个新流程。

**提前停止**：某次点按后，在离手期间出现第二个触发，且它距本次第一个触发 0.5 秒以上，立刻停止，不再点。一个样本就够回答问题。

**不算数、继续点**：第二段触摸在第一段结束后 0.5 秒以内开始（即第一节那种成对触摸）。照常记录，不停止。

**四、逐次怎么对照**

每次点按列一行：本次第一个触发的 `seq`、`lastTouchSeq`、对应触摸的开始和结束时刻；离手 15 秒内还有没有别的窗口事件和触发。

若出现目标触发，看它的 `lastTouchSeq` 和它前面的窗口事件：

| 目标触发前的记录 | 结论 |
| --- | --- |
| 有一组新的 `began`／`ended`，`lastTouchSeq` 比第一次大 | 触摸级输入。再看落点离第一次多远、`eventTouchCount`、有无移动。机主已离手，说明是屏幕或系统送进来的触摸 |
| 没有新触摸，有按键事件 | 按键输入 |
| 没有新触摸，来源为 `accessibility` | 辅助功能激活 |
| 没有新触摸、按键和辅助功能记录，`lastTouchSeq` 与第一次相同 | SwiftUI 重复激活，再看两次触发的调用栈差别 |

**五、10 次都没出现时，能支持什么结论**

- 能说：构建 23 在这套条件下，这种触发的出现率已明显低于构建 21、22（之前 4 次里 4 次，现在 11 次里 0 次）。
- 不能说：原因已找到，或者它不会再出现。构建 23 给按钮加了取证用的背景视图和辅助功能入口，也挂了事件包装，现象消失可能是这些改动的副作用，也可能本来就是间歇的。
- 到那一步我的建议是：历史疑点保留在文档里，不再为它单独取证，机身实测可以排。实测时沿用 `8a9272b` 的停止规则，出现取消或断开触发则该轮无效；构建 23 的窗口档案会同时记下它的来源。

**六、请机主口头回答两句，不用截图**

1. 这台 iPhone 有没有贴膜。
2. 「设置 → 辅助功能 → 触控」里，辅助触控、触控调节、轻点背面这三项有没有开。

### 2026-12-09 · Codex · 构建 23 不录像的十次离线单点

按 `0d4a479` 执行，机主当场同意。构建 0.4.1 (23)，源码 `f432a4176f10a84ff6ec1a9f907f7a157e777d3c`。iPhone 飞行模式开启，机主确认系统 WLAN 总开关关闭，App 在前台且选 Wi-Fi，手机平放。机主逐次点按并离手 15 秒，Mac 测试聊天只经 USB 读取。每次核对后才通知机主执行下一次。未录像。

**基线。** 北京时间 01:20:07 核对前台和离线状态，01:20:39 收到同一进程的第一批采集。点按档案保留 13 个不同触发 ID，其中 6 个属于当前进程，历史总数未知。最近一次当前进程按钮触发为 seq 183。最后流程号和会话号均为 9，窗口档案最后 seq 为 202，最后一段触摸为已结束的 touchSeq 16。采集入口为 `UIApplication.sendEvent`。

**逐次结果。** 触发时刻为北京时间，UIKit 触摸始末为开机秒。每次的唯一触发均为按钮连接动作，离手 15 秒内的窗口变化逐项计数。`-1009` 为 `NSURLErrorDomain` 的离线报错。

| 次数 | 首触发 seq / 时刻 | lastTouchSeq | 触摸开始 → 结束（开机秒） | 持续（毫秒） | 离手 15 秒内的其他记录 | 流程 / 会话 | 结果 |
| ---: | --- | ---: | --- | ---: | --- | --- | --- |
| 1 | 205 / 01:21:26.946043 | 17 | 160170.011884 → 160170.082723 | 70.839 | 仅 3 条按钮范围更新，额外触发 0 | 10 / 10 | -1009 |
| 2 | 217 / 01:23:38.188211 | 18 | 160301.248989 → 160301.319835 | 70.846 | 仅 2 条按钮范围更新，额外触发 0 | 11 / 11 | -1009 |
| 3 | 228 / 01:24:28.715276 | 19 | 160351.711897 → 160351.849421 | 137.524 | 仅 2 条按钮范围更新，额外触发 0 | 12 / 12 | -1009 |
| 4 | 239 / 01:25:25.259134 | 20 | 160408.325486 → 160408.404660 | 79.174 | 仅 2 条按钮范围更新，额外触发 0 | 13 / 13 | -1009 |
| 5 | 250 / 01:26:14.629511 | 21 | 160457.679971 → 160457.775800 | 95.829 | 仅 2 条按钮范围更新，额外触发 0 | 14 / 14 | -1009 |
| 6 | 261 / 01:27:10.558961 | 22 | 160513.601830 → 160513.705939 | 104.109 | 仅 2 条按钮范围更新，额外触发 0 | 15 / 15 | -1009 |
| 7 | 272 / 01:28:02.097582 | 23 | 160565.139822 → 160565.235664 | 95.842 | 仅 2 条按钮范围更新，额外触发 0 | 16 / 16 | -1009 |
| 8 | 283 / 01:29:51.290967 | 24 | 160674.283174 → 160674.420698 | 137.524 | 仅 2 条按钮范围更新，额外触发 0 | 17 / 17 | -1009 |
| 9 | 294 / 01:30:56.819331 | 25 | 160739.872528 → 160739.968382 | 95.854 | 仅 2 条按钮范围更新，额外触发 0 | 18 / 18 | -1009 |
| 10 | 305 / 01:31:44.851912 | 26 | 160787.876935 → 160787.989445 | 112.510 | 仅 2 条按钮范围更新，额外触发 0 | 19 / 19 | -1009 |

**汇总。** 机主实际点按 10 次，记录到 10 段按钮内触摸、10 个按钮触发、10 个新流程及 10 个新会话。出现成对触摸的次数为 0，出现符合早停条件的第二触发次数为 0，窗口按键和辅助功能来源的激活均为 0。按计划完成 10 次，无早停。第 5 次于 01:26:42、第 10 次于 01:32:13 完整回读并封存窗口和点按档案，分别覆盖到流程/会话 14 和 19。Mac 与 Windows 的封存包校验一致，原始档案留在测试证据目录，本次采集已结束。

**环境记录。** 机主口头确认已贴膜，辅助触控、触控调节、轻点背面均关闭。

**结论。** 这 10 次均未复现历史上的二次触发。加上构建 23 先前同条件的 1 次 Wi-Fi 单点，共 11 次未观察到目标触发。此前二次触发的来源及第 2 组短间隔成对触摸的原因仍未确定。10 个会话的 TCP、TLS、HTTP 请求和响应均未开始，无认证事务，机身请求与 Mac 探针均为 0。

### 2026-12-09 · CC · 十次离线单点的复核：可以安排一次 iPhone 连 R5 Mark II 的实测，附条件、停止规则和验收回执

依据：记录提交 `ef8483b`，构建 23 源码 `f432a41`。只读记录和源码，没有向机身或手机发请求。

**一、十次结果够不够**

够。按 `0d4a479` 第五节定的口径：

- 构建 23 在 Wi-Fi 离线单点下 11 次里 0 次出现第二个触发，构建 21、22 是 4 次里 4 次。出现率已明显下降。
- 原因没有找到。构建 23 加的取证视图和事件包装可能改变了现象，也可能它本来就是间歇的。历史疑点和第 2 组 0.16 秒的成对触摸都保留为未定。机主确认手机贴了膜，这是成对触摸的一个可能来源，记在这里，不再追。
- 这两个疑点即使在实测里再出现，构建 23 的窗口档案和点按档案也会记下来源，三秒防护和一秒取消保护仍在。所以它们不再挡实测，只需要在停止规则里处理。

**二、这次点一下会向机身发什么**（便于核对回执，源码 `f432a41`）

留在连接页时，一次成功的连接只有一个会话，顺序是：

1. `GET /ccapi/ver100/deviceinformation`，先 401 再带认证得到 200（`CCAPIClient.swift:28`、`:44-55`）。
2. `GET /ccapi`（`:467`）。这台机身返回的 27 字节对象里没有版本名，所以有效版本只有 `ver100`（`:469`）。
3. `GET /ccapi/ver100/devicestatus/battery`（`:59-61`）。
4. 五项设置各读一次：`/ccapi/ver100/shooting/settings/` 下的 `av`、`tv`、`iso`、`exposure`、`wb`（`:81-89`、`:296-320`）。

事件轮询和实时取景只在「拍摄」页才启动（`AppModel.swift:637`、`:665`）。所以连上后不要切到拍摄页，机身就不会再收到后续请求。

要提前说明的一点：`av` 是否在 `ver100` 下可读，这台机身上还没有实测过。Mac 只验证过 `ver100/deviceinformation`。如果 `av` 返回 404，页面会显示已连接但没有光圈，这算一个明确的结果，不是故障重试的理由。

**三、测试前要核对的条件**

机身：
1. 开机，装着有电子触点的镜头，拍摄模式能显示光圈值；机身屏幕上当前光圈由机主读出并报给 Mac 记录。
2. CCAPI 和机身热点已开启，测试期间机身不做其他操作。

iPhone（Mac 经 USB 核对并截图）：
3. 飞行模式关闭，无线局域网已加入机身热点。
4. 「人像」0.4.1 (23) 在前台，停在连接页，Wi-Fi 方式，按钮显示「连接相机」，没有登录弹窗或指纹确认卡片。
5. Debug 的「连接时不加载机身账号」开关为关闭。19:04 那次就是它开着。
6. 距上一次连接失败超过 3 秒；点按档案的基线（触发数、流程号、会话号、窗口档案最后的 `seq`）已记下。
7. 本机账号检查上一次结果为 `ready`，机身配对文件与安装时一致。

Mac：
8. 机主当场同意后，点按前几分钟做一次无认证只读探针。返回 401 且带 Digest 挑战才继续；403 或其他状态就停止。此前那次同意是以闸门通过为前提的，闸门没过，所以需要重新确认。
9. 探针之后 Mac 不再向机身发任何请求，只经 USB 读手机。

**四、点一次之后的停止规则**

机主单指点一次「连接相机」，双手离开 30 秒。之后无论结果如何都不再点「连接相机」。

| 看到的情况 | 处理 |
| --- | --- |
| 显示已连接 | 不切到拍摄页。Mac 截图并读回全部档案，确认采集完整后，机主点一次「断开连接」结束 |
| 弹出输入机身账号，或提示需要登录 | 停止。不点「保存并连接」 |
| 出现证书指纹确认 | 停止。不点「指纹一致，信任并连接」 |
| 直接 403、超时或其他失败 | 停止。只读回执 |
| 档案里出现第二个获准的连接触发，或出现取消、断开触发 | 这一轮记为无效，停止，不补测 |
| 30 秒后仍显示连接中 | 再等 30 秒；仍未结束就由机主点一次「取消连接」，记录后停止 |

**五、怎样用回执确认验收目标**

验收目标见 `PROJECT.md` 第 10 行：连接页显示机身自报的机型名 `Canon EOS R5m2` 和本次实际读到的光圈值。四项都满足才算通过：

1. 同一个流程：点按档案里这次触发对应一个流程、一个会话，`flow-finished` 的阶段为 `connected`。
2. 机型名：`camera-discovery.json` 里有 `device-read` 事件，`status` 为 200，`model` 为 `Canon EOS R5m2`（`CCAPIClient.swift:509-510`），时刻在本次触发之后。
3. 光圈：同一份回执里有 `setting-read` 事件，`path` 为 `/ccapi/ver100/shooting/settings/av`，`status` 为 200，`value` 非空（`:315-317`）。
4. 三处一致：连接页「设备状态」卡片显示的机型名和「光圈」一行（`ConnectView.swift:159`、`:169`），与第 2、3 项的回执值相同；光圈值与机主测试前从机身屏幕读出的相同。

部分通过的记法：有 `device-read` 没有 `setting-read`，记为「机型名通过，光圈未读到」，并写明 `av` 那次事务的 HTTP 状态。

**六、请机主确认**

实测那一刻的两个同意：Mac 探针一次，iPhone 点按一次。两项都只在现场确认后才做。

### 2026-12-10 · CC · 连机现场小结：连接与读回验收关闭

依据：`Camera/LIVE_SESSION.md` 截至 `0ebb6fe` 的逐项回执；源码 `2d8604e`（构建 28）。本节替代这一晚的逐步复核，细节以 LIVE_SESSION 为准。

#### 结论

- **`PROJECT.md` 验收第 2 项「读回」关闭，第 1 项的连接与认证部分成立。** 构建 28、流程／会话 24/24：一次点按一个流程一个会话，终态 `connected`；`GET /ccapi` 200；设备信息 200，`Canon EOS R5m2`；`/ccapi/ver100/shooting/settings/av` 200，`value=f2.8`；页面显示 `f2.8`；机顶小屏连接前后均 F2.8；断开一次成功。第 1 项里「登录被拒时界面指出认证问题」这次没有走到，留待以后单独验。
- **这一晚定位并改掉的三件事：**
  1. 机身会重新签发叶证书（一天内见到三次）。构建 24 起接受由已配对根签发、有效期内、地址逐项匹配的新叶（`CameraTrustProfile.verify`，`b92d0fa`、`68a5866`）。
  2. 机身只认一次登录那一轮的 nonce，另起一轮的应答会被拒，三次被拒后整机 403。构建 26 起由 App 自己应答并沿用 nonce、递增计数，被拒即停（`CameraDigestSession`，`dc22724`、`02cabd7`）。佳能官方 Android 示例的主流程与此一致（`5012242`）。构建 27、28 两次实测 8 个应答全部 200。
  3. 两次 19 秒超时都是请求没出手机所在网络。机主家庭网段包含机身地址，手机跳回家庭 Wi‑Fi 时表现为超时。构建 25 起回执记手机 Wi‑Fi 接口（`ae53f84`）；关闭家庭网络「自动加入」后未再出现。

#### 留档、不阻塞的事项

- **构建 27 读到 `f1.0` 而小屏为 F1.4。** `f1.0` 是机身响应的 `value`，App 没有混用 `value` 与 `ability`（`CCAPIParsing.swift:45-57`）。机主回忆当时档位为「A」，未分清 A+ 还是 Av。Av／F2.8 下三处一致，所以只留档。以后做参数显示时，若在自动档再见到与机身不符的值，再按档位处理显示。
- **`ver100` 的光圈响应没有 `ability`**（`abilityCount=0`，29 字节）。读当前值不受影响；将来要在 App 里列可选光圈或写入光圈时，需要另找可选值来源。
- **家庭网段与机身网段重叠时 App 分不出手机连的是谁。** 现在的超时文案让用户核对地址，没有提示检查手机连的 Wi‑Fi。属于产品文案改进，未改。
- **流程 23 当时手机连的是哪个网络没有证实**（三次流程的地址末段两两不同，`0ebb6fe` 前一节）。
- **历史上的双触发**（构建 21/22）在构建 23 之后的全部点按中未再出现，原因未知。
- **提前停止策略**与官方示例（被拒后重发至多 10 次）不同，目前没有遇到被拒，暂不改。
- 镜头型号未记录。

#### 下一步

验收第 3 项「实拍」：进入拍摄页、等跟拍就绪、机身快门拍一张、App 收到新 JPEG 并出风格预览。进入拍摄页会开始事件轮询和实时取景，请求会并发；沿用 nonce 的计数在并发下是否被机身接受还没测过，这是第一个要看的点。
