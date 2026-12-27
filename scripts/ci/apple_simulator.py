"""Select and boot an installed iPhone or Apple TV simulator for xcodebuild."""

import argparse
import json
import re
import subprocess
import sys


MODELS = {
    'iOS': ('iPhone', 'iPhone 17'),
    'tvOS': ('Apple TV', 'Apple TV 4K (3rd generation)'),
}


def select_destination(platform, devices):
    """Return the destination for a simctl devices mapping or raise ValueError."""
    if platform not in MODELS:
        raise ValueError(f'Unsupported simulator platform {platform}')
    family, preferred = MODELS[platform]
    runtime_pattern = re.compile(
        rf'com\.apple\.CoreSimulator\.SimRuntime\.{platform}-([0-9]+)(?:-([0-9]+))?(?:-([0-9]+))?'
    )
    candidates = []
    for runtime, runtime_devices in devices.items():
        match = runtime_pattern.fullmatch(runtime)
        if not match:
            continue
        version = tuple(int(part or 0) for part in match.groups())
        if version < (17, 0, 0):
            continue
        for device in runtime_devices:
            name = device.get('name', '')
            udid = device.get('udid')
            if udid and device.get('isAvailable') and (name == family or name.startswith(f'{family} ')):
                candidates.append((version, name == preferred, udid))
    if not candidates:
        raise ValueError(f'No available {family} simulator with a {platform} 17 or later runtime')
    _, _, udid = max(candidates)
    return f'platform={platform} Simulator,id={udid}'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('platform', choices=MODELS)
    args = parser.parse_args()
    try:
        inventory = subprocess.check_output(
            ['xcrun', 'simctl', 'list', 'devices', 'available', '--json'], text=True, timeout=180
        )
        destination = select_destination(args.platform, json.loads(inventory)['devices'])
    except (KeyError, ValueError, OSError, subprocess.SubprocessError) as error:
        raise SystemExit(f'Simulator selection failed: {error}')

    # Wait for the selected device to finish booting before XCTest opens its
    # connection. Keep progress in the job log, outside the captured destination.
    udid = destination.split(',id=', 1)[1]
    try:
        subprocess.run(['xcrun', 'simctl', 'bootstatus', udid, '-b'],
                       check=True, timeout=360, stdout=sys.stderr)
    except (OSError, subprocess.SubprocessError) as error:
        raise SystemExit(f'Simulator boot readiness failed for {args.platform} ({udid}): {error}')
    print(destination)


if __name__ == '__main__':
    main()
