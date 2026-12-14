"""Select a manual GitHub source or verify the exact source of a Stable promotion."""
from datetime import datetime
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
from zoneinfo import ZoneInfo

from release_dates import parse_day


def capture(*args):
    return subprocess.check_output(args, text=True).strip()


def github(path):
    return json.loads(capture('gh', 'api', path))


def stable_request(env):
    values = [env.get(name, '') for name in ('STABLE_SOURCE', 'STABLE_RUN', 'STABLE_ATTEMPT')]
    if not any(values):
        return None
    source, run_id, attempt = values
    if not re.fullmatch(r'[0-9a-f]{40}', source) or not all(
            re.fullmatch(r'[1-9][0-9]{0,19}', number) for number in (run_id, attempt)):
        raise ValueError('Stable automation requires the exact SHA, parent run ID and attempt')
    if env['GITHUB_REF'] != 'refs/heads/main' or env.get('APPLE_DISTRIBUTION_ENABLED') != 'true':
        raise ValueError('Stable automation requires enabled Apple distribution on main')
    return source, run_id, attempt


def stable_day(repository, request):
    source, run_id, attempt = request
    endpoint = f'repos/{repository}/actions/runs/{run_id}'
    run = github(f'{endpoint}/attempts/{attempt}')
    if not (run['event'] == 'workflow_dispatch'
            and run['path'] == '.github/workflows/build_publish.yml'
            and run['head_branch'] == 'main'
            and run['head_repository']['full_name'].lower() == repository.lower()
            and str(run['run_attempt']) == attempt):
        raise ValueError('The supplied run is not the requested Stable workflow attempt on main')
    # A rerun of a failed dispatcher can reuse a successful promotion job from an
    # earlier attempt, so inspect the newest promotion job at or before this attempt.
    pages = json.loads(capture('gh', 'api', '--paginate', '--slurp', f'{endpoint}/jobs?filter=all&per_page=100'))
    promotions = [job for page in pages for job in page['jobs']
                  if job['name'] == 'Promote the selected Nightly image to latest'
                  and job['run_attempt'] <= int(attempt)]
    if not promotions or max(promotions, key=lambda job: job['run_attempt'])['conclusion'] != 'success':
        raise ValueError('No successful Stable image promotion supports this dispatch')
    with tempfile.TemporaryDirectory() as directory:
        subprocess.run(['gh', 'run', 'download', run_id, '--repo', repository,
                        '--name', f'apple-stable-source-{attempt}', '--dir', directory], check=True)
        provenance = json.loads((Path(directory) / 'provenance.json').read_text())
    if provenance != {'revision': source, 'run_id': run_id, 'attempt': attempt,
                      'release_day': provenance['release_day']}:
        raise ValueError('The supplied source does not match the promoted Stable source')
    return provenance['release_day']


def choose_source(env):
    ref = env['GITHUB_REF']
    if ref not in ('refs/heads/dev', 'refs/heads/main'):
        raise ValueError('Apple release workflow can run only from the dev and main branches')
    if env['GITHUB_EVENT_NAME'] != 'workflow_dispatch':
        raise ValueError('Apple releases require a workflow dispatch')
    repository = env['GITHUB_REPOSITORY']
    request = stable_request(env)
    workflow_sha = capture('git', 'rev-parse', 'HEAD')
    if workflow_sha != env['GITHUB_SHA']:
        raise ValueError('Source selection requires the exact workflow checkout')
    if request is None:
        created = github(f"repos/{repository}/actions/runs/{env['GITHUB_RUN_ID']}")['created_at']
        day = datetime.fromisoformat(created).astimezone(ZoneInfo('America/New_York')).strftime('%y.%m.%d')
        revision, origin = workflow_sha, ref.rsplit('/', 1)[-1]
    else:
        day = stable_day(repository, request)
        revision, origin = request[0], 'stable'
        subprocess.run(['git', 'merge-base', '--is-ancestor', revision, workflow_sha], check=True)
    date = parse_day(day)
    marketing = f'{date.year % 100}.{date.month}.{date.day}'
    subprocess.run(['git', 'cat-file', '-e', f'{revision}:apps/apple/project.yml'], check=True)
    return {'revision': revision, 'origin': origin, 'marketing': marketing, 'release_day': day}


if __name__ == '__main__':
    try:
        selected = choose_source(os.environ)
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError) as error:
        raise SystemExit(f'Apple source selection failed: {error}')
    with open(os.environ['GITHUB_OUTPUT'], 'a') as output:
        for field, value in selected.items():
            print(f'{field}={value}', file=output)
    print(f"Selected Apple source {selected['revision']} ({selected['origin']}, {selected['marketing']}).")
