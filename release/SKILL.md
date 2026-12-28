---
name: release
description: "Plan, execute or verify safe software releases for shell-capable agents: SemVer bump, changelog, GitHub Release, Sparkle/appcast/blockmap delta updates, resume interrupted publishing, and rollback previews. Use for 发版、发布 Release、版本升级、同步 main、差分更新、失败续跑和发布验收。Respect required approvals; plan is read-only."
license: LicenseRef-MITNC-1.0 (see LICENSE)
compatibility: opencode, codex, gemini-cli, macOS, Linux; use subject to LICENSE
metadata:
  version: "4.5.0"
  author: blackkcold
  repository: https://github.com/blackkcold/release-skill
  tags: "release, versioning, git, github, ci-cd, automation, delta-update"
---
# Release — 通用发版助手

先分清只读检查、准备计划和执行发版。`run` 与 `resume` 可连续触发提交、推送、PR、合并和发布；没有覆盖这些动作的授权，不启动整条链。

每步先问「本项目需要吗？已经完成了吗？」不需要就跳过；已有结果能证明对应本次版本、源码和目标，就复用；需要且未完成才执行。信息不足只补查缺口，明确禁止就停止相关动作。换工具不改变权限。

## 何时使用

- 中文：发版、发布、准备发版、更新版本、发版 vX.Y.Z、大版本、重大更新、同步 main
- English：release, bump version, publish, create release
- 自更新：差分更新、增量更新、appcast、blockmap

## 核心原则

1. **一致性** — Release Note 的标题、格式、分组跟随最近历史 Release；配置只是 fallback。
2. **只提交本次生成、已跟踪且明确获准的文档**。已有暂存或未暂存改动先停，不并入、不代为清理、不用 `ignore_dirty` 绕过检查。无关且按项目约定忽略的未跟踪产物不进入提交。
3. **一次说清计划和权限** — Gate 1 核对计划，Gate 2 逐项核对实际动作。可以一次确认；已明确批准的相同范围不再询问。范围、目标或风险变化时再确认。
4. **核查工作区与收尾** — 发版收尾不能只看 `git status`：须同时核对当前工作区已跟踪/未跟踪/ignored 项、本地长期分支与远端同步、同一仓库的其他工作树。`git status` 不列 ignored 产物，脚本的“收尾通过”只代表当前工作区未忽略改动已干净，不代表工作区已收尾。发现残留时只在报告中列出路径、体积、归属与恢复方式作为「可清理项」；不自动删除、不改写用户文件、不调宽忽略范围；获准清理时按 `git-cleanup` 的只读清单与分级授权执行。
5. **双轨不混** — 有 dev 线时默认发 develop；进入 main 只允许已验收提交 `cherry-pick -x`，禁止整支合并。
6. **差分优先** — 构建前先让上一版产物就位；退回完整包可以，但必须写明原因，不许静默降级。
7. **单一版本源** — 以项目约定为准。先列清对外版本、独立构建号、清单、锁文件、更新源和变更说明。只有发布本 Skill 时才以 `release/VERSION` 为准，同步 `metadata.version`、plugin.json、CHANGELOG 与 tag。
8. **对外数字只取线上产物** — 体积、哈希、构建号、最低系统版本等面向用户的数字，必须从已发布资产下载后计算，或读 CI 构建日志。本地构建目录常有残留，产物与干净构建不一致。注意：`verify` 只比对「本地产物 ↔ 远端 digest」，属等价校验，不证明文档里的数字取自线上产物。
9. **输入缺失必须显式说明** — 以「上一个 tag / 上一版产物 / 构建号文件」为输入的判断，输入不存在时必须在 Gate 1 计划页写明「该项无输入，未校验」及原因，不得当作通过。这是 Agent 必须遵守的约定，脚本本身不计算闸门状态；项目自有 CI 闸门应各自输出 PASS / FAIL / SKIP，SKIP 必须在 Gate 1 披露。
10. **README 免维护优先** — 普通发版不向 README 写入版本号、更新日志、SHA、构建号或发版说明；优先使用 shields 动态 release 徽章与通用 Releases 链接。`readme.mode=product-only`（或 `auto` 解析为产品型）时，docs 阶段跳过 README 修改、拒绝 README 出现在 `version_files`，并运行内置规则与可选 `readme.check_command`。major 升级（`bump=major` 或主版本号上涨，且 `readme.review_on=major`）必须在 Gate 1 先独立判断 README 是否仍准确，并在报告中记录结论；需要更新时走独立 docs PR，只改产品说明。旧式硬编码 README 按 `references/readme-and-badges.md` 一次性迁移，不在每次发版手改。


## 入口

所有命令都在项目根目录执行：

```bash
bash <skill>/scripts/release.sh <command> [options]
```

| 命令 | 作用 |
|---|---|
| `doctor` | git / remote / provider 认证 / 配置 / 依赖 / 磁盘 / 分支 / 版本同步 |
| `plan` | 只读分析，输出计划；`--json` 供 Agent 渲染计划页 |
| `run` | 执行；Agent 在 Gate 1 + Gate 2 确认后调用 `run --yes` |
| `resume` | 从最后一个未完成阶段继续 |
| `verify` | 校验 tag、资产 sha256、feed 版本、差分 |
| `rollback` | 仅使用 `--dry-run --version <tag>` 预演修正版或恢复旧 feed 的方案；正式回滚已停用（退出 20），保留 Release、资产和 tag |
| `version` | 打印 skill 版本 |

常用选项：`--version vX.Y.Z`、`--target auto|develop|stable`、`--repo-dir`、`--json`、`--update`、`--skip-build`、`--skip-release`、`--through`。

`run --dry-run` 和 `resume --dry-run` 只输出计划，不提交、推送、创建或合并 PR、打标签、上传或发布。预演不授予网络或凭据访问权限。`--yes` 仅传递已取得的两道确认；`--force` 是兼容参数，两者都不能解除保护或启用删除。

退出码：`0` 成功、`10` 配置、`11` 预检、`12` 计划/版本、`13` 构建/差分、`14` 发布、`15` 验证、`20` 中止。


## 工作流

### 1. 了解项目

读项目发版说明、现有配置、最近成功发布及实际触发事件。用 `doctor` 补查缺失的环境信息，用 `plan --json` 核对计划。项目已有经过验证的构建、签名、公证、发布工具时沿用它，不把专用步骤写进通用脚本。

- 分开判断：谁能推分支、谁能建标签、谁负责构建、谁创建 Release、谁上传资产。只有 lint 的工作流不负责打包。没看到 CI 也不代表可以直推。
- 对每个必需检查，找**同一源码、配置、平台和目标**的有效结果。已通过不重做，进行中等待，失败看原因，没证据才补做。`test_command`、`release_command` 仅作项目线索，主脚本不自动运行它们。核查命令副作用后按授权执行，不能把「已配置」写成「已通过」。

### 2. 准备发行

**首次推送前完成所有需要入库的改动。** 核对项目版本源、构建号、清单及锁文件、发行说明和必要代码。独立构建号不等于语义版本；`version_files` 只处理支持的已跟踪文件，其他格式先用项目工具生成并单独核对提交。不要推送一个半成品来触发 CI，再补版本。

`docs → commit → clean` 只处理本次生成的变更。若已有用户改动，先列出并停下，不暂存、不清理。用 `run --through clean` 可停在第一次推送前；这仍会写文件、提交并可能切换分支，不是预演。核对计划与权限后才开始执行。

- README 默认免维护：docs 阶段只更新 CHANGELOG/version_files；`product-only` README 跳过版本改动，旧式硬编码 README（含写死版本、静态 tag 链接、构建号、SHA-256 或更新日志）会被 `auto` 识别为 `legacy`，先按 `references/readme-and-badges.md` 迁移，不要继续手改。
- major 升级必须在 Gate 1 先独立判断 README 是否仍准确（功能、安装、兼容性、链接、截图），再决定是否需要独立 docs PR；不需要时也在报告中记录 `major review: no change`。

### 3. 执行发行

1. 需要 PR 时才推发版分支并创建或复用对应 PR。无需 PR 时先完成本地准备，之后只同步一次目标分支。`--through pr` 不授权合并。
2. 本地负责：`seed → build → feed → delta`。复用外部构建前，核对源码、版本、签名、平台与资产摘要后才用 `--skip-build`；它不跳过 feed。构建若嵌入提交号，squash 后仅 Git 树一致还不够，须在最终提交上由项目工具构建。
3. CI 负责：确认触发条件和产物位置后用 `ci_mode=ci`，不在本地重复取件、构建、生成 feed 或上传。标签触发且 CI 创建 Release 时，使用 `--through push_tag` 后等待，核实结果再 `resume`。CI 尚未产出不等于失败，不要抢发或重触发。只有平台建标签已获准且 CI 能由该事件触发时才组合使用 `tag_strategy=provider`。
4. 核实检查与合并授权。PR 合并后核对远端目标提交与构建源码；不一致就停。同步目标分支后才打标、创建或复用 Release、补缺失资产。

**例：仅本地 Git 标签推送受限。** 先核实限制是工具能力还是仓库政策。项目允许 GitHub 建标签且已授权时，首次执行前设置 `{"provider":"github","tag_strategy":"provider"}`。分支同步后，以完整提交号执行 `gh release create <tag> --target <sha> …`，再核实远端标签实际指向。若远端已存在同名标签，核对一致后用 `--verify-tag`。仓库禁止、保护规则不明或目标不一致时停止；不要把推送失败当作另一路径的授权。

### 4. 确认交付

核对远端目标分支、标签实际提交、Release 状态和正文、资产名与摘要、项目要求的签名及更新源。再检查本地分支、暂存区、未提交和未跟踪文件，确认本次授权交付无遗漏。远端已经发布但本地未收尾时，分别报告，保留现场，只补缺项。`verify` 校验范围见下文，不能替代客户端验签。

交付核对完成后，按以下只读步骤做发版后收尾并写入报告：
1. 当前工作区：`git status --porcelain -uall` 与 `git status --porcelain --ignored=matching`，量化未跟踪与 ignored 残留；
2. 本地分支：`git branch -vv` 核对当前分支、目标线与长期分支相对 `origin` 的 ahead/behind，标出已合入短命分支与待同步分支；
3. 其他工作树：`git worktree list --porcelain` 并逐个检查其他工作树的分支、状态与占用；
4. 报告必须列出「发版后收尾」：可清理项、需决策项、未执行项。清理或同步属于新的独立授权，按 `git-cleanup` Phase 0–5 先出只读清单再分级确认；不得用 `git clean`、自动删除或把脚本的“收尾通过”写成工作区已干净。本机无 `git-cleanup` 时按同等只读步骤核对。

### Gate 1 — 计划页

Agent 调用 `release.sh plan --json`，渲染：

- 目标线（develop / stable）与分支
- 上一版 → 本次版本，bump 理由（BREAKING / feat / 其余）
- 提交数、待提交文件（逐条）、`ignore_dirty` 排除项
- 构建命令、feed 类型、差分预期或完整包原因
- README 策略（`readme`：mode、writePolicy、`majorReviewRequired`、可选 check_command）；major 审查需要时先完成独立判断
- PR 流程、标签策略、CI 实际职责、Release 标题与格式、所需资产及各自负责方

计划确认不授权提交、上传或发布。核对 Gate 2 后才可在已授权范围内执行；`--yes` 不能代替确认。

### Gate 2 — 执行范围

列明仓库、分支、版本、文档、提交、构建与签名、联网取件、推送、PR 创建、PR 合并、tag、Release 和资产清单。逐项核对，尤其不能从创建 PR 推断获准合并。README 策略为 product-only 时不列 README 修改；major 审查判定需要更新时，单独列明 docs PR。可以在同一次确认中列明所有动作；缺少其中任何必要授权时只给计划。`--skip-release` 不代表不会提交、合并或推送。


## 配置

优先级（后者覆盖前者）：

1. `release/config/default.json`（内置）
2. `~/.config/opencode/release.json`（旧路径，仍读取，打印弃用提示）
3. `${XDG_CONFIG_HOME:-~/.config}/release-skill/config.json`
4. 项目 `release.config.json`
5. 项目 `.release.json`

最小配置：

```json
{
  "schemaVersion": 1,
  "provider": "auto",
  "branch_model": "auto",
  "stable_branch": "main",
  "dev_branch": "develop",
  "update_feed": "auto",
  "notes_style": "auto",
  "delta_strategy": "auto"
}
```

完整字段、默认值、兼容字段见 `references/config.md`；适配器契约见 `references/adapters.md`；README 与徽章策略见 `references/readme-and-badges.md`。

README 策略配置示例：

```json
{
  "readme": {
    "mode": "product-only",
    "review_on": "major",
    "check_command": "python3 -m unittest scripts/tests/test_readme_assets.py scripts/tests/test_release_docs.py"
  }
}
```

### 目标线

- `branch_model: auto`：只有「dev 分支存在」且「有 dev tag 或显式 target_branch」才走双轨；普通仓库默认单轨。
- 显式 `--target develop|stable` 覆盖配置。
- stable 版本独立判定，不继承 dev 版本号。

### 版本判定

`BREAKING_COUNT > 0` → major；`FEAT_COUNT > 0` → minor；其余 → patch。
非 Conventional 前缀不猜语义，统一 patch。显式 `--version` 优先。


## 适配器

| 层 | 可替换点 | v4.4 |
|---|---|---|
| Provider | Release / PR / 认证 / 资产 | `github`、`none`；`gitlab` 明确报未实现 |
| Build | 项目类型与命令 | Swift / Node / Rust / Go / Python / Make / Gradle / Flutter / Elixir / custom |
| Feed | 自更新 feed 与差分 | `none` / `sparkle` / `electron` / `tauri` / `custom` |
| Notes | Release Note 格式 | `auto` / `simple` / `bilingual` / `changelog` / `structured-cn` |
| Host | 渲染与提问 | Agent 展示计划；CLI 文本；CI 同样须有两道确认，不能默认 `--yes` |

新增适配器只改对应 lib，不改主流程。


## 差分更新（关键）

上一版产物通常被 gitignore，新 worktree / 新 CI job / 另一台机器默认没有它。feed 生成器不会报错，只会静默退回完整包。

```bash
# 1. 取上一版产物（可能联网并写入本地；须获授权，落点必须被 gitignore）
bash scripts/seed-update-artifacts.sh --previous vX.Y.(Z-1)

# 2. 生成 feed（项目命令）
RELEASE_VERSION=vX.Y.Z bash scripts/appcast.sh

# 3. 判定
bash scripts/check-update-delta.sh --version vX.Y.Z --feed <feed> --archive <dir>
```

- `delta_strategy=auto`：上一版目标目录没有匹配包，且无法取得可校验的旧包时，可退回完整包。Gate 1 说明缺失的输入和原因，Gate 2 核对实际动作，报告记录最终结果。
- `delta_strategy=always`：本地生成时没有差分就在推标签前停止；标签触发 CI 时必须由 CI 把关，脚本事后核对，不能承诺远端没有标签。
- 上一版产物须有配套的 `<文件名>.sha256` 且摘要一致。来源缺校验文件就跳过该包，不下载或复制它。**目标目录里任一匹配包缺校验、校验失败或是链接，整批保留并停止**；即使另有好包或使用 `auto` 也不继续构建。续跑复核已完成的就位阶段，不凭旧结果放行。
- 下载中断或校验失败的文件不得发布。不擦除旧资产、共享缓存或不明来源的锁；临时文件按宿主策略隔离并保留恢复路径。

详见 `references/delta.md`。


## 状态、续跑与回滚

状态文件：`${XDG_STATE_HOME:-~/.local/state}/release-skill/<repo-id>.json`

```bash
bash scripts/release.sh plan --json
bash scripts/release.sh resume --dry-run
bash scripts/release.sh rollback --dry-run --version v1.2.3
```

首次执行在取得发版锁后、发生写入前把计划保存为状态内的原子快照：上一版标签及提交锚点、基准候选、提交数、`bump` 结论和源码 HEAD。`resume` 直接读取快照，不再根据已包含本次标签的 Git 历史重新推断；预览、PR 描述和报告保持原结果。

续跑前复核仓库、分支、生成文件、构建输入、资产摘要及未完成阶段；基准标签、HEAD 或快照变化时停止，不能沿用旧计划继续。缺少或损坏快照的未完成状态会明确提示，确认后只能 `--restart` 归档旧状态并重新计划；归档不撤销已发生的远端动作。已完成的历史状态与 `verify` 不受影响。上次调用超时，先查实际 PR、合并提交、标签和 Release，不重新从头执行。状态或锁归属不清先停，不手动删锁。`--update` 仅在获准后更新已有 Release 的标题或说明。先核对整批资产：只上传缺少的文件，同名 SHA-256 一致则跳过，不一致或未知停止，不重传、不覆盖。


## PR 流程

- 受保护分支始终走 PR；必须先确认实际流程为 `always`，不能仅凭存在或缺少 `.github/workflows` 推断是否受保护。保护状态不明或配置会直推时停止。
- 场景 A：`release/X.Y.Z → 目标线`，获准且满足仓库要求后才可合并；CI 通过不等于合并授权。有冲突停止并给摘要。
- 场景 B：发版后只输出可清理清单（本轮分支、已合入本地分支、落后远端的长期分支、其他工作树、未跟踪文件、ignored 构建产物及体积），不自动删除；需清理时转入 `git-cleanup` 的只读采集与三档授权（批量/逐项/逐路径），`git-status-check` 仅作只读旧入口。
- 合并后只快进到核实过的合并提交，禁止直接推受保护分支。项目若不允许 squash，走项目既有合并机制。


## 错误处理

| 场景 | 处理 |
|---|---|
| 无变更 | 停止，提示无需发版 |
| 版本格式 / 未递增 | `validate-version.sh` 报错，给正确格式 |
| 工作区不干净 | 停止，列明文件和暂存状态，交用户单独处理；不扩大忽略范围 |
| 构建失败 | 保留状态，`resume` 续跑；不改源码 |
| 未完成状态缺少或损坏计划快照 | 核对已执行动作后用 `--restart` 归档并重新计划；不从当前标签猜测 |
| 上一版产物取不到 | 目标无匹配包时 `auto` 明确报完整包与原因，`always` 停止；目标已有未通过校验的包则停止并保留现场 |
| feed 无本版版本号 | 停止，检查 feed 命令与版本注入 |
| Release 失败 | 给原因与手动兜底命令；状态可续跑 |
| PR 冲突 / CI 失败 | 展示摘要与诊断；需改源码则停 |
| 请求删除旧版本或强制回滚 | 停止，仅预演可恢复替代方案，`--yes --force` 也不删除 |
| 上一版 tag 解析异常 | `git describe` 只返回祖先 tag；结果与任何 version 文件/上一次 Release 不一致时，必须在 Gate 1 写明实际解析值，不得静默采用 |
| 远端资产无 digest | 发布时同名即停；只读核查只能确认存在，内容未验证，不判通过 |
| 部署报资产缺失但上传成功 | 先只读复查清单与摘要；不重复上传或重新部署 |
| README product-only 规则或 check_command 失败 | docs 阶段停止；修正 README 或按 `readme-and-badges.md` 迁移，不写入版本号/更新日志 |


## 发布事实核对

`verify` 只在摘要可得且匹配时证明对应资产内容一致。体积、哈希、构建号等对外数字须在获准后另行核查：

| 核对项 | 来源 |
|---|---|
| 资产清单与体积 | 发布平台的资产清单接口（GitHub：`gh release view <tag> --json assets`） |
| 哈希 / 容器完整性 | 下载后的资产本身 |
| feed 版本号与构建号 | 下载后的 feed 文件 |
| Release 正文 | 下载后的 notes 文件，解析首行副标题 |

`verify` 优先使用同版本发行记录，不拿今天的 HEAD 判断历史标签。没有记录会标明未独立核实。只比对选中的资产，不保证发现额外文件；CI 模式检查远端名称和摘要是否存在，不证明内容与本地一致。缺摘要不算通过，本地 feed 检查不等于客户端验签。


## 参考文件（按需加载）

- `references/config.md` — 全部字段、默认值、配置优先级、兼容字段
- `references/adapters.md` — provider / build / feed / notes / host 契约与扩展方式
- `references/readme-and-badges.md` — README 免维护策略、动态徽章规则、major README 审查、旧式 README 迁移
- `references/delta.md` — 差分产物、校验、Sparkle / Electron 细节
- `references/troubleshooting.md` — doctor 检查项、退出码、resume / rollback
- `references/migration.md` — v4.5 升级注意与历史兼容

## 输出

优先渲染「发版计划页」与「发版报告页」；文本只留结论。报告含：两条线结果、tag/Release 链接、差分数量与节省比例（或完整包原因）、cherry-pick 清单、README 策略与 major 审查结果（`product-only` / `legacy`、是否需要更新、是否已检查）、发版后收尾（当前工作区 tracked/untracked/ignored、本地/远端分支同步、其他工作树、可清理项清单；每项含路径/大小/归属/恢复方式）。未实际清理或同步时明确写「未执行」，不得把脚本的「收尾通过」写成工作区已干净。
