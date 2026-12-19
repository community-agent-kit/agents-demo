#!/usr/bin/env bash
# Prepare a fresh one-commit snapshot of a repo for a future publication.
# LOCAL ONLY: this script never publishes, pushes, or creates a remote.
# Usage: tools/export-snapshot.sh <repo-dir> <out-dir> [--ref dev] [--dry-run]
# Env:   FORBIDDEN_LIST  file with forbidden strings, one per line (never printed)
#        SNAPSHOT_AUTHOR "Name <email>" (default: agent-kit <noreply@example.invalid>)
set -euo pipefail

# ---- Exclude list (edit here). Globs are matched against paths relative to the snapshot root. ----
EXCLUDE_NAMES=( 'egress.log' 'session.json' )          # file names, any depth
EXCLUDE_DIRS=( '.adk' )                                # directory names, any depth
EXCLUDE_PATHS=( 'results/*/unparsed' 'results/unparsed' ) # directory paths (find -path style, from root)
# tasks/ agent task files: only list explicit paths here, empty by default (conservative).
EXCLUDE_FILES=( )
# ------------------------------------------------------------------------------------------------

# Home-path allowlist (ERE, edit here): matches are ignored if they are exactly this prefix (or paths under it).
HOME_PATH_ALLOW="${HOME_PATH_ALLOW:-/home/kit}"

MAX_BYTES=1048576
# Patterns are assembled at runtime so this file does not trip its own scan.
HOME_RE="/Us""ers/|/ho""me/"
TRACKER_RE="(^|[^A-Za-z0-9_])(O""M|K""IT|O""SS|W""S|J""D)-[0-9]+([^A-Za-z0-9_]|\$)"

die() { echo "error: $*" >&2; exit 2; }

REF=dev; DRY=0; POS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --ref) [ $# -ge 2 ] || die "--ref needs a value"; REF="$2"; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    -h|--help) sed -n '2,6p' "$0"; exit 0 ;;
    *) POS+=("$1"); shift ;;
  esac
done
[ ${#POS[@]} -eq 2 ] || die "usage: $0 <repo-dir> <out-dir> [--ref dev] [--dry-run]"
REPO="${POS[0]}"; OUT="${POS[1]}"
git -C "$REPO" rev-parse --git-dir >/dev/null 2>&1 || die "not a git repo: $REPO"
git -C "$REPO" rev-parse --verify -q "$REF^{commit}" >/dev/null || die "unknown ref: $REF"
if [ -e "$OUT" ] && [ -n "$(ls -A "$OUT" 2>/dev/null)" ]; then die "out-dir exists and is not empty: $OUT"; fi

NAME="$(basename "$(cd "$REPO" && pwd)")"
mkdir -p "$OUT"
SNAP="$(cd "$OUT" && pwd)/$NAME"
mkdir -p "$SNAP"

echo "== 1. archive $NAME@$REF -> $SNAP"
git -C "$REPO" archive "$REF" | tar -x -C "$SNAP"

echo "== 2. excludes"
removed=0
rm_path() { echo "removed: ${1#"$SNAP"/}"; rm -rf "$1"; removed=$((removed+1)); }
for n in "${EXCLUDE_NAMES[@]}"; do
  while IFS= read -r p; do [ -n "$p" ] && rm_path "$p"; done < <(find "$SNAP" -type f -name "$n")
done
for d in "${EXCLUDE_DIRS[@]}"; do
  while IFS= read -r p; do [ -n "$p" ] && rm_path "$p"; done < <(find "$SNAP" -type d -name "$d" -prune)
done
for g in "${EXCLUDE_PATHS[@]}"; do
  while IFS= read -r p; do [ -n "$p" ] && rm_path "$p"; done < <(find "$SNAP" -type d -path "$SNAP/$g" -prune)
done
for f in ${EXCLUDE_FILES[@]+"${EXCLUDE_FILES[@]}"}; do
  [ -e "$SNAP/$f" ] && rm_path "$SNAP/$f"
done
echo "removed total: $removed"

echo "== 3. scan"
FAILS=0
report() { # category, file with "path[:line]" lines
  local n; n=$(wc -l < "$2" | tr -d ' ')
  if [ "$n" -gt 0 ]; then
    FAILS=$((FAILS+1)); echo "FAIL [$1]: $n"; sed 's/^/  /' "$2"
  else echo "ok   [$1]: 0"; fi
}
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT

# gitleaks (report only count and redacted output)
if command -v gitleaks >/dev/null 2>&1; then
  if gitleaks dir --redact --no-banner "$SNAP" >"$T/gl.out" 2>&1; then echo "ok   [gitleaks]: 0"
  else FAILS=$((FAILS+1)); echo "FAIL [gitleaks]:"; sed 's/^/  /' "$T/gl.out" | head -60; fi
else
  FAILS=$((FAILS+1)); echo "FAIL [gitleaks]: gitleaks is not installed"
fi

# grep helper: prints path:line only
scan() { (cd "$SNAP" && grep -rInH "$@" . 2>/dev/null | cut -d: -f1,2 | sed 's|^\./||' | sort -u) || true; }

if [ -n "${FORBIDDEN_LIST:-}" ]; then
  [ -f "$FORBIDDEN_LIST" ] || die "FORBIDDEN_LIST is not a file"
  scan -F -i -f "$FORBIDDEN_LIST" > "$T/forb"; report "forbidden-strings" "$T/forb"
else echo "skip [forbidden-strings]: FORBIDDEN_LIST not set"; fi
# home paths: drop allowlisted prefixes, then report only occurrences at an absolute-path start
# (line start, whitespace, quote, = : ( , ` [); a segment after a variable/identifier is not reported. Text is never printed.
( cd "$SNAP" && grep -rInE "$HOME_RE" . 2>/dev/null \
  | awk -v allow="$HOME_PATH_ALLOW" -v re="$HOME_RE" 'BEGIN { st = "[[:space:]\"\047=:(,`\\[]" } { l=$0; sub(/^[^:]*:[0-9]+:/,"",l); split($0,a,":"); \
      gsub(allow "(/|[^A-Za-z0-9_-]|$)", "", l); off=0; hit=0; \
      while (match(substr(l, off+1), re)) { pos=off+RSTART; \
        if (pos==1 || substr(l,pos-1,1) ~ st) { hit=1; break }; off=pos }; \
      if (hit) print a[1] ":" a[2] }' \
  | sed 's|^\./||' | sort -u ) > "$T/home" || true
report "absolute-home-paths" "$T/home"
scan -E "$TRACKER_RE" > "$T/trk"; report "tracker-keys" "$T/trk"
(cd "$SNAP" && find . -type f -size +"${MAX_BYTES}c" | sed 's|^\./||' | sort) > "$T/big"; report "files>1MB" "$T/big"

if [ "$FAILS" -gt 0 ]; then echo "RESULT: $FAILS category(ies) failed; no commit made. Snapshot dir left at $SNAP"; exit 1; fi
echo "RESULT: scan clean"
if [ "$DRY" -eq 1 ]; then echo "dry-run: stopping before commit"; exit 0; fi

echo "== 4. commit"
AUTH="${SNAPSHOT_AUTHOR:-agent-kit <noreply@example.invalid>}"
AN="${AUTH%% <*}"; AE="${AUTH#*<}"; AE="${AE%>}"
cd "$SNAP"
git init -q
git add -A
GIT_AUTHOR_NAME="$AN" GIT_AUTHOR_EMAIL="$AE" GIT_COMMITTER_NAME="$AN" GIT_COMMITTER_EMAIL="$AE" \
  git -c commit.gpgsign=false commit -q -m "Initial public snapshot"
echo "snapshot: $SNAP"
git log --stat | tail
