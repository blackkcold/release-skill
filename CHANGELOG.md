# Changelog

All notable changes to this project are documented here.

## [Unreleased]

## [v4.5.0] - 2026-12-22

### Added

- README policy: `readme.mode` (`auto` / `product-only` / `legacy`), `readme.review_on` (`major` / `never`), and optional read-only `readme.check_command`.
- `product-only` skips README writes during the docs stage, rejects README in `version_files`, checks for hardcoded version/tag-link/build-code/checksum/changelog patterns, and supports project-specific contract checks.
- Plan and report expose the resolved README mode, write policy, review requirement and check command; major releases flag an independent README accuracy review.
- Added `references/readme-and-badges.md` covering dynamic shields badges, generic Releases links and one-time legacy README migration.

### Migration

- Existing configurations keep working. In `auto`, a README becomes `legacy` when it is a version target or contains hardcoded release content; otherwise it resolves to `product-only`. See `release/references/migration.md`.

## [v4.4.1] - 2026-12-16

### Fixed

- 首次执行在取得发版锁后、发生写入前一次性保存冻结计划：上一版标签与提交锚点、基准候选、提交数、`bump` 结论和源码 HEAD。`resume` 直接读取快照，不再从已经包含本次标签的 Git 历史重新推断；标签创建或推送后的预览与报告保持原结果。
- 续跑期间基准标签、HEAD 或快照变化会停止执行；缺少或损坏快照的未完成状态提示核对并用 `--restart` 归档后重新计划。历史已完成状态与 `verify` 不受影响。

## [v4.4.0] - 2026-12-16

本版有较大变更。升级前请核对发版分支、构建归属和标签创建方式；有未完成的旧版发版时，先核实已经执行的步骤，不要直接重跑。

### 发版顺序

- 首次推送前，统一检查已声明的版本文件、CHANGELOG、提交内容和工作区。缺失的版本文件不会再被静默跳过。
- GitHub 的分支保护与 CI 构建分开判断。仅有工作流目录不代表必须创建 PR，也不代表 CI 会构建发行包。
- 默认保留本地附注标签。若项目允许 GitHub 建标签，可显式选择 `tag_strategy: "provider"`，由 GitHub 在已同步的完整提交号上创建 Release 和标签。

### 续跑与交付

- PR 合并前核对来源，合并后比较 Git 树。若源码变了，停止使用旧产物，不打标签。
- 续跑核对提交、构建输入及已记录的资产摘要。只补缺失资产，同名但摘要不同或无法确认时保留原件并停止。
- 旧包须配套 SHA-256 校验文件；不能验证的目标包不会参与差分。收尾检查分支同步和剩余改动，不再把未收尾的发布标成完成。

### 升级注意

- `ci_mode: "auto"` 不再凭目录跳过本地构建。由 CI 负责构建、上传的项目请明确设置 `"ci"`，并核对触发事件和所需资产。
- `rollback` 仅保留 `--dry-run` 预演。旧状态缺少必要证据时先人工核对，不删除标签、发行版或历史资产。
- [迁移指南](https://github.com/blackkcold/release-skill/blob/v4.4.0/release/references/migration.md) · [Configuration](https://github.com/blackkcold/release-skill/blob/v4.4.0/release/references/config.md)

**Significant changes in this release.** Review CI ownership, tag creation and incomplete runs before upgrading. The default still uses local annotated tags. Destructive rollback is disabled.

## [v4.3.0] - 2026-11-24

### Added

- `release.sh` entry point with `doctor`, `plan`, `run`, `resume`, `verify`, `rollback`, `version`.
- Provider adapter: GitHub and `none`; GitLab is a declared contract that fails loudly.
- Build adapter: Swift, Node, Rust, Go, Python, Make, Gradle, Flutter, Elixir, custom.
- Feed adapter: none, Sparkle, Electron, Tauri, custom.
- State file, directory lock, stage tracking, resume and idempotent tag/Release/asset handling.
- XDG configuration path, legacy path compatibility, `schemaVersion` and schema validation.
- Two-platform CI, fixtures, `gh` stub, delta checks and version-sync check.
- Self-release workflow: tag → zip asset → GitHub Release.

### Changed

- `branch_model: auto` only treats a repository as dual-track when a dev branch exists **and** a dev tag (or explicit `target_branch`) exists.
- `SKILL.md` core is 219 lines; details moved to `references/`.
- Frontmatter follows agentskills.io: `version`, `author`, `tags`, `dependencies` moved under `metadata`.
- The clean gate also ignores `release.config.json`.
- Release commits are pushed to the target branch even without a PR.

### Fixed

- Differential updates no longer silently fall back to a full package: `delta_strategy=always` stops, `auto` reports the reason.
- Tag prefix parsing is no longer limited to `v`.
- `generate-notes.sh` accepts `--json`; `validate-version.sh` and `detect-project.sh` accept `--help`.

### Migration

See `release/references/migration.md`. Existing `.release.json` files keep working.

## [v2.0.0] - 2026-07-30

- Earlier simplified release skill. Preserved as a legacy tag; no `v4.2.0` tag was ever published from this repository.
