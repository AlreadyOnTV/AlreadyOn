"""Exercise Apple publication boundaries without a Mac or distribution credentials."""
from contextlib import nullcontext
import json
import plistlib
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import apple_connect
import apple_source
import apple_testflight


ROOT = Path(__file__).resolve().parents[2]
SHA = '1' * 40
OTHER_SHA = '2' * 40
REPO = 'AlreadyOnTV/AlreadyOn'


class AppleSourceTests(unittest.TestCase):
    def test_manual_uses_dispatched_commit_and_eastern_date(self):
        env = {'GITHUB_REF': 'refs/heads/dev', 'GITHUB_EVENT_NAME': 'workflow_dispatch',
               'GITHUB_REPOSITORY': REPO, 'GITHUB_RUN_ID': '23', 'GITHUB_SHA': SHA}
        with patch.object(apple_source, 'capture', return_value=SHA), \
                patch.object(apple_source, 'github', return_value={'created_at': '2026-02-04T03:00:00Z'}), \
                patch.object(apple_source.subprocess, 'run') as command:
            source = apple_source.choose_source(env)
        self.assertEqual(source, {'revision': SHA, 'origin': 'dev', 'marketing': '26.2.3',
                                  'release_day': '26.02.03'})
        command.assert_called_once_with(['git', 'cat-file', '-e', f'{SHA}:apps/apple/project.yml'], check=True)
        for ref in ('refs/heads/other', 'refs/tags/main'):
            with self.assertRaisesRegex(ValueError, 'dev and main'):
                apple_source.choose_source(dict(env, GITHUB_REF=ref))

    def test_stable_requires_full_automation_inputs_and_enabled_main(self):
        env = {'STABLE_SOURCE': SHA, 'STABLE_RUN': '23', 'STABLE_ATTEMPT': '2',
               'GITHUB_REF': 'refs/heads/main', 'APPLE_DISTRIBUTION_ENABLED': 'true'}
        self.assertEqual(apple_source.stable_request(env), (SHA, '23', '2'))
        for replacement in ({'STABLE_RUN': ''}, {'STABLE_SOURCE': 'main'},
                            {'STABLE_ATTEMPT': '1/2'}, {'GITHUB_REF': 'refs/heads/dev'},
                            {'APPLE_DISTRIBUTION_ENABLED': ''}):
            with self.subTest(replacement=replacement), self.assertRaises(ValueError):
                apple_source.stable_request(dict(env, **replacement))

    def test_stable_source_must_match_the_successful_parent_attempt_receipt(self):
        run = {'event': 'workflow_dispatch', 'path': '.github/workflows/build_publish.yml',
               'head_branch': 'main', 'head_repository': {'full_name': REPO}, 'run_attempt': 2}
        job = {'name': 'Promote the selected Nightly image to latest', 'run_attempt': 1, 'conclusion': 'success'}
        receipt = {'revision': SHA, 'run_id': '23', 'attempt': '2', 'release_day': '26.02.03'}

        with tempfile.TemporaryDirectory() as directory:
            proof = Path(directory) / 'provenance.json'
            proof.write_text(json.dumps(receipt))
            with patch.object(apple_source, 'github', return_value=run), \
                    patch.object(apple_source, 'capture', return_value=json.dumps([{'jobs': [job]}])), \
                    patch.object(apple_source.subprocess, 'run') as download, \
                    patch.object(apple_source.tempfile, 'TemporaryDirectory', return_value=nullcontext(directory)):
                self.assertEqual(apple_source.stable_day(REPO, (SHA, '23', '2')), '26.02.03')
                self.assertIn('apple-stable-source-2', download.call_args.args[0])
                with self.assertRaisesRegex(ValueError, 'does not match'):
                    apple_source.stable_day(REPO, (OTHER_SHA, '23', '2'))
            with patch.object(apple_source, 'github', return_value=run), \
                    patch.object(apple_source, 'capture', return_value=json.dumps([{'jobs': [
                        job, dict(job, run_attempt=2, conclusion='failure')]}])), \
                    patch.object(apple_source.subprocess, 'run') as download:
                with self.assertRaisesRegex(ValueError, 'No successful Stable'):
                    apple_source.stable_day(REPO, (SHA, '23', '2'))
                download.assert_not_called()


class TestFlightTests(unittest.TestCase):
    def setUp(self):
        self.connect = apple_connect.Connect(Path('dummy.p8'), 'key', 'issuer')

    def test_new_numbers_are_ordered_numerically_and_valid_for_apple(self):
        self.assertEqual(apple_connect.build_serial('12.9'), 120900)
        self.assertEqual(apple_connect.next_build_number(120999, 1577836800), '12.10.1')
        self.assertEqual(apple_connect.next_build_number(120999, 1579056800), '12.20.1')
        self.assertEqual(apple_connect.greatest_marketing(['26.2.9', '26.10.1', '26.9.30']), '26.10.1')
        with self.assertRaises(ValueError):
            apple_connect.next_build_number(99999999, 1577836800)

    def test_export_is_internal_only_and_preserves_the_verified_version(self):
        options = apple_testflight.export_options('TEAM', 'test.bundle', {'UUID': 'profile'}, 'identity')
        self.assertEqual(options['method'], 'app-store-connect')
        self.assertEqual(options['destination'], 'upload')
        self.assertIs(options['testFlightInternalTestingOnly'], True)
        self.assertIs(options['manageAppVersionAndBuildNumber'], False)
        self.assertEqual(options['provisioningProfiles'], {'test.bundle': 'profile'})

    def test_second_archive_failure_blocks_both_uploads_and_cleans_up_profiles(self):
        credentials = {
            'APPLE_DISTRIBUTION_CERTIFICATE_PASSWORD': 'test-password',
            'APPLE_IOS_PROVISIONING_PROFILE_BASE64': 'cGhvbmU=',
            'APPLE_TVOS_PROVISIONING_PROFILE_BASE64': 'dHY=',
        }
        profiles = [{'UUID': platform, 'Name': platform} for platform in ('phone', 'tv')]
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            with patch.object(apple_testflight.Path, 'home', return_value=directory), \
                    patch.object(apple_testflight, 'signing_keychain', return_value=nullcontext('identity')), \
                    patch.object(apple_testflight, 'read_profile', side_effect=profiles), \
                    patch.object(apple_testflight, 'verify_archive'), \
                    patch.object(apple_testflight, 'archive_app', side_effect=[None, RuntimeError('tvOS archive')]), \
                    patch.object(apple_testflight, 'command') as command:
                with self.assertRaisesRegex(RuntimeError, 'tvOS archive'):
                    apple_testflight.sign_and_upload(directory, directory, credentials, {}, 'test.bundle',
                                                     'team', directory / 'cert', directory / 'key',
                                                     lambda: self.fail('Upload started despite an archive failure'))
                command.assert_not_called()
            installed = directory / 'Library/Developer/Xcode/UserData/Provisioning Profiles'
            self.assertEqual(list(installed.iterdir()), [])

    def test_rejects_other_audiences_and_export_compliance_failures(self):
        attrs = {'processingState': 'VALID', 'buildAudienceType': 'APP_STORE_ELIGIBLE', 'expired': False}
        candidate = {'id': 'test-build', 'attributes': attrs}
        with patch.object(self.connect, 'resources', return_value=iter([candidate])):
            with self.assertRaisesRegex(RuntimeError, 'valid internal-only'):
                self.connect.processed_build('app', 'IOS', '26.1.1', '1.1.1')
        attrs['buildAudienceType'] = 'INTERNAL_ONLY'
        with patch.object(self.connect, 'resources', return_value=iter([candidate])), \
                patch.object(self.connect, 'request', return_value={'data': {'attributes': {
                    'internalBuildState': 'MISSING_EXPORT_COMPLIANCE',
                }}}):
            with self.assertRaisesRegex(RuntimeError, 'MISSING_EXPORT_COMPLIANCE'):
                self.connect.processed_build('app', 'TV_OS', '26.1.1', '1.1.1')

    def test_group_adds_both_builds_in_one_request_and_retry_is_noop(self):
        expected = [{'type': 'builds', 'id': i} for i in ('phone', 'tv')]
        with patch.object(self.connect, 'resources', side_effect=[iter([]), iter(expected)]), \
                patch.object(self.connect, 'request') as request:
            self.connect.assign_pair('group', ['phone', 'tv'])
            request.assert_called_once_with('/v1/betaGroups/group/relationships/builds', body={'data': expected})
        with patch.object(self.connect, 'resources', return_value=iter(expected)), \
                patch.object(self.connect, 'request') as request:
            self.connect.assign_pair('group', ['phone', 'tv'])
            request.assert_not_called()

    def test_pair_lookup_compares_both_localizations_and_build_versions(self):
        note = 'AlreadyOn stable\nSource fixture'
        builds, included = [], []
        for identifier, platform in (('phone', 'IOS'), ('tv', 'TV_OS')):
            localization = {'id': identifier + '-locale', 'type': 'betaBuildLocalizations'}
            train = {'id': identifier + '-train', 'type': 'preReleaseVersions'}
            builds.append({'id': identifier, 'attributes': {'version': '20.2.1'}, 'relationships': {
                'betaBuildLocalizations': {'data': [localization]}, 'preReleaseVersion': {'data': train},
            }})
            included.extend([dict(localization, attributes={'locale': 'en-US', 'whatsNew': note}),
                             dict(train, attributes={'version': '26.1.1', 'platform': platform})])
        with patch.object(self.connect, 'pages', return_value=[{'data': builds, 'included': included}]), \
                patch.object(self.connect, 'processed_build', side_effect=['phone', 'tv']):
            self.assertEqual(self.connect.stable_pair('app', note), ('26.1.1', '20.2.1', ['phone', 'tv']))
        included[2]['attributes']['whatsNew'] = 'other source'
        with patch.object(self.connect, 'pages', return_value=[{'data': builds, 'included': included}]), \
                patch.object(self.connect, 'processed_build') as lookup:
            self.assertIsNone(self.connect.stable_pair('app', note))
            lookup.assert_not_called()

    def test_archive_requires_matching_platform_sdk_27_or_later(self):
        settings = dict(PRODUCT_BUNDLE_IDENTIFIER='test.app', MARKETING_VERSION='1.0',
                        CURRENT_PROJECT_VERSION='1', ALREADYON_SOURCE='dev', ALREADYON_REVISION=SHA)
        cases = (
            ('iPhoneOS', 'iphoneos27.0', True),
            ('AppleTVOS', 'appletvos27.2', True),
            ('iPhoneOS', 'iphoneos28.0', True),
            ('iPhoneOS', 'iphoneos26.6', False),
            ('AppleTVOS', 'appletvos26.6', False),
            ('AppleTVOS', 'iphoneos27.2', False),
            ('iPhoneOS', 'iphonesimulator27.2', False),
            ('iPhoneOS', 'iphoneos27.beta', False),
            ('iPhoneOS', None, False),
        )
        for platform, sdk_name, valid in cases:
            with self.subTest(platform=platform, sdk=sdk_name), tempfile.TemporaryDirectory() as directory:
                archive = Path(directory)
                app = archive / 'Products/Applications/Test.app'
                app.mkdir(parents=True)
                info = dict(CFBundleIdentifier='test.app', CFBundleShortVersionString='1.0', CFBundleVersion='1',
                            CFBundleSupportedPlatforms=[platform], AlreadyOnSource='dev', AlreadyOnRevision=SHA)
                if sdk_name is not None:
                    info['DTSDKName'] = sdk_name
                (app / 'Info.plist').write_bytes(plistlib.dumps(info))
                profile = {'UUID': 'test-profile'}
                with patch.object(apple_testflight, 'command', return_value=plistlib.dumps(profile)):
                    if valid:
                        apple_testflight.verify_archive(archive, platform, profile, settings)
                    else:
                        with self.assertRaisesRegex(ValueError, 'SDK 27 or later'):
                            apple_testflight.verify_archive(archive, platform, profile, settings)

    def test_archive_rejects_nested_simulator_media_before_upload(self):
        settings = dict(PRODUCT_BUNDLE_IDENTIFIER='test.app', MARKETING_VERSION='1.0',
                        CURRENT_PROJECT_VERSION='1', ALREADYON_SOURCE='dev', ALREADYON_REVISION=SHA)
        info = dict(CFBundleIdentifier='test.app', CFBundleShortVersionString='1.0', CFBundleVersion='1',
                    CFBundleSupportedPlatforms=['iPhoneOS'], DTSDKName='iphoneos27.2',
                    AlreadyOnSource='dev', AlreadyOnRevision=SHA)
        with tempfile.TemporaryDirectory() as directory, patch.object(apple_testflight, 'command') as command:
            archive = Path(directory)
            app = archive / 'Products/Applications/Test.app'
            (app / 'Resources').mkdir(parents=True)
            (app / 'Info.plist').write_bytes(plistlib.dumps(info))
            (app / 'Resources/household.mp4').touch()
            with self.assertRaisesRegex(ValueError, 'synthetic simulator resource'):
                apple_testflight.verify_archive(archive, 'iPhoneOS', {}, settings)
            command.assert_called_once_with('codesign', '--verify', '--deep', '--strict', app)

    def test_workflows_isolate_apple_distribution_and_gate_signing_on_both_tests(self):
        workflow = (ROOT / '.github/workflows/apple_publish.yml').read_text()
        stable = (ROOT / '.github/workflows/build_publish.yml').read_text().split('  stable_apple:\n', 1)[1]
        self.assertIn('  workflow_dispatch:', workflow)
        self.assertNotIn('  pull_request:', workflow)
        self.assertNotIn('  push:', workflow)
        self.assertIn('group: apple-internal-testflight', workflow)
        self.assertIn('queue: max', workflow)
        apple_jobs = workflow.split('  simulator:\n', 1)[1].split('  summary:\n', 1)[0]
        simulator, distribution = apple_jobs.split('  distribute:\n', 1)
        self.assertIn('DEVELOPER_DIR: /Applications/Xcode_27.3.app/Contents/Developer', workflow)
        self.assertIn('    runs-on: xcode-27\n', simulator)
        self.assertIn('    runs-on: xcode-27\n', distribution)
        self.assertIn('AlreadyOnPhone', simulator)
        self.assertIn('AlreadyOnTV', simulator)
        self.assertIn('apple_simulator.py "$PLATFORM"', simulator)
        self.assertIn('DESTINATION: ${{ steps.boot.outputs.destination }}', simulator)
        self.assertIn('fail-fast: false', simulator)
        self.assertIn('timeout-minutes: 40', simulator)
        self.assertIn('apple_playback_fixture.py Resources/household.mp4 Generated/PlaybackFixture.json', simulator)
        self.assertIn('if: needs.select.outputs.revision != github.sha', simulator)
        self.assertIn('sparse-checkout: scripts/ci/apple_simulator_tests.py', simulator)
        self.assertIn('"$POLICY_DIR/scripts/ci/apple_simulator_tests.py" "$SCHEME" "$DESTINATION" "$UNIT_TARGET" "$UI_TARGET"',
                      simulator)
        for units, ui in [('PhoneTests', 'PhoneJourney'), ('TVTests', 'TVJourney')]:
            self.assertIn(f'units: {units}\n            ui: {ui}', simulator)
        self.assertNotIn('apple_playback_fixture.py', distribution)
        self.assertNotIn('secrets.', simulator)
        self.assertIn('needs: [select, simulator]', distribution)
        self.assertIn('environment: apple-testflight', distribution)
        self.assertIn("if: vars.APPLE_DISTRIBUTION_ENABLED == 'true'", distribution)
        self.assertNotIn('actions/upload-artifact', distribution)
        self.assertIn("github.ref == 'refs/heads/main'", stable)
        self.assertIn("inputs.operation == 'stable' && needs.stable_image.result == 'success'", stable)
        self.assertIn("vars.APPLE_DISTRIBUTION_ENABLED == 'true'", stable)
        self.assertIn('continue-on-error: true', stable)
        self.assertIn('SOURCE_SHA: ${{ needs.stable_select.outputs.source_sha }}', stable)
        self.assertIn('gh workflow run apple_publish.yml', stable)
