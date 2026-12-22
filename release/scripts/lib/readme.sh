#!/usr/bin/env bash
# readme.sh - product-only README policy, major-release review gate and check hook.
# Bash 3.2 compatible.

readme_config_value() { # readme_config_value <field> [default]
    python3 - "$1" "${2:-}" <<'PY'
import json, os, sys

try:
    data = json.loads(os.environ.get("RS_CONFIG_JSON") or "{}")
except Exception:
    data = {}
readme = data.get("readme")
if not isinstance(readme, dict):
    readme = {}
value = readme.get(sys.argv[1], sys.argv[2])
if value is None:
    print(sys.argv[2])
elif isinstance(value, bool):
    print("true" if value else "false")
else:
    print(value)
PY
}

readme_mode_configured() { readme_config_value mode auto; }
readme_review_on() { readme_config_value review_on major; }
readme_check_command() { readme_config_value check_command ""; }

readme_version_file() {
    python3 - <<'PY'
import json, os

try:
    data = json.loads(os.environ.get("RS_CONFIG_JSON") or "{}")
except Exception:
    data = {}
for entry in data.get("version_files") or []:
    name = entry.get("path") if isinstance(entry, dict) else entry
    if isinstance(name, str):
        base, sep, kind = name.rpartition(":")
        if sep and kind in ("version", "json", "frontmatter", "text"):
            name = base
    if isinstance(name, str) and os.path.basename(name.rstrip("/")).lower() == "readme.md":
        print(name)
        break
PY
}

readme_mode_resolved() {
    python3 - <<'PY'
import json, os, re, sys
from pathlib import Path

try:
    data = json.loads(os.environ.get("RS_CONFIG_JSON") or "{}")
except Exception:
    data = {}
readme = data.get("readme") if isinstance(data.get("readme"), dict) else {}
mode = readme.get("mode") or "auto"
if mode in ("product-only", "legacy"):
    print(mode)
    sys.exit(0)
for entry in data.get("version_files") or []:
    name = entry.get("path") if isinstance(entry, dict) else entry
    if isinstance(name, str):
        base, sep, kind = name.rpartition(":")
        if sep and kind in ("version", "json", "frontmatter", "text"):
            name = base
    if isinstance(name, str) and os.path.basename(name.rstrip("/")).lower() == "readme.md":
        print("legacy")
        sys.exit(0)
path = Path("README.md")
if not path.is_file():
    print("product-only")
    sys.exit(0)
text = path.read_text(encoding="utf-8", errors="ignore")
legacy_pattern = r"(?i)\bv\d+\.\d+\.\d+(?:-[0-9a-z.-]+)?\b|releases/tag/v\d|\bcode\s+\d+\b|SHA-256|更新日志"
print("legacy" if re.search(legacy_pattern, text) else "product-only")
PY
}

readme_major_review_required() {
    [ "$(readme_review_on)" = "major" ] || return 1
    [ "${P_BUMP:-}" = "major" ] && return 0
    local cur="${P_VERSION_BARE:-}" prev="${P_PREV:-}" cur_major prev_bare prev_major
    [ -n "$cur" ] && [ -n "$prev" ] || return 1
    cur_major="${cur%%.*}"
    prev_bare="${prev#v}"
    prev_bare="${prev_bare#V}"
    prev_major="${prev_bare%%.*}"
    case "$cur_major" in ''|*[!0-9]*) return 1 ;; esac
    case "$prev_major" in ''|*[!0-9]*) return 1 ;; esac
    [ "$cur_major" -gt "$prev_major" ] 2>/dev/null
}

readme_plan_fields() {
    P_README_CONFIG_MODE="$(readme_mode_configured)"
    P_README_MODE="$(readme_mode_resolved)"
    P_README_REVIEW_ON="$(readme_review_on)"
    P_README_CHECK_CMD="$(readme_check_command)"
    if readme_major_review_required; then
        P_README_REVIEW_REQUIRED="true"
    else
        P_README_REVIEW_REQUIRED="false"
    fi
    if [ "$P_README_MODE" = "product-only" ]; then
        P_README_WRITE_POLICY="skip"
    else
        P_README_WRITE_POLICY="legacy"
    fi
}

readme_builtin_check() {
    local mode
    mode="$(readme_mode_resolved)"
    [ "$mode" = "product-only" ] || return 0
    python3 - <<'PY'
import re, sys
from pathlib import Path

path = Path("README.md")
if not path.is_file():
    sys.exit(0)
text = path.read_text(encoding="utf-8", errors="ignore")
checks = (
    ("version string", r"(?i)\bv\d+\.\d+\.\d+(?:-[0-9a-z.-]+)?\b",
     "README 含版本号；把版本/发版说明移到 docs/releases 或 Release，改用动态徽章/通用 Releases 链接"),
    ("tag-pinned release link", r"releases/tag/v\d",
     "README 含静态 tag 链接；改用通用 /releases 链接或动态 shields 徽章"),
    ("build code", r"(?i)\bcode\s+\d+\b",
     "README 含构建号更新说明；移除或移到发布记录"),
    ("checksum", r"SHA-256",
     "README 含哈希更新说明；移到发布记录/验收证据"),
    ("changelog heading", r"(?im)^#{1,6}\s*(?:更新日志|changelog|release notes|版本历史)\s*$",
     "README 不应包含更新日志；版本化记录放到 docs/releases/ 或 Release 说明"),
)
errors = []
for label, pattern, fix in checks:
    if re.search(pattern, text):
        errors.append("README %s: %s" % (label, fix))
if errors:
    for line in errors:
        print(line, file=sys.stderr)
    sys.exit(1)
PY
}

readme_run_checks() {
    local mode configured version_file check_cmd rc out
    configured="$(readme_mode_configured)"
    mode="$(readme_mode_resolved)"
    if [ "$mode" = "product-only" ]; then
        version_file="$(readme_version_file)"
        if [ -n "$version_file" ]; then
            err "readme.mode=${configured} 解析为 product-only，但 README 出现在 version_files: $version_file"
            return 10
        fi
        if ! readme_builtin_check; then
            err "README product-only 规则检查失败"
            return 10
        fi
    fi
    check_cmd="$(readme_check_command)"
    if [ -n "$check_cmd" ]; then
        if out="$(bash -c "$check_cmd" 2>&1)"; then
            info "README check_command 通过"
        else
            rc=$?
            err "README check_command 失败（exit ${rc}）: ${check_cmd}"
            printf '%s\n' "$out" | tail -40 >&2
            return 10
        fi
    fi
    return 0
}

readme_policy_note() {
    local mode configured review required
    mode="$(readme_mode_resolved)"
    configured="$(readme_mode_configured)"
    review="$(readme_review_on)"
    if readme_major_review_required; then
        required="true"
    else
        required="false"
    fi
    if [ "$mode" = "product-only" ]; then
        if [ "$required" = "true" ]; then
            printf 'product-only (%s)；major 升级：先独立判断 README 是否需要更新（review_on=%s）' "$configured" "$review"
        else
            printf 'product-only (%s)；发版跳过 README 修改（review_on=%s）' "$configured" "$review"
        fi
    else
        if [ "$required" = "true" ]; then
            printf 'legacy (%s)；建议迁移到 product-only 与动态徽章；major 审查仍需要（review_on=%s）' "$configured" "$review"
        else
            printf 'legacy (%s)；建议迁移到 product-only 与动态徽章（review_on=%s）' "$configured" "$review"
        fi
    fi
}
