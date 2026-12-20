"""Feed the Trackpad Pulse classifier synthetic evdev frames and check what it counts.

No device, no root, no daemon: Pad is pure. The frames below are what a
hid-multitouch touchpad emits, at a made-up 31 units/mm so millimetres are
easy to reason about (31 units = 1 mm).
"""
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import types
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent / 'collectors'))
import trackpad_pulse as tp  # noqa: E402

RES = 31
AXES = {'x': {'min': 0, 'max': 4010, 'res': RES}, 'y': {'min': 0, 'max': 2468, 'res': RES},
        'slot': {'min': 0, 'max': 4, 'res': 0}, 'pressure': None, 'major': None}


def pad(now=100.0):
    return tp.Pad({'node': '/dev/input/event11', 'name': 'Test Touchpad', 'multitouch': True}, AXES, now)


class Finger:
    """Drives one slot through down / move / up, emitting the frames a kernel would."""

    def __init__(self, p, slot, tracking):
        self.p, self.slot, self.tracking = p, slot, tracking

    def down(self, x, y, now, tool=0):
        self.p.feed(tp.EV_ABS, tp.ABS_MT_SLOT, self.slot, now)
        self.p.feed(tp.EV_ABS, tp.ABS_MT_TRACKING_ID, self.tracking, now)
        self.p.feed(tp.EV_ABS, tp.ABS_MT_POSITION_X, x, now)
        self.p.feed(tp.EV_ABS, tp.ABS_MT_POSITION_Y, y, now)
        if tool:
            self.p.feed(tp.EV_ABS, tp.ABS_MT_TOOL_TYPE, tool, now)

    def move(self, x, y, now):
        self.p.feed(tp.EV_ABS, tp.ABS_MT_SLOT, self.slot, now)
        self.p.feed(tp.EV_ABS, tp.ABS_MT_POSITION_X, x, now)
        self.p.feed(tp.EV_ABS, tp.ABS_MT_POSITION_Y, y, now)

    def up(self, now):
        self.p.feed(tp.EV_ABS, tp.ABS_MT_SLOT, self.slot, now)
        self.p.feed(tp.EV_ABS, tp.ABS_MT_TRACKING_ID, -1, now)


def sync(p, now, touch=None):
    if touch is not None:
        p.feed(tp.EV_KEY, tp.BTN_TOUCH, 1 if touch else 0, now)
    p.feed(tp.EV_SYN, tp.SYN_REPORT, 0, now)


class ClassifierTests(unittest.TestCase):
    def test_one_finger_tap_counts_a_tap_and_no_distance(self):
        p = pad()
        f = Finger(p, 0, 1)
        f.down(1000, 1000, 100.00); sync(p, 100.00, True)
        f.move(1010, 1004, 100.05); sync(p, 100.05)
        f.up(100.10); sync(p, 100.10, False)
        self.assertEqual(p.counts['touches'], 1)
        self.assertEqual(p.counts['taps'], 1)
        self.assertEqual(p.counts['moves'], 0)
        self.assertLess(p.counts['distance'], 1.0)
        self.assertEqual(p.live, [], 'lifting every finger clears the live map')

    def test_one_finger_drag_measures_millimetres_and_speed(self):
        p = pad()
        f = Finger(p, 0, 1)
        f.down(0, 1000, 100.00); sync(p, 100.00, True)
        # 20 mm to the right over 0.2 s in 8 Hz-ish frames: 100 mm/s.
        for i in range(1, 11):
            f.move(i * 2 * RES, 1000, 100.00 + i * 0.02); sync(p, 100.00 + i * 0.02)
        f.up(100.30); sync(p, 100.30, False)
        self.assertEqual(p.counts['moves'], 1)
        self.assertAlmostEqual(p.counts['distance'], 20.0, places=3)
        self.assertAlmostEqual(p.peak, 100.0, places=3)
        self.assertAlmostEqual(sum(p.hist), 0.2, places=6, msg='speed histogram is time-weighted')
        # 100 mm/s sits exactly on the 95–100 / 100–105 bin edge, and the
        # float timestamps land it on either side; both bins together hold it.
        edge = int(100 / tp.BIN_MM_S)
        self.assertAlmostEqual(p.hist[edge - 1] + p.hist[edge], 0.2, places=6)
        self.assertAlmostEqual(p.counts['moving'], 0.2, places=6)

    def test_two_finger_scroll_and_pinch_are_told_apart(self):
        p = pad()
        a, b = Finger(p, 0, 1), Finger(p, 1, 2)
        a.down(1000, 500, 100.0); b.down(1000 + 15 * RES, 500, 100.0); sync(p, 100.0, True)
        p.feed(tp.EV_KEY, tp.BTN_TOOL_DOUBLETAP, 1, 100.0)
        for i in range(1, 6):
            a.move(1000, 500 + i * 3 * RES, 100.0 + i * 0.05); b.move(1000 + 15 * RES, 500 + i * 3 * RES, 100.0 + i * 0.05); sync(p, 100.0 + i * 0.05)
        a.up(100.4); b.up(100.4); sync(p, 100.4, False)
        self.assertEqual(p.counts['scrolls'], 1)
        self.assertEqual(p.counts['pinches'], 0)
        self.assertAlmostEqual(p.counts['scroll'], 15.0, places=3)
        a, b = Finger(p, 0, 3), Finger(p, 1, 4)
        a.down(1000, 500, 101.0); b.down(1000 + 10 * RES, 500, 101.0); sync(p, 101.0, True)
        for i in range(1, 6):
            a.move(1000 - i * 2 * RES, 500, 101.0 + i * 0.05); b.move(1000 + (10 + i * 2) * RES, 500, 101.0 + i * 0.05); sync(p, 101.0 + i * 0.05)
        a.up(101.4); b.up(101.4); sync(p, 101.4, False)
        self.assertEqual(p.counts['pinches'], 1)
        self.assertEqual(p.counts['scrolls'], 1)

    def test_three_and_four_finger_swipes(self):
        p = pad()
        fingers = [Finger(p, i, 10 + i) for i in range(3)]
        for i, f in enumerate(fingers):
            f.down(500 + i * 20 * RES, 1000, 100.0)
        sync(p, 100.0, True)
        for step in range(1, 5):
            for i, f in enumerate(fingers):
                f.move(500 + i * 20 * RES + step * 4 * RES, 1000, 100.0 + step * 0.05)
            sync(p, 100.0 + step * 0.05)
        for f in fingers:
            f.up(100.3)
        sync(p, 100.3, False)
        self.assertEqual(p.counts['swipes3'], 1)
        fingers = [Finger(p, i, 20 + i) for i in range(4)]
        for i, f in enumerate(fingers):
            f.down(500 + i * 15 * RES, 1000, 101.0)
        sync(p, 101.0, True)
        for step in range(1, 5):
            for i, f in enumerate(fingers):
                f.move(500 + i * 15 * RES, 1000 + step * 4 * RES, 101.0 + step * 0.05)
            sync(p, 101.0 + step * 0.05)
        for f in fingers:
            f.up(101.3)
        sync(p, 101.3, False)
        self.assertEqual(p.counts['swipes4'], 1)
        self.assertEqual(p.counts['touches'], 2)

    def test_palm_is_counted_not_classified_as_a_move(self):
        p = pad()
        f = Finger(p, 0, 1)
        f.down(2000, 2000, 100.0, tool=tp.MT_TOOL_PALM); sync(p, 100.0, True)
        f.move(2000 + 10 * RES, 2000, 100.2); sync(p, 100.2)
        f.up(100.4); sync(p, 100.4, False)
        self.assertEqual(p.counts['palms'], 1)
        self.assertEqual(p.counts['moves'], 0)

    def test_physical_click_counts_once_per_press(self):
        p = pad()
        f = Finger(p, 0, 1)
        f.down(1000, 1000, 100.0); sync(p, 100.0, True)
        p.feed(tp.EV_KEY, tp.BTN_LEFT, 1, 100.1); sync(p, 100.1)
        p.feed(tp.EV_KEY, tp.BTN_LEFT, 1, 100.15); sync(p, 100.15)  # repeated press report
        p.feed(tp.EV_KEY, tp.BTN_LEFT, 0, 100.2); sync(p, 100.2)
        f.up(100.3); sync(p, 100.3, False)
        self.assertEqual(p.counts['clicks'], 1)
        self.assertEqual(p.counts['taps'], 0, 'a press is not a tap')

    def test_live_map_is_normalised_and_report_rate_is_measured(self):
        p = pad()
        f = Finger(p, 0, 1)
        f.down(2005, 1234, 100.0); sync(p, 100.0, True)
        self.assertEqual(len(p.live), 1)
        self.assertAlmostEqual(p.live[0]['x'], 0.5, places=2)
        self.assertAlmostEqual(p.live[0]['y'], 0.5, places=2)
        for i in range(1, 126):
            f.move(2005 + i, 1234, 100.0 + i / 125); sync(p, 100.0 + i / 125)
        self.assertGreaterEqual(p.hz, 120)
        self.assertLessEqual(p.hz, 126)
        facts = p.facts()
        self.assertAlmostEqual(facts['width'], 4010 / RES, places=1)
        self.assertEqual(facts['slots'], 5)

    def test_take_hands_over_and_resets(self):
        p = pad()
        f = Finger(p, 0, 1)
        f.down(0, 0, 100.0); sync(p, 100.0, True)
        f.move(10 * RES, 0, 100.1); sync(p, 100.1)
        f.up(100.2); sync(p, 100.2, False)
        counts, hist = p.take()
        self.assertEqual(counts['touches'], 1)
        self.assertEqual(p.counts['touches'], 0)
        self.assertEqual(sum(p.hist), 0.0)
        self.assertEqual(len(hist), tp.BINS + 1)

    def test_stuck_session_closes_on_tick(self):
        p = pad()
        f = Finger(p, 0, 1)
        f.down(0, 0, 100.0); sync(p, 100.0, True)
        f.up(100.2); sync(p, 100.2, False)
        self.assertIsNone(p.session)
        f.down(0, 0, 101.0); sync(p, 101.0, True)
        p.slots[0]['id'] = -1  # a lost lift event
        p.tick(102.0)
        self.assertIsNone(p.session)
        self.assertEqual(p.live, [])


class DiscoveryTests(unittest.TestCase):
    SAMPLE = '''I: Bus=0018 Vendor=04f3 Product=3352 Version=0100
N: Name="ELAN030D:00 04F3:3352 Mouse"
P: Phys=i2c-ELAN030D:00
H: Handlers=event10 mouse0
B: PROP=0
B: EV=17
B: KEY=30000 0 0 0 0
B: REL=3

I: Bus=0018 Vendor=04f3 Product=3352 Version=0100
N: Name="ELAN030D:00 04F3:3352 Touchpad"
P: Phys=i2c-ELAN030D:00
H: Handlers=event11 mouse1
B: PROP=5
B: EV=1b
B: KEY=e520 10000 0 0 0 0
B: ABS=2e0800000000003
B: MSC=20

I: Bus=0018 Vendor=04f3 Product=3352 Version=0100
N: Name="ELAN030D:00 04F3:3352 Consumer Control"
H: Handlers=kbd event12
B: PROP=0
B: KEY=33e40 0 0 808003072fd025 bf84444200000000 1 13007300138000 43fa00404c00 9e168000004400 10000002
B: ABS=100000000

I: Bus=0003 Vendor=04f3 Product=2d55 Version=0111
N: Name="ELAN Touchscreen"
H: Handlers=event5
B: PROP=2
B: ABS=2e0800000000003

I: Bus=0005 Vendor=05ac Product=0265 Version=0000
N: Name="Apple Inc. Magic Trackpad 2"
H: Handlers=event20 mouse3
B: PROP=5
B: KEY=e520 10000 0 0 0 0
B: ABS=2e0800000000003
'''

    def test_only_indirect_multitouch_pads_are_found(self):
        pads = tp.parse_devices(self.SAMPLE)
        self.assertEqual([p['node'] for p in pads], ['/dev/input/event11', '/dev/input/event20'])
        self.assertEqual(pads[0]['name'], 'ELAN030D:00 04F3:3352 Touchpad')
        self.assertTrue(pads[0]['multitouch'])
        self.assertFalse(pads[0]['pressure'])

    def test_bitmap_words_are_most_significant_first(self):
        self.assertTrue(tp.bit('e520 10000 0 0 0 0', tp.BTN_TOUCH))
        self.assertTrue(tp.bit('e520 10000 0 0 0 0', tp.BTN_TOOL_FINGER))
        self.assertFalse(tp.bit('e520 10000 0 0 0 0', tp.BTN_LEFT + 1))
        self.assertTrue(tp.bit('2e0800000000003', tp.ABS_MT_SLOT))
        self.assertFalse(tp.bit('2e0800000000003', tp.ABS_MT_PRESSURE))


class RecorderTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        state = patch.object(tp, 'STATE', Path(directory.name))
        state.start()
        self.addCleanup(state.stop)
        self.rec = tp.Recorder()
        self.addCleanup(self.rec.db.close)
        self.now = tp.time.time()

    def test_auto_off_sees_a_finished_tap_after_gather(self):
        rec = self.rec
        p = pad(tp.time.monotonic())
        p.info['device'] = 'apple'
        rec.pads['test'] = (0, p)
        rec.auto_off_wanted = rec.pad_off_by_us = True
        rec.off_device = 'apple'
        rec.auto_off_checked = self.now
        rec.pad_off_at = self.now - tp.AUTO_OFF_MIN - 1
        finger = Finger(p, 0, 42)
        start = tp.time.monotonic()
        finger.down(500, 400, start)
        sync(p, start, True)
        finger.up(start + 0.1)
        sync(p, start + 0.1, False)
        with patch.object(rec, 'set_pad', return_value=True) as switch:
            rec.gather(self.now)
            self.assertFalse(p.sessions)
            rec.auto_off(self.now)
            switch.assert_called_once_with(True)
            self.assertFalse(rec.pad_off_by_us)

    def test_auto_off_does_not_claim_a_manually_disabled_pad(self):
        with patch.object(tp, 'current_settings', return_value={'device': 'apple', 'enabled': False}), \
                patch.object(tp.subprocess, 'run') as write:
            self.assertFalse(self.rec.set_pad(False))
            write.assert_not_called()

    def test_missing_explicit_device_does_not_redirect_to_first_connected_pad(self):
        state = {'devices': [{'id': 'other', 'connected': True, 'settings': {}}]}
        with patch.object(tp.subprocess, 'run', return_value=types.SimpleNamespace(stdout=json.dumps(state), returncode=0)):
            with self.assertRaises(RuntimeError):
                tp.current_settings('missing')

    def test_midnight_preserves_final_clicks_and_mouse_time(self):
        rec = self.rec
        rec.today = rec._fresh_today(self.now - 86400)
        rec.today['counts']['clicks'] = 16
        tp.record_day(rec.db, rec.today)
        rec.today['counts']['rightClicks'] = 2
        rec.mouse.active = 3.5
        rec.roll(self.now)
        self.assertEqual(rec.db.execute('SELECT clicks, mouse FROM days').fetchone(), (18, 3.5))
        self.assertEqual(rec.today['counts']['clicks'], 0)
        self.assertEqual(rec.mouse.active, 0)

    def test_partial_snapshots_recover_without_poisoning_new_counts(self):
        path = tp.STATE / 'today.json'
        for bad in ([], None, 7):
            path.write_text(json.dumps(bad))
            self.assertEqual(self.rec._load_today()['counts']['clicks'], 0)
        path.write_text(json.dumps({'day': self.rec.today['day'], 'counts': {'touches': 7, 'moves': None},
                                    'mouse': {}, 'hist': None, 'cursor': {'hist': []}}))
        day = self.rec._load_today()
        self.assertEqual((day['counts']['touches'], day['counts']['moves']), (7, 0))
        self.assertEqual(day['mouse']['active'], 0)
        self.assertEqual(len(day['hist']), tp.BINS + 1)
        self.assertEqual(len(day['cursor']['hist']), tp.BINS + 1)

    def test_cursor_units_never_enter_physical_distance_or_optimizer(self):
        db, now = self.rec.db, self.now
        for i, source in enumerate(('evdev', 'cursor')):
            tp.record(db, now - 90 + i, dict(tp.zero_counters(), distance=80, peak=150), [2.0], source)
        self.assertEqual(tp.load_hist(db, now - 3600, 'apple')[0], 2)
        self.assertEqual(tp.week_summary(db, now)['distance'], 80)
        self.assertEqual(tp.history(db, 3600, now)['distance'], 80)
        self.assertEqual(tp.windows(db, self.rec.today, now)['hour']['distance'], 80)

    def test_hour_includes_open_minute_and_calendar_week_crosses_dst(self):
        self.rec.minute['counts']['rightClicks'] = 3
        self.assertEqual(self.rec.snapshot(self.now)['windows']['hour']['clicks'], 3)
        previous = os.environ.get('TZ')
        try:
            os.environ['TZ'] = 'America/New_York'
            tp.time.tzset()
            early = tp.time.mktime((2026, 3, 9, 0, 10, 0, 0, 0, -1))
            self.assertEqual(tp.days_ago(early, 6), '2026-03-03')
        finally:
            if previous is None:
                os.environ.pop('TZ', None)
            else:
                os.environ['TZ'] = previous
            tp.time.tzset()

    def test_old_auto_banner_cannot_revert_newer_manual_change(self):
        tp.optimize_applied({'device': 'apple', 'changes': [{'key': 'scroll', 'from': .2, 'to': .22}]})
        with patch.object(tp, 'current_settings') as current:
            with self.assertRaises(RuntimeError):
                tp.optimize_undo_last({'device': 'apple', 'signature': 'old-auto-pass'})
            current.assert_not_called()


class HistoryTests(unittest.TestCase):
    def test_buckets_sum_touches_and_keep_the_peak(self):
        with tempfile.TemporaryDirectory() as directory:
            tp.STATE = Path(directory)
            db = tp.db_open()
            self.addCleanup(db.close)
            now = 1_000_000.0
            for minute in range(30):
                counts = dict(tp.zero_counters(), touches=2, taps=1, distance=10.0, active=5.0, peak=50.0 + minute)
                tp.record(db, now - 1800 + minute * 60, counts, [0.1] * (tp.BINS + 1), 'evdev')
            hour = tp.history(db, 3600, now)
            self.assertEqual(hour['touches'], 60)
            self.assertEqual(hour['peak'], 79.0)
            self.assertEqual(len(hour['points'][0]), 7)
            week = tp.week_summary(db, now)
            self.assertEqual(week['touches'], 60)
            self.assertEqual(week['minutes'], 30)
            self.assertAlmostEqual(week['hist'][0], 3.0, places=6)
            tp.record(db, now - tp.RETENTION - 60, dict(tp.zero_counters(), touches=1), [0.0] * (tp.BINS + 1), 'evdev')
            tp.record(db, now, dict(tp.zero_counters(), touches=1), [0.0] * (tp.BINS + 1), 'evdev')
            self.assertEqual(db.execute('SELECT COUNT(*) FROM minutes WHERE ts < ?', (now - tp.RETENTION,)).fetchone()[0], 0, 'rows older than seven days are pruned')

    def test_classify_edges(self):
        self.assertEqual(tp.classify({'start': 0, 'max': 1, 'dist': 0.5, 'palm': False, 'clicked': False, 'gap0': None, 'gapMax': 0}, 0.1), 'tap')
        self.assertEqual(tp.classify({'start': 0, 'max': 2, 'dist': 0.5, 'palm': False, 'clicked': False, 'gap0': 10, 'gapMax': 0}, 0.1), 'tap2')
        self.assertEqual(tp.classify({'start': 0, 'max': 1, 'dist': 0.5, 'palm': False, 'clicked': True, 'gap0': None, 'gapMax': 0}, 0.1), 'move')
        self.assertEqual(tp.classify({'start': 0, 'max': 2, 'dist': 2.0, 'palm': False, 'clicked': False, 'gap0': 10, 'gapMax': 0}, 1.0), 'move')
        self.assertEqual(tp.classify({'start': 0, 'max': 5, 'dist': 20.0, 'palm': False, 'clicked': False, 'gap0': None, 'gapMax': 0}, 1.0), 'swipe4')

    def test_unit_text_points_at_this_script(self):
        text = tp.unit_text(Path('/x/y/trackpad_pulse.py'))
        self.assertIn('ExecStart=/usr/bin/python3 /x/y/trackpad_pulse.py daemon', text)
        self.assertIn('NoNewPrivileges=yes', text)
        self.assertEqual(json.loads(json.dumps(tp.zero_counters()))['touches'], 0)


class ServiceTests(unittest.TestCase):
    """`omarchy plugin add` runs no installer: the panel calls ensure-service on load."""

    def setUp(self):
        self.saved = (tp.STATE, tp.service_status, tp.install_service, tp.subprocess.run, os.environ.get('HOME'))
        self.directory = tempfile.TemporaryDirectory()
        tp.STATE = Path(self.directory.name)
        os.environ['HOME'] = self.directory.name
        self.calls = []
        tp.subprocess.run = lambda args, **kw: self.calls.append(args) or types.SimpleNamespace(returncode=0, stdout='inactive\n', stderr='')

    def tearDown(self):
        tp.STATE, tp.service_status, tp.install_service, tp.subprocess.run, home = self.saved
        os.environ['HOME'] = home
        self.directory.cleanup()

    def test_failed_stop_leaves_unit_and_reports_failure(self):
        tp.install_service()
        unit = Path(self.directory.name) / '.config/systemd/user' / tp.UNIT_NAME
        tp.subprocess.run = lambda *a, **kw: types.SimpleNamespace(returncode=1, stderr='stop denied')
        with self.assertRaisesRegex(RuntimeError, 'stop denied'):
            tp.uninstall_service()
        self.assertTrue(unit.exists())
        self.assertFalse((tp.STATE / tp.RECORDER_STOPPED_MARKER).exists())

    def test_failed_restart_keeps_explicit_stop(self):
        tp.uninstall_service()
        tp.subprocess.run = lambda *a, **kw: types.SimpleNamespace(returncode=1, stderr='restart denied')
        with self.assertRaisesRegex(RuntimeError, 'restart denied'):
            tp.install_service()
        self.assertTrue((tp.STATE / tp.RECORDER_STOPPED_MARKER).exists())

    def test_stop_leaves_a_marker_and_start_clears_it(self):
        tp.uninstall_service()
        self.assertTrue((tp.STATE / tp.RECORDER_STOPPED_MARKER).exists())
        tp.install_service()
        self.assertFalse((tp.STATE / tp.RECORDER_STOPPED_MARKER).exists())
        self.assertTrue((Path(self.directory.name) / '.config/systemd/user' / tp.UNIT_NAME).exists())

    def test_ensure_starts_a_recorder_nobody_started(self):
        started = []
        tp.install_service = lambda: started.append(True)
        for status, expect in (('inactive', True), ('failed', True), ('unknown', True), ('active', False), ('activating', False)):
            started.clear()
            tp.service_status = lambda: status
            self.assertEqual(tp.ensure_service()['started'], expect, status)
            self.assertEqual(bool(started), expect, status)

    def test_ensure_leaves_a_stopped_recorder_stopped(self):
        started = []
        tp.install_service = lambda: started.append(True)
        tp.service_status = lambda: 'inactive'
        (tp.STATE / tp.RECORDER_STOPPED_MARKER).touch()
        self.assertFalse(tp.ensure_service()['started'])
        self.assertEqual(started, [])


class HardwareTests(unittest.TestCase):
    """One default does not fit every pad: names, sizes, the preset scale and history, per pad."""

    def test_hyprland_names_and_settings_groups(self):
        self.assertEqual(tp.hypr_name('ELAN07FB:00 04F3:321A Touchpad'), 'elan07fb:00-04f3:321a-touchpad')
        self.assertEqual(tp.hypr_name('Apple Inc. Apple Internal Keyboard / Trackpad'), 'apple-inc.-apple-internal-keyboard-/-trackpad')
        self.assertEqual(tp.settings_group('bcm5974'), 'apple')
        self.assertEqual(tp.settings_group('Apple Inc. Apple Internal Keyboard / Trackpad'), 'apple')
        self.assertEqual(tp.settings_group('Apple Inc. Magic Trackpad 2'), 'magic-trackpad')
        self.assertEqual(tp.settings_group('ELAN07FB:00 04F3:321A Touchpad'), 'elan07fb:00-04f3:321a-touchpad')

    def test_bcm5974_is_found_and_a_pen_tablet_is_not(self):
        extra = '''
I: Bus=0003 Vendor=05ac Product=0259 Version=0111
N: Name="bcm5974"
H: Handlers=mouse2 event9
B: PROP=0
B: KEY=e520 10000 0 0 0 0
B: ABS=2e0800000000003

I: Bus=0003 Vendor=056a Product=0374 Version=0100
N: Name="Wacom Intuos S Pen"
H: Handlers=mouse4 event21
B: PROP=0
B: KEY=e521 10000 0 0 0 0
B: ABS=2e0800000000003
'''
        nodes = [p['node'] for p in tp.parse_devices(DiscoveryTests.SAMPLE + extra)]
        self.assertIn('/dev/input/event9', nodes)
        self.assertNotIn('/dev/input/event21', nodes)

    def test_a_pad_without_resolution_is_sized_like_libinput_sizes_it(self):
        axes = {'x': {'min': 0, 'max': 10400, 'res': 0}, 'y': {'min': 0, 'max': 7500, 'res': 0}, 'slot': None, 'pressure': None, 'major': None}
        p = tp.Pad({'node': '/dev/input/event9', 'name': 'bcm5974', 'sizeMm': [104.0, 75.0]}, axes, 0.0)
        self.assertAlmostEqual(p.width_mm, 104.0)
        self.assertAlmostEqual(p.res_x, 100.0)

    def test_udev_size_is_read_from_the_node_database(self):
        saved = tp.UDEV_DATA
        with tempfile.TemporaryDirectory() as directory:
            tp.UDEV_DATA = Path(directory)
            try:
                rdev = os.stat('/dev/null').st_rdev
                (Path(directory) / ('c%d:%d' % (os.major(rdev), os.minor(rdev)))).write_text('E:ID_INPUT_TOUCHPAD=1\nE:ID_INPUT_WIDTH_MM=123\nE:ID_INPUT_HEIGHT_MM=78\n')
                self.assertEqual(tp.udev_size('/dev/null'), (123.0, 78.0))
                self.assertIsNone(tp.udev_size('/dev/zero'))
            finally:
                tp.UDEV_DATA = saved

    def test_preset_scale_follows_pad_and_screen(self):
        self.assertEqual(tp.preset_scale(124.0, 1920), 1.0)
        self.assertAlmostEqual(tp.preset_scale(160.0, 1920), 0.775, places=3)
        self.assertEqual(tp.preset_scale(60.0, 3840), 2.0, 'clamped')
        self.assertEqual(tp.preset_scale(0, 1920), 1.0)
        self.assertEqual(tp.preset_gains(1.0), (0.1875, 1.0))

    def test_preset_gains_match_the_editor(self):
        cases = [[1.0, 1.0], [1.0, 0.5], [1.0, 1.5], [3.0, 1.3], [0.2, 2.0], [2.0, 0.7]]
        script = "const c=require('./Curve.js'); console.log(JSON.stringify(JSON.parse(process.argv[1]).map(a=>c.presetFor(a[0],a[1]))))"
        js = json.loads(subprocess.check_output(['node', '-e', script, json.dumps(cases)], cwd=Path(__file__).parent))
        for (maximum, scale), curve in zip(cases, js):
            precision, fast = tp.preset_gains(maximum, scale)
            self.assertAlmostEqual(precision, curve['precision'], places=3)
            self.assertAlmostEqual(fast, curve['fast'], places=3)

    def test_first_fit_uses_this_pads_preset_scale(self):
        current = {'profile': 'adaptive', 'curve': None, 'scrollFactor': 0.4, 'scrollScale': 1.0, 'gainMaximum': 1.0}
        plain = tp.propose(current, synthetic_sessions(), synthetic_hist(15, 90))
        wide = tp.propose(dict(current, presetScale=0.5, device='magic-trackpad'), synthetic_sessions(), synthetic_hist(15, 90))
        self.assertEqual(wide['verdict'], 'first fit')
        self.assertAlmostEqual(plain['proposal']['curve']['fast'], 1.0)
        self.assertAlmostEqual(wide['proposal']['curve']['fast'], 0.5)
        self.assertEqual(wide['device'], 'magic-trackpad')

    def test_history_and_log_are_kept_per_pad(self):
        saved = tp.STATE
        with tempfile.TemporaryDirectory() as directory:
            tp.STATE = Path(directory)
            try:
                db = tp.db_open()
                rec = {'wall': 10.0, 'kind': 'move', 'fingers': 1, 'duration': 0.5, 'dist': 9.0, 'peak': 40.0, 'mean': 18.0, 'dx': 1.0, 'dy': 0.0, 'flag': '', 'ref': 0.0}
                tp.record_sessions(db, [dict(rec, device='apple'), dict(rec, wall=11.0, device='elan'), dict(rec, wall=5.0)])
                self.assertEqual([r['ts'] for r in tp.load_sessions(db, 0, 'apple')], [5.0, 10.0], 'unattributed history counts for either pad')
                self.assertEqual(len(tp.load_sessions(db, 0)), 3)
                bins = tp.BINS + 1
                tp.record(db, 50.0, tp.zero_counters(), [3.0] * bins, 'evdev')
                tp.record(db, 100.0, tp.zero_counters(), [3.0] * bins, 'evdev', {'apple': [1.0] * bins, 'elan': [2.0] * bins})
                self.assertEqual(tp.load_hist(db, 0, 'elan')[0], 5.0)
                self.assertEqual(tp.load_hist(db, 0, 'apple')[0], 4.0)
                self.assertEqual(tp.load_hist(db, 0)[0], 6.0)
                db.close()
                log = [{'ts': 1, 'applied': True, 'device': 'apple'}, {'ts': 2, 'applied': True, 'device': 'elan'}]
                tp.settle(log, {'now': 3.0, 'device': 'apple', 'previous': {'judgement': 'kept', 'reason': 'held', 'after': {}}})
                self.assertEqual(log[0]['judgement'], 'kept')
                self.assertNotIn('judgement', log[1])
                self.assertEqual(len(json.loads((tp.STATE / tp.OPTIMIZE_LOG).read_text())), 2, 'the other pad keeps its rows')
            finally:
                tp.STATE = saved


class FingerprintTests(unittest.TestCase):
    """Overshoot corrections and re-strokes are named as sessions end, against the session before."""

    def drag(self, p, tracking, x0, y0, x1, y1, t0, seconds, steps=8):
        f = Finger(p, 0, tracking)
        f.down(x0, y0, t0); sync(p, t0, True)
        for i in range(1, steps + 1):
            t = t0 + seconds * i / steps
            f.move(int(x0 + (x1 - x0) * i / steps), int(y0 + (y1 - y0) * i / steps), t); sync(p, t)
        f.up(t0 + seconds + 0.02); sync(p, t0 + seconds + 0.02, False)

    def test_short_move_back_after_a_long_move_is_a_correction(self):
        p = pad()
        self.drag(p, 1, 500, 1000, 500 + 30 * RES, 1000, 100.0, 0.2)      # 30 mm right at 150 mm/s
        self.drag(p, 2, 1500, 1000, 1500 - 2 * RES, 1000, 100.5, 0.3)     # 2 mm back, 0.28 s later
        self.assertEqual([r['kind'] for r in p.sessions], ['move', 'move'])
        self.assertEqual(p.sessions[1]['flag'], 'correction')
        self.assertAlmostEqual(p.sessions[1]['ref'], p.sessions[0]['peak'], places=3)
        self.assertEqual(p.counts['corrections'], 1)
        self.assertEqual(p.counts['longMoves'], 1)
        self.assertAlmostEqual(p.sessions[0]['dx'], 30.0, places=1)

    def test_long_move_continued_at_once_is_a_restroke(self):
        p = pad()
        self.drag(p, 1, 200, 1000, 200 + 25 * RES, 1000, 100.0, 0.25)
        self.drag(p, 2, 200, 1000, 200 + 25 * RES, 1000, 100.6, 0.25)
        self.assertEqual(p.sessions[1]['flag'], 'restroke')
        self.assertEqual(p.counts['restrokes'], 1)
        self.assertEqual(p.counts['longMoves'], 2)

    def test_unrelated_moves_carry_no_flag(self):
        p = pad()
        self.drag(p, 1, 200, 1000, 200 + 25 * RES, 1000, 100.0, 0.25)
        self.drag(p, 2, 200, 1000, 200 - 25 * RES, 1000, 102.0, 0.25)     # 1.7 s later: a new intention
        self.assertEqual(p.sessions[1]['flag'], '')
        self.drag(p, 3, 200, 1000, 200 + 25 * RES, 1000, 103.0, 0.25)
        self.drag(p, 4, 1500, 1000, 1500 + 2 * RES, 1000, 103.4, 0.3)     # short, same direction: not a correction
        self.assertEqual(p.sessions[3]['flag'], '')

    def test_scroll_reversal_and_scroll_restroke(self):
        p = pad()
        def scroll(tracking, y0, y1, t0):
            a, b = Finger(p, 0, tracking), Finger(p, 1, tracking + 50)
            a.down(1000, y0, t0); b.down(1000 + 15 * RES, y0, t0); sync(p, t0, True)
            for i in range(1, 6):
                t = t0 + 0.05 * i
                a.move(1000, int(y0 + (y1 - y0) * i / 5), t); b.move(1000 + 15 * RES, int(y0 + (y1 - y0) * i / 5), t); sync(p, t)
            a.up(t0 + 0.3); b.up(t0 + 0.3); sync(p, t0 + 0.3, False)
        scroll(1, 500, 500 + 20 * RES, 100.0)
        scroll(2, 1200, 1200 - 5 * RES, 100.5)
        self.assertEqual([r['kind'] for r in p.sessions], ['scroll', 'scroll'])
        self.assertEqual(p.sessions[1]['flag'], 'scrollCorrection')
        scroll(3, 500, 500 + 20 * RES, 102.0)
        scroll(4, 500, 500 + 20 * RES, 102.4)
        self.assertEqual(p.sessions[3]['flag'], 'scrollRestroke')
        self.assertEqual(p.counts['scrollCorrections'], 1)
        self.assertEqual(p.counts['scrollRestrokes'], 1)


def synthetic_sessions(n_moves=400, correction_after_fast=0.0, restrokes=0.0, slow_corrections=0.0, scrolls=0, reversals=0.0):
    """A window of sessions with tunable fingerprint rates, speeds split around 50 mm/s."""
    out, t = [], 1_000_000.0
    for i in range(n_moves):
        fast = i % 2 == 0
        peak = 120.0 if fast else 20.0
        out.append({'ts': t, 'kind': 'move', 'fingers': 1, 'duration': 0.3, 'dist': 25.0, 'peak': peak, 'mean': peak * 0.6, 'dx': 25.0, 'dy': 0.0, 'flag': '', 'ref': 0.0})
        t += 1
        if fast and (i // 2) < int(n_moves / 2 * correction_after_fast):
            out.append({'ts': t, 'kind': 'move', 'fingers': 1, 'duration': 0.1, 'dist': 2.0, 'peak': 30.0, 'mean': 20.0, 'dx': -2.0, 'dy': 0.0, 'flag': 'correction', 'ref': peak})
            t += 1
        if not fast and (i // 2) < int(n_moves / 2 * slow_corrections):
            out.append({'ts': t, 'kind': 'move', 'fingers': 1, 'duration': 0.1, 'dist': 2.0, 'peak': 15.0, 'mean': 10.0, 'dx': -2.0, 'dy': 0.0, 'flag': 'correction', 'ref': peak})
            t += 1
        if fast and (i // 2) < int(n_moves / 2 * restrokes):
            out.append({'ts': t, 'kind': 'move', 'fingers': 1, 'duration': 0.3, 'dist': 25.0, 'peak': peak, 'mean': 70.0, 'dx': 25.0, 'dy': 0.0, 'flag': 'restroke', 'ref': peak})
            t += 1
    for i in range(scrolls):
        out.append({'ts': t, 'kind': 'scroll', 'fingers': 2, 'duration': 0.3, 'dist': 20.0, 'peak': 80.0, 'mean': 60.0, 'dx': 0.0, 'dy': 20.0,
                    'flag': 'scrollCorrection' if i < int(scrolls * reversals) else '', 'ref': 80.0})
        t += 1
    return out


def synthetic_hist(median_mm=15.0, p90_mm=90.0, seconds=1800.0):
    """Movement time spread so the given percentiles fall where asked."""
    hist = [0.0] * (tp.BINS + 1)
    m, n = int(median_mm / tp.BIN_MM_S), int(p90_mm / tp.BIN_MM_S)
    for i in range(m):
        hist[i] = seconds * 0.5 / m
    for i in range(m, n):
        hist[i] = seconds * 0.4 / max(1, n - m)
    hist[n] = seconds * 0.1
    return hist


def shifted(sessions, offset):
    return [dict(s, ts=s['ts'] + offset) for s in sessions]


class OptimizerTests(unittest.TestCase):
    CURRENT = {'profile': 'custom', 'curve': {'precision': 0.1875, 'start': 1.3, 'end': 2.6, 'fast': 0.6225}, 'scrollFactor': 0.33, 'scrollScale': 1.0, 'gainMaximum': 1.0}
    # Start at p45 (15 mm/s) and End at p90 (90 mm/s) of synthetic_hist(15, 90): the shape already fits.
    FITTED = dict(CURRENT, curve={'precision': 0.1875, 'start': 0.59, 'end': 3.54, 'fast': 0.6225})

    def entry(self, key, label, frm, to, direction, evidence, ts=1_000_000.0, **more):
        return dict({'ts': ts, 'applied': True, 'changes': [{'key': key, 'label': label, 'from': frm, 'to': to, 'direction': direction, 'watch': tp.watch_for(key, direction)}],
                     'evidence': dict({'moves': 400}, **evidence)}, **more)

    def test_fit_proposes_one_change_and_queues_the_rest(self):
        out = tp.propose(self.CURRENT, synthetic_sessions(), synthetic_hist(15, 90))
        self.assertEqual([c['key'] for c in out['changes']], ['end'], 'End is 24 mm/s off, Start 18: the bigger miss goes first')
        self.assertAlmostEqual(out['proposal']['curve']['end'], round(90 / 25.4, 2), places=2)
        self.assertEqual(out['proposal']['curve']['start'], 1.3, 'Start waits its turn')
        self.assertEqual([q['key'] for q in out['queued']], ['start'])
        self.assertEqual(out['verdict'], 'fit')
        self.assertEqual(out['confidence'], 'medium')
        self.assertEqual(out['changes'][0]['watch'], tp.watch_for('end', 'shape'))
        self.assertEqual(out['proposal']['curve']['fast'], self.CURRENT['curve']['fast'], 'no fingerprint, no gain change')

    def test_overshoots_after_fast_moves_lower_fast_gain_by_one_nudge(self):
        out = tp.propose(self.FITTED, synthetic_sessions(correction_after_fast=0.4), synthetic_hist(15, 90))
        self.assertEqual([c['key'] for c in out['changes']], ['fast'])
        self.assertAlmostEqual(out['changes'][0]['to'], round(0.6225 * tp.NUDGE_DOWN, 4))
        self.assertEqual(out['changes'][0]['direction'], 'down')
        self.assertEqual(out['changes'][0]['watch']['target'], 'fastCorrectionRate')
        self.assertEqual(out['verdict'], 'nudge')

    def test_shape_goes_before_gains(self):
        out = tp.propose(self.CURRENT, synthetic_sessions(correction_after_fast=0.4), synthetic_hist(15, 90))
        self.assertEqual([c['key'] for c in out['changes']], ['end'])
        self.assertEqual([q['key'] for q in out['queued']], ['start', 'fast'])

    def test_restrokes_raise_fast_gain_unless_at_the_ceiling(self):
        out = tp.propose(self.FITTED, synthetic_sessions(restrokes=0.3), synthetic_hist(15, 90))
        self.assertEqual([c['key'] for c in out['changes']], ['fast'])
        self.assertAlmostEqual(out['changes'][0]['to'], round(0.6225 * tp.NUDGE_UP, 4))
        self.assertEqual(out['changes'][0]['watch']['opposite']['metric'], 'fastCorrectionRate')
        capped = dict(self.FITTED, curve=dict(self.FITTED['curve'], fast=0.95))
        out = tp.propose(capped, synthetic_sessions(restrokes=0.3), synthetic_hist(15, 90))
        self.assertEqual(out['changes'], [])
        self.assertTrue(any('Device scale' in n for n in out['notes']))

    def test_both_signals_cancel_and_say_so(self):
        out = tp.propose(self.FITTED, synthetic_sessions(correction_after_fast=0.4, restrokes=0.3), synthetic_hist(15, 90))
        self.assertEqual(out['changes'], [])
        self.assertTrue(any('cancel' in n for n in out['notes']))

    def test_precision_goes_before_scroll(self):
        # Start at 30 mm/s so the 20 mm/s synthetic moves count as slow; the shape still fits synthetic_hist(30, 90).
        fitted = dict(self.FITTED, curve=dict(self.FITTED['curve'], start=1.18))
        out = tp.propose(fitted, synthetic_sessions(slow_corrections=0.5, scrolls=60, reversals=0.5), synthetic_hist(30, 90))
        self.assertEqual([c['key'] for c in out['changes']], ['precision'])
        self.assertAlmostEqual(out['changes'][0]['to'], round(0.1875 * tp.NUDGE_DOWN, 4))
        self.assertEqual([q['key'] for q in out['queued']], ['scroll'])
        self.assertAlmostEqual(out['queued'][0]['to'], round(0.33 * tp.NUDGE_DOWN, 2))
        self.assertEqual(out['proposal']['scrollFactor'], 0.33, 'queued means not in this proposal')

    def test_system_profile_gets_a_first_fit_from_the_preset(self):
        current = dict(self.CURRENT, profile='adaptive', curve=None)
        out = tp.propose(current, synthetic_sessions(), synthetic_hist(15, 90))
        self.assertEqual(out['verdict'], 'first fit')
        self.assertEqual([c['key'] for c in out['changes']], ['profile', 'start', 'end'], 'the one exception: a curve cannot exist with only one of them')
        self.assertEqual(out['proposal']['profile'], 'custom')
        self.assertLessEqual(out['proposal']['curve']['fast'], 1.0)
        self.assertGreater(out['proposal']['curve']['end'], out['proposal']['curve']['start'])
        self.assertTrue(any('one change a pass' in n for n in out['notes']))

    def test_thin_data_fits_the_shape_but_withholds_the_gains(self):
        out = tp.propose(self.FITTED, synthetic_sessions(n_moves=40, correction_after_fast=0.9), synthetic_hist(15, 90, seconds=60))
        self.assertEqual(out['confidence'], 'low')
        self.assertEqual(out['changes'], [])
        self.assertIn('Fewer than five minutes', out['message'])

    def test_a_fresh_change_is_watched_and_nothing_else_is_proposed(self):
        before = synthetic_sessions(correction_after_fast=0.4)
        log = [self.entry('fast', 'Fast swipes', 0.6766, 0.6225, 'down', {'fastCorrectionRate': 0.4}, ts=before[-1]['ts'] + 1)]
        after = shifted(synthetic_sessions(n_moves=40), before[-1]['ts'] + 2 - 1_000_000)
        out = tp.propose(self.FITTED, before + after, synthetic_hist(15, 90), log)
        self.assertEqual(out['verdict'], 'watching')
        self.assertEqual(out['changes'], [])
        self.assertEqual(out['previous']['judgement'], 'watching')
        self.assertIn('40 of %d moves' % tp.JUDGE_MOVES, out['previous']['reason'])
        self.assertEqual([q['key'] for q in out['queued']], ['fast'], 'what the data would change next is listed, not proposed')

    def test_a_nudge_that_lowered_its_rate_is_kept_and_the_pass_moves_on(self):
        log = [self.entry('fast', 'Fast swipes', 0.6766, 0.6225, 'down', {'fastCorrectionRate': 0.4})]
        out = tp.propose(self.FITTED, synthetic_sessions(correction_after_fast=0.1), synthetic_hist(15, 90), log)
        self.assertEqual(out['previous']['judgement'], 'kept')
        self.assertIn('fell from 40% to 10%', out['previous']['reason'])
        self.assertEqual(out['verdict'], 'nothing to change')

    def test_a_nudge_that_did_not_help_is_undone_with_the_logged_reason(self):
        log = [self.entry('fast', 'Fast swipes', 0.6766, 0.6225, 'down', {'fastCorrectionRate': 0.2})]
        out = tp.propose(self.FITTED, synthetic_sessions(correction_after_fast=0.4), synthetic_hist(15, 90), log)
        self.assertEqual(out['previous']['judgement'], 'undo')
        self.assertEqual(out['verdict'], 'undo')
        c = out['changes'][0]
        self.assertEqual((c['key'], c['from'], c['to'], c['undo'], c['reverts']), ('fast', 0.6225, 0.6766, True, 1_000_000.0))
        self.assertIn('did not fall', c['reason'])
        self.assertIn('puts Fast swipes back to 0.6766', c['reason'])
        self.assertEqual(out['proposal']['curve']['fast'], 0.6766)
        self.assertEqual([q['key'] for q in out['queued']], ['fast'], 'the data still wants Fast down; it queues behind the undo')

    def test_the_opposite_fingerprint_undoes_a_raise(self):
        log = [self.entry('fast', 'Fast swipes', 0.6225, 0.6848, 'up', {'restrokeRate': 0.3, 'fastCorrectionRate': 0.05})]
        current = dict(self.FITTED, curve=dict(self.FITTED['curve'], fast=0.6848))
        out = tp.propose(current, synthetic_sessions(correction_after_fast=0.4), synthetic_hist(15, 90), log)
        self.assertEqual(out['previous']['judgement'], 'undo')
        self.assertIn('opposite fingerprint', out['previous']['reason'])
        self.assertEqual(out['changes'][0]['to'], 0.6225)

    def test_a_shape_change_is_kept_unless_a_guarded_rate_rises(self):
        log = [self.entry('start', 'Start', 1.3, 0.59, 'shape', {'correctionRate': 0.05, 'restrokeRate': 0.02})]
        out = tp.propose(self.FITTED, synthetic_sessions(correction_after_fast=0.05), synthetic_hist(15, 90), log)
        self.assertEqual(out['previous']['judgement'], 'kept')
        self.assertIn('Nothing got worse', out['previous']['reason'])
        out = tp.propose(self.FITTED, synthetic_sessions(correction_after_fast=0.4), synthetic_hist(15, 90), log)
        self.assertEqual(out['previous']['judgement'], 'undo')
        self.assertIn('Overshoot corrections rose from 5% to 20%', out['previous']['reason'])
        self.assertEqual(out['changes'][0]['to'], 1.3)

    def test_a_value_changed_by_hand_is_not_undone(self):
        log = [self.entry('fast', 'Fast swipes', 0.6766, 0.5, 'down', {'fastCorrectionRate': 0.2})]
        out = tp.propose(self.FITTED, synthetic_sessions(correction_after_fast=0.4), synthetic_hist(15, 90), log)
        self.assertEqual(out['previous']['judgement'], 'overridden')
        self.assertEqual([c['key'] for c in out['changes']], ['fast'], 'the pass moves on to a fresh proposal')
        self.assertFalse(out['changes'][0].get('undo'))

    def test_a_stored_judgement_is_never_recomputed(self):
        log = [self.entry('fast', 'Fast swipes', 0.6766, 0.6225, 'down', {'fastCorrectionRate': 0.2}, judgement='kept by you', judgeReason='Kept by you.')]
        out = tp.propose(self.FITTED, synthetic_sessions(correction_after_fast=0.4), synthetic_hist(15, 90), log)
        self.assertEqual(out['previous']['judgement'], 'kept by you')
        self.assertEqual([c['key'] for c in out['changes']], ['fast'])
        self.assertFalse(out['changes'][0].get('undo'))

    def test_an_undone_change_is_held_until_as_many_moves_ask_again(self):
        log = [{'ts': 1_000_000.0, 'applied': True, 'undo': True, 'changes': [{'key': 'fast', 'label': 'Fast swipes', 'from': 0.6225, 'to': 0.6766, 'undo': True}],
                'evidence': {}, 'hold': {'key': 'fast', 'direction': 'down', 'moves': 900}}]
        out = tp.propose(dict(self.FITTED, curve=dict(self.FITTED['curve'], fast=0.6766)), synthetic_sessions(correction_after_fast=0.4), synthetic_hist(15, 90), log)
        self.assertEqual(out['previous']['judgement'], 'kept', 'an undo is not judged')
        self.assertEqual(out['changes'], [])
        self.assertTrue(any('was undone' in n for n in out['notes']))
        out = tp.propose(dict(self.FITTED, curve=dict(self.FITTED['curve'], fast=0.6766)), synthetic_sessions(n_moves=1000, correction_after_fast=0.4), synthetic_hist(15, 90), log)
        self.assertEqual([c['key'] for c in out['changes']], ['fast'], 'enough moves asked again')

    def test_log_round_trip_judgement_undo_and_keep(self):
        with tempfile.TemporaryDirectory() as directory:
            tp.STATE = Path(directory)
            self.assertEqual(tp.load_log(), [])
            first = {'key': 'fast', 'label': 'Fast swipes', 'from': 0.6766, 'to': 0.6225, 'direction': 'down', 'watch': tp.watch_for('fast', 'down')}
            msg = tp.optimize_applied({'changes': [first], 'evidence': {'fastCorrectionRate': 0.2, 'moves': 400}, 'practiceMedianMs': 800})
            self.assertIn('%d moves' % tp.JUDGE_MOVES, msg['message'])
            log = tp.load_log()
            self.assertEqual(log[0]['watch']['target'], 'fastCorrectionRate')
            # settle writes a decided judgement once
            tp.settle(log, {'now': 5.0, 'previous': {'judgement': 'undo', 'reason': 'did not fall', 'after': {'moves': 200}}})
            log = tp.load_log()
            self.assertEqual((log[0]['judgement'], log[0]['judgeReason'], log[0]['judgedTs']), ('undo', 'did not fall', 5.0))
            tp.settle(log, {'now': 9.0, 'previous': {'judgement': 'kept', 'reason': 'later', 'after': {}}})
            self.assertEqual(tp.load_log()[0]['judgedTs'], 5.0, 'judged once')
            # applying the undo marks the original undone and holds the key
            tp.optimize_applied({'changes': [{'key': 'fast', 'label': 'Fast swipes', 'from': 0.6225, 'to': 0.6766, 'undo': True, 'reverts': log[0]['ts']}], 'evidence': {}})
            log = tp.load_log()
            self.assertEqual(log[0]['judgement'], 'undone')
            self.assertEqual(log[1]['hold'], {'key': 'fast', 'direction': 'down', 'moves': 400})
            self.assertIsNone(log[1]['watch'])
            # keep-anyway only answers a pending undo
            self.assertIn('Nothing', tp.optimize_keep({})['message'])
            tp.optimize_applied({'changes': [first], 'evidence': {'fastCorrectionRate': 0.2, 'moves': 400}})
            log = tp.load_log()
            tp.settle(log, {'now': 20.0, 'previous': {'judgement': 'undo', 'reason': 'did not fall', 'after': {}}})
            tp.optimize_keep({})
            self.assertEqual(tp.load_log()[2]['judgement'], 'kept by you')
            # the sessions table and the real optimize() path still round-trip
            db = tp.db_open()
            self.addCleanup(db.close)
            recs = [{'wall': 5.0, 'start': 0, 'end': 0.3, 'kind': 'move', 'fingers': 1, 'duration': 0.3, 'dist': 20.0, 'peak': 100.0, 'mean': 66.0, 'dx': 20.0, 'dy': 0.0, 'flag': '', 'ref': 0.0}]
            tp.record_sessions(db, recs)
            rows = tp.load_sessions(db, 0)
            self.assertEqual(rows[0]['kind'], 'move')
            out = tp.optimize({'profile': 'custom', 'curve': self.CURRENT['curve'], 'scrollFactor': 0.33, 'gainMaximum': 1})
            self.assertIn('verdict', out)
            self.assertEqual(out['previous']['judgement'], 'kept by you')


class AutoOptimizeTests(unittest.TestCase):
    CURVE = {'precision': 0.1875, 'start': 0.59, 'end': 3.54, 'fast': 0.6225}

    def proposal(self, **kw):
        base = {'verdict': 'nudge', 'confidence': 'medium', 'changes': [{'key': 'fast', 'label': 'Fast swipes', 'from': 0.6225, 'to': 0.5727, 'direction': 'down'}],
                'proposal': {'profile': 'custom', 'curve': dict(self.CURVE, fast=0.5727), 'scrollFactor': 0.33}, 'evidence': {'moves': 400}}
        base.update(kw)
        return base

    def test_auto_applies_one_confident_change_and_never_a_first_fit(self):
        self.assertTrue(tp.should_auto_apply(self.proposal(), True))
        self.assertTrue(tp.should_auto_apply(self.proposal(verdict='undo', confidence='high'), True))
        self.assertFalse(tp.should_auto_apply(self.proposal(), False), 'off by default')
        self.assertFalse(tp.should_auto_apply(self.proposal(confidence='low'), True))
        self.assertFalse(tp.should_auto_apply(self.proposal(verdict='first fit'), True), 'a profile switch stays yours')
        self.assertFalse(tp.should_auto_apply(self.proposal(verdict='watching', changes=[]), True))
        self.assertFalse(tp.should_auto_apply(self.proposal(changes=[]), True))

    def test_backend_calls_write_the_whole_curve_and_the_scaled_scroll(self):
        p = self.proposal()
        calls = tp.backend_calls(p['changes'], p['proposal'], 1.0)
        self.assertEqual(calls, [('pointer_feel', {'profile': 'custom', 'curve': dict(self.CURVE, fast=0.5727)})])
        scroll = self.proposal(changes=[{'key': 'scroll', 'label': 'Scroll speed', 'from': 0.33, 'to': 0.3, 'direction': 'down'}],
                               proposal={'profile': 'custom', 'curve': dict(self.CURVE), 'scrollFactor': 0.3})
        self.assertEqual(tp.backend_calls(scroll['changes'], scroll['proposal'], 2.0), [('scroll_factor', 0.6)])
        both = self.proposal(changes=p['changes'] + scroll['changes'], proposal=dict(p['proposal'], scrollFactor=0.3))
        self.assertEqual([c[0] for c in tp.backend_calls(both['changes'], both['proposal'], 1.0)], ['pointer_feel', 'scroll_factor'])

    def test_revert_changes_mirrors_the_applied_pass(self):
        proposal = {'profile': 'custom', 'curve': dict(self.CURVE, fast=0.5727), 'scrollFactor': 0.33}
        out = tp.revert_changes(self.proposal()['changes'], 'It did not help.', 123.0, proposal)
        self.assertEqual((out[0]['key'], out[0]['from'], out[0]['to'], out[0]['undo'], out[0]['reverts']), ('fast', 0.5727, 0.6225, True, 123.0))
        self.assertEqual(proposal['curve']['fast'], 0.6225)
        self.assertIn('puts Fast swipes back to 0.6225', out[0]['reason'])
        proposal = {'profile': 'custom', 'curve': dict(self.CURVE), 'scrollFactor': 0.33}
        out = tp.revert_changes([{'key': 'profile', 'from': 'adaptive', 'to': 'custom'}, {'key': 'start', 'from': None, 'to': 0.6}], 'Worse.', 5.0, proposal)
        self.assertEqual((out[0]['key'], out[0]['to']), ('profile', 'adaptive'))
        self.assertEqual(proposal['profile'], 'adaptive')

    def test_curve_positions_use_editor_percentages_without_changing_settings(self):
        changes = [{'key': 'start', 'label': 'Start', 'from': None, 'to': 1.57},
                   {'key': 'end', 'label': 'End', 'from': 2, 'to': 3.74}]
        signature = tp.hint_signature(changes)
        note = tp.auto_summary({'ts': 7, 'changes': changes})
        self.assertIn('39.25%', note['summary'])
        self.assertIn('End 50.00% → 93.50%', note['summary'])
        self.assertEqual(tp.hint_signature(changes), signature)

    def test_auto_summary_names_what_happened(self):
        note = tp.auto_summary({'ts': 1000.0, 'changes': self.proposal()['changes'] and [dict(self.proposal()['changes'][0], reason='42% of fast moves overshot.')]})
        self.assertEqual(note['summary'], 'Fast swipes 0.6225 → 0.5727')
        self.assertEqual(note['reason'], '42% of fast moves overshot.')
        self.assertTrue(note['signature'].endswith('-1000'))
        self.assertTrue(tp.auto_summary({'ts': 1.0, 'undo': True, 'changes': [{'key': 'end', 'label': 'End', 'from': 1.97, 'to': 2.56}]})['summary'].startswith('Undid End'))

    def test_the_log_remembers_who_applied_and_undo_last_puts_it_back(self):
        with tempfile.TemporaryDirectory() as directory:
            tp.STATE = Path(directory)
            p = self.proposal()
            tp.optimize_applied({'changes': p['changes'], 'evidence': p['evidence'], 'verdict': p['verdict'], 'device': 'pad-a', 'auto': True})
            log = tp.load_log()
            self.assertTrue(log[0]['auto'])
            self.assertFalse(log[0]['byUser'])
            calls = []
            real_apply, real_current = tp.apply_backend, tp.current_settings
            tp.apply_backend = lambda device, c: calls.append((device, c)) or True
            tp.current_settings = lambda device=None: {'device': 'pad-a', 'profile': 'custom', 'curve': dict(self.CURVE, fast=0.5727), 'scrollFactor': 0.33, 'scrollScale': 1.0}
            try:
                msg = tp.optimize_undo_last({'device': 'pad-a'})
            finally:
                tp.apply_backend, tp.current_settings = real_apply, real_current
            self.assertIn('Put back: Undid Fast swipes 0.5727 → 0.6225', msg['message'])
            self.assertEqual(calls, [('pad-a', [('pointer_feel', {'profile': 'custom', 'curve': dict(self.CURVE)})])])
            log = tp.load_log()
            self.assertEqual(log[0]['judgement'], 'undone')
            self.assertTrue(log[1]['undo'])
            self.assertTrue(log[1]['byUser'])
            self.assertEqual(log[1]['hold'], {'key': 'fast', 'direction': 'down', 'moves': 400})
            self.assertIn('already an undo', tp.optimize_undo_last({'device': 'pad-a'})['message'])


class StrayTouchTests(unittest.TestCase):
    def rec(self, **kw):
        base = {'kind': 'move', 'fingers': 1, 'duration': 0.15, 'dist': 2.5, 'mean': 16.0, 'cursor': 6.0, 'gap': 5.0, 'x0': 0.5, 'y0': 0.5, 'clicked': False}
        base.update(kw)
        return base

    def test_a_brief_touch_on_a_cold_pad_that_moved_the_cursor_is_a_brush(self):
        self.assertEqual(tp.stray_kind(self.rec()), 'brush')
        self.assertEqual(tp.stray_kind(self.rec(gap=None)), 'brush', 'the first touch after start counts as cold')

    def test_the_same_touch_on_a_warm_pad_is_a_deliberate_nudge(self):
        self.assertEqual(tp.stray_kind(self.rec(gap=0.4)), '')

    def test_a_touch_that_did_not_move_the_cursor_is_not_a_stray(self):
        self.assertEqual(tp.stray_kind(self.rec(cursor=0.0)), '')
        self.assertEqual(tp.stray_kind(self.rec(cursor=1.5)), '')

    def test_a_click_or_a_second_finger_means_it_was_meant(self):
        self.assertEqual(tp.stray_kind(self.rec(clicked=True)), '')
        self.assertEqual(tp.stray_kind(self.rec(fingers=2, kind='scroll')), '')
        self.assertEqual(tp.stray_kind(self.rec(kind='tap')), '')

    def test_a_slow_short_drift_from_the_thumb_strip_or_a_side_edge_is_a_rest(self):
        rest = dict(duration=0.9, dist=6.0, mean=7.0, gap=0.5)
        self.assertEqual(tp.stray_kind(self.rec(y0=0.93, x0=0.3, **rest)), 'rest')
        self.assertEqual(tp.stray_kind(self.rec(x0=0.03, y0=0.4, **rest)), 'rest')
        self.assertEqual(tp.stray_kind(self.rec(x0=0.97, y0=0.4, **rest)), 'rest')
        self.assertEqual(tp.stray_kind(self.rec(x0=0.5, y0=0.5, **rest)), '', 'the middle of the pad is where real moves start')
        self.assertEqual(tp.stray_kind(self.rec(y0=0.93, x0=0.3, duration=0.4, dist=25.0, mean=60.0, gap=0.5)), '', 'a fast long move from the edge is a move')

    def test_the_guard_waits_then_puts_back_unless_something_else_drives(self):
        pending = {'at': 100.0, 'to': (10, 10), 'end': (30, 30), 'kind': 'brush'}
        self.assertEqual(tp.guard_verdict(pending, 100.1, False, 0.0), 'wait')
        self.assertEqual(tp.guard_verdict(pending, 100.1, True, 0.0), 'cancel', 'a finger is back: the touch continues')
        self.assertEqual(tp.guard_verdict(pending, 100.4, False, 0.0), 'revert')
        self.assertEqual(tp.guard_verdict(pending, 100.4, False, 9.0), 'cancel', 'the cursor moved since the lift: a mouse is driving')

    def test_a_real_move_right_after_a_put_back_is_a_regret(self):
        last = {'at': 200.0, 'to': (10, 10)}
        self.assertTrue(tp.is_regret({'kind': 'move', 'dist': 12.0, 'start': 200.6}, last))
        self.assertFalse(tp.is_regret({'kind': 'move', 'dist': 2.0, 'start': 200.6}, last), 'another brush is not a regret')
        self.assertFalse(tp.is_regret({'kind': 'move', 'dist': 12.0, 'start': 202.0}, last), 'too late to be a continuation')
        self.assertFalse(tp.is_regret({'kind': 'tap', 'dist': 0.0, 'start': 200.2}, last))
        self.assertFalse(tp.is_regret({'kind': 'move', 'dist': 12.0, 'start': 200.2}, None))

    def test_sessions_carry_start_position_gap_and_click_and_round_trip_the_new_columns(self):
        p = pad()
        FingerprintTests.drag(self, p, 1, 200, 2300, 200 + 3 * RES, 2300, 100.0, 0.15)
        FingerprintTests.drag(self, p, 2, 2000, 1000, 2000 + 25 * RES, 1000, 104.0, 0.3)
        a, b = p.sessions
        self.assertLess(a['x0'], 0.1)
        self.assertGreater(a['y0'], 0.85)
        self.assertIsNone(a['gap'])
        self.assertAlmostEqual(b['gap'], 104.0 - 100.15, places=1)
        self.assertFalse(b['clicked'])
        self.assertEqual(b['stray'], '')
        with tempfile.TemporaryDirectory() as directory:
            tp.STATE = Path(directory)
            db = tp.db_open()
            self.addCleanup(db.close)
            a['cursor'], a['stray'] = 5.0, 'rest'
            tp.record_sessions(db, [a, b])
            rows = tp.load_sessions(db, 0)
            self.assertEqual((rows[0]['stray'], rows[0]['cursor']), ('rest', 5.0))
            self.assertLess(rows[0]['x0'], 0.1)
            self.assertIsNone(rows[0]['gap'])
            today = tp.Recorder._fresh_today(1_000_000.0)
            today['counts']['strays'], today['counts']['strayReverts'], today['counts']['strayRegrets'] = 4, 2, 1
            tp.record_day(db, today)
            self.assertEqual(db.execute('SELECT strays, strayReverts, strayRegrets FROM days').fetchone(), (4, 2, 1))
            s = tp.stray_summary(db, today, 1_000_000.0 + 86400)
            self.assertEqual((s['week'], s['reverts'], s['regrets']), (4, 2, 1))
            self.assertIn('strayHeat', today)
            self.assertEqual(len(today['strayHeat']), tp.HEAT_W * tp.HEAT_H)


class DataFeatureTests(unittest.TestCase):
    def test_heat_and_hours_accumulate_per_finger_frame(self):
        p = pad()
        f = Finger(p, 0, 1)
        f.down(4010 // 2, 2468 // 2, 100.0); sync(p, 100.0, True)
        f.move(4010 // 2 + 3, 2468 // 2, 100.05); sync(p, 100.05)
        f.up(100.1); sync(p, 100.1, False)
        heat, hours, palm = p.take_maps()
        self.assertEqual(len(heat), tp.HEAT_W * tp.HEAT_H)
        self.assertEqual(sum(heat), 2, 'one cell per active finger per frame')
        self.assertEqual(heat[(tp.HEAT_H // 2) * tp.HEAT_W + tp.HEAT_W // 2], 2)
        self.assertEqual(sum(hours), 1, 'one session, one hour bucket')
        self.assertEqual(sum(p.take_maps()[0]), 0, "taken maps reset")
        self.assertEqual(palm, (0.0, 0.0, 0))

    def test_days_table_and_windows(self):
        with tempfile.TemporaryDirectory() as directory:
            tp.STATE = Path(directory)
            db = tp.db_open()
            self.addCleanup(db.close)
            now = 1_700_000_000.0
            today = tp.Recorder._fresh_today(now)
            today['counts']['distance'] = 500.0; today['counts']['touches'] = 5; today['counts']['active'] = 30.0
            for back in (1, 2, 10, 40):
                past = tp.Recorder._fresh_today(now - back * 86400)
                past['counts']['distance'] = 1000.0 * back; past['counts']['touches'] = 10 * back; past['counts']['active'] = 60.0
                tp.record_day(db, past)
            tp.record_day(db, today)
            for minute in range(3):
                tp.record(db, now - 600 - minute * 60, dict(tp.zero_counters(), touches=1, distance=100.0, active=5.0), [0.0] * (tp.BINS + 1), 'evdev')
            recent = [(now - 65, dict(tp.zero_counters(), touches=9)), (now - 30, dict(tp.zero_counters(), touches=2, clicks=1, distance=40.0)), (now - 5, dict(tp.zero_counters(), taps=1))]
            w = tp.windows(db, today, now, recent)
            self.assertEqual(w['minute'], {'distance': 40.0, 'touches': 2, 'taps': 1, 'clicks': 1, 'active': 0.0}, 'the trailing minute drops the 65 s old bucket')
            self.assertEqual(w['year']['distance'], w['all']['distance'])
            self.assertEqual(w['hour']['distance'], 300.0)
            self.assertEqual(w['today']['distance'], 500.0)
            self.assertEqual(w['week']['distance'], 500.0 + 1000.0 + 2000.0)
            self.assertEqual(w['month']['distance'], 500.0 + 1000.0 + 2000.0 + 10000.0)
            self.assertEqual(w['all']['distance'], 500.0 + 1000.0 + 2000.0 + 10000.0 + 40000.0)
            self.assertEqual(w['all']['days'], 5)
            self.assertEqual(w['firstDay'], tp.day_key(now - 40 * 86400))

    def test_all_time_clicks_outlive_the_retention_prune(self):
        """The odometer is forever: `record` prunes minutes and sessions, never days."""
        with tempfile.TemporaryDirectory() as directory:
            tp.STATE = Path(directory)
            db = tp.db_open()
            self.addCleanup(db.close)
            now = 1_700_000_000.0
            for back in (900, 400, 30, 3):
                past = tp.Recorder._fresh_today(now - back * 86400)
                past['counts']['clicks'] = 100; past['counts']['rightClicks'] = 7
                tp.record_day(db, past)
            today = tp.Recorder._fresh_today(now)
            today['counts']['clicks'] = 5; today['counts']['rightClicks'] = 1
            tp.record_day(db, today)
            tp.record(db, now, dict(tp.zero_counters(), clicks=5), [0.0] * (tp.BINS + 1), 'evdev')
            w = tp.windows(db, today, now, None)
            self.assertEqual(w['all']['clicks'], 4 * 107 + 6, 'every day ever, right clicks included')
            self.assertEqual(w['all']['days'], 5)
            self.assertGreater(w['all']['clicks'], w['year']['clicks'], 'the 900-day-old day is only in all time')
            self.assertEqual(db.execute('SELECT COUNT(*) FROM minutes').fetchone()[0], 1, 'minutes were pruned, days were not')


class GestureTests(unittest.TestCase):
    def test_failed_reload_restores_gesture_file_and_map(self):
        with tempfile.TemporaryDirectory() as path:
            state = Path(path)
            lua = state / 'gestures.lua'
            with patch.object(tp, 'GESTURES_LUA', lua), patch.object(tp, 'STATE', state), patch.object(tp, '_reload_hyprland') as reload:
                tp.gestures_apply({'3-left': 'ws-slide'})
                old_lua = lua.read_text()
                old_map = (state / 'gestures.json').read_text()
                reload.side_effect = RuntimeError('reload failed')
                for change in (lambda: tp.gestures_apply({}), tp.gestures_remove):
                    with self.assertRaisesRegex(RuntimeError, 'reload failed'):
                        change()
                    self.assertEqual(lua.read_text(), old_lua)
                    self.assertEqual((state / 'gestures.json').read_text(), old_map)

    def test_pair_actions_own_their_axis_and_unknowns_are_refused(self):
        clean = tp.normalize_gestures({'3-left': 'ws-slide', '4-up': 'bg-next'})
        self.assertEqual(clean['3-right'], 'ws-slide', 'the partner direction mirrors a pair action')
        self.assertEqual(clean['4-up'], 'bg-next')
        self.assertEqual(clean['4-down'], 'none')
        with self.assertRaises(RuntimeError):
            tp.normalize_gestures({'5-left': 'ws-slide'})
        with self.assertRaises(RuntimeError):
            tp.normalize_gestures({'3-left': 'rm -rf /'})
        with self.assertRaises(RuntimeError):
            tp.normalize_gestures(['3-left'])

    def test_lua_emits_each_axis_once_and_quotes_commands(self):
        lua = tp.gestures_lua(tp.normalize_gestures({'3-left': 'ws-slide', '3-right': 'ws-slide', '4-up': 'bg-next', '3-down': 'ws-scratch', '4-pinchout': 'zoom'}))
        self.assertEqual(lua.count('direction = "horizontal", action = "workspace"'), 1)
        self.assertNotIn('direction = "left"', lua)
        self.assertIn('hl.gesture({ fingers = 4, direction = "up", action = function() hl.exec_cmd("omarchy-theme-bg-next") end })', lua)
        self.assertIn('action = "special", workspace_name = "scratchpad"', lua)
        self.assertIn('action = "cursor_zoom", zoom_level = 2', lua)
        self.assertTrue(lua.startswith('do -- Managed by nixfred.trackpad-pulse'))
        self.assertTrue(lua.endswith('end\n'))
        self.assertEqual(tp.gestures_lua(tp.normalize_gestures({})).count('hl.gesture'), 0)
        self.assertEqual(tp.lua_quote('say "hi" \\ there'), '"say \\"hi\\" \\\\ there"')

    def test_every_catalogue_action_renders(self):
        for action in tp.CATALOGUE:
            lua = tp.gestures_lua(tp.normalize_gestures({'3-up': action['id']}))
            if action['id'] != 'none':
                self.assertIn('hl.gesture({ fingers = 3', lua, action['id'])
        catalogue = tp.gesture_catalogue()
        self.assertGreaterEqual(len(catalogue['actions']), len(tp.CATALOGUE))
        self.assertEqual(set(catalogue['defaults']), set(tp.SLOTS))
        self.assertTrue(all(a['group'] and a['label'] and a['hint'] for a in catalogue['actions']))

    def test_theme_step_is_cyclic_and_random_avoids_current(self):
        names = ['A', 'B', 'C']
        self.assertEqual(tp.pick_theme(names, 'C', 'next'), 'A')
        self.assertEqual(tp.pick_theme(names, 'A', 'prev'), 'C')
        self.assertEqual(tp.pick_theme(names, 'Unknown', 'next'), 'A')
        for _ in range(20):
            self.assertNotEqual(tp.pick_theme(names, 'B', 'random'), 'B')
        with self.assertRaises(RuntimeError):
            tp.pick_theme([], 'A', 'next')

    def test_hint_signature_depends_only_on_keys_and_targets(self):
        a = tp.hint_signature([{'key': 'start', 'to': 0.59, 'from': 0.8, 'reason': 'x'}, {'key': 'end', 'to': 3.15}])
        b = tp.hint_signature([{'key': 'end', 'to': 3.15, 'reason': 'y'}, {'key': 'start', 'to': 0.59}])
        self.assertEqual(a, b)
        self.assertNotEqual(a, tp.hint_signature([{'key': 'start', 'to': 0.6}]))


class HandMouseReportTests(unittest.TestCase):
    def test_hand_verdict_reads_thumb_and_palm_sides(self):
        heat = [0] * (tp.HEAT_W * tp.HEAT_H)
        for row in range(int(tp.HEAT_H * 0.6), tp.HEAT_H):
            for col in range(0, int(tp.HEAT_W * 0.3)):
                heat[row * tp.HEAT_W + col] = 20          # thumb parked bottom-left
        right = tp.hand_verdict(heat, palm_x=0.85 * 12, palm_n=12)
        self.assertEqual(right['hand'], 'right')
        self.assertGreater(right['confidence'], 0.5)
        mirrored = heat[::-1]
        left = tp.hand_verdict(mirrored, palm_x=0.15 * 12, palm_n=12)
        self.assertEqual(left['hand'], 'left')
        self.assertEqual(tp.hand_verdict([0] * (tp.HEAT_W * tp.HEAT_H), 0.0, 0)['hand'], 'unknown')

    def test_mouse_watch_attributes_only_untouched_motion_and_tracks_streaks(self):
        m = tp.MouseWatch()
        self.assertFalse(m.observe(100, 100, 10.0, False))
        self.assertTrue(m.observe(110, 100, 10.2, False))
        self.assertFalse(m.observe(120, 100, 10.4, True), 'motion while a finger is down is the pad, not a mouse')
        for i in range(1, 80):
            m.observe(120 + i, 100, 10.4 + i * 0.2, False)
        self.assertGreater(m.streak, 15.0)
        self.assertAlmostEqual(m.take()['distance'], 10.0 + 79.0, places=6)
        m.observe(300, 100, 40.0, False)   # 13 s of silence ends the streak
        self.assertLess(m.streak, 1.0)

    def test_empty_report_has_no_busiest_day_or_hour(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(tp, 'STATE', Path(directory)):
            db = tp.db_open()
            self.addCleanup(db.close)
            now = 1_700_000_000.0
            result = tp.report(db, tp.Recorder._fresh_today(now), [], now)
            self.assertFalse(result['busiestDay'])
            self.assertIsNone(result['busiestHour'])

    def test_report_totals_days_apps_and_optimize_history(self):
        with tempfile.TemporaryDirectory() as directory:
            tp.STATE = Path(directory)
            db = tp.db_open()
            self.addCleanup(db.close)
            now = 1_700_000_000.0
            for back in range(1, 10):
                past = tp.Recorder._fresh_today(now - back * 86400)
                past['counts']['touches'] = 100; past['counts']['distance'] = 1000.0; past['counts']['clicks'] = 5
                past['apps'] = {'brave': {'touches': 60, 'distance': 600.0, 'active': 30.0}, 'kitty': {'touches': 40, 'distance': 400.0, 'active': 20.0}}
                past['mouse'] = {'active': 120.0, 'distance': 5000.0}
                tp.record_day(db, past)
            today = tp.Recorder._fresh_today(now)
            today['counts']['touches'] = 7; today['apps'] = {'kitty': {'touches': 7, 'distance': 70.0, 'active': 3.0}}
            log = [{'ts': now - 3 * 86400, 'applied': True, 'changes': [{'key': 'start', 'label': 'Start'}], 'evidence': {'correctionRate': 0.2}, 'verdict': 'fit'}]
            r = tp.report(db, today, log, now)
            self.assertEqual(r['week']['days'], 7)
            self.assertEqual(r['week']['touches'], 607)
            self.assertEqual(r['lastWeek']['touches'], 300)
            self.assertEqual(r['apps'][0]['app'], 'brave')
            self.assertEqual(r['apps'][1]['touches'], 247)
            self.assertEqual(r['week']['mouse'], 720.0)
            self.assertEqual(r['optimize'][0]['changes'], ['Start'])
            self.assertEqual(r['days'][-1]['day'], today['day'])


class FullscreenAppTests(unittest.TestCase):
    def test_desktop_scan_and_dynamic_actions_respect_xdg(self):
        with tempfile.TemporaryDirectory() as directory:
            apps = Path(directory) / 'applications'
            apps.mkdir()
            (apps / 'good-app.desktop').write_text('[Desktop Entry]\nType=Application\nName=Good App\nExec=good %U\n')
            (apps / 'hidden.desktop').write_text('[Desktop Entry]\nType=Application\nName=Hidden\nNoDisplay=true\nExec=h\n')
            (apps / 'link.desktop').write_text('[Desktop Entry]\nType=Link\nName=Link\nURL=x\n')
            old = dict(os.environ)
            os.environ['XDG_DATA_HOME'] = directory
            os.environ['XDG_DATA_DIRS'] = directory
            try:
                found = tp.desktop_apps()
                self.assertEqual([a['id'] for a in found], ['good-app'])
                ids = [a['id'] for a in tp.dynamic_actions()]
                self.assertEqual(ids[0], 'term-full')
                self.assertIn('app:good-app', ids)
                clean = tp.normalize_gestures({'3-up': 'app:good-app', '4-up': 'term-full'})
                lua = tp.gestures_lua(clean)
                self.assertIn("open-fullscreen app:good-app", lua)
                self.assertIn('open-fullscreen terminal', lua)
                with self.assertRaises(RuntimeError):
                    tp.normalize_gestures({'3-up': 'app:not-installed'})
                with self.assertRaises(RuntimeError):
                    tp.open_fullscreen('app:../../etc/passwd')
            finally:
                os.environ.clear(); os.environ.update(old)

    def test_new_window_picks_the_first_unseen_mapped_window(self):
        before = [{'address': '0x1', 'mapped': True}, {'address': '0x2', 'mapped': True}]
        after = before + [{'address': '0x3', 'mapped': False}, {'address': '0x4', 'mapped': True, 'workspace': {'id': -98}}, {'address': '0x5', 'mapped': True, 'workspace': {'id': 2}}]
        self.assertEqual(tp.new_window(before, after)['address'], '0x5')
        self.assertIsNone(tp.new_window(before, before))


if __name__ == '__main__':
    unittest.main()
