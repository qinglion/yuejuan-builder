# Yuejuan Builder

基于 `void-builder` 的思想，为 `qinglion_yuejuan`（青狮阅卷 Electron 应用）提供本地/CI 一键打包、校验、上传与版本 JSON 更新的脚本集合。

## 目录

- `utils.sh`: 通用工具与变量，自动识别平台/架构，读取版本号
- `build.sh`: 在 `qinglion_yuejuan` 内执行构建（electron-builder），将产物收集至本仓库 `assets/`
- `prepare_checksums.sh`: 对 `assets/` 中所有文件生成 `.sha1` 与 `.sha256`
- `upload_to_oss.sh`: 将 `assets/` 文件上传到阿里云 OSS，并输出可公开下载的 URL
- `release.sh`: 生成/更新 `qinglion/versions` 仓库中的 `latest.json`

## 使用

1) 设置 APP 源码目录（默认相邻目录）：

```bash
export APP_DIR="../qinglion_yuejuan"
```

2) 构建产物：

```bash
bash build.sh
```

3) 生成校验：

```bash
bash prepare_checksums.sh
```

4) 上传到 OSS（可选）：

```bash
export OSS_ACCESS_KEY_ID=...
export OSS_ACCESS_KEY_SECRET=...
export OSS_BUCKET_NAME=cdn
export OSS_ENDPOINT=oss-cn-shanghai.aliyuncs.com
export PUBLIC_DOWNLOAD_DOMAIN=d.qinglion.com

bash upload_to_oss.sh
```

5) 更新版本 JSON（需要 GitHub Token）：

```bash
export GH_TOKEN=ghp_xxx
export SHOULD_BUILD=yes
export APP_NAME="Yuejuan"
export APP_QUALITY=stable
export ASSETS_REPOSITORY="qinglion/binaries"
export VERSIONS_REPOSITORY="qinglion/versions"

bash release.sh
```

备注：
- `RELEASE_VERSION` 默认读取 `APP_DIR/package.json` 的 `version`
- 自动识别平台：`osx|linux|windows`，并映射为 `darwin|linux|win32`
- 产物默认从 `APP_DIR/build/` 收集（由 electron-builder 输出目录决定）

## 青狮龙虾（QingClaw）

macOS 和 Windows 分别通过 `.github/workflows/build-qingclaw-macos.yml` 和 `.github/workflows/build-qingclaw-windows.yml` 手动打包。两个入口都默认从 `qinglion/qingclaw-dsh` 的 `release` 分支构建，环境为 `production`，更新通道为 `stable`。`publish` 默认勾选，构建成功后会把安装包和更新清单上传到 OSS。仅验证构建时请取消勾选。

发布前可在打包机仓库运行 `bash tests/test_qingclaw_client_packaging.sh ../qingclaw-dsh origin/release`。脚本会在临时目录分别应用两个平台的补丁并核对品牌资源，无需签名凭据。把最后一个参数换成历史标签可验证旧版重打。GitHub Actions 即使取消 `publish`，仍会执行签名、公证和制品留存。

正式构建接受 `release` 分支或指向该分支历史的 `dsh-v*` 标签。手动选择 `test` 时，源码提交须在 `beta` 分支历史中。工作流在使用发布凭据前完成校验。

版本号沿用 `qingclaw-dsh` 清单里的 product version：正式版原样发布（首个正式版为 `0.2.3-alpha.2`）。同一 base 需要重发时递增后缀（`0.2.3-alpha.2.1`、`0.2.3-alpha.2.2`…），绝不复用已发布的版本号：electron-updater 用 semver 比较，同号不会触发更新，带版本号的安装包又是长期 immutable 缓存，重传同号对已安装用户无效。

官网下载、electron-updater 和打包上传共用同一个根：

```text
qingclaw/<quality>/desktop/
  qingclaw-<version>-macos-arm64.dmg
  qingclaw-<version>-macos-x64.dmg
  arm64/<channel>-mac.yml
  arm64/qingclaw-<version>-mac-arm64.zip
  arm64/qingclaw-<version>-mac-arm64.zip.blockmap
  x64/<channel>-mac.yml
  x64/qingclaw-<version>-mac-x64.zip
  x64/qingclaw-<version>-mac-x64.zip.blockmap
```

正式构建的 `<quality>` 和 `<channel>` 均为 `stable`。客户端更新地址是
`https://d.qinglion.com/qingclaw/<quality>/desktop/<arch>/`，electron-updater 读取目录下的
`<channel>-mac.yml`；官网读取同一个 YAML 的 `version`，再拼带版本号的 DMG 地址，因此不再需要
按版本配置环境变量。

上传统一走 `utils.sh` 中的 `oss_upload_file`：ossutil 三次重试、`public-read` ACL、显式
`--region`、`--cache-control`。带版本号的 DMG/ZIP 写入长期 immutable 缓存；YAML 写入
`no-store`，CDN 返回 `x-swift-cachetime: 0`，发布后应回源复核版本号。`d.qinglion.com`
前面是阿里云 CDN，`qingclaw/` 前缀使用 0 秒目录缓存。

`scripts/qingclaw/upload-desktop.sh` 可单独重跑已保留的 Actions artifact；需要只补上传而不
重新打包时，使用 `.github/workflows/upload-qingclaw-artifacts.yml`。不要把旧的 Yuejuan
`build.sh` 或 `release.sh` 用于 QingClaw，它们的产物和更新协议不同。

工作流复用现有 macOS 与 OSS secrets，并会从 P12 的 Developer ID Application 证书自动读取
签名身份。必要时可以用非敏感的 Repository Variable 显式覆盖：

```text
QINGCLAW_MACOS_SIGNING_IDENTITY=公司名称 (TEAMID)
```

### 安装器视觉

Windows 安装器自己绘制控件，配色与版式写在上游的 `apps/desktop/installer/theme.nsh` 与
`apps/desktop/installer/window-frame.cpp` 里。Windows 工作流在 `dsh-packaging.patch` 之后应用
`scripts/qingclaw/patches/dsh-installer-ui.patch`：欢迎页的按钮、悬停态、进度条与安装进度页的
自绘控件都取青狮龙虾的墨色（slate `#48707A`、teal `#4BB6B0`），检出仍然保留上游安装器源码。
补丁只在 Windows 工作流应用，macOS 打包不碰安装器。

上游改动这两个文件会让 `git apply --check` 停住打包。此时在目标分支（`beta` 或 `release`）
的检出里改好这两处，再用
`git diff -- apps/desktop/installer/theme.nsh apps/desktop/installer/window-frame.cpp`
生成本仓库的补丁；两个分支都要能干净应用。

### Computer Use helper

macOS 与 Windows 工作流在依赖安装之后、桌面打包之前，从本次检出的 QingClaw 源码构建
Computer Use helper 并放入 provider 包：macOS 用 `scripts/cua-helper/package.ts` +
`stage.ts`，以 QingClaw 自己的 Developer ID 签名并公证（复用同一份私有打包配置）；
Windows 用 `dotnet publish` 后放入 `native/bin/win-x64`，随现有 SSL.com 签名树一起
Authenticode 签名。不下载、不复用官方 DeepSeek 的 helper 产物或 npm tarball。

macOS runner 镜像默认的 Xcode 16.4（Swift 6.1/6.2）会对 helper 的 actor 隔离
同步闭包报 region-isolation 误报。补丁把 AXWorker 该处闭包捕获改为
`WindowGeometry.resolve` 的普通同步参数重载（187 个 Swift 测试通过），Swift
6.1–6.4 均可编译。窗口恢复在同一个 AXWorker 上执行，发生错误时清理焦点并传回错误；这一写法也支持 Xcode 16.4 的隔离检查。runner 镜像的 cctools lipo 要求输入文件在前，补丁把 helper
verify 的 lipo 调用改为输入优先顺序（与 `scripts/ssh-helper/native.ts` 一致，
新旧工具链通用）。

打包补丁同时把 helper 的 bundle identifier 重品牌为
`com.qinglion.qingclaw.computer-use`（显示名 `QingClaw Computer Use`），避免与官方
`com.deepseek.harness.computer-use` 共用 macOS 辅助功能/屏幕录制的权限身份。macOS
运行时签名校验要求 helper 的叶证书与 Team ID 与 QingClaw 应用签名身份一致，官方签名
的 helper 无法混入 QingClaw 安装包。

首版先开放 macOS arm64/x64。Windows 需适配 DSH 的完整签名树与 NSIS/blockmap 后再加入，
不能仅在最后一步给安装器补签。
