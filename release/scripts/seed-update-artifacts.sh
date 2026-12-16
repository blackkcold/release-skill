#!/usr/bin/env bash
# Seed the previous release's artifacts so the updater feed can build a delta.
#
# Differential updates need the previous build locally. Build outputs are
# normally gitignored, so a fresh worktree, a new CI job or another machine
# starts without them and silently falls back to a full-package update.
#
# Order of resolution:
#   1. the target directory already has a matching artifact  → local
#   2. --source-dir (e.g. the main checkout)                 → copy
#   3. GitHub Release assets of the previous tag             → gh release download
#
# Usage:
#   seed-update-artifacts.sh --previous v1.3.2 [options]
#
# Options:
#   --previous <tag>     Previous released tag (e.g. v1.3.2). Required.
#   --target-dir <dir>   Where the artifact must end up.
#                        Default: release/<prev without tag prefix>
#   --source-dir <dir>   Extra local directory to copy from.
#   --repo <owner/repo>  GitHub repo. Default: parsed from origin remote.
#   --patterns <list>    Comma-separated artifact globs.
#                        Default: *.dmg,*.zip,*.exe,*.AppImage,*.tar.gz,*.pkg
#   --json               Machine-readable output.
#   --strict             Exit 2 when no artifact could be staged.
#   --dry-run            Print what would happen; download/copy nothing.
#
# Exit: 0 staged or absent · 2 unsafe target, or --strict and absent · 1 invalid input
set -euo pipefail

PREV=""
TARGET_DIR=""
SOURCE_DIR=""
REPO=""
PATTERNS="*.dmg,*.zip,*.exe,*.AppImage,*.tar.gz,*.pkg"
JSON=0
STRICT=0
DRY_RUN=0
SEED_STAGING_DIR=""
SEED_COPIED_COUNT=0
SEED_DOWNLOADED_COUNT=0

usage() {
    sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --previous)   PREV="${2:-}"; shift 2 ;;
        --target-dir) TARGET_DIR="${2:-}"; shift 2 ;;
        --source-dir) SOURCE_DIR="${2:-}"; shift 2 ;;
        --repo)       REPO="${2:-}"; shift 2 ;;
        --patterns)   PATTERNS="${2:-}"; shift 2 ;;
        --json)       JSON=1; shift ;;
        --strict)     STRICT=1; shift ;;
        --dry-run)    DRY_RUN=1; shift ;;
        -h|--help)    usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
    esac
done

if [ -z "$PREV" ]; then
    echo "--previous is required" >&2
    exit 1
fi

if ! git rev-parse --git-dir >/dev/null 2>&1; then
    echo "Not a git repository" >&2
    exit 1
fi

# release/<version> is the convention used by the build/feed scripts here.
PREV_BARE="$(printf '%s' "$PREV" | sed -E 's/^[^0-9]*//')"
[ -n "$TARGET_DIR" ] || TARGET_DIR="release/${PREV_BARE}"

if [ -z "$REPO" ]; then
    ORIGIN_URL="$(git remote get-url origin 2>/dev/null || true)"
    REPO="$(printf '%s' "$ORIGIN_URL" | sed -n 's#.*github\.com[:/]\([^/]*/[^/]*\)\.git$#\1#p')"
    [ -n "$REPO" ] || REPO="$(printf '%s' "$ORIGIN_URL" | sed -n 's#.*github\.com[:/]\([^/]*/[^/]*\)$#\1#p')"
fi

path_exists() { [ -e "$1" ] || [ -L "$1" ]; }

path_has_symlink_component() { # reject symlink ancestors and .. traversal components
    local p="$1" rest prefix part old_ifs had_noglob
    [ -n "$p" ] || return 0
    while [ "${p%/}" != "$p" ] && [ "$p" != "/" ]; do
        p="${p%/}"
    done
    case "$p" in
        /*) prefix="/"; rest="${p#/}" ;;
        *) prefix=""; rest="$p" ;;
    esac
    old_ifs="$IFS"
    had_noglob=0
    case "$-" in *f*) had_noglob=1 ;; *) set -f ;; esac
    IFS='/'
    for part in $rest; do
        [ -n "$part" ] || continue
        case "$part" in
            .) continue ;;
            ..) IFS="$old_ifs"; [ "$had_noglob" = "1" ] || set +f; return 0 ;;
        esac
        if [ "$prefix" = "/" ]; then
            prefix="/$part"
        elif [ -z "$prefix" ]; then
            prefix="$part"
        else
            prefix="$prefix/$part"
        fi
        if [ -L "$prefix" ]; then
            IFS="$old_ifs"; [ "$had_noglob" = "1" ] || set +f
            return 0
        fi
    done
    IFS="$old_ifs"; [ "$had_noglob" = "1" ] || set +f
    return 1
}

validate_patterns() {
    local -a pats
    local i=0 p
    [ -n "$PATTERNS" ] || { echo "Invalid empty artifact pattern list" >&2; return 1; }
    IFS=',' read -r -a pats <<< "$PATTERNS"
    if [ "${#pats[@]}" -eq 0 ]; then
        echo "Invalid empty artifact pattern list" >&2
        return 1
    fi
    while [ "$i" -lt "${#pats[@]}" ]; do
        p="${pats[$i]}"
        if [ -z "$p" ]; then
            echo "Invalid empty artifact pattern in: $PATTERNS" >&2
            return 1
        fi
        case "$p" in
            .|..|*/*|*\\*|*$'\n'*|*$'\r'*|*$'\t'*)
                echo "Unsafe artifact pattern (path separators/traversal/control chars rejected): $p" >&2
                return 1
                ;;
        esac
        i=$((i + 1))
    done
    return 0
}

is_plain_file() { [ -f "$1" ] && [ ! -L "$1" ]; }

valid_asset_name() {
    local name="$1"
    [ -n "$name" ] || return 1
    case "$name" in
        .|..|*/*|*\\*) return 1 ;;
    esac
    case "$name" in
        *$'\n'*|*$'\r'*|*$'\t'*) return 1 ;;
    esac
    return 0
}

file_sha256() {
    if command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print $1}'
    elif command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        printf ''
    fi
}

sidecar_expected_hash() { # supports bare hash and sha256sum "<hash>  <name>" / "<hash> *<name>"
    local sidecar="$1" first hash
    is_plain_file "$sidecar" || return 1
    first="$(awk 'NF {print $1; exit}' "$sidecar" 2>/dev/null || true)"
    hash="$(printf '%s' "$first" | tr 'A-F' 'a-f')"
    case "$hash" in
        *[!0-9a-f]*) return 1 ;;
    esac
    [ "${#hash}" -eq 64 ] || return 1
    printf '%s' "$hash"
}

artifact_checksum_ok() { # <artifact> [explicit-sidecar]
    local file="$1"
    local sidecar="${2:-$1.sha256}" expected actual
    is_plain_file "$file" || return 1
    expected="$(sidecar_expected_hash "$sidecar")" || return 1
    actual="$(file_sha256 "$file")" || return 1
    [ "$expected" = "$(printf '%s' "$actual" | tr 'A-F' 'a-f')" ]
}

# The feed consumes the whole target. Only optional source candidates may be skipped.
count_artifacts() {
    local dir="$1" kind="${2:-target}" count=0 pattern file i=0
    local -a patterns
    path_has_symlink_component "$dir" && return 1
    if ! path_exists "$dir"; then
        printf '0'
        return 0
    fi
    [ -d "$dir" ] && [ -r "$dir" ] && [ -x "$dir" ] || return 1
    IFS=',' read -r -a patterns <<< "$PATTERNS"
    local IFS=''
    while [ "$i" -lt "${#patterns[@]}" ]; do
        pattern="${patterns[$i]}"
        for file in "$dir"/$pattern; do
            path_exists "$file" || continue
            case "$file" in *.sha256) continue ;; esac
            if ! artifact_checksum_ok "$file"; then
                [ "$kind" = source ] && continue
                echo "Unverified previous package; preserving target: $file" >&2
                return 1
            fi
            count=$((count + 1))
        done
        i=$((i + 1))
    done
    printf '%s' "$count"
}

ensure_target_dir() {
    local dir="$1"
    if path_has_symlink_component "$dir"; then
        echo "⚠️  Target path contains symlink parent or traversal; refusing: $dir" >&2
        return 1
    fi
    if path_exists "$dir"; then
        if [ -L "$dir" ] || [ ! -d "$dir" ]; then
            echo "⚠️  Target path is a symlink or not a directory; refusing: $dir" >&2
            return 1
        fi
        return 0
    fi
    if ! mkdir -p "$dir" 2>/dev/null; then
        echo "⚠️  Cannot create target directory: $dir" >&2
        return 1
    fi
    if [ -L "$dir" ] || [ ! -d "$dir" ]; then
        echo "⚠️  Target path is unsafe after creation: $dir" >&2
        return 1
    fi
    return 0
}

ensure_staging() {
    if [ -n "${SEED_STAGING_DIR:-}" ] && [ -d "$SEED_STAGING_DIR" ] && [ ! -L "$SEED_STAGING_DIR" ]; then
        return 0
    fi
    ensure_target_dir "$TARGET_DIR" || return 1
    local dir
    dir="$(umask 077; mktemp -d "${TARGET_DIR%/}/.release-seed-staging.XXXXXX" 2>/dev/null)" || {
        echo "⚠️  Cannot create private staging directory under: $TARGET_DIR" >&2
        return 1
    }
    if [ -L "$dir" ] || [ ! -d "$dir" ]; then
        echo "⚠️  Unsafe staging path: $dir" >&2
        return 1
    fi
    chmod 700 "$dir" 2>/dev/null || true
    SEED_STAGING_DIR="$dir"
    return 0
}

finalize_staging() {
    local staging="${SEED_STAGING_DIR:-}" qroot dest n=1
    [ -n "$staging" ] || return 0
    SEED_STAGING_DIR=""
    if [ -L "$staging" ] || [ ! -d "$staging" ]; then
        return 0
    fi
    if [ -L "$TARGET_DIR" ] || [ ! -d "$TARGET_DIR" ]; then
        echo "⚠️  Target dir unavailable; staging preserved at: $staging" >&2
        return 1
    fi
    qroot="${TARGET_DIR%/}/.release-seed-quarantine"
    if path_exists "$qroot"; then
        if [ -L "$qroot" ] || [ ! -d "$qroot" ]; then
            echo "⚠️  Quarantine path is symlink/non-directory; refusing to follow; staging preserved at: $staging" >&2
            return 1
        fi
    else
        if ! mkdir -m 700 "$qroot" 2>/dev/null; then
            if [ -L "$qroot" ] || [ ! -d "$qroot" ]; then
                echo "⚠️  Cannot create private quarantine dir; staging preserved at: $staging" >&2
                return 1
            fi
        fi
    fi
    if ! chmod 700 "$qroot" 2>/dev/null; then
        echo "⚠️  Cannot make quarantine dir private; staging preserved at: $staging" >&2
        return 1
    fi
    dest="$qroot/$(basename "$staging")"
    while path_exists "$dest"; do
        dest="$qroot/$(basename "$staging").${n}"
        n=$((n + 1))
    done
    if mv -n "$staging" "$dest" 2>/dev/null && [ ! -e "$staging" ] && [ -d "$dest" ]; then
        echo "⚠️  Seed staging preserved in quarantine: $staging -> $dest" >&2
        return 0
    fi
    while path_exists "$dest"; do
        dest="$qroot/$(basename "$staging").${n}"
        n=$((n + 1))
    done
    if mv -n "$staging" "$dest" 2>/dev/null && [ ! -e "$staging" ] && [ -d "$dest" ]; then
        echo "⚠️  Seed staging preserved in quarantine: $staging -> $dest" >&2
        return 0
    fi
    echo "⚠️  Cannot move staging to quarantine; staging preserved at: $staging" >&2
    return 1
}

same_inode() { [ -e "$1" ] && [ -e "$2" ] && [ "$1" -ef "$2" ]; }

publish_staged_file() { # <staged-file> <target-dest>; atomic no-overwrite hardlink
    local staged="$1" dest="$2"
    is_plain_file "$staged" || return 1
    if path_exists "$dest"; then
        echo "⚠️  Target already exists, preserving it (not overwritten): $dest" >&2
        return 1
    fi
    if ln "$staged" "$dest" 2>/dev/null; then
        return 0
    fi
    echo "⚠️  Target publish failed without overwrite (may exist): $dest" >&2
    return 1
}

publish_pair() { # <staged-artifact> <staged-sidecar-or-empty> <target-dir> <base>
    local staged="$1" staged_side="$2" to="$3" base="$4" da ds reclaim
    da="$to/$base"
    ds="$to/$base.sha256"
    if path_exists "$da" || path_exists "$ds"; then
        echo "⚠️  Target already exists, preserving it (not overwritten): $da" >&2
        return 1
    fi
    if ! publish_staged_file "$staged" "$da"; then
        return 1
    fi
    if [ -n "$staged_side" ]; then
        if ! publish_staged_file "$staged_side" "$ds"; then
            echo "⚠️  Sidecar publish failed; reclaiming only our newly published artifact if still linked: $da" >&2
            if same_inode "$staged" "$da"; then
                reclaim="${SEED_STAGING_DIR}/.reclaimed-$(basename "$da")-$$"
                if [ ! -e "$reclaim" ] && [ ! -L "$reclaim" ]; then
                    if ! mv -n "$da" "$reclaim" 2>/dev/null; then
                        echo "⚠️  Could not reclaim our newly published artifact; preserved at: $da" >&2
                    fi
                fi
            else
                echo "⚠️  Target artifact is no longer our staged inode; leaving it untouched: $da" >&2
            fi
            return 1
        fi
    fi
    return 0
}

copy_artifacts() {
    local from="$1" to="$2"
    local -a patterns
    local pattern file base staged staged_side copied=0 i=0
    SEED_COPIED_COUNT=0
    if [ -L "$from" ] || path_has_symlink_component "$from"; then
        echo "⚠️  Source directory contains symlink/traversal; refusing to copy: $from" >&2
        return 0
    fi
    [ -d "$from" ] || return 0
    if path_exists "$to" && { [ -L "$to" ] || [ ! -d "$to" ] || path_has_symlink_component "$to"; }; then
        echo "⚠️  Target path is a symlink/non-directory/redirected; refusing source copy: $to" >&2
        return 0
    fi
    IFS=',' read -r -a patterns <<< "$PATTERNS"
    local IFS=''
    while [ "$i" -lt "${#patterns[@]}" ]; do
        pattern="${patterns[$i]}"
        for file in "$from"/$pattern; do
            if [ -L "$file" ]; then
                echo "⚠️  Skipping symlink source artifact: $file" >&2
                continue
            fi
            [ -f "$file" ] || continue
            base="$(basename "$file")"
            case "$base" in *.sha256) continue ;; esac
            if ! artifact_checksum_ok "$file"; then
                echo "⚠️  Rejecting source artifact with missing or invalid checksum: $file" >&2
                continue
            fi
            if path_exists "$to/$base" || path_exists "$to/$base.sha256"; then
                echo "⚠️  Target already exists, preserving it (not overwritten): $to/$base" >&2
                continue
            fi
            if ! ensure_staging; then
                return 0
            fi
            staged="$SEED_STAGING_DIR/$base"
            staged_side="$staged.sha256"
            if path_exists "$staged" || path_exists "$staged.sha256"; then
                echo "⚠️  Duplicate source artifact name skipped: $base" >&2
                continue
            fi
            if ! cp -p "$file" "$staged"; then
                echo "⚠️  Source copy failed; staged data preserved for quarantine: $file" >&2
                continue
            fi
            if ! cp -p "${file}.sha256" "$staged_side" || ! artifact_checksum_ok "$staged" "$staged_side"; then
                echo "⚠️  Staged source checksum failed; pair not published: $base" >&2
                continue
            fi
            if publish_pair "$staged" "$staged_side" "$to" "$base"; then
                copied=$((copied + 1))
            else
                echo "⚠️  Staged source artifact not published, preserved for quarantine: $base" >&2
            fi
        done
        i=$((i + 1))
    done
    SEED_COPIED_COUNT="$copied"
    return 0
}

download_artifacts() {
    local dir="$1" pattern name matched=0 dest staged staged_side sidecar_asset s
    SEED_DOWNLOADED_COUNT=0
    command -v gh >/dev/null 2>&1 || { printf '0'; return 0; }
    [ -n "$REPO" ] || { printf '0'; return 0; }
    [ "$DRY_RUN" -eq 0 ] || { printf '0'; return 0; }
    if path_exists "$dir" && { [ -L "$dir" ] || [ ! -d "$dir" ]; }; then
        echo "⚠️  Target path is a symlink or not a directory; refusing download: $dir" >&2
        printf '0'
        return 0
    fi

    # One listing call, then match locally. Probing a pattern that does not
    # exist costs a failed request each; with several patterns that is slow.
    local list
    list="$(gh release view "$PREV" --repo "$REPO" --json assets --jq '.assets[].name' 2>/dev/null || true)"
    [ -n "$list" ] || { printf '0'; return 0; }

    local -a patterns assets
    IFS=',' read -r -a patterns <<< "$PATTERNS"
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        if ! valid_asset_name "$name"; then
            echo "⚠️  Ignoring unsafe remote asset name (path/control chars): $name" >&2
            continue
        fi
        assets+=("$name")
    done <<< "$list"
    if [ "${#assets[@]}" -eq 0 ]; then
        printf '0'
        return 0
    fi

    for pattern in "${patterns[@]}"; do
        for name in "${assets[@]}"; do
            case "$name" in *.sha256) continue ;; esac
            # case glob matching keeps the shell's own *.ext semantics
            case "$name" in
                $pattern) ;;
                *) continue ;;
            esac
            dest="$dir/$name"
            if path_exists "$dest" || path_exists "$dest.sha256"; then
                echo "⚠️  Target already exists, preserving it (not overwritten): $dest" >&2
                continue
            fi
            sidecar_asset=""
            for s in "${assets[@]}"; do
                if [ "$s" = "$name.sha256" ]; then
                    sidecar_asset="$s"
                    break
                fi
            done
            if [ -z "$sidecar_asset" ]; then
                echo "⚠️  No SHA-256 sidecar; skipping download: $name" >&2
                continue
            fi
            if ! ensure_staging; then
                printf '%s' "$matched"
                return 0
            fi
            staged="$SEED_STAGING_DIR/$name"
            staged_side=""
            if path_exists "$staged" || path_exists "$staged.sha256"; then
                echo "⚠️  Duplicate staged asset skipped: $name" >&2
                continue
            fi
            if ! gh release download "$PREV" --repo "$REPO" --dir "$SEED_STAGING_DIR" --pattern "$name" >/dev/null 2>&1; then
                echo "⚠️  Download failed; staged partial preserved for quarantine: $name" >&2
                continue
            fi
            if ! is_plain_file "$staged"; then
                echo "⚠️  Downloaded staging file is symlink/non-regular; refusing: $name" >&2
                continue
            fi
            if [ -n "$sidecar_asset" ]; then
                staged_side="$SEED_STAGING_DIR/$sidecar_asset"
                if path_exists "$staged_side"; then
                    echo "⚠️  Duplicate staged sidecar skipped: $sidecar_asset" >&2
                    continue
                fi
                if ! gh release download "$PREV" --repo "$REPO" --dir "$SEED_STAGING_DIR" --pattern "$sidecar_asset" >/dev/null 2>&1; then
                    echo "⚠️  Sidecar download failed; staged artifact preserved for quarantine: $name" >&2
                    continue
                fi
                if ! is_plain_file "$staged_side"; then
                    echo "⚠️  Downloaded sidecar is symlink/non-regular; refusing: $sidecar_asset" >&2
                    continue
                fi
                if ! artifact_checksum_ok "$staged" "$staged_side"; then
                    echo "⚠️  Checksum mismatch; staged download preserved in quarantine: $name" >&2
                    continue
                fi
            fi
            if publish_pair "$staged" "$staged_side" "$dir" "$name"; then
                matched=$((matched + 1))
            else
                echo "⚠️  Staged download not published, preserved for quarantine: $name" >&2
            fi
        done
    done
    SEED_DOWNLOADED_COUNT="$matched"
    printf '%s' "$matched"
}

if ! validate_patterns; then
    exit 1
fi
if path_has_symlink_component "$TARGET_DIR"; then
    echo "Unsafe target path (symlink parent or traversal rejected): $TARGET_DIR" >&2
    exit 1
fi
if [ -n "$SOURCE_DIR" ] && path_has_symlink_component "$SOURCE_DIR"; then
    echo "Unsafe source path (symlink parent or traversal rejected): $SOURCE_DIR" >&2
    exit 1
fi

STAGED_FROM="none"
UNSAFE_TARGET=0
COUNT="$(count_artifacts "$TARGET_DIR")" || { UNSAFE_TARGET=1; COUNT=0; }

if [ "$UNSAFE_TARGET" -eq 1 ]; then
    STAGED_FROM="invalid-target"
elif [ "$COUNT" -gt 0 ]; then
    STAGED_FROM="local"
else
    if [ -n "$SOURCE_DIR" ] && { [ -d "$SOURCE_DIR" ] || [ -L "$SOURCE_DIR" ]; }; then
        if [ "$DRY_RUN" -eq 1 ]; then
            SOURCE_COUNT="$(count_artifacts "$SOURCE_DIR" source)" || SOURCE_COUNT=0
            if [ "$SOURCE_COUNT" -gt 0 ]; then
                COUNT="$SOURCE_COUNT"
                STAGED_FROM="would-copy"
            fi
        else
            SEED_COPIED_COUNT=0
            copy_artifacts "$SOURCE_DIR" "$TARGET_DIR"
            COPIED="$SEED_COPIED_COUNT"
            if [ "$COPIED" -gt 0 ]; then
                COUNT="$COPIED"
                STAGED_FROM="source-dir"
            elif ! count_artifacts "$TARGET_DIR" >/dev/null; then
                UNSAFE_TARGET=1
            fi
        fi
    fi
fi

if [ "$UNSAFE_TARGET" -eq 0 ] && [ "$COUNT" -eq 0 ]; then
    if [ "$DRY_RUN" -eq 1 ]; then
        STAGED_FROM="would-download"
        [ -z "$REPO" ] || STAGED_FROM="would-download:$REPO"
    else
        SEED_DOWNLOADED_COUNT=0
        download_artifacts "$TARGET_DIR" >/dev/null
        COUNT="$SEED_DOWNLOADED_COUNT"
        if [ "$COUNT" -gt 0 ]; then
            STAGED_FROM="github"
        fi
    fi
fi

finalize_staging || true

if [ "$DRY_RUN" -eq 0 ] && [ "$UNSAFE_TARGET" -eq 0 ] && [ "$STAGED_FROM" != local ]; then
    VERIFIED="$(count_artifacts "$TARGET_DIR")" || UNSAFE_TARGET=1
    [ "${VERIFIED:-0}" -ge "$COUNT" ] || UNSAFE_TARGET=1
fi
if [ "$UNSAFE_TARGET" -eq 1 ]; then
    COUNT=0
    STAGED_FROM="invalid-target"
fi
if [ "$COUNT" -gt 0 ]; then DELTA_READY=true; else DELTA_READY=false; fi

if [ "$JSON" -eq 1 ]; then
    printf '{"previous":"%s","repo":"%s","target_dir":"%s","staged_from":"%s","staged_files":%s,"delta_ready":%s}\n' \
        "$PREV" "$REPO" "$TARGET_DIR" "$STAGED_FROM" "$COUNT" "$DELTA_READY"
else
    echo "PREV_TAG=$PREV"
    echo "REPO=$REPO"
    echo "TARGET_DIR=$TARGET_DIR"
    echo "STAGED_FROM=$STAGED_FROM"
    echo "STAGED_FILES=$COUNT"
    echo "DELTA_READY=$DELTA_READY"
fi

if [ "$UNSAFE_TARGET" -eq 1 ]; then
    echo "Previous package verification failed. Check the preserved target before continuing." >&2
    exit 2
fi
if [ "$DELTA_READY" = "false" ]; then
    echo "⚠️  No previous artifact for $PREV. The update will be a full package." >&2
    [ "$STRICT" -eq 1 ] && exit 2
fi

exit 0
