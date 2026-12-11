# SwitchGPT 项目背景与工作区约定

## 项目背景

- SwitchGPT 是 macOS 上的 SwiftUI 工具，用于查看多个本机 ChatGPT 账号的套餐与 Work/Codex 额度，并提供经过确认的桌面账号切换流程。功能和安全边界以当前代码、`README.md`、`CONTRIBUTING.md` 为准；文档与实现不一致时先核查，不自行推断。
- 应用界面主要位于 `Sources/SwitchGPTApp/`，账号、额度与持久化模型主要位于 `Sources/SwitchGPTAppCore/`。测试位于 `Tests/`。不要将本地认证文件、账号目录、token 或运行日志加入版本控制。

## 分支与 worktree 流程

- 项目级规则统一维护在 Git 跟踪的 `AGENTS.md`。
- `main` 是本项目的默认主分支。普通任务以最新的本地 `main` 为开发基线和集成目标。用户明确指定其他分支时，按当次要求执行。固定集成工作区为 `~/projects/_worktrees/SwitchGPT/main-shenliyuan/`，目录沿用历史名称，实际检出 `main`。
- 本地只保留个人仓库 `git@github.com:sly932/SwitchGPT.git` 作为远端 `origin`，`main` 跟踪 `origin/main`。默认从 `origin` 拉取。`shenliyuan` 保留为历史分支。
- 每项独立修改默认从最新的本地 `main` 创建 fix 分支和单独的 worktree，放在 `~/projects/_worktrees/SwitchGPT/<任务名>/`。在任务 worktree 中开发、验证并提交，先向用户报告提交、验证结果及失败或未验证的项目。保留任务 worktree 和分支，等用户明确同意后才合入本地 `main` 或用户指定的本地目标分支。
- 固定集成工作区用于集成和本机交付。集成前检查来源分支、目标分支、未提交改动和验证结果，并执行 `git branch --show-current` 核对实际检出的分支与目标一致。
- 用户确认合入 `main` 后，默认先合入本地 `main`，再推送到 `origin/main` 并核对 GitHub 上的提交。用户只说「合并」就授权本地合入、推送和本次任务清理。用户明确要求只合入本地时，按本地合入和清理执行。推送其他分支或发布版本按用户的明确授权执行。
- 合入本地 `main` 后，核对任务分支的提交已进入 `main`，且任务 worktree 没有待保留的未提交内容，然后删除本次任务的 worktree 和本地 fix 分支。可以在操作前告知，无需再次确认。核对 Git 的 worktree 登记、本地分支和目录后报告结果。遇到待保留改动或核对失败时，保留对应资源并说明原因。
- 原有 `~/projects/SwitchGPT` 工作区中的未提交改动属于原工作区，不会自动进入新 worktree。处理这些改动前先确认归属与目标，不能擅自丢弃、搬移或合并。

## 功能改动后的本机安装

- 每次功能修改在任务 worktree 完成验证并合并到本地 `main` 后，都要从 `~/projects/_worktrees/SwitchGPT/main-shenliyuan/` 运行 `./script/build_and_run.sh`。脚本会构建、安装或更新 `/Applications/switchgpt-sly.app`，并启动它。只运行 `swift build`、打开 `.build/dev-app` 中的临时包，或只提交代码，都不算完成本机交付。
- 更新时必须先构建和验证新包，再停止旧的 `switchgpt-sly` 进程、替换应用，并保留可恢复的旧包。不能删除或覆盖 `~/Library/Application Support/SwitchGPT-sly` 中的账号数据；安装失败时恢复原应用。
- 安装后核对 `/Applications/switchgpt-sly.app` 的实际运行路径、已添加账号和本次修改的可见行为，并报告构建、测试、安装及验收结果。若因环境限制无法完成安装或验收，要明确说明，不能声称功能已可在已安装应用中使用。
