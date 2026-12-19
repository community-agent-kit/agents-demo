#!/usr/bin/env python3
"""Разбор результатов оценки ADK и печать итога для scripts/04-eval.sh.

Разбор и печать — чистые функции (тестируются без ключа и сети: scripts/tests/test_eval_report.py).
Подкоманды (вызывает 04-eval.sh):
  wait <BASE>                                 — ждать, пока adk web отдаёт все агенты и их наборы
  run  <BASE> <RESF> <WEBLOG> <PROVIDER>      — оценка по случаям, итог, ссылка в RESF; код 0 — всё как ожидалось
Только стандартная библиотека Python. Ключ модели сюда не передаётся и не печатается.
"""
from __future__ import annotations

import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

# агент, набор, метрика, порог (порядок прогона)
PLAN = [
    ("auditor_broken", "auditor_jd", "verdict_match", 0.66),
    ("auditor_agent", "auditor_jd", "verdict_match", 0.66),
    ("manager_agent", "manager_jd", "role_order_match", 1.0),
]
# что должен отдавать adk web до прогона и до браузера: агент → набор
REQUIRED = {"auditor_agent": "auditor_jd", "auditor_broken": "auditor_jd", "auditor_v1": "auditor_jd",
            "manager_agent": "manager_jd"}

OK, WRONG, FAULT = "верно", "ошибка", "сбой модели"
LINE_MAX = 200

# ---------- очистка текста модели ----------
_ANSI = re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)?|\x1b[@-_]?")
_CTRL = re.compile(r"[\x00-\x08\x0b-\x1f\x7f-\x9f]")


def clean(text, limit: int | None = None) -> str:
  """Единая очистка всего текста от модели перед печатью: без ANSI (\\x1b[…) и управляющих символов, в одну строку."""
  s = "" if text is None else str(text)
  s = _ANSI.sub("", s)
  s = s.replace("\t", " ").replace("\r", " ").replace("\n", " ")
  s = _CTRL.sub("", s)
  s = re.sub(r" {2,}", " ", s).strip()
  if limit is not None and len(s) > limit:
    s = s[: limit - 1].rstrip() + "…"
  return s


# ---------- разбор ответа ----------
_VERDICT = re.compile(r"^(?i:ВЕРДИКТ)\s*[:—–-]\s*(ПРИНЯТЬ|ВЕРНУТЬ)\b")
_FENCE = re.compile(r"^```[A-Za-z]*$")


def _strip_md(line: str) -> str:
  return line.strip().lstrip("#> ").replace("**", "").replace("`", "").strip()


def g(d, *keys):
  """Значение по первому найденному ключу (snake_case или camelCase)."""
  for k in keys:
    if isinstance(d, dict) and k in d:
      return d[k]
  return None


def response_text(inv) -> str:
  """Текст ответа из invocation (без «мыслей» модели)."""
  fr = g(inv or {}, "final_response", "finalResponse") or {}
  parts = g(fr, "parts") or []
  return "\n".join(p.get("text") or "" for p in parts if isinstance(p, dict) and p.get("text") and not p.get("thought"))


def verdict_line(text: str):
  """(вердикт, строка вердикта) из первой содержательной строки; иначе (None, первая содержательная строка)."""
  first = ""
  for raw in (text or "").splitlines():
    if _FENCE.match(raw.strip()):
      continue
    c = _strip_md(raw)
    if not c:
      continue
    m = _VERDICT.match(c)
    if m:
      return m.group(1), c
    if raw.strip().startswith("#"):
      continue
    first = first or c
    return None, first
  return None, first


def answer_line(text: str) -> str:
  """Одна строка ответа для печати: строка вердикта; если в ней нет причины — плюс первая содержательная строка ниже."""
  v, line = verdict_line(text)
  if v and not re.search(r"\s[—–-]\s", line):
    lines = [_strip_md(x) for x in (text or "").splitlines()]
    rest = [x for x in lines if x and not _FENCE.match(x) and x != line and not _VERDICT.match(x)]
    rest = [x for x in rest if x.lower() not in ("аудитор", "основание", "обоснование")]
    if rest:
      line = f"{line} | {rest[0].lstrip('- ').strip()}"
  return clean(line, LINE_MAX)


def tool_names(inv) -> list:
  data = g(inv or {}, "intermediate_data", "intermediateData") or {}
  uses = g(data, "tool_uses", "toolUses")
  if uses is not None:
    return [u.get("name") for u in uses]
  names = []
  for ev in g(data, "invocation_events", "invocationEvents") or []:
    for part in ((ev.get("content") or {}).get("parts") or []):
      fc = part.get("function_call") or part.get("functionCall")
      if fc:
        names.append(fc.get("name"))
  return names


def role_answer(inv, role: str = "auditor") -> str:
  """Текст последнего ответа роли-инструмента (function_response) внутри invocation; нет — пустая строка."""
  data = g(inv or {}, "intermediate_data", "intermediateData") or {}
  text = ""
  for ev in g(data, "invocation_events", "invocationEvents") or []:
    for part in ((ev.get("content") or {}).get("parts") or []):
      fr = part.get("function_response") or part.get("functionResponse")
      if fr and fr.get("name") == role:
        resp = fr.get("response")
        text = str(resp.get("result", "")) if isinstance(resp, dict) else str(resp or "")
  return text


def model_error(inv) -> str:
  """Ошибка модели внутри событий случая (error_code/error_message), если есть."""
  data = g(inv or {}, "intermediate_data", "intermediateData") or {}
  for ev in g(data, "invocation_events", "invocationEvents") or []:
    code = g(ev, "error_code", "errorCode")
    msg = g(ev, "error_message", "errorMessage")
    if code or msg:
      return clean(f"{code or ''} {msg or ''}", LINE_MAX)
  return ""


def _passed(status) -> bool:
  return status in (1, "PASSED", "EvalStatus.PASSED")


def classify_case(app: str, case_id: str, r: dict) -> dict:
  """Один результат run_eval → {case, outcome: верно|ошибка|сбой модели, expected, got, line, roles, …}."""
  pers = g(r, "eval_metric_result_per_invocation", "evalMetricResultPerInvocation") or []
  act = g(pers[0], "actual_invocation", "actualInvocation") if pers else None
  exp = g(pers[0], "expected_invocation", "expectedInvocation") if pers else None
  a_text, e_text = response_text(act), response_text(exp)
  got, _ = verdict_line(a_text)
  expected, e_line = verdict_line(e_text)
  err = model_error(act)
  roles = [x for x in tool_names(act) if x]
  out = {"app": app, "case": case_id, "expected": expected, "got": got, "expected_line": clean(e_line, LINE_MAX),
         "line": answer_line(a_text) if a_text else "", "roles": roles, "expected_roles": [x for x in tool_names(exp) if x],
         "error": err, "metric_passed": _passed(g(r, "final_eval_status", "finalEvalStatus")),
         "session_id": g(r, "session_id", "sessionId"), "user_id": g(r, "user_id", "userId")}
  if app == "manager_agent":
    # вердикт менеджерской цепочки — ответ роли auditor, а не пересказ менеджера; верно = путь И вердикт как ожидалось
    aud = role_answer(act)
    got, _ = verdict_line(aud)
    out["got"] = got
    out["line"] = answer_line(aud) if aud else (answer_line(a_text) if a_text else "")
    out["path_ok"] = out["metric_passed"]
    if err or (not a_text.strip() and not roles):
      out["outcome"] = FAULT
    elif aud and got is None:
      out["outcome"] = FAULT
    else:
      out["outcome"] = OK if (out["path_ok"] and got == expected) else WRONG
  else:
    if err or got is None:
      out["outcome"] = FAULT
    else:
      out["outcome"] = OK if got == expected else WRONG
  return out


# ---------- ошибки HTTP / модели ----------
def classify_error(text: str, status: int | None, provider: str):
  """(код выхода, сообщение) для ошибки прогона. 401 — ключ, 429 — лимит, 529 — перегрузка."""
  t = (text or "").lower()
  anth = provider == "anthropic"
  def has(code):
    return status == code or re.search(rf"(?<![\d.]){code}(?![\d.])", t) is not None

  if has(401) or "authentication_error" in t or "invalid x-api-key" in t or "api key not valid" in t:
    return 5, "ключ модели не принят (401): ключ неверный или отозван. Проверьте ключ и задайте его заново в этом терминале"
  if has(529) or "overloaded" in t:
    return 6, "модель перегружена (529): это на стороне провайдера, подождите 1–2 минуты и запустите снова"
  if has(429) or "rate_limit" in t or "rate limit" in t or "quota" in t or "resource_exhausted" in t:
    if anth:
      return 7, "слишком много запросов (429): лимит ключа Anthropic, подождите минуту и запустите снова"
    return 7, "квота ключа исчерпана (429): квота бесплатного ключа Gemini дневная — повторите завтра или задайте ANTHROPIC_API_KEY"
  if "credit balance" in t:
    return 7, "на ключе закончился баланс: пополните баланс и запустите снова"
  return 8, "модель или adk web вернули ошибку"


# ---------- итог ----------
class Paint:
  def __init__(self, on: bool):
    self.on = on

  def __call__(self, code: str, s: str) -> str:
    return f"\033[{code}m{s}\033[0m" if self.on else s

  red = lambda self, s: self("31", s)  # noqa: E731
  green = lambda self, s: self("32", s)  # noqa: E731
  yellow = lambda self, s: self("33", s)  # noqa: E731
  bold = lambda self, s: self("1", s)  # noqa: E731


def color_enabled(stream=None, env=None) -> bool:
  env = os.environ if env is None else env
  stream = sys.stdout if stream is None else stream
  if env.get("NO_COLOR", "") != "":
    return False
  return bool(getattr(stream, "isatty", lambda: False)())


def _path(roles) -> str:
  return " → ".join(roles) if roles else "(ролей не вызвал)"


def _word(v) -> str:
  return {"ПРИНЯТЬ": "принять", "ВЕРНУТЬ": "вернуть"}.get(v or "", "нет вердикта")


def case_lines(c: dict, p: Paint) -> list:
  """Строки по одному случаю."""
  app, o = c["app"], c["outcome"]
  if app == "auditor_broken":  # для испорченной ДИ ошибка — это то, что оценка должна поймать
    mark = {OK: OK, WRONG: p.green("ошибка (поймана)"), FAULT: p.yellow(FAULT)}[o]
  else:
    mark = {OK: p.green(OK), WRONG: p.red(WRONG), FAULT: p.yellow(FAULT)}[o]
  lines = [f"  {mark:<18} {c['case']}"]
  if app == "manager_agent":
    lines[0] += f": путь {_path(c['roles'])}; вердикт: {_word(c['got'])}"
    if o == WRONG and not c.get("path_ok"):
      lines.append(f"      ожидался путь {_path(c['expected_roles'])}, получен {_path(c['roles'])}")
    if o == WRONG and c["got"] != c["expected"]:
      lines.append(f"      ожидался вердикт {c['expected']}, получен {c['got'] or 'нет вердикта'}")
  elif o == WRONG:
    lines.append(f"      ожидался вердикт {c['expected']}, получен {c['got']}")
    if c["expected_line"]:
      lines.append(f"      эталон: {c['expected_line']}")
  if o == FAULT:
    why = c["error"] or ("пустой ответ" if not c["line"] else "в ответе нет строки «ВЕРДИКТ: ПРИНЯТЬ|ВЕРНУТЬ»")
    lines.append(f"      {why}; не засчитывается ни как верно, ни как пойманная ошибка")
  if c["line"] and (o != OK or app == "auditor_broken"):
    lines.append(f"      ответ аудитора: {c['line']}")
  return lines


def summarize(cases: list, p: Paint):
  """(строки итога, всё совпало с ожидаемым)."""
  by = {a: [c for c in cases if c["app"] == a] for a, *_ in PLAN}
  ok = True
  out = [p.bold("итог:")]
  br = by["auditor_broken"]
  if br:
    n = sum(c["outcome"] == WRONG for c in br)
    faults = [c["case"] for c in br if c["outcome"] == FAULT]
    s = f"испорченная ДИ: оценка поймала {n} ошибок из {len(br)}"
    if n == 0:
      ok = False
      out.append("  " + p.yellow(s + " — внимание: испорченная ДИ прошла все случаи, оценка её не поймала"))
    else:
      out.append("  " + p.green(s))
    if faults:
      ok = False
      out.append("  " + p.yellow(f"  сбой модели (не засчитан): {', '.join(faults)}"))
  else:
    ok = False
  ag = by["auditor_agent"]
  if ag:
    k = sum(c["outcome"] == OK for c in ag)
    s = f"рабочая ДИ: верно {k} из {len(ag)}"
    if k < len(ag):
      ok = False
      bad = ", ".join(f"{c['case']} ({c['outcome']})" for c in ag if c["outcome"] != OK)
      out.append("  " + p.red(f"{s}; не верно: {bad}"))
    else:
      out.append("  " + p.green(s))
  else:
    ok = False
  mg = {c["case"]: c for c in by["manager_agent"]}
  for case in ("good_task", "bad_task"):
    c = mg.get(case)
    if not c:
      ok = False
      out.append("  " + p.red(f"менеджер {case}: результата нет"))
      continue
    s = f"менеджер {case}: путь {_path(c['roles'])}; вердикт: {_word(c['got'])} — {c['outcome']}"
    if c["outcome"] == OK:
      out.append("  " + p.green(s))
    else:
      ok = False
      out.append("  " + (p.yellow(s) if c["outcome"] == FAULT else p.red(s)))
  out.append("  " + (p.green("всё совпало с ожидаемым") if ok else p.red("итог не совпал с ожидаемым — см. строки выше")))
  return out, ok


HINTS = [
    "в браузере открыт результат good_task этого прогона: нажмите «Traces» над чатом (один раз, браузер запомнит) — дерево вызовов ролей",
    "трасса видна только для результатов этого запуска и только пока открыт этот терминал (adk web хранит её в памяти)",
    "старые результаты во вкладке Evals и любые результаты после перезапуска трассу не показывают — только сообщение с задачей",
]

# ---------- трасса (вкладка Traces) ----------
ROLES = ("analyst", "executor", "reviewer", "auditor")
TRACE_CASES = ("good_task", "bad_task")


def trace_roles(spans) -> list:
  """Роли по порядку начала из спанов «execute_tool <роль>» трассы adk web."""
  found = []
  for i, sp in enumerate(spans if isinstance(spans, list) else []):
    if not isinstance(sp, dict):
      continue
    name = str(sp.get("name") or "")
    m = re.fullmatch(r"execute_tool (\w+)", name.strip())
    if m and m.group(1) in ROLES:
      t = g(sp, "start_time", "startTime")
      found.append((t if isinstance(t, (int, float)) else float("inf"), i, m.group(1)))
  return [r for *_, r in sorted(found)]


def trace_line(case: str, spans, p) -> str:
  """Одна строка о трассе случая: число записей и роли; ролей нет или трасса не получена — жёлтое предупреждение."""
  if spans is None:
    return "  " + p.yellow(f"трасса {case}: adk web не отдал трассу — во вкладке Traces ролей не будет")
  n = len(spans) if isinstance(spans, list) else 0
  roles = trace_roles(spans)
  if roles:
    return "  " + p.green(f"трасса {case}: записей {n}; роли: {' → '.join(roles)}")
  return "  " + p.yellow(f"трасса {case}: записей {n}, вызовов ролей нет — во вкладке Traces будет только сообщение с задачей")


def fetch_trace(base, session_id):
  """Спаны сессии из памяти adk web; None — не удалось получить."""
  if not session_id:
    return None
  try:
    r = _call(base, "GET", f"/dev/apps/manager_agent/debug/trace/session/{urllib.parse.quote(str(session_id), safe='')}", timeout=60)
  except (urllib.error.URLError, OSError, ValueError):
    return None
  return r if isinstance(r, list) else None


def trace_report(base, cases, p, out) -> dict:
  """Печатает строку трассы для good_task и bad_task менеджера; итог (код выхода) не меняет."""
  mg = {c["case"]: c for c in cases if c["app"] == "manager_agent"}
  res = {}
  for case in TRACE_CASES:
    c = mg.get(case)
    spans = fetch_trace(base, c.get("session_id")) if c else None
    print(trace_line(case, spans, p), file=out)
    res[case] = {"records": len(spans) if isinstance(spans, list) else None, "roles": trace_roles(spans or [])}
  return res


# ---------- сеть (adk web) ----------
def _call(base, method, path, body=None, timeout=900):
  data = None if body is None else json.dumps(body).encode()
  req = urllib.request.Request(base + path, data=data, method=method, headers={"Content-Type": "application/json"})
  with urllib.request.urlopen(req, timeout=timeout) as r:
    return json.loads(r.read() or b"null")


def missing_parts(apps, sets_by_app) -> list:
  """Чего ещё нет: агенты из REQUIRED не в списке или без своего набора."""
  miss = []
  for app, eset in REQUIRED.items():
    if app not in (apps or []):
      miss.append(app)
    elif eset not in (sets_by_app.get(app) or []):
      miss.append(f"{app}/{eset}")
  return miss


def cmd_wait(base, timeout=180, out=sys.stdout) -> int:
  t0 = time.time()
  tty = getattr(out, "isatty", lambda: False)()
  miss = list(REQUIRED)
  while time.time() - t0 < timeout:
    try:
      apps = _call(base, "GET", "/list-apps", timeout=10)
      sets = {}
      for app in REQUIRED:
        if app in apps:
          try:
            sets[app] = _call(base, "GET", f"/dev/apps/{app}/eval_sets", timeout=30)
          except (urllib.error.URLError, OSError, ValueError):
            pass
      miss = missing_parts(apps, sets)
    except (urllib.error.URLError, OSError, ValueError):
      pass
    ready = len(REQUIRED) - len(miss)
    status = f"  загрузка adk web: готово {ready} из {len(REQUIRED)} агентов с наборами ({int(time.time() - t0)} с)"
    if tty:
      out.write("\r" + status + "   ")
    if not miss:
      out.write(("\r" if tty else "") + status + "\n")
      out.flush()
      return 0
    out.flush()
    time.sleep(1)
  out.write(("\n" if tty else "") + f"ошибка: adk web не отдал за {timeout} с: {', '.join(miss)}\n")
  return 4


def cmd_run(base, resf, weblog, provider, out=sys.stdout) -> int:
  p = Paint(color_enabled(out))
  cases = []
  for app, eset, metric, thr in PLAN:
    try:
      ids = _call(base, "GET", f"/dev/apps/{app}/eval_sets/{eset}/evals", timeout=60)
    except urllib.error.HTTPError as e:
      print(f"ошибка: набор {app}/{eset} не найден (HTTP {e.code})", file=out)
      return 4
    title = {"auditor_broken": "испорченная ДИ", "auditor_agent": "рабочая ДИ", "manager_agent": "менеджер"}[app]
    print(p.bold(f"{app}") + f" — {title}, набор {eset}", file=out)
    for cid in ids:
      try:
        res = _call(base, "POST", f"/dev/apps/{app}/eval-sets/{eset}/run",
                    {"eval_case_ids": [cid], "eval_metrics": [{"metric_name": metric, "threshold": thr}]})
      except urllib.error.HTTPError as e:
        body = e.read().decode("utf-8", "replace")
        e.close()
        try:
          with open(weblog, encoding="utf-8", errors="replace") as f:
            log = f.read()[-20000:]
        except OSError:
          log = ""
        code, msg = classify_error(body + "\n" + log, e.code, provider)
        print(f"ошибка: {app}/{cid}: {msg}", file=out)
        if code == 8:
          print(f"  ответ adk web (HTTP {e.code}): {clean(body, LINE_MAX)}", file=out)
        return code
      r = (g(res, "run_eval_results", "runEvalResults") or [None])[0]
      if r is None:
        print(f"ошибка: {app}/{cid}: пустой ответ оценки", file=out)
        return 8
      c = classify_case(app, cid, r)
      cases.append(c)
      for line in case_lines(c, p):
        print(line, file=out)
  lines, ok = summarize(cases, p)
  for line in lines:
    print(line, file=out)
  link = find_link(base, cases)
  # трасса — до открытия браузера; пустая трасса не меняет итог (оценка сделана), только жёлтое предупреждение
  trace = trace_report(base, cases, p, out)
  with open(resf, "w", encoding="utf-8") as f:
    json.dump({"cases": cases, "ok": ok, "link": link, "trace": trace}, f, ensure_ascii=False, indent=1)
  return 0 if ok else 1


def result_link(base: str, rid: str, user_id: str, case: str = "good_task") -> str:
  ts = rid[len("manager_agent_manager_jd_"):]
  return f"{base}/dev-ui/?app=manager_agent&userId={user_id}&evalResult=manager_jd/{case}/{ts}"


def find_link(base, cases) -> str:
  """Ссылка на результат good_task менеджера именно этого прогона (по session_id); нет — пустая строка."""
  good = next((c for c in cases if c["app"] == "manager_agent" and c["case"] == "good_task"), None)
  if not good or not good.get("session_id"):
    return ""
  try:
    rids = _call(base, "GET", "/dev/apps/manager_agent/eval-results", timeout=60)
    rids = rids if isinstance(rids, list) else (g(rids, "eval_result_ids", "evalResultIds") or [])
    for rid in sorted(rids, reverse=True):
      er = _call(base, "GET", f"/dev/apps/manager_agent/eval-results/{rid}", timeout=60)
      for c in g(er, "eval_case_results", "evalCaseResults") or []:
        if g(c, "session_id", "sessionId") == good["session_id"]:
          return result_link(base, rid, good.get("user_id") or "eval")
  except (urllib.error.URLError, OSError, ValueError):
    return ""
  return ""


def main(argv) -> int:
  if len(argv) >= 2 and argv[0] == "wait":
    return cmd_wait(argv[1])
  if len(argv) >= 5 and argv[0] == "run":
    return cmd_run(*argv[1:5])
  if argv and argv[0] == "hints":
    print("\n".join("  " + h for h in HINTS))
    return 0
  print("использование: eval_report.py wait <BASE> | run <BASE> <RESF> <WEBLOG> <PROVIDER> | hints", file=sys.stderr)
  return 2


if __name__ == "__main__":
  sys.exit(main(sys.argv[1:]))
