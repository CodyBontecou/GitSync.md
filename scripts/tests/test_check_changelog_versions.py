"""Exercise scripts/check_changelog_versions.py against good and bad changelogs."""
from pathlib import Path
import contextlib
import importlib.util
import io
import os
import tempfile
import unittest
from unittest import mock

CHECKER = Path(__file__).resolve().parents[1] / 'check_changelog_versions.py'
spec = importlib.util.spec_from_file_location('check_changelog_versions', CHECKER)
cc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cc)

PBXPROJ = '''
		AAA /* Debug */ = {
			buildSettings = {
				MARKETING_VERSION = 9.9.9;
				PRODUCT_BUNDLE_IDENTIFIER = bontecou.Sync-md.widget;
			};
			name = Debug;
		};
		BBB /* Debug */ = {
	buildSettings = {
		"MARKETING_VERSION" = %s;
		"PRODUCT_BUNDLE_IDENTIFIER" = "bontecou.Sync-md";
	};
	name = Debug;
};
		CCC /* Release */ = {
	buildSettings = {
		"MARKETING_VERSION" = %s;
		"PRODUCT_BUNDLE_IDENTIFIER" = "bontecou.Sync-md";
	};
	name = Release;
};
'''

GRADLE = '''
android {
    defaultConfig {
        versionCode = 15
        versionName = "%s"
    }
    buildTypes { debug { versionNameSuffix = "-debug" } }
}
'''


class CheckChangelogVersionsTest(unittest.TestCase):
    def setUp(self):
        self._env = mock.patch.dict(os.environ, {'GITHUB_ACTIONS': 'false'})
        self._env.start()
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.write_ios('3.0.5', '3.0.5', '## [3.0.5]\n### Fixed\n- a\n\n## [3.0.4] - 2026-11-30\n- b\n')
        self.write_android('1.1.4', '## [1.1.4] - 2026-11-21\n- c\n')

    def tearDown(self):
        self.tmp.cleanup()
        self._env.stop()

    def write(self, rel, text):
        path = self.root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding='utf-8')

    def write_ios(self, debug, release, changelog):
        self.write(cc.IOS_PBXPROJ, PBXPROJ % (debug, release))
        self.write(cc.IOS_CHANGELOG, '# Changelog\n\nIntro.\n\n' + changelog)

    def write_android(self, version, changelog):
        self.write(cc.ANDROID_GRADLE, GRADLE % version)
        self.write(cc.ANDROID_CHANGELOG, '# Changelog\n\n' + changelog)

    def check(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = cc.main(['--root', str(self.root)])
        return code, out.getvalue()

    def test_passes_with_undated_entry_for_current_versions(self):
        code, out = self.check()
        self.assertEqual(code, 0, out)

    def test_ignores_widget_version(self):
        self.assertEqual(cc.ios_versions(PBXPROJ % ('3.0.5', '3.0.5')), ['3.0.5', '3.0.5'])

    def test_missing_ios_entry_says_what_to_add(self):
        self.write_ios('3.0.6', '3.0.6', '## [3.0.5]\n- a\n')
        code, out = self.check()
        self.assertEqual(code, 1)
        self.assertIn('Sync.md/CHANGELOG.md has no `## [3.0.6]` entry; add release notes for 3.0.6 (date optional)', out)

    def test_missing_android_entry_says_what_to_add(self):
        self.write_android('1.1.5', '## [1.1.4] - 2026-11-21\n- c\n')
        code, out = self.check()
        self.assertEqual(code, 1)
        self.assertIn('android/CHANGELOG.android.md has no `## [1.1.5]` entry; add release notes for 1.1.5', out)

    def test_rejects_unreleased_heading(self):
        self.write_ios('3.0.5', '3.0.5', '## [Unreleased]\n\n## [3.0.5]\n- a\n')
        code, out = self.check()
        self.assertEqual(code, 1)
        self.assertIn('has an `## [Unreleased]` heading', out)
        self.write_ios('3.0.5', '3.0.5', '## Unreleased\n\n## [3.0.5]\n- a\n')
        self.assertEqual(self.check()[0], 1)

    def test_entry_under_unreleased_does_not_count(self):
        self.write_android('1.1.5', '## [Unreleased]\n### 1.1.5\n- c\n')
        code, out = self.check()
        self.assertEqual(code, 1)
        self.assertIn('no `## [1.1.5]` entry', out)

    def test_heading_forms_and_numeric_versions(self):
        for heading in ('[3.0.5] - 2026-12-02', '3.0.5 - 2026-12-02', '[3.0.5](https://x/compare)', 'v3.0.5'):
            self.assertEqual(cc.heading_version(heading), '3.0.5', heading)
        self.assertIsNone(cc.heading_version('[Unreleased]'))
        self.assertEqual(cc.version_key('3.0'), cc.version_key('3.0.0'))
        self.write_ios('3.0', '3.0', '## [3.0.0]\n- a\n')
        self.assertEqual(self.check()[0], 0)

    def test_mismatched_configurations_fail(self):
        self.write_ios('3.0.5', '3.0.6', '## [3.0.6]\n- a\n## [3.0.5]\n- b\n')
        code, out = self.check()
        self.assertEqual(code, 1)
        self.assertIn('different versions (3.0.5, 3.0.6)', out)

    def test_real_repository_passes(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = cc.main([])
        self.assertEqual(code, 0, out.getvalue())


if __name__ == '__main__':
    unittest.main()
