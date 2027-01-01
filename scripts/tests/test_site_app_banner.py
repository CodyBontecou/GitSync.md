import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
from build_site import APP_BANNER, build


class AppBannerTest(unittest.TestCase):
    def test_every_built_page_has_one_banner_in_its_head(self):
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / 'site'
            build(ROOT / 'site', output)
            pages = list(output.rglob('*.html'))
            self.assertTrue(pages)
            for page in pages:
                html = page.read_text()
                self.assertEqual(html.count('name="apple-itunes-app"'), 1, page)
                self.assertIn(APP_BANNER, html.split('</head>')[0], page)


if __name__ == '__main__':
    unittest.main()
