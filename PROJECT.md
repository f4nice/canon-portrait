# 易摄影

易摄影是一款面向佳能 EOS R5 Mark II 的 iPhone 人像拍摄助手。用户用机身快门拍照，App 在前台接收新 JPEG，根据拍摄情况和目标风格分析照片，并在机身允许时调整下一张的曝光补偿或白平衡。闪光灯由摄影者决定，App 给出建议。

## 当前目标与真机验收

让「人像」在项目机主的 iPhone 上完成一次 R5 Mark II 实拍。用户在 App 里连接机身、查看拍摄参数，用机身快门拍一张，手机自动显示同一张照片和风格预览，并能把选中的效果另存到相册。

1. **连接。** iPhone 在机身所在网络上冷启动 App，用机身当前 CCAPI 地址完成 HTTPS 连接和机身用户认证。需要首次配对或更新机身证书时，在明确核验机身身份后由用户确认。登录被拒时，界面指出认证问题并提供录入或更新机身账号的入口。
2. **读回。** 同一次连接中，`GET /ccapi` 返回 200，成功读取设备信息和当前光圈。连接页显示机身自报的机型名 `Canon EOS R5m2`（2026-12-08 实测 `productname`，App 原样显示）和本次实际读到的光圈值。
3. **实拍。** 进入拍摄模式并等到跟拍就绪，用机身快门拍一张 JPEG 或 RAW+JPEG。App 自动接收这次快门产生的新 JPEG，显示原片及至少一张可切换的风格预览。记录从按快门到首个风格预览的真机耗时。
4. **保存与重连。** 把选好的风格按原图分辨率新增到相册，保留原图。重启 App 后，用已确认的机身配对和保存的登录重新读到型号与光圈。

在「Mac App 测试」聊天按完整提交号归档 iPhone 的连接事件、型号/光圈截图、实拍预览和导出尺寸。当前首先解决设备信息接口的 CCAPI 认证。构建 17 已通过机身证书校验，iPhone 的 CCAPI 入口返回过 200，设备信息接口仍返回 401。实拍、预览、保存与重连留待认证通过后验收。

## 开发约定

**从 2026-12-06 起，直接在相机服务器的 `/srv/yi-photography` 修改代码、文档和创建提交。** 项目账户为普通用户 `debian`。Windows 用于建立连接和必要的 Git 传输。Mac 负责 Xcode 构建和 iPhone 测试。

开发分支为 `cursor/ios-mvp-f0a4`，对应 [PR #2](https://github.com/f4nice/canon-portrait/pull/2)。开始工作时在服务器运行以下命令核对分支和已有改动。

```sh
cd /srv/yi-photography
git status --short --branch
git fetch origin
git log --oneline --left-right HEAD...origin/cursor/ios-mvp-f0a4
```

在服务器检查差异、测试并提交，再将该提交快进同步到 GitHub。若通过已登录的工作站推送，只传递服务器的 Git 提交对象。同步后用 `git ls-remote origin refs/heads/cursor/ios-mvp-f0a4` 核对服务器的完整 HEAD。合并由项目所有者决定。

## 组件

| 路径 | 用途 |
| --- | --- |
| `Camera/PortraitCamera.xcodeproj` | 在 Mac 用 Xcode 16 或更高版本打开。App 支持 iOS 17 或更高版本。 |
| `Camera/PortraitCamera/` | SwiftUI 界面、Wi-Fi CCAPI、USB、照片分析与本地风格预览。 |
| `Camera/Tools/` | 模拟相机、Swift 回归检查和构建脚本。 |
| `Services/style_service/` | Python 风格服务、引擎适配器、测试和 CPU 部署配置。[部署说明](Services/style_service/DEPLOY.md) |
| `Services/style_service/THIRD_PARTY/` | 引擎来源、固定版本和权重许可说明。 |

拍摄模式处理进入模式后收到的新 JPEG。浏览模式可以导入相册照片、对比原片和本地风格预览。离开拍摄模式会停止跟拍和自动调参。

## 风格服务

| 引擎 | 用途 | 实现边界 |
| --- | --- | --- |
| Irodori | 可解释的参数调色及参考图整体色彩匹配 | 使用参数管线与有限提示词规则，未加载其训练权重。 |
| CLIPtone | 根据英文调色提示生成预览 | 适配器权重的商业分发许可仍待确认，目前用于私有原型。 |
| SigLIP | 将原片和预设的英文风格描述比较并排序 | 输出原始相似度分数。准确率仍需用授权样片验证。 |

仓库保存代码、依赖清单、准备脚本和测试。权重由部署脚本单独准备，原片、令牌和运行环境保存在仓库外。服务的 `/health` 用于检查在线状态，`/v1/capabilities` 返回引擎状态，`/v1/process` 处理实际请求。

## 验证与交接

- 在「Mac App 测试」聊天按项目与完整提交号验证 iOS。在 Mac 的仓库根运行 `bash Camera/Tools/check.sh`。另外记录模拟器交互和 iPhone 连 R5 Mark II 的实机结果。
- 服务端准备依赖后，在仓库根运行 `python -m unittest discover -s Services/style_service/tests`。准备好固定权重后，运行 `STYLE_SERVER_REAL_TEST=1 python -m unittest Services.style_service.tests.test_server.RealServerIntegrationTests` 验证三引擎处理。
- 迁移基线为 `a077cfc688aeb7bea3167cfb3785d06243c04c66`。迁入的 70 个项目文件已在服务器逐个通过 SHA-256 校验。
- VM 104 配置为 4 vCPU、16 GiB 内存和 500 GiB 虚拟磁盘。迁入时 Debian 根文件系统约 39 GiB。
- 迁入时有深色拍摄界面、服务端三种引擎适配代码和 iOS 服务客户端。浏览页的模型操作入口、服务器的权重和常驻服务当时尚未就绪。
- 当前阶段为自用 iPhone 测试。全尺寸导出和系统分享从浏览模式验收；TestFlight 与 App Store 发布单独准备。

## iPhone 跟拍测试 · 0.4.0（构建 10）

4 核、16 GiB 的相机服务器运行 Irodori、CLIPtone 和 SigLIP。手机通过配对的局域网 TLS 入口访问。风格客户端使用 Network.framework 建立 TLS 1.2 或更高版本的连接，只向通过配对证书、有效期与主机身份校验的服务器发送请求。测试 Mac 将配置临时放入 App 容器的 `Library/Caches/style-device.json`。App 写入设备钥匙串后移除临时文件。令牌和 TLS 私钥在源码与安装包之外管理。

USB 连接机身时，iPhone 同时连接能访问服务器的 Wi-Fi。使用 CCAPI 时，相机、手机和服务器需要可互通。在拍摄模式开启跟拍和服务器预览，机身选 JPEG 或 RAW+JPEG。App 将最长边 1280 像素的预览发往服务，显示调色结果与 SigLIP 对原图的首选风格。自动调参保留独立开关。

拍摄模式把本张原图和已完成的 CLIPtone、Irodori 预览放在大图下方，用保留完整构图的同图缩略图切换。SigLIP 给出原图风格判断。浏览模式从相册选择照片后先显示原图，用配对服务器的 SigLIP 判断原图风格，再从同图缩略图选择 CLIPtone、Irodori 或本地预设。换照片或应用新目标时重新分析，服务不可达时可以重试或继续使用本地预设。拍摄页的「服务器与计时」默认收起，展开即可检查连接、启动计时靶和读取首帧耗时。计时在面板收起时也会记录。

手机使用单调时钟统计新增 JPEG 通知到下载、本地首帧和服务器风格首帧的时间，以及服务器请求往返。首帧按可见画面的刷新回调估计。拍摄页可显示每 0.1 秒刷新的计时方码。用真实相机拍摄整个方码，App 识别同一会话的屏幕时间，估算曝光到本地或风格首帧。机械按键到曝光的前段需外部录像核对。App 快门另记等待窗口内单张照片的点击时间。设备缓存保留最近一次连接与首帧计时摘要。

浏览模式的「保存到相册」新增一张照片，「分享」打开系统分享面板。选原图时使用导入文件的原始字节；本地预设在手机按原片尺寸重新渲染；服务器预设通过配对 HTTPS 把全尺寸 sRGB JPEG 与本次预览输入发往 /v1/export，按整张图的调色参数逐条带处理。位图按源文件的显示方向校验尺寸。风格成片格式为 JPEG，服务器接收最多 128 MiB、128 百万像素的全尺寸输入。 分享结束后即清理临时文件；在分享期间强制退出时，下次冷启动清理上次的导出目录。

拍摄模式收到机身新增 JPEG 后，可在取景照片下选择原图、CLIPtone 或 Irodori，直接保存到相册或系统分享。点导出时固定该张原片、所选效果及生成预览时的参数，即使随后又拍一张，也会导出点选时的照片。另存文件名包含机身文件名和效果。原图直接复制；风格成片按原图显示尺寸导出。关闭服务器预览时仍可另存原图。
