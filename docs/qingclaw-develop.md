# 青狮龙虾桌面内测版

在打包机 `ci/qingclaw-develop-1228` 分支复用已登记的三个手动工作流。分支只能构建试用制品和更新内测版清单。两个平台都用正式应用身份、服务地址和默认 stable 更新源。原有正式发布分支和签名流程保持独立。

## 构建和保留

先更新客户端远端引用，记录 `git rev-parse origin/release` 的结果。若用版本标签固定基线，记录对应的提交号。分别在 `build-qingclaw-macos.yml` 和 `build-qingclaw-windows.yml` 选择同一个打包机提交、同一个客户端提交和完全相同的版本。

| 输入 | 值 |
|---|---|
| develop_preview | true |
| publish | false |
| deployment / channel | production / stable |
| dsh_ref | `release` 或属于其历史的 `dsh-v*` 标签 |
| dsh_sha | 上述分支或标签对应的 40 位小写客户端提交号 |
| version | 首次使用上游完整 RC 版本，例如 `0.4.0-rc.1`。后续本地修订按顺序追加 `.1`、`.2` |
| test_release_id | 留空 |

同一上游版本的发布顺序为 `0.4.0-rc.1` → `0.4.0-rc.1.1` → `0.4.0-rc.1.2`。仅在客户端合入上游 `0.4.0-rc.2` 后才使用 `0.4.0-rc.2`，本地修订号重新从 `.1` 开始。版本号不含日期、构建编号或渠道名。内测通过后沿用同一批签名包及其版本。

打包机逐一确认检出、所选远端引用和指定提交号一致，标签还需属于 release 历史。分支推进导致不匹配时停止。Mac 从签名更新 ZIP、Windows 从签名安装包读取应用 ID、版本、服务地址和更新配置，确认使用正式配置和 stable 默认渠道。两次运行须成功。保留三组 `qingclaw-develop-<version>-<target>` 制品，每组有原始安装包、更新文件和 `receipt.json`，有效期 14 天。Mac 可在同一次工作流运行中单独重试失败架构。整次运行成功后，分别核对两个架构最后一次任务的签名、公证、上传状态和留存清单中的尝试编号。任一架构最后一次任务失败时停止，不能拼接两次运行的制品。GitHub 构建工作流展示的提交号属于打包机，客户端提交号以留存清单为准。

macOS 内测打包时，若应用组件或 DMG 签名明确返回缺少时间戳，打包机在 3、12、30、60 秒后用原参数重试。签名校验不会重试。重试耗尽、其他签名错误或公证失败均停止该次打包。

留存前会直接读取签名 Mac 更新 ZIP 和 Windows 安装包中的 `app.asar`。桌面 `package.json`、主进程账号信息、设置版本行、账号资料、联系表单和反馈诊断均应使用完整构建版本，例如 `0.4.0-rc.1.2`。内置 DSH 的 `dsh/package.json` 和 `dsh/desktop-runtime.json` 则应保留源码中 CLI 的上游版本，例如 `0.4.0-rc.1`。任一值不符、找不到对应代码或存在多个匹配时停止留存。上游改动编译输出后，需核对实际消费位置并同步更新检查和测试。

## 校验和分发

在同一分支手动运行 `upload-qingclaw-artifacts.yml`，设置 `quality=stable`、`channel=develop`、`version`、`dsh_sha`、Mac 的 `run_id` 和 Windows 的 `windows_run_id`。保留默认 `publish=false` 只检查两个任务来源、签名步骤状态、两仓提交、制品摘要和上游更新元数据，不连接 OSS。构建之后只允许分发逻辑演进，构建配方需要与两端运行时一致。

获准分发后再手动使用相同参数并显式设置 `publish=true`。工作流先检查桶版本控制、四个生产清单和三个内测版清单。新版本必须严格高于现有版本。已分发的内测版只允许同版本且清单内容完全相同的重试。签名包、两个 Mac 更新 ZIP 和三个 blockmap 共八件，均按正式目录路径保存。相同对象按摘要复用，禁止覆盖不同内容。所有对象经公网 SHA-256 回读后才顺序更新以下三个清单。

- `qingclaw/stable/desktop/arm64/develop-mac.yml`
- `qingclaw/stable/desktop/x64/develop-mac.yml`
- `qingclaw/stable/desktop/win-x64/develop.yml`

Mac 清单引用同目录 ZIP。Windows 清单引用上级目录 EXE 的绝对 HTTPS 地址。三份清单分别写入，失败可能已有部分更新。保留原始两次构建，用同一参数重试。暂停其他会写相同版本或推进正式渠道的任务。不要删除已发布对象或降级清单。

沿用当前 OSS 客户端和发布身份，需能[读取桶版本控制](https://www.alibabacloud.com/help/en/oss/developer-reference/get-bucket-versioning)、[读取对象](https://www.alibabacloud.com/help/en/oss/developer-reference/get-object)并[上传公开对象及设置禁止覆盖](https://www.alibabacloud.com/help/en/oss/developer-reference/put-object)。仅支持未启用版本控制的桶。检查失败时停止，不变更权限、桶策略或版本控制。现有下载目录公开可读，三人资格由客户端和官网控制。拥有直链的人仍能下载，不能把它当作私有文件渠道。

## 正式晋级需另行审批

本工作流没有转正操作。正式发布前先按原发布规则核实同一客户端提交已进入 release，复核打包机配方、原签名验收和八件制品的摘要以及版本顺序。没有满足正式发布要求时停止，不把试用运行当作 main 的正式发布运行。若另行批准清单晋级，留存旧清单后，将两个架构的 `develop-mac.yml` 分别复制为同目录 `stable-mac.yml`，将 `win-x64/develop.yml` 复制为同目录的 `stable.yml` 和兼容旧客户端的 `nightly.yml`。保持不可缓存，并逐份回读。四个对象不能整体原子切换，恢复旧清单不能自动降级已升级的客户端。

## 离线验证

```bash
node tests/test_qingclaw_preview.mjs
node tests/test_qingclaw_develop.mjs
bash tests/test_qingclaw_workflow_contract.sh
bash tests/test_qingclaw_timestamp.sh
bash tests/test_qingclaw_windows_feed.sh
```

演练使用模拟的运行记录、文本制品和存储，不检查真实签名、账号名单、OSS 权限或公网缓存。
