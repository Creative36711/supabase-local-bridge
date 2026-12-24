"""Keep the standalone upgrade's RPC definitions identical to the fresh schema."""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parent.parent


class SchemaTests(unittest.TestCase):
    def test_upgrade_matches_canonical_functions(self):
        canonical = (ROOT / 'db/channel.sql').read_text()
        upgrade = (ROOT / 'db/multi-pc.sql').read_text()
        functions = re.findall(r'create or replace function (relay_\w+)\([\s\S]*?\n\$\$;', upgrade)
        self.assertEqual(len(functions), len(set(functions)), 'функция объявлена дважды')
        # relay_report тоже в списке: без него старый канал не знал бы статус timeout
        self.assertEqual(sorted(set(functions)), sorted([
            'relay_authorize', 'relay_enroll', 'relay_hello', 'relay_bye',
            'relay_claim', 'relay_step', 'relay_register', 'relay_dispatch', 'relay_report',
            'relay_wait', 'relay_schema_version']))
        for name in functions:
            pattern = r'create or replace function ' + name + r'\([\s\S]*?\n\$\$;'
            self.assertEqual(re.search(pattern, canonical).group(), re.search(pattern, upgrade).group(), name)

    def test_upgrade_matches_discovery_view(self):
        canonical = (ROOT / 'db/channel.sql').read_text()
        upgrade = (ROOT / 'db/multi-pc.sql').read_text()
        pattern = r'create or replace view relay_computers[\s\S]*?from relay_hosts h;'
        self.assertEqual(re.search(pattern, canonical).group(), re.search(pattern, upgrade).group())


class SchemaVersionTests(unittest.TestCase):
    """Версия схемы живёт в двух местах и обязана совпадать.

    Код объявляет в bridge/version.json, сколько схемы ему нужно; SQL ставит
    эту же цифру в relay_schema. Если они разъедутся, мост будет ждать схему,
    которой никто не выпускал, — и предупреждение станет вечным.
    """

    def read(self, name):
        return (ROOT / name).read_text(encoding='utf-8')

    def stamped(self, name):
        text = self.read(name).replace('\r\n', '\n')
        found = re.search(r'insert into relay_schema \(id, version, applied_at\)\s*\nvalues \(1, (\d+),', text)
        self.assertIsNotNone(found, f'{name}: нет отметки версии схемы')
        return int(found.group(1))

    def test_code_and_schema_versions_match(self):
        import json
        code = json.loads(self.read('bridge/version.json'))
        for name in ('db/channel.sql', 'db/multi-pc.sql'):
            self.assertEqual(self.stamped(name), code['schema'], f'{name}: версия схемы расходится с version.json')

    def test_version_json_is_comparable(self):
        import json
        code = json.loads(self.read('bridge/version.json'))
        self.assertRegex(code['version'], r'^\d+\.\d+\.\d+$')
        self.assertIsInstance(code['schema'], int)

    def test_no_hardcoded_version_in_core(self):
        """Версия из кода переезжала бы в двух местах — ровно этого не надо."""
        for name in ('bridge/bridge.ps1', 'bridge/update.ps1', 'bridge/hosts.ps1'):
            text = self.read(name)
            self.assertIsNone(re.search(r"RelayVersion\s*=\s*'\d", text), f'{name}: версия записана в коде')

    def test_schema_function_is_readable_by_bridge_only_as_number(self):
        text = self.read('db/channel.sql')
        self.assertIn('grant execute on function relay_schema_version() to anon', text)
        self.assertIn('revoke all on table relay_schema', text)
