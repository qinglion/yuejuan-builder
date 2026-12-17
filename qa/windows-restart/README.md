# Windows 签名包升级验收

[验收工作流](../../.github/workflows/verify-windows-restart.yml)只在推送到 `verify/windows-restart-1217` 时运行。它使用临时 Windows 运行器，读构建产物，不需要签名或发布密钥。

## 复测

1. 通过 `build-qingclaw-windows.yml` 构建两个版本递增、同一渠道的签名包。使用 `deployment=production`、`channel=stable`、`publish=false`。在两份日志里分别核对客户端检出的 SHA 和跳过 OSS 的记录。
2. 在验收工作流里填写 `OLD_RUN`、`OLD_VERSION`、`CANDIDATE_RUN` 和 `CANDIDATE_VERSION`。两个运行都要有未过期的安装包产物。把 helper 作业的 checkout 固定到经核对的候选客户端提交。
3. 选择 `MODE`。旧端不支持预解压时用 `classic`，两端都支持时用 `staged`。按旧端能力选 helper 场景。仅最早的 alpha 使用无 Host 绑定的 `legacy` 场景。普通用户的预解压场景还会验证新进程的父 PID 属于已就绪的安装器。
4. 推送验收分支。每组使用独立机器，在安装后只替换这台机器上的旧版更新源，指向本机回环地址。先校验安装包签名、发布方和 SHA-512，再从运行中的客户端触发更新并点击确认。新版启动后检查安装目录、注册表版本、签名、正式更新源和样本文件。辅助进程流量只读能力信息，输入框只写入并读回随机测试串，不发送消息。

## 读取结果

下载每个作业的 `restart-*` 产物。工作流保留 7 天。调查失败时先看自动重启记录，单独的手动启动诊断不能让验收通过。

- `updater.json` 记录旧应用启动、触发更新、确认窗口出现、预解压进程和确认点击。旧端预装的合成凭据只用于通过欢迎页。
- `summary.json` 的 `preparationMs` 从调用更新到出现确认窗口，受本机下载、缓存和签名校验影响。`exitMs`、`processMs`、`windowMs`、`hostMarkerMs`、`inputMs` 都从同一次点击计时，不能相加。`inputMs` 包括 UI Automation 验证开销。窗口出现但无法输入会判失败，8 秒目标单独记录。
- `relaunch.json` 记录新主进程和输入状态。`milestones.json` 只保留能从应用日志取得的事件摘要。`hostMarkerMs` 来自相同版本、相同进程的 `workspace-ready`，它可能早于输入框可用。
- 单独的 helper 作业从签名包取出实际可执行文件，重复运行客户端的双 Host 测试。每轮都检查退出第一个 Host 后服务存活、退出最后一个后服务释放并能改名目录。

区分普通用户和管理员样本，也要区分旧端首次升级与两端均支持预解压的升级。回环下载和干净用户目录无法代表真实网络、用户插件、第三方安全软件或生产账号状态。
