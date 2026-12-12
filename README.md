# 翎签 · SwiftPlume

**翎签（SwiftPlume）** 是一套端云协同的 iOS 自签名与私有 OTA 分发套件，包含 **iOS 原生签名客户端 (`ios/`)** 与 **Web 在线重签分发站 (`web/`)** 两大部分，无需依赖任何第三方公共签名平台即可实现“网页一键安装签名器 → 手机本地离线重签任意 IPA → 自有 HTTPS 域名一键桌面安装”的完整闭环。

---

## 界面预览

### iOS 客户端

| 证书 | 签名 | 已签应用 |
| :---: | :---: | :---: |
| <img src="docs/screenshots/certificates.png" alt="证书首页" width="240"> | <img src="docs/screenshots/sign.png" alt="签名首页" width="240"> | <img src="docs/screenshots/signed-apps.png" alt="已签应用首页" width="240"> |

| 定位 | 设置 |
| :---: | :---: |
| <img src="docs/screenshots/location.png" alt="定位首页" width="240"> | <img src="docs/screenshots/settings.png" alt="设置首页" width="240"> |

### [Web 在线签名分发站](https://plume.itimes.dev/)

![Web 在线签名分发站首页](docs/screenshots/website.png)

---

## 核心特性

- **GitHub Release 最新母包自动同步与无感替换**：Web 服务端内置 Release 巡检引擎（基于 HTTP `ETag` 条件请求与 `SHA-256` 摘要校验），每当仓库发布新版本（如 `v1.0.2`），服务器自动拉取最新未签名 IPA、原子替换掉旧版本（如 `v1.0.1`）并清理旧包残留，始终仅保留唯一最新版本供用户在线重签。
- **网页端现场重签安装母包（默认随包预置证书，免二次导入）**：用户在 iPhone Safari 上传自有 `.p12` 与 `.mobileprovision` 证书，服务端不仅用 `zsign` 现场重签母包，还会默认以 `AES-256-GCM` 将该证书及当前 HTTPS 域名加密预置进 `.app` Bundle 一起签名；安装后首次打开 App 即自动解密存入系统 Keychain 并设为默认激活证书，无需在手机端重复导入。
- **液态玻璃（Liquid Glass）+ 明暗切换 + iPhone Duo & iPad 全尺寸适配**：最低支持 **iOS / iPadOS 18.0**；支持全局跟随系统 / 浅色 / 深色一键切换；在 iOS / iPadOS 26+ 调用系统原生 `.glassEffect` 与 `GlassEffectContainer` 光学透镜材质（18.x 自动降级多层高光折射玻璃）；采用 `sidebarAdaptable`、三级视口断点（Slide Over / 双栏分屏 / 13" iPad Pro 三列矩阵）、跨应用分屏拖拽导入导出（Drag & Drop）、触控板指针悬停吸附及妙控键盘快捷键（`⌘1~4` / `⌘I` / `⌘O` / `⌘↩`）全面适配 **iPhone、iPhone Duo 与全系 iPad**。
- **双源证书有效期追踪与预警**：iOS 客户端同时解析 `.p12`（OpenSSL X.509 `NotAfter`）与 `.mobileprovision`（`ExpirationDate`），自动取较早时间作为基准进行分钟级实时倒计时，并在到期前 **7 天 / 3 天 / 1 天** 发送本地通知提醒。
- **硬件级凭据隔离与阅后即焚**：
  - iOS 端将 `.p12` 密码加密存储于系统 **Keychain**，本地 JSON 索引零明文密码。
  - Web 端对上传的 `.p12` 与 `.mobileprovision` 在重签结束瞬间立即从磁盘物理抹除；临时签名产物 15 分钟自动销毁。
- **全功能端侧 IPA 重签名**：内置裁剪适配 iOS 沙盒的 `zhlynn/zsign`（C++17）与多架构静态 `OpenSSL 3.6.5`（含 `legacy` 算法支持），配合 `ZIPFoundation` 流式解包打包，支持修改应用名称、Bundle ID、版本号、清理 `Watch` / `PlugIns` 扩展组件及注入 `.dylib` 动态库。
- **免上传本机回环极速安装**：App 内重签完成的 IPA 无需上传服务器，直接由内置 `Network.framework` 回环服务在手机本地 `127.0.0.1` 流式分发，服务端仅动态返回不到 `1 KB` 的标准 `manifest.plist` 清单即可秒级拉起系统桌面安装，零服务器带宽与磁盘消耗，也无需配置任何中转密钥。
- **虚拟定位**支持翎签内置 VPN 和外部 LocalDevVPN。iOS 27+ 可在本机配对，iOS 18~26 可导入 iloader 配对文件。翎签通过 [idevice](https://github.com/jkcoxson/idevice)（MIT）连接系统 RemotePairing 开发者服务，自动下载并挂载开发者镜像（26.4+ 走 Cryptex）。支持地图点选、地点搜索、经纬度输入（WGS-84、GCJ-02、BD-09 自动换算）、收藏与最近、一键还原真实 GPS。设备重启后需重新应用。
- **App 内自动检查与一键原地覆盖更新**：启动或回到前台自动检查公开 GitHub Releases 最新版本，发现新版本后弹窗提醒并在「设置」显示红点；点击「立即原地更新」自动下载最新母包、使用本地当前证书并保持相同 Bundle ID 端侧重签，再通过本机回环拉起系统覆盖安装，无需卸载、零数据丢失。

---

## 系统架构流程

```mermaid
flowchart TD
    Safari["iPhone Safari 浏览器"] -->|1. 上传 p12 + mobileprovision + 密码| WebUI["Web 分发前端 (HTTPS)"]
    WebUI -->|POST /api/sign| WebAPI["Web 签名后端 (Express + TypeScript)"]
    GitHubRelease["GitHub Releases (最新 v* 母包)"] -->|自动巡检 + SHA256 校验原子替换| MotherIPA["服务端唯一最新母包 (mother.ipa)"]
    MotherIPA --> WebAPI
    WebAPI -->|2. execFile 安全调用| ZSignCLI["服务端 zsign CLI"]
    ZSignCLI -->|3. 生成临时 IPA 与 manifest.plist| TempStore["临时存储池 (15 分钟自动销毁)"]
    WebAPI -->|4. 返回 itms-services 安装链接| Safari
    Safari -->|5. 系统级 OTA 安装| IOSApp["SwiftSigner iOS 客户端"]

    IOSApp -->|6. Keychain 存密 + 双源有效期解析| CertMgr["证书管理与到期预警模块"]
    IOSApp -->|7. 流式解包 + 端侧 zsign 重签| LocalZSign["内置 zsign + OpenSSL 3.6 静态库"]
    LocalZSign -->|8. 本机 127.0.0.1 启动回环流服务| LocalServer["内置 LocalOTAInstaller (零上传)"]
    LocalServer -->|9. GET /dl/local/:payload/manifest.plist| WebAPI
    LocalServer -->|10. 系统从本机 127.0.0.1 直读 IPA| Device["目标应用秒级安装至手机桌面"]
```

---

## 目录结构

```text
SwiftSigner/
├── .github/workflows/
│   └── build-ios-ipa.yml              # GitHub Actions 自动编译未签名母包 (.ipa)
├── ios/
│   ├── project.yml                    # XcodeGen 工程配置文件
│   ├── Vendor/
│   │   ├── zsign/                     # 适配 iOS 的 zhlynn/zsign C++ 核心源码
│   │   ├── idevice/                   # jkcoxson/idevice (MIT) 预编译 FFI 静态库，用于虚拟定位
│   │   └── OpenSSL.xcframework/       # iOS 真机 (arm64/arm64e) 与模拟器静态 OpenSSL 库
│   └── SwiftSigner/
│       ├── App/SwiftSignerApp.swift   # 应用入口
│       ├── Bridge/                    # ObjC++ 桥接层 (ZSignBridge.h / .mm)
│       ├── Models/                    # 证书双源有效期与已签名记录模型
│       ├── Services/                  # Keychain、描述文件解析、流式打包、签名流水线、本地回环直装
│       │   └── Location/              # 虚拟定位：idevice 桥接、端口发现、开发者镜像、坐标系转换
│       ├── Views/                     # 证书列表、IPA 签名、已签应用、虚拟定位、设置页面
│       └── Resources/Info.plist
├── web/
│   ├── Dockerfile                     # 多阶段构建镜像（自动编译 Linux zsign + Node 服务）
│   ├── .env.example                   # 环境变量配置模板
│   ├── src/
│   │   ├── server.ts                  # Express 服务入口与全局异常处理
│   │   ├── config.ts                  # 运行参数、TTL 与限流配置
│   │   ├── services/                  # 描述文件解析、zsign 执行器、manifest 生成、定时清理
│   │   └── routes/                    # /api/sign、/api/release、/dl/*
│   ├── public/                        # 移动端 Safari 优先的在线签名界面（支持明暗双主题）
│   └── assets/                        # 存放未签名母包 mother.ipa
└── deploy/
    └── nginx.conf.example             # HTTPS 完整证书链反向代理配置示例
```

---

## 构建与部署说明

### 一、构建 iOS 客户端与未签名母包

#### 方式 A：通过 GitHub Actions 按版本标签自动构建发布（无需本地安装 Xcode）
日常推送代码至 `main` 分支不会触发编译；仅在推送 `v*` 版本标签（例如 `git tag v1.0.2 && git push origin v1.0.2`）或在 GitHub 网页创建 `v*` Release 时自动触发构建，完成后会将 `SwiftSigner-unsigned.ipa` 自动发布到仓库 **Releases** 下。Web 服务端默认会自动检测最新 Release 并下载替换服务器上的旧版本母包，无需人工拷贝。

#### 方式 B：在配备 Xcode 的 Mac 本地构建与调试
```bash
cd ios
# 如未安装 xcodegen，先执行 brew install xcodegen
xcodegen generate
open SwiftSigner.xcodeproj
```

如需通过命令行直接打包未签名母包 `mother.ipa`：
```bash
cd ios
xcodegen generate
xcodebuild build \
  -project SwiftSigner.xcodeproj \
  -scheme SwiftSigner \
  -configuration Release \
  -sdk iphoneos \
  -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY=""

bash package-ipa.sh
cp SwiftSigner-unsigned.ipa ../web/assets/mother.ipa
```

#### 选择虚拟定位连接方式

网页只需上传 **一份 P12 证书和一份描述文件**。选择描述文件后，页面会预览签署范围。服务端根据文件中的授权自动决定是否加入内置 VPN，并在签名完成后返回实际签署结果。

- **主应用和内置 VPN** 需要通配符描述文件同时覆盖主包和扩展，且 `com.apple.developer.networking.networkextension` 数组中包含 `packet-tunnel-provider`。例如 `前缀.com.example.*` 可以覆盖主包 `com.example.signer` 和扩展 `com.example.signer.PlumeTunnel`。主包名取自服务端的 `DEFAULT_BUNDLE_ID`，必须在授权范围内。
- **仅签署主应用** 适用于缺少上述权限的描述文件和只授权单个包名的显式 App ID。仅有 Personal VPN 权限也属于这种情况。此时新版翎签会默认使用外部 LocalDevVPN，无需给翎签添加 VPN 权限。

**使用 LocalDevVPN** 需要手机上已安装该应用。打开翎签「定位 → 连接与配对」，允许本地网络访问并完成配对。如果同时安装了内置扩展，先选择「LocalDevVPN」。再连接 Wi-Fi，在 LocalDevVPN 中手动开启 VPN，返回翎签检测设备与镜像。回环地址默认为 `10.7.0.1`，端口自动发现，可在「高级设置」修改。翎签会记住选择，切换方式前请先还原真实定位。

**使用内置 VPN**

应用和 `PlumeTunnel` 扩展由同一个 XcodeGen 工程、同一个版本标签构建。发布的 `SwiftSigner-unsigned.ipa` 在 `Payload/` 旁暂存 `PlumeTunnel.zip`。签入 VPN 时，服务端把扩展装入 `PlugIns/PlumeTunnel.appex`，用各自的具体 App ID 和权限分别签名，在两个包内嵌入同一份 Apple 签发的原始描述文件。

1. 在开发者后台确认 App ID 的 Network Extensions 能力，并以实际签发的描述文件权限为准。[修改 App ID 能力](https://developer.apple.com/help/account/identifiers/enable-app-capabilities/) 会使关联的描述文件失效，需要[重新生成](https://developer.apple.com/help/account/provisioning-profiles/edit-download-or-delete-profiles/)。通配符方案是否可用取决于 Apple 的授权及设备安装结果。
2. 部署新版 Web 镜像和支持单份描述文件自更新的母包。上传 P12 和授权该证书及目标设备的通配符描述文件，确认签署结果包含内置 VPN，再从网页安装。从旧版升级请用原团队、原包名覆盖安装以保留配对凭证。App 内更新仅为已安装的扩展续签。
3. 打开「定位 → 连接与配对」，选择「内置 VPN」，允许本地网络访问并完成配对。点「连接内置 VPN 并检测」，首次按系统提示允许添加 VPN 配置。启用时可能会断开其他 VPN。系统 VPN 状态、设备握手和开发者镜像分开显示。握手成功后，首次应用定位时会按需挂载镜像。
4. 在该页关闭开关可断开内置 VPN。建议先还原真实 GPS。可在「高级设置」移除翎签自己的 VPN 配置，设备配对文件会保留。

已安装扩展时，自更新会复用当前证书的通配符描述文件。使用显式 App ID 时，继续读取已安装扩展的描述文件。无法保留扩展时更新会停止并说明原因。v1.4 的旧更新器仅支持两份显式描述文件。

扩展只为 `10.7.0.1/32` 设置路由，只回送专用地址之间的 IPv4 TCP 流量，不设置默认路由或 DNS，不接收配对凭证。本机数据包回注属于 [Apple TN3120](https://developer.apple.com/documentation/technotes/tn3120-expected-use-cases-for-network-extension-packet-tunnel-providers) 列出的不受支持用法。不同系统版本的兼容性以真机完成设备握手和定位操作为准。

---

### 二、部署 Web 在线签名分发站

> **前置要求**：苹果 `itms-services://` OTA 安装协议强制要求服务器配置受信任的 **HTTPS 完整证书链（`fullchain.pem`）**，不支持自签名证书或纯 HTTP。

#### 1. 使用 Docker 一键构建部署（推荐）
`web/Dockerfile` 固定 zsign 版本并应用独立扩展权限补丁。升级现有服务时请重新构建镜像并启动新容器。

```bash
cd web
docker build -t swiftsigner-web:latest .

docker run -d \
  --name swiftsigner-web \
  --restart unless-stopped \
  -p 127.0.0.1:3000:3000 \
  -e PUBLIC_BASE_URL="https://sign.yourdomain.com" \
  -e GITHUB_REPO="ClockCake/SwiftSigner" \
  -v swiftsigner-assets:/app/assets \
  swiftsigner-web:latest
```

> 服务启动后会自动从 `GITHUB_REPO` 的 GitHub Releases 拉取最新版本未签名母包保存至 `assets/mother.ipa`，并在后续发布新版本（如 `v1.0.2`）时自动把旧版本（如 `v1.0.1`）替换掉，只保留最新版本供用户在线重签。如需进一步实现“发布瞬间秒级同步”，可在 GitHub 仓库 `Settings -> Webhooks` 中添加回调地址 `https://sign.yourdomain.com/api/release/sync`（事件勾选 `Releases`）。

#### 2. 本地 Node.js 环境运行
手动部署需要 Node.js `>= 20` 和 OpenSSL 3 命令行工具。单文件签入 VPN 需要在编译[固定版本的 zsign](https://github.com/zhlynn/zsign/tree/9299685bab7ef99827e06e5dfda93af747386590) 前应用 [扩展权限补丁](web/patches/zsign-extension-entitlements.patch)，将支持 `--extension-entitlements` 的程序放入 `PATH` 或通过 `ZSIGN_BIN` 指定。

```bash
cd web
cp .env.example .env
# 编辑 .env 配置 PUBLIC_BASE_URL
npm install
npm run build
npm start
```

#### 3. 配置 Nginx HTTPS 反向代理
参考 `deploy/nginx.conf.example` 配置反向代理：
- SSL 证书务必指向 `fullchain.pem`（包含中间证书），以确保苹果 `itms-services://` 正常信任清单地址。

---

## 核心 API 接口速览

| 接口 | 说明 | 关键参数 / 响应 |
| :--- | :--- | :--- |
| `GET /api/health` | 服务与最新母包就绪探针 | 返回 `{ ok, motherIpaReady, defaultBundleId, ttlSeconds, release }` |
| `GET /api/release` | 当前母包版本与同步状态 | 返回当前生效母包版本号、发布时间、体积与 GitHub 同步状态 |
| `POST /api/release/sync` | 手动检查更新 / GitHub Webhook | 立即检查 GitHub Latest Release 并在发现新版本时原子替换旧母包 |
| `POST /api/sign` | 网页上传证书现场重签母包 | `multipart/form-data` 接收 `p12`、`provision`、`password` 和可选的 `customName`、`embedCert`。响应字段 `includesVPN` 表示是否已签入内置 VPN。单 IP 限流 5 次/分钟 |
| `GET /dl/local/:payload/manifest.plist` | App 内免上传本地回环安装清单 | 零落盘无状态生成指向手机本机 `http://127.0.0.1:<port>/<token>/app.ipa` 的 `manifest.plist` |
| `GET /dl/:token/manifest.plist` | 网页重签母包 OTA 安装清单 | `application/xml`，严格转义元数据，15 分钟后返回 `404` |
| `GET /dl/:token/app.ipa` | 网页重签母包临时 IPA 下载 | `application/octet-stream`，原生支持 HTTP `Range` 断点续传 |

---

## 常见问题排查

1. **点击安装按钮无反应**：请确认在 **iOS 自带 Safari 浏览器** 中打开页面（微信、QQ 等内置浏览器会拦截 `itms-services://` 协议）。
2. **弹窗提示“无法连接到 你的域名”**：请检查 Nginx 是否使用了包含中间证书链的 `fullchain.pem`，而非仅含叶证书的 `cert.pem`。
3. **桌面图标变灰或提示“无法验证其完整性”**：
   - 确认证书未被苹果吊销；
   - 若使用个人开发或 Ad-Hoc 描述文件，确认当前 iPhone 的 `UDID` 已包含在该 `.mobileprovision` 中；
   - 若重签的第三方 IPA 带有特殊权限的扩展组件，可在签名页面勾选“移除 PlugIns 应用扩展插件”后重新签名。
