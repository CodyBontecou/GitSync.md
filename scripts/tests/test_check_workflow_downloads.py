"""Exercise scripts/check_workflow_downloads.py against good and bad steps."""
from pathlib import Path
import contextlib
import importlib.util
import io
import tempfile
import unittest

CHECKER = Path(__file__).resolve().parents[1] / 'check_workflow_downloads.py'
spec = importlib.util.spec_from_file_location('check_workflow_downloads', CHECKER)
checker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(checker)


def step(script, style='|'):
    body = '\n'.join('          ' + line for line in script.split('\n'))
    return f'jobs:\n  a:\n    steps:\n      - name: Step\n        run: {style}\n{body}\n      - name: Next\n        run: echo done\n'


class RunsDownload(unittest.TestCase):
    def test_rejected(self):
        for script in (
            'export INSTALL_DIR="$HOME/.local/bin"\ncurl -fsSL https://example.com/install | bash',
            'curl -fsSL https://example.com/install | sudo -E bash -s -- --yes',
            'curl -fsSL https://example.com/install | env A=b /bin/sh',
            'curl -fsSL https://example.com/install \\\n  | bash',
            'curl -fsSL https://example.com/install |\n  bash',
            'curl -fsSL https://example.com/install.gz | gunzip | sh',
            'wget -qO- https://example.com/install | sh',
            'curl -fsSL https://example.com/install.py | python3 -',
            'curl -fsSL "https://example.com/install?a=1;b=2" | bash',
            'bash <(curl -fsSL https://example.com/install)',
            'bash -c "$(curl -fsSL https://example.com/install)"',
            'eval "$(curl -fsSL https://example.com/env)"',
            'source <(curl -fsSL https://example.com/env)',
        ):
            with self.subTest(script=script):
                self.assertEqual([line for line, _ in checker.check(step(script))], [6])

    def test_single_line_and_folded_runs(self):
        self.assertTrue(checker.check('    steps:\n      - run: curl https://example.com/i | bash\n'))
        self.assertTrue(checker.check(step('curl https://example.com/i\n| bash', style='>-')))


class SavesDownload(unittest.TestCase):
    def test_rejected_without_a_check(self):
        for script in (
            'curl -fsSL https://example.com/tool -o tool\nchmod +x tool',
            'curl -fsSLo tool https://example.com/tool',
            'curl -fsSLO https://example.com/tool',
            'curl --output "$RUNNER_TEMP/tool" https://example.com/tool',
            'curl -fsSL https://example.com/tool > tool',
            'curl -fsSL "https://example.com/tool?a=1&b=2" -o tool',
            'wget https://example.com/tool',
            'if ! curl -fsSLo tool https://example.com/tool; then exit 1; fi',
            # A digest that is only printed, or checked before the download, proves nothing.
            'curl -fsSLo tool https://example.com/tool\nsha256sum tool',
            'echo "$SHA  tool" | sha256sum --check -\ncurl -fsSLo tool https://example.com/tool',
            'curl -fsSLo tool https://example.com/tool\n# sha256sum --check sums',
        ):
            with self.subTest(script=script):
                self.assertEqual(len(checker.check(step(script))), 1)

    def test_accepted_with_a_check(self):
        for verify in ('sha256sum --check --strict -', 'sha256sum -c -', 'shasum -a 256 -c -'):
            with self.subTest(verify=verify):
                script = f'curl -fsSL -o tool \\\n  https://example.com/tool\necho "$SHA  tool" | {verify}\n./tool'
                self.assertEqual(checker.check(step(script)), [])

    def test_a_check_in_another_step_does_not_count(self):
        text = step('curl -fsSLo tool https://example.com/tool') + '      - run: sha256sum --check sums\n'
        self.assertEqual(len(checker.check(text)), 1)


class Allowed(unittest.TestCase):
    def test_api_calls_and_mentions(self):
        for script in (
            'RESPONSE=$(curl -fsS --max-time 30 -X POST "$URL" --data-binary "@body.json")\necho "$RESPONSE" | jq .',
            'curl -fsS https://example.com/status | jq -r .state',
            'curl -fsS -o /dev/null https://example.com',
            'curl --version',
            'brew install wget',
            '# curl https://example.com/install | bash\necho ok',
            'curl -fsS https://example.com/status; bash scripts/build.sh',
        ):
            with self.subTest(script=script):
                self.assertEqual(checker.check(step(script)), [])


class Main(unittest.TestCase):
    def run_main(self, *args):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = checker.main(*args)
        return code, out.getvalue()

    def test_repository_workflows_pass(self):
        code, output = self.run_main()
        self.assertEqual(code, 0, output)

    def test_reports_file_and_line(self):
        with tempfile.TemporaryDirectory() as folder:
            Path(folder, 'bad.yml').write_text(step('curl https://example.com/i | bash'))
            code, output = self.run_main(folder)
        self.assertEqual(code, 1)
        self.assertIn('bad.yml:6', output)

    def test_an_empty_folder_is_an_error(self):
        with tempfile.TemporaryDirectory() as folder:
            self.assertEqual(self.run_main(folder)[0], 1)


if __name__ == '__main__':
    unittest.main()
