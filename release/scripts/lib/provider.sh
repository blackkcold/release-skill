#!/usr/bin/env bash
# provider.sh - release provider adapter (github / none).
#
# Implements github and none. gitlab is a declared but unimplemented
# contract: it fails loudly instead of silently doing the wrong thing.

provider_resolve() {
    PROVIDER="$(config_provider)"
    REPO_SLUG="$(config_repo_slug)"
    case "$PROVIDER" in
        github)
            [ -n "$REPO_SLUG" ] || die 10 "provider=github，但无法从 remote 解析 owner/repo"
            ;;
        gitlab)
            die 10 "provider=gitlab 尚未实现（仅支持 github / none）"
            ;;
        none)
            : ;;
        *)
            die 10 "未知 provider: $PROVIDER"
            ;;
    esac
}

provider_check() {
    case "$PROVIDER" in
        github)
            have gh || { err "缺少 gh CLI"; return 1; }
            gh auth status >/dev/null 2>&1 || { err "gh 未登录（gh auth login）"; return 1; }
            ;;
    esac
    return 0
}

provider_release_exists() {
    local tag="$1" tags
    [ "$PROVIDER" = "github" ] || return 1
    gh release view "$tag" --repo "$REPO_SLUG" --json tagName >/dev/null 2>&1 && return 0
    # A failed view may mean a missing release, a network failure or missing access.
    # Only a successful, complete listing can establish absence.
    tags="$(gh api --paginate "repos/$REPO_SLUG/releases?per_page=100" --jq '.[].tag_name')" || return 2
    if printf '%s\n' "$tags" | grep -Fxq -- "$tag"; then return 2; fi
    return 1
}

provider_release_url() {
    local tag="$1"
    [ "$PROVIDER" = "github" ] || { printf ''; return 0; }
    printf 'https://github.com/%s/releases/tag/%s' "$REPO_SLUG" "$tag"
}

provider_notes_match() { # 0 identical, 1 different, 2 unknown (never edit)
    local current
    current="$(gh release view "$1" --repo "$REPO_SLUG" --json name,body)" || return 2
    printf '%s' "$current" | python3 -c '
import json, sys
from pathlib import Path
try:
    remote = json.load(sys.stdin)
    title, body = remote["name"], remote["body"]
    expected = Path(sys.argv[2]).read_text(encoding="utf-8")
    match = title == sys.argv[1] and body.replace("\r\n", "\n").rstrip("\n") == expected.rstrip("\n")
except (KeyError, TypeError, AttributeError, ValueError, OSError):
    sys.exit(2)
sys.exit(0 if match else 1)
' "$2" "$3"
}

provider_release_create() { # <tag> <title> <notes-file> <prerelease> <target-sha-or-empty> [assets...]
    local tag="$1" title="$2" notes="$3" prerelease="$4" target="$5"
    shift 5
    if [ "$PROVIDER" = "none" ]; then
        info "provider=none：跳过 Release 创建（tag 已创建）"
        return 0
    fi
    local -a args
    args=(release create "$tag" --repo "$REPO_SLUG" --title "$title" --notes-file "$notes")
    if [ -n "$target" ]; then
        args+=(--target "$target")
    else
        args+=(--verify-tag)
    fi
    [ "$prerelease" = "true" ] && args+=(--prerelease)
    if [ "$#" -gt 0 ]; then
        gh "${args[@]}" "$@"
    else
        gh "${args[@]}"
    fi
}

# Check the entire batch before the first mutation. An unavailable digest is
# not permission to replace an existing asset.
provider_missing_assets() { # provider_missing_assets <assets-json> [local files...]
    local inventory="$1"
    shift
    printf '%s' "$inventory" | python3 -B -c '
import hashlib, json, sys
from pathlib import Path

data = json.load(sys.stdin)
if not isinstance(data, dict) or not isinstance(data.get("assets"), list):
    sys.exit("无法核实远端资产清单")
remote = {}
for item in data["assets"]:
    name = item.get("name") if isinstance(item, dict) else None
    if not isinstance(name, str) or not name or name in remote:
        sys.exit("远端资产名称异常或重复")
    remote[name] = item.get("digest") if item.get("state") == "uploaded" else None
local = {}
missing = []
for raw in sys.argv[1:]:
    path = Path(raw)
    name = path.name
    if (not path.is_file() or path.is_symlink() or raw.startswith("-")
            or any(c in raw for c in "\t\r\n#") or any(p.is_symlink() for p in path.parents)):
        sys.exit("拒绝不安全的本地发布路径")
    if name in local:
        if local[name] != path:
            sys.exit("本地资产重名: " + name)
        continue
    local[name] = path
    if name not in remote:
        missing.append(raw)
        continue
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(chunk)
    if remote[name] != "sha256:" + digest.hexdigest():
        sys.exit("同名资产摘要不同或无法核实，保留原件: " + name)
for raw in missing:
    print(raw)
' "$@"
}

provider_upload_assets() { # provider_upload_assets <tag> [assets...]
    local tag="$1"
    shift
    [ "$PROVIDER" = "github" ] || return 0
    [ "$#" -gt 0 ] || return 0
    gh release upload "$tag" --repo "$REPO_SLUG" "$@"
}

provider_release_assets_json() {
    local tag="$1" encoded
    [ "$PROVIDER" = "github" ] || { printf '[]'; return 0; }
    # Older gh release view drops asset.digest even when GitHub provides it.
    encoded="$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$tag")" || return 1
    gh api "repos/$REPO_SLUG/releases/tags/$encoded" | python3 -c '
import json, sys
data = json.load(sys.stdin)
assets = data["assets"]
if not isinstance(assets, list) or len({a["name"] for a in assets}) != len(assets):
    sys.exit("Unexpected release asset inventory")
print(json.dumps(dict(tagName=data["tag_name"], isDraft=data["draft"],
                      isPrerelease=data["prerelease"], assets=[
    {k: a.get(k) for k in ("name", "digest", "state", "size")} for a in assets
]), ensure_ascii=False))
'
}

provider_release_downloads() {
    local tag="$1"
    [ "$PROVIDER" = "github" ] || { printf '0'; return 0; }
    gh release view "$tag" --repo "$REPO_SLUG" --json assets \
        --jq '[.assets[].downloadCount] | add // 0' 2>/dev/null || printf '0'
}

provider_release_created_at() {
    local tag="$1"
    [ "$PROVIDER" = "github" ] || { printf ''; return 0; }
    gh release view "$tag" --repo "$REPO_SLUG" --json createdAt \
        --jq '.createdAt' 2>/dev/null || printf ''
}

provider_release_delete() {
    err "已停用删除 Release 的入口；保留原版本，另行审查修正版方案"
    return 20
}

provider_pr_create() { # provider_pr_create <base> <head> <title> <body-file>
    local base="$1" head="$2" title="$3" body="$4"
    [ "$PROVIDER" = "github" ] || return 0
    gh pr create --repo "$REPO_SLUG" --base "$base" --head "$head" --title "$title" --body-file "$body"
}

provider_pr_merge() { # provider_pr_merge <number> <expected-head>
    local number="$1" head="$2"
    [ "$PROVIDER" = "github" ] || return 0
    gh pr merge "$number" --repo "$REPO_SLUG" --squash --match-head-commit "$head"
}

provider_pr_checks() {
    local number="$1" count
    [ "$PROVIDER" = "github" ] || return 0
    count="$(gh pr view "$number" --repo "$REPO_SLUG" --json statusCheckRollup --jq \
        'if (.statusCheckRollup | type) == "array" then .statusCheckRollup | length else null end')" || return 1
    [[ "$count" =~ ^[0-9]+$ ]] || return 1
    if [ "$count" = 0 ]; then
        [ "$(gh pr view "$number" --repo "$REPO_SLUG" --json mergeStateStatus,isDraft \
            --jq 'select(.isDraft == false) | .mergeStateStatus')" = CLEAN ] ||
            { err "尚无检查记录且未获平台可合并结论，等待检查就绪"; return 1; }
        info "PR 未报告检查，平台判定可合并；不记为 CI 通过"
        return 0
    fi
    gh pr checks "$number" --repo "$REPO_SLUG" --watch
}
