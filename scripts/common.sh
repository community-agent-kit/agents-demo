#!/usr/bin/env bash
# shellcheck disable=SC2034  # переменные используются скриптами, которые подключают этот файл
# Общие функции скриптов зрителя 01-04. Подключается через source, сам ничего не запускает.
# Совместимо с bash 3.2 (macOS). Ключи только из переменных окружения, не печатаются.

# --- настройки (одна группа; любую можно задать снаружи) ---
KIT_REPO_URL="${KIT_REPO_URL:-https://github.com/community-agent-kit/agent-kit.git}"
JD_REPO_URL="${JD_REPO_URL:-https://github.com/community-agent-kit/agents-jobs.git}"
KIT_REF="${KIT_REF:-main}"
JD_REF="${JD_REF:-main}"
WS_HOME="${WS_HOME:-$HOME/agent-workshop}"

KIT_DIR="$WS_HOME/agent-kit"
JD_DIR="$WS_HOME/agents-jobs"
# kit берёт роли из клона ДИ (roles/0-4: единый набор ДИ); снаружи можно задать свой путь
export KIT_ROLES_DIR="${KIT_ROLES_DIR:-$JD_DIR/roles}"

DRY_RUN=0
STEP_N=0
STEP_M=0
SCRIPT_NAME=$(basename "${0:-script}")
REST_ARGS=()

# --- среда ---
OS_NAME=$(uname -s)
ARCH_NAME=$(uname -m)
case "$OS_NAME" in
  Darwin) IS_MAC=1 ;;
  *) IS_MAC=0 ;;
esac

# --- вывод ---
step() { STEP_N=$((STEP_N + 1)); printf 'шаг %s/%s: %s\n' "$STEP_N" "$STEP_M" "$*"; }
note() { printf '  %s\n' "$*"; }
fail() { # fail <что случилось> <что сделать>
  printf 'ошибка: %s. Что сделать: %s\n' "$1" "${2:-посмотрите вывод выше и запустите снова}" >&2
  exit 1
}
finish() { printf 'готово: %s\n' "$*"; exit 0; }
trap 'printf "ошибка: шаг %s/%s не удался (%s, строка %s). Что сделать: посмотрите вывод выше и запустите скрипт снова, он безопасен для повтора\n" "$STEP_N" "$STEP_M" "$SCRIPT_NAME" "$LINENO" >&2' ERR

# --- аргументы: --dry-run и --task N убираются, остальное в REST_ARGS ---
# --task N (или --task=N): номер плохой задачи для 03 (1 по умолчанию, 2 - утечка ключа); проверяет сам 03
parse_common_args() {
  REST_ARGS=()
  TASK_NUM=1
  local a
  while [ $# -gt 0 ]; do
    a="$1"; shift
    case "$a" in
      --dry-run) DRY_RUN=1 ;;
      --task=*) TASK_NUM="${a#--task=}" ;;
      --task)
        [ $# -gt 0 ] || { printf 'ошибка: --task требует значение (1 или 2). Что сделать: например --task 2\n' >&2; exit 2; }
        TASK_NUM="$1"; shift ;;
      *) REST_ARGS+=("$a") ;;
    esac
  done
}

# run_cmd <команда...>: в dry-run только печатает, иначе выполняет
run_cmd() {
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '  [dry-run] %s\n' "$*"
    return 0
  fi
  "$@"
}

open_url() { # открыть адрес или файл в браузере
  if [ "$DRY_RUN" -eq 1 ]; then printf '  [dry-run] открыть в браузере: %s\n' "$1"; return 0; fi
  if [ "$IS_MAC" -eq 1 ]; then open "$1"; return; fi
  # Linux: WSL (wslview), затем xdg-open при наличии графической сессии; иначе только печатаем адрес
  if command -v wslview >/dev/null 2>&1; then
    wslview "$1" >/dev/null 2>&1 &
    return 0
  fi
  if command -v xdg-open >/dev/null 2>&1 && { [ -n "${DISPLAY:-}" ] || [ -n "${WAYLAND_DISPLAY:-}" ]; }; then
    nohup xdg-open "$1" >/dev/null 2>&1 &
    return 0
  fi
  printf '  откройте в браузере: %s\n' "$1"
  return 0
}

# --- ключи ---
# require_env <ИМЯ>: переменная должна быть задана; значение не печатается
require_env() {
  if [ "$DRY_RUN" -eq 1 ]; then note "[dry-run] проверю, что задана $1 (значение не печатается)"; return 0; fi
  [ -n "${!1:-}" ] || fail "не задана переменная окружения $1" "задайте её в этом терминале (export $1=...), значение нигде не сохраняйте"
}

need_tool() { # need_tool <имя> <как поставить>
  if [ "$DRY_RUN" -eq 1 ]; then note "[dry-run] проверю, что есть $1"; return 0; fi
  command -v "$1" >/dev/null 2>&1 || fail "не найден $1" "$2"
}

# --- Docker ---
ensure_docker() {
  if [ "$DRY_RUN" -eq 1 ]; then
    note "[dry-run] docker info; если Docker не запущен: macOS - open -a Docker и ждать до 60 с, Linux - подсказка (systemctl start docker) или docker-desktop пользователя и ждать до 60 с"
    return 0
  fi
  if ! command -v docker >/dev/null 2>&1; then
    if [ "$IS_MAC" -eq 1 ]; then fail "docker не найден" "установите Docker Desktop и запустите скрипт снова"; fi
    fail "docker не найден" "установите Docker Engine по официальной инструкции https://docs.docker.com/engine/install/ (скрипт сам ничего не ставит и sudo не вызывает) и запустите скрипт снова"
  fi
  local dinfo
  if [ "$IS_MAC" -eq 1 ]; then
    if docker info >/dev/null 2>&1; then note "Docker запущен"; return 0; fi
  else
    if dinfo=$(docker info 2>&1); then note "Docker запущен"; return 0; fi
    case "$dinfo" in
      *[Pp]ermission\ denied*)
        fail "нет доступа к сокету Docker (permission denied)" "добавьте себя в группу docker: sudo usermod -aG docker \"\$USER\", затем войдите заново или выполните newgrp docker, и запустите скрипт снова" ;;
    esac
    if command -v systemctl >/dev/null 2>&1 && systemctl --user list-unit-files docker-desktop.service 2>/dev/null | grep -q 'docker-desktop'; then
      note "Docker не запущен, запускаю Docker Desktop для Linux (жду до 60 с)"
      systemctl --user start docker-desktop >/dev/null 2>&1 || true
    else
      fail "Docker установлен, но демон не запущен (Cannot connect to the Docker daemon)" "запустите службу: sudo systemctl start docker (или откройте Docker Desktop для Linux) и запустите скрипт снова"
    fi
  fi
  if [ "$IS_MAC" -eq 1 ]; then
    note "Docker не запущен, открываю Docker Desktop (жду до 60 с)"
    open -a Docker
  fi
  local i=0
  while ! docker info >/dev/null 2>&1; do
    i=$((i + 1))
    if [ "$i" -gt 30 ]; then
      if [ "$IS_MAC" -eq 1 ]; then fail "Docker не запустился за 60 с" "дождитесь значка Docker в строке меню и запустите скрипт снова"; fi
      fail "Docker не запустился за 60 с" "проверьте systemctl --user status docker-desktop или запустите службу: sudo systemctl start docker, и запустите скрипт снова"
    fi
    sleep 2
  done
  note "Docker запущен"
}

# --- git: клон или обновление ---
sync_repo() { # sync_repo <url> <каталог> <ветка-или-тег>
  local url="$1" dir="$2" ref="$3"
  if [ "$DRY_RUN" -eq 1 ]; then
    if [ -d "$dir/.git" ]; then note "[dry-run] git -C $dir fetch; checkout $ref; pull --ff-only"
    else note "[dry-run] git clone $url $dir; checkout $ref"; fi
    return 0
  fi
  mkdir -p "$WS_HOME"
  if [ -d "$dir/.git" ]; then
    git -C "$dir" fetch -q --tags origin
    git -C "$dir" checkout -q "$ref"
    git -C "$dir" pull -q --ff-only origin "$ref" 2>/dev/null || true # для тега pull не нужен
  else
    git clone -q "$url" "$dir"
    git -C "$dir" checkout -q "$ref"
  fi
  note "$dir на $(git -C "$dir" rev-parse --short HEAD)"
}

need_kit() {
  [ "$DRY_RUN" -eq 1 ] || [ -x "$KIT_DIR/run.sh" ] || fail "нет $KIT_DIR/run.sh" "сначала запустите scripts/01-first-run.sh"
}

# init_demo <каталог>: демо-репозиторий из kit/demo/init.sh, если его ещё нет
init_demo() {
  local dir="$1"
  if [ "$DRY_RUN" -eq 1 ]; then note "[dry-run] $KIT_DIR/demo/init.sh $dir (если $dir/.git нет)"; return 0; fi
  if [ -d "$dir/.git" ]; then note "демо-репозиторий уже есть: $dir"; else "$KIT_DIR/demo/init.sh" "$dir" >/dev/null || fail "не удалось создать демо-репозиторий $dir" "см. сообщения выше"; fi
}
