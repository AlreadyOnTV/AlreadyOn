"""Build simulator test products once, then validate units before UI journeys."""

import argparse
import json
import os
from pathlib import Path
import subprocess
import time


def report(line):
    print(line, flush=True)
    with open(os.environ['GITHUB_STEP_SUMMARY'], 'a', encoding='utf-8') as summary:
        summary.write(line + '\n')


def run_phase(name, minutes, command):
    started = time.monotonic()
    print(f'::group::{name} ({minutes}-minute limit)', flush=True)
    status = 'passed'
    try:
        subprocess.run(command, check=True, timeout=minutes * 60)
    except subprocess.TimeoutExpired:
        status = f'timed out after {minutes} minutes'
    except (OSError, subprocess.CalledProcessError) as error:
        status = f'failed ({error})'
    finally:
        print('::endgroup::', flush=True)
    report(f'- {name}: {status} in {time.monotonic() - started:.0f}s')
    return status == 'passed'


def result_passed(target, result):
    try:
        counts = json.loads(subprocess.check_output(
            ['xcrun', 'xcresulttool', 'get', 'test-results', 'summary', '--path', str(result)],
            timeout=30,
        ))
        passed = counts['passedTests']
        failed = counts['failedTests']
        skipped = counts['skippedTests']
    except (OSError, KeyError, ValueError, subprocess.SubprocessError) as error:
        print(f'{target} result summary unavailable: {error}', flush=True)
        report(f'- {target} test counts unavailable')
        return False
    report(f'- {target}: {passed} passed, {failed} failed, {skipped} skipped')
    return passed > 0 and failed == 0


def validate(scheme, destination, unit_target, ui_target):
    runner_temp = Path(os.environ['RUNNER_TEMP'])
    xcodebuild = [
        'xcodebuild', '-project', 'AlreadyOn.xcodeproj', '-scheme', scheme,
        '-configuration', 'Release', '-destination', destination,
        '-derivedDataPath', str(runner_temp / 'ViewerBuild'), '-parallel-testing-enabled', 'NO',
        'CODE_SIGNING_ALLOWED=NO', 'ENABLE_TESTABILITY=YES',
        f"MARKETING_VERSION={os.environ['MARKETING']}",
        f"ALREADYON_SOURCE={os.environ['SOURCE']}", f"ALREADYON_REVISION={os.environ['REVISION']}",
    ]
    # The fixture wrapper keeps the same HTTPS listener alive from resource
    # copying through both suites. The bundled config contains that port.
    report(f"### {scheme} at {os.environ['REVISION']}")
    if not run_phase('Build Release test products', 16, [*xcodebuild, 'build-for-testing']):
        return False
    for target, minutes in [(unit_target, 6), (ui_target, 22)]:
        result = runner_temp / f'{target}.xcresult'
        finished = run_phase(target, minutes, [
            *xcodebuild, f'-only-testing:{target}', '-resultBundlePath', str(result), 'test-without-building',
        ])
        # Report a partial result if Xcode wrote one, even when it failed.
        valid = result_passed(target, result)
        if not finished or not valid:
            if target == unit_target:
                report(f'- {ui_target} skipped after unit validation failed')
            return False
    return True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('scheme')
    parser.add_argument('destination')
    parser.add_argument('unit_target')
    parser.add_argument('ui_target')
    args = parser.parse_args()
    return 0 if validate(args.scheme, args.destination, args.unit_target, args.ui_target) else 1


if __name__ == '__main__':
    raise SystemExit(main())
