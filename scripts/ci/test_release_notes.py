"""Changelog tests isolate Git history and never publish a release."""
import unittest
from unittest.mock import patch
import subprocess

from release_notes import candidate_changes, generated_changes, source_commits, published_changelog, release_body, render_fragments, promotion_changes, replace_changelog, pr_notes


class ReleaseNotesTests(unittest.TestCase):
    def test_windows_sources_are_linked_from_the_actual_artifact_name(self):
        body = release_body('owner/repo', '26.12.04-nightly', 'a' * 40, 123, '',
                            windows_source='ffmpeg-9.1-recipe-source.tar.xz')
        downloads, source_note = body.split('\n\n', 2)[1:]
        url = 'https://github.com/owner/repo/releases/download/26.12.04-nightly'
        self.assertEqual(downloads.splitlines(), [
            f'- [Windows Installer]({url}/AlreadyOn-26.12.04-nightly-windows-x64.exe) '
            '(unsigned; Windows may warn about an unknown publisher)',
            f'- [Linux .deb Installer]({url}/alreadyon_26.12.04-nightly_amd64.deb)',
            f'- [Linux .rpm Installer]({url}/alreadyon-26.12.04-nightly.x86_64.rpm)',
            f'- [Android Phone APK]({url}/alreadyon-android.apk)',
            f'- [Android TV APK]({url}/alreadyon-tv.apk)',
        ])
        self.assertTrue(source_note.startswith('The Windows installer includes FFmpeg and FFprobe.'))
        self.assertIn(f'/26.12.04-nightly/ffmpeg-9.1-recipe-source.tar.xz) are available as an optional download.', source_note)
        with self.assertRaisesRegex(ValueError, "corresponding-source"):
            release_body('owner/repo', '26.12.04-nightly', 'a' * 40, 123, '',
                         windows_source='../unverified.tar.xz')

    def test_legacy_conversion_preserves_wording_and_explicit_categories(self):
        result = render_fragments(['## Features\n\n- Discover servers.\n',
                                   '## Bug fixes\n\n- Keep mute settings.\n',
                                   '# Other Changes\n\n- Updated dependencies.'])
        self.assertEqual(result.split('\n\n', 2)[:2],
                         ['## Changes', '- [Feature] Discover servers.\n- [Bugfix] Keep mute settings.\n- Updated dependencies.'])
        self.assertEqual(render_fragments([result]), result)

    def test_pr_notes_rejects_missing_empty_duplicate_and_malformed_sections(self):
        for body in ('', '## Release Notes\n- ', '## Release Notes\n- [Feature]',
                     '## Release Notes\n* No.', '## Release Notes\n- Valid.\n  wrapped',
                     '## Release Notes\n- One.\n## Release Notes\n- Two.',
                     '```md\n## Release Notes\n- Example.\n```'):
            with self.subTest(body=body), self.assertRaisesRegex(ValueError, 'PR #42'):
                pr_notes(body, 42)
        self.assertEqual(pr_notes('## Release Notes\r\n\r\n- [Bugfix] Fix.\r\n'
                                  '- General.\r\n## Validation\r\n- Skipped.', 42),
                         ['- [Bugfix] Fix.', '- General.'])

    def test_stable_preserves_tested_notes(self):
        changes = '## Features\n\n- Watch on TV.'
        candidate = release_body('owner/repo', '26.10.09-rc3', 'a' * 40, 123, changes)
        self.assertEqual(published_changelog(candidate), render_fragments([changes]))
        promoted_rc = release_body('owner/repo', '26.10.10-RC1', 'b' * 40, 123,
                       changes, candidate_tag='26.10.10-alpha1')
        self.assertNotIn('Preview release', promoted_rc)
        stable = release_body('owner/repo', '26.10.09-stable', 'a' * 40, 123,
                              published_changelog(candidate), '26.10.09-rc3')
        self.assertNotIn('Stable release', stable)
        self.assertEqual(published_changelog(stable), render_fragments([changes]))
        self.assertNotIn('Build details and verification', stable)
        self.assertTrue(stable.startswith('# Download Now\n\n'))
        self.assertIn('/26.10.09-stable/alreadyon-android.apk', stable)
        self.assertIn('/26.10.09-stable/alreadyon-tv.apk', stable)
        self.assertIn('(unsigned; Windows may warn about an unknown publisher)', stable)
        self.assertNotIn('/26.10.09-rc3/', stable)
        self.assertNotIn('Download Now', published_changelog(stable))
        self.assertEqual([line for line in stable.splitlines() if line.startswith('# ')],
                         ['# Download Now', '# Known Issues'])
        self.assertIn('<!--\nSource commit:', stable)
        self.assertIn('Source commit: `' + 'a' * 40 + '`', stable)
        with self.assertRaises(ValueError):
            published_changelog('Technical notes only.')

    def test_stable_summarizes_its_range_and_keeps_nightly_known_issues(self):
        nightly = release_body('owner/repo', '26.11.15-nightly', 'a' * 40, 1,
            '# New Features\n\n- Nightly feature.\n\n# Known Issues\n\n'
            '- [Tested issue](https://github.com/owner/repo/issues/2)')
        changes = '# New Features\n\n- Feature since prior Stable.\n\n# Known Issues\n\n' \
                  '- [Newer issue](https://github.com/owner/repo/issues/3)'
        result = promotion_changes(nightly, changes)
        self.assertIn('Feature since prior Stable.', result)
        self.assertIn('Tested issue', result)
        self.assertNotIn('Newer issue', result)

    def test_direct_commits_and_unchanged_sources_do_not_invent_notes(self):
        for commits in ([], ['direct', 'merge']):
            with patch('release_notes.source_commits', return_value=commits), \
                    patch('release_notes.github_pages', return_value=[]):
                result = generated_changes('owner/repo', 'sha', 'baseline')
            self.assertIn('- No changes in this release.', result)

    def test_backfill_preserves_downloads_and_provenance(self):
        body = release_body('owner/repo', '26.11.15-stable', 'a' * 40, 123,
                            render_fragments([]), candidate_tag='26.11.15-nightly')
        updated = replace_changelog(body, '# Other Changes\n\n- A source summary.')
        self.assertEqual(body.split('<!-- end-user-changelog:start -->')[0],
                         updated.split('<!-- end-user-changelog:start -->')[0])
        self.assertEqual(body.split('<!-- end-user-changelog:end -->')[1],
                         updated.split('<!-- end-user-changelog:end -->')[1])
        self.assertIn('- A source summary.', updated)

    def test_candidate_changelog_records_its_explicit_baseline(self):
        body = release_body('owner/repo', '26.10.10-beta', 'a' * 40, 123,
                            '## Features\n\n- Enter a server address immediately.',
                            changelog_baseline='26.10.09-rc3')
        self.assertIn('Changelog baseline: `26.10.09-rc3`', body)

    def test_empty_sections_and_known_issue_links(self):
        result = render_fragments([])
        self.assertEqual([line for line in result.splitlines() if line.startswith('#')],
                         ['## Changes', '# Known Issues'])
        self.assertIn('No changes in this release.', result)
        with self.assertRaisesRegex(ValueError, 'GitHub issue'):
            release_body('owner/repo', '26.10.18-nightly', 'a' * 40, 123,
                         '# Known Issues\n\n- An untracked issue.')

    def test_identical_artifact_promotion_preserves_tested_notes(self):
        body = release_body('owner/repo', '26.10.18-alpha2', 'a' * 40, 123,
                            '# New Features\n\n- Watch TV.\n\n# Known Issues\n\n'
                            '- [Remaining bug](https://github.com/owner/repo/issues/2)')
        result = promotion_changes(body)
        self.assertIn('Watch TV.', result)
        self.assertIn('[Remaining bug]', result)

    def issue(self, number, label='bug', title='Bug title'):
        return {'number': number, 'title': title, 'html_url': f'https://github.com/owner/repo/issues/{number}',
                'labels': [{'name': label}], 'created_at': '2026-10-01T00:00:00Z'}

    def test_generated_notes_preserve_order_scope_and_wording(self):
        bug = self.issue(2, title='[Bug] Fix guide')
        remaining = self.issue(3)
        high = {**self.issue(4), 'labels': [{'name': 'bug'}, {'name': 'priority:high'}]}
        first = {'number': 10, 'merged_at': 'date', 'merge_commit_sha': 'a'}
        second = {'number': 11, 'merged_at': 'date', 'merge_commit_sha': 'b'}
        pages = [[second, first, {**first, 'number': 12, 'merge_commit_sha': 'future'}],
                 [first, second], [bug, remaining, high, self.issue(6, 'enhancement')]]
        details = [{'body': '## Release Notes\n- [Bugfix] Keep guide focus.\n- [Feature] Add captions.',
                    'closingIssuesReferences': [{'url': bug['html_url']}]},
                   {'body': '## Release Notes\n- Updated dependencies.'}]
        with patch('release_notes.source_commits', return_value=['a', 'b']), \
             patch('release_notes.github_pages', side_effect=pages), \
             patch('release_notes.github_json', side_effect=details) as detail:
            notes = generated_changes('owner/repo', 'sha', 'baseline')
        self.assertEqual([call.args[2] for call in detail.call_args_list], ['10', '11'])
        self.assertEqual(notes.split('\n\n')[1],
                         '- [Bugfix] Keep guide focus.\n- [Feature] Add captions.\n- Updated dependencies.')
        self.assertLess(notes.index('/issues/4'), notes.index('/issues/3'))
        self.assertNotIn('/issues/2', notes)
        self.assertNotIn('/issues/6', notes)

    def test_missing_pr_notes_and_api_errors_fail_closed(self):
        pr = {'number': 10, 'merged_at': 'date', 'merge_commit_sha': 'a'}
        with patch('release_notes.source_commits', return_value=['a']), \
             patch('release_notes.github_pages', side_effect=[[pr], []]), \
             patch('release_notes.github_json', return_value={'body': '## Release Notes\n- A change.'}):
            self.assertIn('## Changes\n\n- A change.', generated_changes('owner/repo', 'sha', None))
        with patch('release_notes.source_commits', return_value=['a']), \
             patch('release_notes.github_pages', return_value=[pr]), \
             patch('release_notes.github_json', return_value={'body': 'No notes.'}):
            with self.assertRaisesRegex(ValueError, 'PR #10'):
                generated_changes('owner/repo', 'sha', None)
        with patch('release_notes.source_commits', return_value=['a']), \
             patch('release_notes.github_pages', side_effect=subprocess.CalledProcessError(1, 'gh')):
            with self.assertRaises(subprocess.CalledProcessError):
                generated_changes('owner/repo', 'sha', None)

    def test_git_range_rejects_non_ancestor_before_querying_github(self):
        with patch('release_notes.subprocess.run', side_effect=subprocess.CalledProcessError(1, 'git')), \
             patch('release_notes.github_pages') as api:
            with self.assertRaises(subprocess.CalledProcessError):
                source_commits('sha', 'unrelated')
            api.assert_not_called()

    def test_built_candidate_snapshot_survives_later_issue_changes(self):
        body = release_body('owner/repo', '26.10.18-alpha1', 'a' * 40, 23, render_fragments([]),
                            changelog_baseline='26.10.09-rc3')
        entry = {'tag_name': '26.10.18-alpha1', 'body': body}
        with patch('release_notes.generated_changes') as generate:
            self.assertEqual(candidate_changes('owner/repo', [entry], entry['tag_name'], 'a' * 40,
                                               '26.10.09-rc3'), render_fragments([]))
            generate.assert_not_called()
            with self.assertRaises(ValueError):
                candidate_changes('owner/repo', [entry], entry['tag_name'], 'b' * 40, '26.10.09-rc3')
            with self.assertRaises(ValueError):
                candidate_changes('owner/repo', [entry], entry['tag_name'], 'a' * 40, 'another')

    def test_validated_source_replacement_regenerates_candidate_notes(self):
        entry = {'tag_name': '26.10.18-nightly',
                 'body': release_body('owner/repo', '26.10.18-nightly', 'a' * 40, 23,
                                      render_fragments([]), changelog_baseline='26.10.09-rc3')}
        with patch('release_notes.generated_changes', return_value='replacement notes') as generate:
            self.assertEqual(candidate_changes('owner/repo', [entry], entry['tag_name'], 'b' * 40,
                                               '26.10.09-rc3', allow_source_replacement=True),
                             'replacement notes')
            generate.assert_called_once_with('owner/repo', 'b' * 40, '26.10.09-rc3')

    def test_new_candidate_needs_no_handwritten_draft(self):
        with patch('release_notes.generated_changes', return_value='generated') as generate:
            self.assertEqual(candidate_changes('owner/repo', [], 'tag', 'sha', 'baseline'), 'generated')
            generate.assert_called_once_with('owner/repo', 'sha', 'baseline')
