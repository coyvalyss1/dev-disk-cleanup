"""Regression checks use disposable fixture paths, never the user's HOME."""
import os
from pathlib import Path
import subprocess
import tempfile
import time
import unittest


SOURCE = (Path(__file__).resolve().parents[1] / 'dev-disk-cleanup.sh').read_text()


class CleanupTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.env = dict(os.environ, CLEANUP_TEST_ROOT=str(self.root),
                        CLEANUP_TMP_ROOT=str(self.root / 'tmp'))
        self.env.pop('DEV_DISK_CLEANUP_CONFIG', None)

    def config(self, body):
        # The script's default config path is under $HOME, which run_cleanup
        # redirects to the fixture root.
        return self.write('.config/dev-disk-cleanup/config.sh', body)

    def failing_hook(self):
        hook = self.write('hook.sh', '#!/bin/bash\nexit 23\n', True)
        self.config(f'ARCHIVE_HOOK="{hook}"\n')

    def write(self, name, content, executable=False):
        p = self.root / name
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(content)
        if executable:
            p.chmod(0o700)
        return p

    def run_cleanup(self, *args):
        # Redirect path references only; do not repurpose HOME. Stub the two
        # commands that otherwise operate beyond those explicit target paths.
        script = SOURCE.replace('$HOME', '$CLEANUP_TEST_ROOT')
        script = script.replace('set -uo pipefail',
                                'set -uo pipefail\nxcrun() { return 0; }\nnpm() { return 0; }', 1)
        path = self.write('cleanup-under-test.sh', script)
        return subprocess.run(['/bin/bash', str(path), *args], env=self.env,
                              capture_output=True, text=True, timeout=20)

    def git(self, cwd, *args):
        subprocess.run(['git', '-C', str(cwd), '-c', 'user.name=t', '-c', 'user.email=t@example.invalid',
                        '-c', 'init.defaultBranch=main', *args], check=True, capture_output=True, text=True)

    def worktree_fixture(self):
        origin = self.root / 'origin.git'
        self.git(self.root, 'init', '--bare', str(origin))
        repo = self.root / 'repo'
        self.git(self.root, 'clone', str(origin), str(repo))
        self.write('repo/.gitignore', 'node_modules/\n.env\n')
        self.write('repo/a.txt', 'a')
        self.git(repo, 'add', '.')
        self.git(repo, 'commit', '-m', 'base')
        self.git(repo, 'push', 'origin', 'HEAD:main')
        self.git(repo, 'remote', 'set-head', 'origin', 'main')
        wts = {}
        for name in ['merged', 'unmerged', 'dirty', 'envfile', 'recent', 'detached']:
            wt = self.root / f'wt-{name}'
            if name == 'detached':
                self.git(repo, 'worktree', 'add', '--detach', str(wt))
            else:
                self.git(repo, 'worktree', 'add', '-b', f'feat/{name}', str(wt))
            wts[name] = wt
        self.write('wt-merged/node_modules/pkg/index.js', 'x')
        for name in ['unmerged', 'detached']:
            self.write(f'wt-{name}/b.txt', f'work on {name}')
            self.git(wts[name], 'add', '.')
            self.git(wts[name], 'commit', '-m', 'work')
        self.write('wt-dirty/a.txt', 'changed')
        self.write('wt-envfile/.env', 'SECRET=1')
        old = time.time() - 30 * 86400
        for name, wt in wts.items():
            if name == 'recent':
                continue
            for p in wt.rglob('*'):
                os.utime(p, (old, old), follow_symlinks=False)
            os.utime(wt, (old, old))
        return repo, wts

    def test_worktrees_removed_only_when_nothing_can_be_lost(self):
        repo, wts = self.worktree_fixture()
        self.config(f'WORKTREE_REPOS=("{repo}")\n')
        out = self.run_cleanup('--force').stdout
        self.assertFalse(wts['merged'].exists(), out)            # merged, idle, only node_modules ignored
        for keep in ['unmerged', 'dirty', 'envfile', 'recent', 'detached']:
            self.assertTrue(wts[keep].exists(), keep)
        self.assertIn('need a person', out)

        self.config(f'WORKTREE_REPOS=("{repo}")\nWORKTREE_INCLUDE_UNMERGED=true\n')
        self.run_cleanup('--force')
        self.assertFalse(wts['unmerged'].exists())                # its commit lives on feat/unmerged
        branches = subprocess.run(['git', '-C', str(repo), 'branch', '--list', 'feat/unmerged'],
                                  capture_output=True, text=True).stdout
        self.assertIn('feat/unmerged', branches)
        for keep in ['dirty', 'envfile', 'recent', 'detached']:   # detached commit is on no branch
            self.assertTrue(wts[keep].exists(), keep)

    def test_target_pass_uses_shorter_windows_only_when_below_target(self):
        repo, wts = self.worktree_fixture()
        three_days = time.time() - 3 * 86400
        for p in [*wts['recent'].rglob('*'), wts['recent']]:
            os.utime(p, (three_days, three_days), follow_symlinks=False)
        self.config(f'WORKTREE_REPOS=("{repo}")\nTHRESHOLD_GB=0\nTARGET_FREE_GB=0\n')
        self.run_cleanup('--force')
        self.assertTrue(wts['recent'].exists())                  # 3 days < 7-day window
        self.config(f'WORKTREE_REPOS=("{repo}")\nTHRESHOLD_GB=0\nTARGET_FREE_GB=100000\n')
        out = self.run_cleanup('--force').stdout
        self.assertIn('Target pass', out)
        self.assertFalse(wts['recent'].exists())                 # target pass: 2-day window
        self.assertTrue(wts['dirty'].exists())                   # safety rules unchanged
        self.assertIn('Still below the 100000 GiB target', out)

    def test_if_below_runs_only_under_trigger_and_respects_cooldown(self):
        self.config('LOW_SPACE_TRIGGER_GB=0\n')
        quiet = self.run_cleanup('--if-below')
        self.assertEqual(quiet.returncode, 0)
        self.assertNotIn('Disk cleanup started', quiet.stdout)       # plenty of space: silent
        self.config('LOW_SPACE_TRIGGER_GB=100000\nLOW_SPACE_COOLDOWN_MIN=30\n')
        first = self.run_cleanup('--if-below')
        self.assertIn('low_space_trigger=true', first.stdout)
        second = self.run_cleanup('--if-below')
        self.assertNotIn('Disk cleanup started', second.stdout)      # within the cooldown

    def test_concurrent_run_exits_without_cleaning(self):
        (self.root / 'Library/Logs/dev-disk-cleanup/.lock').mkdir(parents=True)
        result = self.run_cleanup()
        self.assertIn('Another cleanup is running', result.stdout)
        self.assertNotIn('Disk cleanup started', result.stdout)

    def test_claude_code_keeps_current_and_previous_version(self):
        for v in ['2.1.9', '2.1.10', '2.1.11', '2.1.12']:
            self.write(f'.local/share/claude/versions/{v}', 'x' * 4096)
        (self.root / '.local/bin').mkdir(parents=True)
        os.symlink(self.root / '.local/share/claude/versions/2.1.11', self.root / '.local/bin/claude')
        self.run_cleanup()
        left = sorted(p.name for p in (self.root / '.local/share/claude/versions').iterdir())
        self.assertEqual(left, ['2.1.10', '2.1.11', '2.1.12'])  # previous, current, newer download

    def test_old_xcode_archives_removed_only_when_enabled(self):
        old = self.write('Library/Developer/Xcode/Archives/2026-11-01/App 1.xcarchive/Info.plist', 'x' * 4096).parent
        new = self.write('Library/Developer/Xcode/Archives/2026-12-04/App 2.xcarchive/Info.plist', 'x' * 4096).parent
        ten_days = time.time() - 10 * 86400
        for p in [old, *old.rglob('*')]:
            os.utime(p, (ten_days, ten_days))
        self.config('THRESHOLD_GB=0\n')
        self.run_cleanup('--force')
        self.assertTrue(old.exists())                         # default keeps every archive
        self.config('THRESHOLD_GB=0\nXCODE_ARCHIVE_STALE_DAYS=2\n')
        self.run_cleanup('--force')
        self.assertFalse(old.exists())
        self.assertFalse(old.parent.exists())                 # emptied date folder removed
        self.assertTrue(new.exists())

    def test_simulators_judged_by_folder_activity_when_boot_time_missing(self):
        devices = self.root / 'Library/Developer/CoreSimulator/Devices'
        def device(name, state, age_days):
            d = devices / name
            self.write(f'Library/Developer/CoreSimulator/Devices/{name}/device.plist',
                       f'<?xml version="1.0"?><plist version="1.0"><dict><key>state</key><integer>{state}</integer>'
                       f'<key>name</key><string>{name}</string></dict></plist>')
            self.write(f'Library/Developer/CoreSimulator/Devices/{name}/data/x', 'x')
            t = time.time() - age_days * 86400
            for p in [d, *d.rglob('*')]:
                os.utime(p, (t, t))
        device('IDLE', 1, 5)
        device('RECENT', 1, 0)
        device('BOOTED', 3, 5)
        self.config('THRESHOLD_GB=0\nSIMULATOR_STALE_DAYS=2\n')
        out = self.run_cleanup('--force', '--dry-run').stdout
        self.assertIn('Would delete simulator idle 2+ days IDLE', out)
        self.assertNotIn('RECENT', out)
        self.assertNotIn('BOOTED', out)

    def test_backup_failure_is_not_reported_as_success(self):
        self.failing_hook()
        result = self.run_cleanup('--backup-only')
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn('Backup-only run FAILED', result.stdout)
        self.assertNotIn('Backup-only run complete', result.stdout)

    def test_failed_archive_retains_old_chats_and_backup_snapshots(self):
        self.failing_hook()
        paths = [self.write('.claude/projects/old/session.jsonl', 'important history'),
                 self.write('.cursor/projects/example/agent-transcripts/old.jsonl', 'important history'),
                 self.write('.claude/backups/chat-backups/old/history.jsonl', 'backup')]
        old = time.time() - 60 * 86400
        for p in paths:
            os.utime(p, (old, old))
            os.utime(p.parent, (old, old))
        result = self.run_cleanup('--force')
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn('Cleanup PARTIAL', result.stdout)
        self.assertTrue(all(p.exists() for p in paths))

    def test_configured_targets_clean_in_their_tier(self):
        cache_dir = self.write('app-cache/blob', 'x' * 4096).parent
        build_dir = self.write('project/build/out.o', 'x' * 4096).parent
        installer = self.write('Downloads/tool.dmg', 'x' * 4096)
        self.config(f'EXTRA_CACHE_TARGETS=("{cache_dir}|app cache")\n'
                    f'EXTRA_BUILD_TARGETS=("{build_dir}|project build")\n'
                    'THRESHOLD_GB=0\n')
        self.run_cleanup()
        self.assertFalse(cache_dir.exists())      # tier 1 always runs
        self.assertTrue(build_dir.exists())       # tier 2 needs threshold or --force
        self.run_cleanup('--force')
        self.assertFalse(build_dir.exists())
        self.assertTrue(installer.exists())       # installers are opt-in

    def test_installers_removed_only_when_enabled(self):
        installer = self.write('Downloads/tool.dmg', 'x' * 4096)
        self.config('CLEAN_DOWNLOADED_INSTALLERS=true\n')
        self.run_cleanup('--force')
        self.assertFalse(installer.exists())

    def test_no_config_runs_clean(self):
        result = self.run_cleanup('--force')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def age(self, path, days):
        old = time.time() - days * 86400
        for p in [path, *path.rglob('*')]:
            os.utime(p, (old, old))

    def test_stale_agent_builds_removed_recent_and_unrelated_kept(self):
        tmp_root = self.root / 'tmp'
        stale = tmp_root / 'MyApp-old-build'
        scratch = tmp_root / 'claude-501/-Users-me/session/scratchpad/dd-feature'
        recent = tmp_root / 'MyApp-active-build'
        unrelated = tmp_root / 'notes'
        for dd in (stale, scratch, recent):
            self.write(str((dd / 'Build/Intermediates.noindex/obj.o').relative_to(self.root)), 'x' * 4096)
        self.write('tmp/notes/Build/keep.txt', 'not derived data')
        for p in (stale, scratch, unrelated):
            self.age(p, 3)
        self.run_cleanup()
        self.assertFalse(stale.exists())
        self.assertFalse(scratch.exists())
        self.assertTrue(recent.exists())
        self.assertTrue(unrelated.exists())

    def derived_data(self, name, workspace=None):
        dd = self.root / 'Library/Developer/Xcode/DerivedData' / name
        self.write(str((dd / 'Build/obj.o').relative_to(self.root)), 'x' * 4096)
        if workspace:
            subprocess.run(['plutil', '-create', 'xml1', str(dd / 'info.plist')], check=True)
            subprocess.run(['plutil', '-insert', 'WorkspacePath', '-string', str(workspace),
                            str(dd / 'info.plist')], check=True)
        return dd

    def test_derived_data_outside_primary_projects_uses_agent_window(self):
        main_ws = self.write('code/MyApp/MyApp.xcodeproj/project.pbxproj', '').parent
        worktree_ws = self.write('code/MyApp-feature/MyApp.xcodeproj/project.pbxproj', '').parent
        main = self.derived_data('MyApp-main', main_ws)
        worktree = self.derived_data('MyApp-worktree', worktree_ws)
        fresh_worktree = self.derived_data('MyApp-worktree-fresh', worktree_ws)
        gone = self.derived_data('MyApp-gone', self.root / 'code/Deleted/MyApp.xcodeproj')
        no_plist = self.derived_data('MyApp-noplist')
        for dd in (main, worktree, gone, no_plist):
            self.age(dd, 2)
        self.config(f'DERIVED_DATA_PRIMARY_PROJECTS=("{main_ws.parent}")\n')
        self.run_cleanup('--force')
        self.assertTrue(main.exists())             # primary: 14-day window
        self.assertFalse(worktree.exists())        # other project: 24h window
        self.assertTrue(fresh_worktree.exists())
        self.assertFalse(gone.exists())
        self.assertFalse(no_plist.exists())

    def test_derived_data_without_primary_projects_keeps_14_day_window(self):
        ws = self.write('code/MyApp/MyApp.xcodeproj/project.pbxproj', '').parent
        dd = self.derived_data('MyApp-any', ws)
        self.age(dd, 2)
        self.run_cleanup('--force')
        self.assertTrue(dd.exists())

    def test_device_support_keeps_newest_per_model(self):
        ds = 'Library/Developer/Xcode/iOS DeviceSupport'
        newest = self.write(f'{ds}/iPhone15,2 26.6 (23G71)/Symbols/a', 'x').parents[1]
        old = self.write(f'{ds}/iPhone15,2 26.5.2 (23F84)/Symbols/a', 'x').parents[1]
        recent = self.write(f'{ds}/iPhone15,2 26.6.1 (23G80)/Symbols/a', 'x').parents[1]
        only = self.write(f'{ds}/iPad13,1 18.6 (22G86)/Symbols/a', 'x').parents[1]
        self.age(newest, 1)
        self.age(old, 60)
        self.age(recent, 5)
        self.age(only, 90)
        self.run_cleanup('--force')
        self.assertTrue(newest.exists())
        self.assertFalse(old.exists())
        self.assertTrue(recent.exists())
        self.assertTrue(only.exists())

    def test_codex_keeps_current_and_previous_release(self):
        rel = self.root / '.codex/packages/standalone/releases'
        for v in ('0.9.0', '0.10.0', '0.10.1', '0.11.0'):
            self.write(f'.codex/packages/standalone/releases/{v}/bin/codex', 'x')
        (rel.parent / 'current').symlink_to(rel / '0.10.1')
        self.write('.codex/packages/broken/releases/0.1.0/bin/codex', 'x')
        self.run_cleanup()
        # 0.9.0 is superseded; 0.10.0 is the rollback; 0.11.0 is a staged update.
        self.assertEqual(sorted(p.name for p in rel.iterdir()), ['0.10.0', '0.10.1', '0.11.0'])
        self.assertTrue((self.root / '.codex/packages/broken/releases/0.1.0').exists())

    def run_blob_check(self, grep_fails=False):
        start = SOURCE.index('clean_orphaned_ollama_blobs()')
        end = SOURCE.index('clean_stale_simulators()', start)
        script = SOURCE[start:end].replace('$HOME', '$CLEANUP_TEST_ROOT')
        script += '\nlog() { printf "%s\\n" "$1"; }\nclean_target() { echo DELETE; }\n'
        if grep_fails:
            script += 'grep() { return 2; }\n'
        script += 'clean_orphaned_ollama_blobs\n'
        return subprocess.run(['/bin/bash'], input=script, env=self.env,
                              capture_output=True, text=True, timeout=5)

    def test_ollama_requires_readable_manifests_and_preserves_references(self):
        self.write('.ollama/blobs/sha256-abc', 'model')
        self.assertNotIn('DELETE', self.run_blob_check().stdout)
        self.write('.ollama/models/manifests/model.json', '{"digest":"sha256:abc"}')
        self.assertNotIn('DELETE', self.run_blob_check().stdout)
        self.assertNotIn('DELETE', self.run_blob_check(grep_fails=True).stdout)
        self.write('.ollama/models/manifests/model.json', '{"digest":"sha256:def"}')
        self.assertIn('DELETE', self.run_blob_check().stdout)


if __name__ == '__main__':
    unittest.main()
