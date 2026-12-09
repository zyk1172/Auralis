# 发布流程（Release）

本文说明 Auralis 一个版本是怎么产出的、产物叫什么、版本号在哪些地方必须一致。

## 版本号只有一个来源

版本号写在仓库根目录的 `VERSION`：

```
MARKETING_VERSION=1.1.1
BUILD_NUMBER=5
```

| 字段 | 含义 | 约束 |
|---|---|---|
| `MARKETING_VERSION` | 面向用户的语义化版本 | `x.y.z`；发布 tag 必须是 `v<它>` |
| `BUILD_NUMBER` | 构建号 | 正整数，**只能递增**；Apple 用作 `CURRENT_PROJECT_VERSION`，Android 用作 `versionCode` |

派生关系（全部自动，不要手改别处）：

| 位置 | 来源 |
|---|---|
| `project.yml` 的 `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION` | `python3 Scripts/version.py sync` 写入 |
| iOS/macOS `CFBundleShortVersionString` / `CFBundleVersion` | 上面的 Xcode 构建设置 |
| Android `versionName` / `versionCode` | `android/app-*/build.gradle.kts` 直接读 `VERSION`（可用 `-PauralisVersionName/Code` 单次覆盖） |
| 发布 tag | `v<MARKETING_VERSION>` |
| 产物文件名 | `Auralis-v<MARKETING_VERSION>-<平台>-<形态>.<扩展名>` |

改版本的完整动作：

```bash
# 1. 改 VERSION（两个字段一起改）
$EDITOR VERSION

# 2. 同步 Apple 工程并重新生成（CI 用 XcodeGen 2.46.0）
python3 Scripts/version.py sync
xcodegen generate

# 3. 在 CHANGELOG.md 顶部加 `## <版本> — <日期>` 段落（发布说明直接取自它）

# 4. 校验
python3 Scripts/version.py check
```

`check` 会校验 `project.yml`、`CHANGELOG.md` 段落，传 `--tag` 时还会校验 tag 是否匹配。
Apple CI 与发布 workflow 都会跑它，不一致直接失败。

## 各平台产物

一个版本在 GitHub Release 上只放**可以长期下载**的产物：

| 平台 | 文件名 | 形态 | 签名 |
|---|---|---|---|
| macOS | `Auralis-v1.1.1-macOS-unsigned.dmg` | DMG（内含 `Auralis.app`、「应用程序」快捷方式、`安装说明.txt`） | **未签名、未公证** |
| Android 手机 | `Auralis-v1.1.1-Android-Mobile.apk` | APK（`perf` 变体：非 debuggable + R8 + 资源收缩） | debug keystore |
| Android TV | `Auralis-v1.1.1-Android-TV.apk` | APK（`perf` 变体） | debug keystore |
| 校验 | `Auralis-v1.1.1-SHA256SUMS.txt` | `sha256sum` 清单 | — |

**iOS / iPadOS 不作为 Release 附件**：它通过 App Store Connect API 上传，由 App Store
审核分发。把 IPA 挂到公开 Release 上既无法长期有效（描述文件会过期），也不符合 App Store
的分发方式。

### macOS：为什么是未签名 DMG

需求是「长期可分发、可下载」。签名 + 公证依赖开发者证书与 Apple 公证服务的有效期，
任何临时签名方案都会在证书到期后让用户拿到打不开的文件。因此这里明确：

- 构建时 `CODE_SIGNING_ALLOWED=NO`，不做 `codesign`，不做 `notarytool` 公证；
- 产物是 UDZO 压缩 DMG，文件本身永久可用；
- 首次打开需要用户手动放行（DMG 内 `安装说明.txt` 写了两种方式）：
  - Finder 里 Control-点按 → 「打开」；
  - 或 `xattr -dr com.apple.quarantine /Applications/Auralis.app`。

代价要说清楚：未签名意味着 macOS 无法验证来源，用户必须自己确认放行；企业/受管设备
可能被 MDM 策略直接拦截。

### Android：APK 与签名

交付的是 `perf` 变体：与 `release` 同构（非 debuggable + R8 + 资源收缩），但用 CI 缓存的
debug keystore 签名，因此不需要正式签名也能产出可安装 APK。签名固定后，后续版本可以
直接覆盖安装，不会因为签名变化要求先卸载。

## 打一个版本

### 1. 准备

```bash
git switch main && git pull --ff-only
# 改 VERSION / CHANGELOG，sync 并重新生成工程
python3 Scripts/version.py check
```

### 2. 走 PR 进 main

发布提交必须经过 PR，检查绿了再合，不要直接推 main。

### 3. 打 tag

```bash
git switch main && git pull --ff-only
git tag -a v1.1.1 -m "Auralis 1.1.1"
git push origin v1.1.1
```

推送 tag 触发 `.github/workflows/release.yml`：

1. `metadata` 校验 tag 与 `VERSION` 一致，并等待其提交在 `main` 上的 Apple CI 通过；
2. `android`：跑单测，产出手机 / TV 两个 APK；
3. `macos` 校验 XcodeGen 一致性并产出未签名 DMG，复用 Apple CI 的 Swift 和 iOS 测试结果；
4. `publish`：汇总产物与 `SHA256SUMS.txt`，用 `gh release create` 建 Release，
   说明取自 `CHANGELOG.md` 对应段落。

也可以在 Actions 里手动 `Run workflow` 并填入已存在的 tag。

### 4. iOS（可选，需要 secrets）

手动触发 `Publish iOS to App Store Connect` 并填入同一个 tag。Apple CI 通过后才归档并用 App Store Connect
API Key 导出 IPA → `xcrun altool --upload-app` 上传 → 清理临时钥匙串。

需要的仓库 secrets：

| Secret | 内容 |
|---|---|
| `ASC_KEY_ID` | App Store Connect API Key ID（10 位） |
| `ASC_ISSUER_ID` | Issuer ID（UUID） |
| `ASC_KEY_P8_BASE64` | `AuthKey_<KEY_ID>.p8` 的 base64 |
| `APPLE_TEAM_ID` | 开发者团队 ID（10 位） |
| `BUILD_CERT_P12_BASE64` | Apple Distribution 证书 `.p12` 的 base64 |
| `BUILD_CERT_PASSWORD` | `.p12` 导出密码 |

缺少任何一个，job 会失败并列出缺哪几个，不会假装上传成功。

上传成功只代表构建进入 App Store Connect 处理队列，**不等于上架**：还需要在
App Store Connect 补齐版本信息（截图、隐私、审核备注）并提交审核。

## 本地复现产物

```bash
# macOS DMG（未签名）
Scripts/package_macos_dmg.sh --output-dir build/release

# Android APK
Scripts/package_android_apks.sh --output-dir build/release

# iOS 归档 + 上传（需要 ASC_* 环境变量与本机已装证书）
ASC_KEY_ID=... ASC_ISSUER_ID=... ASC_KEY_PATH=... APPLE_TEAM_ID=... \
  Scripts/publish_appstore.sh
```

两个打包脚本都会校验「归档里的版本号 == 期望版本号」，避免把上一次的构建当成本次版本发出去。

## 不要在仓库里放密钥

证书、`.p8`、keystore、密码只放在 CI secrets 或本机钥匙串/被忽略的 `Config/Local.xcconfig`。
`DEVELOPMENT_TEAM` 也一样：它写在 `Config/Local*.xcconfig`（已被 `.gitignore` 忽略），
不写进 `project.pbxproj`，否则会与 `project.yml` 漂移并让 CI 的 XcodeGen 一致性检查失败。
