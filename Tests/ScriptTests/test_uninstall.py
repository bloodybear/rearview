"""Run filesystem contracts in isolated fixtures; never reset host TCC or apps."""
import json
import os
from pathlib import Path
import plistlib
import pty
import subprocess
import tempfile
import unittest
import zipfile

SCRIPT = Path(__file__).resolve().parents[2] / 'scripts' / 'uninstall.sh'
BUNDLE = 'io.github.bloodybear.rearview'
DEV = BUNDLE + '.dev'
BACKEND = r'''#!/usr/bin/env python3
import json, os, pathlib, plistlib, shutil, sys
r=pathlib.Path(__file__).parent
act,bundle,*args=sys.argv[1:]
c=json.loads((r/'config.json').read_text())
with (r/'actions.jsonl').open('a') as f: f.write(json.dumps([act,bundle,args])+'\n')
if act in c.get('fail',[]): sys.exit(1)
domain=r/'domains'/f'{bundle}.plist'
processes=json.loads((r/'processes.json').read_text())
if act=='language': print(c.get('language','en'))
elif act=='running-paths': print('\n'.join(p['path'] for p in processes if p['bundle']==bundle))
elif act=='processes': print(json.dumps([p for p in processes if p['bundle']==bundle]))
elif act=='terminate': (r/'processes.json').write_text(json.dumps([p for p in processes if p['bundle']!=bundle]))
elif act=='unregister':
    if not args[0]: sys.exit(1)
    info=pathlib.Path(args[0])/'Contents/Info.plist'
    if plistlib.loads(info.read_bytes()).get('RearviewUninstallProtocol')!=1: sys.exit(1)
    (r/'login'/bundle).unlink(missing_ok=True)
elif act=='has-defaults': sys.exit(0 if domain.exists() else 1)
elif act=='export-defaults': shutil.copy2(domain,args[0])
elif act=='delete-defaults':
    domain.unlink()
    (r/'home/Library/Preferences'/f'{bundle}.plist').unlink(missing_ok=True)
elif act=='permissions':
    (r/'permissions'/bundle).unlink(missing_ok=True)
    if c.get('relaunch'): (r/'processes.json').write_text(json.dumps([{'bundle':bundle,'pid':303,'path':'restarted'}]))
elif act=='open-login-settings': pass
else: sys.exit(2)
'''

class UninstallTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='rearview-uninstall-test-')
        self.root = Path(self.temp.name)
        (self.root / '.rearview-uninstall-fixture').write_text('RearviewUninstallFixture')
        self.backend = self.root / 'backend'
        self.backend.write_text(BACKEND)
        self.backend.chmod(0o755)
        self.config = {'language': 'en', 'fail': []}
        self.write_config()
        (self.root / 'processes.json').write_text('[]')
        for directory in ['domains', 'login', 'permissions', 'home', 'Applications', 'tmp']:
            (self.root / directory).mkdir()
        self.app = self.create_app(BUNDLE, 'Rearview.app')
        self.dev_app = self.create_app(DEV, 'Rearview-dev.app')
        for bundle in [BUNDLE, DEV]:
            (self.root / 'domains' / f'{bundle}.plist').write_bytes(plistlib.dumps({'setting': bundle, 'overlayOpacity': .45}))
            (self.root / 'login' / bundle).write_text('registered')
            (self.root / 'permissions' / bundle).write_text('granted')
            for path in self.state_paths(bundle):
                if path.suffix == '.plist':
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.write_bytes((self.root / 'domains' / f'{bundle}.plist').read_bytes())
                else:
                    path.mkdir(parents=True, exist_ok=True)
                    (path / 'data').write_text(bundle)
        self.shared = [self.root / 'home/Library/Application Support/Rearview/ProfilingReports',
                       self.root / 'home/Library/Application Support/Rearview/DebugCaptureTranscripts',
                       self.root / 'tmp/RearviewDiagnosticExports', self.root / 'tmp/RearviewPresentationTrace',
                       self.root / 'tmp/RearviewDiagnosticReview-test']
        for path in self.shared:
            path.mkdir(parents=True)
            (path / 'data').write_text('shared')
        self.export = self.root / 'home/Documents/Rearview/my-image.png'
        self.export.parent.mkdir(parents=True)
        self.export.write_text('user export')
        (self.root / 'processes.json').write_text(json.dumps([
            {'bundle': BUNDLE, 'pid': 101, 'path': str(self.app)},
            {'bundle': DEV, 'pid': 202, 'path': str(self.dev_app)}]))
        self.env = dict(os.environ, REARVIEW_UNINSTALL_TEST_ROOT=str(self.root))

    def tearDown(self):
        self.temp.cleanup()

    def create_app(self, bundle, name, directory=None):
        app = (directory or self.root / 'Applications') / name
        (app / 'Contents').mkdir(parents=True)
        (app / 'Contents/Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier': bundle, 'RearviewUninstallProtocol': 1}))
        return app

    def state_paths(self, bundle):
        library = self.root / 'home/Library'
        return [library / 'Preferences' / f'{bundle}.plist', library / 'Saved Application State' / f'{bundle}.savedState',
                library / 'Application Support' / bundle, library / 'Caches' / bundle, library / 'HTTPStorages' / bundle]

    def write_config(self):
        (self.root / 'config.json').write_text(json.dumps(self.config))

    def run_script(self, *args):
        return subprocess.run(['/bin/zsh', str(SCRIPT), *args], env=self.env, text=True, capture_output=True)

    def actions(self):
        path = self.root / 'actions.jsonl'
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def test_default_removes_only_rearview_and_keeps_recoverable_preferences(self):
        result = self.run_script('--yes')
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertFalse(self.app.exists())
        self.assertTrue(self.dev_app.exists())
        self.assertTrue(all(not p.exists() for p in self.state_paths(BUNDLE)))
        self.assertTrue(all(p.exists() for p in self.state_paths(DEV)))
        self.assertFalse((self.root / 'permissions' / BUNDLE).exists())
        self.assertTrue((self.root / 'permissions' / DEV).exists())
        self.assertEqual(json.loads((self.root / 'processes.json').read_text())[0]['bundle'], DEV)
        self.assertTrue(self.export.exists())
        self.assertTrue(all(p.exists() for p in self.shared))
        backups = list((self.root / 'home/.Trash').glob('*/preferences.plist'))
        self.assertEqual(len(backups), 1)
        self.assertEqual(plistlib.loads(backups[0].read_bytes())['setting'], BUNDLE)
        actions = [a[0] for a in self.actions()]
        self.assertLess(actions.index('export-defaults'), actions.index('delete-defaults'))
        self.assertTrue((backups[0].parent / 'manifest.txt').exists())
        self.assertNotIn('일반 버전', result.stdout)

    def test_force_alias_skips_confirmation(self):
        result = self.run_script('-f')
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertFalse(self.app.exists())
        self.assertTrue(self.dev_app.exists())
        self.assertIn('delete-defaults', [a[0] for a in self.actions()])

    def test_development_reset_preserves_app_and_permissions(self):
        result = self.run_script('dev', '--yes', '--keep-app', '--keep-permissions', '--lang', 'ko')
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertIn('Rearview 개발 버전', result.stdout)
        self.assertTrue(self.dev_app.exists())
        self.assertTrue(self.app.exists())
        self.assertFalse((self.root / 'domains' / f'{DEV}.plist').exists())
        self.assertTrue((self.root / 'permissions' / DEV).exists())
        self.assertFalse(any(a[0] == 'permissions' for a in self.actions()))

    def test_dry_run_has_no_mutating_effects(self):
        before = {str(p.relative_to(self.root)): p.read_bytes() for p in self.root.rglob('*') if p.is_file()}
        result = self.run_script('dev', '--dry-run', '--include-shared', '--yes', '--lang', 'ja')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('Rearview 開発版', result.stdout)
        self.assertTrue(all(a[0] in ['language', 'running-paths', 'processes'] for a in self.actions()))
        for path, content in before.items(): self.assertEqual((self.root / path).read_bytes(), content)
        self.assertFalse((self.root / 'home/.Trash').exists())

    def test_shared_cleanup_is_explicit_and_user_exports_stay(self):
        result = self.run_script('--yes', '--include-shared')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(all(not p.exists() for p in self.shared))
        self.assertTrue(self.export.exists())

    def test_mismatched_identity_is_rejected_before_effects(self):
        result = self.run_script('--yes', '--app-path', str(self.dev_app))
        self.assertEqual(result.returncode, 2)
        self.assertTrue(self.dev_app.exists())
        self.assertFalse(any(a[0] in ['unregister', 'terminate', 'delete-defaults', 'permissions'] for a in self.actions()))

    def test_multiple_copies_require_explicit_path(self):
        second = self.create_app(BUNDLE, 'Rearview.app', self.root / 'home/Applications')
        result = self.run_script('--yes')
        self.assertEqual(result.returncode, 2)
        self.assertTrue(self.app.exists() and second.exists())
        result = self.run_script('--dry-run', '--app-path', str(second))
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_old_bundle_without_cleanup_protocol_requires_manual_work(self):
        info_path = self.app / 'Contents/Info.plist'
        info = plistlib.loads(info_path.read_bytes())
        info.pop('RearviewUninstallProtocol')
        info_path.write_bytes(plistlib.dumps(info))
        result = self.run_script('--yes')
        self.assertEqual(result.returncode, 1)
        self.assertTrue(self.app.exists())
        self.assertTrue((self.root / 'domains' / f'{BUNDLE}.plist').exists())
        self.assertIn('login item', result.stderr)

    def test_missing_bundle_does_not_claim_unverified_login_cleanup(self):
        import shutil
        shutil.rmtree(self.app)
        (self.root / 'processes.json').write_text('[]')
        result = self.run_script('--yes')
        self.assertEqual(result.returncode, 1)
        self.assertTrue((self.root / 'domains' / f'{BUNDLE}.plist').exists())

    def test_login_failure_in_automation_preserves_files(self):
        self.config['fail'] = ['unregister']; self.write_config()
        result = self.run_script('--yes')
        self.assertEqual(result.returncode, 1)
        self.assertTrue(self.app.exists())
        self.assertTrue((self.root / 'domains' / f'{BUNDLE}.plist').exists())
        self.assertFalse(any(a[0] == 'open-login-settings' for a in self.actions()))

    def test_backup_failure_never_deletes_preferences_or_app(self):
        self.config['fail'] = ['export-defaults']; self.write_config()
        result = self.run_script('--yes')
        self.assertEqual(result.returncode, 1)
        self.assertTrue(self.app.exists())
        self.assertTrue((self.root / 'domains' / f'{BUNDLE}.plist').exists())
        self.assertFalse(any(a[0] == 'delete-defaults' for a in self.actions()))

    def test_quit_failure_stops_before_data_removal(self):
        self.config['fail'] = ['terminate']; self.write_config()
        result = self.run_script('--yes')
        self.assertEqual(result.returncode, 1)
        self.assertTrue(self.app.exists())
        self.assertFalse(any(a[0] == 'delete-defaults' for a in self.actions()))

    def test_permission_failure_is_reported_as_partial(self):
        self.config['fail'] = ['permissions']; self.write_config()
        result = self.run_script('--yes')
        self.assertEqual(result.returncode, 1)
        self.assertTrue((self.root / 'permissions' / BUNDLE).exists())
        self.assertTrue(any(a[0] == 'permissions' and a[1] == BUNDLE for a in self.actions()))

    def test_relaunch_is_partial_and_preserves_app_bundle(self):
        self.config['relaunch'] = True; self.write_config()
        result = self.run_script('--yes')
        self.assertEqual(result.returncode, 1)
        self.assertTrue(self.app.exists())
        self.assertIn('relaunched', result.stderr)

    def test_absent_app_dry_run_and_missing_processes_are_safe(self):
        import shutil
        shutil.rmtree(self.app)
        (self.root / 'processes.json').write_text('[]')
        result = self.run_script('--dry-run')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('not found', result.stdout)
        self.assertFalse(any(a[0] in ['terminate', 'unregister', 'delete-defaults'] for a in self.actions()))

    def test_fixture_mode_rejects_paths_outside_its_root(self):
        with tempfile.TemporaryDirectory(prefix='other-uninstall-fixture-') as external:
            app = self.create_app(BUNDLE, 'Rearview.app', Path(external))
            result = self.run_script('--yes', '--app-path', str(app))
            self.assertEqual(result.returncode, 2)
            self.assertTrue(app.exists())
            self.assertFalse(any(a[0] == 'unregister' for a in self.actions()))

    def test_missing_settings_are_idempotent(self):
        (self.root / 'domains' / f'{BUNDLE}.plist').unlink()
        self.state_paths(BUNDLE)[0].unlink()
        result = self.run_script('--yes')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(any(a[0] == 'delete-defaults' for a in self.actions()))

    def test_noninteractive_requires_explicit_yes(self):
        result = self.run_script()
        self.assertEqual(result.returncode, 2)
        self.assertTrue(self.app.exists())

    def test_language_override_and_unsupported_fallback(self):
        self.config['language'] = 'unsupported'; self.write_config()
        result = self.run_script('--help')
        self.assertEqual(result.returncode, 0)
        self.assertIn('Default target: Rearview.', result.stdout)
        result = self.run_script('--help', '--lang', 'ko')
        self.assertIn('기본 대상: Rearview.', result.stdout)
        self.assertNotIn('일반 버전', result.stdout)
        self.assertEqual(self.run_script('--lang', 'bad').returncode, 2)
        self.assertEqual(self.run_script('--app-path').returncode, 2)

    def test_release_uploads_snapshot_and_keeps_old_resume_compatible(self):
        release = SCRIPT.with_name('release.sh').read_text()
        function = release.split('load_packaged_whats_new() {', 1)[1].split('\nverify_sparkle_key()', 1)[0]
        function = 'load_packaged_whats_new() {' + function
        archive = self.root / 'archive.zip'
        with zipfile.ZipFile(archive, 'w') as z:
            z.writestr('Rearview.app/Contents/Info.plist', '<plist/>')
        snapshot = self.root / 'uninstall.sh'
        snapshot.write_text('snapshotted tool')
        command = 'set -eu; MODE=resume; RELEASE_DIR="$1"; RELEASE_ARCHIVE="$2"; typeset -a MEDIA_ASSETS UPLOAD_MEDIA BUNDLED_IMAGES; fail() { exit 9; }; ' + function + '\nload_packaged_whats_new\nprintf "%s" "${(j:,:)UPLOAD_MEDIA}"'
        result = subprocess.run(['/bin/zsh', '-c', command, 'test', str(self.root), str(archive)], text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, str(snapshot))
        snapshot.unlink()
        result = subprocess.run(['/bin/zsh', '-c', command, 'test', str(self.root), str(archive)], text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, '')

    def test_confirmation_cancel_returns_130_without_changes(self):
        master, slave = pty.openpty()
        try:
            process = subprocess.Popen(['/bin/zsh', str(SCRIPT)], env=self.env, stdin=slave, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            os.write(master, b'n\n')
            stdout, stderr = process.communicate(timeout=10)
            self.assertEqual(process.returncode, 130, stdout + stderr)
            self.assertTrue(self.app.exists())
            self.assertFalse(any(a[0] == 'unregister' for a in self.actions()))
        finally:
            os.close(master); os.close(slave)

if __name__ == '__main__': unittest.main()
