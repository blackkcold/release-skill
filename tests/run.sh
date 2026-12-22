#!/usr/bin/env bash
# tests/run.sh - integration tests for release-skill.
set -uo pipefail

. "$(dirname "$0")/lib.sh"

test_shell_syntax() {
    local f rc=0
    while IFS= read -r f; do
        if ! bash -n "$f" >/dev/null 2>&1; then
            fail "bash -n $f"
            rc=1
        fi
    done < <(find "$ROOT/release/scripts" "$ROOT/tests" "$ROOT/scripts" -type f -name '*.sh' 2>/dev/null)
    [ "$rc" -eq 0 ] && pass "bash -n all shell files"
}

test_help() {
    local script
    for script in analyze-changes validate-version detect-project generate-notes seed-update-artifacts check-update-delta; do
        if bash "$SKILL/scripts/$script.sh" --help >/dev/null 2>&1; then
            pass "$script.sh --help"
        else
            fail "$script.sh --help"
        fi
    done
    if bash "$RELEASE" --help >/dev/null 2>&1; then
        pass "release.sh --help"
    else
        fail "release.sh --help"
    fi
}

test_version_sync() {
    if [ ! -f "$ROOT/scripts/check-version-sync.sh" ]; then
        fail "scripts/check-version-sync.sh is missing"
        return
    fi
    if bash "$ROOT/scripts/check-version-sync.sh" >/dev/null 2>&1; then
        pass "version sync"
    else
        fail "version sync"
    fi
}

test_validate_version() {
    local script="$SKILL/scripts/validate-version.sh"
    if bash "$script" v1.2.3 v1.2.2 >/dev/null 2>&1; then pass "patch increases"; else fail "patch increases"; fi
    if bash "$script" v1.2.2 v1.2.2 >/dev/null 2>&1; then fail "equal version rejected"; else pass "equal version rejected"; fi
    if bash "$script" v1.3.0-dev.2 v1.3.0-dev.1 --target develop >/dev/null 2>&1; then pass "dev N increases"; else fail "dev N increases"; fi
    if bash "$script" v1.3.0-dev.1 v1.3.0-dev.1 --target develop >/dev/null 2>&1; then fail "dev duplicate rejected"; else pass "dev duplicate rejected"; fi
}

test_detect_project() {
    local dir out
    dir="$(mktemp -d "${TMPDIR:-/tmp}/rs-detect.XXXXXX")"
    cp -R "$FIXTURES/swift/." "$dir/"
    out="$(bash "$SKILL/scripts/detect-project.sh" "$dir")"
    assert_contains "$out" "PROJECT_TYPE=swift" "detect swift"
    assert_contains "$out" "BUILD_COMMAND=swift build -c release" "swift build command"

    dir="$(mktemp -d "${TMPDIR:-/tmp}/rs-detect.XXXXXX")"
    cp -R "$FIXTURES/node/." "$dir/"
    out="$(bash "$SKILL/scripts/detect-project.sh" "$dir")"
    assert_contains "$out" "PROJECT_TYPE=node" "detect node"
    assert_contains "$out" "BUILD_COMMAND=npm run build" "node build command"

    dir="$(mktemp -d "${TMPDIR:-/tmp}/rs-detect.XXXXXX")"
    cp -R "$FIXTURES/plain/." "$dir/"
    out="$(bash "$SKILL/scripts/detect-project.sh" "$dir")"
    assert_contains "$out" "PROJECT_TYPE=unknown" "detect plain"

    touch "$dir/pubspec.yaml"
    out="$(bash "$SKILL/scripts/detect-project.sh" "$dir")"
    assert_contains "$out" "PROJECT_TYPE=flutter" "detect flutter"

    dir="$(mktemp -d "${TMPDIR:-/tmp}/rs-detect.XXXXXX")"
    touch "$dir/mix.exs"
    out="$(bash "$SKILL/scripts/detect-project.sh" "$dir")"
    assert_contains "$out" "PROJECT_TYPE=elixir" "detect elixir"
}

test_plan_single() {
    local dir out rc dirty
    dir="$(new_repo)"
    seed_fixture "$dir" plain
    commit_all "$dir" "feat: initial"
    git -C "$dir" tag -a v1.0.0 -m v1.0.0
    printf 'more\n' >> "$dir/README.md"
    commit_all "$dir" "fix: correct readme"
    write_config "$dir" '{"schemaVersion":1,"provider":"none","branch_model":"single","build_command":"true","pr_flow":"never","release_branch":false,"update_feed":"none","docs":["CHANGELOG.md"],"ignore_dirty":[".release.json"]}'

    out="$(release "$dir" plan --json 2>/dev/null)"
    rc=$?
    assert_eq "$rc" "0" "plan exits 0"
    assert_contains "$out" '"tag": "v1.0.1"' "plan patch tag"
    assert_contains "$out" '"target": "stable"' "plan single target"
    assert_contains "$out" '"provider": "none"' "plan provider none"

    dirty="$(git -C "$dir" status --porcelain | grep -v '.release.json' || true)"
    assert_eq "$dirty" "" "plan does not write"
}

test_plan_dual() {
    local dir out rc
    dir="$(new_repo)"
    seed_fixture "$dir" plain
    commit_all "$dir" "feat: initial"
    git -C "$dir" tag -a v1.0.0 -m v1.0.0
    git -C "$dir" checkout -q -b develop
    printf 'dev\n' >> "$dir/README.md"
    commit_all "$dir" "feat: dev feature"
    git -C "$dir" tag -a v1.1.0-dev.1 -m v1.1.0-dev.1
    printf 'fix\n' >> "$dir/README.md"
    commit_all "$dir" "fix: dev fix"
    write_config "$dir" '{"schemaVersion":1,"provider":"none","branch_model":"dual","build_command":"true","pr_flow":"never","release_branch":false,"update_feed":"none","docs":["CHANGELOG.md"],"ignore_dirty":[".release.json"]}'

    out="$(release "$dir" plan --json --target develop 2>/dev/null)"
    rc=$?
    assert_eq "$rc" "0" "dual plan exits 0"
    assert_contains "$out" '"target": "develop"' "dual target"
    assert_contains "$out" '"tag": "v1.1.0-dev.2"' "dual dev N"
    assert_contains "$out" '"prerelease": true' "dual prerelease"
}

test_config_priority() {
    local dir out
    dir="$(new_repo)"
    seed_fixture "$dir" plain
    commit_all "$dir" "feat: initial"
    git -C "$dir" tag -a v1.0.0 -m v1.0.0
    printf 'more\n' >> "$dir/README.md"
    commit_all "$dir" "fix: change"
    mkdir -p "$dir.config/release-skill"
    printf '%s\n' '{"build_command":"echo global"}' > "$dir.config/release-skill/config.json"
    write_config "$dir" '{"provider":"none","branch_model":"single","build_command":"echo project","pr_flow":"never","release_branch":false,"update_feed":"none","ignore_dirty":[".release.json"]}'

    out="$(release "$dir" plan --json 2>/dev/null)"
    assert_contains "$out" '"command": "echo project"' "project config wins"
    assert_contains "$out" '.release.json' "config source listed"

    mv "$dir/.release.json" "$dir.config/project.json"
    out="$(release "$dir" plan --json 2>/dev/null)"
    assert_contains "$out" '"command": "echo global"' "global config fallback"
}

test_run_none() {
    local dir rc log report
    dir="$(new_repo)"
    seed_fixture "$dir" plain
    commit_all "$dir" "feat: initial"
    git -C "$dir" tag -a v1.0.0 -m v1.0.0
    printf 'more\n' >> "$dir/README.md"
    commit_all "$dir" "fix: change"
    write_config "$dir" '{"schemaVersion":1,"provider":"none","branch_model":"single","build_command":"true","pr_flow":"never","release_branch":false,"update_feed":"none","docs":["CHANGELOG.md"],"ignore_dirty":[".release.json"]}'
    log="$dir.log"

    release "$dir" run --yes > "$log" 2>&1
    rc=$?
    if [ "$rc" -ne 0 ]; then
        tail -20 "$log"
    fi
    assert_eq "$rc" "0" "run provider=none"
    assert_eq "$(git -C "$dir" tag --list v1.0.1)" "v1.0.1" "run creates tag"
    if grep -q '^## \[v1.0.1\]' "$dir/CHANGELOG.md"; then pass "changelog updated"; else fail "changelog updated"; fi
    report="$(find "$dir.state" -name '*-report.json' 2>/dev/null | head -1)"
    assert_file "$report" "report written"
}

test_run_resume() {
    local dir rc log
    dir="$(new_repo)"
    seed_fixture "$dir" plain
    commit_all "$dir" "feat: initial"
    git -C "$dir" tag -a v1.0.0 -m v1.0.0
    printf 'more\n' >> "$dir/README.md"
    commit_all "$dir" "fix: change"
    write_config "$dir" '{"schemaVersion":1,"provider":"none","branch_model":"single","build_command":"false","pr_flow":"never","release_branch":false,"update_feed":"none","docs":["CHANGELOG.md"],"ignore_dirty":[".release.json"]}'
    log="$dir.log"

    release "$dir" run --yes > "$log" 2>&1
    rc=$?
    assert_eq "$rc" "13" "build failure exits 13"
    assert_eq "$(git -C "$dir" tag --list v1.0.1)" "" "no tag after build failure"

    write_config "$dir" '{"schemaVersion":1,"provider":"none","branch_model":"single","build_command":"true","pr_flow":"never","release_branch":false,"update_feed":"none","docs":["CHANGELOG.md"],"ignore_dirty":[".release.json"]}'
    release "$dir" resume --yes > "$log" 2>&1
    rc=$?
    if [ "$rc" -ne 0 ]; then
        tail -20 "$log"
    fi
    assert_eq "$rc" "0" "resume succeeds"
    assert_eq "$(git -C "$dir" tag --list v1.0.1)" "v1.0.1" "resume creates tag"
}

test_resume_snapshot() {
    local dir state_file before after report out rc
    dir="$(new_repo)"
    seed_fixture "$dir" plain
    commit_all "$dir" "feat: initial"
    git -C "$dir" tag -a v1.0.0 -m v1.0.0
    printf 'feature\n' >> "$dir/README.md"
    commit_all "$dir" "feat: preserve release intent"
    write_config "$dir" '{"schemaVersion":1,"provider":"none","branch_model":"single","build_command":"true","pr_flow":"never","release_branch":false,"update_feed":"none","docs":["CHANGELOG.md"],"ignore_dirty":[".release.json"]}'

    release "$dir" run --yes --through tag > "$dir.log" 2>&1
    rc=$?
    if [ "$rc" -ne 0 ]; then tail -25 "$dir.log"; fi
    assert_eq "$rc" "0" "stop after creating local tag"
    state_file="$(find "$dir.state" -path '*/release-skill/*.json' ! -name '*-report.json' | head -1)"
    assert_file "$state_file" "state carries initial plan"
    before="$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1]))["plan"], sort_keys=True))' "$state_file" 2>/dev/null || true)"
    assert_contains "$before" '"bump": "minor"' "snapshot records original bump"
    assert_contains "$before" '"commits": 1' "snapshot records original commit count"
    assert_contains "$before" '"analyzedHead":' "snapshot records analyzed HEAD"
    assert_contains "$before" '"previousCommit":' "snapshot records previous baseline commit"
    assert_contains "$before" '"baselineCandidate": "v1.0.0"' "snapshot records local baseline candidate"

    out="$(release "$dir" resume --dry-run --json 2>/dev/null)"
    rc=$?
    assert_eq "$rc" "0" "resume preview after creating tag"
    assert_contains "$out" '"bump": "minor"' "resume preview keeps original bump"
    assert_contains "$out" '"commits": 1' "resume preview keeps original commit count"
    assert_contains "$out" '"previousTag": "v1.0.0"' "resume preview keeps original baseline"
    assert_eq "$(git -C "$dir" tag --list v1.1.0)" "v1.1.0" "preview leaves tag unchanged"

    release "$dir" resume --yes > "$dir.log" 2>&1
    rc=$?
    if [ "$rc" -ne 0 ]; then tail -25 "$dir.log"; fi
    assert_eq "$rc" "0" "resume after tag succeeds"
    after="$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1]))["plan"], sort_keys=True))' "$state_file")"
    assert_eq "$after" "$before" "snapshot is immutable across resume"
    report="$(find "$dir.state" -path '*/release-skill/*-report.json' | head -1)"
    out="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("bump",""))' "$report" 2>/dev/null || true)"
    assert_eq "$out" "minor" "completed report keeps original bump"
}

test_resume_first_release_snapshot() {
    local dir state_file rc out report
    dir="$(new_repo)"
    seed_fixture "$dir" plain
    commit_all "$dir" "feat: first release"
    write_config "$dir" '{"schemaVersion":1,"provider":"none","branch_model":"single","build_command":"true","pr_flow":"never","release_branch":false,"update_feed":"none","docs":["CHANGELOG.md"],"ignore_dirty":[".release.json"]}'

    release "$dir" run --yes --version v1.0.0 --through tag > "$dir.log" 2>&1
    rc=$?
    if [ "$rc" -ne 0 ]; then tail -25 "$dir.log"; fi
    assert_eq "$rc" "0" "first release stops after tag"
    state_file="$(find "$dir.state" -path '*/release-skill/*.json' ! -name '*-report.json' | head -1)"
    out="$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1]))["plan"], sort_keys=True))' "$state_file")"
    assert_contains "$out" '"previousTag": ""' "first snapshot stores empty previous tag"
    assert_contains "$out" '"previousCommit": ""' "first snapshot stores empty previous commit"
    assert_contains "$out" '"baselineCandidate": ""' "first snapshot stores empty baseline candidate"
    assert_contains "$out" '"previousLocal": false' "first snapshot marks no local baseline"
    assert_contains "$out" '"bump": "minor"' "first snapshot keeps bump"

    out="$(release "$dir" resume --dry-run --json 2>/dev/null)"
    rc=$?
    if [ "$rc" -ne 0 ]; then tail -15 "$dir.log"; fi
    assert_eq "$rc" "0" "first-release preview parses empty snapshot fields"
    assert_contains "$out" '"previousTag": ""' "first-release preview keeps empty previous tag"
    assert_contains "$out" '"bump": "minor"' "first-release preview keeps bump"
    assert_contains "$out" '"commits": 1' "first-release preview keeps commits"
    release "$dir" resume --yes > "$dir.log" 2>&1
    rc=$?
    if [ "$rc" -ne 0 ]; then tail -25 "$dir.log"; fi
    assert_eq "$rc" "0" "first-release resume succeeds"
    report="$(find "$dir.state" -path '*/release-skill/*-report.json' | head -1)"
    out="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("bump",""))' "$report" 2>/dev/null || true)"
    assert_eq "$out" "minor" "first-release report keeps bump"
}

test_resume_provider_remote_baseline() {
    local dir origin state_file saved rc out report
    dir="$(new_repo)"
    seed_fixture "$dir" plain
    commit_all "$dir" "feat: first provider release"
    origin="$dir-origin.git"
    git init -q --bare "$origin"
    git -C "$dir" remote add origin "$origin"
    write_config "$dir" '{"provider":"github","repo":"test/repo","tag_strategy":"provider","ci_mode":"auto","pr_flow":"never","update_feed":"none","build_command":"mkdir -p dist && echo ok > dist/out.zip","release_assets":"dist/out.zip","ignore_dirty":[".release.json","dist/"]}'
    release "$dir" run --yes --version v1.0.0 > "$dir.log" 2>&1
    rc=$?
    if [ "$rc" -ne 0 ]; then tail -25 "$dir.log"; fi
    assert_eq "$rc" "0" "first provider release completes"
    assert_eq "$(git -C "$dir" tag --list v1.0.0)" "" "first provider tag stays remote-only"
    printf 'fix\n' >> "$dir/README.md"
    commit_all "$dir" "fix: next provider release"
    release "$dir" run --yes --through docs > "$dir.log" 2>&1
    rc=$?
    if [ "$rc" -ne 0 ]; then tail -25 "$dir.log"; fi
    assert_eq "$rc" "0" "second provider plan stops before commit"
    state_file="$(find "$dir.state" -path '*/release-skill/*.json' ! -name '*-report.json' | head -1)"
    out="$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1]))["plan"], sort_keys=True))' "$state_file")"
    assert_contains "$out" '"baselineCandidate": ""' "remote-only baseline snapshot has empty local candidate"
    assert_contains "$out" '"previousTag": "v1.0.0"' "remote-only baseline snapshot keeps previous tag"
    assert_contains "$out" '"previousLocal": false' "remote-only baseline snapshot marks tag remote"
    saved="$dir.state.saved"
    cp -p "$state_file" "$saved"

    python3 - "$state_file" <<'PY'
import json, sys
path = sys.argv[1]
data = json.load(open(path))
data["previousTag"] = "v9.9.9"
data["plan"]["previousTag"] = "v9.9.9"
data["plan"]["previousCommit"] = "0" * 40
data["plan"]["previousLocal"] = False
data["plan"]["baselineCandidate"] = ""
with open(path, "w") as fh:
    json.dump(data, fh, indent=2)
PY
    release "$dir" resume --dry-run > "$dir.log" 2>&1
    rc=$?
    if [ "$rc" -ne 11 ]; then tail -15 "$dir.log"; fi
    assert_eq "$rc" "11" "bogus remote anchor is rejected"
    assert_contains "$(cat "$dir.log")" "上一版提交锚点不存在" "anchor rejection explains the problem"

    cp -p "$saved" "$state_file"
    out="$(release "$dir" resume --dry-run --json 2>/dev/null)"
    rc=$?
    if [ "$rc" -ne 0 ]; then tail -15 "$dir.log"; fi
    assert_eq "$rc" "0" "remote-only baseline preview parses empty candidate"
    assert_contains "$out" '"previousTag": "v1.0.0"' "remote-only preview keeps previous tag"
    assert_contains "$out" '"bump": "patch"' "remote-only preview keeps bump"
    assert_contains "$out" '"commits": 1' "remote-only preview keeps commits"
    release "$dir" resume --yes > "$dir.log" 2>&1
    rc=$?
    if [ "$rc" -ne 0 ]; then tail -25 "$dir.log"; fi
    assert_eq "$rc" "0" "remote-only baseline resume succeeds"
    report="$(find "$dir.state" -path '*/release-skill/*-report.json' | head -1)"
    out="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("bump",""))' "$report" 2>/dev/null || true)"
    assert_eq "$out" "patch" "remote-only report keeps bump"
}

test_resume_provider_snapshot() {
    local dir origin rc out report
    dir="$(new_repo)"
    seed_fixture "$dir" plain
    commit_all "$dir" "feat: initial"
    git -C "$dir" tag v1.0.0
    printf 'fix\n' >> "$dir/README.md"
    commit_all "$dir" "fix: provider tag intent"
    origin="$dir-origin.git"
    git init -q --bare "$origin"
    git -C "$dir" remote add origin "$origin"
    write_config "$dir" '{"provider":"github","repo":"test/repo","tag_strategy":"provider","ci_mode":"auto","pr_flow":"never","update_feed":"none","build_command":"mkdir dist && echo ok > dist/out.zip","release_assets":"dist/out.zip","ignore_dirty":[".release.json","dist/"]}'

    release "$dir" run --yes --through release > "$dir.log" 2>&1
    rc=$?
    if [ "$rc" -ne 0 ]; then tail -25 "$dir.log"; fi
    assert_eq "$rc" "0" "provider creates release and remote tag"
    assert_eq "$(git -C "$dir" tag --list v1.0.1)" "" "provider leaves tag remote-only"
    git -C "$dir" tag v1.0.1 HEAD
    out="$(release "$dir" resume --dry-run --json 2>/dev/null)"
    rc=$?
    if [ "$rc" -ne 0 ]; then tail -15 "$dir.log"; fi
    assert_eq "$rc" "0" "resume preview accepts its own local tag"
    assert_contains "$out" '"bump": "patch"' "provider preview keeps original bump"
    assert_contains "$out" '"commits": 1' "provider preview keeps original commit count"
    release "$dir" resume --yes > "$dir.log" 2>&1
    rc=$?
    if [ "$rc" -ne 0 ]; then tail -25 "$dir.log"; fi
    assert_eq "$rc" "0" "provider resume succeeds"
    report="$(find "$dir.state" -path '*/release-skill/*-report.json' | head -1)"
    out="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("bump",""))' "$report" 2>/dev/null || true)"
    assert_eq "$out" "patch" "provider report keeps original bump"
}

test_resume_snapshot_guards() {
    local dir state_file saved rc before_head
    dir="$(new_repo)"
    seed_fixture "$dir" plain
    commit_all "$dir" "feat: initial"
    git -C "$dir" tag v1.0.0
    printf 'fix\n' >> "$dir/README.md"
    commit_all "$dir" "fix: guarded resume"
    write_config "$dir" '{"schemaVersion":1,"provider":"none","branch_model":"single","build_command":"false","pr_flow":"never","release_branch":false,"update_feed":"none","docs":["CHANGELOG.md"],"ignore_dirty":[".release.json"]}'
    release "$dir" run --yes > "$dir.log" 2>&1
    assert_eq "$?" "13" "build failure leaves resumable state"
    state_file="$(find "$dir.state" -path '*/release-skill/*.json' ! -name '*-report.json' | head -1)"
    assert_file "$state_file" "failed state exists"
    saved="$dir.state.saved"
    cp -p "$state_file" "$saved"

    python3 - "$state_file" <<'PY'
import json, sys
path = sys.argv[1]
data = json.load(open(path))
data.pop("plan", None)
with open(path, "w") as fh:
    json.dump(data, fh, indent=2)
PY
    release "$dir" resume --dry-run > "$dir.log" 2>&1
    rc=$?
    if [ "$rc" -ne 11 ]; then tail -15 "$dir.log"; fi
    assert_eq "$rc" "11" "resume preview refuses state without snapshot"
    assert_contains "$(cat "$dir.log")" "计划快照" "missing snapshot explains why resume stopped"
    release "$dir" resume --yes > "$dir.log" 2>&1
    assert_eq "$?" "11" "resume refuses state without snapshot"

    cp -p "$saved" "$state_file"
    python3 - "$state_file" <<'PY'
import json, sys
path = sys.argv[1]
data = json.load(open(path))
data["plan"]["bump"] = "none"
with open(path, "w") as fh:
    json.dump(data, fh, indent=2)
PY
    release "$dir" resume --dry-run > "$dir.log" 2>&1
    rc=$?
    if [ "$rc" -ne 11 ]; then tail -15 "$dir.log"; fi
    assert_eq "$rc" "11" "resume refuses corrupted snapshot fields"

    cp -p "$saved" "$state_file"
    python3 - "$state_file" <<'PY'
import json, sys
path = sys.argv[1]
data = json.load(open(path))
data["plan"]["schemaVersion"] = 1.0
with open(path, "w") as fh:
    json.dump(data, fh, indent=2)
PY
    release "$dir" resume --dry-run > "$dir.log" 2>&1
    rc=$?
    if [ "$rc" -ne 11 ]; then tail -15 "$dir.log"; fi
    assert_eq "$rc" "11" "resume rejects non-integer schema version"

    cp -p "$saved" "$state_file"
    before_head="$(git -C "$dir" rev-parse HEAD)"
    git -C "$dir" tag v1.0.2 HEAD
    release "$dir" resume --dry-run > "$dir.log" 2>&1
    rc=$?
    if [ "$rc" -ne 11 ]; then tail -15 "$dir.log"; fi
    assert_eq "$rc" "11" "resume refuses a competing new baseline tag"
    assert_contains "$(cat "$dir.log")" "基准标签已变化" "baseline guard explains the stop"
    assert_eq "$(git -C "$dir" rev-parse HEAD)" "$before_head" "blocked resume does not move HEAD"
    assert_eq "$(git -C "$dir" tag --list v1.0.1)" "" "blocked resume does not create release tag"

    git -C "$dir" tag -d v1.0.2 >/dev/null
    write_config "$dir" '{"schemaVersion":1,"provider":"none","branch_model":"single","build_command":"true","pr_flow":"never","release_branch":false,"update_feed":"none","docs":["CHANGELOG.md"],"ignore_dirty":[".release.json"]}'
    release "$dir" run --yes --version v1.0.1 --restart --through docs > "$dir.log" 2>&1
    rc=$?
    if [ "$rc" -ne 0 ]; then tail -25 "$dir.log"; fi
    assert_eq "$rc" "0" "explicit restart archives old state and creates new plan"
    state_file="$(find "$dir.state" -path '*/release-skill/*.json' ! -name '*-report.json' | head -1)"
    assert_contains "$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])).get("plan",{})))' "$state_file")" '"schemaVersion": 1' "restart writes a fresh snapshot"
    assert_eq "$(find "$dir.state" -path '*/release-skill/archive/*' -type f | wc -l | tr -d ' ')" "1" "restart keeps old state recoverable"
}

test_delta() {
    local dir out
    dir="$(mktemp -d "${TMPDIR:-/tmp}/rs-delta.XXXXXX")"
    printf '<rss><sparkle:deltaFrom sparkle:version="1.0.0"/></rss>\n' > "$dir/appcast.xml"
    touch "$dir/app.delta"
    out="$(bash "$SKILL/scripts/check-update-delta.sh" --version v1.1.0 --feed "$dir/appcast.xml" --archive "$dir" --json)"
    assert_contains "$out" '"delta_ready":true' "sparkle delta detected"
    assert_contains "$out" '"kind":"sparkle"' "sparkle kind"

    dir="$(mktemp -d "${TMPDIR:-/tmp}/rs-delta.XXXXXX")"
    printf 'version: 1.1.0\n' > "$dir/latest.yml"
    touch "$dir/app.blockmap"
    out="$(bash "$SKILL/scripts/check-update-delta.sh" --version v1.1.0 --feed "$dir/latest.yml" --archive "$dir" --json)"
    assert_contains "$out" '"kind":"electron"' "electron blockmap detected"

    mv "$dir/app.blockmap" "$dir/app.blockmap.saved"
    out="$(bash "$SKILL/scripts/check-update-delta.sh" --version v1.1.0 --feed "$dir/latest.yml" --archive "$dir" --json)"
    assert_contains "$out" '"delta_ready":false' "no delta reported"
}

test_gh_stub() {
    local dir rc log origin
    dir="$(new_repo)"
    seed_fixture "$dir" plain
    commit_all "$dir" "feat: initial"
    git -C "$dir" tag -a v1.0.0 -m v1.0.0
    printf 'more\n' >> "$dir/README.md"
    commit_all "$dir" "fix: change"
    origin="$dir-origin.git"
    git init -q --bare "$origin"
    git -C "$dir" remote add origin "$origin"
    write_config "$dir" '{"schemaVersion":1,"provider":"github","repo":"test/repo","branch_model":"single","build_command":"mkdir -p dist && printf hello > dist/foo.zip","release_assets":"dist/foo.zip","pr_flow":"never","release_branch":false,"update_feed":"none","docs":["CHANGELOG.md"],"ignore_dirty":[".release.json","dist/"]}'
    log="$dir.log"

    release "$dir" run --yes > "$log" 2>&1
    rc=$?
    if [ "$rc" -ne 0 ]; then
        tail -30 "$log"
    fi
    assert_eq "$rc" "0" "run with gh stub"
    assert_file "$dir.gh/release-v1.0.1.json" "stub release created"
    assert_eq "$(git --git-dir="$origin" tag --list v1.0.1)" "v1.0.1" "tag pushed to origin"

    release "$dir" verify --version v1.0.1 > "$log" 2>&1
    rc=$?
    if [ "$rc" -ne 0 ]; then
        tail -20 "$log"
    fi
    assert_eq "$rc" "0" "verify with gh stub"

    release "$dir" rollback --version v1.0.1 --yes > "$log" 2>&1
    rc=$?
    if [ "$rc" -ne 20 ]; then
        tail -20 "$log"
    fi
    assert_eq "$rc" "20" "destructive rollback refused"
    assert_file "$dir.gh/release-v1.0.1.json" "release preserved"
    assert_eq "$(git --git-dir="$origin" tag --list v1.0.1)" "v1.0.1" "tag preserved"
}

test_provider_tag() {
    local dir origin rc
    dir="$(new_repo)"
    seed_fixture "$dir" plain
    commit_all "$dir" "feat: initial"
    git -C "$dir" tag v1.0.0
    mkdir -p "$dir/.github/workflows"
    printf 'name: lint\n' > "$dir/.github/workflows/lint.yml"
    commit_all "$dir" "fix: lint"
    origin="$dir-origin.git"
    git init -q --bare "$origin"
    git -C "$dir" remote add origin "$origin"
    write_config "$dir" '{"provider":"github","repo":"test/repo","tag_strategy":"provider","ci_mode":"auto","pr_flow":"never","update_feed":"none","build_command":"mkdir dist && echo ok > dist/out.zip","release_assets":"dist/out.zip","ignore_dirty":[".release.json","dist/"]}'
    release "$dir" run --yes > "$dir.log" 2>&1
    rc=$?
    if [ "$rc" -ne 0 ]; then tail -20 "$dir.log"; fi
    assert_eq "$rc" "0" "provider creates tag at synchronized commit"
    assert_file "$dir/dist/out.zip" "a lint workflow does not own the build"
    assert_eq "$(git -C "$dir" tag --list v1.0.1)" "" "no local tag required"
    assert_eq "$(git --git-dir="$origin" rev-parse refs/tags/v1.0.1)" "$(git -C "$dir" rev-parse HEAD)" "remote tag points at release commit"
    printf 'later\n' >> "$dir/README.md"
    commit_all "$dir" "docs: after release"
    release "$dir" verify --version v1.0.1 > "$dir.log" 2>&1
    assert_eq "$?" "0" "later HEAD does not invalidate a recorded release"
    assert_contains "$(release "$dir" plan --json 2>/dev/null)" '"tag": "v1.0.2"' "remote-only previous release advances version"
}

test_protected_release() {
    local dir origin rc tag
    dir="$(new_repo)"
    seed_fixture "$dir" plain
    printf '1.0.0\n' > "$dir/VERSION"
    commit_all "$dir" "feat: initial"
    git -C "$dir" tag v1.0.0
    printf 'fix\n' >> "$dir/README.md"
    commit_all "$dir" "fix: change"
    origin="$dir-origin.git"
    git init -q --bare "$origin"
    git -C "$dir" remote add origin "$origin"
    git -C "$dir" push -q origin main
    mkdir "$dir.gh"
    touch "$dir.gh/protected"
    write_config "$dir" '{"provider":"github","repo":"test/repo","version_files":["VERSION"],"update_feed":"none","build_command":"mkdir dist && cp VERSION dist/app.zip","release_assets":"dist/app.zip","ignore_dirty":[".release.json","dist/"]}'
    release "$dir" run --yes --through pr > "$dir.log" 2>&1
    assert_eq "$?" "0" "protected branch opens PR without a workflows directory"
    assert_eq "$(git --git-dir="$origin" show refs/heads/release/1.0.1:VERSION)" "1.0.1" "first push includes the new version"
    assert_eq "$(git --git-dir="$origin" show refs/heads/main:VERSION)" "1.0.0" "no direct push to protected target"
    release "$dir" resume --yes >> "$dir.log" 2>&1
    rc=$?
    if [ "$rc" -ne 0 ]; then tail -25 "$dir.log"; fi
    assert_eq "$rc" "0" "resume from release branch and squash"
    tag="$(git --git-dir="$origin" rev-parse 'refs/tags/v1.0.1^{commit}')"
    assert_eq "$tag" "$(git --git-dir="$origin" rev-parse refs/heads/main)" "tag targets merged commit"
    assert_eq "$(git -C "$dir" rev-parse "$tag^{tree}")" "$(git -C "$dir" rev-parse 'release/1.0.1^{tree}')" "built and published trees agree"
    assert_eq "$(git -C "$dir" symbolic-ref --short HEAD)" "main" "returns to release target"
}

test_delivery_guards() {
    local dir rc
    dir="$(new_repo)"
    seed_fixture "$dir" plain
    commit_all "$dir" "feat: initial"
    git -C "$dir" tag v1.0.0
    printf 'more\n' >> "$dir/README.md"
    commit_all "$dir" "fix: change"
    write_config "$dir" '{"provider":"none","pr_flow":"never","version_files":["missing:version"]}'
    release "$dir" run --yes --through commit > "$dir.log" 2>&1
    rc=$?
    assert_eq "$rc" "10" "missing declared version input stops before commit"
    assert_eq "$(git -C "$dir" rev-list --count v1.0.0..HEAD)" "1" "no partial release commit"
    assert_eq "$(git -C "$dir" diff --name-only)" "" "failed version preflight leaves changelog intact"

    write_config "$dir" '{"provider":"none","pr_flow":"never","update_feed":"none"}'
    release "$dir" resume --yes --through docs >> "$dir.log" 2>&1
    assert_eq "$?" "0" "resume after correcting missing input"
    git -C "$dir" commit -qm "fix: concurrent commit" --allow-empty
    release "$dir" resume --yes --through commit >> "$dir.log" 2>&1
    assert_eq "$?" "11" "prepared documents cannot be committed on a different HEAD"
    assert_eq "$(git -C "$dir" diff --name-only)" "CHANGELOG.md" "prepared documents preserved"

    dir="$(new_repo)"
    seed_fixture "$dir" plain
    commit_all "$dir" "feat: initial"
    git -C "$dir" tag v1.0.0
    printf 'more\n' >> "$dir/README.md"
    commit_all "$dir" "fix: change"
    write_config "$dir" '{"provider":"github","repo":"test/repo","pr_flow":"never","update_feed":"none","build_command":"mkdir dist && echo ok > dist/out.zip","release_assets":"dist/out.zip","ignore_dirty":[".release.json","dist/"]}'
    git init -q --bare "$dir-origin.git"
    git -C "$dir" remote add origin "$dir-origin.git"
    release "$dir" run --yes --through delta > "$dir.log" 2>&1
    assert_eq "$?" "0" "stop after preparing assets"
    printf 'tampered\n' >> "$dir/dist/out.zip"
    release "$dir" resume --yes > "$dir.log" 2>&1
    rc=$?
    assert_eq "$rc" "11" "resume rejects changed build output"
    assert_eq "$(git --git-dir="$dir-origin.git" show-ref)" "" "no refs pushed after drift"
}

test_ci_delivery() {
    local dir origin rc
    dir="$(new_repo)"
    seed_fixture "$dir" plain
    commit_all "$dir" "feat: initial"
    git -C "$dir" tag v1.0.0
    printf 'change\n' >> "$dir/README.md"
    commit_all "$dir" "fix: ci release"
    origin="$dir-origin.git"
    git init -q --bare "$origin"
    git -C "$dir" remote add origin "$origin"
    write_config "$dir" '{"provider":"github","repo":"test/repo","pr_flow":"never","ci_mode":"ci","build_command":"false","update_feed":"none","release_assets":"dist/*.zip"}'
    release "$dir" run --yes > "$dir.log" 2>&1
    assert_eq "$?" "14" "wait for CI to create the Release"
    assert_no_file "$dir.gh/release-v1.0.1.json" "no competing publication"
    assert_eq "$(git --git-dir="$origin" tag --list v1.0.1)" "v1.0.1" "tag is available for CI"
    printf '{"tagName":"v1.0.1","name":"CI placeholder","body":"pending","isDraft":false,"isPrerelease":false,"assets":[{"name":"app.zip","state":"uploaded","digest":"sha256:%064d"}]}\n' 1 > "$dir.gh/release-v1.0.1.json"
    release "$dir" resume --yes --update >> "$dir.log" 2>&1
    rc=$?
    if [ "$rc" -ne 0 ]; then tail -20 "$dir.log"; fi
    assert_eq "$rc" "0" "CI evidence is checked without a local build"
    assert_eq "$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["name"])' "$dir.gh/release-v1.0.1.json")" "v1.0.1" "approved update replaces CI placeholder"
}

test_readme_policy() {
    local dir out rc log
    dir="$(new_repo)"
    seed_fixture "$dir" plain
    commit_all "$dir" "feat: initial"
    git -C "$dir" tag -a v1.0.0 -m v1.0.0
    printf 'fix\n' >> "$dir/README.md"
    commit_all "$dir" "fix: clean readme"
    write_config "$dir" '{"schemaVersion":1,"provider":"none","branch_model":"single","build_command":"true","pr_flow":"never","release_branch":false,"update_feed":"none","docs":["CHANGELOG.md"],"ignore_dirty":[".release.json"]}'

    out="$(release "$dir" plan --json 2>/dev/null)"
    rc=$?
    assert_eq "$rc" "0" "readme auto plan exits 0"
    assert_contains "$out" '"configuredMode": "auto"' "readme auto configured mode"
    assert_contains "$out" '"mode": "product-only"' "clean README resolves product-only"
    assert_contains "$out" '"writePolicy": "skip"' "product-only skips README writes"
    assert_contains "$out" '"majorReviewRequired": false' "minor release skips major README review"

    out="$(release "$dir" plan --json --version v2.0.0 2>/dev/null)"
    rc=$?
    assert_eq "$rc" "0" "readme major plan exits 0"
    assert_contains "$out" '"majorReviewRequired": true' "major version requires README review"

    write_config "$dir" '{"schemaVersion":1,"provider":"none","branch_model":"single","build_command":"true","pr_flow":"never","release_branch":false,"update_feed":"none","docs":["CHANGELOG.md"],"ignore_dirty":[".release.json"],"readme":{"review_on":"never"}}'
    out="$(release "$dir" plan --json --version v2.0.0 2>/dev/null)"
    assert_contains "$out" '"majorReviewRequired": false' "review_on never disables major README review"

    printf '\nRelease history includes v1.4.0.\n' >> "$dir/README.md"
    git -C "$dir" add README.md
    git -C "$dir" commit -qm "docs: legacy readme content"
    write_config "$dir" '{"schemaVersion":1,"provider":"none","branch_model":"single","build_command":"true","pr_flow":"never","release_branch":false,"update_feed":"none","docs":["CHANGELOG.md"],"ignore_dirty":[".release.json"]}'
    out="$(release "$dir" plan --json 2>/dev/null)"
    rc=$?
    assert_eq "$rc" "0" "legacy readme plan exits 0"
    assert_contains "$out" '"configuredMode": "auto"' "legacy README keeps configured auto"
    assert_contains "$out" '"mode": "legacy"' "hardcoded version resolves legacy"
    assert_contains "$out" '"writePolicy": "legacy"' "legacy write policy remains"

    write_config "$dir" '{"schemaVersion":1,"provider":"none","branch_model":"single","build_command":"true","pr_flow":"never","release_branch":false,"update_feed":"none","docs":["CHANGELOG.md"],"ignore_dirty":[".release.json"],"readme":{"mode":"product-only"}}'
    log="$dir.log"
    release "$dir" run --yes --through docs > "$log" 2>&1
    rc=$?
    if [ "$rc" -ne 10 ]; then tail -20 "$log"; fi
    assert_eq "$rc" "10" "product-only builtin check stops docs"
    assert_contains "$(cat "$log")" "README product-only 规则检查失败" "builtin check explains failure"

    dir="$(new_repo)"
    seed_fixture "$dir" plain
    commit_all "$dir" "feat: initial"
    git -C "$dir" tag -a v1.0.0 -m v1.0.0
    printf 'fix\n' >> "$dir/README.md"
    commit_all "$dir" "fix: clean readme"
    write_config "$dir" '{"schemaVersion":1,"provider":"none","branch_model":"single","build_command":"true","pr_flow":"never","release_branch":false,"update_feed":"none","docs":["CHANGELOG.md"],"version_files":["README.md:text"],"ignore_dirty":[".release.json"],"readme":{"mode":"product-only"}}'
    out="$(release "$dir" plan --json 2>&1)"
    rc=$?
    assert_eq "$rc" "10" "product-only rejects README version target"
    assert_contains "$out" "readme.mode=product-only forbids README.md in version_files" "config explains forbidden README target"

    write_config "$dir" '{"schemaVersion":1,"provider":"none","branch_model":"single","build_command":"true","pr_flow":"never","release_branch":false,"update_feed":"none","docs":["CHANGELOG.md"],"ignore_dirty":[".release.json"],"readme":{"mode":"product-only","check_command":"false"}}'
    log="$dir.log"
    release "$dir" run --yes --through docs > "$log" 2>&1
    rc=$?
    if [ "$rc" -ne 10 ]; then tail -20 "$log"; fi
    assert_eq "$rc" "10" "README check_command failure stops docs"
    assert_contains "$(cat "$log")" "README check_command 失败" "check_command failure reported"
}

test_notes_json() {
    local dir out
    dir="$(mktemp -d "${TMPDIR:-/tmp}/rs-notes.XXXXXX")"
    printf '# Changelog\n\n## [v1.0.1]\n\n### Fixed\n- a bug\n' > "$dir/CHANGELOG.md"
    out="$(cd "$dir" && bash "$SKILL/scripts/generate-notes.sh" CHANGELOG.md v1.0.1 --style simple --json)"
    assert_contains "$out" '"style": "simple"' "notes json style"
    assert_contains "$out" 'a bug' "notes json body"
}

test_doctor_plain() {
    local dir rc
    dir="$(new_repo)"
    seed_fixture "$dir" plain
    commit_all "$dir" "feat: initial"
    git -C "$dir" tag -a v1.0.0 -m v1.0.0
    release "$dir" doctor >/dev/null 2>&1
    rc=$?
    assert_eq "$rc" "0" "doctor passes on a plain repo"
}

TESTS="test_shell_syntax test_help test_version_sync test_validate_version test_detect_project test_plan_single test_plan_dual test_config_priority test_run_none test_run_resume test_resume_snapshot test_resume_first_release_snapshot test_resume_provider_remote_baseline test_resume_provider_snapshot test_resume_snapshot_guards test_delta test_gh_stub test_provider_tag test_protected_release test_delivery_guards test_ci_delivery test_readme_policy test_notes_json test_doctor_plain"

for test_name in $TESTS; do
    printf '\n▶ %s\n' "$test_name"
    "$test_name"
done

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
