#!/bin/bash
# Fail when tracked or release files contain common credentials or local data.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
python3 - "$ROOT_DIR" "${1:-}" <<'PY'
import pathlib
import re
import subprocess
import sys

root = pathlib.Path(sys.argv[1])
patterns = {
    "absolute home path": re.compile("/" + "Users/" + r"[^/\s]+/"),
    "private key": re.compile(r"-----BEGIN [^-]+ PRIVATE KEY-----"),
    "OpenAI-style key": re.compile(r"\b(?:sk|rk|pk)-[A-Za-z0-9]{20,}\b"),
    "GitHub token": re.compile(r"\b(?:gh[pousr]_[A-Za-z0-9_]{20,}|github_pat_[A-Za-z0-9_]{20,})\b"),
    "AWS access key": re.compile(r"\bAKIA[0-9A-Z]{16}\b"),
    "Google API key": re.compile(r"\bAIza[0-9A-Za-z_-]{20,}\b"),
    "Google OAuth client ID": re.compile(r"\b[0-9]{10,}-[a-z0-9]{20,}\.apps\.googleusercontent\.com\b"),
    "Google OAuth client secret": re.compile(r"\bGOCSPX-[A-Za-z0-9_-]{20,}\b"),
    "bearer credential": re.compile(r"\bBearer\s+[A-Za-z0-9._-]{20,}\b"),
}
binary_patterns = {
    "absolute home path": re.compile(b"/" + b"Users/" + rb"[^/\x00\s]+/"),
    "private key": re.compile(rb"-----BEGIN [^-]+ PRIVATE KEY-----"),
    "OpenAI-style key": re.compile(rb"\b(?:sk|rk|pk)-[A-Za-z0-9]{20,}\b"),
    "GitHub token": re.compile(rb"\b(?:gh[pousr]_[A-Za-z0-9_]{20,}|github_pat_[A-Za-z0-9_]{20,})\b"),
    "AWS access key": re.compile(rb"\bAKIA[0-9A-Z]{16}\b"),
    "Google API key": re.compile(rb"\bAIza[0-9A-Za-z_-]{20,}\b"),
    "Google OAuth client ID": re.compile(rb"\b[0-9]{10,}-[a-z0-9]{20,}\.apps\.googleusercontent\.com\b"),
    "Google OAuth client secret": re.compile(rb"\bGOCSPX-[A-Za-z0-9_-]{20,}\b"),
    "bearer credential": re.compile(rb"\bBearer\s+[A-Za-z0-9._-]{20,}\b"),
}
paths = subprocess.run(
    ["git", "-C", str(root), "ls-files", "-co", "--exclude-standard", "-z"],
    check=True,
    stdout=subprocess.PIPE,
).stdout.decode().split("\0")
paths = [root / path for path in paths if path]
dist = root / "dist"
if dist.exists():
    paths.extend(path for path in dist.rglob("*") if path.is_file())

findings = []
for path in sorted(set(paths)):
    try:
        data = path.read_bytes()
    except OSError:
        continue
    if b"\0" in data:
        for label, pattern in binary_patterns.items():
            if pattern.search(data):
                findings.append((label, path.relative_to(root)))
        continue
    text = data.decode("utf-8", errors="replace")
    for label, pattern in patterns.items():
        if pattern.search(text):
            findings.append((label, path.relative_to(root)))


history_requested = len(sys.argv) > 2 and sys.argv[2] == "--history"
if history_requested:
    history_expression = (
        "/" + "Users/" + r"[^/[:space:]]+/|com[.]rippled|" + "G" + "7955Z5DNB" + "|"
        r"-----BEGIN [^-]+ PRIVATE KEY-----|"
        r"(sk|rk|pk)-[A-Za-z0-9]{20,}|"
        r"(gh[pousr]_[A-Za-z0-9_]{20,}|github_pat_[A-Za-z0-9_]{20,})|"
        r"AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{20,}|"
        r"[0-9]{10,}-[a-z0-9]{20,}[.]apps[.]googleusercontent[.]com|"
        r"GOCSPX-[A-Za-z0-9_-]{20,}"
    )
    commits = subprocess.run(
        ["git", "-C", str(root), "rev-list", "--all"],
        check=True,
        stdout=subprocess.PIPE,
    ).stdout.decode().splitlines()
    history_hits = 0
    for commit in commits:
        result = subprocess.run(
            ["git", "-C", str(root), "grep", "-I", "-n", "-E",
             history_expression, commit, "--"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        if result.returncode == 0:
            history_hits += 1
    if history_hits:
        findings.append(("history marker", pathlib.Path(".git/history")))
if findings:
    for label, path in findings:
        print(f"privacy scan: {label} in {path}")
    raise SystemExit(1)


print(f"privacy scan passed: {len(paths)} files checked")
PY
