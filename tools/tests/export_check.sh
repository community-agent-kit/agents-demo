#!/usr/bin/env bash
# Offline self-test for tools/export-snapshot.sh (temp repos only, nothing is published).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EXP="$HERE/../export-snapshot.sh"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
mk() { # dir
  mkdir -p "$1"; git -C "$1" init -q
  echo "hello" > "$1/a.txt"; echo x > "$1/egress.log"
  git -C "$1" add -A
  git -C "$1" -c user.name=t -c user.email=t@t.invalid commit -q -m init
}
mk "$W/bad"
printf 'path /Us%sers/x/file\nsee O%sM-1\n' "" "" > "$W/bad/b.txt"
git -C "$W/bad" add -A; git -C "$W/bad" -c user.name=t -c user.email=t@t.invalid commit -q -m more
if "$EXP" "$W/bad" "$W/out-bad" --ref HEAD >"$W/bad.log" 2>&1; then echo "FAIL: dirty repo passed"; exit 1; fi
grep -q 'absolute-home-paths' "$W/bad.log" && grep -q 'tracker-keys' "$W/bad.log" || { echo "FAIL: categories missing"; exit 1; }
[ ! -d "$W/out-bad/bad/.git" ] || { echo "FAIL: commit made for dirty repo"; exit 1; }

mk "$W/good"; mkdir -p "$W/good/d"; echo "USER /home/kit/app" > "$W/good/d/f"; git -C "$W/good" add -A; git -C "$W/good" -c user.name=t -c user.email=t@t.invalid commit -q -m kit
"$EXP" "$W/good" "$W/out-good" --ref HEAD >"$W/good.log" 2>&1 || { cat "$W/good.log"; echo "FAIL: clean repo rejected"; exit 1; }
S="$W/out-good/good"
[ "$(git -C "$S" rev-list --count HEAD)" = 1 ] || { echo "FAIL: commit count"; exit 1; }
[ -z "$(git -C "$S" remote)" ] || { echo "FAIL: remote present"; exit 1; }
[ ! -e "$S/egress.log" ] || { echo "FAIL: exclude not applied"; exit 1; }
if "$EXP" "$W/good" "$W/out-good" --ref HEAD >/dev/null 2>&1; then echo "FAIL: non-empty out-dir accepted"; exit 1; fi
# home-path check: path segment after a variable is fine, absolute paths are reported
mk "$W/seg"; printf 'cp "$src" "$stage/ho%sme/x"\nmkdir -p "$stage/ho%sme/$rel"\n' "" "" > "$W/seg/s.sh"
git -C "$W/seg" add -A; git -C "$W/seg" -c user.name=t -c user.email=t@t.invalid commit -q -m seg
"$EXP" "$W/seg" "$W/out-seg" --ref HEAD >"$W/seg.log" 2>&1 || { cat "$W/seg.log"; echo "FAIL: segment after variable reported"; exit 1; }
for line in '/ho%sme/alice/x' 'p="/Us%sers/bob/x"'; do
  mk "$W/abs"; printf "$line\n" "" > "$W/abs/p.txt"; git -C "$W/abs" add -A; git -C "$W/abs" -c user.name=t -c user.email=t@t.invalid commit -q -m abs
  if "$EXP" "$W/abs" "$W/out-abs" --ref HEAD >"$W/abs.log" 2>&1; then echo "FAIL: absolute home path passed"; exit 1; fi
  grep -q 'absolute-home-paths' "$W/abs.log" || { echo "FAIL: absolute home path category missing"; exit 1; }
  rm -rf "$W/abs" "$W/out-abs"
done
echo "export_check: OK"
