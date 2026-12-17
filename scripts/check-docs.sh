#!/usr/bin/env bash
set -euo pipefail

project_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_root"

base_ref=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --base)
      [[ $# -ge 2 ]] || { echo "check-docs: --base requires a ref" >&2; exit 2; }
      base_ref="$2"
      shift 2
      ;;
    *)
      echo "Usage: ./scripts/check-docs.sh [--base <git-ref>]" >&2
      exit 2
      ;;
  esac
done

if [[ -n "$base_ref" ]]; then
  git diff --check "${base_ref}...HEAD"
fi

python3 - "$project_root" <<'PY'
import re
import subprocess
import sys
from pathlib import Path
from urllib.parse import unquote

root = Path(sys.argv[1]).resolve()
errors: list[str] = []

def git_files() -> list[Path]:
    out = subprocess.check_output(["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"], cwd=root)
    paths = [p.decode("utf-8") for p in out.split(b"\0") if p]
    return [root / p for p in paths if (root / p).exists()]

tracked = git_files()
for path in tracked:
    if path.name == ".DS_Store":
        errors.append(f"tracked .DS_Store file: {path.relative_to(root)}")

def strip_fenced(text: str) -> str:
    out: list[str] = []
    in_fence = False
    fence_char = ""
    for line in text.splitlines():
        stripped = line.lstrip()
        if not in_fence and (stripped.startswith("```") or stripped.startswith("~~~")):
            in_fence = True
            fence_char = stripped[:3]
            out.append("")
            continue
        if in_fence and stripped.startswith(fence_char):
            in_fence = False
            out.append("")
            continue
        out.append("" if in_fence else line)
    return "\n".join(out)

def github_slug(heading: str) -> str:
    text = heading.strip()
    text = re.sub(r"`([^`]*)`", r"\1", text)
    text = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", text)
    text = re.sub(r"<[^>]+>", "", text)
    text = text.lower()
    out: list[str] = []
    for ch in text:
        if ch.isalnum() or ch in (" ", "-", "_"):
            out.append(ch)
    return "".join(out).replace(" ", "-")

heading_cache: dict[Path, set[str]] = {}

def headings_for(path: Path) -> set[str]:
    if path in heading_cache:
        return heading_cache[path]
    text = strip_fenced(path.read_text(encoding="utf-8"))
    counts: dict[str, int] = {}
    anchors: set[str] = set()
    for line in text.splitlines():
        m = re.match(r"^\s{0,3}#{1,6}\s+(.+?)\s*#*\s*$", line)
        if not m:
            continue
        base = github_slug(m.group(1))
        if not base:
            continue
        n = counts.get(base, 0)
        counts[base] = n + 1
        anchors.add(base if n == 0 else f"{base}-{n}")
    heading_cache[path] = anchors
    return anchors

md_files = [p for p in tracked if p.suffix == ".md"]
swift_sources = "".join(
    p.read_text(encoding="utf-8", errors="ignore")
    for p in tracked
    if p.suffix == ".swift" and p.parts[len(root.parts)] in ("Sources", "Tests")
)
test_sources = "".join(
    p.read_text(encoding="utf-8", errors="ignore")
    for p in tracked
    if p.suffix == ".swift" and p.parts[len(root.parts)] == "Tests"
)

link_re = re.compile(r"!?\[[^\]]*\]\(([^)]+)\)")
html_src_re = re.compile(r"""(?i)\bsrc\s*=\s*["']([^"']+)["']""")
html_srcset_re = re.compile(r"""(?i)\bsrcset\s*=\s*["']([^"']+)["']""")
html_comment_re = re.compile(r"<!--.*?-->")
script_re = re.compile(r"(?<![A-Za-z0-9_.-])\./(scripts/[A-Za-z0-9_.-]+\.sh)")
filter_re = re.compile(r"--filter\s+([A-Za-z][A-Za-z0-9_]*)")
env_re = re.compile(r"\b(AGENT_TRAY_[A-Z0-9_]+)\b")
known_envs = set(env_re.findall(swift_sources))

for md in md_files:
    rel_md = md.relative_to(root)
    raw = md.read_text(encoding="utf-8")
    no_fence = strip_fenced(raw)

    for lineno, line in enumerate(no_fence.splitlines(), 1):
        scrubbed = html_comment_re.sub("", re.sub(r"`[^`]*`", "", line))
        for m in link_re.finditer(scrubbed):
            target = m.group(1).strip()
            if target.startswith("<") and target.endswith(">"):
                target = target[1:-1]
            target = target.split()[0]
            if not target or re.match(r"^[a-zA-Z][a-zA-Z0-9+.-]*:", target):
                continue
            path_part, _, frag = target.partition("#")
            dest = md if not path_part else (md.parent / unquote(path_part)).resolve()
            if not dest.exists():
                errors.append(f"{rel_md}:{lineno}: broken relative link `{target}`")
                continue
            if frag:
                if dest.is_dir():
                    errors.append(f"{rel_md}:{lineno}: anchor on directory `{target}`")
                elif dest.suffix == ".md":
                    anchors = headings_for(dest)
                    if unquote(frag) not in anchors:
                        errors.append(f"{rel_md}:{lineno}: missing anchor `#{frag}` in `{dest.relative_to(root)}`")
        html_targets: list[str] = []
        for m in html_src_re.finditer(scrubbed):
            html_targets.append(m.group(1).strip())
        for m in html_srcset_re.finditer(scrubbed):
            for candidate in m.group(1).split(","):
                part = candidate.strip()
                if part:
                    html_targets.append(part.split()[0])
        for target in html_targets:
            if not target or re.match(r"^[a-zA-Z][a-zA-Z0-9+.-]*:", target):
                continue
            path_part = target.split("#", 1)[0].split("?", 1)[0]
            if not path_part:
                continue
            if path_part.startswith("/"):
                dest = (root / unquote(path_part.lstrip("/"))).resolve()
            else:
                dest = (md.parent / unquote(path_part)).resolve()
            if not dest.exists():
                errors.append(f"{rel_md}:{lineno}: broken HTML asset path `{target}`")

    for m in script_re.finditer(raw):
        script_path = root / m.group(1)
        if not script_path.exists():
            errors.append(f"{rel_md}: missing referenced script `{m.group(1)}`")

    for m in filter_re.finditer(raw):
        name = m.group(1)
        if name in ("X", "Suite", "Name"):
            continue
        if not re.search(rf"\b{re.escape(name)}\b", test_sources):
            errors.append(f"{rel_md}: unknown `--filter {name}` not found in Tests/")

    for m in env_re.finditer(raw):
        var = m.group(1)
        if var.endswith("_"):
            continue
        if var not in known_envs:
            errors.append(f"{rel_md}: unknown env var `{var}` not found in Sources/ or Tests/")

# Generic hygiene checks (no personal identifiers embedded)
local_home_re = re.compile(
    r"(?<![A-Za-z0-9_])/(?:Users|home)/(?!(?:you|user|username|runner|example|alice|bob)\b)[A-Za-z0-9._-]+/"
)
stale_patterns = (
    ("dead upstream URL", re.compile(r"github\.com/agentuity/agent-tray")),
    ("private webhook tool reference", re.compile(r"\b(?:request_secret|schedule_task|T3 Connect)\b")),
)
public_entry_files = {"AGENTS.md", "CLAUDE.md", "CONTRIBUTING.md", "README.md", "SECURITY.md"}
private_design_re = re.compile(r"app\.paper\.design")
skill_invoke_re = re.compile(r"(?<![A-Za-z0-9_])\$([a-z][a-z0-9-]+)\b")
repo_skills = {
    p.parent.name for p in tracked if p.name == "SKILL.md" and ".agents/skills/" in p.relative_to(root).as_posix()
}

for path in tracked:
    rel = path.relative_to(root).as_posix()
    if rel == "scripts/check-docs.sh":
        continue
    in_scope = path.suffix == ".md" or rel.startswith(".github/") or rel.startswith("scripts/")
    if not in_scope:
        continue
    text = path.read_text(encoding="utf-8", errors="ignore")
    if local_home_re.search(text):
        errors.append(f"{rel}: contains hardcoded local home path")
    for label, pattern in stale_patterns:
        if pattern.search(text):
            errors.append(f"{rel}: contains {label}")
    if rel in public_entry_files:
        if private_design_re.search(text):
            errors.append(f"{rel}: contains private Paper workspace link")
        for m in skill_invoke_re.finditer(text):
            skill = m.group(1)
            if skill not in repo_skills:
                errors.append(f"{rel}: references non-portable skill `${skill}` not in `.agents/skills/`")

if errors:
    for err in errors:
        print(f"check-docs: {err}", file=sys.stderr)
    sys.exit(1)

print(f"check-docs: passed ({len(md_files)} markdown files checked).")
PY
