"""Archive both Apple apps and release only processed internal TestFlight builds."""
import base64
from contextlib import contextmanager
from datetime import datetime, timezone
from hashlib import sha1
import os
from pathlib import Path
import plistlib
import re
import secrets
import shlex
import subprocess
import sys
import tempfile
import time
from uuid import UUID

from apple_connect import Connect, GROUP, build_serial, next_build_number


PLATFORMS = {
    'IOS': ('iOS', 'AlreadyOnPhone', 'iPhoneOS', 'APPLE_IOS_PROVISIONING_PROFILE_BASE64'),
    'TV_OS': ('tvOS', 'AlreadyOnTV', 'AppleTVOS', 'APPLE_TVOS_PROVISIONING_PROFILE_BASE64'),
}
CREDENTIALS = (
    'APPLE_DISTRIBUTION_CERTIFICATE_BASE64', 'APPLE_DISTRIBUTION_CERTIFICATE_PASSWORD',
    'APPLE_ASC_KEY_ID', 'APPLE_ASC_ISSUER_ID', 'APPLE_ASC_PRIVATE_KEY',
    *(platform[3] for platform in PLATFORMS.values()),
)


def command(*args, capture=False, quiet=False, cwd=None):
    result = subprocess.run(args, cwd=cwd, stdout=subprocess.PIPE if capture else None,
                            stderr=subprocess.PIPE if quiet else None, check=False)
    if result.returncode:
        # Arguments to security can contain signing passwords.
        raise RuntimeError(f'{args[0]} exited with status {result.returncode}')
    return result.stdout


@contextmanager
def signing_keychain(directory, certificate, password):
    keychain = directory / 'distribution.keychain-db'
    keychain_password = secrets.token_urlsafe(32)
    previous = shlex.split(command('security', 'list-keychains', '-d', 'user', capture=True).decode())
    command('security', 'create-keychain', '-p', keychain_password, keychain, quiet=True)
    try:
        command('security', 'set-keychain-settings', '-lut', '7200', keychain)
        command('security', 'unlock-keychain', '-p', keychain_password, keychain, quiet=True)
        command('security', 'import', certificate, '-k', keychain, '-f', 'pkcs12', '-P', password,
                '-T', '/usr/bin/codesign', quiet=True)
        command('security', 'set-key-partition-list', '-S', 'apple-tool:,apple:', '-s',
                '-k', keychain_password, keychain, capture=True, quiet=True)
        command('security', 'list-keychains', '-d', 'user', '-s', keychain, *previous)
        identities = command('security', 'find-identity', '-v', '-p', 'codesigning', keychain, capture=True)
        fingerprints = re.findall(rb'([0-9A-F]{40}) "Apple Distribution: [^"]+"', identities)
        if len(fingerprints) != 1:
            raise ValueError('The PKCS#12 must contain one valid Apple Distribution identity')
        yield fingerprints[0].decode()
    finally:
        try:
            command('security', 'list-keychains', '-d', 'user', '-s', *previous)
        finally:
            command('security', 'delete-keychain', keychain, quiet=True)


def read_profile(profile_path, platform, team, bundle, fingerprint):
    profile = plistlib.loads(command('security', 'cms', '-D', '-i', profile_path, capture=True))
    entitlements = profile['Entitlements']
    prefixes = profile['ApplicationIdentifierPrefix']
    expires = profile['ExpirationDate'].replace(tzinfo=timezone.utc)
    if (team not in profile['TeamIdentifier'] or platform not in profile['Platform']
            or entitlements.get('com.apple.developer.team-identifier') != team
            or entitlements.get('application-identifier') not in {f'{prefix}.{bundle}' for prefix in prefixes}
            or entitlements.get('get-task-allow') is not False
            or entitlements.get('beta-reports-active') is not True
            or profile.get('ProvisionedDevices') or profile.get('ProvisionsAllDevices')
            or expires <= datetime.now(timezone.utc)):
        raise ValueError(f'{platform} requires a current App Store profile for the exact team and bundle ID')
    if fingerprint not in {
        sha1(cert, usedforsecurity=False).hexdigest().upper() for cert in profile['DeveloperCertificates']
    }:
        raise ValueError(f'{platform} profile does not include the supplied distribution certificate')
    UUID(profile['UUID'])
    return profile


def export_options(team, bundle, profile, fingerprint):
    return {
        'method': 'app-store-connect',
        'destination': 'upload',
        'signingStyle': 'manual',
        'teamID': team,
        'signingCertificate': fingerprint,
        'provisioningProfiles': {bundle: profile['UUID']},
        'testFlightInternalTestingOnly': True,
        'manageAppVersionAndBuildNumber': False,
    }


def secret_bytes(value):
    return base64.b64decode(''.join(value.split()), validate=True)


def archive_app(project, scheme, platform, archive, settings):
    command('xcodebuild', '-project', 'AlreadyOn.xcodeproj', '-scheme', scheme,
            '-configuration', 'Release', '-destination', f'generic/platform={platform}',
            '-archivePath', archive, *(f'{key}={value}' for key, value in settings.items()),
            'archive', cwd=project)


def verify_archive(archive, platform_sdk, profile, settings):
    apps = list((archive / 'Products' / 'Applications').glob('*.app'))
    if len(apps) != 1:
        raise ValueError(f'Expected one application in {archive.name}')
    app = apps[0]
    command('codesign', '--verify', '--deep', '--strict', app)
    info = plistlib.loads((app / 'Info.plist').read_bytes())
    expected = {'CFBundleIdentifier': settings['PRODUCT_BUNDLE_IDENTIFIER'],
                'CFBundleShortVersionString': settings['MARKETING_VERSION'],
                'CFBundleVersion': settings['CURRENT_PROJECT_VERSION'],
                'CFBundleSupportedPlatforms': [platform_sdk],
                'AlreadyOnSource': settings['ALREADYON_SOURCE'],
                'AlreadyOnRevision': settings['ALREADYON_REVISION']}
    if any(info.get(key) != value for key, value in expected.items()):
        raise ValueError(f'{archive.name} identity, version or provenance does not match the release')
    # The signed app records the actual SDK regardless of the runner label or deployment target.
    sdk_name = info.get('DTSDKName')
    sdk_version = re.fullmatch(rf'{platform_sdk.lower()}([0-9]+)(?:\.[0-9]+)*', str(sdk_name))
    if not sdk_version or int(sdk_version[1]) < 27:
        raise ValueError(f'{archive.name} requires {platform_sdk} SDK 27 or later (found {sdk_name!r})')
    if any(app.rglob('household.mp4')):
        raise ValueError(f'{archive.name} unexpectedly contains the synthetic simulator resource')
    embedded = plistlib.loads(command('security', 'cms', '-D', '-i', app / 'embedded.mobileprovision', capture=True))
    if embedded['UUID'] != profile['UUID']:
        raise ValueError(f'{archive.name} was signed with a different provisioning profile')
    print(f'Verified {archive.name} SDK {sdk_name}.', flush=True)


def sign_and_upload(project, directory, credentials, release, bundle, team, cert, key, before_upload):
    profile_dir = Path.home() / 'Library/Developer/Xcode/UserData/Provisioning Profiles'
    profile_dir.mkdir(parents=True, exist_ok=True)
    installed = []
    archives = []
    try:
        with signing_keychain(directory, cert, credentials['APPLE_DISTRIBUTION_CERTIFICATE_PASSWORD']) as identity:
            for platform, scheme, sdk, secret_name in PLATFORMS.values():
                mobileprovision = directory / f'{platform}.mobileprovision'
                mobileprovision.write_bytes(secret_bytes(credentials[secret_name]))
                profile = read_profile(mobileprovision, platform, team, bundle, identity)
                path = profile_dir / f"{profile['UUID']}.mobileprovision"
                if not path.exists():
                    installed.append(path)
                    path.write_bytes(mobileprovision.read_bytes())
                elif path.read_bytes() != mobileprovision.read_bytes():
                    raise ValueError(f'A different installed profile uses the UUID for {platform}')
                archive = directory / f'{scheme}.xcarchive'
                settings = dict(release, DEVELOPMENT_TEAM=team, CODE_SIGN_STYLE='Manual',
                                CODE_SIGN_IDENTITY=identity, PROVISIONING_PROFILE_SPECIFIER=profile['Name'],
                                PROVISIONING_PROFILE=profile['UUID'], PRODUCT_BUNDLE_IDENTIFIER=bundle)
                archive_app(project, scheme, platform, archive, settings)
                verify_archive(archive, sdk, profile, settings)
                options = directory / f'{scheme}.plist'
                options.write_bytes(plistlib.dumps(export_options(team, bundle, profile, identity)))
                archives.append((scheme, archive, options))
            # Use Xcode to upload with the internal-only export policy and no
            # public artifact. Both signed archives must verify before either upload.
            before_upload()
            for scheme, archive, options in archives:
                print(f'Uploading {scheme} to App Store Connect for internal testing.', flush=True)
                command('xcodebuild', '-exportArchive', '-archivePath', archive,
                        '-exportOptionsPlist', options, '-exportPath', directory / f'{scheme}-export',
                        '-allowProvisioningUpdates', '-authenticationKeyPath', key,
                        '-authenticationKeyID', credentials['APPLE_ASC_KEY_ID'],
                        '-authenticationKeyIssuerID', credentials['APPLE_ASC_ISSUER_ID'], cwd=project)
    finally:
        for profile in installed:
            profile.unlink(missing_ok=True)


def config():
    required = (*CREDENTIALS, 'APPLE_TEAM_ID', 'APPLE_BUNDLE_ID', 'SOURCE', 'REVISION', 'MARKETING', 'RELEASE_DAY')
    missing = [variable for variable in required if not os.environ.get(variable)]
    if missing:
        raise ValueError('Missing Apple release configuration: ' + ', '.join(missing))
    credentials = {name: os.environ.pop(name) for name in CREDENTIALS}
    team = os.environ['APPLE_TEAM_ID']
    bundle = os.environ['APPLE_BUNDLE_ID']
    if not re.fullmatch(r'[A-Z0-9]{10}', team) or not re.fullmatch(r'[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+', bundle):
        raise ValueError('Expected an Apple team ID and an explicit bundle ID')
    if not re.fullmatch(r'[A-Z0-9]{10}', credentials['APPLE_ASC_KEY_ID']):
        raise ValueError('Invalid App Store Connect API key ID')
    UUID(credentials['APPLE_ASC_ISSUER_ID'])
    return credentials, team, bundle


def distribute(project):
    credentials, team, bundle = config()
    origin = os.environ['SOURCE']
    revision = os.environ['REVISION']
    release_day = os.environ['RELEASE_DAY']
    notes = f'AlreadyOn {origin}\nSource {revision}\nRelease date {release_day}'
    with tempfile.TemporaryDirectory(prefix='alreadyon-apple-', dir=os.environ['RUNNER_TEMP']) as temporary:
        directory = Path(temporary)
        cert = directory / 'distribution.p12'
        key = directory / f"AuthKey_{credentials['APPLE_ASC_KEY_ID']}.p8"
        cert.write_bytes(secret_bytes(credentials['APPLE_DISTRIBUTION_CERTIFICATE_BASE64']))
        key.write_text(credentials['APPLE_ASC_PRIVATE_KEY'].strip() + '\n')
        connect = Connect(key, credentials['APPLE_ASC_KEY_ID'], credentials['APPLE_ASC_ISSUER_ID'])
        app = connect.locate_app(bundle)
        group = connect.locate_group(app)
        previous = connect.stable_pair(app, notes) if origin == 'stable' else None
        if previous is None:
            marketing = connect.marketing_version(app, os.environ['MARKETING'])
            build = next_build_number(connect.latest_build_serial(app), time.time())
        else:
            marketing, build, builds = previous
        summary = Path(os.environ['GITHUB_STEP_SUMMARY'])
        with summary.open('a') as output:
            print(f"Apple release {marketing} ({build}), source `{revision}` from `{origin}` "
                  f"for {release_day}.", file=output)

        def before_upload():
            if connect.locate_group(app) != group:
                raise ValueError('The internal TestFlight group changed during signing')
            if (connect.latest_build_serial(app) >= build_serial(build)
                    or connect.marketing_version(app, marketing) != marketing):
                raise ValueError('App Store Connect has newer versions. Rerun to allocate again')

        if previous is None:
            release = {'MARKETING_VERSION': marketing, 'CURRENT_PROJECT_VERSION': build,
                       'ALREADYON_SOURCE': origin, 'ALREADYON_REVISION': revision}
            sign_and_upload(project, directory, credentials, release, bundle, team, cert, key, before_upload)
            builds = connect.wait_for_pair(app, PLATFORMS, marketing, build)
            for identifier in builds:
                connect.write_notes(identifier, notes)
        else:
            print(f'Using previously processed Stable pair {marketing} ({build}).', flush=True)
        if connect.locate_group(app) != group:
            raise ValueError('The internal TestFlight group changed while the apps processed')
        connect.assign_pair(group, builds)
        with summary.open('a') as output:
            print(f'Apple confirmed both internal-only builds in **{GROUP}**.', file=output)


if __name__ == '__main__':
    try:
        distribute(Path(sys.argv[1]).resolve())
    except (KeyError, OSError, RuntimeError, ValueError, subprocess.CalledProcessError) as error:
        raise SystemExit(f'Apple TestFlight delivery failed: {error}')
