#!/usr/bin/env bash
# 01: первый запуск - Docker, kit и ДИ в WS_HOME, сборка, вход в agy, проба.
# Использование: scripts/01-first-run.sh [--dry-run]
set -euo pipefail
set -E
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
parse_common_args "$@"
STEP_M=8

step "проверяю инструменты (git, jq, bash) и среду: $OS_NAME $ARCH_NAME"
need_tool git "поставьте git (macOS: xcode-select --install)"
need_tool jq "поставьте jq (macOS: brew install jq; Linux: sudo apt install jq)"
need_tool bash "поставьте bash"

step "проверяю Docker"
ensure_docker

step "клонирую или обновляю kit ($KIT_REF) в $KIT_DIR"
sync_repo "$KIT_REPO_URL" "$KIT_DIR" "$KIT_REF"

step "клонирую или обновляю должностные инструкции ($JD_REF) в $JD_DIR"
sync_repo "$JD_REPO_URL" "$JD_DIR" "$JD_REF"

step "собираю образы: ./run.sh build"
need_kit
if [ "$DRY_RUN" -eq 1 ]; then run_cmd "(cd $KIT_DIR && ./run.sh build)"; else (cd "$KIT_DIR" && ./run.sh build); fi

step "вход в agy: ./run.sh check, при необходимости ./run.sh login agy"
if [ "$DRY_RUN" -eq 1 ]; then
  run_cmd "(cd $KIT_DIR && ./run.sh check)  # если в выводе «нет входа» для agy - ./run.sh login agy (интерактивно)"
else
  # check без --static печатает «нет входа: <агент>» или «нет входа ни в одного агента»; «ГОТОВ» есть, если вход есть хотя бы в одного
  chk=$(cd "$KIT_DIR" && ./run.sh check 2>&1 || true)
  if printf '%s\n' "$chk" | grep -Eq 'нет входа: agy|нет входа ни в одного'; then (cd "$KIT_DIR" && ./run.sh login agy); else note "вход в agy уже есть"; fi
fi

step "проба: ./run.sh probe agy"
if [ "$DRY_RUN" -eq 1 ]; then run_cmd "(cd $KIT_DIR && ./run.sh probe agy)"; else (cd "$KIT_DIR" && ./run.sh probe agy); fi

step "итог"
finish "всё готово: Docker, kit и ДИ в $WS_HOME, вход в agy есть. Дальше: scripts/02-good-task.sh"
