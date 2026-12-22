# Configuration

## Precedence

Later files override earlier ones; arrays replace, they do not merge.

1. `release/config/default.json` (bundled)
2. `~/.config/opencode/release.json` (legacy, still read; prints a deprecation notice)
3. `${XDG_CONFIG_HOME:-~/.config}/release-skill/config.json`
4. `<project>/release.config.json`
5. `<project>/.release.json`

`doctor` and `plan --json` print the files actually used. `schemaVersion` must be `1` when present.

## Fields

| Field | Default | Notes |
|---|---|---|
| `provider` | `auto` | `auto` / `github` / `none` / `gitlab` (not implemented). `none` skips the platform Release, not Git pushes to an existing origin |
| `repo` | `""` | `owner/repo`; empty parses `origin` |
| `tag_prefix` | `v` | any prefix; scripts parse from the first digit |
| `tag_strategy` | `local` | `local`: annotated tag and push. `provider`: GitHub creates a missing tag at the confirmed full commit SHA when creating the Release. No automatic fallback after a denied push |
| `branch_model` | `auto` | `auto` / `single` / `dual` |
| `stable_branch` | `main` | stable release branch |
| `dev_branch` | `develop` | prerelease branch |
| `dev_tag_suffix` | `-dev` | `vX.Y.Z-dev.N` |
| `target_branch` | `auto` | legacy explicit line selector; `auto` uses `branch_model` |
| `version_strategy` | `conventional` | `conventional` / `semver` / `auto` |
| `project_name` | `""` | used in release titles; falls back to README H1 |
| `release_title` | `{tag}` | `{tag}`, `{version}`, `{name}` |
| `build_command` | `null` | explicit command; overrides detection |
| `build_command_dev` / `build_command_stable` | `null` | per-line build override |
| `release_command` | `null` | project reference, not invoked by `run`; review side effects before using the project tool separately |
| `test_command` | `null` | optional project reference, not an automatic stage; reuse applicable checks or run the approved command separately |
| `docs` | `["CHANGELOG.md","README.md"]` | planning hints, not a commit allowlist |
| `readme.mode` | `auto` | `auto` / `product-only` / `legacy`; `auto` resolves to `legacy` when README is in `version_files` or contains hardcoded version/tag-link/build-code/checksum/changelog patterns, otherwise `product-only`. `product-only` skips README writes and rejects README in `version_files` |
| `readme.review_on` | `major` | `major` / `never`; major releases flag an independent README accuracy review in the plan/report |
| `readme.check_command` | `null` | optional read-only command run in the project root during the docs stage; nonzero stops the release |
| `version_files` | `[]` | tracked regular files in this repository, `path` or `path:kind`; kinds: `version` / `json` / `frontmatter` / `text` |
| `changelog_format` | `keep-a-changelog` | documentation only |
| `notes_style` | `auto` | `auto` / `simple` / `bilingual` / `changelog` / `structured-cn` |
| `release_note_style` | `null` | legacy alias; read when `notes_style=auto` |
| `ci_mode` | `local` | `local` and `auto` keep the build local; `ci` delegates build, feed and uploads to GitHub CI. Check actual triggers first |
| `release_branch` | `true` | create `release/X.Y.Z` when PR flow is active |
| `pr_flow` | `auto` | `auto` checks GitHub branch protection at execution; `always` uses PRs; `never` cannot override protection. Unknown protection stops a proposed direct push |
| `pr_cleanup` | `report` | `report` / `off` |
| `pr_cleanup_stale_days` | `30` | stale PR threshold |
| `main_sync` | `ask` | `ask` / `never` |
| `experimental_paths` | `[]` | globs forced to stay on develop |
| `experimental_keywords` | see default | case-insensitive fallback |
| `update_feed` | `auto` | `auto` / `none` / `sparkle` / `electron` / `tauri` / `custom` |
| `update_feed_command` | `null` | command that generates the feed |
| `update_feed_file` | `null` | explicit feed path |
| `update_archive_dir` | `release/updates` | feed and delta directory |
| `update_previous_dir` | `null` | where the previous artifact is staged |
| `update_artifact_glob` | see default | artifact globs to fetch from the previous release |
| `release_assets` | `""` | comma-separated required file globs; in CI mode, expected remote basename globs. Unmatched delta/blockmap globs are optional unless `delta_strategy=always` |
| `delta_strategy` | `auto` | `auto` / `always` / `off` |
| `delta_max` | `2` | passed to the feed tool |
| `ignore_dirty` | see default | unrelated untracked noise, never permission to include or conceal tracked edits |
| `host` | `auto` | `auto` / `opencode` / `claude` / `codex` / `gemini` / `cli` |
| `lock_timeout_hours` | `6` | age alone never establishes ownership or authorizes removal |
| `rollback_window_hours` | `24` | legacy field, cannot enable destructive rollback |
| `rollback_max_downloads` | `10` | legacy field, cannot enable destructive rollback |

## Examples

`version` replaces a version-only file, `json` updates the top-level `version`, `frontmatter` updates `metadata.version`, and `text` replaces an exact previous tag. Missing or unsafe targets stop the batch before writes. Use the project's own tool for build numbers, manifests or lockfiles with other formats. Keep each asset glob scoped to this release.

README policy example (recommended for product-only READMEs):

```json
{
  "readme": {
    "mode": "product-only",
    "review_on": "major",
    "check_command": "python3 -m unittest scripts/tests/test_readme_assets.py scripts/tests/test_release_docs.py"
  }
}
```

`readme` fields are optional and fall back to the defaults above. `readme.mode=product-only` forbids `README.md` in `version_files` and skips README writes; dynamic shields release badges and generic `/releases` links need no per-release maintenance. Old hardcoded READMEs resolve as `legacy` under `auto`; migrate once with `references/readme-and-badges.md` rather than editing versions by hand. In `legacy` mode, existing `version_files` behavior is unchanged.

GitHub creates a tag at release time (only where allowed):

```json
{
  "provider": "github",
  "tag_strategy": "provider",
  "pr_flow": "always",
  "ci_mode": "local",
  "release_assets": "dist/app.zip,dist/app.zip.sha256"
}
```

Single-branch Node project:

```json
{
  "schemaVersion": 1,
  "provider": "github",
  "branch_model": "single",
  "build_command": "npm run build",
  "test_command": "npm test",
  "notes_style": "changelog",
  "pr_flow": "never",
  "update_feed": "none"
}
```

Sparkle macOS app:

```json
{
  "schemaVersion": 1,
  "provider": "github",
  "branch_model": "single",
  "build_command": "scripts/build.sh",
  "update_feed": "sparkle",
  "update_feed_command": "scripts/appcast.sh",
  "update_archive_dir": "release/appcast",
  "update_artifact_glob": "*.dmg,*.sha256",
  "release_assets": "release/appcast/appcast.xml,release/appcast/*.delta",
  "delta_strategy": "always"
}
```

Skill repository (version files):

```json
{
  "version_files": [
    "release/VERSION",
    "release/SKILL.md:frontmatter",
    ".claude-plugin/plugin.json:json"
  ]
}
```
