#!/usr/bin/env bash
# release.sh - universal release entry point.
#
# Commands: doctor | plan | run | resume | verify | rollback | version
# Exit codes: 0 ok, 10 config, 11 preflight, 12 plan/version, 13 build,
#             14 publish, 15 verify, 20 aborted.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RS_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

. "$SCRIPT_DIR/lib/common.sh"
. "$SCRIPT_DIR/lib/output.sh"
. "$SCRIPT_DIR/lib/config.sh"
. "$SCRIPT_DIR/lib/state.sh"
. "$SCRIPT_DIR/lib/provider.sh"
. "$SCRIPT_DIR/lib/build.sh"
. "$SCRIPT_DIR/lib/feed.sh"
. "$SCRIPT_DIR/lib/notes.sh"
. "$SCRIPT_DIR/lib/docs.sh"
. "$SCRIPT_DIR/lib/readme.sh"
. "$SCRIPT_DIR/lib/host.sh"

CMD=""
VERSION_ARG=""
TARGET_ARG="auto"
REPO_DIR_ARG=""
YES=0
JSON=0
DRY_RUN=0
RESUME=0
RESTART=0
FORCE=0
UPDATE=0
SKIP_BUILD=0
SKIP_RELEASE=0
THROUGH=""
QUIET=0

usage() {
    cat <<'EOF'
Usage: release.sh <command> [options]

Commands:
  doctor      check git, provider auth, config, dependencies, disk, branch
  plan        analyze changes and print the release plan (no writes)
  run         execute the release; requires --yes after Gate 1 + Gate 2
  resume      continue the last incomplete release
  verify      verify tag, release assets, feed and delta
  rollback    preview a corrective release; destructive rollback is disabled
  version     print the skill version

Options:
  --version <v>     explicit version (e.g. 4.3.0 or v4.3.0)
  --target <line>   auto | develop | stable
  --repo-dir <dir>  project directory (default: current directory)
  --yes, -y         confirm Gate 1 + Gate 2 (agents call after confirmation)
  --json            machine-readable output
  --dry-run         plan only; never writes
  --resume          continue from the last unfinished stage
  --restart         archive an unfinished state and start over
  --force           legacy option; never permits destructive rollback
  --update          update notes/title of an existing Release
  --skip-build      skip the local build
  --skip-release    stop before creating a Release
  --through <stage> stop after a stage (tests/debug)
  --quiet           fewer messages
  --help, -h        show this help
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        doctor|plan|run|resume|verify|rollback|version)
            if [ -n "$CMD" ]; then
                die 10 "未知参数: $1"
            fi
            CMD="$1"
            shift
            ;;
        --version) VERSION_ARG="${2:-}"; shift 2 ;;
        --version=*) VERSION_ARG="${1#*=}"; shift ;;
        --target) TARGET_ARG="${2:-auto}"; shift 2 ;;
        --target=*) TARGET_ARG="${1#*=}"; shift ;;
        --repo-dir) REPO_DIR_ARG="${2:-}"; shift 2 ;;
        --repo-dir=*) REPO_DIR_ARG="${1#*=}"; shift ;;
        --yes|-y) YES=1; shift ;;
        --json) JSON=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        --resume) RESUME=1; shift ;;
        --restart) RESTART=1; shift ;;
        --force) FORCE=1; shift ;;
        --update) UPDATE=1; shift ;;
        --skip-build) SKIP_BUILD=1; shift ;;
        --skip-release) SKIP_RELEASE=1; shift ;;
        --through) THROUGH="${2:-}"; [ -n "$THROUGH" ] || die 10 "--through 需要阶段名"; shift 2 ;;
        --through=) die 10 "--through 需要阶段名" ;;
        --through=*) THROUGH="${1#*=}"; shift ;;
        --quiet|-q) QUIET=1; shift ;;
        --help|-h) usage; exit 0 ;;
        *) die 10 "未知参数: $1" ;;
    esac
done

[ -n "$CMD" ] || { usage; exit 10; }
case "$TARGET_ARG" in
    auto|develop|dev|stable|main) ;;
    *) die 10 "未知的目标线: $TARGET_ARG" ;;
esac
if [ "$DRY_RUN" = 1 ] || [ "$CMD" = plan ] || [ "$CMD" = doctor ] || [ "$CMD" = verify ]; then
    export GIT_OPTIONAL_LOCKS=0
fi

REPO_DIR="$(pwd -P)"
if [ -n "$REPO_DIR_ARG" ]; then
    REPO_DIR="$(cd "$REPO_DIR_ARG" && pwd -P)"
fi
cd "$REPO_DIR"

config_load "$REPO_DIR" || exit 10
if [ "$CMD" != "doctor" ]; then
    config_validate || exit 10
fi
state_paths

# ---------------------------------------------------------------------------
# Shared plan helpers
# ---------------------------------------------------------------------------

resolve_target() {
    local requested="$1" model explicit dev stable
    [ -n "${TAG_PREFIX:-}" ] || TAG_PREFIX="$(cfg tag_prefix v)"
    stable="$(cfg stable_branch main)"
    dev="$(cfg dev_branch develop)"
    case "$requested" in
        develop|dev) printf 'develop'; return 0 ;;
        stable|main) printf 'stable'; return 0 ;;
    esac
    model="$(cfg branch_model auto)"
    case "$model" in
        single) printf 'stable'; return 0 ;;
        dual) printf 'develop'; return 0 ;;
    esac
    explicit="$(cfg target_branch auto)"
    if [ -n "$explicit" ] && [ "$explicit" != "auto" ] && [ "$explicit" != "$stable" ]; then
        printf 'develop'; return 0
    fi
    if git show-ref --verify --quiet "refs/heads/$dev" \
        || git show-ref --verify --quiet "refs/remotes/origin/$dev"; then
        if git describe --tags --abbrev=0 --match "${TAG_PREFIX}*$(cfg dev_tag_suffix -dev).*" >/dev/null 2>&1; then
            printf 'develop'; return 0
        fi
    fi
    printf 'stable'
}

line_branch() {
    case "$1" in
        develop) cfg dev_branch develop ;;
        *) cfg stable_branch main ;;
    esac
}

normalize_tag() {
    local input="$1" prefix bare
    prefix="$(cfg tag_prefix v)"
    bare="$(printf '%s' "$input" | sed -E 's/^[^0-9]*//')"
    printf '%s%s' "$prefix" "$bare"
}

plan_snapshot_validate() { # <raw-json> <saved-version> <saved-target> <saved-branch> <saved-prerelease> <saved-previous> <saved-start>
    python3 - "$1" "$2" "$3" "$4" "$5" "$6" "$7" <<'PY'
import json, re, subprocess, sys
raw, saved_version, saved_target, saved_branch, saved_prerelease, saved_previous, saved_start = sys.argv[1:8]

def fail(message):
    print(message)
    sys.exit(1)

try:
    plan = json.loads(raw)
except Exception:
    fail("无法解析 JSON")
if not isinstance(plan, dict):
    fail("不是对象")
if type(plan.get("schemaVersion")) is not int or plan.get("schemaVersion") != 1:
    fail("schemaVersion 不受支持")

def valid_ref_name(tag):
    return subprocess.run(["git", "check-ref-format", "refs/tags/" + tag],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0

def git_ok(*args):
    return subprocess.run(["git", *args], stdout=subprocess.DEVNULL,
                          stderr=subprocess.DEVNULL).returncode == 0

def require_text(key, allow_empty=False):
    value = plan.get(key)
    if not isinstance(value, str) or (not value and not allow_empty) or any(ord(c) < 0x20 or ord(c) == 0x7f for c in value):
        fail("字段缺失或格式无效: " + key)
    return value

version = require_text("version")
target = require_text("target")
branch = require_text("branch")
previous_tag = require_text("previousTag", True)
baseline = require_text("baselineCandidate", True)
analyzed_head = require_text("analyzedHead")
if version != saved_version:
    fail("版本与状态不一致")
if target != saved_target or target not in ("stable", "develop"):
    fail("目标线与状态不一致")
if branch != saved_branch:
    fail("分支与状态不一致")
if previous_tag != saved_previous:
    fail("续跑基准与状态不一致")
if analyzed_head != saved_start or not re.fullmatch(r"[0-9a-f]{40}", analyzed_head):
    fail("分析时源码 HEAD 与状态不一致")
prerelease = plan.get("prerelease")
if not isinstance(prerelease, bool) or prerelease != (saved_prerelease == "true"):
    fail("预发行标记与状态不一致")
expected_pre = target == "develop" or re.search(r"-(?:dev|rc|pre|beta|alpha)\.", version) is not None
if prerelease != expected_pre:
    fail("预发行标记与版本不一致")
if plan.get("hasContent") is not True:
    fail("发版计划没有可发布内容")
commits = plan.get("commits")
if type(commits) is not int or commits < 0:
    fail("提交数无效")
if plan.get("bump") not in ("major", "minor", "patch"):
    fail("bump 无效")
previous_commit = require_text("previousCommit", True)
previous_local = plan.get("previousLocal")
if not isinstance(previous_local, bool):
    fail("基准标签来源无效")
if previous_tag:
    if not valid_ref_name(previous_tag):
        fail("上一版标签名无效")
    if not re.fullmatch(r"[0-9a-f]{40}", previous_commit):
        fail("缺少上一版提交锚点")
    if not git_ok("rev-parse", "--verify", "--quiet", previous_commit + "^{commit}"):
        fail("上一版提交锚点不存在")
    if not git_ok("merge-base", "--is-ancestor", previous_commit, analyzed_head):
        fail("上一版提交锚点不在分析 HEAD 历史中")
    if baseline and not valid_ref_name(baseline):
        fail("基准候选标签名无效")
elif previous_commit or previous_local or baseline:
    fail("无上一版时不应记录基准标签、锚点或候选")
if previous_local and baseline != previous_tag:
    fail("基准候选与上一版标签不一致")
PY
}

plan_snapshot_json() {
    python3 - "$P_VERSION" "$P_TARGET" "$P_BRANCH" "$P_PRERELEASE" "$P_PREV" "$P_PREV_COMMIT" "$P_PREV_LOCAL" "$P_BASELINE_CANDIDATE" "$P_COMMITS" "$P_BUMP" "$P_ANALYZED_HEAD" "$P_HAS_CONTENT" <<'PY'
import json, sys
version, target, branch, prerelease, prev, prev_commit, prev_local, baseline, commits, bump, head, content = sys.argv[1:13]
try:
    count = int(commits)
except ValueError:
    sys.exit("Invalid commit count")
plan = {
    "schemaVersion": 1,
    "version": version,
    "target": target,
    "branch": branch,
    "prerelease": prerelease == "true",
    "previousTag": prev,
    "previousCommit": prev_commit,
    "previousLocal": prev_local == "true",
    "baselineCandidate": baseline,
    "commits": count,
    "bump": bump,
    "analyzedHead": head,
    "hasContent": content == "true",
}
print(json.dumps(plan, ensure_ascii=False, sort_keys=True, separators=(",", ":")))
PY
}

baseline_candidate() {
    local prefix suffix stable dev tag
    prefix="$(cfg tag_prefix v)"
    suffix="$(cfg dev_tag_suffix -dev)"
    if [ -n "$suffix" ]; then
        stable="$(git describe --tags --abbrev=0 --match "${prefix}[0-9]*" --exclude "*${suffix}.*" --exclude "$P_VERSION" 2>/dev/null || true)"
        dev="$(git describe --tags --abbrev=0 --match "${prefix}*${suffix}.*" --exclude "$P_VERSION" 2>/dev/null || true)"
    else
        stable="$(git describe --tags --abbrev=0 --match "${prefix}[0-9]*" --exclude "$P_VERSION" 2>/dev/null || true)"
        dev=""
    fi
    tag="$stable"
    if [ "$P_TARGET" = develop ] && [ -n "$dev" ]; then
        tag="$dev"
    fi
    case "$tag" in
        ""|v0.0.0) printf '' ;;
        *) printf '%s' "$tag" ;;
    esac
}

baseline_stop() { # baseline_stop <initial|resume> <message>
    err "$2"
    if [ "$1" = resume ]; then
        err "续跑计划已冻结。核对标签和已执行动作后恢复原基准可继续；确认重新计划请用 --restart（归档旧状态，不撤销已发生的远端动作）"
    else
        err "计划确认后仓库基准发生变化，尚未写入状态。请重新运行 plan 并确认"
    fi
    exit 11
}

check_plan_baseline() { # <initial|resume>
    local stage="$1" candidate now_local="false" prev_commit_actual="" expected
    expected="${P_BASELINE_CANDIDATE:-}"
    if [ -n "$P_PREV" ] && git rev-parse --verify --quiet "refs/tags/$P_PREV^{commit}" >/dev/null 2>&1; then
        now_local="true"
        prev_commit_actual="$(git rev-parse --verify "refs/tags/$P_PREV^{commit}" 2>/dev/null)" ||
            baseline_stop "$stage" "无法读取基准标签: $P_PREV"
    fi
    if [ "${P_PREV_LOCAL:-false}" = true ] && [ "$now_local" != true ]; then
        baseline_stop "$stage" "基准标签已消失: $P_PREV"
    fi
    if [ "${P_PREV_LOCAL:-false}" = false ] && [ -n "$P_PREV" ] && [ "$now_local" = true ]; then
        baseline_stop "$stage" "基准标签在计划后出现: $P_PREV"
    fi
    if [ "$now_local" = true ] && [ -n "$P_PREV_COMMIT" ] && [ "$prev_commit_actual" != "$P_PREV_COMMIT" ]; then
        baseline_stop "$stage" "基准标签指向已变化: $P_PREV"
    fi
    candidate="$(baseline_candidate)"
    if [ "$candidate" != "$expected" ]; then
        baseline_stop "$stage" "基准标签已变化: ${expected:-（无）} → ${candidate:-（无）}"
    fi
}

check_plan_stability() {
    local status dirty head branch
    branch="$(current_branch)"
    [ "$branch" = "$P_BRANCH" ] ||
        die 11 "计划确认后分支已变化（当前 $branch，预期 $P_BRANCH），未写入状态。请回到目标分支并重新运行 plan"
    head="$(git rev-parse --verify HEAD 2>/dev/null || true)"
    [ -n "$head" ] && [ "$head" = "$P_ANALYZED_HEAD" ] ||
        die 11 "计划确认后 HEAD 已变化，未写入状态。请重新运行 plan 并确认"
    status="$(git status --porcelain)" || die 11 "无法核实工作区状态，未写入状态"
    dirty="$(filter_status "$status" "$P_IGNORES")" || die 11 "无法解析工作区状态，未写入状态"
    [ "$dirty" = "$P_DIRTY_LINES" ] ||
        die 11 "计划确认后工作区已变化，未写入状态。请重新运行 plan 并确认"
    check_plan_baseline initial
}

resume_plan_load() {
    local saved_version saved_bare saved_target saved_branch saved_repo saved_dir saved_status saved_prev saved_pre saved_start
    local raw reason fields
    saved_version="$(state_read version)" || die 11 "无法读取续跑版本"
    saved_bare="$(state_read bareVersion)" || die 11 "无法读取续跑版本号"
    saved_target="$(state_read target)" || die 11 "无法读取续跑目标"
    saved_branch="$(state_read branch)" || die 11 "无法读取续跑分支"
    saved_repo="$(state_read repo)" || die 11 "无法读取续跑仓库"
    saved_dir="$(state_read repoDir)" || die 11 "无法读取续跑目录"
    saved_status="$(state_read status)" || die 11 "无法读取续跑状态"
    saved_prev="$(state_read previousTag)" || die 11 "无法读取续跑基准"
    saved_pre="$(state_read prerelease)" || die 11 "无法读取续跑预发行标记"
    saved_start="$(state_read startCommit)" || die 11 "无法读取续跑起点"
    case "$saved_status" in running|failed) ;; *) die 11 "仅可续跑未完成的发版" ;; esac
    [ -n "$saved_version" ] && [ -n "$saved_bare" ] && [ -n "$saved_target" ] && [ -n "$saved_branch" ] ||
        die 11 "续跑状态缺少版本、目标或分支"
    [ "$saved_target" = "$P_TARGET" ] && [ "$saved_branch" = "$P_BRANCH" ] &&
        [ "$saved_repo" = "$REPO_SLUG" ] && [ "$saved_dir" = "$(pwd -P)" ] ||
        die 11 "续跑仓库、版本或目标不一致"
    raw="$(state_read plan)" || die 11 "无法读取续跑计划快照"
    if [ -z "$raw" ]; then
        die 11 "未完成状态缺少计划快照，不能从当前 Git 历史推断。请先核对已执行动作；确认后用 --restart 重新计划（不撤销已发生的远端动作）"
    fi
    if ! reason="$(plan_snapshot_validate "$raw" "$saved_version" "$saved_target" "$saved_branch" "$saved_pre" "$saved_prev" "$saved_start" 2>&1)"; then
        die 11 "续跑计划快照无效：${reason:-未知原因}。请先核对已执行动作；确认后用 --restart 重新计划（不撤销已发生的远端动作）"
    fi
    if [ -n "$VERSION_ARG" ] && [ "$(normalize_tag "$VERSION_ARG")" != "$saved_version" ]; then
        die 11 "指定版本与续跑状态不一致"
    fi
    P_VERSION="$saved_version"
    P_VERSION_BARE="$saved_bare"
    [ "$P_VERSION_BARE" = "$(printf '%s' "$P_VERSION" | sed -E 's/^[^0-9]*//')" ] ||
        die 11 "续跑版本号不一致"
    fields="$(python3 - "$raw" <<'PY'
import json, sys
plan = json.loads(sys.argv[1])
print("\x1f".join([
    plan["previousTag"], plan["previousCommit"],
    "true" if plan["previousLocal"] else "false",
    plan["baselineCandidate"], str(plan["commits"]), plan["bump"],
    plan["analyzedHead"], "true" if plan["hasContent"] else "false",
]))
PY
)" || die 11 "无法读取续跑计划快照"
    IFS=$'\x1f' read -r P_PREV P_PREV_COMMIT P_PREV_LOCAL P_BASELINE_CANDIDATE P_COMMITS P_BUMP P_ANALYZED_HEAD P_HAS_CONTENT <<EOF
$fields
EOF
    P_BASE="${P_PREV:-v0.0.0}"
    P_PREV_BASE="$P_BASE"
    P_PLAN_RAW="$raw"
}

verify_locked_resume_plan() {
    local locked_plan
    locked_plan="$(state_read plan)" || die 11 "无法核实续跑计划快照"
    if ! python3 - "$P_PLAN_RAW" "$locked_plan" <<'PY'
import json, sys
try:
    before = json.loads(sys.argv[1])
    after = json.loads(sys.argv[2])
    canonical = lambda v: json.dumps(v, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
except Exception:
    sys.exit(1)
sys.exit(0 if canonical(before) == canonical(after) else 1)
PY
    then
        die 11 "续跑计划快照在确认后发生变化，已停止执行。请核对状态文件后再决定是否 --restart"
    fi
    check_branch
    check_plan_baseline resume
}

compute_plan() {
    build_detect
    P_PROJECT_TYPE="$DETECTED_PROJECT_TYPE"
    TAG_PREFIX="$(cfg tag_prefix v)"
    PROVIDER="$(config_provider)"
    REPO_SLUG="$(config_repo_slug)"
    if [ "$PROVIDER" = "gitlab" ]; then
        die 10 "provider=gitlab 尚未实现（仅支持 github / none）"
    fi
    if [ "$PROVIDER" = "github" ] && [ -z "$REPO_SLUG" ]; then
        die 10 "provider=github，但无法解析 owner/repo"
    fi

    P_TARGET="$(resolve_target "$TARGET_ARG")"
    P_BRANCH="$(line_branch "$P_TARGET")"
    P_TAG_STRATEGY="$(cfg tag_strategy local)"
    P_PR_FLOW="$(cfg pr_flow auto)"
    git check-ref-format --branch "$P_BRANCH" >/dev/null || die 10 "无效的发布分支"
    if [ "$(cfg ci_mode local)" = ci ] && [ "$PROVIDER" != github ]; then
        die 10 "ci_mode=ci 需要 GitHub 远端交付证据；其他平台请使用项目已有流程"
    fi
    if [ "$P_TAG_STRATEGY" = provider ] && [ "$PROVIDER" != github ]; then
        die 10 "tag_strategy=provider 需要 provider=github"
    fi

    local analysis rc
    if [ "$RESUME" = "1" ]; then
        resume_plan_load
        check_plan_baseline resume
    else
        if analysis="$(bash "$RS_ROOT/scripts/analyze-changes.sh" --json --target "$P_TARGET" 2>/dev/null)"; then
            rc=0
        else
            rc=$?
        fi
        [ "$rc" -eq 0 ] || die 12 "变更分析失败（analyze-changes.sh exit ${rc}）"

        P_ANALYZED_HEAD="$(git rev-parse --verify HEAD 2>/dev/null)" || die 12 "无法读取当前源码 HEAD"
        P_BASE="$(json_field "$analysis" current "v0.0.0")"
        [ -n "$P_BASE" ] || P_BASE="v0.0.0"
        P_PREV_BASE="$P_BASE"
        P_PREV_COMMIT="$(json_field "$analysis" base_commit "")"
        P_BUMP="$(json_field "$analysis" suggested_bump "patch")"
        P_COMMITS="$(json_field "$analysis" commits 0)"
        P_HAS_CONTENT="$(json_field "$analysis" has_content false)"
        local stable_base dev_base prev_commit_now
        stable_base="$(json_field "$analysis" stable_base "v0.0.0")"
        dev_base="$(json_field "$analysis" dev_base "")"
        if [ "$P_TARGET" = "develop" ] && [ -n "$dev_base" ]; then
            P_PREV="$dev_base"
        else
            P_PREV="$stable_base"
        fi
        case "$P_PREV" in
            ""|"v0.0.0") P_PREV="" ;;
        esac
        P_PREV_LOCAL=false
        if [ -n "$P_PREV" ] && git rev-parse --verify --quiet "refs/tags/$P_PREV^{commit}" >/dev/null 2>&1; then
            P_PREV_LOCAL=true
            prev_commit_now="$(git rev-parse --verify "refs/tags/$P_PREV^{commit}" 2>/dev/null)" ||
                die 12 "无法读取上一版标签: $P_PREV"
            if [ -n "$P_PREV_COMMIT" ] && [ "$P_PREV_COMMIT" != "$prev_commit_now" ]; then
                die 12 "上一版标签与分析基准提交不一致: $P_PREV"
            fi
            P_PREV_COMMIT="$prev_commit_now"
        fi
        if [ -n "$P_PREV" ] && [ -z "$P_PREV_COMMIT" ]; then
            die 12 "上一版缺少可核实的提交锚点: $P_PREV"
        fi

        if [ -n "$VERSION_ARG" ]; then
            P_VERSION="$(normalize_tag "$VERSION_ARG")"
        elif [ "$P_TARGET" = "develop" ]; then
            P_VERSION="$(json_field "$analysis" next "")"
        else
            P_VERSION="$(json_field "$analysis" suggested_stable_version "")"
        fi
        [ -n "$P_VERSION" ] || die 12 "无法确定版本号"
        P_VERSION_BARE=""
        P_BASELINE_CANDIDATE="$(baseline_candidate)"
    fi
    [ -n "${P_VERSION_BARE:-}" ] || P_VERSION_BARE="$(printf '%s' "$P_VERSION" | sed -E 's/^[^0-9]*//')"

    P_PRERELEASE="false"
    case "$P_VERSION" in
        *-dev.*|*-rc.*|*-pre.*|*-beta.*|*-alpha.*) P_PRERELEASE="true" ;;
    esac
    [ "$P_TARGET" = "develop" ] && P_PRERELEASE="true"
    if [ "$P_PRERELEASE" = "true" ]; then
        P_PRERELEASE_LABEL="Pre-release"
    else
        P_PRERELEASE_LABEL="正式 Release"
    fi

    readme_plan_fields

    P_IGNORES="$(cfg_list ignore_dirty)"
    local status
    status="$(git status --porcelain)" || die 11 "无法核实工作区状态"
    P_DIRTY_LINES="$(filter_status "$status" "$P_IGNORES")" || die 11 "无法解析工作区状态"
    P_DIRTY_PATHS="$(status_paths "$P_DIRTY_LINES")"
    P_DIRTY_TRACKED="$(printf '%s\n' "$P_DIRTY_LINES" | awk 'NF && substr($0, 1, 2) != "??" { n++ } END { print n + 0 }')"
    P_DIRTY_UNTRACKED="$(printf '%s\n' "$P_DIRTY_LINES" | awk 'NF && substr($0, 1, 2) == "??" { n++ } END { print n + 0 }')"

    P_DOCS=""
    local doc
    while IFS= read -r doc; do
        [ -n "$doc" ] || continue
        [ -f "$doc" ] || continue
        if [ -z "$P_DOCS" ]; then
            P_DOCS="$doc"
        else
            P_DOCS="$P_DOCS
$doc"
        fi
    done <<EOF
$(cfg_list docs)
EOF

    P_BUILD_CMD="$(build_command_resolve "$P_TARGET")"
    feed_resolve
    P_FEED_KIND="$FEED_KIND"
    P_FEED_CMD="$FEED_COMMAND"
    if [ "$P_FEED_KIND" = none ] && [ "$(cfg delta_strategy auto)" = always ]; then
        die 10 "delta_strategy=always 需要明确的更新器"
    fi
    FULL_REASON=""
    P_FULL_REASON=""
    # Three different situations must not collapse into one sentence. "The project has no
    # updater", "the updater exists but no command was configured", and "the feed is
    # generated by CI" are all reported as `update_feed=none` by the resolvers, and
    # printing 「无更新包」for any of them tells the reader a check passed when nothing
    # was checked. Skill rule 9: when an input is missing, say so.
    P_DELTA_EXPECTATION="无更新器（update_feed=none），未校验更新包"
    if [ "$P_FEED_KIND" != "none" ]; then
        if [ "$(cfg ci_mode local)" = "ci" ]; then
            # ci_mode=ci means the project builds and signs its feed in CI. That is a
            # complete answer on its own, so it must be tested before "no feed command":
            # a project whose feed is generated by CI legitimately has no local command,
            # and reporting that as "未配置" would describe a real setup as a mistake.
            P_DELTA_EXPECTATION="更新包由 CI 生成（ci_mode=ci），本地未校验"
            P_FULL_REASON="ci_mode=ci，feed 在 CI 生成"
        elif [ -z "$P_FEED_CMD" ]; then
            P_DELTA_EXPECTATION="有更新器（${P_FEED_KIND}）但未配置 feed 命令，未校验更新包"
            P_FULL_REASON="未配置 update_feed_command"
        else
            feed_seed_previous "$P_PREV" "true" >/dev/null 2>&1 || die 13 "$FULL_REASON"
            if [ "$FEED_SEED_READY" = "true" ]; then
                P_DELTA_EXPECTATION="上一版产物可获取，预期差分"
            else
                P_DELTA_EXPECTATION="完整包（${FULL_REASON}）"
                P_FULL_REASON="$FULL_REASON"
            fi
        fi
    fi

    P_SUMMARY="$(cfg summary "$P_VERSION")"
    [ -n "$P_SUMMARY" ] || P_SUMMARY="$P_VERSION"
    P_CONFIG_SOURCES="$(config_print_sources)"
}

plan_json() {
    export P_RELEASE_TITLE P_NOTES_STYLE
    P_RELEASE_TITLE="$(notes_title "$P_VERSION" "$P_VERSION_BARE")"
    P_NOTES_STYLE="$(notes_style_resolve)"
    export P_VERSION P_VERSION_BARE P_TARGET P_BRANCH P_PREV P_PREV_BASE P_BUMP
    export P_COMMITS P_DIRTY_TRACKED P_DIRTY_UNTRACKED P_DIRTY_PATHS P_HAS_CONTENT
    export P_DOCS P_BUILD_CMD P_FEED_KIND P_FEED_CMD P_DELTA_EXPECTATION P_FULL_REASON
    export P_PRERELEASE P_CONFIG_SOURCES P_SUMMARY PROVIDER REPO_SLUG P_PROJECT_TYPE P_PR_FLOW P_TAG_STRATEGY
    export P_README_CONFIG_MODE P_README_MODE P_README_WRITE_POLICY P_README_REVIEW_ON P_README_REVIEW_REQUIRED P_README_CHECK_CMD
    python3 - <<'PY'
import json, os

def lines(name):
    return [x for x in os.environ.get(name, "").splitlines() if x]

config = json.loads(os.environ["RS_CONFIG_JSON"])
plan = {
    "tag": os.environ.get("P_VERSION", ""),
    "version": os.environ.get("P_VERSION_BARE", ""),
    "target": os.environ.get("P_TARGET", ""),
    "branch": os.environ.get("P_BRANCH", ""),
    "previousTag": os.environ.get("P_PREV", ""),
    "bump": os.environ.get("P_BUMP", ""),
    "commits": int(os.environ.get("P_COMMITS", "0") or 0),
    "dirty": {
        "tracked": int(os.environ.get("P_DIRTY_TRACKED", "0") or 0),
        "untracked": int(os.environ.get("P_DIRTY_UNTRACKED", "0") or 0),
        "files": lines("P_DIRTY_PATHS"),
    },
    "docs": lines("P_DOCS"),
    "readme": {
        "configuredMode": os.environ.get("P_README_CONFIG_MODE", ""),
        "mode": os.environ.get("P_README_MODE", ""),
        "writePolicy": os.environ.get("P_README_WRITE_POLICY", ""),
        "reviewOn": os.environ.get("P_README_REVIEW_ON", ""),
        "majorReviewRequired": os.environ.get("P_README_REVIEW_REQUIRED", "false") == "true",
        "checkCommand": os.environ.get("P_README_CHECK_CMD", ""),
    },
    "versionFiles": config.get("version_files", []),
    "prFlow": os.environ["P_PR_FLOW"],
    "tagStrategy": os.environ["P_TAG_STRATEGY"],
    "ciMode": config.get("ci_mode", "local"),
    "releaseTitle": os.environ["P_RELEASE_TITLE"],
    "notesStyle": os.environ["P_NOTES_STYLE"],
    "releaseAssets": config.get("release_assets", ""),
    "ignoreDirty": config.get("ignore_dirty", []),
    "build": {
        "type": os.environ.get("P_PROJECT_TYPE", "unknown"),
        "command": os.environ.get("P_BUILD_CMD", ""),
    },
    "feed": {
        "kind": os.environ.get("P_FEED_KIND", "none"),
        "command": os.environ.get("P_FEED_CMD", ""),
        "expected": os.environ.get("P_DELTA_EXPECTATION", ""),
        "fullPackageReason": os.environ.get("P_FULL_REASON", ""),
    },
    "prerelease": os.environ.get("P_PRERELEASE", "false") == "true",
    "provider": os.environ.get("PROVIDER", ""),
    "repo": os.environ.get("REPO_SLUG", ""),
    "configSources": lines("P_CONFIG_SOURCES"),
    "summary": os.environ.get("P_SUMMARY", ""),
    "hasContent": os.environ.get("P_HAS_CONTENT", "false") == "true",
}
print(json.dumps(plan, ensure_ascii=False, indent=2))
PY
}

validate_plan_version() {
    local out rc tag_commit head tag_status
    [ -n "${P_PREV_BASE:-}" ] || P_PREV_BASE="${P_BASE:-v0.0.0}"
    git check-ref-format "refs/tags/$P_VERSION" && [[ "$P_VERSION" != -* ]] || die 12 "无效的版本标签"
    if [ "$RESUME" = 1 ] && [ "$P_TAG_STRATEGY" = local ]; then
        tag_status="$(state_stage_status tag)" || die 11 "无法读取 tag 阶段状态"
        if [ "$tag_status" = done ]; then
            tag_commit="$(git rev-parse --verify "refs/tags/$P_VERSION^{commit}" 2>/dev/null)" ||
                die 12 "续跑 tag 不存在"
            head="$(git rev-parse --verify HEAD 2>/dev/null)" || die 12 "无法核实 HEAD"
            [ "$tag_commit" = "$head" ] || die 12 "续跑 tag 与 HEAD 不一致"
        fi
    fi
    if out="$(bash "$RS_ROOT/scripts/validate-version.sh" "$P_VERSION" "$P_PREV_BASE" --target "$P_TARGET" 2>&1)"; then
        rc=0
    else
        rc=$?
    fi
    if [ "$rc" -ne 0 ]; then
        err "版本校验失败:"
        printf '%s\n' "$out" >&2
        exit 12
    fi
    info "$out"
}

check_branch() {
    local current rb
    current="$(current_branch)"
    if [ "$RESUME" = 1 ] && [ "$current" != "$P_BRANCH" ]; then
        rb="$(state_read releaseBranch)" || die 11 "无法读取发版分支"
        if [ -n "$rb" ] && [ "$current" = "$rb" ] && [ "$rb" = "release/$P_VERSION_BARE" ]; then
            return 0
        fi
    fi
    if [ "$current" != "$P_BRANCH" ]; then
        die 11 "当前分支是 ${current}，发版目标是 ${P_BRANCH}。先执行: git checkout $P_BRANCH"
    fi
}

resolve_pr_flow() {
    local protected branch url slug
    if [ "$PROVIDER" != github ]; then
        [ "$P_PR_FLOW" != always ] || die 10 "PR 流程需要 GitHub"
        if [ -n "$(github_slug "$(git remote get-url --push origin 2>/dev/null || true)")" ]; then
            die 11 "provider=none 未核实 GitHub 分支保护，不能代为直推；请按项目流程处理"
        fi
        if [ "$P_PR_FLOW" = auto ] && git remote get-url origin >/dev/null 2>&1; then
            die 11 "无法自动核实非 GitHub 的分支保护；确认允许直推后设置 pr_flow=never"
        fi
        P_PR_FLOW=never
        return
    fi
    url="$(git remote get-url --push --all origin)" || die 11 "GitHub 发布需要 origin"
    slug="$(github_slug "$url")"
    if [ -z "$slug" ] && [ -d "$url" ] && [ "$url" = "$(git remote get-url origin)" ]; then
        # A local mirror is not evidence that GitHub received the commit.
        [ -n "$(cfg repo '')" ] || die 11 "本地镜像需要显式设置 GitHub 仓库"
    elif [ "$slug" != "$REPO_SLUG" ] || [ "$(github_slug "$(git remote get-url origin)")" != "$REPO_SLUG" ]; then
        die 11 "origin 与发布仓库不一致或无法核实"
    fi
    if [ "$P_PR_FLOW" != always ]; then
        branch="$(python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1], safe=""))' "$P_BRANCH")"
        protected="$(gh api "repos/$REPO_SLUG/branches/$branch" --jq '.protected')" || die 11 "无法核实目标分支保护"
        case "$protected" in
            true)
                [ "$P_PR_FLOW" != never ] || die 11 "目标受保护，不能按 pr_flow=never 直推"
                P_PR_FLOW=always ;;
            false) P_PR_FLOW=never ;;
            *) die 11 "目标分支保护状态未知" ;;
        esac
    fi
    if [ "$P_PR_FLOW" = always ] && [ "$(cfg_bool release_branch true)" != true ]; then
        die 10 "PR 流程要求独立发版分支"
    fi
}

# ---------------------------------------------------------------------------
# doctor
# ---------------------------------------------------------------------------

cmd_doctor() {
    local total fail cfg_rc cfg_err rows=""
    fail=0

    check() {
        local status="$1" name="$2" detail="$3" fix="${4:-}"
        print_check "$status" "$name" "$detail" "$fix"
        rows="${rows}${status}	${name}	${detail}	${fix}
"
        if [ "$status" = "fail" ]; then
            fail=$((fail + 1))
        fi
        return 0
    }

    if git rev-parse --git-dir >/dev/null 2>&1; then
        check pass "git" "$(pwd -P)"
    else
        check fail "git" "不是 Git 仓库" "cd 到仓库根目录"
    fi

    if git remote get-url origin >/dev/null 2>&1; then
        check pass "remote" "已配置 origin"
    else
        check warn "remote" "没有 origin" "git remote add origin <url>"
    fi

    local provider
    provider="$(config_provider)"
    case "$provider" in
        github)
            if have gh; then
                if gh auth status >/dev/null 2>&1; then
                    check pass "provider" "github，gh 已登录"
                else
                    check fail "provider" "gh 未登录" "gh auth login"
                fi
            else
                check fail "provider" "缺少 gh CLI" "brew install gh"
            fi
            ;;
        none)
            check warn "provider" "none（不创建平台 Release；配置 origin 后仍可能推送）" "核对 Git 推送范围"
            ;;
        gitlab)
            check fail "provider" "gitlab 尚未实现" "请使用项目已有的发布流程"
            ;;
    esac

    if cfg_err="$(config_validate 2>&1)"; then
        cfg_rc=0
    else
        cfg_rc=$?
    fi
    if [ "$cfg_rc" -eq 0 ]; then
        check pass "config" "$(config_summary)"
    else
        check fail "config" "$(printf '%s' "$cfg_err" | tr '\n' ' ')" "修正 JSON 后重试"
    fi
    if [ "${RS_CONFIG_LEGACY:-0}" = "1" ]; then
        check warn "config path" "正在读取旧路径 ~/.config/opencode/release.json" "迁移到 \${XDG_CONFIG_HOME:-~/.config}/release-skill/config.json"
    fi

    for dep in git python3 bash; do
        if have "$dep"; then
            check pass "dep:$dep" "$(command -v "$dep")"
        else
            check fail "dep:$dep" "缺失"
        fi
    done

    local branch target
    branch="$(current_branch)"
    target="$(line_branch "$(resolve_target "$TARGET_ARG")")"
    if git show-ref --verify --quiet "refs/heads/$target" \
        || git show-ref --verify --quiet "refs/remotes/origin/$target"; then
        check pass "branch" "当前 $branch / 目标 $target"
    else
        check fail "branch" "目标分支 $target 不存在" "git checkout -b $target"
    fi

    local dirty status
    status="$(git status --porcelain)" || return 11
    dirty="$(filter_status "$status" "$(cfg_list ignore_dirty)")"
    if [ -z "$dirty" ] && git diff --cached --quiet && git diff --quiet; then
        check pass "worktree" "干净"
    else
        check warn "worktree" "已有改动，发版前请单独核对处理；不会自动并入提交" ""
    fi

    local kb
    kb="$(df -Pk . 2>/dev/null | awk 'NR==2 {print $4}' || printf '0')"
    if [ "${kb:-0}" -gt 102400 ]; then
        check pass "disk" "$((kb / 1024))MB 可用"
    else
        check warn "disk" "${kb:-0}KB 可用" "清理磁盘后再发版"
    fi

    local dir
    for dir in "$(config_state_dir)" "$(config_cache_dir)"; do
        if [ -L "$dir" ] || { [ -e "$dir" ] && { [ ! -d "$dir" ] || [ ! -w "$dir" ]; }; }; then
            check fail "local dir" "路径不安全或不可写: $dir"
        elif [ ! -d "$dir" ]; then
            check warn "local dir" "目录尚未创建，未测试写入: $dir"
        else
            check pass "local dir" "$dir"
        fi
    done

    local vf="" sk="" pj="" v sv pv
    [ -f "release/VERSION" ] && vf="release/VERSION"
    [ -f "release/SKILL.md" ] && sk="release/SKILL.md"
    [ -f ".claude-plugin/plugin.json" ] && pj=".claude-plugin/plugin.json"
    if [ -n "$vf" ] && [ -n "$sk" ] && [ -n "$pj" ]; then
        v="$(cat "$vf")"
        sv="$(python3 - "$sk" <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
match = re.match(r"^---\n(.*?)\n---", text, re.S)
block = match.group(1) if match else ""
m = re.search(r"^\s+version:\s*\"?([^\"\n]+)\"?\s*$", block, re.M)
print(m.group(1).strip() if m else "")
PY
)"
        pv="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("version",""))' "$pj")"
        if [ "$v" = "$sv" ] && [ "$v" = "$pv" ]; then
            check pass "version sync" "$v"
        else
            check fail "version sync" "VERSION=$v SKILL=$sv plugin=$pv" "统一版本源"
        fi
    fi

    total="$(printf '%s' "$rows" | wc -l | tr -d ' ')"
    if [ "$JSON" = "1" ]; then
        printf '%s' "$rows" | python3 -c '
import json, sys
rows = []
for line in sys.stdin:
    parts = line.rstrip("\n").split("\t")
    if len(parts) < 3:
        continue
    status, name, detail = parts[:3]
    fix = parts[3] if len(parts) > 3 else ""
    rows.append({"status": status, "name": name, "detail": detail, "fix": fix})
print(json.dumps({"ok": all(r["status"] != "fail" for r in rows), "checks": rows}, ensure_ascii=False, indent=2))
'
    else
        printf '\n%s 项检查，%s 项失败\n' "$total" "$fail"
    fi
    [ "$fail" -eq 0 ] || exit 11
}

# ---------------------------------------------------------------------------
# plan / run
# ---------------------------------------------------------------------------

cmd_plan() {
    compute_plan
    if [ "$P_HAS_CONTENT" != "true" ] && [ "$RESUME" != 1 ]; then
        if [ "$JSON" = "1" ]; then plan_json; else
            warn "基准 $P_BASE 以来没有变更，无需发版"
        fi
        exit 12
    fi
    validate_plan_version
    if [ "$JSON" = "1" ]; then
        plan_json
    else
        print_plan_human
    fi
}

stage_docs() {
    local out rc status
    status="$(git status --porcelain --untracked-files=all)" || return 11
    if ! git diff --cached --quiet || ! git diff --quiet ||
        [ -n "$(filter_status "$status" "$P_IGNORES")" ]; then
        err "已有未提交内容，停止更新发版文档；请先单独核对处理"
        return 11
    fi
    if ! readme_run_checks; then
        return 10
    fi
    if out="$(docs_update "$P_VERSION" "$P_VERSION_BARE" "$P_PREV" 2>&1)"; then
        rc=0
    else
        rc=$?
    fi
    printf '%s\n' "$out" >&2
    [ "$rc" -eq 0 ] || return 10
    DOCS_CHANGED="$(printf '%s\n' "$out" | sed -n 's/^CHANGED=//p' | sed '/^$/d')"
    DOCS_DIGESTS="$(printf '%s\n' "$out" | sed -n 's/^DIGEST=//p')"
    state_set generatedDocs "$DOCS_CHANGED" || return 11
    state_set generatedDigests "$DOCS_DIGESTS" || return 11
    if [ -n "$DOCS_CHANGED" ]; then
        info "文档已更新: $(printf '%s' "$DOCS_CHANGED" | tr '\n' ' ')"
    else
        info "文档无需更新"
    fi
    return 0
}

stage_commit() {
    local dirty release_branch p status digest
    local -a generated
    generated=()
    [ "$(git rev-parse HEAD)" = "$(state_read startCommit)" ] ||
        { err "准备版本文件后 HEAD 已变化，先核对提交和已生成文件"; return 11; }
    status="$(git -c core.quotePath=false status --porcelain --untracked-files=all)" || return 11
    dirty="$(filter_status "$status" "$P_IGNORES")" || return 11
    if ! git diff --cached --quiet; then
        err "暂存区已有改动，未提交任何文件"
        return 11
    fi
    if [ -z "$dirty" ]; then
        [ -z "$DOCS_CHANGED" ] || check_generated_docs || return 11
        info "工作区没有待提交变更"
        state_set sourceCommit "$(git rev-parse HEAD)" || return 11
        return 0
    fi

    # Never turn the user's porcelain listing into an add/commit list.
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        if ! printf '%s\n' "${DOCS_CHANGED:-}" | grep -Fqx -- "$p" ||
           [ ! -f "$p" ] || [ -L "$p" ] || ! GIT_LITERAL_PATHSPECS=1 git ls-files --error-unmatch -- "$p" >/dev/null; then
            err "发现非本次生成的改动或未跟踪文件，停止提交"
            return 11
        fi
        generated+=("$p")
    done <<EOF
$(status_paths "$dirty")
EOF
    [ "${#generated[@]}" -gt 0 ] || return 11
    if [ "$P_PR_FLOW" = always ]; then
        release_branch="release/$P_VERSION_BARE"
        if [ "$(current_branch)" = "$release_branch" ]; then
            :
        elif git show-ref --verify --quiet "refs/heads/$release_branch"; then
            [ "$(state_read releaseBranch)" = "$release_branch" ] || { err "同名分支已存在，先核对归属"; return 11; }
            git checkout "$release_branch" || return 11
        else
            git checkout -b "$release_branch" || return 11
        fi
        state_set releaseBranch "$release_branch" || return 11
    fi

    for p in "${generated[@]}"; do
        digest="$(sha256_file "$p")" || return 11
        if [ -z "$digest" ] || ! printf '%s\n' "${DOCS_DIGESTS:-}" | grep -Fqx -- "$digest  $p"; then
            err "生成文档已变更或缺少生成时的摘要，停止提交: $p"
            return 11
        fi
    done
    GIT_LITERAL_PATHSPECS=1 git commit --only -m "release: $P_VERSION — $P_SUMMARY" -- "${generated[@]}" || return 10

    check_generated_docs || return 11
    state_set sourceCommit "$(git rev-parse HEAD)" || return 11
}

check_generated_docs() {
    local p digest
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        digest="$(sha256_file "$p")" || return 11
        printf '%s\n' "$DOCS_DIGESTS" | grep -Fqx -- "$digest  $p" ||
            { err "发版文件与本次生成结果不一致: $p"; return 11; }
    done <<EOF
$DOCS_CHANGED
EOF
    return 0
}

stage_clean() {
    local dirty status
    status="$(git status --porcelain)" || return 11
    dirty="$(filter_status "$status" "$P_IGNORES")" || return 11
    if [ -n "$dirty" ] || ! git diff --quiet || ! git diff --cached --quiet; then
        err "干净闸门失败，以下文件未被 ignore_dirty 覆盖:"
        printf '%s\n' "$dirty" >&2
        return 11
    fi
    check_generated_docs || return 11
    docs_update "$P_VERSION" "$P_VERSION_BARE" "$P_PREV" --check || return 11
    ok "工作区和版本文件已确认"
    return 0
}

stage_pr() {
    [ "$P_PR_FLOW" = always ] || return 0
    check_source || return 11
    local rb head pr_body pr_url number remote
    rb="$(state_read releaseBranch)" || return 11
    head="$(git rev-parse HEAD)" || return 11
    if [ -z "$rb" ]; then
        # Nothing was generated. Never squash local commits already on the target line.
        check_remote_branch "$head" || { err "请先通过 PR 同步本地提交"; return 14; }
        return 0
    fi
    [ "$rb" = "release/$P_VERSION_BARE" ] && [ "$(current_branch)" = "$rb" ] || return 11
    remote="$(git ls-remote origin "refs/heads/$rb")" || return 14
    if [ -z "$remote" ]; then
        git push --no-follow-tags -u origin "refs/heads/$rb:refs/heads/$rb" || return 14
    elif [ "$remote" != "$head"$'\t'"refs/heads/$rb" ]; then
        err "远端发版分支已存在且指向不同提交"; return 14
    fi
    # A timeout after creation must not result in a second PR.
    number="$(gh pr list --repo "$REPO_SLUG" --base "$P_BRANCH" --head "$rb" --state all \
        --json number,headRefOid,isCrossRepository --jq ".[] | select(.isCrossRepository == false and .headRefOid == \"$head\") | .number")" || return 14
    if [ -z "$number" ]; then
        pr_body="$(config_cache_dir)/pr-body.md"
        printf 'Release %s\n\n- commits: %s\n- updater: %s\n' \
            "$P_VERSION" "$P_COMMITS" "$P_FEED_KIND" > "$pr_body" || return 14
        pr_url="$(provider_pr_create "$P_BRANCH" "$rb" "release: $P_VERSION" "$pr_body")" || return 14
        number="${pr_url##*/}"
    fi
    [[ "$number" =~ ^[0-9]+$ ]] || return 14
    state_set pr "$number" || return 11
    info "PR #$number"
}

stage_seed() {
    if [ "$P_FEED_KIND" = "none" ]; then
        info "update_feed=none，跳过上一版产物"
        return 0
    fi
    if ! build_should_run; then
        info "CI 负责构建与更新包，不在本地下载上一版"
        return 0
    fi
    feed_seed_previous "$P_PREV" "${1:-false}" || { err "$FULL_REASON"; return 13; }
    if [ "$FEED_SEED_READY" != "true" ] && [ "$(cfg delta_strategy auto)" = "always" ]; then
        err "delta_strategy=always，但上一版产物不可用: $FULL_REASON"
        return 13
    fi
    return 0
}

stage_build() {
    local inputs
    inputs="$(build_inputs)" && state_set buildInputs "$inputs" || return 11
    if [ "$SKIP_BUILD" = "1" ]; then
        info "--skip-build"
        return 0
    fi
    build_run "$P_BUILD_CMD" "$P_VERSION" "$P_PREV"
}

build_inputs() {
    # Only persist a digest; configured commands may contain sensitive arguments.
    printf '%s\0' "$P_BUILD_CMD" "$(cfg ci_mode local)" "$P_FEED_KIND" "$P_FEED_CMD" \
        "$FEED_ARCHIVE" "$(cfg update_feed_file '')" "$(cfg release_assets '')" "$(cfg delta_strategy auto)" \
        "$(cfg update_previous_dir '')" "$(cfg update_artifact_glob '')" "$(cfg delta_max 2)" |
        python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())'
}

stage_feed() {
    feed_generate "$P_VERSION" "$P_PREV"
}

stage_delta() {
    feed_check_delta "$P_VERSION" || return 13
    local manifest
    manifest="$(asset_manifest)" || return 13
    state_set_json assets "$manifest" || return 11
}

asset_manifest() {
    local paths
    paths="$(feed_collect_assets)" || return 1
    printf '%s\n' "$paths" | python3 -c '
import hashlib, json, sys
from pathlib import Path
assets = {}
for raw in sorted(set(sys.stdin.read().splitlines())):
    if not raw:
        continue
    p = Path(raw)
    if (not p.is_file() or p.is_symlink() or any(x.is_symlink() for x in p.parents)
            or raw.startswith("-") or any(c in raw for c in "\t\r\n#")):
        sys.exit("Invalid release asset: " + raw)
    if p.name in assets:
        sys.exit("Duplicate release asset: " + p.name)
    digest = hashlib.sha256()
    with p.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            digest.update(chunk)
    assets[p.name] = digest.hexdigest()
print(json.dumps([dict(name=n, sha256=h) for n,h in assets.items()], ensure_ascii=False))
'
}

check_assets() {
    local saved actual
    saved="$(state_read assets)" || return 11
    actual="$(asset_manifest)" || return 11
    [ "$saved" = "$actual" ] || { err "发行资产已变更，不能复用此前构建"; return 11; }
}

check_remote_branch() {
    local remote
    remote="$(git ls-remote origin "refs/heads/$P_BRANCH")" || return 14
    [ "$remote" = "$1"$'\t'"refs/heads/$P_BRANCH" ] ||
        { err "远端目标分支与发行提交不一致"; return 14; }
}

check_source() {
    local expected
    expected="$(state_read releaseCommit)" || return 11
    [ -n "$expected" ] || expected="$(state_read sourceCommit)" || return 11
    [ -n "$expected" ] && [ "$(git rev-parse HEAD)" = "$expected" ] ||
        { err "发行提交缺失或已改变，不能沿用本次状态"; return 11; }
}

stage_merge() {
    local pr release_branch source result merged
    check_source && stage_clean || return 11
    pr="$(state_read pr)" || return 11
    source="$(state_read sourceCommit)" || return 11
    if [ -z "$pr" ]; then
        state_set releaseCommit "$source" || return 11
        return 0
    fi
    release_branch="$(state_read releaseBranch)" || return 11
    result="$(gh pr view "$pr" --repo "$REPO_SLUG" --json state,headRefOid,headRefName,baseRefName,isCrossRepository,mergeCommit)" || return 14
    [ "$(json_field "$result" headRefOid)" = "$source" ] &&
        [ "$(json_field "$result" isCrossRepository)" = false ] &&
        [ "$(json_field "$result" headRefName)" = "$release_branch" ] &&
        [ "$(json_field "$result" baseRefName)" = "$P_BRANCH" ] || { err "PR 已偏离发行来源"; return 14; }
    case "$(json_field "$result" state)" in
        OPEN)
            provider_pr_checks "$pr" || return 14
            provider_pr_merge "$pr" "$source" || return 14
            result="$(gh pr view "$pr" --repo "$REPO_SLUG" --json state,mergeCommit)" || return 14 ;;
        MERGED) ;;
        *) err "PR 已关闭或状态未知"; return 14 ;;
    esac
    [ "$(json_field "$result" state)" = MERGED ] || { err "PR 尚未完成合并"; return 14; }
    merged="$(json_field "$(json_field "$result" mergeCommit)" oid)"
    [ -n "$merged" ] && check_remote_branch "$merged" || return 14
    git fetch origin "refs/heads/$P_BRANCH" || return 14
    [ "$(git rev-parse "$merged^{tree}")" = "$(git rev-parse "$source^{tree}")" ] ||
        { err "合并后的源码与构建源码不同，停止打标"; return 14; }
    state_set mergeCandidate "$merged" || return 11
    git checkout "$P_BRANCH" || return 14
    git merge --ff-only "$merged" || return 14
    [ "$(git rev-parse HEAD)" = "$merged" ] || return 14
    state_set releaseCommit "$merged" || return 11
    if [ -n "$release_branch" ] && [ "$(current_branch)" != "$release_branch" ]; then
        info "保留已合并分支 ${release_branch}（不自动删除）"
    fi
    return 0
}

stage_push_branch() {
    local head remote
    check_source || return 11
    [ "$(current_branch)" = "$P_BRANCH" ] || return 11
    if ! git remote get-url origin >/dev/null 2>&1; then
        warn "没有 origin，跳过分支推送"
        return 0
    fi
    head="$(git rev-parse HEAD)" || return 14
    remote="$(git ls-remote origin "refs/heads/$P_BRANCH")" || return 14
    if [ "$remote" = "$head"$'\t'"refs/heads/$P_BRANCH" ]; then
        info "目标分支已同步"
        return 0
    fi
    [ "$P_PR_FLOW" = never ] || { err "PR 流程禁止直接推送目标分支"; return 14; }
    git push --no-follow-tags origin "$head:refs/heads/$P_BRANCH" || return 14
    check_remote_branch "$head"
}

stage_tag() {
    local existing head
    check_source || return 11
    if git rev-parse --verify --quiet "refs/tags/$P_VERSION" >/dev/null 2>&1; then
        existing="$(git rev-parse --verify "refs/tags/$P_VERSION^{commit}")" || return 12
        head="$(git rev-parse HEAD)" || return 12
        if [ -n "$head" ] && [ "$existing" = "$head" ]; then
            info "tag $P_VERSION 已存在且指向 HEAD"
            return 0
        fi
        err "tag $P_VERSION 已存在，指向 ${existing}（HEAD ${head}）"
        return 12
    fi
    [ "$P_TAG_STRATEGY" = local ] || return 0
    git tag -a "$P_VERSION" -m "$P_VERSION — $P_SUMMARY"
}

# Compare the tag object itself, including the annotation. Only an empty,
# successful lookup means absence; an error or a conflicting object stops us.
remote_tag_status() {
    local ref="refs/tags/$1" oid remote
    oid="$(git rev-parse --verify "$ref")" || return 2
    [ -n "$oid" ] || return 2
    remote="$(git ls-remote --refs --tags origin "$ref")" || return 2
    [ -n "$remote" ] || return 1
    [ "$remote" = "$oid"$'\t'"$ref" ] || return 2
}

stage_push_tag() {
    [ "$P_TAG_STRATEGY" = local ] || return 0
    if ! git remote get-url origin >/dev/null 2>&1; then
        warn "没有 origin，跳过 tag 推送"
        return 0
    fi
    check_remote_branch "$(state_read releaseCommit)" || return 14
    if remote_tag_status "$P_VERSION"; then
        info "远端 tag $P_VERSION 与本地一致，跳过"
        return 0
    elif [ "$?" -ne 1 ]; then
        err "远端 tag $P_VERSION 与本地不一致或无法核实，停止推送"
        return 14
    fi
    git push --no-follow-tags origin "refs/tags/$P_VERSION"
}

# Resolve an annotated tag to its commit; absence and lookup failure are distinct.
remote_tag_commit() {
    local ref="refs/tags/$1" lines
    lines="$(git ls-remote origin "$ref" "$ref^{}")" || return 2
    [ -n "$lines" ] || return 1
    printf '%s\n' "$lines" | awk -v ref="$ref" '$2 == ref {tag=$1} $2 == ref "^{}" {peeled=$1}
        END {if (!tag) exit 2; print (peeled ? peeled : tag)}'
}

stage_release() {
    local notes title f paths inventory missing existing=0 target="" actual head
    if [ "$SKIP_RELEASE" = "1" ]; then
        info "--skip-release"
        return 0
    fi
    notes="$(notes_generate "$P_VERSION" "$P_VERSION_BARE" "$P_PREV")" || return 14
    title="$(notes_title "$P_VERSION" "$P_VERSION_BARE")" || return 14
    P_NOTES_FILE="$notes"
    P_RELEASE_TITLE="$title"
    state_set releaseTitle "$title" && state_set notesFile "$notes" || return 11

    if [ "$PROVIDER" = "none" ]; then
        info "provider=none：跳过 Release 创建"
        state_set releaseUrl "" || return 11
        return 0
    fi

    check_source && check_assets || return 11
    head="$(state_read releaseCommit)" || return 11
    [ -n "$head" ] && check_remote_branch "$head" || return 14
    local branch_sha
    branch_sha="$(gh api "repos/$REPO_SLUG/git/ref/heads/$P_BRANCH" --jq '.object.sha')" || return 14
    [ "$branch_sha" = "$head" ] || { err "平台目标分支尚未同步发行提交"; return 14; }
    if actual="$(remote_tag_commit "$P_VERSION")"; then
        [ "$actual" = "$head" ] || { err "远端标签指向其他提交"; return 14; }
        [ "$P_TAG_STRATEGY" = provider ] || remote_tag_status "$P_VERSION" || return 14
    elif [ "$?" = 1 ] && [ "$P_TAG_STRATEGY" = provider ]; then
        target="$head"
    else
        err "不能确认发行标签，停止发布"; return 14
    fi
    inventory='{"assets":[]}'
    if provider_release_exists "$P_VERSION"; then
        existing=1
        info "Release $P_VERSION 已存在"
        inventory="$(provider_release_assets_json "$P_VERSION")" || return 14
        [ -z "$target" ] && [ "$(json_field "$inventory" isDraft)" = false ] &&
            [ "$(json_field "$inventory" tagName)" = "$P_VERSION" ] &&
            [ "$(json_field "$inventory" isPrerelease)" = "$P_PRERELEASE" ] ||
            { err "已有 Release 的标签、草稿或预发行状态不符合计划"; return 14; }
    elif [ "$?" -ne 1 ]; then
        err "无法确认 Release 是否存在，停止发布"
        return 14
    elif ! build_should_run && [ -z "$target" ]; then
        err "标签已同步，尚未看到 CI 的 Release。核实发布任务后再 resume，不抢先创建"
        return 14
    fi

    local -a upload pending
    upload=()
    pending=()
    paths="$(feed_collect_assets)" || return 14
    while IFS= read -r f; do
        [ -n "$f" ] && upload+=("$f")
    done <<EOF
$paths
EOF
    if [ "${#upload[@]}" -gt 0 ]; then
        missing="$(provider_missing_assets "$inventory" "${upload[@]}")" || return 14
        while IFS= read -r f; do
            [ -n "$f" ] && pending+=("$f")
        done <<EOF
$missing
EOF
    fi
    if [ "$existing" = 1 ]; then
        if [ "${#pending[@]}" -gt 0 ]; then
            provider_upload_assets "$P_VERSION" "${pending[@]}" || return 14
        fi
        if [ "$UPDATE" = "1" ]; then
            if provider_notes_match "$P_VERSION" "$title" "$notes"; then
                info "Release 标题与说明已同步"
            elif [ "$?" = 1 ]; then
                gh release edit "$P_VERSION" --repo "$REPO_SLUG" --title "$title" --notes-file "$notes" || return 14
            else
                err "无法核实当前 Release 标题或说明，停止更新"; return 14
            fi
        fi
    elif [ "${#pending[@]}" -gt 0 ]; then
        provider_release_create "$P_VERSION" "$title" "$notes" "$P_PRERELEASE" "$target" "${pending[@]}" || return 14
    else
        provider_release_create "$P_VERSION" "$title" "$notes" "$P_PRERELEASE" "$target" || return 14
    fi

    P_RELEASE_URL="$(provider_release_url "$P_VERSION")"
    state_set releaseUrl "$P_RELEASE_URL" || return 11
    return 0
}

vcheck() {
    local status="$1" name="$2" detail="$3"
    print_check "$status" "$name" "$detail"
    if [ "$status" = "fail" ]; then
        VCHECK_FAIL=$((VCHECK_FAIL + 1))
    elif [ "$status" = "warn" ]; then
        VCHECK_WARN=$((VCHECK_WARN + 1))
    fi
    return 0
}

# Remote evidence is not a comparison with a local build or a signature check.
verify_ci_assets() {
    local result
    result="$(printf '%s' "$1" | python3 -c '
import fnmatch, json, os, re, sys
c = json.loads(os.environ["RS_CONFIG_JSON"])
kind = sys.argv[1]
assets = json.load(sys.stdin)["assets"]
names = {a["name"] for a in assets if (a.get("state") or "").lower() == "uploaded"
         and re.fullmatch("sha256:[0-9a-f]{64}", a.get("digest") or "")}
if not names:
    sys.exit("CI assets are not yet available with SHA-256 digests")
required = c.get("delta_strategy") == "always"
patterns = [p.split("/")[-1] for p in c.get("release_assets", "").split(",") if p]
feed = c.get("update_feed_file") or {"sparkle":"appcast.xml","electron":"latest*.yml"}.get(kind)
if kind != "none":
    if not feed:
        sys.exit("Use update_feed_file to identify the CI feed")
    patterns.append(os.path.basename(feed))
for pattern in patterns:
    if not required and pattern.endswith((".delta", ".blockmap")):
        continue
    if not fnmatch.filter(names, pattern):
        sys.exit("Missing CI asset or SHA-256: " + pattern)
ext = ".blockmap" if kind == "electron" else ".delta"
count = sum(n.endswith(ext) for n in names)
if required and not count:
    sys.exit("Missing required CI delta")
print(count)
' "$FEED_KIND")" || return 1
    vcheck warn "CI" "已检查远端文件与摘要是否存在；未比对本地内容或验证签名"
    DELTA_COUNT="$result"
    if [ "$FEED_KIND" != none ] && [ "$DELTA_COUNT" -gt 0 ]; then
        DELTA_KIND="$FEED_KIND"
        DELTA_READY=true
        FULL_REASON=""
    elif [ "$FEED_KIND" != none ]; then
        FULL_REASON="远端未见有摘要的差分文件"
    fi
}

verify_impl() {
    local tag="$1" tag_commit="" head="" remote_json name expected actual manifest="" local_commit strategy
    VCHECK_FAIL=0
    VCHECK_WARN=0

    strategy="$(cfg tag_strategy local)"
    if [ -f "$STATE_FILE" ] && [ "$(state_read version)" = "$tag" ]; then
        head="$(state_read releaseCommit)" || return 1
        strategy="$(state_read tagStrategy)" || return 1
        strategy="${strategy:-local}"
        if [ -n "$head" ]; then
            manifest="$(state_read assets)" || return 1
        fi
    fi

    local_commit="$(git rev-parse --verify --quiet "refs/tags/$tag^{commit}" || true)"
    if [ "$strategy" = provider ]; then
        tag_commit="$(remote_tag_commit "$tag")" || vcheck fail "tag remote" "远端标签缺失或无法核实"
        if [ -n "$local_commit" ] && [ "$local_commit" != "$tag_commit" ]; then
            vcheck fail "tag local" "同名本地标签指向不同提交"
        fi
    else
        tag_commit="$local_commit"
        [ -n "$tag_commit" ] || vcheck fail "tag local" "$tag 不存在"
        if ! git remote get-url origin >/dev/null 2>&1 && [ "$PROVIDER" = none ]; then
            vcheck warn "tag remote" "没有 origin，跳过远端校验"
        elif remote_tag_status "$tag"; then
            vcheck pass "tag remote" "origin/$tag"
        else
            vcheck fail "tag remote" "远端与本地 tag 不一致或无法核实"
        fi
    fi

    if [ -z "$head" ] && [ "$CMD" = verify ]; then
        vcheck warn "tag target" "没有对应的发行提交记录，未独立核实目标提交"
    elif [ -n "$tag_commit" ] && [ "$tag_commit" = "$head" ]; then
        vcheck pass "tag target" "指向发行提交 ${head:0:8}"
    else
        vcheck fail "tag target" "tag 指向 ${tag_commit:0:8}，预期 ${head:0:8}"
    fi

    if [ "$PROVIDER" = "github" ]; then
        remote_json="$(provider_release_assets_json "$tag")" || { err "无法读取 Release 资产清单"; return 1; }
        if [ "$(json_field "$remote_json" tagName)" = "$tag" ] &&
            [ "$(json_field "$remote_json" isDraft)" = false ] &&
            { [ -z "${P_PRERELEASE:-}" ] || [ "$(json_field "$remote_json" isPrerelease)" = "$P_PRERELEASE" ]; }; then
            vcheck pass "release" "$(provider_release_url "$tag")"
        else
            vcheck fail "release" "标签、草稿或预发行状态不符合计划"
        fi

        [ -n "$manifest" ] || manifest="$(asset_manifest)" || return 1
        local rows
        rows="$(printf '%s' "$remote_json" | python3 -c '
import json, sys
remote = {a["name"]: a.get("digest") for a in json.load(sys.stdin)["assets"] if a.get("state") == "uploaded"}
for a in json.loads(sys.argv[1]):
    print(a["name"], "sha256:" + a["sha256"], remote.get(a["name"]) or "-", sep="\t")
' "$manifest")" || return 1
        while IFS=$'\t' read -r name expected actual; do
            [ -n "$name" ] || continue
            if [ "$expected" = "$actual" ]; then
                vcheck pass "asset:$name" "sha256 一致"
            else
                vcheck fail "asset:$name" "资产缺失、缺少摘要或 sha256 不一致"
            fi
        done <<EOF
$rows
EOF
    fi

    if ! build_should_run; then
        [ "$PROVIDER" = github ] && verify_ci_assets "$remote_json" ||
            vcheck fail "CI" "远端交付证据不足，先核对 CI 再续跑"
    elif [ "$FEED_KIND" != none ]; then
        if [ "$CMD" = verify ] && [ -n "$head" ] && [ "$(git rev-parse HEAD)" != "$head" ]; then
            vcheck warn "feed" "历史版本不使用当前工作区 feed 判定，另核实发行文件"
        elif ! feed_check_delta "$tag"; then
            vcheck fail "feed" "更新清单版本或差分要求不符"
        elif [ "$DELTA_READY" = true ]; then
            vcheck pass "delta" "$DELTA_KIND x$DELTA_COUNT"
        else
            vcheck warn "delta" "${FULL_REASON:-未产出差分}"
        fi
    else
        vcheck warn "feed" "update_feed=none，未校验更新包"
    fi

    if [ "$VCHECK_FAIL" -eq 0 ]; then
        if [ "$VCHECK_WARN" -gt 0 ]; then
            warn "verify 有 $VCHECK_WARN 项警告或未校验，请核对以上范围"
        else
            ok "verify 全部通过"
        fi
        return 0
    fi
    err "verify 有 $VCHECK_FAIL 项失败"
    return 1
}

stage_verify() {
    verify_impl "$P_VERSION" || return 15
    if [ "$UPDATE" = 1 ] && [ "$PROVIDER" = github ]; then
        provider_notes_match "$P_VERSION" "$P_RELEASE_TITLE" "$P_NOTES_FILE" ||
            { err "远端标题或说明与本次更新不符，先核实已有 Release"; return 15; }
    fi
    return 0
}

stage_report() {
    local report final_dirty report_archive status
    status="$(git status --porcelain)" || return 11
    final_dirty="$(filter_status "$status" "$P_IGNORES")" || return 11
    if [ -n "$final_dirty" ] || ! git_dir_clean; then
        err "发布结果已保留，工作区仍有改动，未标记完成："
        printf '%s\n' "$status" >&2
        return 11
    fi
    check_source && [ "$(current_branch)" = "$P_BRANCH" ] || return 11
    if git remote get-url origin >/dev/null 2>&1; then
        check_remote_branch "$(state_read releaseCommit)" || return 11
    fi
    P_RELEASE_URL="$(state_read releaseUrl)" || return 11
    report="${STATE_FILE%.json}-report.json"
    [ ! -L "$report" ] || { err "报告路径为链接，停止"; return 11; }
    if [ -e "$report" ]; then
        report_archive="$(state_archive_file "$report")" || { err "无法归档旧报告: $report"; return 11; }
        info "旧报告已归档（可恢复）: $report_archive"
    fi
    export P_VERSION P_VERSION_BARE P_TARGET P_BRANCH P_PREV P_BUMP
    export P_FEED_KIND DELTA_KIND DELTA_READY FULL_REASON PROVIDER REPO_SLUG
    export P_RELEASE_TITLE P_NOTES_FILE P_RELEASE_URL REPORT_FILE P_TAG_STRATEGY
    export P_README_CONFIG_MODE P_README_MODE P_README_WRITE_POLICY P_README_REVIEW_ON P_README_REVIEW_REQUIRED P_README_CHECK_CMD
    export P_RELEASE_COMMIT
    P_RELEASE_COMMIT="$(state_read releaseCommit)" || return 11
    REPORT_FILE="$report"
    python3 - <<'PY' || return 11
import json, os, datetime
report = {
    "version": os.environ.get("P_VERSION", ""),
    "bareVersion": os.environ.get("P_VERSION_BARE", ""),
    "target": os.environ.get("P_TARGET", ""),
    "branch": os.environ.get("P_BRANCH", ""),
    "releaseCommit": os.environ["P_RELEASE_COMMIT"],
    "tagStrategy": os.environ["P_TAG_STRATEGY"],
    "previousTag": os.environ.get("P_PREV", ""),
    "bump": os.environ.get("P_BUMP", ""),
    "provider": os.environ.get("PROVIDER", ""),
    "repo": os.environ.get("REPO_SLUG", ""),
    "releaseTitle": os.environ.get("P_RELEASE_TITLE", ""),
    "notesFile": os.environ.get("P_NOTES_FILE", ""),
    "releaseUrl": os.environ.get("P_RELEASE_URL", ""),
    "feed": os.environ.get("P_FEED_KIND", "none"),
    "readme": {
        "configuredMode": os.environ.get("P_README_CONFIG_MODE", ""),
        "mode": os.environ.get("P_README_MODE", ""),
        "writePolicy": os.environ.get("P_README_WRITE_POLICY", ""),
        "reviewOn": os.environ.get("P_README_REVIEW_ON", ""),
        "majorReviewRequired": os.environ.get("P_README_REVIEW_REQUIRED", "false") == "true",
        "checkCommand": os.environ.get("P_README_CHECK_CMD", ""),
    },
    "delta": {
        "kind": os.environ.get("DELTA_KIND", "none"),
        "ready": os.environ.get("DELTA_READY", "false") == "true",
        "fullPackageReason": os.environ.get("FULL_REASON", ""),
    },
    "generatedAt": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
}
with open(os.environ["REPORT_FILE"], "x", encoding="utf-8") as fh:
    json.dump(report, fh, ensure_ascii=False, indent=2)
    fh.write("\n")
print(json.dumps(report, ensure_ascii=False, indent=2))
PY

    printf '\n📋 发版报告\n'
    printf '  ✅ 版本:   %s (%s)\n' "$P_VERSION" "$P_PRERELEASE_LABEL"
    printf '  ✅ 目标:   %s (%s)\n' "$P_TARGET" "$P_BRANCH"
    if [ "$PROVIDER" = "github" ]; then
        printf '  ✅ Release: %s\n' "$(provider_release_url "$P_VERSION")"
    else
        printf '  ✅ Tag:     %s（provider=none，无 Release）\n' "$P_VERSION"
    fi
    if [ "$P_FEED_KIND" = "none" ]; then
        printf '  更新包:   未校验（update_feed=none）\n'
    elif [ "$DELTA_READY" = "true" ]; then
        printf '  ✅ 更新包:  差分 %s 个（%s）\n' "$DELTA_COUNT" "$DELTA_KIND"
    else
        printf '  ⚠️  更新包:  %s\n' "${FULL_REASON:-未产出差分}"
    fi
    printf '  README:   %s\n' "$(readme_policy_note)"
    printf '  📄 报告:   %s\n' "$report"
    printf '  ✅ 当前工作区（未忽略项）: 检查通过；ignored 产物、其他工作树与分支同步见收尾清单\n'
    return 0
}

stop_release() {
    trap - EXIT
    state_unlock || die 11 "释放发版锁失败，请人工核实"
    info "$1，停止"
    exit 0
}

run_stage() {
    local name="$1" fn="$2" code="$3" rc status
    if [ "$name" = release ] && [ "$SKIP_RELEASE" = 1 ]; then
        stop_release "--skip-release，尚未执行 Release、验证及报告"
    fi
    status="$(state_stage_status "$name")" || die 11 "无法读取阶段状态: $name"
    case "$status" in
        done)
            if [ "$name" = clean ] && [ "${RESUME:-0}" = 1 ]; then
                "$fn" || die 11 "续跑前工作区复核失败"
            elif [ "$name" = seed ] && [ "${RESUME:-0}" = 1 ]; then
                "$fn" true || die 13 "续跑前上一版产物复核失败，已保留原件"
            elif [ "$name" = feed ] && [ "$RESUME" = 1 ]; then
                FEED_FILE="$(feed_locate_file)" || die 13 "无法定位已生成的 feed"
            elif [ "$name" = delta ] && [ "$RESUME" = 1 ]; then
                check_assets || die 11 "续跑前产物复核失败"
                feed_check_delta "$P_VERSION" || die 13 "差分复核失败"
            elif [ "$name" = release ] && [ "$RESUME" = 1 ]; then
                P_RELEASE_TITLE="$(state_read releaseTitle)" || die 11 "无法恢复发布标题"
                P_NOTES_FILE="$(state_read notesFile)" || die 11 "无法恢复说明路径"
            elif [ "$name" = verify ] && [ "$RESUME" = 1 ]; then
                "$fn" || die 15 "收尾前复核远端交付失败"
            else
                info "跳过 ${name}（已完成）"
            fi
            if [ "$THROUGH" = "$name" ]; then stop_release "已到 --through ${name}"; fi
            return 0 ;;
        pending|failed|in_progress) ;;
        *) die 11 "未知的阶段状态: $name" ;;
    esac
    print_banner "$name"
    state_stage "$name" "in_progress" || die 11 "无法登记阶段，未执行: $name"
    if "$fn"; then
        rc=0
    else
        rc=$?
    fi
    if [ "$rc" -ne 0 ]; then
        state_fail "$name" "$rc" || die 11 "阶段 $name 失败且记录失败，续跑前须人工核实"
        err "阶段 $name 失败（exit ${rc}）"
        printf '先核对已执行动作与失败原因，再预览: bash %q resume --dry-run\n' "$RS_ROOT/scripts/release.sh" >&2
        exit "$code"
    fi
    if [ "$name" = report ]; then
        state_complete || die 11 "无法记录完成状态"
    else
        state_stage "$name" "done" || die 11 "阶段 $name 已执行但记录失败，续跑前须人工核实"
    fi
    if [ -n "$THROUGH" ] && [ "$THROUGH" = "$name" ]; then
        stop_release "已到 --through ${name}"
    fi
    return 0
}

cmd_run() {
    local RS_RUN_CACHE=""
    case "$THROUGH" in
        ""|docs|commit|clean|pr|seed|build|feed|delta|merge|push|tag|push_tag|release|verify|report) ;;
        *) die 10 "未知 --through 阶段: $THROUGH" ;;
    esac
    if [ "$RESUME" = 1 ] && [ "$RESTART" = 1 ]; then die 10 "续跑与重启不能同时使用"; fi
    if [ "$DRY_RUN" = "1" ]; then
        cmd_plan
        return 0
    fi
    compute_plan
    validate_plan_version
    if [ "$P_HAS_CONTENT" != "true" ] && [ "$RESUME" != "1" ]; then
        die 12 "没有变更可发版"
    fi

    provider_resolve
    provider_check || exit 11
    check_branch
    resolve_pr_flow
    if [ "$RESUME" != 1 ] && [ "$P_PR_FLOW" = always ]; then
        check_remote_branch "$(git rev-parse HEAD)" ||
            die 11 "目标分支尚未同步，请先按项目 PR 流程同步本地提交，再准备版本文件"
    fi
    print_plan_human

    if [ "$YES" != "1" ]; then
        if ! host_confirm "确认以上计划及所列范围内的文档、提交、构建、取件、推送、PR 创建与合并、标签、Release 和资产上传？"; then
            die 20 "未确认计划与执行范围"
        fi
    fi

    trap 'state_unlock' EXIT
    state_lock || die 11 "未取得发版锁"

    if [ "$RESUME" = "1" ]; then
        [ -f "$STATE_FILE" ] || die 11 "没有可续跑的状态文件"
        verify_locked_resume_plan
        [ "$(state_read version)" = "$P_VERSION" ] && [ "$(state_read repoDir)" = "$(pwd -P)" ] &&
            [ "$(state_read branch)" = "$P_BRANCH" ] && [ "$(state_read target)" = "$P_TARGET" ] ||
            die 11 "续跑状态与已核对的目标不一致"
        [ "$(state_read tagStrategy)" = "$P_TAG_STRATEGY" ] &&
            [ "$(state_read prFlow)" = "$P_PR_FLOW" ] && [ "$(state_read provider)" = "$PROVIDER" ] ||
            die 11 "发布策略变更或旧状态缺少记录，请核对已执行动作"
        if [ "$(state_stage_status commit)" = done ]; then
            # The PR was verified and fast-forwarded, but recording the final
            # commit may have been interrupted. Never merge again to recover.
            local candidate
            candidate="$(state_read mergeCandidate)" || die 11 "无法核实合并记录"
            if [ -n "$candidate" ] && [ -z "$(state_read releaseCommit)" ] &&
                [ "$(current_branch)" = "$P_BRANCH" ] && [ "$(git rev-parse HEAD)" = "$candidate" ]; then
                check_remote_branch "$candidate" && state_set releaseCommit "$candidate" ||
                    die 11 "无法确认已合并提交"
            fi
            check_source || die 11 "续跑来源不一致"
        elif [ "$(state_read startCommit)" != "$(git rev-parse HEAD)" ]; then
            die 11 "发版起点已改变，先核对提交是否已执行，不重复提交"
        fi
        if [ "$(state_stage_status build)" = done ]; then
            [ "$(state_read buildInputs)" = "$(build_inputs)" ] || die 11 "已完成构建的输入已变化"
        fi
        info "续跑: $P_VERSION"
    else
        check_plan_stability
        if [ "$RESTART" = "1" ]; then
            state_clear || die 11 "无法归档旧状态，未执行 --restart"
        fi
        if [ -f "$STATE_FILE" ]; then
            local previous_status
            previous_status="$(state_read status)" || die 11 "无法读取旧发版状态"
            case "$previous_status" in
                running|failed)
                    die 11 "存在未完成的发版（$(state_read version)）。用 release.sh resume 续跑，或 --restart"
                    ;;
                done) ;;
                *) die 11 "旧发版状态未知，先核实原件" ;;
            esac
        fi
        P_PLAN_SNAPSHOT="$(plan_snapshot_json)" || die 11 "无法生成计划快照"
        state_init "$P_VERSION" "$P_VERSION_BARE" "$P_TARGET" "$P_BRANCH" "$P_PRERELEASE" \
            "$P_ANALYZED_HEAD" "$P_PREV" "$P_TAG_STRATEGY" "$P_PR_FLOW" "$PROVIDER" "$P_PLAN_SNAPSHOT" ||
            die 11 "无法初始化发版状态或保存计划快照"
    fi

    RS_RUN_CACHE="$(config_new_run_cache)" || die 11 "无法创建本次发版的独占缓存目录"
    [ -n "$RS_RUN_CACHE" ] && [ -d "$RS_RUN_CACHE" ] && [ ! -L "$RS_RUN_CACHE" ] ||
        die 11 "本次发版的缓存目录不可用"

    DOCS_CHANGED=""
    DOCS_DIGESTS=""
    if [ "$RESUME" = "1" ]; then
        DOCS_CHANGED="$(state_read generatedDocs)" || die 11 "无法核实本次生成的文档"
        DOCS_DIGESTS="$(state_read generatedDigests)" || die 11 "无法核实生成文档摘要"
    fi
    run_stage docs      stage_docs      10
    run_stage commit    stage_commit    10
    run_stage clean     stage_clean     11
    run_stage pr        stage_pr        14
    run_stage seed      stage_seed      13
    run_stage build     stage_build     13
    run_stage feed      stage_feed      13
    run_stage delta     stage_delta     13
    run_stage merge     stage_merge     14
    run_stage push      stage_push_branch 14
    run_stage tag       stage_tag       12
    run_stage push_tag  stage_push_tag  14
    run_stage release   stage_release   14
    run_stage verify    stage_verify    15
    run_stage report    stage_report    11

    state_unlock || die 11 "释放发版锁失败，请人工核实"
    trap - EXIT
}

cmd_resume() {
    state_paths
    [ -f "$STATE_FILE" ] || die 11 "没有可续跑的状态文件"
    RESUME=1
    local version target
    version="$(state_read version)" || die 11 "无法读取续跑版本"
    target="$(state_read target)" || die 11 "无法读取续跑目标"
    [ -n "$version" ] && [ -n "$target" ] || die 11 "续跑状态缺少目标或版本"
    if [ -n "$VERSION_ARG" ] && [ "$(normalize_tag "$VERSION_ARG")" != "$version" ]; then
        die 11 "指定版本与续跑状态不一致"
    fi
    if [ "$TARGET_ARG" != auto ] && [ "$(resolve_target "$TARGET_ARG")" != "$target" ]; then
        die 11 "指定目标与续跑状态不一致"
    fi
    VERSION_ARG="$version"
    TARGET_ARG="$target"
    cmd_run
}

# ---------------------------------------------------------------------------
# verify / rollback / version
# ---------------------------------------------------------------------------

cmd_verify() {
    local tag
    if [ -n "$VERSION_ARG" ]; then
        tag="$(normalize_tag "$VERSION_ARG")"
    elif [ -f "$STATE_FILE" ] && [ -n "$(state_read version)" ]; then
        tag="$(state_read version)"
    else
        tag="$(git describe --tags --abbrev=0 2>/dev/null || true)"
    fi
    [ -n "$tag" ] || die 12 "无法确定要验证的版本"

    build_detect
    feed_resolve
    P_VERSION="$tag"
    P_VERSION_BARE="$(printf '%s' "$tag" | sed -E 's/^[^0-9]*//')"
    FEED_FILE="$(feed_locate_file)"
    provider_resolve
    provider_check || exit 11

    verify_impl "$tag" || exit 15
}

cmd_rollback() {
    local tag
    state_paths
    if [ -n "$VERSION_ARG" ]; then
        tag="$(normalize_tag "$VERSION_ARG")"
    elif [ -f "$STATE_FILE" ] && [ -n "$(state_read version)" ]; then
        tag="$(state_read version)"
    else
        die 12 "请指定 --version"
    fi

    info "保留 $tag 的 Release、资产和标签。请核对影响，另行审批修正版或恢复旧 feed 的方案。"
    [ "$DRY_RUN" = 1 ] && return 0
    die 20 "已停用破坏性回滚；--yes 和 --force 不会删除版本"
}

cmd_version() {
    if [ "$JSON" = "1" ]; then
        printf '{"name":"release-skill","version":"%s"}\n' "$RS_VERSION"
    else
        printf '%s\n' "$RS_VERSION"
    fi
}

case "$CMD" in
    doctor)   cmd_doctor ;;
    plan)     if [ "$RESUME" = 1 ]; then DRY_RUN=1; cmd_resume; else cmd_plan; fi ;;
    run)      if [ "$RESUME" = 1 ]; then cmd_resume; else cmd_run; fi ;;
    resume)   cmd_resume ;;
    verify)   cmd_verify ;;
    rollback) cmd_rollback ;;
    version)  cmd_version ;;
esac
