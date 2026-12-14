"""Exercise simulator destination selection using synthetic simctl inventories."""
import unittest

from apple_simulator import select_destination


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
