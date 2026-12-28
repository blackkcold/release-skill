# Release Skill

[![CI](https://github.com/blackkcold/release-skill/actions/workflows/ci.yml/badge.svg)](https://github.com/blackkcold/release-skill/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/blackkcold/release-skill)](https://github.com/blackkcold/release-skill/releases)
[![License: MITNC-1.0](https://img.shields.io/badge/License-MITNC--1.0-blue.svg)](LICENSE)
[![Agent Skills 2.0](https://img.shields.io/badge/Agent%20Skills-2.0-blue)](https://agentskills.io)
[![OpenCode](https://img.shields.io/badge/OpenCode-ready-green)](https://opencode.ai)
[![Version](https://img.shields.io/badge/version-4.5.0-blue)](CHANGELOG.md)

面向 AI 编码 Agent 的通用发版技能。按项目约定分析变更、更新版本和 CHANGELOG、提交、构建、生成自更新包、打标签、发布及验证。

**v4.5.0 新增 README 策略。** 可使用 product-only README + 动态徽章与可选只读检查；旧配置继续兼容。升级前请核对 [README 与徽章策略](release/references/readme-and-badges.md) 和 [迁移说明](release/references/migration.md)。

支持已文档化的 OpenCode、Codex 接入，以及 Gemini CLI 等兼容技能格式的宿主；具体使用仍受[当前许可证](LICENSE)约束，格式兼容不代表授权。

## 适用场景

- 要更新 SemVer、CHANGELOG 并拟定 GitHub Release，但暂不发布：先运行只读 `plan --json`。
- 要给 macOS Sparkle 应用或其他支持的程序准备更新源和差分包：先核对构建和更新配置，再获得发布授权。
- 发版中断后希望续跑，而不是重复提交、推送和上传：核对状态后授权 `resume`，并用 `verify` 检查 tag、产物及更新源。

Agent 可先预览 [release/SKILL.md](release/SKILL.md)，也可用支持 Agent Skills 的 GitHub CLI 执行 `gh skill preview blackkcold/release-skill release`（只读，不安装或发布）。这不是远程 MCP 服务，也不提供签名密钥。

## 它解决什么

- **先计划** — 分析提交、建议 bump、列出脏文件、构建命令、更新包预期。
- **一次说清计划和权限** — 同时列出计划与实际动作，已确认的相同范围不重复询问。
- **先准备再推送** — 首次推送前检查版本文件和工作区。只把本次生成的已跟踪文档纳入 `release:` 提交。
- **双轨** — develop 预发布（`vX.Y.Z-dev.N`）与 main 稳定版；stable 只接收已验收的 `cherry-pick -x`。
- **差分优先** — 构建前先把上一版产物就位；退回完整包必须写明原因。
- **可续跑** — 状态文件在仓库外，阶段跟踪 + 目录锁 + 幂等 tag/Release/资产。
- **README 免维护** — product-only README 发版时跳过版本修改，运行内置规则与项目只读检查；major 版本标记独立准确性审查。
- **可验证** — 发版后检查 tag 指向、资产 sha256、feed 版本、差分存在性。

## 安装

```bash
git clone https://github.com/blackkcold/release-skill.git
cd release-skill
./install.sh                 # OpenCode（默认）
./install.sh --host codex    # Codex
./install.sh --dir ~/.config/opencode/skills/release
```

安装器会把 `release/` 复制到宿主技能目录，并把旧安装备份到 `${XDG_CONFIG_HOME:-~/.config}/opencode/backups/release/<timestamp>/`。

## 命令

```bash
bash <skill>/scripts/release.sh doctor
bash <skill>/scripts/release.sh plan --json
bash <skill>/scripts/release.sh run --yes
bash <skill>/scripts/release.sh resume --yes
bash <skill>/scripts/release.sh verify
bash <skill>/scripts/release.sh rollback --version v1.4.0 --dry-run
bash <skill>/scripts/release.sh version
```

| 命令 | 作用 |
|---|---|
| `doctor` | git / remote / provider 认证 / 配置 / 依赖 / 磁盘 / 分支 / 版本同步 |
| `plan` | 只读计划；`--json` 供 Agent 渲染计划页 |
| `run` | 执行；Gate 1 + Gate 2 确认后加 `--yes` |
| `resume` | 从最后一个未完成阶段继续 |
| `verify` | tag、资产、sha256、feed、差分 |
| `rollback` | 只预演修正方案，不删除 Release、资产或标签 |
| `version` | skill 版本 |

退出码：`0` 成功、`10` 配置、`11` 预检、`12` 计划/版本、`13` 构建/feed/差分、`14` 发布、`15` 验证、`20` 中止。

## 计划示例

```
📋 发版计划
  目标:     stable (main)
  版本:     v1.3.2 → v1.4.0 (minor)
  变更:     12 提交 + 2 个未提交文件
  构建:     swift build -c release
  更新包:   sparkle；上一版产物可获取，预期差分
  Release:  MyApp v1.4.0 / structured-cn / 正式 Release
  Provider: github (owner/repo)
  配置:     .release.json
```

## 报告示例

```
📋 发版报告
  ✅ 版本:   v1.4.0 (正式 Release)
  ✅ 目标:   stable (main)
  ✅ Release: https://github.com/owner/repo/releases/tag/v1.4.0
  ✅ 更新包: 差分 1 个（sparkle，0.9MB / 完整包 10.2MB）
  ✅ 收尾:   工作区干净
```

## 架构

```
Core        版本、文档、提交、tag、状态、验证、报告
Provider    github | none（gitlab 只留契约，未实现）
Build       Swift / Node / Rust / Go / Python / Make / Gradle / Flutter / Elixir / custom
Feed        none | sparkle | electron | tauri | custom
Notes       auto | simple | bilingual | changelog | structured-cn
Host        opencode | claude | codex | gemini | cli
Config      .release.json → release.config.json → XDG 全局 → 旧路径 → 默认
```

`SKILL.md` 是操作手册，细节在 `release/references/`：

- `config.md` — 全部字段与默认值
- `adapters.md` — provider / build / feed / notes / host 契约
- `readme-and-badges.md` — product-only README 策略、动态徽章与旧式迁移
- `delta.md` — seed、check、Sparkle / Electron
- `troubleshooting.md` — doctor、退出码、resume、rollback
- `migration.md` — v4.5 升级注意与历史兼容

## 差分更新

构建产物通常被 gitignore，新 worktree 或 CI job 默认没有上一版产物；feed 生成器不会报错，只会静默退回完整包。

```bash
bash release/scripts/seed-update-artifacts.sh --previous v1.3.2
RELEASE_VERSION=v1.4.0 bash scripts/appcast.sh
bash release/scripts/check-update-delta.sh --version v1.4.0 --feed release/appcast/appcast.xml
```

- `delta_strategy: auto`：允许完整包，但计划与报告必须写明原因。
- `delta_strategy: always`：本地构建没有差分就在推标签前停止；标签触发构建时须由 CI 在发布前把关。

## PR 流程

`pr_flow: auto` 查询 GitHub 分支保护，不凭工作流目录判断。需要 PR 时，版本检查完成后才推 `release/X.Y.Z`。获准 squash 合并后，比对合并提交与构建源码的 Git 树；不一致就停止打标。

`ci_mode: auto` 保留本地构建。CI 负责构建和上传时设为 `ci`。`tag_strategy: local` 保留附注标签，项目允许 GitHub 基于已同步提交创建标签时可选 `provider`。两种方式都不能绕过仓库规则。

## 配置

最小 `.release.json`：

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

完整说明见 [release/references/config.md](release/references/config.md)。

## 开发

```bash
bash tests/run.sh
bash scripts/check-version-sync.sh
```

测试使用 fixture 仓库与 `gh` stub，不访问网络。

## 变更记录

见 [CHANGELOG.md](CHANGELOG.md)。

## 安全

见 [SECURITY.md](SECURITY.md)。

## 贡献

见 [CONTRIBUTING.md](CONTRIBUTING.md)。

## License

[MITNC-1.0（MIT + NO CLAUDE）](LICENSE)。这是源码公开许可，不是 OSI 认可的开源许可；适用于本仓库当前版本中项目自有内容，不撤销此前版本已授予的许可。第三方内容仍适用其原许可。
