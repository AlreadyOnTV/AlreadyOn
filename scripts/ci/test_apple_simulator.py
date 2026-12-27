"""Exercise simulator selection and boot readiness with synthetic simctl responses."""
from contextlib import redirect_stdout
import io
import json
import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

import apple_simulator_tests
from apple_simulator import main, select_destination


RUNTIME = 'com.apple.CoreSimulator.SimRuntime.'
PHONE_ID = '3813A636-EFDD-4D27-951C-C9ACAB5BEE2A'
OTHER_PHONE_ID = 'E0032C04-2CBE-4B5B-9337-17D6C2997D8F'
TABLET_ID = '3B6AFBC8-3ECC-4777-A1FA-9FF5D9EAA013'
TV_ID = '24A6BDBE-4DA8-40C6-8C17-AA852FA49B81'
OTHER_TV_ID = 'CB66CDA4-7F49-4D4C-9827-0135BC2CC2AF'


def device(name, udid, device_type):
    return {
        'name': name,
        'udid': udid,
        'deviceTypeIdentifier': f'com.apple.CoreSimulator.SimDeviceType.{device_type}',
        'isAvailable': True,
        'state': 'Shutdown',
    }


PHONE = device('iPhone 17', PHONE_ID, 'iPhone-17')
OTHER_PHONE = device('iPhone 16', OTHER_PHONE_ID, 'iPhone-16')
TABLET = device('iPad (A16)', TABLET_ID, 'iPad-A16')
TV = device('Apple TV 4K (3rd generation)', TV_ID, 'Apple-TV-4K-3rd-generation')
OTHER_TV = device('Apple TV 4K (2nd generation)', OTHER_TV_ID, 'Apple-TV-4K-2nd-generation')


class AppleSimulatorTests(unittest.TestCase):
    def test_newest_eligible_runtime_takes_precedence_over_preferred_model(self):
        devices = {
            f'{RUNTIME}iOS-26-9': [PHONE],
            f'{RUNTIME}iOS-26-10': [OTHER_PHONE],
            f'{RUNTIME}iOS-27-0': [TABLET, dict(PHONE, isAvailable=False)],
            f'{RUNTIME}tvOS-27-0': [TV],
        }

        self.assertEqual(select_destination('iOS', devices), f'platform=iOS Simulator,id={OTHER_PHONE_ID}')

    def test_preferred_model_wins_within_a_runtime(self):
        devices = {
            f'{RUNTIME}iOS-26-1': [TABLET, OTHER_PHONE, PHONE],
            f'{RUNTIME}tvOS-26-1': [OTHER_TV, TV],
        }
        for platform, udid in (('iOS', PHONE_ID), ('tvOS', TV_ID)):
            with self.subTest(platform=platform):
                self.assertEqual(select_destination(platform, devices), f'platform={platform} Simulator,id={udid}')

    def test_tv_fallback_accepts_the_minimum_supported_runtime(self):
        devices = {
            f'{RUNTIME}tvOS-17-0': [dict(TV, isAvailable=False), OTHER_TV],
            f'{RUNTIME}iOS-26-1': [PHONE],
        }

        self.assertEqual(select_destination('tvOS', devices), f'platform=tvOS Simulator,id={OTHER_TV_ID}')

    def test_ignores_runtime_identifiers_with_prerelease_suffixes(self):
        devices = {
            f'{RUNTIME}iOS-26-1': [OTHER_PHONE],
            f'{RUNTIME}iOS-27-0-beta': [PHONE],
        }

        self.assertEqual(select_destination('iOS', devices), f'platform=iOS Simulator,id={OTHER_PHONE_ID}')

    def test_missing_eligible_simulator_raises(self):
        old_phone = device('iPhone 14', OTHER_PHONE_ID, 'iPhone-14')
        devices = {
            f'{RUNTIME}iOS-16-4': [old_phone],
            f'{RUNTIME}iOS-26-1': [TABLET, dict(PHONE, isAvailable=False)],
            f'{RUNTIME}tvOS-16-4': [TV],
            f'{RUNTIME}tvOS-26-1': [dict(TV, isAvailable=False)],
        }

        for platform in ('iOS', 'tvOS'):
            with self.subTest(platform=platform), self.assertRaises(ValueError):
                select_destination(platform, devices)

    def test_cli_boots_selected_simulator_before_printing_destination(self):
        devices = {f'{RUNTIME}iOS-27-2': [OTHER_PHONE, PHONE], f'{RUNTIME}tvOS-27-2': [TV]}
        boot = ['xcrun', 'simctl', 'bootstatus', PHONE_ID, '-b']
        stdout = io.StringIO()

        def check_output_at_boot(*args, **kwargs):
            self.assertEqual(stdout.getvalue(), '')

        with patch('sys.argv', ['apple_simulator.py', 'iOS']), redirect_stdout(stdout), \
                patch('apple_simulator.subprocess.check_output', return_value=json.dumps({'devices': devices})), \
                patch('apple_simulator.subprocess.run', side_effect=check_output_at_boot) as run:
            main()

        run.assert_called_once_with(boot, check=True, timeout=360, stdout=sys.stderr)
        self.assertEqual(stdout.getvalue(), f'platform=iOS Simulator,id={PHONE_ID}\n')

    def test_cli_fails_without_issuing_destination_when_boot_times_out(self):
        devices = {f'{RUNTIME}tvOS-27-2': [TV]}
        boot = ['xcrun', 'simctl', 'bootstatus', TV_ID, '-b']
        stdout = io.StringIO()
        with patch('sys.argv', ['apple_simulator.py', 'tvOS']), redirect_stdout(stdout), \
                patch('apple_simulator.subprocess.check_output', return_value=json.dumps({'devices': devices})), \
                patch('apple_simulator.subprocess.run', side_effect=subprocess.TimeoutExpired(boot, 360)):
            with self.assertRaisesRegex(SystemExit, 'Simulator boot readiness failed for tvOS .*timed out'):
                main()

        self.assertEqual(stdout.getvalue(), '')


class AppleSimulatorPhaseTests(unittest.TestCase):
    environment = {'RUNNER_TEMP': '/runner/temp', 'MARKETING': '26.12.27', 'SOURCE': 'dev', 'REVISION': 'revision'}

    def test_builds_once_and_checks_each_target_before_advancing(self):
        with patch.dict('os.environ', self.environment), \
                patch.object(apple_simulator_tests, 'report'), \
                patch.object(apple_simulator_tests, 'run_phase', return_value=True) as phase, \
                patch.object(apple_simulator_tests, 'result_passed', return_value=True) as result:
            self.assertTrue(apple_simulator_tests.validate('AlreadyOnPhone', 'iPhone', 'PhoneTests', 'PhoneJourney'))
        build, units, ui = [call.args[2] for call in phase.call_args_list]
        self.assertEqual([command[-1] for command in [build, units, ui]],
                         ['build-for-testing', 'test-without-building', 'test-without-building'])
        self.assertEqual(build[:-1], units[:-4])
        self.assertEqual(build[:-1], ui[:-4])
        self.assertEqual(units[-4], '-only-testing:PhoneTests')
        self.assertEqual(ui[-4], '-only-testing:PhoneJourney')
        self.assertEqual(result.call_count, 2)

    def test_tv_ui_is_skipped_if_unit_run_or_result_validation_fails(self):
        for unit_finished, unit_valid in [(False, True), (True, False)]:
            with self.subTest(unit_finished=unit_finished, unit_valid=unit_valid), \
                    patch.dict('os.environ', self.environment), \
                    patch.object(apple_simulator_tests, 'report') as report, \
                    patch.object(apple_simulator_tests, 'run_phase', side_effect=[True, unit_finished]) as phase, \
                    patch.object(apple_simulator_tests, 'result_passed', return_value=unit_valid) as result:
                self.assertFalse(apple_simulator_tests.validate('AlreadyOnTV', 'Apple TV', 'TVTests', 'TVJourney'))
                self.assertEqual(phase.call_count, 2)
                result.assert_called_once_with('TVTests', Path('/runner/temp/TVTests.xcresult'))
                report.assert_called_with('- TVJourney skipped after unit validation failed')
