# Delta Updates

A differential update needs the previous build on disk. Build outputs are usually gitignored, so a fresh worktree, a new CI job or another machine starts without them. Feed generators do not fail in that case; they silently publish a full package. This skill makes that outcome visible.

## Order

1. **Seed** the previous artifacts (`seed-update-artifacts.sh`).
2. **Build** the new version.
3. **Generate** the feed (`update_feed_command`).
4. **Check** that a delta exists (`check-update-delta.sh`).
5. **Upload** the feed and delta assets with the Release.

Seeding must happen **before** the build. The feed tool reads the previous artifact while generating the delta.

## Seeding

```bash
bash scripts/seed-update-artifacts.sh --previous v1.3.2
```

Resolution order:

1. `update_previous_dir` / `release/<previous>/` has matching artifacts and every matching package verifies → `STAGED_FROM=local`
2. `--source-dir` (main checkout or another worktree) → copy
3. GitHub Release assets of the previous tag → `gh release download`

Outputs: `PREV_TAG`, `REPO`, `TARGET_DIR`, `STAGED_FROM`, `STAGED_FILES`, `DELTA_READY`.

Require the publisher's `<artifact>.sha256` for each previous package. Skip external candidates without the sidecar before copying or downloading. Verify each staged pair before publishing it. A matching checksum detects changed bytes; it does not establish trust in the publisher.

An empty target and a failed check are different. If **any** matching target package or its sidecar is a symlink, missing its required checksum, unreadable or mismatched, stop with `DELTA_READY=false`, even in `auto` and even with a valid sibling. Preserve the directory; do not add, remove or replace packages to pass the check. On resume, recheck the existing target without downloading again before relying on a completed seed stage.

## Checking

```bash
bash scripts/check-update-delta.sh --version v1.4.0 --feed release/appcast/appcast.xml --archive release/appcast
```

| Ecosystem | Evidence |
|---|---|
| Sparkle | The helper reports either signal. The local release requires both `deltaFrom` in the feed and a `*.delta` in the archive to claim a delta |
| electron-builder | `*.blockmap` in the archive |
| Other | the project command decides; the script only reports `DELTA_READY` |

`--archive` defaults to the feed's directory. Set `update_archive_dir` when deltas live elsewhere.

## Strategies

| `delta_strategy` | Behavior |
|---|---|
| `auto` | If no matching package is present and no verified previous build is available, a full package is allowed. Explain missing inputs at Gate 1, confirm actions at Gate 2 and report the actual outcome. |
| `always` | Local: no delta → stop before pushing the tag. For CI builds, require CI to enforce this before publication; verify remote assets afterwards. |
| `off` | Skip seeding and delta checks. This does not disable the project's configured feed command. |

Never silently downgrade. A full package is not a substitute for a missing or wrong-version feed. `ci_mode=ci` checks remote names and the presence of digests; it does not verify a feed signature or prove the contents match a local build.

## Assets

`feed_collect_assets` gathers:

- the feed file
- `*.delta` and `*.blockmap` in `update_archive_dir`
- build artifacts in `update_archive_dir`
- explicit `release_assets` globs

Check the full asset batch before uploading. A matching SHA-256 skips an existing name, a mismatch or unknown digest stops the upload. Upload only missing names. A presence-only check is not proof of content.

## Sparkle

- Feed: `appcast.xml` with `sparkle:deltaFrom` entries.
- Deltas: `*.delta` produced by `generate_appcast` / `BinaryDelta`.
- `delta_max` is passed to the feed tool; keep it small (default 2).

## Electron

- Feed: `latest*.yml` written by electron-builder.
- Deltas: `*.blockmap` next to the artifacts.
- `update_feed_command` is usually the publish step; set it explicitly when the build does not publish.

## Tauri

Tauri v2 has no binary delta. Use `update_feed: tauri` (or `none`) and upload the signed feed only. `verify` will not require a delta.
