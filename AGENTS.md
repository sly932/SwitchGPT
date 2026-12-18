# SwitchGPT 项目背景与工作区约定

## 项目背景

- SwitchGPT 是 macOS 上的 SwiftUI 工具，用于查看多个本机 ChatGPT 账号的套餐与 Work/Codex 额度，并提供经过确认的桌面账号切换流程。功能和安全边界以当前代码、`README.md`、`CONTRIBUTING.md` 为准；文档与实现不一致时先核查，不自行推断。
- 应用界面主要位于 `Sources/SwitchGPTApp/`，账号、额度与持久化模型主要位于 `Sources/SwitchGPTAppCore/`。测试位于 `Tests/`。不要将本地认证文件、账号目录、token 或运行日志加入版本控制。

## 项目规则与工作区

- 项目规则以 `main` 跟踪的 `AGENTS.md` 为准。在旧分支、分离 HEAD 或仅有未跟踪规则文件的目录开启任务时，先用 `git show main:AGENTS.md` 核对。
- `~/projects/SwitchGPT/` 是唯一常驻工作区，保存共享的 `.git/`，用于集成和本机交付。主目录始终检出 `main`，禁止在此切换到任务分支或分离 HEAD。个人仓库 `git@github.com:sly932/SwitchGPT.git` 是唯一远端 `origin`，本地 `main` 跟踪 `origin/main`。
- `~/projects/_worktrees/SwitchGPT/<任务名>/` 只用于临时开发。全部任务交付后，Git 工作区和本地分支应只剩主目录及其 `main` 分支。
- 各工作区的未提交和未跟踪内容归原工作区。处理前先确认归属与目标，禁止擅自丢弃、搬移或合并。

## 业务规则

业务口径变更时，在本节对应位置更新触发条件、结果和例外，同步核对实现、界面文案、CLI、相关 Skill 和回归用例。共享计算放在 `SwitchGPTAppCore`。

### Token 与额度

- **统计范围。** 单账号展示服务端摘要。全账号总览按已保存账号的有效 Token 记录汇总，缺失指标按未知处理。累计 Token 数相加，最长单轮取最大值。额度百分比不能推算剩余 Token 数。
- **按日汇总。** 采用服务端的 `startDate` 日期键，按 UTC 日历判断相邻日期。同一账号同日重复记录取最后一条，再跨账号按日求和。单日峰值取每日热力图日期范围内截至今天的最高日合计。周一为每周起点，累计图只累加已返回的每日记录。
- **连续使用。** 任一账号当天用量大于零就算一个活动日，同一天只计一次。中间缺日或当日合计为零时分段。「最长已记录连续天数」取全部记录中最长的一段。「最近已记录连续天数」从最后一个活动日向前数，并注明截至日期。末尾缺少新记录时保留已算出的结果。
- **核对展示版本。** 单账号的 `currentStreakDays` 由服务端提供。总览若仍显示「当前连续天数」，先核查该版本的 `AllAccountsTokenActivity`。例如 `7efc2ae` 要求最后活动日在今天或昨天，缺少这两天的记录时会显示「无法确认」。验收「最近已记录连续天数」时应覆盖这种情况。
- **热力图。** 同一模式的单账号、总览及图例共用 `TokenActivityColorScale` 固定分界，达到分界值进入深一档。每日为 5,000 万、3 亿、10 亿，每周为 2 亿、15 亿、50 亿，累计为 10 亿、50 亿、200 亿 Token。零用量与缺失日期分开显示。
- **刷新。** 额度和 Token 分别更新。手动、启动和后台刷新失败时，只能沿用同一账号、身份和档案路径下最后一次有效的 Token 数据，标明未更新。首次读取失败显示缺失。重新取得有效结果时允许数值下降或归零。前后台结果乱序到达时，分别比较额度成功、Token 成功和 Token 尝试时间。
- **重置卡。** 总数以 `resetCredits.availableCount` 为准，到期明细可能只返回一部分。套餐到期日期来自用户手动登记，与额度重置时间、重置卡到期时间分别处理。

### 账号切换、CLI 与 Skill

- **切换账号。** 先刷新目标账号额度并核对身份。额度读取失败或身份不匹配时阻止切换。Token 历史缓存不能替代本次额度读取。通过预检并由用户确认后，才可执行实际桌面切换。
- **CLI。** `switchgpt quota` 查询各账号额度，`switchgpt usage` 另含各账号 Token 摘要和每日记录。要复算全账号总览，需按上述规则汇总 `accounts[].usage`。两者默认实时只读，`--cached` 读取快照。逐账号检查 `status`，缓存中的 `partial` 可能带有上次成功的 Token 记录。`switchgpt refresh` 会写入快照并可能续期托管凭据。
- **Skill。** 在仓库的 `skills/switchgpt-accounts/` 维护只读查询，在 `skills/switchgpt-usage-plan/` 维护使用计划。全局 `~/.agents/skills/<名称>` 链接到 `~/projects/SwitchGPT/skills/<名称>/`，`~/.codex/skills/<名称>` 再链接到该全局入口。更新后核对实际链接和读到的正文。

## 开发、验证与交付

1. **核对基线。** 开工先执行 `git fetch origin main`，核对本地 `main` 与 `origin/main` 的提交及差异。仅在本地落后且主工作区干净时快进同步。若本地领先或分叉，先核清额外提交的归属，禁止夹带无关提交或覆盖本地工作。
2. **选择任务工作区。** 修复缺陷、开发新功能、重构、修改文档或项目规则都在临时 worktree 中进行。先用 `git worktree list` 核对已有任务。
   - 继续同一任务时，在原分支和 worktree 中追加修改、复验和提交。
   - 开始独立任务时，从最新本地 `main` 创建专用分支和 worktree。并行任务各自开发、验证和提交。用户指定其他基线或目标时按当次要求执行。任务分支默认只保留在本地，无需 PR。
3. **提交前检查。** 审查实际差异和暂存范围，运行受影响的检查及 `git diff --cached --check`。执行 `./Scripts/audit-public-repo.sh` 并确认内容扫描实际运行。若脚本指定的 `rg` 不可用，使用 PATH 中的 `rg` 按脚本的范围与模式补扫。扫描异常、漏扫或命中尚未排除时，先处理再提交。
4. **报告并确认。** 在任务 worktree 提交，向用户说明任务分支和提交、开发基线与远端提交、交付目标、改动、验证结果以及失败和未验项。保留分支和 worktree，等用户明确同意后才集成。用户对本次交付说「合并」即授权本地合入、普通推送 `origin/main` 和本次任务清理。用户明确仅合本地时跳过推送。其他分支推送、版本发布按用户明确授权执行。
5. **交付前复核。** 同意后再次 `git fetch origin main`，检查源分支、目标分支及工作区状态。在 `~/projects/SwitchGPT/` 用 `git branch --show-current` 确认实际检出 `main`。若基线、任务提交或目标变化，复核差异，重跑受影响的检查，说明变化并重新取得同意。内容相同只确认一次。
6. **集成和推送。** 合入已确认的任务提交。推送前用 `git log --oneline origin/main..main` 和 `git diff --stat origin/main main` 复核全部待推内容。按授权执行 `git push origin main`，禁止强推。推送后重新获取远端引用，核对 GitHub 上的提交，用 `git merge-base --is-ancestor <任务提交> origin/main` 确认远端覆盖本次修改。
7. **安装与验收。** 功能改动合入后，按下文「功能改动后的本机安装」完成安装和实际界面验收。纯规则或文档修改核对原文、引用、实际入口和差异，跳过应用安装。
8. **清理并报告。** 交付时自动清理本次任务，保留其他任务的工作区和分支。
   - 确认本次提交已进入 `origin/main`（仅本地交付时核对指定的本地目标）且适用的验收通过。检查本任务 worktree 的已跟踪、未跟踪和忽略文件及使用依赖。
   - 确认没有待保留内容或占用后，清理本轮临时验证资源，用 `git worktree remove` 移除工作区，再用 `git branch -d` 删除对应的本地任务分支。
   - 回读 Git 登记、分支和目录，报告实际结果。验收受阻、核对或清理失败时，说明原因、保留对象和复查时机。

### 验证入口

- 行为变化要核对对应测试和边界条件，缺少覆盖时补针对性用例。按改动范围运行 `xcrun swift test` 或相关专项检查。缺少 XCTest 时可用 `bash Scripts/check-token-activity-summary.sh`、`bash Scripts/check-account-details.sh`、`bash Scripts/check-accounts-cli.sh`、`bash Scripts/check-local-project-state.sh`，分别报告实际覆盖范围。涉及切换安全时先执行 `swift build --product SwitchGPTBootRecovery`，再运行 `swift run SwitchGPTSafetySimulator matrix`。

## 功能改动后的本机安装

- 从 `~/projects/SwitchGPT/` 运行 `./script/build_and_run.sh`。脚本会构建、安装或更新 `/Applications/switchgpt-sly.app`，并启动它。只运行 `swift build`、打开 `.build/dev-app` 中的临时包，或只提交代码，都不算完成本机交付。
- 更新时必须先构建和验证新包，再停止旧的 `switchgpt-sly` 进程、替换应用，并保留可恢复的旧包。不能删除或覆盖 `~/Library/Application Support/SwitchGPT-sly` 中的账号数据；安装失败时恢复原应用。
- 安装后核对 `/Applications/switchgpt-sly.app` 的实际运行路径、已添加账号和本次修改的可见行为，并报告构建、测试、安装及验收结果。若因环境限制无法完成安装或验收，要明确说明，不能声称功能已可在已安装应用中使用。
