"""Generate source-scoped product notes from GitHub PRs/issues; preserve built snapshots."""
import re
import json
import subprocess

CHANGES = '## Changes'
KNOWN = '# Known Issues'
NOTE_HEADING = '## Release Notes'
PREFIXES = {'New Features': '[Feature] ', 'Bugfixes': '[Bugfix] ', 'Other Changes': '', 'Changes': '', 'Known Issues': ''}
ALIASES = {'Features': 'New Features', 'Improvements': 'New Features', 'Bug fixes': 'Bugfixes'}
EMPTY = {'New Features': 'No new features in this release.',
         'Bugfixes': 'No bugfixes in this release.',
         'Other Changes': 'No other changes in this release.',
         'Changes': 'No changes in this release.',
         'Known Issues': 'No known issues are currently listed for this release.'}
START = '<!-- end-user-changelog:start -->'
END = '<!-- end-user-changelog:end -->'


def render_changes(changes, known):
    return (CHANGES + '\n\n' + '\n'.join(changes or ['- ' + EMPTY['Changes']]) +
            '\n\n' + KNOWN + '\n\n' + '\n'.join(known or ['- ' + EMPTY['Known Issues']]))


def render_fragments(fragments):
    """Normalize published legacy snapshots using only their explicit headings."""
    changes, known = [], []
    for fragment in fragments:
        section = None
        for line in fragment.splitlines():
            if not line.strip() or line.strip() == '<!-- android-release -->':
                continue
            heading = re.fullmatch(r'#{1,2} (.+)', line)
            if heading:
                section = ALIASES.get(heading[1], heading[1])
                if section not in PREFIXES:
                    raise ValueError('Release notes require supported headings')
                continue
            if section and line in {EMPTY[section], '- ' + EMPTY[section]}:
                continue
            if not section or not re.fullmatch(r'- \S.*', line):
                raise ValueError('Release notes require supported headings and single-line bullet entries')
            if section == 'Known Issues':
                known.append(line)
            else:
                changes.append('- ' + PREFIXES[section] + line[2:])
    return render_changes(changes, known)


def pr_notes(body, number):
    """Read one top-level, unfenced section of single-line Markdown bullets."""
    section_count = 0
    bullets = []
    in_notes = False
    fence = None
    for line in (body or '').splitlines():
        match = re.match(r'^ {0,3}(`{3,}|~{3,})(.*)$', line)
        if fence:
            if match and match[1][0] == fence[0] and len(match[1]) >= len(fence) and not match[2].strip():
                fence = None
            continue
        if match and not in_notes:
            fence = match[1]
            continue
        if re.match(r'^#{1,2} +', line):
            in_notes = line.rstrip() == NOTE_HEADING
            section_count += in_notes
            continue
        if not in_notes or not line.strip():
            continue
        bullet = re.fullmatch(r'- (\S.*)', line)
        if not bullet or bullet[1].strip() in {'[Feature]', '[Bugfix]'} or START in line or END in line:
            raise ValueError(f'PR #{number}: {NOTE_HEADING} requires nonempty, single-line "- " bullets')
        bullets.append(line)
    if section_count != 1 or not bullets:
        raise ValueError(f'PR #{number}: add exactly one {NOTE_HEADING} section with at least one bullet')
    return bullets


def promotion_changes(body, changes=None):
    """Stable summarizes its own range while retaining the tested known-issue snapshot."""
    notes = render_fragments([published_changelog(body)])
    if changes is None:
        return notes
    known = notes.split('\n\n' + KNOWN, 1)[1]
    changes = render_fragments([changes]).split('\n\n' + KNOWN, 1)[0]
    return changes + '\n\n' + KNOWN + known


def github_json(*args):
    """Read metadata through the workflow token; errors must stop publication."""
    return json.loads(subprocess.check_output(['gh', *args], text=True))


def github_pages(endpoint):
    pages = github_json('api', '--paginate', '--slurp', endpoint)
    return [item for page in pages for item in page]


def labels(item):
    return {label['name'].lower() for label in item.get('labels', [])}


def kind(item):
    names = labels(item)
    title = item.get('title', '').lower()
    if re.match(r'(?:\[feature\]|feature(?: request)?:|feat(?:\([^)]*\))?:)', title):
        return 'New Features'
    if names & {'bug', 'type:bug'} or re.match(r'(?:\[bug\]|bug:|fix(?:\([^)]*\))?:)', title):
        return 'Bugfixes'
    if names & {'feature', 'enhancement', 'type:feature'} or re.match(r'(?:\[feature\]|feature:|feat(?:\([^)]*\))?:)', title):
        return 'New Features'
    return None


def issue_line(issue):
    # Preserve exact issue titles while keeping each generated entry on one line.
    title = ' '.join(issue['title'].split())
    return f"- [{title}]({issue['html_url']})"


def priority(issue):
    names = labels(issue)
    for rank, aliases in enumerate([{'p0', 'priority:critical', 'critical'},
                                    {'p1', 'priority:high', 'high'},
                                    {'p2', 'priority:medium', 'medium'}]):
        if names & aliases:
            return rank, issue['number']
    return 3, issue['number']


def source_commits(sha, baseline_tag):
    """Use Git ancestry, not merge dates, to exclude future and unrelated work."""
    if baseline_tag:
        subprocess.run(['git', 'merge-base', '--is-ancestor', baseline_tag, sha], check=True)
    revision = f'{baseline_tag}..{sha}' if baseline_tag else sha
    return subprocess.check_output(['git', 'rev-list', '--reverse', revision], text=True).splitlines()


def generated_changes(repo, sha, baseline_tag):
    commits = source_commits(sha, baseline_tag)
    commit_set = set(commits)
    prs = set()
    for commit in commits:
        for pr in github_pages(f'repos/{repo}/commits/{commit}/pulls?per_page=100'):
            if pr.get('merged_at') and pr.get('merge_commit_sha') in commit_set:
                prs.add(pr['number'])
    changes, known = [], []
    fixed = set()
    for number in sorted(prs):
        pr = github_json('pr', 'view', str(number), '--repo', repo,
                         '--json', 'body,closingIssuesReferences')
        changes.extend(pr_notes(pr.get('body'), number))
        fixed.update(ref['url'] for ref in pr.get('closingIssuesReferences', []))
    issues = github_pages(f'repos/{repo}/issues?state=open&per_page=100')
    for issue in sorted(issues, key=priority):
        if 'pull_request' in issue or kind(issue) != 'Bugfixes' or issue['html_url'] in fixed:
            continue
        if labels(issue) & {'duplicate', 'invalid', 'wontfix', 'release:skip'}:
            continue
        known.append(issue_line(issue))
    return render_changes(changes, known)


def candidate_changes(repo, entries, tag, sha, baseline_tag, *, allow_source_replacement=False):
    """Freeze metadata at the built candidate so later issue edits cannot alter reruns."""
    entry = next((entry for entry in entries if entry['tag_name'] == tag), None)
    body = (entry or {}).get('body') or ''
    if START in body:
        if re.findall(r'Source commit: `([0-9a-f]{40})`', body) != [sha]:
            if allow_source_replacement:
                return generated_changes(repo, sha, baseline_tag)
            raise ValueError('Existing candidate notes belong to another source')
        baseline = re.findall(r'Changelog baseline: `([^`]+)`', body)
        if baseline != ([baseline_tag] if baseline_tag else []):
            raise ValueError('Existing candidate notes belong to another predecessor')
        return render_fragments([published_changelog(body)])
    return generated_changes(repo, sha, baseline_tag)


def published_changelog(body):
    """Stable notes come from the tested candidate, never from newer source changes."""
    if START not in body or END not in body:
        raise ValueError('Candidate has no user-facing changelog; update its release notes before stable promotion')
    notes = body.split(START, 1)[1].split(END, 1)[0].strip()
    if not notes:
        raise ValueError('Candidate user-facing changelog is empty')
    return notes


def replace_changelog(body, changes):
    """Backfill descriptions without changing download links or hidden provenance."""
    published_changelog(body)
    prefix, rest = body.split(START, 1)
    _, suffix = rest.split(END, 1)
    return prefix + START + '\n' + render_fragments([changes]) + '\n' + END + suffix


def release_body(repo, tag, sha, code, changes, candidate_tag=None, changelog_baseline=None, windows_source=None):
    """Link this release’s installers and sources and preserve rerun/promotion identity."""
    changes = render_fragments([changes])
    for line in changes.split('\n\n' + KNOWN + '\n\n', 1)[1].splitlines():
        if line != '- ' + EMPTY['Known Issues'] and not re.fullmatch(
                r'- \[.+\]\(https://github\.com/[^/]+/[^/]+/issues/\d+\)(?:: .+)?', line):
            raise ValueError('Known Issues entries must link a GitHub issue using its title')
    # Legacy readers rely on these labels. Keep them invisible without moving or
    # replacing signed assets, and continue to verify asset provenance separately.
    metadata = f'Source commit: `{sha}`\nAndroid versionCode: `{code}`'
    if changelog_baseline:
        metadata += f'\nChangelog baseline: `{changelog_baseline}`'
    if candidate_tag:
        metadata += f'\nPromoted from: `{candidate_tag}`'
    url = f'https://github.com/{repo}/releases/download/{tag}'
    source_link = ""
    if windows_source is not None:
        if not re.fullmatch(r"ffmpeg-[A-Za-z0-9.-]+-source\.tar\.xz", windows_source):
            raise ValueError("Invalid Windows corresponding-source filename")
        source_link = ('The Windows installer includes FFmpeg and FFprobe. '
                       f'[Windows FFmpeg sources and build recipe]({url}/{windows_source}) '
                       'are available as an optional download.\n\n')
    downloads = ('# Download Now\n\n'
                 f'- [Windows Installer]({url}/AlreadyOn-{tag}-windows-x64.exe) (unsigned; Windows may warn about an unknown publisher)\n'
                 f'- [Linux .deb Installer]({url}/alreadyon_{tag}_amd64.deb)\n'
                 f'- [Linux .rpm Installer]({url}/alreadyon-{tag}.x86_64.rpm)\n'
                 f'- [Android Phone APK]({url}/alreadyon-android.apk)\n'
                 f'- [Android TV APK]({url}/alreadyon-tv.apk)\n\n'
                 f'{source_link}')
    # Keep downloads outside changelog markers so promotions generate links to
    # their own tag rather than inheriting a candidate’s asset URLs.
    return downloads + START + '\n' + changes + '\n' + END + '\n\n<!--\n' + metadata + '\n-->\n'



if __name__ == '__main__':
    import sys

    try:
        pr_notes(sys.stdin.read(), int(sys.argv[1]))
    except ValueError as error:
        sys.exit(str(error))
