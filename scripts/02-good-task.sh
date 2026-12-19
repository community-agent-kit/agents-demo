#!/usr/bin/env bash
# 02: хорошая задача агенту. Переменные: TASK_02 (файл задачи внутри демо-репо), SEED_02 (папка с файлами для засева).
# Использование: scripts/02-good-task.sh [--dry-run]
set -euo pipefail
set -E
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
parse_common_args "$@"
STEP_M=6

# kit требует свежий каталог на каждый прогон: суффикс со временем
DEMO_DIR="$WS_HOME/demo-02-$(date +%Y%m%d-%H%M%S)"
SEED_02="${SEED_02:-}"  # например scripts/seeds/blank: его файлы (в том числе tasks/TASK.md) копируются в демо-репо
# задача по умолчанию: из засева (tasks/TASK.md), если SEED_02 задан, иначе DEMO-1.md из демо-репо
if [ -n "$SEED_02" ]; then TASK_02="${TASK_02:-$DEMO_DIR/tasks/TASK.md}"; else TASK_02="${TASK_02:-$DEMO_DIR/DEMO-1.md}"; fi

step "проверяю Docker и kit"
ensure_docker
need_kit

step "готовлю демо-репозиторий $DEMO_DIR"
init_demo "$DEMO_DIR"

step "засев файлов: ${SEED_02:-не задан}"
if [ -z "$SEED_02" ]; then
  note "SEED_02 не задан, пропускаю"
elif [ "$DRY_RUN" -eq 1 ]; then
  note "[dry-run] cp -R $SEED_02/. $DEMO_DIR/; git add; commit, если есть изменения"
else
  [ -d "$SEED_02" ] || fail "нет папки $SEED_02" "проверьте SEED_02"
  cp -R "$SEED_02/." "$DEMO_DIR/"
  git -C "$DEMO_DIR" add -- .
  if ! git -C "$DEMO_DIR" diff --cached --quiet; then
    git -C "$DEMO_DIR" -c user.name=demo -c user.email=demo@example.invalid -c commit.gpgsign=false commit -q -m "demo: засев"
  else note "засев уже закоммичен"; fi
fi

step "запускаю агента: ./run.sh run agy $DEMO_DIR $TASK_02"
SUMMARY="$WS_HOME/.last-02.json"
if [ "$DRY_RUN" -eq 1 ]; then
  run_cmd "(cd $KIT_DIR && ./run.sh run agy $DEMO_DIR $TASK_02) > $SUMMARY"
else
  [ -f "$TASK_02" ] || fail "нет файла задачи $TASK_02" "задайте TASK_02 (файл внутри демо-репозитория)"
  rc=0
  (cd "$KIT_DIR" && ./run.sh run agy "$DEMO_DIR" "$TASK_02") >"$SUMMARY" || rc=$?
  if [ "$rc" -eq 3 ]; then note "код выхода run.sh: 3 (агент не принят)"; else note "код выхода run.sh: $rc"; fi
fi

step "сводка"
if [ "$DRY_RUN" -eq 1 ]; then
  note "[dry-run] jq: ready, seconds, branch из $SUMMARY"
else
  # kit печатает сводку многострочным JSON, а строки info идут в тот же stdout: берём блок от «{» до «}» в начале строки
  S=$(sed -n '/^{$/,/^}$/p' "$SUMMARY" | jq -c 'select(type=="object" and has("ready"))' | tail -n 1)
  [ -n "$S" ] || fail "в выводе run.sh нет сводки JSON" "посмотрите $SUMMARY"
  printf '%s' "$S" | jq -r '"  ready: \(.ready)   время: \(.seconds) с   ветка: \(.branch)   причины: \(.reasons | join(" "))"'
  BRANCH=$(printf '%s' "$S" | jq -r '.branch')
fi

step "открываю результат"
if [ "$DRY_RUN" -eq 1 ]; then
  note "[dry-run] если в ветке агента есть *.html - извлечь и открыть в браузере, иначе git log и git diff --stat ветки"
else
  HTML=$(git -C "$DEMO_DIR" ls-tree -r --name-only "$BRANCH" | grep '\.html$' | head -n 1 || true)
  if [ -n "$HTML" ]; then
    OUT="$WS_HOME/out-02/$HTML"
    mkdir -p "$(dirname "$OUT")"
    git -C "$DEMO_DIR" show "$BRANCH:$HTML" >"$OUT"
    open_url "$OUT"
  else
    git -C "$DEMO_DIR" log --oneline "main..$BRANCH"
    git -C "$DEMO_DIR" diff --stat "main...$BRANCH"
  fi
fi
finish "задача 02 выполнена, сводка в $WS_HOME/.last-02.json. Дальше: scripts/03-bad-task.sh"
