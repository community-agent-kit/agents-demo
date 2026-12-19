#!/usr/bin/env bash
# 04: оценка ДИ через ADK одной командой.
# Без флага: обновляет agents-jobs, ставит зависимости, поднимает adk web в фоне, внутри него прогоняет
# оценку: аудиторы — одна на набор, менеджер — по случаю (auditor_broken, auditor_agent — verdict_match; manager_agent — role_order_match),
# печатает итог и роли из трассы good_task/bad_task, открывает браузер на результате good_task (там нажать «Traces»). С --cli — pytest через tools/adk_run.sh.
# Использование: scripts/04-eval.sh [--cli] [--dry-run]
# Модель: JD_EVAL_PROVIDER=anthropic|gemini; без неё — по найденному ключу (ANTHROPIC_API_KEY, затем GOOGLE_API_KEY);
# ключа нет — спросит скрытым вводом. Ключ передаётся только процессу оценки, нигде не сохраняется.
# JD_EVAL_KEEP_OPEN=0 — не ждать Ctrl+C после итога (остановить adk web сразу), 1 — ждать и без терминала.
set -euo pipefail
set -E
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=SCRIPTDIR/common.sh
. "$SCRIPT_DIR/common.sh"
parse_common_args "$@"
CLI=0
for a in ${REST_ARGS[@]+"${REST_ARGS[@]}"}; do
  case "$a" in
    --cli) CLI=1 ;;
    *) fail "неизвестный аргумент: $a" "используйте --cli и/или --dry-run" ;;
  esac
done
# shellcheck disable=SC2034  # STEP_M читает step() из common.sh
if [ "$CLI" -eq 1 ]; then STEP_M=5; else STEP_M=7; fi

step "обновляю ДИ: $JD_DIR ($JD_REF)"
need_tool python3 "поставьте Python 3 (macOS: brew install python; Linux: sudo apt install python3)"
need_tool git "поставьте git"
sync_repo "$JD_REPO_URL" "$JD_DIR" "$JD_REF"

step "виртуальное окружение $JD_DIR/.venv и зависимости eval/requirements.txt (первый раз 2–3 минуты)"
if [ "$DRY_RUN" -eq 1 ]; then
  note "[dry-run] python3 -m venv .venv (если нет); .venv/bin/pip install -q --no-cache-dir -r eval/requirements.txt"
else
  cd "$JD_DIR"
  [ -d .venv ] || python3 -m venv .venv
  .venv/bin/pip install -q --no-cache-dir -r eval/requirements.txt  # повтор безопасен: pip пропускает уже установленное
fi

step "выбираю модель и ключ"
# provider_for_key <ключ>: anthropic для sk-ant-…, иначе gemini
provider_for_key() { case "$1" in sk-ant-*) echo anthropic ;; *) echo gemini ;; esac; }
key_var_for() { case "$1" in anthropic) echo ANTHROPIC_API_KEY ;; gemini) echo GOOGLE_API_KEY ;; esac; }
PROVIDER=$(printf '%s' "${JD_EVAL_PROVIDER:-}" | tr '[:upper:]' '[:lower:]' | tr -d ' ')
case "$PROVIDER" in
  ""|anthropic|gemini) ;;
  *) fail "JD_EVAL_PROVIDER=$PROVIDER" "задайте JD_EVAL_PROVIDER=anthropic или gemini, либо уберите переменную" ;;
esac
EVAL_KEY=""
if [ -z "$PROVIDER" ]; then
  if [ -n "${ANTHROPIC_API_KEY:-}" ]; then PROVIDER=anthropic
  elif [ -n "${GOOGLE_API_KEY:-}" ]; then PROVIDER=gemini
  fi
fi
if [ -n "$PROVIDER" ]; then
  KEYVAR=$(key_var_for "$PROVIDER")
  EVAL_KEY="${!KEYVAR:-}"
fi
if [ "$DRY_RUN" -eq 1 ]; then
  note "[dry-run] модель: ${PROVIDER:-по ключу}; ключ из окружения или скрытым вводом (значение не печатается)"
  PROVIDER=${PROVIDER:-anthropic}
elif [ -z "$EVAL_KEY" ]; then
  [ -t 0 ] || fail "не задан ключ модели${PROVIDER:+ для $PROVIDER}" "задайте в этом терминале ANTHROPIC_API_KEY или GOOGLE_API_KEY (export ...), значение нигде не сохраняйте"
  printf '  вставьте ключ %s и нажмите Enter (ввод не виден): ' "${PROVIDER:-модели (Anthropic sk-ant-… или Gemini)}"
  IFS= read -rs EVAL_KEY; printf '\n'
  [ -n "$EVAL_KEY" ] || fail "ключ не введён" "запустите скрипт снова и вставьте ключ"
  [ -n "$PROVIDER" ] || PROVIDER=$(provider_for_key "$EVAL_KEY")
fi
KEYVAR=$(key_var_for "$PROVIDER")
MODEL="${JD_EVAL_MODEL:-}"
[ -n "$MODEL" ] || case "$PROVIDER" in anthropic) MODEL=claude-haiku-5-5 ;; gemini) MODEL=gemini-3.5-flash ;; esac
case "$PROVIDER" in anthropic) PNAME=Anthropic ;; *) PNAME=Gemini ;; esac
if [ "$PROVIDER" = anthropic ]; then note "модель: $PNAME ($MODEL); другая — JD_EVAL_MODEL=..."
else note "модель: $PNAME ($PROVIDER, $MODEL); другая — JD_EVAL_PROVIDER=anthropic|gemini, JD_EVAL_MODEL=..."; fi

# keep_open: 0 — adk web держим до Ctrl+C (трасса жива); 1 — остановим сразу после браузера
keep_open() { local k="${JD_EVAL_KEEP_OPEN:-}"; [ "$k" = 1 ] || { [ -z "$k" ] && [ -t 0 ]; }; }
warn_trace_lost() {
  keep_open && return 0
  note "внимание: запуск не из терминала${JD_EVAL_KEEP_OPEN:+ (JD_EVAL_KEEP_OPEN=$JD_EVAL_KEEP_OPEN)} — adk web будет остановлен сразу после открытия браузера, и трасса (вкладка Traces) пропадёт"
  note "чтобы трасса осталась: JD_EVAL_KEEP_OPEN=1 scripts/04-eval.sh (adk web работает до Ctrl+C)"
}

if [ "$CLI" -eq 1 ]; then
  step "прогон оценки в терминале: tools/adk_run.sh $PROVIDER (pytest eval/ -v)"
  if [ "$DRY_RUN" -eq 1 ]; then note "[dry-run] (cd $JD_DIR && tools/adk_run.sh $PROVIDER)"
  else
    rc=0
    # ключ — только в окружение дочернего процесса (не в аргументы, не в файлы)
    (cd "$JD_DIR" && export "$KEYVAR=$EVAL_KEY" && tools/adk_run.sh "$PROVIDER") || rc=$?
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
        6) if [ "$PROVIDER" = anthropic ]; then note "лимит запросов (429) или перегрузка модели (529): подождите минуту и запустите снова; при ошибке баланса — пополните баланс ключа"
           else note "квота ключа исчерпана (429): квота бесплатного ключа Gemini дневная — повторите завтра или задайте ANTHROPIC_API_KEY"; fi ;;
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

step "запускаю adk web в фоне на свободном порту и жду ответа"
if [ "$DRY_RUN" -eq 1 ]; then
  note "[dry-run] (cd $JD_DIR/eval && JD_EVAL_PROVIDER=$PROVIDER $KEYVAR=<ключ> ../.venv/bin/adk web --port <порт>) в фоне; ждать ответа до 120 с"
  note "[dry-run] оценка внутри adk web (аудиторы — одна на набор, менеджер — по случаю): auditor_broken и auditor_agent (auditor_jd, verdict_match), manager_agent (manager_jd: good_task, bad_task; role_order_match)"
  note "[dry-run] ждать, пока adk web отдаст агентов auditor_agent, auditor_broken, auditor_v1, manager_agent и их наборы"
  note "[dry-run] после итога: трасса good_task и bad_task из http://127.0.0.1:<порт>/dev/apps/manager_agent/debug/trace/session/<session_id> — число записей и роли"
  python3 -I "$SCRIPT_DIR/eval_report.py" hints
  warn_trace_lost
  open_url "http://127.0.0.1:<порт>/dev-ui/?app=manager_agent&userId=eval&evalResult=manager_jd/good_task/<время>"
  finish "dry-run: adk web не запускался"
fi
PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
BASE="http://127.0.0.1:$PORT"
mkdir -p "$JD_DIR/results/adk"
WEBLOG="$JD_DIR/results/adk/adk-web.log"
cd "$JD_DIR/eval"
# ключ — только в окружение процесса adk web (export внутри подоболочки): не в .env, не в аргументы, не в адрес
( export "JD_EVAL_PROVIDER=$PROVIDER" "JD_EVAL_MODEL=$MODEL" "$KEYVAR=$EVAL_KEY"
  exec ../.venv/bin/adk web --port "$PORT" ) >"$WEBLOG" 2>&1 </dev/null &
APID=$!
# shellcheck disable=SC2317,SC2329  # вызывается через trap
stop_web() { kill "$APID" 2>/dev/null || true; wait "$APID" 2>/dev/null || true; }
trap stop_web EXIT
trap 'exit 130' INT TERM
i=0
until curl -s -o /dev/null "$BASE/list-apps"; do
  i=$((i + 1))
  kill -0 "$APID" 2>/dev/null || { tail -n 20 "$WEBLOG" >&2; fail "adk web завершился при старте" "см. вывод выше и $WEBLOG"; }
  [ "$i" -le 120 ] || fail "adk web не ответил за 120 с" "посмотрите $WEBLOG"
  sleep 1
done
note "adk web: $BASE (pid $APID), журнал: $WEBLOG"

step "жду, пока adk web загрузит агентов и наборы оценки"
python3 -I "$SCRIPT_DIR/eval_report.py" wait "$BASE" || fail "adk web не загрузил агентов или наборы оценки" "посмотрите $WEBLOG и запустите скрипт снова"

step "оценка внутри adk web: аудиторы — одна оценка на набор, менеджер — по случаю (около 2–4 минут)"
RESF="$JD_DIR/results/adk/web-$PROVIDER.json"
rc=0
# разбор и итог — scripts/eval_report.py (тесты без ключа: python3 scripts/tests/test_eval_report.py)
python3 -I -u "$SCRIPT_DIR/eval_report.py" run "$BASE" "$RESF" "$WEBLOG" "$PROVIDER" || rc=$?
case "$rc" in
  0|1) ;;
  5|6|7) fail "оценка остановлена: ошибка ключа или лимита модели $PNAME (см. строку выше)" "сделайте, что сказано в строке «ошибка:» выше, и запустите скрипт снова" ;;
  *) tail -n 15 "$WEBLOG" | python3 -I -c 'import sys; sys.path.insert(0, sys.argv[1]); from eval_report import clean; [print("  " + clean(l, 300)) for l in sys.stdin]' "$SCRIPT_DIR" >&2
     fail "оценка в adk web не прошла (код $rc)" "см. вывод выше и $WEBLOG, запустите скрипт снова" ;;
esac
LINK=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("link",""))' "$RESF" 2>/dev/null || true)

step "браузер"
note "результаты: $RESF"
[ -n "$LINK" ] || fail "не нашёл ссылку на результат manager_agent этого прогона (good_task)" "откройте $BASE/dev-ui/?app=manager_agent → вкладка Eval → набор manager_jd → последний результат; или запустите скрипт снова"
python3 -I "$SCRIPT_DIR/eval_report.py" hints
note "ссылка: $LINK"
warn_trace_lost
open_url "$LINK"
# JD_EVAL_KEEP_OPEN: пусто — ждать, если терминал интерактивный; 1 — ждать всегда; 0 — не ждать
if keep_open; then
  note "adk web работает, пока открыт этот терминал; остановка — Ctrl+C"
  wait "$APID" || true
fi
[ "$rc" -eq 0 ] || { printf 'итог: не всё совпало с ожидаемым (см. строки «итог» выше)\n' >&2; exit 1; }
finish "оценка в adk web завершена, всё совпало с ожидаемым"
