# Release descriptions

Release descriptions live in GitHub Releases; PRs and issues supply content. Do not write `docs/release-notes/` fragments or a repository known-issue list.

Titles are only `YY.MM.DD-nightly` or `YY.MM.DD-stable`. Preserve installed APK versions, exact signed artifacts and hidden provenance. Historical alpha/RC releases remain unchanged.

Descriptions start with `# Download Now`, listing Windows Installer, Linux .deb Installer, Linux .rpm Installer, Android Phone APK and Android TV APK in that order. The matching Windows FFmpeg source archive and build recipe are available in the release’s Assets. The [Windows release guide](WINDOWS_RELEASES.md) covers installer signing status.

Follow with `## Changes` and `# Known Issues`. Known issues link exact GitHub issue titles. Empty sections say “No changes in this release.” and “No known issues are currently listed for this release.”

## Author a pull request

Add exactly one unfenced `## Release Notes` heading and one or more nonempty, single-line `- ` bullets before the next level-one or level-two heading. Blank lines are allowed. Write each bullet as it should appear in the release. Prefix an explicitly classified change with `[Bugfix]` or `[Feature]` and a space. Leave general changes unprefixed. Include links in the bullet when relevant.

PR validation checks the section. The trusted Dependabot router supplies a maintained dependency-update bullet for bot PRs that lack a section. Other automation must provide its own bullets. The merge job confirms it is merging the validated head and PR body.

## Generate a candidate

The helper selects a published predecessor tag reachable from the exact candidate SHA. Nightly compares with the latest eligible Nightly or Stable from an earlier date. Stable compares with the latest eligible Stable from an earlier date, falling back to a prior dated release. A manual `dev` Nightly whose tag is outside `main` history after a squash merge is skipped when generating notes from `main`.

A PR is included only when its merged commit is in the range. Notes are copied verbatim in ascending PR number and original bullet order. Missing or malformed sections fail generation with the PR number. Titles, labels, diffs and direct commits do not supply release bullets. Describe direct development commits in their promotion PR.

Known Issues lists open bugs except those resolved by included PRs or marked duplicate, invalid, wontfix or release:skip. P0/critical, P1/high and P2/medium sort first, then issue number.

API reads paginate; failures stop generation. Review descriptions during release acceptance. GitHub state is captured when the candidate is built. Exact-source reruns reuse their description after provenance checks; later issue edits do not rewrite it. A validated same-date Nightly replacement with a new source SHA regenerates notes from that source and its baseline.

Same-repository `dev` → `main` merges dispatch Nightly through [delivery gates](CI_CD.md). Stable stays manual.

Stable consolidates its predecessor range and preserves the selected Nightly’s known issues. It rebuilds signed APKs with the Stable version and a higher code while Docker `latest` reuses the Nightly digest. Description-only backfills replace changelog content and preserve downloads, signed assets, tags and hidden provenance.
