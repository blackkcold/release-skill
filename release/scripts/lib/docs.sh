#!/usr/bin/env bash
# docs.sh - CHANGELOG and version-file updates.

docs_update() { # docs_update <tag> <bare> <previous-tag> [--check]
    python3 - "$1" "$2" "$3" "${4:-}" <<'PY'
import datetime
import hashlib
import json
import os
import re
import subprocess
import sys
from pathlib import Path

tag, bare, prev = sys.argv[1:4]
data = json.loads(os.environ.get("RS_CONFIG_JSON") or "{}")
repo = data.get("repo") or ""
if not repo:
    try:
        url = subprocess.check_output(["git", "remote", "get-url", "origin"], text=True).strip()
        match = re.search(r"github\.com[:/]([^/]+/[^/]+?)(?:\.git)?$", url)
        if match:
            repo = match.group(1)
    except Exception:
        repo = ""

pending = {}
date = datetime.date.today().isoformat()


def version_targets():
    for entry in data.get("version_files") or []:
        if isinstance(entry, str):
            path, sep, kind = entry.rpartition(":")
            if not sep or kind not in ("version", "json", "frontmatter", "text"):
                path, kind = entry, "auto"
        elif isinstance(entry, dict):
            path, kind = entry.get("path"), entry.get("kind", "auto")
        else:
            sys.exit("Invalid version file entry")
        if kind not in ("auto", "version", "json", "frontmatter", "text"):
            sys.exit("Invalid version file kind: " + str(kind))
        yield path, kind


# Validate the entire batch before opening the first document for writing.
targets = list(version_targets())
names = [name for name, _ in targets]
readme_cfg = data.get("readme") if isinstance(data.get("readme"), dict) else {}
if readme_cfg.get("mode") == "product-only":
    for path, _ in targets:
        if os.path.basename(path.rstrip("/")).lower() == "readme.md":
            sys.exit("readme.mode=product-only 禁止 README.md 出现在 version_files: " + path)
if "CHANGELOG.md" in names or any(not isinstance(n, str) for n in names) or len(set(names)) != len(names):
    sys.exit("Invalid or duplicate version target; CHANGELOG.md is handled separately")
for name in [*(path for path, _ in targets), "CHANGELOG.md"]:
    if not isinstance(name, str) or not name or name.startswith("-") or any(c in name for c in "\r\n\t\\"):
        sys.exit("Invalid version file name")
    path = Path(name)
    if (path.is_absolute() or ".." in path.parts or str(path) != name or path.is_symlink()
            or any(parent.is_symlink() for parent in path.parents)):
        sys.exit("Unsafe version file path")
    if not path.exists():
        if name == "CHANGELOG.md":
            continue
        sys.exit("Missing configured version file: " + name)
    if (not path.is_file() or path.stat().st_nlink != 1 or
            subprocess.run(["git", "ls-files", "--error-unmatch", "--", name],
                           env=dict(os.environ, GIT_LITERAL_PATHSPECS="1"),
                           stdout=subprocess.DEVNULL).returncode):
        sys.exit("Version file must be a tracked, regular file: " + name)


# ---- CHANGELOG.md ----------------------------------------------------------
changelog = "CHANGELOG.md"
if os.path.exists(changelog):
    with open(changelog, encoding="utf-8") as fh:
        text = fh.read()
    has_version = re.search(r"^## \[" + re.escape(tag) + r"\]", text, re.M) is not None
    if not has_version:
        unreleased = re.search(r"^## \[Unreleased\][^\n]*\n", text, re.M)
        section = "## [%s] - %s\n" % (tag, date)
        if unreleased:
            text = text[:unreleased.start()] + "## [Unreleased]\n\n" + section + text[unreleased.end():]
        else:
            h1 = re.search(r"^# .*\n", text, re.M)
            insert_at = h1.end() if h1 else 0
            prefix = "\n" if insert_at else ""
            text = text[:insert_at] + prefix + section + ("\n" if not insert_at else "") + text[insert_at:]
        if repo:
            compare_base = prev if prev and prev != "v0.0.0" else tag
            text = re.sub(
                r"^\[Unreleased\]:.*$",
                "[Unreleased]: https://github.com/%s/compare/%s...HEAD" % (repo, tag),
                text,
                flags=re.M,
            )
            link = "[%s]: https://github.com/%s/compare/%s...%s" % (tag, repo, compare_base, tag)
            if link not in text:
                text = text.rstrip() + "\n" + link + "\n"
        pending[changelog] = text


# ---- version files ---------------------------------------------------------
def update_version_file(path, kind):
    if kind == "auto":
        name = os.path.basename(path)
        if name.lower() in ("version", "version.txt"):
            kind = "version"
        elif path.endswith(".json"):
            kind = "json"
        else:
            kind = "text"
            try:
                with open(path, encoding="utf-8") as fh:
                    head = fh.read(4)
                if head.startswith("---"):
                    kind = "frontmatter"
            except Exception:
                pass

    if kind == "version":
        with open(path, encoding="utf-8") as fh:
            old = fh.read().strip()
        if old != bare:
            pending[path] = bare + "\n"
        return

    if kind == "json":
        with open(path, encoding="utf-8") as fh:
            obj = json.load(fh)
        if not isinstance(obj, dict):
            sys.exit("Expected a JSON object: " + path)
        if str(obj.get("version")) != bare:
            obj["version"] = bare
            pending[path] = json.dumps(obj, ensure_ascii=False, indent=2) + "\n"
        return

    with open(path, encoding="utf-8") as fh:
        text = fh.read()

    if kind == "frontmatter":
        match = re.match(r"^---\n(.*?)\n---\n", text, re.S)
        if not match:
            sys.exit("Missing frontmatter: " + path)
        block = match.group(1)
        lines = block.split("\n")
        in_metadata = False
        replaced = False
        for index, line in enumerate(lines):
            if re.match(r"^metadata:\s*$", line):
                in_metadata = True
                continue
            if in_metadata and re.match(r"^[^\s]", line):
                in_metadata = False
            if in_metadata and re.match(r"^\s+version:\s*", line):
                indent = re.match(r"^(\s*)", line).group(1)
                lines[index] = '%sversion: "%s"' % (indent, bare)
                replaced = True
                break
        if not replaced:
            position = next((i for i, line in enumerate(lines) if line.strip() == "metadata:"), None)
            if position is None:
                lines.append("metadata:")
                position = len(lines) - 1
            lines.insert(position + 1, '  version: "%s"' % bare)
        new_block = "\n".join(lines)
        new_text = "---\n" + new_block + "\n---\n" + text[match.end():]
        if new_text != text:
            pending[path] = new_text
        return

    if kind == "text":
        def token(value):
            return r"(?<![\w.])" + re.escape(value) + r"(?![\w.]|\-)"
        if prev and prev != tag and re.search(token(prev), text):
            pending[path] = re.sub(token(prev), lambda _: tag, text)
        elif not re.search(token(tag), text):
            sys.exit("No exact previous or target tag in text file: " + path)
        return


for path, kind in targets:
    update_version_file(path, kind)

if sys.argv[4] == "--check" and pending:
    sys.exit("Release files disagree with target: " + ", ".join(pending))
for name, text in pending.items():
    Path(name).write_text(text, encoding="utf-8")
    print("CHANGED=" + name)
    print("DIGEST=" + hashlib.sha256(Path(name).read_bytes()).hexdigest() + "  " + name)
PY
}
