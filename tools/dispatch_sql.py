#!/usr/bin/env python3
"""Генератор SQL для relay_dispatch: шаги (JSON) -> готовый запрос.

Зачем: агент вручную собирает SQL вида
    select ... from relay_dispatch(p_steps := '<JSON>'::jsonb, ...)
и вынужден экранировать три уровня сразу: кавычки SQL (''), кавычки и
обратные слеши JSON (\\" \\\\ \\n) и кавычки PowerShell внутри кода. Ошибка
на любом уровне даёт 22P02, битый JSON или молча неверную команду.
Этот скрипт делает экранирование один раз и правильно: шаги задаются
обычным JSON, на выходе — готовый SQL для коннектора Supabase.

Что экранируется и как:
  * JSON: json.dumps(ensure_ascii=False) — кириллица и эмодзи остаются
    читаемым UTF-8, а не \\uXXXX; обратные слеши, кавычки и переносы
    внутри строк получают JSON-эскейпы (\\\\, \\", \\n, \\t).
  * SQL: одинарная кавычка удваивается (''), обратный слеш НЕ трогается:
    при standard_conforming_strings=on (Supabase/Postgres по умолчанию)
    слеш в обычном '...' — буквальный, его уже экранировал JSON-слой.
    Двойное экранирование слеша здесь ломало бы пути C:\\\\Temp.

Использование:
    python tools/dispatch_sql.py steps.json --host '<hostname>' --title '...' --created-by assistant
    cat steps.json | python tools/dispatch_sql.py --host '<hostname>'

steps.json — JSON-массив шагов, например:
    [{"action":"ps","code":"$env:COMPUTERNAME"}]

Без --host сервер выберет наименее занятый доступный ПК (см. docs/computers.md).
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path


def sql_literal(value: str) -> str:
    """Обычный SQL-строковый литерал: кавычка удваивается, слеш не трогается."""
    return "'" + value.replace("'", "''") + "'"


def validate_steps(steps: object) -> list:
    """Шаги — непустой массив объектов с обязательным action (как relay_dispatch)."""
    if not isinstance(steps, list):
        raise ValueError("steps должен быть JSON-массивом шагов, а не объектом/строкой")
    if not steps:
        raise ValueError("steps пустой: relay_dispatch требует непустой массив")
    for i, step in enumerate(steps):
        if not isinstance(step, dict):
            raise ValueError(f"шаг {i}: должен быть объектом, а не {type(step).__name__}")
        action = step.get("action")
        if not isinstance(action, str) or not action.strip():
            raise ValueError(f"шаг {i}: нет обязательного поля action (непустая строка)")
    return steps


def build_dispatch_sql(steps: list, host: str | None = None,
                       title: str | None = None, created_by: str | None = None,
                       continue_on_error: bool = False) -> str:
    """Готовый запрос relay_dispatch. Пустые опциональные параметры опускаются."""
    validate_steps(steps)
    steps_json = json.dumps(steps, ensure_ascii=False, separators=(",", ":"))
    params = [f"p_steps := {sql_literal(steps_json)}::jsonb"]
    if host:
        params.append(f"p_host := {sql_literal(host)}")
    if title:
        params.append(f"p_title := {sql_literal(title)}")
    if created_by:
        params.append(f"p_created_by := {sql_literal(created_by)}")
    if continue_on_error:
        params.append("p_continue_on_error := true")
    body = ",\n  ".join(params)
    return f"select id, target_host, status from relay_dispatch(\n  {body});\n"


def load_steps(steps_file: str | None) -> list:
    if steps_file:
        raw = Path(steps_file).read_text(encoding="utf-8-sig")
    else:
        raw = sys.stdin.read()
    try:
        doc = json.loads(raw)
    except json.JSONDecodeError as exc:
        raise ValueError(f"не JSON на входе: {exc}") from exc
    return validate_steps(doc)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Шаги (JSON-массив) -> готовый SQL для relay_dispatch.")
    parser.add_argument("steps_file", nargs="?",
                        help="файл с JSON-массивом шагов; без него — stdin")
    parser.add_argument("--host", default=None,
                        help="hostname из relay_computers; без него — любой доступный ПК")
    parser.add_argument("--title", default=None, help="описание задачи")
    parser.add_argument("--created-by", default=None, help="метка автора задачи")
    parser.add_argument("--continue-on-error", action="store_true",
                        help="выполнять следующие шаги после ошибки (не включено по умолчанию)")
    args = parser.parse_args(argv)
    try:
        steps = load_steps(args.steps_file)
        sql = build_dispatch_sql(steps, host=args.host, title=args.title,
                                 created_by=args.created_by,
                                 continue_on_error=args.continue_on_error)
    except (OSError, ValueError) as exc:
        print(f"ошибка: {exc}", file=sys.stderr)
        return 2
    sys.stdout.write(sql)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
