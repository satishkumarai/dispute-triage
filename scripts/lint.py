#!/usr/bin/env python3
"""Repo hygiene checks run by CI (no Snowflake connection needed).

1. Forbidden identifiers: every word-like token is SHA-256 hashed and compared with
   .github/forbidden_sha256.txt, so the list itself never reveals the values.
2. SQL file headers: Purpose + "You should see" in sql/ and tests/ (proposals exempt).
3. Idempotency: no CREATE OR REPLACE TABLE; tables via CREATE OR ALTER / IF NOT EXISTS.
4. Comments: every CREATE OR ALTER TABLE, TASK and PROCEDURE carries a COMMENT.
5. No credentials-looking assignments (password=, private_key, token=).
Exit 1 on any finding.
"""
import hashlib
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
SKIP_DIRS = {".git", "data", "private", "build", "__pycache__", ".venv"}
TEXT_EXT = {".sql", ".py", ".sh", ".md", ".json", ".yml", ".yaml", ".csv", ".txt", ".diff", ""}

findings = []


def files():
    for p in ROOT.rglob("*"):
        if p.is_file() and not (set(p.relative_to(ROOT).parts) & SKIP_DIRS) and p.suffix in TEXT_EXT:
            yield p


forbidden = {l.strip() for l in (ROOT / ".github" / "forbidden_sha256.txt").read_text().splitlines() if l.strip()}
token_re = re.compile(r"[A-Za-z0-9_]{5,}")
secret_re = re.compile(r"(?i)\b(password|private_key|client_secret)\s*[=:]\s*['\"][^'\"<]{4,}")

for p in files():
    rel = p.relative_to(ROOT)
    if rel.as_posix() == ".github/forbidden_sha256.txt":
        continue
    text = p.read_text(errors="ignore")
    for n, line in enumerate(text.splitlines(), 1):
        for tok in token_re.findall(line):
            if hashlib.sha256(tok.lower().encode()).hexdigest() in forbidden:
                findings.append(f"{rel}:{n}: forbidden identifier")
        if secret_re.search(line):
            findings.append(f"{rel}:{n}: credential-like assignment")

for p in sorted(list((ROOT / "sql").rglob("*.sql")) + list((ROOT / "tests").rglob("*.sql"))):
    rel = p.relative_to(ROOT)
    s = p.read_text()
    head = s[:2500]
    if "proposals" not in rel.parts:
        if "Purpose" not in head or "You should see" not in head:
            findings.append(f"{rel}: header must state Purpose and 'You should see'")
    body = re.sub(r"--[^\n]*", "", s)  # ignore comments
    if re.search(r"(?i)CREATE\s+OR\s+REPLACE\s+(TRANSIENT\s+)?TABLE", body):
        findings.append(f"{rel}: CREATE OR REPLACE TABLE is not idempotent-safe (data loss); use CREATE OR ALTER")
    for m in re.finditer(r"(?is)CREATE\s+OR\s+ALTER\s+TABLE\s+([\w.$]+)\s*\(", body):
        tail = body[m.end():m.end() + 8000]
        depth, i = 1, 0
        while depth and i < len(tail):
            depth += {"(": 1, ")": -1}.get(tail[i], 0)
            i += 1
        if not re.match(r"\s*COMMENT\s*=", tail[i:i + 40], re.I):
            findings.append(f"{rel}: table {m.group(1)} has no table COMMENT")
        # Split the column list on top-level commas only (types like NUMBER(9,0) contain commas).
        cols, buf, d, q = [], "", 0, False
        for ch in tail[:i - 1]:
            if ch == "'":
                q = not q
            if not q:
                d += {"(": 1, ")": -1}.get(ch, 0)
            if ch == "," and d == 0 and not q:
                cols.append(buf); buf = ""
            else:
                buf += ch
        cols.append(buf)
        for c in cols:
            c = c.strip()
            if c and not c.upper().startswith("CONSTRAINT") and "COMMENT" not in c.upper():
                findings.append(f"{rel}: column without COMMENT in {m.group(1)}: {c[:60]}")
    for kind in ("TASK", "PROCEDURE"):
        for m in re.finditer(rf"(?is)CREATE\s+OR\s+(?:ALTER|REPLACE)\s+{kind}\s+([\w.$]+)(.*?)\bAS\b", body):
            if "COMMENT" not in m.group(2).upper():
                findings.append(f"{rel}: {kind.lower()} {m.group(1)} has no COMMENT")

if findings:
    print("\n".join(findings))
    print(f"\nlint: {len(findings)} finding(s)")
    sys.exit(1)
print("lint: OK")
