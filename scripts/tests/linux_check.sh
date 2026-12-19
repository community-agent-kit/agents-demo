#!/usr/bin/env bash
# Офлайн-проверка Linux-логики scripts/common.sh (open_url, ensure_docker) и сухих прогонов 01-04.
# Запуск в контейнере Ubuntu (docker внутри не нужен):
#   docker run --rm -v "$PWD":/w:ro -w /w ubuntu:24.04 bash -c 'apt-get update -qq && apt-get install -y -qq git jq python3 >/dev/null && bash scripts/tests/linux_check.sh'
# На macOS часть проверок пропускается (они имитируют Linux через IS_MAC=0 только в контейнере).
set -u
cd "$(dirname "$0")/../.."
ROOT=$PWD
PASS=0; FAILS=0
ok() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
bad() { FAILS=$((FAILS + 1)); printf 'FAIL %s\n' "$1"; }
check() { # check <имя> <условие: код 0 = успех>
  local n="$1"; shift
  if "$@"; then ok "$n"; else bad "$n"; fi
}

for f in scripts/*.sh scripts/tests/*.sh; do check "bash -n $f" bash -n "$f"; done

TMPD=$(mktemp -d); trap 'rm -rf "$TMPD"' EXIT
export WS_HOME="$TMPD/ws"

for args in "01-first-run.sh --dry-run" "02-good-task.sh --dry-run" "03-bad-task.sh --dry-run --task 2" "04-eval.sh --dry-run --cli" "04-eval.sh --dry-run"; do
  # shellcheck disable=SC2086
  check "dry-run: $args" bash -c "cd '$ROOT' && scripts/$args >/dev/null 2>&1"
done

# 04: разбор и итог оценки (scripts/eval_report.py) — эталонные тесты без ключа и сети
check "04: python3 scripts/tests/test_eval_report.py" bash -c "cd '$ROOT' && env -u ANTHROPIC_API_KEY -u GOOGLE_API_KEY python3 scripts/tests/test_eval_report.py >/dev/null 2>&1"

# 04: модель печатается; неверный JD_EVAL_PROVIDER — понятная ошибка; ключ не печатается
OUT04=$(cd "$ROOT" && env -u GOOGLE_API_KEY JD_EVAL_PROVIDER=anthropic ANTHROPIC_API_KEY=sk-ant-test-marker scripts/04-eval.sh --dry-run 2>&1)
check "04 dry-run: модель Anthropic напечатана" bash -c 'case "$1" in *"модель: Anthropic"*) true;; *) false;; esac' _ "$OUT04"
check "04 dry-run: ключ не напечатан" bash -c 'case "$1" in *sk-ant-test-marker*) false;; *) true;; esac' _ "$OUT04"
check "04 dry-run: оценка по случаям с метриками в adk web" bash -c 'case "$1" in *verdict_match*role_order_match*) true;; *) false;; esac' _ "$OUT04"
check "04: неверный JD_EVAL_PROVIDER — код 1" bash -c "cd '$ROOT' && ! JD_EVAL_PROVIDER=bogus scripts/04-eval.sh --dry-run >/dev/null 2>&1"

# Функции вызываются в подоболочке; имитируем Linux, даже если запуск на macOS
run_fn() { # run_fn <PATH> <тело>: печатает вывод, код в $RC
  OUT=$(env -i HOME="$TMPD" WS_HOME="$WS_HOME" PATH="$1" "$BASH" -c "source '$ROOT/scripts/common.sh'; IS_MAC=0; DRY_RUN=0; $2" 2>&1); RC=$?
}
BASE="$TMPD/bin-base"; mkdir -p "$BASE"
for t in grep sleep cat nohup; do ln -s "$(command -v $t)" "$BASE/$t"; done

# 1. docker отсутствует
run_fn "$BASE" 'ensure_docker'
check "нет docker: код 1 и ссылка на установку" bash -c '[ "$1" -eq 1 ] && case "$2" in *docs.docker.com/engine/install*) true;; *) false;; esac' _ "$RC" "$OUT"
check "нет docker: не заглушка (не код 3)" test "$RC" -ne 3

# 2. open_url без DISPLAY
run_fn "$BASE" 'unset DISPLAY WAYLAND_DISPLAY; open_url https://example.invalid'
check "open_url без DISPLAY: код 0" test "$RC" -eq 0
check "open_url без DISPLAY: печатает адрес" bash -c 'case "$1" in *"откройте в браузере: https://example.invalid"*) true;; *) false;; esac' _ "$OUT"

# 3. open_url с xdg-open и DISPLAY: вызывается, вывод заглушен
FAKE="$TMPD/bin-xdg"; mkdir -p "$FAKE"; cp -P "$BASE"/* "$FAKE"/
printf '#!/bin/sh\necho "$1" > "%s/xdg.called"\necho NOISE\n' "$TMPD" > "$FAKE/xdg-open"; chmod +x "$FAKE/xdg-open"
run_fn "$FAKE" 'DISPLAY=:0 open_url https://example.invalid; sleep 1'
check "open_url с DISPLAY: xdg-open вызван" grep -q 'https://example.invalid' "$TMPD/xdg.called"
check "open_url с DISPLAY: вывод заглушен, код 0" bash -c '[ "$1" -eq 0 ] && case "$2" in *NOISE*) false;; *) true;; esac' _ "$RC" "$OUT"

# 4. docker есть, info падает
mkdocker() { # mkdocker <каталог> <сообщение>
  mkdir -p "$1"; cp -P "$BASE"/* "$1"/
  printf '#!/bin/sh\necho "%s" >&2\nexit 1\n' "$2" > "$1/docker"; chmod +x "$1/docker"
}
mkdocker "$TMPD/bin-perm" "permission denied while trying to connect to the Docker daemon socket at unix:///var/run/docker.sock"
run_fn "$TMPD/bin-perm" 'ensure_docker'
check "permission denied: подсказка про группу docker, код 1" bash -c '[ "$1" -eq 1 ] && case "$2" in *"usermod -aG docker"*newgrp*) true;; *) false;; esac' _ "$RC" "$OUT"

mkdocker "$TMPD/bin-down" "Cannot connect to the Docker daemon at unix:///var/run/docker.sock. Is the docker daemon running?"
run_fn "$TMPD/bin-down" 'ensure_docker'
check "демон не запущен: подсказка systemctl start docker, код 1" bash -c '[ "$1" -eq 1 ] && case "$2" in *"sudo systemctl start docker"*) true;; *) false;; esac' _ "$RC" "$OUT"

printf '\nитого: %s ok, %s FAIL\n' "$PASS" "$FAILS"
[ "$FAILS" -eq 0 ]
