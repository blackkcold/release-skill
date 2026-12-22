# Migration

## v4.4.1 → v4.5.0

Optional README policy added; existing configuration files keep working. `readme.mode` defaults to `auto`: `legacy` when `README.md` is in `version_files` or contains hardcoded version/tag-link/build-code/checksum/changelog patterns, otherwise `product-only`. In `product-only`, the docs stage skips README writes, rejects README in `version_files`, validates forbidden README content, and runs optional `readme.check_command`. `readme.review_on=major` (default) adds a `majorReviewRequired` flag to plan/report so major releases first judge README accuracy; needed updates go through a separate docs PR (product wording only, no version/changelog). Legacy hardcoded READMEs should migrate once to product-only + dynamic shields release badges + generic Releases links; see `readme-and-badges.md`.

## v4.4.0 → v4.4.1

No configuration or CLI changes. An unfinished release started by v4.4.0 has no frozen plan snapshot, so `resume` stops with exit `11` instead of guessing from current tags. Check what has already run, then explicitly use `--restart` to archive the old state and create a fresh plan; this does not undo remote actions. Completed v4.4.0 records and `verify` are unaffected.

## v4.3.x → v4.4.0

**Significant changes.** The CLI, file layout and schema version remain the same. Review existing overrides before running:

1. Check who builds, signs and uploads. `ci_mode=auto` no longer infers CI ownership from a directory. For GitHub CI publishing on a tag push, configure `ci_mode=ci`, keep local tags, stop at `--through push_tag`, then resume after CI publishes. Do not start a competing release job.
2. `pr_flow=auto` reads GitHub branch protection at execution. Use `always` for a known PR requirement. For non-GitHub Git remotes, verify policy before explicitly selecting `never`.
3. `tag_strategy=local` is unchanged. Choose `provider` only if GitHub may create the tag and you have permission. Check the actual event that triggers CI; a platform-created tag is not interchangeable with a signed or annotated tag.
4. List all tracked version targets before the first push. Missing targets now stop the release. The previous package needs a matching `.sha256` sidecar. Release assets are not overwritten.
5. Finish or reconcile older runs first. Old state without the required evidence cannot be resumed automatically. Confirm which actions already happened before approving `--restart`; it archives state, not releases. Rollback is preview-only.

## Earlier migration: v4.2.0 → v4.3.0

v4.3 keeps the v4.2 workflow and scripts, but separates core from adapters and moves configuration to XDG paths.

## What changed

| Area | v4.2 | v4.3 |
|---|---|---|
| Entry | instructions only | `scripts/release.sh doctor/plan/run/resume/verify/rollback/version` |
| Config | `~/.config/opencode/release.json` | XDG path, legacy path still read |
| Provider | GitHub hardcoded | `github` / `none`; `gitlab` fails loudly |
| Branch model | `develop` existence implies dual | `branch_model: auto/single/dual`; auto needs a dev tag or explicit config |
| Feed | detection in the main flow | `update_feed` adapter; default `none` |
| Notes | `release_note_style` | `notes_style`; old key still read |
| Frontmatter | top-level `version` / `author` / `tags` / `dependencies` | agentskills.io fields; version under `metadata` |
| State | none | XDG state file + lock + resume |
| Tests | none | fixtures + gh stub + two-platform CI |

## Configuration mapping

Old keys keep working:

- `release_note_style` → `notes_style` (used when `notes_style=auto`)
- `target_branch` → still read; `branch_model` is the new switch
- `auto_merge` → `pr_flow`
- `update_feed` / `update_feed_command` → unchanged
- `delta_strategy` / `delta_max` → unchanged
- `ignore_dirty` → unchanged

New keys are optional. A v4.2 `.release.json` runs without edits.

## Install path

The skill is installed as a copy, not edited in place:

```bash
# OpenCode (default)
./install.sh

# Claude Code
./install.sh --host claude

# explicit directory
./install.sh --dir ~/.config/opencode/skills/release
```

Existing files are backed up to:

```
${XDG_CONFIG_HOME:-~/.config}/opencode/backups/release/<timestamp>/
```

`.bak-*` files from the old manual workflow are moved there by the installer.

## Behavior changes

1. `branch_model: auto` no longer treats a `develop` branch alone as dual-track. Add a dev tag or set `branch_model: dual` / `target_branch: develop`.
2. `provider: auto` resolves from `origin`. Repositories without a GitHub remote become `none` and only create a local tag.
3. `run` refuses to execute without `--yes` in a non-interactive session. Agents must show Gate 1 and Gate 2 first.
4. The clean gate also excludes `release.config.json`.
5. The release commit is pushed to the target branch even without a PR; with a PR it is merged before tagging.

## Compatibility

- Script names and `release/` layout are preserved.
- Existing `.release.json` files are not rewritten.
- `.claude-plugin/plugin.json` stays compatible; only the version and description are updated.
- No history rewrite, no force push.
