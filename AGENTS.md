# Instructions for coding assistants

Read [the project brief](docs/PROJECT_BRIEF.md), [contributing](CONTRIBUTING.md) and [delivery](docs/CI_CD.md) before changing product or release behavior.

## Work safely

- Use the primary checkout; do not create or maintain parallel worktrees. Develop directly on `dev`; the only long-lived branches are `dev` and `main`.
- Follow the maintainer's current checkout and branch instructions. Preserve unrelated changes; coordinate Git operations.
- Commit completed work with clear messages and push to `dev` when authorized. Release PRs target `main`.
- Update the development preview when requested. Run relevant checks; full release suites require the maintainer's release approval.
- Never merge, deploy, publish an image, promote a branch or change repository visibility without authorization. Follow each approved gate in order.
- Keep issues current in the maintainer-designated development tracker (see local notes). This repository’s issues are reserved for tester/user feedback. A planning-only request authorizes a ticket, not implementation.

## Preserve boundaries

Keep live databases, credentials, media and configuration intact. Tests use temporary storage and synthetic fixtures. Never reset a live account or database to make a test pass. Owner-provided API access does not authorize destructive actions or deployments.

Document public contracts and explain non-obvious logic with useful comments. Do not add environment variables without maintainer review. Never commit secrets, workstation details, build transcripts or review snapshots. Report actual checks and their results, including limitations.

## Local maintainer notes

If present, read ignored `.private/AGENTS.md` for checkout ownership, local credentials and approved release procedures. Local notes supplement public instructions; direct maintainer instructions take precedence. `.private/` is excluded from Git and container build contexts.

## Review and delivery

Before the first commit for a PR, fetch its target branch, stage intended new files and run `CI_BASE=origin/main make quality` for dev-to-main work (use `origin/dev` for PRs to dev). The Quality job runs this same command with the actual PR base SHA. Fix every failure, rerun after changes to the candidate or target base, and push only after the complete check passes. A targeted test, WebUI lint or source-comment check alone does not cover Quality. Use the toolchain in [delivery](docs/CI_CD.md#local-quality-checks); keep each public guide within 1,000 words and include meaningful documentation and source comments.

Use the repository PR template and assign every PR to @mlynch1985 by default. PRs to `dev` and `main` require CodeQL, Dependabot dependency review, Android checks and full e2e/runtime validation; successful PRs auto-merge. Merging a same-repository `dev` PR into `main` automatically dispatches Nightly publication with all release gates. Manual Nightly publication may target `dev` or `main`; Stable remains manual and selects a validated Nightly reachable from `main`. Keep releases traceable to source, digest and signed artifacts. Validated release workflows may replace current-date Nightly/Stable assets with higher APK version codes. Never rewrite refs or assets manually. Keep only `dev` and `main` after delivery.

## Release descriptions

Follow [release naming](docs/RELEASE_NAMING.md) and [release notes](docs/RELEASE_NOTES.md). Titles are `YY.MM.DD-nightly` or `YY.MM.DD-stable`. Preserve downloads, known issues and signed provenance. Author each release change in its PR's `## Release Notes` section. The workflow publishes these bullets under one `## Changes` heading. Never write repository fragments.

## Apple Phase 1 — household TestFlight

Android remains the primary iteration platform. Read the [work packages](docs/APPLE_ROADMAP.md), [client contracts](docs/APPLE_CLIENTS.md) and [Apple release procedure](docs/APPLE_RELEASES.md) before Apple work. Default to GPT-6.2 SOL at medium reasoning for the coordinator and two or three sub-agents. Give agents independent implementation, synthetic test and review assignments with exclusive file ownership. The coordinator controls shared interfaces, integration, Git operations and the final evidence review. Use one checkout on dev.

Start with one bounded package. Aim below one five-hour credit allowance, reserve the last quarter for review and handoff, and split large tasks before exhausting the budget. Record the package, changes, checks actually run, limitations, dependencies and next action in the private development tracker. Never claim a simulator or device result based on source inspection.

1. A01–A04 maintain governance, compatibility and dispatch rules.
2. B01–B04 cover [owner-controlled pairing networks](docs/TV_PAIRING_NETWORKS.md). Preserve default access on upgrade. Restrict both discovery and new PIN login when the owner selects private CIDRs. Preserve direct HTTPS and separate profile restrictions.
3. C01–C07 establish the project, fixtures, trust, account and profile handling. D01–D08 cover scheduling, scoped playback and recovery.
4. E01–E06 and F01–F06 deliver iPhone and Apple TV interfaces and journeys. Share the Swift package. Respect touch and remote focus differences.
5. G01–G09 cover [account onboarding](docs/APPLE_TESTFLIGHT.md), signing, delivery and [acceptance](docs/APPLE_TESTING.md). H01–H05 cover household feedback and feature parity.

Build, sign, test and upload Apple apps only in GitHub Actions. No Apple compiler, simulator or publishing jobs on pushes, PRs, Nightlies or schedules. CI policy checks may inspect workflow text. Before enrollment, authorized manual runs validate without distribution. Once activated, a successful main Stable automatically dispatches an independent Apple run for its selected Nightly SHA. Manual Apple runs use the exact dev or main dispatch commit. Never start other releases from Apple or gate existing releases on it.

Both platforms must validate before signing. Deliver only internal-only builds to AlreadyOn Internal Testers, clearly labeled dev, main or stable. Never commit credentials, invite testers automatically or enable release settings without approval. The demo server, external TestFlight and App Store publication require separate future authorization.
