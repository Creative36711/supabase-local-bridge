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
            'relay_claim', 'relay_register', 'relay_dispatch', 'relay_report']))
        for name in functions:
            pattern = r'create or replace function ' + name + r'\([\s\S]*?\n\$\$;'
            self.assertEqual(re.search(pattern, canonical).group(), re.search(pattern, upgrade).group(), name)

    def test_upgrade_matches_discovery_view(self):
        canonical = (ROOT / 'db/channel.sql').read_text()
        upgrade = (ROOT / 'db/multi-pc.sql').read_text()
        pattern = r'create or replace view relay_computers[\s\S]*?from relay_hosts h;'
        self.assertEqual(re.search(pattern, canonical).group(), re.search(pattern, upgrade).group())
