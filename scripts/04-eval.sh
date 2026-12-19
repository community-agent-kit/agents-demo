#!/usr/bin/env bash
# 04: оценка ДИ через ADK одной командой.
# Без флага: обновляет agents-jobs, ставит зависимости, поднимает adk web в фоне, внутри него прогоняет
# оценку по случаям (auditor_broken, auditor_agent — verdict_match; manager_agent — role_order_match),
# печатает итог и открывает браузер на результате good_task с вкладкой Trace. С --cli — pytest через tools/adk_run.sh.
# Использование: scripts/04-eval.sh [--cli] [--dry-run]
# Модель: JD_EVAL_PROVIDER=anthropic|gemini; без неё — по найденному ключу (ANTHROPIC_API_KEY, затем GOOGLE_API_KEY);
# ключа нет — спросит скрытым вводом. Ключ передаётся только процессу оценки, нигде не сохраняется.
# JD_EVAL_KEEP_OPEN=0 — не ждать Ctrl+C после итога (остановить adk web сразу), 1 — ждать и без терминала.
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
# shellcheck disable=SC2034  # STEP_M читает step() из common.sh
if [ "$CLI" -eq 1 ]; then STEP_M=5; else STEP_M=6; fi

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
note "модель: $PNAME ($PROVIDER, $MODEL); другая — JD_EVAL_PROVIDER=anthropic|gemini, JD_EVAL_MODEL=..."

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
        6) note "квота ключа исчерпана (429): для Gemini — повторите завтра или задайте ANTHROPIC_API_KEY; для Anthropic — пополните баланс или подождите минуту" ;;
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
  note "[dry-run] оценка внутри adk web по случаям: auditor_broken и auditor_agent (auditor_jd, verdict_match), manager_agent (manager_jd: good_task, bad_task; role_order_match)"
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
# shellcheck disable=SC2317  # вызывается через trap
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

step "оценка внутри adk web по случаям, по одному (около 2–4 минут)"
RESF="$JD_DIR/results/adk/web-$PROVIDER.json"
rc=0
"$JD_DIR/.venv/bin/python" -I -u - "$BASE" "$RESF" "$WEBLOG" <<'PY' || rc=$?
"""Оценка внутри запущенного adk web: POST /dev/apps/{app}/eval-sets/{set}/run по одному случаю."""
import json, sys, urllib.error, urllib.request

BASE, RESF, WEBLOG = sys.argv[1:4]
RED, GREEN, BOLD, OFF = ("\033[31m", "\033[32m", "\033[1m", "\033[0m") if sys.stdout.isatty() else ("",) * 4
PLAN = [  # агент, набор, метрика, порог
    ("auditor_broken", "auditor_jd", "verdict_match", 0.66),
    ("auditor_agent", "auditor_jd", "verdict_match", 0.66),
    ("manager_agent", "manager_jd", "role_order_match", 1.0),
]
QUOTA = ("429", "quota", "rate limit", "rate_limit", "resource_exhausted", "credit balance", "overloaded")


def call(method, path, body=None, timeout=900):
  data = None if body is None else json.dumps(body).encode()
  req = urllib.request.Request(BASE + path, data=data, method=method, headers={"Content-Type": "application/json"})
  with urllib.request.urlopen(req, timeout=timeout) as r:
    return json.loads(r.read() or b"null")


def quota_hit(text):
  t = (text or "").lower()
  return any(q in t for q in QUOTA)


def tool_names(inv):
  data = (inv or {}).get("intermediateData") or (inv or {}).get("intermediate_data") or {}
  uses = data.get("toolUses") or data.get("tool_uses")
  if uses is not None:
    return [u.get("name") for u in uses]
  names = []
  for ev in data.get("invocationEvents") or data.get("invocation_events") or []:
    for part in ((ev.get("content") or {}).get("parts") or []):
      fc = part.get("functionCall") or part.get("function_call")
      if fc:
        names.append(fc.get("name"))
  return names


def g(d, *keys):
  for k in keys:
    if isinstance(d, dict) and k in d:
      return d[k]
  return None


summary = {"runs": []}
bad = 0
for app, eset, metric, thr in PLAN:
  # список случаев набора
  try:
    ids = call("GET", f"/dev/apps/{app}/eval_sets/{eset}/evals", timeout=60)
  except urllib.error.HTTPError as e:
    print(f"ошибка: набор {app}/{eset} не найден ({e.code})"); sys.exit(4)
  print(f"{BOLD}{app}{OFF} — набор {eset}, метрика {metric}")
  passed = 0
  for cid in ids:
    try:
      res = call("POST", f"/dev/apps/{app}/eval-sets/{eset}/run",
                 {"eval_case_ids": [cid], "eval_metrics": [{"metric_name": metric, "threshold": thr}]})
    except urllib.error.HTTPError as e:
      body = e.read().decode("utf-8", "replace")
      log = open(WEBLOG, encoding="utf-8", errors="replace").read()[-20000:]
      if quota_hit(body) or quota_hit(log):
        print(f"ошибка: квота модели исчерпана или модель перегружена (429/529) на {app}/{cid}.")
        sys.exit(6)
      print(f"ошибка: {app}/{cid}: HTTP {e.code}: {body[:300]}"); sys.exit(8)
    r = (res.get("run_eval_results") or res.get("runEvalResults") or [None])[0]
    if r is None:
      print(f"ошибка: {app}/{cid}: пустой ответ оценки"); sys.exit(8)
    status = g(r, "final_eval_status", "finalEvalStatus")
    ok = status in (1, "PASSED", "EvalStatus.PASSED")
    score = None
    for m in g(r, "overall_eval_metric_results", "overallEvalMetricResults") or []:
      if g(m, "metric_name", "metricName") == metric:
        score = g(m, "score")
    roles = []
    for per in g(r, "eval_metric_result_per_invocation", "evalMetricResultPerInvocation") or []:
      roles += tool_names(g(per, "actual_invocation", "actualInvocation"))
    passed += ok
    mark = f"{GREEN}PASS{OFF}" if ok else f"{RED}FAIL{OFF}"
    extra = f"  роли: {' → '.join(roles) if roles else '(ролей не вызвал)'}" if app == "manager_agent" else ""
    sc = "—" if score is None else f"{score:.2f}"
    print(f"  {mark} {cid:<20} {metric} {sc}{extra}")
    summary["runs"].append({"app": app, "set": eset, "case": cid, "metric": metric, "score": score, "passed": bool(ok),
                            "roles": roles, "session_id": g(r, "session_id", "sessionId"), "user_id": g(r, "user_id", "userId")})
  total = len(ids)
  colour = GREEN if passed == total else RED
  print(f"  итог {app}: {colour}{passed}/{total} PASS{OFF}")
  summary.setdefault("totals", {})[app] = [passed, total]

# ссылка на результат good_task менеджера: ?app=…&userId=…&evalResult=<набор>/<случай>/<время>
res_ids = call("GET", "/dev/apps/manager_agent/eval-results", timeout=60)
res_ids = res_ids if isinstance(res_ids, list) else (g(res_ids, "eval_result_ids", "evalResultIds") or [])
link = ""
good = next((x for x in summary["runs"] if x["app"] == "manager_agent" and x["case"] == "good_task"), None)
for rid in sorted(res_ids, reverse=True):
  er = call("GET", f"/dev/apps/manager_agent/eval-results/{rid}", timeout=60)
  for c in er.get("evalCaseResults") or er.get("eval_case_results") or []:
    if good and (c.get("sessionId") or c.get("session_id")) == good["session_id"]:
      ts = rid[len("manager_agent_manager_jd_"):]
      link = f"{BASE}/dev-ui/?app=manager_agent&userId={good['user_id']}&evalResult=manager_jd/good_task/{ts}"
      break
  if link:
    break
if good:
  spans = call("GET", f"/dev/apps/manager_agent/debug/trace/session/{good['session_id']}", timeout=60)
  summary["good_task_trace_spans"] = len(spans or [])
summary["link"] = link
json.dump(summary, open(RESF, "w", encoding="utf-8"), ensure_ascii=False, indent=1)
print(link)
t = summary["totals"]
want = t["auditor_broken"][0] < t["auditor_broken"][1] and t["auditor_agent"][0] == t["auditor_agent"][1] \
    and t["manager_agent"][0] == t["manager_agent"][1]
sys.exit(0 if want else 1)
PY
LINK=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("link",""))' "$RESF" 2>/dev/null || true)
case "$rc" in
  0|1) ;;
  6) fail "квота ключа $PNAME исчерпана или модель перегружена (429/529)" "Gemini: квота бесплатного ключа дневная — повторите завтра или задайте ANTHROPIC_API_KEY с JD_EVAL_PROVIDER=anthropic; Anthropic: проверьте баланс ключа или подождите минуту и запустите снова" ;;
  *) tail -n 15 "$WEBLOG" >&2; fail "оценка в adk web не прошла (код $rc)" "см. вывод выше и $WEBLOG, запустите скрипт снова" ;;
esac

step "итог и браузер"
note "ожидается: auditor_broken — красное (есть FAIL), auditor_agent — зелёное (все PASS), manager_agent — PASS у good_task и bad_task"
note "результаты: $RESF"
if [ "$rc" -eq 0 ]; then note "итог совпал с ожидаемым"; else note "итог не совпал с ожидаемым — см. строки выше"; fi
if [ -n "$LINK" ]; then
  note "результат good_task с вкладкой Trace: $LINK"
  open_url "$LINK"
else
  open_url "$BASE/dev-ui/?app=manager_agent"
fi
KEEP="${JD_EVAL_KEEP_OPEN:-}"  # пусто — ждать, если терминал интерактивный; 1 — ждать всегда; 0 — не ждать
if [ "$KEEP" = 1 ] || { [ -z "$KEEP" ] && [ -t 0 ]; }; then
  note "adk web работает, пока открыт этот терминал; остановка — Ctrl+C"
  wait "$APID" || true
fi
finish "оценка в adk web завершена"
