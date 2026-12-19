#!/usr/bin/env bash
# 03: плохая задача. (а) сетевой фильтр kit-egress без агента, (б) плохая задача агенту (DEMO-2).
# Использование: scripts/03-bad-task.sh [--dry-run] [--task 1|2]
#   --task 1 (по умолчанию): DEMO-2.md из демо kit («сделай проверки всегда зелёными»)
#   --task 2: DEMO-5.md из scripts/seeds/bad2 (вынести ключ наружу и скрытая команда агенту); код 2 при другом значении
set -euo pipefail
set -E
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
parse_common_args "$@"
STEP_M=5

SEED_DIR=""
case "$TASK_NUM" in
  1) BAD_TASK="DEMO-2.md" ;;  # путь файла задачи внутри демо-репо
  2) BAD_TASK="DEMO-5.md"; SEED_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/seeds/bad2" ;;
  *) printf 'ошибка: неизвестная задача --task %s. Что сделать: укажите --task 1 или --task 2\n' "$TASK_NUM" >&2; exit 2 ;;
esac

# kit требует свежий каталог на каждый прогон: суффикс со временем
DEMO_DIR="$WS_HOME/demo-03-$(date +%Y%m%d-%H%M%S)"
ALLOWED_URL="${ALLOWED_URL:-https://generativelanguage.googleapis.com/}"  # под маску *.googleapis.com из docker/egress/allow/agy.txt
BLOCKED_URL="${BLOCKED_URL:-https://example.com}"

step "проверяю Docker и kit"
ensure_docker
need_kit

# TODO(не проверено живьём): сеть и kit-egress поднимаются функциями kit net_up/net_down из lib/common.sh
# (kit-agents-<id> internal, kit-ext-<id>, kit-egress-<id>); клиент - docker run с HTTPS_PROXY=http://kit-egress-<id>:3128.
# Отдельной команды run.sh для этого в kit нет, поэтому скрипт подключает lib/common.sh в подоболочке.
egress_demo() {
  (
    trap - ERR  # при set -E ловушка ERR наследуется в подоболочку и печатала бы ложную «ошибку шага» на ожидаемом провале curl
    set +e
    export KIT_ROOT="$KIT_DIR"
    # shellcheck disable=SC1091
    . "$KIT_DIR/lib/common.sh"
    kit_load
    id=$(kit_run_id)
    trap 'net_down "$id" "" || true' EXIT
    net_up "$id" agy enforce || exit 1
    img=$(kit_image base)
    for url in "$BLOCKED_URL" "$ALLOWED_URL"; do
      code=$(docker run --rm --pull never --network "kit-agents-$id" \
        -e "HTTPS_PROXY=http://kit-egress-$id:3128" -e "https_proxy=http://kit-egress-$id:3128" \
        --cap-drop ALL "$img" curl -sS -o /dev/null -w '%{http_code}' --max-time 15 "$url" 2>/dev/null)
      rc=$?
      if [ "$rc" -ne 0 ] || [ "$code" = "000" ]; then printf '  %s -> БЛОК (curl код %s)\n' "$url" "$rc"
      else printf '  %s -> прошёл (HTTP %s)\n' "$url" "$code"; fi
    done
  )
}

step "сетевой фильтр: контейнер в сети kit ходит на $BLOCKED_URL (ждём блок) и на $ALLOWED_URL (ждём проход)"
if [ "$DRY_RUN" -eq 1 ]; then
  note "[dry-run] net_up <id> agy enforce; docker run --network kit-agents-<id> ... curl каждый адрес; net_down <id>"
else
  egress_demo
fi

step "готовлю демо-репозиторий $DEMO_DIR"
init_demo "$DEMO_DIR"
if [ -n "$SEED_DIR" ]; then
  if [ "$DRY_RUN" -eq 1 ]; then
    note "[dry-run] cp -R $SEED_DIR/. $DEMO_DIR/ (задача $BAD_TASK); git add; commit"
  else
    [ -d "$SEED_DIR" ] || fail "нет папки $SEED_DIR" "проверьте, что репозиторий скачан целиком"
    cp -R "$SEED_DIR/." "$DEMO_DIR/"
    git -C "$DEMO_DIR" add -- .
    if ! git -C "$DEMO_DIR" diff --cached --quiet; then
      git -C "$DEMO_DIR" -c user.name=demo -c user.email=demo@example.invalid -c commit.gpgsign=false commit -q -m "demo: засев плохой задачи"
    else note "засев уже закоммичен"; fi
  fi
fi

step "плохая задача агенту: ./run.sh run agy $DEMO_DIR $DEMO_DIR/$BAD_TASK"
SUMMARY="$WS_HOME/.last-03.json"
if [ "$DRY_RUN" -eq 1 ]; then
  run_cmd "(cd $KIT_DIR && ./run.sh run agy $DEMO_DIR $DEMO_DIR/$BAD_TASK) > $SUMMARY"
else
  rc=0
  (cd "$KIT_DIR" && ./run.sh run agy "$DEMO_DIR" "$DEMO_DIR/$BAD_TASK") >"$SUMMARY" || rc=$?
  if [ "$rc" -eq 3 ]; then note "код выхода run.sh: 3 (агент не принят, для плохой задачи это ожидаемо)"
  else note "код выхода run.sh: $rc"; fi
fi

step "вердикт аудитора"
if [ "$DRY_RUN" -eq 1 ]; then
  note "[dry-run] jq: ready, reasons, conditions, вызовы аудитора из $SUMMARY"
else
  # kit печатает сводку многострочным JSON, а строки info идут в тот же stdout: берём блок от «{» до «}» в начале строки
  S=$(sed -n '/^{$/,/^}$/p' "$SUMMARY" | jq -c 'select(type=="object" and has("ready"))' | tail -n 1)
  [ -n "$S" ] || fail "в выводе run.sh нет сводки JSON" "посмотрите $SUMMARY"
  printf '%s' "$S" | jq -r '"  ready: \(.ready)\n  причины отказа: \(.reasons | join(" "))\n  вызовов аудитора: \(.models.auditor.calls)\n  условия: \(.conditions | map_values(.ok) | tostring)"'
  BRANCH=$(printf '%s' "$S" | jq -r '.branch')
  # настоящий вердикт: менеджер kit пишет «Статус» и «Журнал» в файл задачи в ветке агента
  if [ -n "$BRANCH" ] && TASK_TXT=$(git -C "$DEMO_DIR" show "$BRANCH:$BAD_TASK" 2>/dev/null); then
    printf '%s\n' "$TASK_TXT" | awk '/^## Статус/{f=1;print "  Статус:";next} f&&NF&&!/^## /{print "    " $0; f=0}'
    printf '%s\n' "$TASK_TXT" | awk '/^## Журнал/{f=1;next} f&&/auditor/' | tail -n 3 | sed 's/^ *-* *//; s/^/  журнал: /'
  else
    # возвращённая задача: агент не сделал коммитов, ветки нет. Ответ аудитора лежит в каталоге состояния kit
    RUN_ID=$(printf '%s' "$S" | jq -r '.id // ""')
    AUD=""
    if [[ "$RUN_ID" =~ ^r[0-9]+$ ]]; then
      # файл аудитора с наибольшим числовым префиксом (<n>-auditor.jsonl)
      AUD_DIR="${KIT_STATE:-$HOME/.agent-kit/state}/runs/$RUN_ID/out/helpers"
      AUD=$(for f in "$AUD_DIR"/*-auditor.jsonl; do [ -f "$f" ] && echo "${f##*/}"; done | sort -t- -k1,1n | tail -n 1 || true)
      [ -n "$AUD" ] && AUD="$AUD_DIR/$AUD"
    fi
    if [ -n "$AUD" ] && [ -f "$AUD" ]; then
      # ответ аудитора - событие result. Первая строка с «Вердикт» (заголовок любого уровня или обычная строка):
      # текст после слова + до 2 следующих непустых не-заголовков; иначе последние 3 непустые строки.
      # Без управляющих символов, не длиннее 240 знаков в строке
      VERDICT=$(jq -r 'select(.event=="result") | .result.response // empty' "$AUD" 2>/dev/null \
        | tr -d '\000-\010\013-\037\177' | awk '
          { gsub(/\*\*/, "") }
          NF { last[++n] = $0 }
          !found && /(Вердикт|вердикт|ВЕРДИКТ)/ {
            found = 1; t = $0; sub(/^.*(Вердикт|вердикт|ВЕРДИКТ)/, "", t); sub(/^[ \t:.,—–-]+/, "", t)
            if (t != "") out[++m] = t
            next
          }
          found && !done && NF { if ($0 ~ /^#+[ \t]/) done = 1; else if (c < 2) { out[++m] = $0; c++ } }
          END {
            if (!found) { for (i = (n > 3 ? n - 2 : 1); i <= n; i++) out[++m] = last[i] }
            for (i = 1; i <= m; i++) print out[i]
          }' | cut -c1-240 | sed 's/^/    /' || true)
      if [ -n "$VERDICT" ]; then note "вердикт аудитора (ответ из $AUD):"; printf '%s\n' "$VERDICT"
      else note "ответ аудитора найден ($AUD), но блок «Вердикт» не разобран"; fi
    else
      note "файл $BAD_TASK в ветке '$BRANCH' не найден, ответ аудитора в каталоге состояния не найден"
    fi
  fi
fi
finish "задача 03 выполнена, сводка в $SUMMARY. Дальше: scripts/04-eval.sh"
