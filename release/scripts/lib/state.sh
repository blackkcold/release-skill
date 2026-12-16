#!/usr/bin/env bash
# state.sh - per-repository release state, lock, and stage tracking.
#
# State lives outside the working tree:
#   ${XDG_STATE_HOME:-~/.local/state}/release-skill/<repo-id>.json
# so a release never dirties the repository it is releasing.

state_paths() {
    STATE_FILE="$(config_state_file)"
    STATE_LOCK_DIR="${STATE_FILE}.lock"
    STATE_DIR="$(dirname "$STATE_FILE")"
}

state_path_exists() { [ -e "$1" ] || [ -L "$1" ]; }

state_path_has_symlink_component() { # reject symlink ancestors and .. traversal components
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

state_link_count() {
    local path="$1" n
    n="$(stat -c '%h' "$path" 2>/dev/null || stat -f '%l' "$path" 2>/dev/null || true)"
    [ -n "$n" ] || return 1
    printf '%s' "$n"
}

state_is_single_link_file() {
    local path="$1" n
    [ -f "$path" ] && [ ! -L "$path" ] || return 1
    n="$(state_link_count "$path")" || return 1
    [ "$n" = "1" ]
}

state_ensure_private_dir() { # state_ensure_private_dir <dir>: refuse symlinks/traversal/non-dirs
    local dir="$1"
    if state_path_has_symlink_component "$dir"; then
        err "拒绝符号链接上级或目录跳转路径: $dir"
        return 1
    fi
    if state_path_exists "$dir"; then
        if [ -L "$dir" ] || [ ! -d "$dir" ]; then
            err "拒绝符号链接或非目录路径: $dir"
            return 1
        fi
        return 0
    fi
    if ! mkdir -p -m 700 "$dir" 2>/dev/null; then
        if [ -d "$dir" ] && [ ! -L "$dir" ]; then
            return 0
        fi
        err "无法创建目录: $dir"
        return 1
    fi
    [ -d "$dir" ] && [ ! -L "$dir" ] || { err "目录不可用: $dir"; return 1; }
    return 0
}

state_same_volume() { # state_same_volume <dir-a> <dir-b>
    local a="$1" b="$2" da db
    da="$(stat -c '%d' "$a" 2>/dev/null || stat -f '%d' "$a" 2>/dev/null || true)"
    db="$(stat -c '%d' "$b" 2>/dev/null || stat -f '%d' "$b" 2>/dev/null || true)"
    [ -n "$da" ] && [ -n "$db" ] && [ "$da" = "$db" ]
}

state_move_no_clobber() { # state_move_no_clobber <src> <dest>: same-volume rename only
    local src="$1" dest="$2" src_parent dest_parent
    state_path_exists "$src" || return 1
    if state_path_exists "$dest"; then
        return 1
    fi
    if state_path_has_symlink_component "$src" || state_path_has_symlink_component "$dest"; then
        return 1
    fi
    src_parent="$(dirname "$src")"
    dest_parent="$(dirname "$dest")"
    if ! state_same_volume "$src_parent" "$dest_parent"; then
        return 1
    fi
    if ! mv -n "$src" "$dest" 2>/dev/null; then
        return 1
    fi
    if state_path_exists "$src"; then
        return 1
    fi
    state_path_exists "$dest" || return 1
    return 0
}

state_exists() {
    state_path_has_symlink_component "${STATE_FILE:-}" && return 1
    state_is_single_link_file "${STATE_FILE:-}"
}

state_lock_owned() {
    [ -n "${STATE_LOCK_DIR:-}" ] && state_path_has_symlink_component "$STATE_LOCK_DIR" && return 1
    [ -d "$STATE_LOCK_DIR" ] && [ ! -L "$STATE_LOCK_DIR" ] || return 1
    state_is_single_link_file "$STATE_LOCK_DIR/pid" || return 1
    state_is_single_link_file "$STATE_LOCK_DIR/owner" || return 1
    [ "$(cat "$STATE_LOCK_DIR/pid" 2>/dev/null || true)" = "$$" ] || return 1
    [ -n "${STATE_LOCK_TOKEN:-}" ] || return 1
    [ "$(cat "$STATE_LOCK_DIR/owner" 2>/dev/null || true)" = "$STATE_LOCK_TOKEN" ] || return 1
    return 0
}

state_require_lock() {
    state_paths
    if state_path_has_symlink_component "$STATE_FILE"; then
        err "拒绝符号链接上级、目录跳转或符号链接状态: $STATE_FILE"
        return 1
    fi
    if [ -L "$STATE_DIR" ] || [ -L "$STATE_FILE" ]; then
        err "拒绝符号链接状态或状态目录: $STATE_FILE"
        return 1
    fi
    if state_path_exists "$STATE_FILE" && ! state_is_single_link_file "$STATE_FILE"; then
        err "状态路径不是单一硬链接普通文件: $STATE_FILE"
        return 1
    fi
    if ! state_lock_owned; then
        err "发版状态只能由持锁进程修改（需要先获取 ${STATE_LOCK_DIR:-发版锁}）"
        return 1
    fi
    return 0
}

state_archive_file() { # state_archive_file <path> -> recoverable unique path (lock holder only)
    local src="$1" archive_dir base stamp token dest n=1 allowed_report
    if ! state_lock_owned; then
        err "归档需要合法持有发版锁: $src"
        return 1
    fi
    allowed_report="${STATE_FILE%.json}-report.json"
    if [ "$src" != "$STATE_FILE" ] && [ "$src" != "$allowed_report" ]; then
        err "仅允许持锁归档本仓库状态或报告文件: $src"
        return 1
    fi
    if state_path_has_symlink_component "$src" || [ -L "$src" ] || ! state_is_single_link_file "$src"; then
        err "拒绝符号链接、硬链接、跳转或非普通文件归档: $src"
        return 1
    fi
    if [ ! -d "$STATE_DIR" ] || [ -L "$STATE_DIR" ] || state_path_has_symlink_component "$STATE_DIR"; then
        err "状态目录不可用（拒绝符号链接或目录跳转）: $STATE_DIR"
        return 1
    fi
    archive_dir="${STATE_DIR}/archive"
    if ! state_ensure_private_dir "$archive_dir"; then
        return 1
    fi
    if ! chmod 700 "$archive_dir" 2>/dev/null; then
        err "无法设置归档目录私有权限: $archive_dir"
        return 1
    fi
    base="$(basename "$src")"
    stamp="$(date -u +%Y%m%dT%H%M%SZ)"
    token="$(printf '%s' "${STATE_LOCK_TOKEN:-$$}" | tr -c 'A-Za-z0-9._-' '_')"
    dest="${archive_dir}/${base}.${stamp}.${token}.preserved"
    while state_path_exists "$dest"; do
        dest="${archive_dir}/${base}.${stamp}.${token}.${n}.preserved"
        n=$((n + 1))
    done
    if ! state_move_no_clobber "$src" "$dest"; then
        err "归档失败（目标已存在、跨卷或移动失败）: $src -> $dest"
        return 1
    fi
    printf '%s' "$dest"
}

state_read() {
    if [ -z "${STATE_FILE:-}" ] || state_path_has_symlink_component "$STATE_FILE" || [ -L "$STATE_FILE" ]; then
        err "拒绝读取符号链接或目录跳转状态: ${STATE_FILE:-}"
        return 1
    fi
    if [ ! -e "$STATE_FILE" ]; then
        err "状态文件不存在: $STATE_FILE"
        return 1
    fi
    if ! state_is_single_link_file "$STATE_FILE"; then
        err "状态文件不是单一硬链接普通文件: $STATE_FILE"
        return 1
    fi
    python3 - "$STATE_FILE" "$1" <<'PY'
import json, sys
try:
    with open(sys.argv[1], encoding="utf-8") as fh:
        data = json.load(fh)
except Exception:
    sys.exit(1)
if not isinstance(data, dict):
    sys.exit(1)
value = data.get(sys.argv[2], "")
if value is True:
    print("true")
elif value is False:
    print("false")
elif value is None:
    print("")
elif isinstance(value, (dict, list)):
    import json as _json
    print(_json.dumps(value, ensure_ascii=False))
else:
    print(value)
PY
}

state_set() {
    state_require_lock || return 1
    [ -f "$STATE_FILE" ] || { err "状态文件已丢失，未写入: $STATE_FILE"; return 1; }
    python3 - "$STATE_FILE" "$1" "$2" <<'PY'
import datetime, json, os, sys
path, key, value = sys.argv[1:4]
if os.path.islink(path):
    raise SystemExit("refuse symlink state")
with open(path, encoding="utf-8") as fh:
    data = json.load(fh)
data[key] = value
data["updatedAt"] = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
with open(path, "w", encoding="utf-8") as fh:
    json.dump(data, fh, ensure_ascii=False, indent=2)
    fh.write("\n")
PY
}

state_set_json() {
    state_require_lock || return 1
    [ -f "$STATE_FILE" ] || { err "状态文件已丢失，未写入: $STATE_FILE"; return 1; }
    python3 - "$STATE_FILE" "$1" "$2" <<'PY'
import datetime, json, os, sys
path, key, raw = sys.argv[1:4]
if os.path.islink(path):
    raise SystemExit("refuse symlink state")
try:
    value = json.loads(raw)
except Exception:
    value = raw
with open(path, encoding="utf-8") as fh:
    data = json.load(fh)
data[key] = value
data["updatedAt"] = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
with open(path, "w", encoding="utf-8") as fh:
    json.dump(data, fh, ensure_ascii=False, indent=2)
    fh.write("\n")
PY
}

state_stage() { # state_stage <stage> <pending|in_progress|done|failed|skipped>
    state_require_lock || return 1
    [ -f "$STATE_FILE" ] || { err "状态文件已丢失，未登记阶段: $STATE_FILE"; return 1; }
    python3 - "$STATE_FILE" "$1" "$2" <<'PY'
import datetime, json, os, sys
path, stage, status = sys.argv[1:4]
if os.path.islink(path):
    raise SystemExit("refuse symlink state")
with open(path, encoding="utf-8") as fh:
    data = json.load(fh)
stages = data.setdefault("stages", {})
stages[stage] = status
data["updatedAt"] = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
with open(path, "w", encoding="utf-8") as fh:
    json.dump(data, fh, ensure_ascii=False, indent=2)
    fh.write("\n")
PY
}

state_stage_status() {
    local stages_json status
    stages_json="$(state_read "stages")" || return 1
    if [ -z "$stages_json" ]; then
        printf 'pending'
        return 0
    fi
    status="$(printf '%s' "$stages_json" | python3 -c '
import json, sys
try:
    stages = json.load(sys.stdin)
except Exception:
    sys.exit(1)
if not isinstance(stages, dict):
    sys.exit(1)
value = stages.get(sys.argv[1], "pending")
if not isinstance(value, str):
    sys.exit(1)
print(value)
' "$1")" || return 1
    printf '%s' "$status"
    return 0
}

state_init() { # state_init <tag> <bare> <target> <branch> <prerelease> <start-commit> <previous-tag> <tag-strategy> <pr-flow> <provider> <plan-json>
    state_require_lock || return 1
    if [ -L "$STATE_FILE" ]; then
        err "拒绝符号链接状态文件，拒绝初始化: $STATE_FILE"
        return 1
    fi
    if ! state_ensure_private_dir "$STATE_DIR"; then
        return 1
    fi
    if state_path_exists "$STATE_FILE"; then
        if [ -L "$STATE_FILE" ] || [ ! -f "$STATE_FILE" ]; then
            err "拒绝非普通状态文件，拒绝初始化: $STATE_FILE"
            return 1
        fi
        local archived
        archived="$(state_archive_file "$STATE_FILE")" || {
            err "无法归档现有状态文件，拒绝覆盖: $STATE_FILE"
            return 1
        }
        printf '旧状态已归档（可恢复）: %s -> %s\n' "$STATE_FILE" "$archived" >&2
    fi
    python3 - "$STATE_FILE" "$1" "$2" "$3" "$4" "$5" "$6" "$7" "$8" "$9" "${10}" "${11}" "$(config_repo_slug)" "$(pwd -P)" <<'PY' || return 1
import datetime, json, sys
path, tag, bare, target, branch, prerelease, start_commit, previous_tag, tag_strategy, pr_flow, provider, plan_raw, repo, repo_dir = sys.argv[1:15]
try:
    plan = json.loads(plan_raw)
except Exception:
    sys.exit("Invalid plan snapshot JSON")
if not isinstance(plan, dict):
    sys.exit("Invalid plan snapshot")
expected = {
    "version": tag, "target": target, "branch": branch,
    "prerelease": prerelease == "true", "previousTag": previous_tag,
    "analyzedHead": start_commit,
}
for key, value in expected.items():
    if plan.get(key) != value:
        sys.exit("Plan snapshot disagrees with release state: " + key)
now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
data = {
    "schemaVersion": 1,
    "repo": repo,
    "repoDir": repo_dir,
    "version": tag,
    "bareVersion": bare,
    "target": target,
    "branch": branch,
    "prerelease": prerelease == "true",
    "status": "running",
    "failedStage": "",
    "failedCode": 0,
    "stages": {},
    "startedAt": now,
    "updatedAt": now,
    "releaseUrl": "",
    "assets": [],
    "delta": {},
    "pr": "",
    "releaseBranch": "",
    "startCommit": start_commit,
    "previousTag": previous_tag,
    "tagStrategy": tag_strategy,
    "prFlow": pr_flow,
    "provider": provider,
    "plan": plan,
}
with open(path, "x", encoding="utf-8") as fh:
    json.dump(data, fh, ensure_ascii=False, indent=2)
    fh.write("\n")
PY
}

state_fail() { # state_fail <stage> <code>
    state_set failedStage "$1" || return 1
    state_set failedCode "$2" || return 1
    state_set status "failed" || return 1
    state_stage "$1" "failed" || return 1
    return 0
}

state_complete() {
    # One transition: a completed report must not strand a running release.
    state_require_lock || return 1
    python3 - "$STATE_FILE" <<'PY'
import datetime, json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    data = json.load(fh)
if data["stages"].get("verify") != "done" or data["stages"].get("report") != "in_progress":
    sys.exit("Cannot complete release without verification and report")
data["stages"]["report"] = "done"
data.update(status="done", failedStage="", failedCode=0,
            updatedAt=datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump(data, fh, ensure_ascii=False, indent=2)
    fh.write("\n")
PY
}

state_clear() {
    state_require_lock || return 1
    if [ -L "$STATE_FILE" ]; then
        err "拒绝符号链接状态文件，拒绝清理: $STATE_FILE"
        return 1
    fi
    if state_path_exists "$STATE_FILE"; then
        if [ -L "$STATE_FILE" ] || [ ! -f "$STATE_FILE" ]; then
            err "拒绝非普通状态文件，拒绝清理: $STATE_FILE"
            return 1
        fi
        local archived
        archived="$(state_archive_file "$STATE_FILE")" || {
            err "无法归档现有状态文件，拒绝清理: $STATE_FILE"
            return 1
        }
        printf '旧状态已归档（可恢复）: %s -> %s\n' "$STATE_FILE" "$archived" >&2
    fi
    return 0
}

state_lock() {
    state_paths
    if ! state_ensure_private_dir "$STATE_DIR"; then
        die 11 "状态目录不可用（拒绝符号链接或非目录）: $STATE_DIR"
    fi
    if state_path_exists "$STATE_LOCK_DIR"; then
        die 11 "发版锁已存在；锁内容不可信，不会读取其中 pid/时间，也不会自动清理/移动，请人工确认归属: $STATE_LOCK_DIR"
    fi
    STATE_LOCK_TOKEN="$$-$(date +%s)-${RANDOM:-0}"
    if ! mkdir -m 700 "$STATE_LOCK_DIR" 2>/dev/null; then
        die 11 "无法获取发版锁（已存在或创建失败，保留现场不清理）: $STATE_LOCK_DIR"
    fi
    local failed_dir=""
    if ! chmod 700 "$STATE_LOCK_DIR" 2>/dev/null; then
        failed_dir="${STATE_DIR}/.release-lock-incomplete-${STATE_LOCK_TOKEN}"
        state_move_no_clobber "$STATE_LOCK_DIR" "$failed_dir" || true
        die 11 "无法设置发版锁私有权限: $STATE_LOCK_DIR"
    fi
    if ! printf '%s' "$$" > "$STATE_LOCK_DIR/pid" 2>/dev/null \
        || ! printf '%s' "$STATE_LOCK_TOKEN" > "$STATE_LOCK_DIR/owner" 2>/dev/null \
        || ! printf '%s' "$(date +%s)" > "$STATE_LOCK_DIR/created" 2>/dev/null; then
        failed_dir="${STATE_DIR}/.release-lock-incomplete-${STATE_LOCK_TOKEN}"
        if ! state_move_no_clobber "$STATE_LOCK_DIR" "$failed_dir"; then
            printf '⚠️  无法写入发版锁且未能保留到隔离路径: %s\n' "$STATE_LOCK_DIR" >&2
        fi
        die 11 "无法写入发版锁文件: $STATE_LOCK_DIR"
    fi
    STATE_LOCK_OWNED=1
}

state_unlock() {
    if [ "${STATE_LOCK_OWNED:-0}" != "1" ]; then
        return 0
    fi
    local released_root token dest n=1
    if [ -z "${STATE_DIR:-}" ] || state_path_has_symlink_component "$STATE_DIR" || [ -L "${STATE_DIR:-}" ] || [ ! -d "${STATE_DIR:-}" ]; then
        printf '⚠️  状态目录不可用，拒绝释放发版锁: %s\n' "${STATE_DIR:-}" >&2
        return 1
    fi
    if ! state_lock_owned; then
        printf '⚠️  发版锁已不属于当前进程或路径被替换，拒绝释放/移动: %s\n' "${STATE_LOCK_DIR:-}" >&2
        return 1
    fi
    released_root="${STATE_DIR}/released-locks"
    if ! state_ensure_private_dir "$released_root"; then
        return 1
    fi
    if ! chmod 700 "$released_root" 2>/dev/null; then
        printf '⚠️  无法设置释放记录目录私有权限: %s\n' "$released_root" >&2
        return 1
    fi
    token="$(printf '%s' "${STATE_LOCK_TOKEN:-$$}" | tr -c 'A-Za-z0-9._-' '_')"
    dest="${released_root}/lock-${token}.preserved"
    while state_path_exists "$dest"; do
        dest="${released_root}/lock-${token}.${n}.preserved"
        n=$((n + 1))
    done
    if state_move_no_clobber "$STATE_LOCK_DIR" "$dest"; then
        STATE_LOCK_OWNED=0
        return 0
    fi
    printf '⚠️  无法释放发版锁（无覆盖同卷移动失败，保留原锁）: %s\n' "$STATE_LOCK_DIR" >&2
    return 1
}
