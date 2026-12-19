"""Офлайн-тесты генератора SQL для relay_dispatch (без Windows и Supabase).

Проверяют то, что ломается чаще всего: три уровня экранирования
(SQL '' -> JSON \\" \\\\ \\n -> PowerShell). Round-trip: шаги -> SQL ->
парсинг SQL-литерала -> json.loads -> исходные шаги, байт-в-байт.
"""

import importlib.util
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location(
    "dispatch_sql", ROOT / "tools" / "dispatch_sql.py")
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

# Сложная строка: одинарная и двойная кавычки, обратные слеши и путь,
# кириллица, перенос строки, таб, dollar-quote, точка с запятой, комментарий, эмодзи.
COMPLEX = "it's \"quoted\" C:\\путь\\файл.txt — привет\nвторая строка\tс табом $$ ; -- /* */ 😀"


def extract_literal(sql: str, param: str) -> str:
    """Достаёт SQL-строковый литерал параметра ('' -> ')."""
    marker = f"{param} := '"
    start = sql.index(marker) + len(marker)
    out = []
    i = start
    while i < len(sql):
        ch = sql[i]
        if ch == "'":
            if i + 1 < len(sql) and sql[i + 1] == "'":
                out.append("'")
                i += 2
                continue
            return "".join(out)
        out.append(ch)
        i += 1
    raise AssertionError(f"незакрытый литерал {param}")


def roundtrip(steps, **kw):
    sql = mod.build_dispatch_sql(steps, **kw)
    return json.loads(extract_literal(sql, "p_steps")), sql


class RoundTripTests(unittest.TestCase):
    def test_simple(self):
        steps = [{"action": "ps", "code": "$env:COMPUTERNAME"}]
        got, _ = roundtrip(steps)
        self.assertEqual(got, steps)

    def test_complex_string_everywhere(self):
        steps = [
            {"action": "ps", "code": f"Write-Host '{COMPLEX}'"},
            {"action": "python", "code": f"print({COMPLEX!r})"},
            {"action": "file", "path": "C:\\путь\\файл.txt", "content": COMPLEX},
            {"action": "exec", "file": "cmd.exe", "args": ["/c", f"echo {COMPLEX}"]},
        ]
        got, _ = roundtrip(steps)
        self.assertEqual(got, steps)

    def test_backslash_not_double_escaped(self):
        # JSON-слой даёт C:\\Temp (два слеша в тексте), SQL-слой слеш не трогает.
        steps = [{"action": "ps", "code": "Get-ChildItem C:\\Temp"}]
        got, sql = roundtrip(steps)
        self.assertEqual(got, steps)
        self.assertIn("C:\\\\Temp", sql)  # в SQL-литерале ровно JSON-форма
        self.assertNotIn("C:\\\\\\\\Temp", sql)  # не четыре слеша

    def test_single_quote_doubled(self):
        steps = [{"action": "ps", "code": "Write-Host 'hi'"}]
        got, sql = roundtrip(steps)
        self.assertEqual(got, steps)
        self.assertIn("''hi''", sql)

    def test_cyrillic_stays_readable(self):
        steps = [{"action": "ps", "code": "Write-Host 'привет'"}]
        _, sql = roundtrip(steps)
        self.assertIn("привет", sql)
        self.assertNotIn("\\u043f", sql)

    def test_title_with_quotes(self):
        steps = [{"action": "ps", "code": "1"}]
        sql = mod.build_dispatch_sql(steps, title="проверка 'кавычек'")
        self.assertIn("проверка ''кавычек''", sql)

    def test_optional_params_omitted(self):
        sql = mod.build_dispatch_sql([{"action": "ps", "code": "1"}])
        self.assertNotIn("p_host", sql)
        self.assertNotIn("p_title", sql)
        self.assertNotIn("p_created_by", sql)
        sql = mod.build_dispatch_sql(
            [{"action": "ps", "code": "1"}], host="PC-1", title="t", created_by="me")
        self.assertIn("p_host := 'PC-1'", sql)
        self.assertIn("p_title := 't'", sql)
        self.assertIn("p_created_by := 'me'", sql)
        self.assertNotIn("p_continue_on_error", sql)

    def test_continue_on_error_flag(self):
        steps = [{"action": "ps", "code": "1"}]
        sql = mod.build_dispatch_sql(steps, continue_on_error=True)
        self.assertIn("p_continue_on_error := true", sql)
        self.assertEqual(json.loads(extract_literal(sql, "p_steps")), steps)


class ValidationTests(unittest.TestCase):
    def test_empty_array(self):
        with self.assertRaises(ValueError):
            mod.build_dispatch_sql([])

    def test_not_array(self):
        with self.assertRaises(ValueError):
            mod.build_dispatch_sql({"action": "ps"})

    def test_missing_action(self):
        with self.assertRaises(ValueError):
            mod.build_dispatch_sql([{"code": "1"}])

    def test_empty_action(self):
        with self.assertRaises(ValueError):
            mod.build_dispatch_sql([{"action": "  "}])

    def test_non_object_step(self):
        with self.assertRaises(ValueError):
            mod.build_dispatch_sql(["ps"])


class CliTests(unittest.TestCase):
    def run_cli(self, args, stdin=None):
        return subprocess.run(
            [sys.executable, str(ROOT / "tools" / "dispatch_sql.py"), *args],
            input=stdin, capture_output=True, text=True, encoding="utf-8")

    def test_cli_file(self):
        steps = [{"action": "ps", "code": COMPLEX}]
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "steps.json"
            path.write_text(json.dumps(steps, ensure_ascii=False), encoding="utf-8")
            res = self.run_cli([str(path), "--host", "PC-1", "--title", "тест",
                            "--continue-on-error"])
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(json.loads(extract_literal(res.stdout, "p_steps")), steps)
        self.assertIn("p_continue_on_error := true", res.stdout)

    def test_cli_stdin(self):
        steps = [{"action": "ps", "code": COMPLEX}]
        res = self.run_cli(["--host", "PC-1"],
                           stdin=json.dumps(steps, ensure_ascii=False))
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(json.loads(extract_literal(res.stdout, "p_steps")), steps)

    def test_cli_bad_json(self):
        res = self.run_cli([], stdin="{не json")
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("не JSON", res.stderr)

    def test_cli_empty_steps(self):
        res = self.run_cli([], stdin="[]")
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("пустой", res.stderr)


if __name__ == "__main__":
    unittest.main()
