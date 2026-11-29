# SwitchGPT

SwitchGPT 是一款面向 macOS 的轻量工具：把你本机使用的多个 ChatGPT 账号放在一个 Dashboard 里，查看套餐、邮箱、Work/Codex 使用额度和当前桌面账号，并在你明确确认后尝试切换 ChatGPT Desktop 的桌面身份。

它适合需要在不同 ChatGPT 账号之间继续 Work/Codex 工作、但不想反复手动查额度和登录的人。账号添加使用官方登录流程；SwitchGPT 不要求你填写 API key，也不是云端账号同步服务。

[下载 macOS 版](https://github.com/HuipengXu/SwitchGPT/releases/download/v0.2.3/SwitchGPT-0.2.3-macOS-arm64.zip) · [查看 Release](https://github.com/HuipengXu/SwitchGPT/releases/tag/v0.2.3) · [产品介绍](https://switchgpt.vercel.app)

> 当前公开版本为 `0.2.3` 正式版。真实的桌面账号切换仍保持实验性质，每次操作都会单独确认。

## 它能做什么

- 在一个 Dashboard 中查看多个本机账号的邮箱、套餐、Work/Codex 周额度、credits，
  以及可用的使用限额重置次数和到期时间。
- 发现新的正式版本时，在 Dashboard 左下角显示低干扰更新提醒，并打开官方 GitHub
  Release 查看更新。
- 在菜单栏快速查看额度，并打开账号列表。
- 点击 **Add account**，通过官方登录页面添加另一个账号；登录和验证码由你自己完成。
- 选择目标账号后，经过身份、签名和本地状态检查，再由你确认是否让 ChatGPT Desktop 退出并重新打开一次。
- 切换前要求确认当前没有运行中的 Work/Codex 任务；取消确认或预检失败时不会主动退出 ChatGPT。

## 运行要求

- macOS 14.0 或更高版本。
- Apple silicon Mac（M1、M2、M3、M4 等）。当前公开 ZIP 只提供 `arm64`，不包含 Intel 版本。
- 已安装官方 ChatGPT Desktop，并位于：

  `/Applications/ChatGPT.app`

当前版本的添加账号和桌面身份检查依赖这个路径。若 ChatGPT 安装在其他位置，额度查看之外的部分功能可能无法正常工作。

## 安装

### 快速安装（命令合集）

适用于 Apple silicon Mac。整段复制到“终端”执行：

```sh
set -euo pipefail
cd ~/Downloads

curl -fL -O https://github.com/HuipengXu/SwitchGPT/releases/download/v0.2.3/SwitchGPT-0.2.3-macOS-arm64.zip
curl -fL -O https://github.com/HuipengXu/SwitchGPT/releases/download/v0.2.3/SwitchGPT-0.2.3-macOS-arm64.zip.sha256
shasum -a 256 -c SwitchGPT-0.2.3-macOS-arm64.zip.sha256

mkdir -p "$HOME/Applications"
ditto -x -k "SwitchGPT-0.2.3-macOS-arm64.zip" "$HOME/Applications"
open "$HOME/Applications/SwitchGPT.app"
```

### 图形界面安装（简版）

1. 从 [v0.2.3 Release](https://github.com/HuipengXu/SwitchGPT/releases/tag/v0.2.3) 下载 ZIP 和 `.sha256` 文件。
2. 在下载目录执行：

```sh
shasum -a 256 -c SwitchGPT-0.2.3-macOS-arm64.zip.sha256
```

3. 校验显示 `OK` 后，双击 ZIP，把 `SwitchGPT.app` 拖到“应用程序”。
4. 打开 SwitchGPT；首次启动会尝试只读导入当前桌面账号。
5. 点击 **Add account**，在官方登录页面完成登录和双重验证，再回到 SwitchGPT。

这个公开包已经完成 Developer ID 签名和 Apple 公证。macOS 若显示无法验证开发者、文件损坏或签名异常，请先确认下载来源和 SHA-256，不要通过删除隔离属性或关闭 Gatekeeper 来绕过安全检查。

Release 页面同时提供由发布流程在公证和 staple 后生成的 SHA-256 sidecar；请以该文件完成校验。

登录过程中不需要把密码、API key 或验证码输入 SwitchGPT。请不要把本地账号目录、认证文件或截图中的敏感信息发到 Issue、聊天或公开仓库。

## 日常使用

### 查看额度

Dashboard 会显示已添加账号的套餐、邮箱、Work/Codex 使用比例、credits，以及使用限额重置库存。重置库存默认折叠，仅显示可用总数和最近已知到期时间；展开后按到期时间分组，较长列表通过独立详情窗口查看。点击 **Refresh** 可读取最新状态；菜单栏入口也可以快速查看额度和账号列表。

打开 Dashboard 或刷新用量时，会先核对桌面当前账号，并将它的最新登录凭证同步到该账号已有的 SwitchGPT 托管档案。切走前也保存离开账号的最新凭证；其它账号和外部只读档案不会因此被替换。切换完成后的刷新会再次捕获目标账号当前持有的凭证，但切换本身不保证服务端签发新凭证。

额度是从各账号当前的官方登录状态读取的本地快照，可能受到网络、登录状态和服务端更新延迟影响。它不是对未来可用额度的保证。

本地构建版的界面每次最多同时刷新 4 个账号。每个账号首次查询最多等待 60 秒。只读身份读取耗尽时限后，最多额外用 15 秒自动恢复一次。Token 活动或重置卡到期明细暂时缺失时，会在查询剩余时间内最多重试一次；仍未返回时提示部分更新，保留本次成功读取的额度。

### 命令行查询所有账号

本地构建的应用包含 `Contents/Helpers/switchgpt`。安装此版本后，可创建命令入口：

```sh
./script/install-cli.sh
switchgpt quota
switchgpt usage
switchgpt quota --cached
```

默认读取 `~/Library/Application Support/SwitchGPT-sly/preview-state.json` 中所有已添加账号，
每次实时查询，不要求 Dashboard 正在运行。`--cached` 只读本地快照。`quota` 和 `usage`
只返回查询结果。若账号在桌面重新登录后仍查询失败，先在应用中刷新以同步凭证。
其他数据文件可用 `--state-file /绝对路径/preview-state.json` 指定；文件必须保持私有权限 `600`。
没有保存文件时返回空数组；文件损坏或权限不安全时整条命令失败。

| 命令 | 返回内容 |
| --- | --- |
| `quota` | 账号 ID、名称、邮箱、套餐；周额度和 5 小时额度的已用与剩余百分比、额度重置时间；credits；重置卡数量及已知到期明细 |
| `usage` | `quota` 的全部内容，以及服务端提供的累计 Token、单日峰值、最长运行回合秒数、连续使用天数和每日 Token 记录 |

`usage` 的“完整”指当前解码器支持的账号用量统计，不包含逐条对话、账单或服务端未提供的数据。
额度为百分比，不推算剩余 Token 数。套餐是套餐名称，未提供订阅续费时间。
所有时间使用 ISO 8601 UTC：`generatedAt` 是报告生成时间，`refreshedAt` 是账号成功读取时间，
`quota.weekly.resetAt` 等是额度重置时间，`resetCredits.credits[].expiresAt` 是重置卡到期时间。

标准输出只有 JSON，顶层包含 `schemaVersion`、`source`（`live` 或 `cache`）、`totalCount`、
`errorCount`、`partialCount` 和按应用保存顺序排列的 `accounts`。每个账号独立返回：

- `status: "ok"`：该命令的数据已读取。
- `status: "partial"`：额度可用，Token 统计未能读取；保留额度并附 `token_activity_unavailable`。
- `status: "error"`：账号不可用，附固定 `error.code` 和说明；不返回旧额度冒充实时结果。
  此时账号名称、邮箱、套餐和 `refreshedAt` 仅来自已保存记录。

字段缺失表示未知，不能当作零。`creditsWereLoaded`、`resetCreditsWereLoaded` 和
`tokenActivityWasLoaded` 区分已读取与未读取；重置卡明细数量可能少于权威总数，
不输出可用于兑换的标识。缓存没有成功刷新时间时返回 `no_cached_snapshot`。
CLI 不输出凭证、身份校验哈希或账号目录；输出包含邮箱，保存或转发时请自行选择必要字段。

单个账号失败，甚至全部账号失败，仍返回完整报告并退出 `0`，脚本应检查每项状态或计数。
非法参数退出 `2`，账号列表读取或输出失败退出 `1`，错误 JSON 写入标准错误。
最多同时查询 4 个账号，`--timeout 30` 可调整每账号超时（1–120 秒，默认 20）。
未指定 `--timeout` 时，首次只读身份读取超时后，最多额外用 10 秒自动恢复一次。

```sh
switchgpt quota | jq '.accounts[] | {email, status, planName, remaining: .quota.weekly.remainingPercent}'
switchgpt usage --cached | jq '{source, totalCount, errorCount, partialCount}'
```

开发时可使用 `swift run switchgpt quota`；如未创建命令入口，也可直接运行
`/Applications/switchgpt-sly.app/Contents/Helpers/switchgpt quota`。
本 CLI 随本地新构建交付，旧的公开 `0.2.3` 下载包不包含此命令。

### 定时刷新用量与登录凭据

安装当前本地构建的 `/Applications/switchgpt-sly.app` 后，可主动启用用户级 LaunchAgent：

```sh
./script/scheduled-usage-refresh.sh install
./script/scheduled-usage-refresh.sh status
./script/scheduled-usage-refresh.sh uninstall
```

macOS 在你保持登录期间按本地时间于每天 **09:00** 运行一次。已有早晚各一次的任务，或仍指向 `~/Applications` 的旧任务，可再次执行 `install` 更新。退出 SwitchGPT 后仍可刷新，睡眠期间错过的触发会在唤醒后合并执行，关机期间错过的触发会跳过。用量读取成功后保存到本地，供 Dashboard 显示。可手动运行 `switchgpt refresh` 执行同一刷新并查看用量和续期的成功及失败数量。`status` 显示最近一次的退出状态，`1` 表示任务、用量读取或尝试的凭据续期有失败，已成功读取的用量仍会保存。若 macOS 禁用了此任务，可在系统设置的登录项中检查后台运行权限。

对于能确认已切走、且登录凭据独立的 SwitchGPT 托管账号，后台任务会在 Access Token 剩余有效期不超过 **3 天**时请求 Codex 续期，包括已经过期的情形。Codex 将新凭据写入各自的私有档案。读不到到期时间时，使用 Codex 自身的续期判断。当前桌面账号由桌面端续期，外部档案和普通用量查询使用现有的 Access Token。发起切换时，如果目标账号已过期且普通查询失败，SwitchGPT 可以对符合条件的托管档案尝试续期一次。若凭据已撤销，可通过官方登录流程重新添加或更新该账号。

### 应用更新

SwitchGPT 每 24 小时最多检查一次官方 GitHub 仓库的最新正式 Release。只有版本号高于当前应用时，Dashboard 左下角才会出现更新提醒；测试版和草稿不会触发提醒。点击提醒会打开官方 Release 页面，关闭提醒则会将该版本延后 7 天。自动检查失败或离线时不会干扰额度刷新和账号切换。

### 切换 ChatGPT Desktop 账号

切换是实验功能：

1. 选择目标账号并等待预检完成。
2. 阅读确认框中的源账号、目标账号和重启提示。
3. 保存当前工作，确认没有运行中的 Work/Codex 任务。
4. 明确确认后，ChatGPT Desktop 会退出并重新打开一次。

取消确认不会开始切换。不要在重要任务运行期间尝试，也不要连续重复点击。ChatGPT Desktop 版本变化时，SwitchGPT 可能把当前版本标为未验证并在确认流程中提示风险。

对于按账号存放本地项目的旧版 ChatGPT，SwitchGPT 启动后以已验证的当前账号初始化本地项目总状态，并在后台观察当前账号已落盘的项目变化。新增、删除、目录调整、会话移动、置顶和排序都更新这份总状态，其他账号的旧副本不能反向合并进来。当前账号首次切换前发生的删除和移出项目也会保留。

确认切换后，SwitchGPT 收取当前账号最新状态，备份并固定总状态版本，然后等待 ChatGPT 正常退出。退出后先核验源账号最终保存的共享项目状态是否仍与该版本一致。一致时再把固定版本写入全部已管理账号，重新读取并核验全部副本，最后才替换登录信息。其他账号的区域缺失或保留旧版时，会在源核验通过后由总状态补齐。账号身份无法核验、源账号或总状态发生变化、写入失败及最终核验不一致，都会阻止目标切换。账号身份、未发送草稿和云端项目保留各自账号的状态。

总状态保存在 `~/Library/Application Support/SwitchGPT-sly/LocalProjects/shared-state-v1.json`，初始化、状态变化及切换前后的项目快照保存在同目录的 `Backups/` 中。当前 ChatGPT 退出时会保存内存缓存，因此全账号写入安排在退出之后。若源账号的最终保存与已固定版本不同，会保留原始文件和总状态，取消目标切换并重开原账号。后台采集也会暂时拒绝这份未核验的差异，直至源账号与可信总状态重新一致。

对于由 ChatGPT 在账号间共享本地项目的新版格式，SwitchGPT 在退出前后核对当前账号和共享项目快照，项目文件保持由 ChatGPT 管理。草稿、路径提示和按账号隔离的侧栏偏好继续归各自账号。无法识别项目格式时，SwitchGPT 会在退出 ChatGPT 前阻止切换。如果 ChatGPT 在退出时装好更新，SwitchGPT 会重新验证官方签名。新版在用户已确认的兼容范围内时，SwitchGPT 锁定新版后继续核验项目和凭证。锁定后应用再次变化时，需要重新确认切换。

## 卸载和清理本地账号

只卸载应用：退出 SwitchGPT，然后把 `/Applications/SwitchGPT.app` 移到废纸篓即可。卸载不会删除你的 ChatGPT 云端账号或对话。

如果还要删除 SwitchGPT 保存的本地账号档案：

1. 在 Finder 中按 `Command + Shift + G`。
2. 输入 `~/Library/Application Support/SwitchGPT` 并打开。
3. 确认不再需要这些本地账号后，将 `SwitchGPT` 文件夹移到废纸篓。

该目录可能包含用于本机账号管理的认证材料，应像密码一样保护；删除前请确认没有需要保留的账号档案。不要把其中的文件复制到仓库或发给他人。

## 隐私和安全边界

- 账号档案保存在当前 Mac 的本地 Application Support 目录，不上传到 SwitchGPT 服务器。
- 添加账号使用官方登录流程；仓库中没有要求用户粘贴密码、API key、Cookie 或 token 的表单。
- 为了支持桌面身份切换，本地托管档案可能包含认证材料。请保护整个 `~/Library/Application Support/SwitchGPT` 目录，不要分享其中的文件。
- 额度查看和账号添加不等于桌面身份切换；切换始终需要明确操作，并可能退出、重新打开 ChatGPT。
- 这是独立项目，不代表 OpenAI 官方产品、服务或公开背书。

## 常见问题

### 为什么找不到 ChatGPT Desktop？

请先从官方来源安装 ChatGPT Desktop，并确认文件位于 `/Applications/ChatGPT.app`。如果你把它放在其他目录，先移动回“应用程序”后重新打开 SwitchGPT。

### 为什么账号添加一直等待？

确认浏览器中的官方登录已完成，检查网络和 ChatGPT Desktop 是否正常安装，然后在 SwitchGPT 的添加账号区域取消并重新开始。不要在等待时反复点击多个添加入口。

### 为什么看不到额度？

点击 **Refresh**，确认账号仍处于登录状态，并检查网络连接。如果服务端暂时没有返回额度，稍后再试；这不会自动改变桌面账号。

### 为什么切换按钮不可用或被阻止？

通常是目标账号仍在刷新、预检未通过，或者没有确认“当前没有运行中的 Work/Codex 任务”。先保存工作并停止相关任务，再重新从目标账号发起一次切换。

### 切换失败怎么办？

当前流程包含一次性失败恢复路径。出现失败提示后不要手动复制认证文件、删除随机目录或连续重试；先按界面提示等待恢复并重新打开 Dashboard。反馈问题时只提供错误文字、macOS 版本和 SwitchGPT 版本，删除邮箱、token、Cookie、认证文件和本地路径中的个人信息。

## 从源码运行（开发者）

需要 Xcode Command Line Tools 和 Swift 6 工具链：

```sh
git clone https://github.com/HuipengXu/SwitchGPT.git
cd SwitchGPT

xcrun swift test
xcrun swift run SwitchGPTSafetySimulator matrix
./script/build_and_run.sh --verify
```

在个人版仓库中，直接运行 `./script/build_and_run.sh` 会构建、安装或更新
`/Applications/switchgpt-sly.app`，然后启动应用。若旧版只装在 `~/Applications`，
先将它移到 `/Applications` 再运行脚本。开发时可用 `--verify` 构建并验证临时包。

本地运行官网：

```sh
cd website
npm ci
npm run dev
```

更完整的安全边界、测试说明和贡献约定请参阅 [CONTRIBUTING.md](CONTRIBUTING.md)、[SECURITY.md](SECURITY.md) 以及 [docs/](docs/) 中的文档。

## 许可证

[MIT](LICENSE)
