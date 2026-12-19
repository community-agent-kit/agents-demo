#!/usr/bin/env bash
# 04: оценка ДИ через ADK. По умолчанию adk web, с --cli - pytest через tools/adk_run.sh.
# Использование: scripts/04-eval.sh [--cli] [--dry-run]
set -euo pipefail
set -E
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
parse_common_args "$@"
CLI=0
for a in ${REST_ARGS[@]+"${REST_ARGS[@]}"}; do
  case "$a" in
    --cli) CLI=1 ;;
    *) fail "неизвестный аргумент: $a" "используйте --cli и/или --dry-run" ;;
  esac
done
STEP_M=5

step "проверяю инструменты и ДИ"
need_tool python3 "поставьте Python 3 (macOS: brew install python; Linux: sudo apt install python3)"
[ "$DRY_RUN" -eq 1 ] || [ -d "$JD_DIR/eval" ] || fail "нет $JD_DIR/eval" "сначала запустите scripts/01-first-run.sh"

step "виртуальное окружение $JD_DIR/.venv и зависимости eval/requirements.txt"
if [ "$DRY_RUN" -eq 1 ]; then
  note "[dry-run] python3 -m venv .venv (если нет); .venv/bin/pip install -q --no-cache-dir -r eval/requirements.txt"
else
  cd "$JD_DIR"
  [ -d .venv ] || python3 -m venv .venv
  .venv/bin/pip install -q --no-cache-dir -r eval/requirements.txt  # повтор безопасен: pip пропускает уже установленное
fi

step "проверяю ключ модели (GOOGLE_API_KEY или ANTHROPIC_API_KEY)"
PROVIDER=""
if [ "$DRY_RUN" -eq 1 ]; then
  note "[dry-run] проверю, что задана GOOGLE_API_KEY или ANTHROPIC_API_KEY (значения не печатаются)"
elif [ -n "${GOOGLE_API_KEY:-}" ]; then PROVIDER=gemini
elif [ -n "${ANTHROPIC_API_KEY:-}" ]; then PROVIDER=anthropic
else fail "не задан ключ модели" "задайте в этом терминале GOOGLE_API_KEY или ANTHROPIC_API_KEY (export ...), значение нигде не сохраняйте"
fi

if [ "$CLI" -eq 1 ]; then
  step "прогон оценки в терминале: tools/adk_run.sh ${PROVIDER:-<режим>} (pytest eval/ -v)"
  if [ "$DRY_RUN" -eq 1 ]; then note "[dry-run] (cd $JD_DIR && tools/adk_run.sh <gemini|anthropic>)"
  else
    rc=0
    (cd "$JD_DIR" && tools/adk_run.sh "$PROVIDER") || rc=$?
    if [ "$rc" -ne 0 ]; then
      # pytest мог выйти рано: «итог pytest» выше пуст. Берём последнюю строку «!…!» или с ошибкой из файла результатов
      # shellcheck disable=SC2012  # нужен самый свежий файл по времени
      OUTF=$(cd "$JD_DIR" && ls -t results/adk/*.txt 2>/dev/null | head -n 1 || true)
      if [ -n "$OUTF" ]; then
        LAST=$(grep -E '^!|(^|[^A-Za-z])(Error|ERROR|FAILED)' "$JD_DIR/$OUTF" | tail -n 1 | tr -d '\000-\010\013-\037\177' | cut -c1-300 || true)
        [ -z "$LAST" ] || note "последняя строка ошибки: $LAST"
      fi
      case "$rc" in
        3) note "не задан ключ модели в окружении: задайте GOOGLE_API_KEY или ANTHROPIC_API_KEY" ;;
        6) note "квота бесплатного ключа Gemini на сегодня исчерпана — задайте ANTHROPIC_API_KEY или JD_EVAL_MODEL, либо повторите завтра" ;;
        7) note "прогон не уложился во время (таймаут): повторите позже или задайте более быструю модель в JD_EVAL_MODEL" ;;
        8) note "модель вернула ошибку: подробности в файле результатов в $JD_DIR/results/adk/" ;;
        *) note "оценка завершилась с кодом $rc, подробности в $JD_DIR/results/adk/" ;;
      esac
      fail "оценка не прошла (код $rc)" "см. подсказку выше и запустите скрипт снова, он безопасен для повтора"
    fi
  fi
  step "итог"
  finish "оценка в терминале прошла, вывод в $JD_DIR/results/adk/"
fi

step "ищу свободный порт"
PORT=""
if [ "$DRY_RUN" -eq 1 ]; then note "[dry-run] python3: bind на порт 0"
else
  PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
  note "порт $PORT"
fi

step "запускаю adk web (из eval/, по eval/WEB.md) и открываю браузер; остановка - Ctrl+C"
if [ "$DRY_RUN" -eq 1 ]; then
  note "[dry-run] (cd $JD_DIR/eval && JD_EVAL_PROVIDER=<режим> ../.venv/bin/adk web --port <порт>) в фоне; ждать порт до 60 с; открыть http://127.0.0.1:<порт>"
  open_url "http://127.0.0.1:<порт>"
  finish "dry-run: adk web не запускался"
fi
cd "$JD_DIR/eval"
JD_EVAL_PROVIDER="$PROVIDER" ../.venv/bin/adk web --port "$PORT" &
APID=$!
trap 'kill "$APID" 2>/dev/null || true' EXIT INT TERM
i=0
until curl -s -o /dev/null "http://127.0.0.1:$PORT/"; do
  i=$((i + 1))
  [ "$i" -le 60 ] || fail "adk web не ответил за 60 с" "посмотрите вывод выше"
  sleep 1
done
open_url "http://127.0.0.1:$PORT"
note "вкладка Evals, набор auditor_jd, метрика verdict_match"
wait "$APID" || true
finish "adk web остановлен"
