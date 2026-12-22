# Adapters

Core owns versioning, docs, commit, tag, state, verification and reporting. Every environment-specific action goes through one of five adapters.

## Provider

Implemented in `scripts/lib/provider.sh`.

| Function | Contract |
|---|---|
| `provider_resolve` | set `PROVIDER` and `REPO_SLUG`; fail loudly for unsupported providers |
| `provider_check` | auth/dependency preflight |
| `provider_release_exists <tag>` | 0 present, 1 absent, 2 inconclusive (stop before mutation) |
| `provider_release_create <tag> <title> <notes> <prerelease> <target-or-empty> [assets...]` | empty target requires an existing tag; otherwise pass the verified full commit to GitHub |
| `provider_missing_assets <inventory> [assets...]` | preflight every name; skip equal SHA-256, stop on a conflict or unavailable digest |
| `provider_upload_assets <tag> [assets...]` | upload only preflighted, missing assets; never replace |
| `provider_release_assets_json <tag>` | JSON with asset names, sizes and digests |
| `provider_release_downloads <tag>` | total download count |
| `provider_release_created_at <tag>` | ISO timestamp |
| `provider_release_delete <tag>` | disabled; returns 20 without mutating the Release or tag |
| `provider_pr_create/merge/checks` | PR flow |

Supported: `github` and `none`. `gitlab` exits `10`. Use the existing provider contract before claiming support for a new platform.

## Build

Implemented in `scripts/lib/build.sh`; detection lives in `scripts/detect-project.sh`.

| Signal | Command |
|---|---|
| `Package.swift` | `swift build -c release` |
| `package.json` + build | `npm run build` |
| `Cargo.toml` | `cargo build --release` |
| `go.mod` | `go build -o ./release/` |
| `pyproject.toml` | `python -m build` |
| `Makefile` + build target | `make build` |
| `build.gradle` / `.kts` | `./gradlew build` |
| `pubspec.yaml` | `flutter build` |
| `mix.exs` | `mix release` |

Explicit `build_command` wins over detection. `build_command_dev` / `build_command_stable` override per line. `ci_mode=ci` skips local seeding, build, feed creation and uploads. `auto` never delegates merely because a workflow exists. `--skip-build` skips only the build; check external artifacts against the intended source and version first.

## Feed

Implemented in `scripts/lib/feed.sh`.

| Kind | Detection | Delta evidence |
|---|---|---|
| `none` | no updater | none |
| `sparkle` | Sparkle dependency or appcast signal | local release: `deltaFrom` in feed and `*.delta` |
| `electron` | `electron-builder` / `electron-updater` | `*.blockmap` |
| `tauri` | set explicitly for signed feeds | none (signed feed only) |
| `custom` | set explicitly with a command or existing file | `check-update-delta.sh` reports known formats only |

Contract: `update_feed_command` runs in the project root with `RELEASE_VERSION`, `VERSION`, `TAG`, `PREVIOUS_TAG`, `UPDATE_ARCHIVE_DIR`, `DELTA_MAX`. It must write the feed to `update_feed_file` or a conventional location.

## Notes

Implemented in `scripts/lib/notes.sh` and `scripts/generate-notes.sh`.

`notes_style=auto` infers from the last three GitHub Releases: bilingual, structured-cn, changelog, otherwise simple. `release_note_style` is a legacy alias. `generate-notes.sh --json` returns `{"style": "...", "body": "..."}`.

## README policy hook

- `readme.mode` / `readme.review_on` are core configuration; see `references/readme-and-badges.md`.
- `readme.check_command` runs as a read-only shell command in the project root during the docs stage, **before** CHANGELOG/version-file writes; a nonzero exit stops the release and shows the last lines of output. Keep it deterministic and side-effect free; use existing project doc contract tests.
- `product-only` validates README content (no version strings, tag-pinned release links, build codes, SHA-256 or changelog headings), rejects README in `version_files`, and skips README writes. `legacy` keeps old behavior; `auto` resolves old hardcoded READMEs to `legacy` and warns to migrate once.

## Host

Implemented in `scripts/lib/host.sh`.

| Host | Rendering | Questions |
|---|---|---|
| `opencode` | Agent renders the plan/report page; CLI outputs JSON | Agent asks through its UI |
| `claude` / `codex` / `gemini` | Agent renders Markdown | Agent asks in chat |
| `cli` | Text plan/report | Terminal prompt when `-t 0` |
| `ci` | Text + exit codes | `--yes` only after both approvals; otherwise stop |

The CLI never assumes a render tool. Agents call `plan --json`, render it themselves, then call `run --yes` after Gate 1 and Gate 2.

## Adding an adapter

1. Add the enum value to `release/config/schema.json` and `default.json`.
2. Implement the contract in the matching `lib/*.sh`.
3. Extend `resolve_*` dispatch.
4. Add a fixture under `tests/fixtures/` and a case in `tests/run.sh`.
5. Update this file and `SKILL.md` only if the user-facing behavior changes.
