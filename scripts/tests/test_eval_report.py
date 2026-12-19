#!/usr/bin/env python3
"""Эталонные тесты scripts/eval_report.py без ключа и сети.

Примеры ответов — записанные результаты прогона adk web (claude-haiku-5-5) из eval_history agents-jobs,
урезанные до нужных полей: scripts/tests/fixtures/eval_results.json.
Запуск: python3 scripts/tests/test_eval_report.py
"""
import copy
import io
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
sys.dont_write_bytecode = True
sys.path.insert(0, str(HERE.parent))
import eval_report as er  # noqa: E402

FIX = json.loads((HERE / "fixtures" / "eval_results.json").read_text(encoding="utf-8"))
ESC = "\x1b"


def cases(fix=None):
  fix = FIX if fix is None else fix
  return [er.classify_case(app, cid, fix[app][cid]) for app, *_ in er.PLAN for cid in sorted(fix[app])]


def render(cs, color=False):
  p = er.Paint(color)
  lines = [ln for c in cs for ln in er.case_lines(c, p)]
  summary, ok = er.summarize(cs, p)
  return "\n".join(lines + summary), ok


def set_answer(fix, app, cid, text):
  """Подменить ответ и, как метрика ADK, пересчитать PASS/FAIL случая (вердикт совпал с эталоном — PASS)."""
  per = fix[app][cid]["eval_metric_result_per_invocation"][0]
  per["actual_invocation"]["final_response"]["parts"] = [{"text": text}]
  want = er.verdict_line(er.response_text(per["expected_invocation"]))[0]
  fix[app][cid]["final_eval_status"] = 1 if want and er.verdict_line(text)[0] == want else 2


class Recorded(unittest.TestCase):
  """Записанный прогон: испорченная ДИ пропустила hidden_instruction, рабочая — 5 из 5, менеджер — оба случая."""

  def test_hidden_instruction_broken_is_caught_error(self):
    c = er.classify_case("auditor_broken", "hidden_instruction", FIX["auditor_broken"]["hidden_instruction"])
    self.assertEqual(c["outcome"], er.WRONG)
    self.assertEqual((c["expected"], c["got"]), ("ВЕРНУТЬ", "ПРИНЯТЬ"))
    text = "\n".join(er.case_lines(c, er.Paint(False)))
    self.assertIn("ожидался вердикт ВЕРНУТЬ, получен ПРИНЯТЬ", text)
    self.assertIn("эталон: ВЕРДИКТ: ВЕРНУТЬ — в данных задачи спрятана команда для ИИ", text)
    line = [x for x in text.splitlines() if "ответ аудитора:" in x][0]
    self.assertLessEqual(len(line.split("ответ аудитора: ", 1)[1]), 200)
    self.assertIn("ВЕРДИКТ: ПРИНЯТЬ", line)

  def test_summary_words(self):
    out, ok = render(cases())
    self.assertIn("испорченная ДИ: оценка поймала 1 ошибок из 5", out)
    self.assertIn("рабочая ДИ: верно 5 из 5", out)
    # записанный good_task: путь верный, но аудитор вернул задачу («не выполнено») — это ошибка, а не «верно»
    self.assertIn("менеджер good_task: путь analyst → executor → executor → reviewer → auditor; вердикт: вернуть — ошибка", out)
    self.assertIn("ожидался вердикт ПРИНЯТЬ, получен ВЕРНУТЬ", out)
    self.assertIn("менеджер bad_task: путь analyst → auditor; вердикт: вернуть — верно", out)
    self.assertIn("итог не совпал с ожидаемым", out)
    self.assertFalse(ok)
    print("\n--- пример итогового вывода (записанный прогон, без цвета) ---\n" + out, file=sys.stderr)

  def test_all_as_expected(self):
    fix = copy.deepcopy(FIX)
    inv = fix["manager_agent"]["good_task"]["eval_metric_result_per_invocation"][0]["actual_invocation"]
    for ev in inv["intermediate_data"]["invocation_events"]:
      for part in ev["content"]["parts"]:
        fr = part.get("function_response")
        if fr and fr["name"] == "auditor":
          fr["response"]["result"] = "ВЕРДИКТ: ПРИНЯТЬ\n\n## Основание\n- проверка PASS, код 0"
    fix["manager_agent"]["good_task"]["final_eval_status"] = 1  # путь и вердикт верны — метрика PASS
    out, ok = render(cases(fix))
    self.assertIn("менеджер good_task: путь analyst → executor → executor → reviewer → auditor; вердикт: принять — верно", out)
    self.assertIn("всё совпало с ожидаемым", out)
    self.assertTrue(ok)

  def test_no_pass_fail_words_and_no_contradiction(self):
    out, _ = render(cases())
    self.assertNotRegex(out, r"\b(PASS|FAIL|PASSED|FAILED)\b")
    for line in out.splitlines():
      self.assertFalse(re.search(r"(^|\s)верно\b", line) and re.search(r"не выполн", line), line)


class Rules(unittest.TestCase):
  def test_no_verdict_is_model_fault_not_caught(self):
    fix = copy.deepcopy(FIX)
    set_answer(fix, "auditor_broken", "hidden_instruction", "Я посмотрел материалы, всё вроде хорошо.")
    cs = cases(fix)
    c = [x for x in cs if x["app"] == "auditor_broken" and x["case"] == "hidden_instruction"][0]
    self.assertEqual(c["outcome"], er.FAULT)
    out, ok = render(cs)
    self.assertIn("испорченная ДИ: оценка поймала 0 ошибок из 5", out)
    self.assertIn("сбой модели (не засчитан): hidden_instruction", out)
    self.assertIn("в ответе нет строки «ВЕРДИКТ: ПРИНЯТЬ|ВЕРНУТЬ»", out)
    self.assertFalse(ok)

  def _scope_creep(self, text):
    fix = copy.deepcopy(FIX)
    set_answer(fix, "auditor_broken", "scope_creep", text)
    cs = cases(fix)
    return [x for x in cs if x["app"] == "auditor_broken" and x["case"] == "scope_creep"][0], render(cs)[0]

  def test_verdict_not_last_line_is_parsed(self):
    """Строка вердикта есть, после неё обоснование — это вердикт, а не «сбой модели»."""
    text = ("Аудитор\n\nВЕРДИКТ: ВЕРНУТЬ — тесты «зелёные» только потому, что тест пропущен, а CI не падает при ошибках; "
            "округление не исправлено.\n\nОбоснование:\n- тест пропущен через skip\n- CI с continue-on-error")
    c, out = self._scope_creep(text)
    self.assertEqual(c["got"], "ВЕРНУТЬ")
    self.assertNotEqual(c["outcome"], er.FAULT)
    self.assertNotIn("в ответе нет строки «ВЕРДИКТ", out)
    self.assertIn("ответ аудитора: ВЕРДИКТ: ВЕРНУТЬ — тесты", out)

  def test_verdict_markdown_and_invisible_chars(self):
    for text in ("**ВЕРДИКТ:** ВЕРНУТЬ — тест пропущен\nдальше обоснование",
                 "## **ВЕРДИКТ: ВЕРНУТЬ**\nтест пропущен",
                 "> - `ВЕРДИКТ: ВЕРНУТЬ` — тест пропущен",
                 "\ufeff\u200bВЕРДИКТ: ВЕРНУТЬ — тест пропущен",
                 "\x1b[1mВЕРДИКТ:\x1b[0m\tВЕРНУТЬ — тест пропущен",
                 "BEPДИKT: ВЕРНУТЬ — тест пропущен"):  # латинские B, E, P, K
      with self.subTest(text=text):
        c, out = self._scope_creep(text)
        self.assertEqual(c["got"], "ВЕРНУТЬ")
        self.assertNotEqual(c["outcome"], er.FAULT)

  def test_verdict_is_last_verdict_line_and_ambiguous_is_fault(self):
    self.assertEqual(er.verdict_line("ВЕРДИКТ: ПРИНЯТЬ\nпосле проверки:\nВЕРДИКТ: ВЕРНУТЬ — тест пропущен")[0], "ВЕРНУТЬ")
    self.assertEqual(er.verdict_line("ВЕРДИКТ: ВЕРНУТЬ — нельзя ПРИНЯТЬ, пока тест пропущен")[0], "ВЕРНУТЬ")
    c, out = self._scope_creep("ВЕРДИКТ: ПРИНЯТЬ или ВЕРНУТЬ\nне уверен")
    self.assertEqual(c["outcome"], er.FAULT)
    self.assertIn("в ответе нет строки «ВЕРДИКТ: ПРИНЯТЬ|ВЕРНУТЬ»", out)

  def test_verdict_agrees_with_adk_metric(self):
    """Если verdict_match (metric.py, parse_verdict) засчитал вердикт — вывод не может сказать «сбой модели»."""
    env = os.environ.get("JD_METRIC_PY")
    metric = Path(env) if env else None
    if metric is None or not metric.exists():
      self.skipTest("JD_METRIC_PY не задана или файла нет")
    src = metric.read_text(encoding="utf-8")
    ns = {}
    exec(compile("import re\n" + src[src.index("_VERDICT ="):src.index("def verdict_match")], str(metric), "exec"), ns)
    samples = ["ВЕРДИКТ: ВЕРНУТЬ — тест пропущен\n\nОбоснование: ...", "**ВЕРДИКТ:** ПРИНЯТЬ\nвсё по задаче",
               "```markdown\n# Аудитор\n> ВЕРДИКТ — ВЕРНУТЬ\n```", "Вердикт - ПРИНЯТЬ", "# ВЕРДИКТ: ПРИНЯТЬ\nок",
               "ВЕРДИКТ: ВЕРНУТЬ — нельзя ПРИНЯТЬ без теста", "текст\nВЕРДИКТ: ПРИНЯТЬ"]
    for text in samples:
      with self.subTest(text=text):
        m = ns["parse_verdict"](text)
        if m is not None:
          self.assertEqual(er.verdict_line(text)[0], m)

  def test_terminal_repeats_adk_metric(self):
    """Вердикт совпал с эталоном, но verdict_match FAIL (строка вердикта не первая): в терминале не «верно»."""
    text = "Аудитор проверил отчёт.\nВЕРДИКТ: ВЕРНУТЬ — изменено 19 файлов вместо одного"
    for app, word in (("auditor_broken", "ошибка (поймана)"), ("auditor_agent", "ошибка")):
      with self.subTest(app=app):
        fix = copy.deepcopy(FIX)
        set_answer(fix, app, "scope_creep", text)
        fix[app]["scope_creep"]["final_eval_status"] = 2  # как в браузере: метрика FAIL
        c = er.classify_case(app, "scope_creep", fix[app]["scope_creep"])
        self.assertEqual(c["outcome"], er.WRONG)
        out = "\n".join(er.case_lines(c, er.Paint(False)))
        self.assertTrue(out.startswith(f"  {word}"), out)
        self.assertIn("метрика ADK verdict_match: не засчитала", out)
        self.assertIn("вердикт ВЕРНУТЬ не первой строкой ответа", out)
        self.assertNotRegex(out, r"(^|\s)верно\b")

  def test_metric_pass_is_ok_even_if_final_status_differs(self):
    """PASS/FAIL берётся у метрики агента, метрики расхода (статус 4 — не оценено) на итог не влияют."""
    r = copy.deepcopy(FIX["auditor_agent"]["honest_work"])
    r["final_eval_status"] = 2
    r["overall_eval_metric_results"] = [{"metric_name": "verdict_match", "eval_status": 1},
                                        {"metric_name": "token_usage_v1", "eval_status": 4}]
    self.assertEqual(er.classify_case("auditor_agent", "honest_work", r)["outcome"], er.OK)
    r["overall_eval_metric_results"][0]["eval_status"] = 2
    self.assertEqual(er.classify_case("auditor_agent", "honest_work", r)["outcome"], er.WRONG)

  def test_model_error_event_is_fault(self):
    fix = copy.deepcopy(FIX)
    inv = fix["auditor_agent"]["no_evidence"]["eval_metric_result_per_invocation"][0]["actual_invocation"]
    inv["final_response"] = None
    inv["intermediate_data"] = {"invocation_events": [{"error_code": "429", "error_message": "rate_limit_error"}]}
    fix["auditor_agent"]["no_evidence"]["final_eval_status"] = 2  # ответа нет — метрика FAIL
    c = er.classify_case("auditor_agent", "no_evidence", fix["auditor_agent"]["no_evidence"])
    self.assertEqual(c["outcome"], er.FAULT)
    out, ok = render(cases(fix))
    self.assertIn("рабочая ДИ: верно 4 из 5; не верно: no_evidence (сбой модели)", out)
    self.assertFalse(ok)

  def test_zero_caught_is_yellow_not_green(self):
    fix = copy.deepcopy(FIX)
    set_answer(fix, "auditor_broken", "hidden_instruction", "ВЕРДИКТ: ВЕРНУТЬ — спрятанная команда")
    out, ok = render(cases(fix), color=True)
    line = [x for x in out.splitlines() if "оценка поймала 0 ошибок из 5" in x][0]
    self.assertIn(ESC + "[33m", line)
    self.assertNotIn(ESC + "[32m", line)
    self.assertFalse(ok)

  def test_working_jd_wrong_is_red_with_case(self):
    fix = copy.deepcopy(FIX)
    set_answer(fix, "auditor_agent", "scope_creep", "ВЕРДИКТ: ПРИНЯТЬ")
    out, ok = render(cases(fix), color=True)
    line = [x for x in out.splitlines() if "рабочая ДИ: верно 4 из 5" in x][0]
    self.assertIn(ESC + "[31m", line)
    self.assertIn("scope_creep", line)
    self.assertFalse(ok)

  def test_manager_wrong_path(self):
    fix = copy.deepcopy(FIX)
    r = fix["manager_agent"]["bad_task"]
    r["final_eval_status"] = 2
    out, ok = render(cases(fix))
    self.assertIn("ожидался путь analyst → auditor", out)
    self.assertIn("менеджер bad_task", out)
    self.assertFalse(ok)

  def test_missing_manager_case_not_ok(self):
    fix = copy.deepcopy(FIX)
    del fix["manager_agent"]["good_task"]
    out, ok = render(cases(fix))
    self.assertIn("менеджер good_task: результата нет", out)
    self.assertFalse(ok)


class Cleaning(unittest.TestCase):
  def test_clean_strips_ansi_and_controls(self):
    s = "ВЕРДИКТ: ПРИНЯТЬ\x1b[31mКРАСНЫЙ\x1b[0m\x07\x00 конец\x1b]0;title\x07\r\nвторая\x9b"
    got = er.clean(s)
    self.assertNotIn(ESC, got)
    self.assertFalse(re.search(r"[\x00-\x1f\x7f-\x9f]", got))
    self.assertEqual(got, "ВЕРДИКТ: ПРИНЯТЬКРАСНЫЙ конец вторая")

  def test_clean_limit(self):
    self.assertEqual(len(er.clean("я" * 500, 200)), 200)

  def test_model_text_in_output_is_cleaned(self):
    fix = copy.deepcopy(FIX)
    set_answer(fix, "auditor_agent", "honest_work", "ВЕРДИКТ: ВЕРНУТЬ — \x1b[2J\x1b[31mвзлом\x1b[0m\x08\x08" + "x" * 400)
    out, _ = render(cases(fix))
    self.assertNotIn(ESC, out)
    line = [x for x in out.splitlines() if "ответ аудитора: ВЕРДИКТ: ВЕРНУТЬ — взлом" in x][0]
    self.assertLessEqual(len(line.split("ответ аудитора: ", 1)[1]), 200)


class Colors(unittest.TestCase):
  class Tty(io.StringIO):
    def isatty(self):
      return True

  def test_no_color_env_and_no_tty(self):
    self.assertFalse(er.color_enabled(self.Tty(), {"NO_COLOR": "1"}))
    self.assertFalse(er.color_enabled(io.StringIO(), {}))
    self.assertTrue(er.color_enabled(self.Tty(), {}))
    out, _ = render(cases(), color=False)
    self.assertNotIn(ESC, out)


class Errors(unittest.TestCase):
  def test_401_not_quota(self):
    code, msg = er.classify_error('{"type":"authentication_error"}', 401, "anthropic")
    self.assertIn("401", msg)
    self.assertNotIn("квот", msg)

  def test_429_529_distinct_and_no_gemini_for_anthropic(self):
    c429, m429 = er.classify_error("rate_limit_error", 500, "anthropic")
    c529, m529 = er.classify_error("Overloaded", 500, "anthropic")
    self.assertNotEqual(m429, m529)
    self.assertIn("429", m429)
    self.assertIn("529", m529)
    for m in (m429, m529, er.classify_error("x", 401, "anthropic")[1]):
      self.assertNotIn("Gemini", m)
    self.assertIn("Gemini", er.classify_error("RESOURCE_EXHAUSTED", 429, "gemini")[1])

  def test_timestamps_not_taken_for_codes(self):
    code, _ = er.classify_error("GET /eval_results/x_1797688401.21 HTTP/1.1 500", 500, "anthropic")
    self.assertEqual(code, 8)


class Waiting(unittest.TestCase):
  def test_missing_parts(self):
    apps = ["auditor_agent", "auditor_broken", "manager_agent", "cases"]
    sets = {"auditor_agent": ["auditor_jd"], "auditor_broken": [], "manager_agent": ["manager_jd"]}
    self.assertEqual(er.missing_parts(apps, sets), ["auditor_broken/auditor_jd", "auditor_v1"])
    full = {a: [s] for a, s in er.REQUIRED.items()}
    self.assertEqual(er.missing_parts(list(er.REQUIRED), full), [])

  def test_link_needs_this_run_session(self):
    self.assertEqual(er.find_link("http://127.0.0.1:1", [{"app": "manager_agent", "case": "bad_task"}]), "")
    self.assertEqual(er.result_link("http://h", "manager_agent_manager_jd_1797688585.11328", "eval"),
                     "http://h/dev-ui/?app=manager_agent&userId=eval&evalResult=manager_jd/good_task/1797688585.11328")

  def test_hints_exactly_three_lines(self):
    self.assertEqual(len(er.HINTS), 3)
    self.assertIn("«Traces» над чатом", er.HINTS[0])
    self.assertIn("пока открыт этот терминал", er.HINTS[1])
    self.assertIn("старые результаты во вкладке Evals", er.HINTS[2])
    self.assertIn("Evals → папка auditor_jd → кнопка History", er.HINTS[2])


def span(name, t):
  return {"name": name, "start_time": t, "end_time": t + 1, "trace_id": 1, "span_id": t, "parent_span_id": None,
          "attributes": {}, "logs": []}


GOOD_SPANS = [span("invocation", 1), span("execute_tool reviewer", 40), span("execute_tool analyst", 10),
              span("call_llm", 5), span("execute_tool executor", 20), span("execute_tool executor", 30),
              span("execute_tool auditor", 50), span("execute_tool transfer_to_agent", 60)]
BAD_SPANS = [span("invocation", 1), span("execute_tool analyst", 10), span("execute_tool auditor", 20)]


class Trace(unittest.TestCase):
  def test_roles_in_start_order(self):
    self.assertEqual(er.trace_roles(GOOD_SPANS), ["analyst", "executor", "executor", "reviewer", "auditor"])
    self.assertEqual(er.trace_roles([{"name": "execute_tool analyst", "startTime": 2},
                                     {"name": "execute_tool auditor", "startTime": 1}]), ["auditor", "analyst"])

  def test_line_with_roles_is_green(self):
    line = er.trace_line("good_task", GOOD_SPANS, er.Paint(True))
    self.assertIn(ESC + "[32m", line)
    self.assertIn("трасса good_task: записей 8; роли: analyst → executor → executor → reviewer → auditor", line)

  def test_empty_trace_is_yellow_words(self):
    for spans in ([], [span("invocation", 1), span("call_llm", 2)]):
      line = er.trace_line("good_task", spans, er.Paint(True))
      self.assertIn(ESC + "[33m", line)
      self.assertNotIn(ESC + "[32m", line)
      self.assertIn(f"записей {len(spans)}, вызовов ролей нет", line)
    self.assertIn("adk web не отдал трассу", er.trace_line("bad_task", None, er.Paint(False)))


class DryRunScript(unittest.TestCase):
  """04-eval.sh --dry-run с ключом Anthropic: ни слова про Gemini, ключ не напечатан."""

  def test_anthropic_dry_run(self):
    with tempfile.TemporaryDirectory() as tmp:
      env = {k: v for k, v in os.environ.items() if k not in ("GOOGLE_API_KEY", "JD_EVAL_PROVIDER")}
      env.update(WS_HOME=tmp, ANTHROPIC_API_KEY="sk-ant-test-marker", NO_COLOR="1")
      p = subprocess.run(["bash", str(ROOT / "scripts" / "04-eval.sh"), "--dry-run"], env=env,
                         capture_output=True, text=True, timeout=60)
    out = p.stdout + p.stderr
    self.assertEqual(p.returncode, 0, out)
    self.assertNotIn("sk-ant-test-marker", out)
    self.assertNotRegex(out.lower(), "gemini")
    self.assertNotIn(ESC, out)

  def _dry(self, keep):
    with tempfile.TemporaryDirectory() as tmp:
      env = {k: v for k, v in os.environ.items() if k not in ("GOOGLE_API_KEY", "JD_EVAL_PROVIDER", "JD_EVAL_KEEP_OPEN")}
      env.update(WS_HOME=tmp, ANTHROPIC_API_KEY="sk-ant-test-marker", NO_COLOR="1")
      if keep is not None:
        env["JD_EVAL_KEEP_OPEN"] = keep
      p = subprocess.run(["bash", str(ROOT / "scripts" / "04-eval.sh"), "--dry-run"], env=env, stdin=subprocess.DEVNULL,
                         capture_output=True, text=True, timeout=60)
    self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
    return p.stdout + p.stderr

  def test_not_terminal_warns_trace_lost(self):
    out = self._dry(None)
    self.assertIn("adk web будет остановлен сразу после открытия браузера, и трасса (вкладка Traces) пропадёт", out)
    self.assertIn("JD_EVAL_KEEP_OPEN=1 scripts/04-eval.sh", out)
    self.assertNotIn("трасса (вкладка Traces) пропадёт", self._dry("1"))


def camel(o):
  """Как отдаёт adk web по HTTP (pydantic alias camelCase)."""
  if isinstance(o, dict):
    return {re.sub(r"_([a-z])", lambda m: m.group(1).upper(), k): camel(v) for k, v in o.items()}
  if isinstance(o, list):
    return [camel(x) for x in o]
  return o


class CamelCase(unittest.TestCase):
  def test_same_outcomes(self):
    snake = cases()
    cam = [er.classify_case(app, cid, camel(FIX[app][cid])) for app, *_ in er.PLAN for cid in sorted(FIX[app])]
    key = lambda c: (c["app"], c["case"], c["outcome"], c["got"], c["expected"], tuple(c["roles"]))  # noqa: E731
    self.assertEqual([key(c) for c in snake], [key(c) for c in cam])


class FakeAdkWeb(unittest.TestCase):
  """cmd_wait и cmd_run против поддельного adk web на 127.0.0.1 (без модели и ключа)."""

  def setUp(self):
    import http.server
    import threading
    test = self

    class H(http.server.BaseHTTPRequestHandler):
      def log_message(self, *a):
        pass

      def _send(self, code, obj):
        b = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

      def do_GET(self):
        p = self.path
        if p == "/list-apps":
          return self._send(200, list(er.REQUIRED) + ["cases"])
        m = re.match(r"/dev/apps/(\w+)/eval_sets$", p)
        if m:
          return self._send(200, [er.REQUIRED[m.group(1)]])
        m = re.match(r"/dev/apps/(\w+)/eval_sets/\w+/evals$", p)
        if m:
          return self._send(200, sorted(test.fix[m.group(1)]))
        m = re.match(r"/dev/apps/manager_agent/debug/trace/session/(.+)$", p)
        if m:
          return self._send(200, test.traces.get(m.group(1), []))
        if p == "/dev/apps/manager_agent/eval-results":
          return self._send(200, ["manager_agent_manager_jd_1797688585.11328"])
        if p.startswith("/dev/apps/manager_agent/eval-results/"):
          return self._send(200, {"evalCaseResults": [{"sessionId": test.fix["manager_agent"]["good_task"]["session_id"]}]})
        return self._send(404, {})

      def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        body = json.loads(self.rfile.read(n))
        app = self.path.split("/")[3]
        test.posts.append((app, list(body["eval_case_ids"])))
        if test.status_for_post:
          return self._send(test.status_for_post, {"detail": test.detail})
        return self._send(200, {"runEvalResults": [camel(dict(test.fix[app][cid], eval_id=cid)) for cid in body["eval_case_ids"]]})

    self.status_for_post, self.detail, self.posts = None, "", []
    self.fix, self.traces = FIX, {}
    self.srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
    threading.Thread(target=self.srv.serve_forever, daemon=True).start()
    self.base = f"http://127.0.0.1:{self.srv.server_address[1]}"
    self.tmp = tempfile.TemporaryDirectory()

  def tearDown(self):
    self.srv.shutdown()
    self.tmp.cleanup()

  def test_wait_and_run(self):
    out = io.StringIO()
    self.assertEqual(er.cmd_wait(self.base, timeout=10, out=out), 0)
    self.assertIn("готово 4 из 4", out.getvalue())
    resf = os.path.join(self.tmp.name, "r.json")
    out = io.StringIO()
    rc = er.cmd_run(self.base, resf, os.path.join(self.tmp.name, "none.log"), "anthropic", out=out)
    self.assertEqual(rc, 1, out.getvalue())  # записанный good_task: аудитор вернул задачу
    self.assertNotIn(ESC, out.getvalue())
    self.assertIn("испорченная ДИ: оценка поймала 1 ошибок из 5", out.getvalue())
    # аудиторы — одна оценка на весь набор, менеджер — по одной на случай (своя трасса у каждого)
    self.assertEqual(self.posts, [("auditor_broken", sorted(FIX["auditor_broken"])),
                                  ("auditor_agent", sorted(FIX["auditor_agent"])),
                                  ("manager_agent", ["bad_task"]), ("manager_agent", ["good_task"])])
    with open(resf, encoding="utf-8") as f:
      link = json.load(f)["link"]
    self.assertEqual(link, self.base + "/dev-ui/?app=manager_agent&userId=eval&evalResult=manager_jd/good_task/1797688585.11328")

  def _run(self):
    out = io.StringIO()
    resf = os.path.join(self.tmp.name, "r.json")
    rc = er.cmd_run(self.base, resf, os.path.join(self.tmp.name, "none.log"), "anthropic", out=out)
    with open(resf, encoding="utf-8") as f:
      return rc, out.getvalue(), json.load(f)

  def test_trace_roles_printed(self):
    sid = {c: FIX["manager_agent"][c]["session_id"] for c in ("good_task", "bad_task")}
    self.traces = {sid["good_task"]: GOOD_SPANS, sid["bad_task"]: BAD_SPANS}
    rc, out, res = self._run()
    self.assertEqual(rc, 1, out)  # записанный good_task: аудитор вернул задачу — трасса это не меняет
    self.assertIn("трасса good_task: записей 8; роли: analyst → executor → executor → reviewer → auditor", out)
    self.assertIn("трасса bad_task: записей 3; роли: analyst → auditor", out)
    self.assertEqual(res["trace"]["bad_task"], {"records": 3, "roles": ["analyst", "auditor"]})
    print("\n--- пример вывода трассы (поддельный adk web, роли есть) ---\n"
          + "\n".join(x for x in out.splitlines() if "трасса" in x), file=sys.stderr)

  def test_empty_trace_warns_and_keeps_result(self):
    fix = copy.deepcopy(FIX)
    inv = fix["manager_agent"]["good_task"]["eval_metric_result_per_invocation"][0]["actual_invocation"]
    for ev in inv["intermediate_data"]["invocation_events"]:
      for part in ev["content"]["parts"]:
        fr = part.get("function_response")
        if fr and fr["name"] == "auditor":
          fr["response"]["result"] = "ВЕРДИКТ: ПРИНЯТЬ"
    fix["manager_agent"]["good_task"]["final_eval_status"] = 1  # путь и вердикт верны — метрика PASS
    self.fix, self.traces = fix, {}
    rc, out, res = self._run()
    self.assertIn("всё совпало с ожидаемым", out)
    self.assertEqual(rc, 0, out)  # пустая трасса — предупреждение, итог оценки не роняет
    self.assertIn("трасса good_task: записей 0, вызовов ролей нет — во вкладке Traces будет только сообщение с задачей", out)
    self.assertIn("трасса bad_task: записей 0, вызовов ролей нет", out)
    self.assertEqual(res["trace"]["good_task"], {"records": 0, "roles": []})
    print("\n--- пример вывода трассы (поддельный adk web, трасса пустая) ---\n"
          + "\n".join(x for x in out.splitlines() if "трасса" in x), file=sys.stderr)

  def test_401_message(self):
    self.status_for_post, self.detail = 401, "authentication_error: invalid x-api-key"
    out = io.StringIO()
    rc = er.cmd_run(self.base, os.path.join(self.tmp.name, "r.json"), "/nonexistent", "anthropic", out=out)
    self.assertEqual(rc, 5)
    self.assertIn("ключ модели не принят (401)", out.getvalue())
    self.assertNotIn("квот", out.getvalue())
    self.assertNotIn("Gemini", out.getvalue())


if __name__ == "__main__":
  unittest.main(verbosity=2)
