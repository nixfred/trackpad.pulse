"""Exercise a tracked-only installation against a fake compositor in temporary state."""
import fcntl
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import install


class PublicationTests(unittest.TestCase):
    """Exercise the actual installer with all service and shell calls stubbed."""
    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.enterContext(patch.object(Path, 'home', return_value=self.home))
        self.run_mock = self.enterContext(patch.object(install.subprocess, 'run'))
        self.run_mock.return_value = subprocess.CompletedProcess([], 0, '')
        self.dest = self.home / '.config/omarchy/plugins' / install.PLUGIN_ID
        self.config = self.home / '.config/omarchy/shell.json'
        self.unit = self.home / '.config/systemd/user' / install.UNITS[0]

    def test_failed_swap_restores_previous_directory(self):
        self.dest.mkdir(parents=True)
        (self.dest / 'old').write_text('original')
        rename = Path.rename

        def fail_publication(path, target):
            if target == self.dest and (path / 'Panel.qml').exists():
                raise OSError('swap failed')
            return rename(path, target)

        with patch.object(Path, 'rename', fail_publication), self.assertRaisesRegex(OSError, 'swap failed'):
            install.main()
        self.assertTrue((self.dest / 'old').is_file())

    def test_first_install_without_shell_config_can_use_fallback(self):
        install.main()
        self.assertTrue((self.dest / 'Panel.qml').is_file())
        self.assertEqual(json.loads(self.config.read_text())['bar']['layout']['right'], [{'id': install.PLUGIN_ID}])

    def test_upgrade_keeps_existing_position_and_inline_settings(self):
        self.dest.mkdir(parents=True)
        original = json.dumps({'bar': {'layout': {'left': ['clock', {'id': install.PLUGIN_ID, 'animated': False}]}}})
        self.config.write_text(original)
        with patch.object(install, 'place_through_shell') as place:
            install.main()
        place.assert_not_called()
        self.assertEqual(self.config.read_text(), original)

    def test_failed_first_install_unpublishes_new_files(self):
        def fail_rescan(command, **kwargs):
            if 'rescanPlugins' in command:
                raise OSError('shell unavailable')
            return subprocess.CompletedProcess(command, 1 if 'is-active' in command or 'is-enabled' in command else 0, '')

        self.run_mock.side_effect = fail_rescan
        with self.assertRaisesRegex(OSError, 'shell unavailable'):
            install.main()
        self.assertFalse(self.dest.exists())
        self.assertFalse(self.unit.exists())
        self.assertFalse(self.config.exists())


class InstallationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.plugin = self.root / 'plugin with spaces'
        self.plugin.mkdir()
        repo = Path(__file__).resolve().parent
        tracked = subprocess.check_output(['git', 'ls-files', '-z'], cwd=repo).decode().split('\0')
        for name in filter(None, tracked):
            source = repo / name
            if source.is_file():
                destination = self.plugin / name
                destination.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(source, destination)
        self.assertTrue((self.plugin / 'trackpads.py').is_file(), 'Backend must be tracked')
        self.env = dict(os.environ, XDG_STATE_HOME=str(self.root / 'state'),
                        PATH=str(self.root) + os.pathsep + os.environ['PATH'],
                        TRACKPAD_TEST_ROOT=str(self.root))
        self.devices = self.root / 'devices.json'
        self.devices.write_text(json.dumps({'mice': [
            {'name': 'ven_06cb:00-06cb:d01d-touchpad'},
            {'name': 'apple-mtp-multi-touch'},
            {'name': 'bcm5974'}]}))
        fake = self.root / 'hyprctl'
        fake.write_text('#!' + sys.executable + '''
import json, os, sys
from pathlib import Path
root = Path(os.environ['TRACKPAD_TEST_ROOT'])
if sys.argv[1] == 'devices':
    print((root / 'devices.json').read_text())
elif sys.argv[1] == 'getoption':
    option = sys.argv[2].split(':')[-1]
    print(json.dumps({'float': 0.2} if option in ('sensitivity', 'scroll_factor')
                     else {'bool': option != 'natural_scroll'}))
elif sys.argv[1] == 'reload':
    (root / 'reload.log').write_text(' '.join(sys.argv[2:]))
    print('ok')
elif sys.argv[1] == 'eval':
    with (root / 'eval.log').open('a') as stream:
        stream.write(sys.argv[2])
    print('ok')
else:
    raise SystemExit(2)
''')
        fake.chmod(0o700)

    def call(self, *args):
        result = subprocess.run([sys.executable, str(self.plugin / 'trackpads.py'), *args],
                                env=self.env, capture_output=True, text=True, timeout=5)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return json.loads(result.stdout)

    def test_invalid_command_does_not_initialize_or_contact_compositor(self):
        for args in [('bad',), ('state', 'extra'), ('set', 'apple', 'scroll_factor', '0'),
                     ('set', 'apple', 'pointer_feel', '{}')]:
            result = subprocess.run([sys.executable, str(self.plugin / 'trackpads.py'), *args],
                                    env=self.env, capture_output=True, text=True, timeout=5)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('error', json.loads(result.stdout))
            self.assertFalse((self.root / 'state').exists())

    def assert_lenovo_touchpad_round_trip(self, name):
        self.devices.write_text(json.dumps({'mice': [
            {'name': name, 'defaultSpeed': 0.0, 'scrollFactor': -1.0},
            {'name': 'tpps/2-elan-trackpoint', 'defaultSpeed': 0.0, 'scrollFactor': -1.0}
        ]}))
        discovered = self.call('state')['devices']
        self.assertEqual([d['id'] for d in discovered], [name])
        self.assertTrue(discovered[0]['connected'])
        self.assertFalse(discovered[0]['configured'])
        rules = self.root / 'state/omarchy/toggles/hypr/zz-local-touchpads.lua'
        self.assertNotIn('hl.device', rules.read_text())
        changed = self.call('set', name, 'scroll_factor', '0.1')
        self.assertEqual(changed, self.call('state'))
        self.assertEqual(changed['devices'][0]['settings']['scroll_factor'], 0.1)
        for payload in [rules.read_text(), (self.root / 'eval.log').read_text()]:
            self.assertIn(name, payload)
            self.assertNotIn('trackpoint', payload)

    def test_lenovo_touchpad_is_discovered_and_edits_leave_trackpoint_alone(self):
        self.assert_lenovo_touchpad_round_trip('synaptics-tm3512-010')

    def test_thinkpad_x280_touchpad_is_discovered_from_its_part_number(self):
        # The X280 reports the same Synaptics family as a different part number (upstream 870cb34).
        self.assert_lenovo_touchpad_round_trip('synaptics-tm3381-002')

    def test_spi_and_intel_apple_discovery_persist_without_touching_other_devices(self):
        # Upstream 8bd95c1: every built-in Apple name lands in the Apple group and keeps its settings.
        for name in ('apple-spi-trackpad', 'bcm5974', 'apple-spi-touchpad',
                     'apple-inc.-apple-internal-keyboard-/-trackpad-1'):
            self.devices.write_text(json.dumps({'mice': [{'name': name}, {'name': 'usb-mouse'}]}))
            initial = self.call('state')['devices']
            self.assertEqual([row['id'] for row in initial], ['apple'])
            self.assertTrue(initial[0]['connected'])
            self.call('set', 'apple', 'scroll_factor', '0.15')
            updated = self.call('state')['devices'][0]
            self.assertIn(name, updated['names'])
            self.assertEqual(updated['settings']['scroll_factor'], 0.15)
            self.assertNotIn('usb-mouse', (self.root / 'eval.log').read_text())

    def test_legacy_spi_upgrade_preserves_preferences_across_process_restarts(self):
        # Upstream 8bd95c1: a pad saved under its raw name by an older version becomes Apple, settings intact.
        self.devices.write_text('{"mice": [{"name": "apple-spi-trackpad"}]}')
        self.call('state')
        self.call('set', 'apple', 'scroll_factor', '0.34')
        state_file = self.root / 'state/omarchy/local-touchpads/settings.json'
        state = json.loads(state_file.read_text())
        group = state['devices'].pop('apple')
        group.update(id='apple-spi-trackpad', label='apple-spi-trackpad')
        state['devices']['apple-spi-trackpad'] = group
        state_file.write_text(json.dumps(state))
        before = (self.root / 'eval.log').read_bytes()
        after = self.call('state')
        self.assertEqual(after['devices'][0]['id'], 'apple')
        self.assertEqual(after['devices'][0]['settings']['scroll_factor'], 0.34)
        self.assertEqual(after, self.call('state'))
        self.assertEqual((self.root / 'eval.log').read_bytes(), before)

    def test_future_state_is_preserved_byte_for_byte(self):
        self.call('state')
        state = self.root / 'state/omarchy/local-touchpads/settings.json'
        rules = self.root / 'state/omarchy/toggles/hypr/zz-local-touchpads.lua'
        data = json.loads(state.read_text())
        data['version'] = 99
        state.write_text(json.dumps(data))
        before = (state.read_bytes(), rules.read_bytes())
        result = subprocess.run([sys.executable, str(self.plugin / 'trackpads.py'), 'state'],
                                env=self.env, capture_output=True, text=True, timeout=5)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Unsupported', result.stdout)
        self.assertEqual((state.read_bytes(), rules.read_bytes()), before)

    def test_direct_cli_lock_deadline(self):
        self.call('state')
        lock_path = self.root / 'state/omarchy/local-touchpads/settings.lock'
        with lock_path.open('r+') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            result = subprocess.run([sys.executable, str(self.plugin / 'trackpads.py'), 'state'],
                                    env=self.env, capture_output=True, text=True, timeout=4)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('busy', result.stdout)

    def test_compositor_output_limit_and_timeout(self):
        for body, expected in [("import sys; sys.stdout.write('x' * 2000000)", '1 MiB'),
                               ('import time; time.sleep(30)', 'timed out')]:
            (self.root / 'hyprctl').write_text('#!' + sys.executable + '\n' + body + '\n')
            result = subprocess.run([sys.executable, str(self.plugin / 'trackpads.py'), 'state'],
                                    env=self.env, capture_output=True, text=True, timeout=6)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(expected, result.stdout)
            self.assertFalse((self.root / 'state/omarchy/local-touchpads/settings.json').exists())

    def test_terminated_live_apply_is_recovered_on_next_read(self):
        self.call('state')
        state = self.root / 'state/omarchy/local-touchpads/settings.json'
        previous = json.loads(state.read_text())
        fake = self.root / 'hyprctl'
        original = fake.read_text()
        fake.write_text(original.replace("    print('ok')", "    import time; time.sleep(30)\n    print('ok')"))
        result = subprocess.run(['timeout', '-k', '1', '0.3', sys.executable,
                                 str(self.plugin / 'trackpads.py'), 'set', 'apple', 'sensitivity', '0.9'],
                                env=self.env, capture_output=True, timeout=3)
        self.assertEqual(result.returncode, 124)
        self.assertTrue(state.with_suffix('.pending.json').exists())
        self.assertEqual(json.loads(state.read_text()), previous)
        fake.write_text(original)
        self.call('state')
        self.assertEqual(json.loads(state.read_text()), previous)
        self.assertFalse(state.with_suffix('.pending.json').exists())
        self.assertEqual((self.root / 'reload.log').read_text(), 'config-only')

    def test_scroll_scale_survives_restart_and_applies_to_actual_factor(self):
        self.call('state')
        self.call('set', 'apple', 'scroll_factor', '1')
        after = self.call('set', 'apple', 'scroll_scale', '3')
        apple = next(row for row in after['devices'] if row['id'] == 'apple')
        self.assertEqual(apple['settings']['scroll_scale'], 3)
        self.assertEqual(apple['settings']['scroll_factor'], 3)
        self.assertEqual(self.call('state'), after)
        rules = self.root / 'state/omarchy/toggles/hypr/zz-local-touchpads.lua'
        self.assertIn('scroll_factor = 3', rules.read_text())
        self.assertNotIn('scroll_scale', rules.read_text())

    def test_fresh_install_initializes_and_persists_independent_settings(self):
        before = self.call('state')  # The same first command used by Panel.qml.
        self.assertEqual({d['id'] for d in before['devices']}, {'apple', 'dell'})
        generated = self.root / 'state/omarchy/toggles/hypr/zz-local-touchpads.lua'
        self.assertNotIn('hl.device', generated.read_text(), 'first read must not override user config')
        self.assertFalse((self.root / 'eval.log').exists())
        after = self.call('set', 'apple', 'accel_profile', '"flat"')
        self.assertEqual(next(d for d in before['devices'] if d['id'] == 'dell'),
                         next(d for d in after['devices'] if d['id'] == 'dell'))
        self.assertEqual(self.call('state'), after)
        lua = (self.root / 'eval.log').read_text()
        self.assertEqual(lua.count('accel_profile = "flat"'), 2)
        self.assertNotIn('ven_06cb', lua)
        generated = self.root / 'state/omarchy/toggles/hypr/zz-local-touchpads.lua'
        self.assertIn('accel_profile = "flat"', generated.read_text())
        self.assertNotIn('ven_06cb', generated.read_text(), 'unedited devices must remain untouched')

    def test_device_attached_after_empty_first_run_is_discovered(self):
        self.devices.write_text('{"mice": []}')
        self.assertEqual(self.call('state')['devices'], [])
        self.devices.write_text('{"mice": [{"name": "apple-inc.-magic-trackpad"}]}')
        self.assertEqual(self.call('state')['devices'][0]['id'], 'magic-trackpad')
        self.call('set', 'magic-trackpad', 'sensitivity', '0.4')
        self.assertEqual(self.call('state')['devices'][0]['settings']['sensitivity'], 0.4)

    def test_saved_apple_group_with_a_magic_trackpad_splits_on_next_read(self):
        self.devices.write_text(json.dumps({'mice': [{'name': 'apple-mtp-multi-touch'}, {'name': 'apple-inc.-magic-trackpad-2'}]}))
        self.call('state')
        self.call('set', 'apple', 'sensitivity', '-0.3')
        state_path = self.root / 'state/omarchy/local-touchpads/settings.json'
        data = json.loads(state_path.read_text())
        # What a 1.6 install saved: one Apple group holding both pads.
        magic = data['devices'].pop('magic-trackpad')
        data['devices']['apple']['names'] += magic['names']
        data['devices']['apple']['settings']['sensitivity'] = -0.3
        data['version'] = 4
        state_path.write_text(json.dumps(data))
        rows = {d['id']: d for d in self.call('state')['devices']}
        self.assertEqual(set(rows), {'apple', 'magic-trackpad'})
        self.assertEqual(rows['magic-trackpad']['names'], ['apple-inc.-magic-trackpad-2'])
        self.assertEqual(rows['magic-trackpad']['settings'], rows['apple']['settings'])
        self.assertTrue(rows['magic-trackpad']['connected'])
        self.assertEqual(json.loads(state_path.read_text())['version'], 5)
        generated = (self.root / 'state/omarchy/toggles/hypr/zz-local-touchpads.lua').read_text()
        self.assertEqual(generated.count('sensitivity = -0.3'), 2, 'both pads keep the setting they had')
        self.call('set', 'magic-trackpad', 'sensitivity', '0.5')
        rows = {d['id']: d for d in self.call('state')['devices']}
        self.assertEqual((rows['apple']['settings']['sensitivity'], rows['magic-trackpad']['settings']['sensitivity']), (-0.3, 0.5))

    def test_lock_stall_is_bounded_and_next_read_recovers(self):
        self.call('state')
        lock_path = self.root / 'state/omarchy/local-touchpads/settings.lock'
        with lock_path.open('w') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            result = subprocess.run(['timeout', '-k', '2', '0.1', sys.executable,
                                     str(self.plugin / 'trackpads.py'), 'state'],
                                    env=self.env, capture_output=True, timeout=4)
            self.assertEqual(result.returncode, 124)
        self.assertEqual(len(self.call('state')['devices']), 2)

    def test_builtin_apple_curve_survives_restart_and_can_return_to_adaptive(self):
        self.devices.write_text('{"mice": [{"name": "apple-mtp-multi-touch"}]}')
        before = self.call('state')['devices'][0]
        self.assertTrue(before['connected'])
        self.assertTrue((self.plugin / 'CurveEditor.qml').is_file())
        self.assertTrue((self.plugin / 'Curve.js').is_file())
        value = {'profile': 'custom', 'curve': {'precision': 0.3, 'start': 0.8, 'end': 4, 'fast': 2.0}}
        self.call('set', 'apple', 'pointer_feel', json.dumps(value))
        after = self.call('state')['devices'][0]
        self.assertEqual(after['settings']['curve'], value['curve'])
        self.assertEqual(after['settings']['accel_profile'], 'custom')
        self.assertEqual(after['previous_pointer_feel']['profile'], 'adaptive')
        self.assertEqual(after['settings']['scroll_factor'], before['settings']['scroll_factor'])
        value['profile'] = 'adaptive'
        self.call('set', 'apple', 'pointer_feel', json.dumps(value))
        self.assertEqual(self.call('state')['devices'][0]['settings']['accel_profile'], 'adaptive')

    def test_new_identity_preserves_legacy_state_and_repairs_missing_rules(self):
        manifest = json.loads((self.plugin / 'manifest.json').read_text())
        self.assertEqual(manifest['id'], 'nixfred.trackpad-pulse')
        self.assertEqual(manifest['name'], 'Trackpad Pulse')
        self.call('state')
        self.call('set', 'apple', 'sensitivity', '-0.4')
        state_path = self.root / 'state/omarchy/local-touchpads/settings.json'
        saved = state_path.read_bytes()
        generated = self.root / 'state/omarchy/toggles/hypr/zz-local-touchpads.lua'
        for damage in ('missing', 'interrupted-save'):
            if damage == 'missing':
                generated.unlink()
            else:
                generated.write_text('do -- incomplete previous write\nend\n')
            self.call('state')
            self.assertEqual(state_path.read_bytes(), saved)
            self.assertIn('sensitivity = -0.4', generated.read_text())
            self.assertIn('nixfred.trackpad-pulse', generated.read_text())

    def test_slow_scrolling_persists_without_changing_pointer_curve(self):
        self.call('state')
        value = {'profile': 'custom', 'curve': {'precision': 0.05, 'start': 0.8, 'end': 2.8, 'fast': 0.85}}
        before = self.call('set', 'apple', 'pointer_feel', json.dumps(value))
        original = next(d for d in before['devices'] if d['id'] == 'apple')
        for factor in [0.05, 0.01]:
            after = self.call('set', 'apple', 'scroll_factor', str(factor))
            self.assertEqual(after, self.call('state'))
            apple = next(d for d in after['devices'] if d['id'] == 'apple')
            expected = dict(original['settings'], scroll_factor=factor)
            self.assertEqual(apple['settings'], expected)
            self.assertEqual(apple['previous_pointer_feel'], original['previous_pointer_feel'])
            self.assertEqual(next(d for d in after['devices'] if d['id'] == 'dell'),
                             next(d for d in before['devices'] if d['id'] == 'dell'))


if __name__ == '__main__':
    unittest.main()
