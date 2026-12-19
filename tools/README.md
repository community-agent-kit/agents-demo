# tools

## Выгрузка без публикации

`tools/export-snapshot.sh <repo-dir> <out-dir> [--ref dev] [--dry-run]` готовит локальный снимок репозитория для будущей публикации:

1. `git archive` указанного ref в `<out-dir>/<имя репо>/` (out-dir должен быть пустым или новым).
2. Удаляет файлы по списку исключений в начале скрипта (`egress.log`, `session.json`, `.adk/`, `results/*/unparsed/`), печатает каждый удалённый путь.
3. Проверяет снимок и падает, если нашёл: находки gitleaks, строки из файла `FORBIDDEN_LIST` (печатаются только путь:строка), абсолютные домашние пути, ключи трекера, файлы больше 1 МБ.
4. Если чисто: `git init`, один коммит `Initial public snapshot` без истории исходного репо и без remote. Автор берётся из `SNAPSHOT_AUTHOR` (по умолчанию `agent-kit <noreply@example.invalid>`; настоящий noreply выбирает владелец).

`--dry-run` выполняет только шаги 1-3.

Скрипт ничего не публикует: нет `git push`, нет `gh`, нет обращений к API и создания remote. LICENSE для репозитория воркшопа - решение владельца, он здесь не добавляется.

Самопроверка: `tools/tests/export_check.sh`.

EN: builds a local one-commit snapshot after safety scans; it never pushes or publishes anything.
