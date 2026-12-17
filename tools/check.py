#!/usr/bin/env python3
"""Проверки репозитория без Windows, без сети и без запуска моста.

Что проверяется:

1. `.ps1` — UTF-8 BOM, CRLF, синтаксис (tree-sitter), ловушка `$name:`,
   затенение параметров.
2. `.bat` — CRLF (cmd с LF ломается на метках и `if errorlevel`).
3. `config/channel.json` — не содержит адресов или ключей личного Supabase-проекта.
4. `db/`, `bridge/`, `tools/` — нет доменных слов: ядро не знает про задачи.
5. `.mjs` — синтаксис через `node --check` (если в системе есть node).
5. `bridge/bridge.ps1` — бюджет размера: ядро не растёт, новое идёт в плагины.

Запуск:

    python3 tools/check.py            # всё
    python3 tools/check.py --no-syntax  # без tree-sitter (быстрые проверки)

Синтаксис требует: pip install tree_sitter tree_sitter_powershell
"""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# Слова, которых не должно быть в ядре: если появились, значит в ядро протёк
# домен конкретной задачи. Ровно эту ошибку мы разбирали в bfme-mod.
FORBIDDEN = ['bfme', 'map_dir', 'map_artifacts', 'lotr', 'isengard', 'helms', 'sageini']
FORBIDDEN_SCOPE = ['db/', 'bridge/', 'tools/']

# Файлы, где доменные имена — это данные уборки/миграции, а не протёкший домен.
ALLOW_DOMAIN = {'db/legacy-drop.sql', 'bridge/legacy.json', 'tools/check.py'}

# Бюджет считается по строкам кода: пустые строки и комментарии не наказываются.
# Смысл — не дать ядру тихо обрасти логикой: новое место для логики это плагин.
LINE_BUDGET = {  # файл -> максимум строк кода
    # Ядро выросло не само: добавлен шаг 'job' (status/logs/wait/cancel/list) и
    # честный статус таймаута — решение от 17.12.2026, обосновано в
    # docs/jobs.md. Дальше расти этой цифре без такого же решения нельзя.
    'bridge/bridge.ps1': 1520,
    # Управление процессами вынесено из ядра: реестр заданий, ожидание с
    # прогрессом, чтение логов по байтам и встроенный C#-помощник (запуск с
    # выводом в файлы + Windows Job Object). C# живёт строкой, потому что
    # собирается Add-Type при первом задании, а не отдельной сборкой.
    'bridge/jobs.ps1': 1300,
    # Обновление и сверка схемы БД вынесены из ядра по тому же правилу: сравнение
    # версий, чистка исчезнувших файлов, откат ядра и проверка relay_schema_version
    # проверяются без сети (win_smoke), поэтому живут отдельным файлом.
    'bridge/update.ps1': 540,
}


def count_code_lines(path: Path) -> int:
    lines = strip_bom(read_bytes(path)).splitlines()
    return len([l for l in lines if l.strip() and not l.strip().startswith('#')])

DRIVE_TRAP = re.compile(r'\$([A-Za-z_][A-Za-z0-9_]*):(?![:\\])')
DRIVE_SAFE = {'env', 'script', 'global', 'local', 'private', 'function', 'variable',
              'using', 'scope', 'alias', 'args', 'input', 'this', 'psitem', 'error',
              'host'}


def read_bytes(path: Path) -> bytes:
    return path.read_bytes()


def check_encoding(path: Path, want_bom: bool) -> list[str]:
    src = read_bytes(path)
    out = []
    if want_bom and not src.startswith(b'\xef\xbb\xbf'):
        out.append('нет UTF-8 BOM (PowerShell 5.1 прочтёт файл как ANSI)')
    if b'\r\n' not in src:
        out.append('нет CRLF переводов строк')
    if re.search(rb'(?<!\r)\n', src):
        out.append('есть одиночные LF (нужен CRLF во всём файле)')
    return out


def strip_bom(src: bytes) -> str:
    return src.decode('utf-8-sig', errors='replace')


def check_drive_trap(text: str) -> list[str]:
    """PowerShell читает `$name:` как переменную с именем диска (`$env:`, `$script:`)."""
    out = []
    for i, line in enumerate(text.splitlines(), 1):
        if line.lstrip().startswith('#'):
            continue
        for m in DRIVE_TRAP.finditer(line):
            if m.group(1).lower() in DRIVE_SAFE:
                continue
            out.append(f'{i}: ${m.group(1)}: — двоеточие читается как имя диска, нужно ${{{m.group(1)}}}:')
    return out


PARAM_RE = re.compile(r'^\s*\[[A-Za-z0-9_.\[\], ]+\]\s*\$([A-Za-z_][A-Za-z0-9_]*)\s*(?:=|$)', re.M)


def check_shadowing(text: str) -> list[str]:
    """PowerShell нечувствителен к регистру: `$repo = <путь>` затирает параметр $Repo."""
    params = set(PARAM_RE.findall(text))
    out = []
    for name in sorted(params):
        for m in re.finditer(rf'^\s*\${name}\s*=\s*(.+?)\s*$', text, re.I | re.M):
            value = m.group(1)
            out.append(f'локальная ${name} затеняет параметр (значение: {value[:40]})')
    return out


def check_syntax(text: str, name: str) -> list[str]:
    try:
        from tree_sitter import Language, Parser
        import tree_sitter_powershell as tsp
    except ImportError:
        return ['нет tree_sitter: pip install tree_sitter tree_sitter_powershell']
    tree = Parser(Language(tsp.language())).parse(read_bytes(ROOT / name))
    out = []
    stack = [tree.root_node]
    while stack:
        node = stack.pop()
        if node.type == 'ERROR' or node.is_missing:
            row, col = node.start_point
            out.append(f'синтаксис: ERROR {node.type} в {row + 1}:{col + 1}')
        stack.extend(node.children)
    return out


def check_js() -> list[str]:
    """Node-файлы: только синтаксис. Если node нет — проверка пропускается, а не падает."""
    import shutil
    import subprocess
    node = shutil.which('node')
    if not node:
        print('   node не найден: синтаксис .mjs не проверен')
        return []
    out = []
    for path in sorted(ROOT.rglob('*.mjs')):
        if {'.venv', '.cache', 'node_modules', '.git'}.intersection(path.relative_to(ROOT).parts):
            continue
        rel = str(path.relative_to(ROOT))
        res = subprocess.run([node, '--check', str(path)], capture_output=True, text=True)
        if res.returncode != 0:
            first = (res.stderr.strip().splitlines() or ['?'])[-1]
            out.append(f'{rel}: синтаксис: {first[:160]}')
    return out


def check_channel_config() -> list[str]:
    path = ROOT / 'config' / 'channel.json'
    if not path.exists():
        return ['нет config/channel.json']
    try:
        doc = json.loads(path.read_text(encoding='utf-8'))
    except json.JSONDecodeError as exc:
        return [f'config/channel.json не разбирается: {exc}']
    if 'url' in doc or 'key' in doc or 'project' in doc:
        return ['config/channel.json: личные параметры Supabase не должны попадать в Git']
    if not doc.get('_note'):
        return ['config/channel.json: ожидается пояснение о локальной конфигурации']
    return []


def check_boundary() -> list[str]:
    out = []
    for scope in FORBIDDEN_SCOPE:
        for path in sorted((ROOT / scope).rglob('*')):
            if not path.is_file():
                continue
            rel = str(path.relative_to(ROOT)).replace('\\', '/')
            if rel in ALLOW_DOMAIN:
                continue
            text = strip_bom(read_bytes(path)).lower()
            for word in FORBIDDEN:
                if word in text:
                    out.append(f'{path.relative_to(ROOT)}: доменное слово "{word}" в ядре')
    return out


def check_version() -> list[str]:
    """bridge/version.json — единственное место, где объявлены версия и схема.

    Версия уже один раз жила константой в bridge.ps1, и по ней нельзя было
    отличить ПК с новой логикой от ПК без неё. Поэтому проверка не даёт вернуть
    константу обратно.
    """
    path = ROOT / 'bridge' / 'version.json'
    if not path.exists():
        return ['нет bridge/version.json: версия и номер схемы объявляются только там']
    try:
        doc = json.loads(strip_bom(read_bytes(path)))
    except json.JSONDecodeError as exc:
        return [f'bridge/version.json не разбирается: {exc}']
    out = []
    if not re.fullmatch(r'\d+\.\d+\.\d+', str(doc.get('version', ''))):
        out.append('bridge/version.json: version должен быть вида 1.2.3 (иначе не сравнить)')
    schema = doc.get('schema')
    if not isinstance(schema, int) or schema < 1:
        out.append('bridge/version.json: schema должен быть целым числом >= 1')
    if not doc.get('released'):
        out.append('bridge/version.json: нет поля released')
    for name in ('bridge/bridge.ps1', 'bridge/update.ps1', 'bridge/hosts.ps1'):
        text = strip_bom(read_bytes(ROOT / name))
        if re.search(r"RelayVersion\s*=\s*'\d", text):
            out.append(f'{name}: версия записана в коде, а не в version.json')
    return out


def check_budget() -> list[str]:
    out = []
    for name, limit in LINE_BUDGET.items():
        path = ROOT / name
        if not path.exists():
            continue
        lines = count_code_lines(path)
        total = len(strip_bom(read_bytes(path)).splitlines())
        print(f'   {name}: {lines} строк кода (всего {total})')
        if lines > limit:
            out.append(f'{name}: {lines} строк кода при бюджете {limit} — новое должно идти в плагины')
    return out


def check_plugins() -> list[str]:
    """Плагин — это либо project.ps1 (контракт v1), либо plugin.json.

    Дешёвая проверка: каталог без точки входа мост молча пропустит, а действие,
    объявленное в манифесте и не разобранное в коде, — это ответ «неизвестное
    действие» уже у человека. Ловим здесь, а не в проде.
    """
    out: list[str] = []
    root = ROOT / 'plugins'
    if not root.is_dir():
        return out
    for plugin_dir in sorted(p for p in root.iterdir() if p.is_dir()):
        rel = str(plugin_dir.relative_to(ROOT)).replace('\\', '/')
        entry = plugin_dir / 'project.ps1'
        decl = plugin_dir / 'plugin.json'
        if entry.is_file():
            out += check_script_plugin(f'{rel}/project.ps1', strip_bom(read_bytes(entry)))
        elif decl.is_file():
            out += check_declared_plugin(rel, decl)
        else:
            out.append(f'{rel}: нет ни project.ps1, ни plugin.json — мост не увидит плагин')
    return out


def check_script_plugin(rel: str, text: str) -> list[str]:
    out: list[str] = []
    for fn in ('Get-RelayManifest', 'Invoke-RelayStep'):
        if not re.search(r'function\s+' + fn + r'\b', text):
            out.append(f'{rel}: нет {fn} — плагин не загрузится')
    if not re.search(r'api\s*=\s*1\b', text):
        out.append(f'{rel}: манифест без api = 1 (контракт v1)')
    block = re.search(r'actions\s*=\s*@\(([^)]*)\)', text, re.S)
    if not block:
        out.append(f'{rel}: в манифесте нет списка actions')
        return out
    for action in re.findall(r"'([^']+)'", block.group(1)):
        if not re.search(r"'\s*" + re.escape(action) + r"'\s*\{", text):
            out.append(f'{rel}: действие {action} объявлено, но не разобрано')
    return out


def check_declared_plugin(rel: str, path: Path) -> list[str]:
    out: list[str] = []
    try:
        data = json.loads(read_bytes(path).decode('utf-8-sig'))
    except (OSError, ValueError) as exc:
        return [f'{rel}/plugin.json: не разбирается ({exc})']
    if data.get('api') != 1:
        out.append(f'{rel}/plugin.json: api != 1 (контракт v1)')
    if not isinstance(data.get('name'), str) or not data.get('name'):
        out.append(f'{rel}/plugin.json: нет name')
    actions = data.get('actions')
    if not isinstance(actions, dict) or not actions:
        out.append(f'{rel}/plugin.json: actions пустой или не объект')
        return out
    for action, step in actions.items():
        if not isinstance(step, dict) or 'action' not in step:
            out.append(f'{rel}/plugin.json: {action} — это не шаг (нет поля action)')
    return out


def main(argv: list[str]) -> int:
    with_syntax = '--no-syntax' not in argv
    problems: list[str] = []

    ps1 = sorted(p for p in ROOT.rglob('*.ps1') if not {'.venv', '.cache', 'node_modules', '.git'}.intersection(p.relative_to(ROOT).parts))
    for path in ps1:
        rel = str(path.relative_to(ROOT))
        issues = check_encoding(path, want_bom=True)
        if with_syntax:
            text = strip_bom(read_bytes(path))
            issues += check_syntax(text, rel)
            issues += check_drive_trap(text)
            issues += check_shadowing(text)
        for issue in issues:
            problems.append(f'{rel}: {issue}')

    for path in sorted(ROOT.rglob('*.bat')):
        rel = str(path.relative_to(ROOT))
        for issue in check_encoding(path, want_bom=False):
            problems.append(f'{rel}: {issue}')
        if read_bytes(path).startswith(b'\xef\xbb\xbf'):
            problems.append(f'{rel}: BOM в .bat ломает первую команду cmd')
        # cmd читает .bat в текущей кодовой странице, а chcp стоит уже после
        # разбора — кириллица и типографские тире в .bat превращаются в мусор.
        # Все человеческие сообщения живут в bridge.ps1.
        for i, line in enumerate(read_bytes(path).decode('utf-8', 'replace').splitlines(), 1):
            if any(ord(c) > 127 for c in line):
                problems.append(f'{rel}:{i}: не-ASCII в .bat ({line.strip()[:40]})')

    problems += check_channel_config()
    problems += check_version()
    problems += check_js()
    problems += check_boundary()
    problems += check_budget()
    problems += check_plugins()

    if problems:
        print(f'== проблем: {len(problems)}')
        for p in problems:
            print('  ', p)
        return 1
    print(f'ok: {len(ps1)} ps1, {len(list(ROOT.rglob("*.bat")))} bat, канал и границы в порядке')
    return 0


if __name__ == '__main__':
    raise SystemExit(main(sys.argv[1:]))
