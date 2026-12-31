# Apple Build and Publish

[Apple Build and Publish](../.github/workflows/apple_publish.yml) is a separate workflow for iPhone and Apple TV. Its only destination is internal TestFlight. It never creates a GitHub release, changes a tag, triggers an Android build or submits an app for public review.

## Before enrollment

Leave the repository variable `APPLE_DISTRIBUTION_ENABLED` unset. Once the workflow exists on the default branch, authorized manual runs generate the project and validate both simulators without signing or uploading. Stable skips Apple dispatch. Complete [account setup](APPLE_TESTFLIGHT.md) and verify both validation jobs before activation.

## Enabled triggers

| Event | Apple source and behavior |
| --- | --- |
| Manual Apple dispatch on dev | Exact dev event SHA, labeled dev |
| Manual Apple dispatch on main | Exact main event SHA, labeled main |
| Successful manual Stable on main | Exact validated Nightly SHA promoted by Stable, labeled stable |
| Failed Stable, push, PR, Nightly, schedule | No Apple dispatch |
| Manual tag or other branch | Reject before macOS jobs |

For manual delivery, select **Actions → Apple Build and Publish → Run workflow** and choose dev or main. Leave the three automation inputs blank. Both choices deliver to the same group. A dev build can replace the Stable build on a tester's device.

For automatic delivery, [Build and Publish](../.github/workflows/build_publish.yml) waits for successful Stable image promotion, including all existing upstream gates. Its final nonblocking job records the selected source, release date, parent run ID and attempt in a short-lived artifact. It dispatches the independent workflow against main and finishes without waiting for Apple. Source selection checks the parent repository, workflow, branch, successful promotion, artifact and commit ancestry. Never substitute the latest main tip for the promoted revision.

## Validation and distribution

1. Serialize Apple runs independently of existing publication. Resolve the immutable source and New York release date. Use the standard GitHub-hosted [`xcode-27` runner](https://github.com/actions/runner-images/blob/main/images/macos/xcode-27-arm64-Readme.md#xcode), pinned to Xcode 27.3 with the iOS and tvOS 27.3 SDKs, and a checksum-verified XcodeGen archive. The simulator jobs select the newest available runtime on the runner. Both apps retain their 17.0 deployment targets.
2. Generate and check the project without the simulator movie. Simulator runners generate the movie and regenerate the project with it. Each job boots its simulator, builds Release test products once and runs unit tests followed by UI journeys on that simulator. The test driver comes from the workflow revision, including when Stable selects an older Nightly. Each phase has a timeout within the job’s 40-minute ceiling. UI journeys require a passing unit result. Each suite needs a result bundle with passing tests and zero failures. Validation jobs run without distribution credentials.
3. Require both jobs to pass. The protected distribution job regenerates the project without fixture media. Check the app, internal group, distribution identity and both provisioning profiles. Use one numeric marketing version and one increasing build number across iOS and tvOS. Build numbers incorporate time and App Store Connect history independently of Android version codes.
4. Archive both targets and verify identity, signature, source, SDK, version and embedded profile before uploading either. Check the signed metadata for an iOS or tvOS SDK of at least 27 as appropriate. Keep both archives in the same temporary runner workspace. Upload with internal-only export settings and check Apple's processing results.
5. Require both builds to be valid for internal testing before assigning the pair to **AlreadyOn Internal Testers**. Label What to Test with source, revision and original release date. Confirm the group contains both IDs. No public link, invitations or App Store submission are created.

## Recovery

Review the Apple run summary, failed phase and App Store Connect processing status. Simulator queue and execution durations are reported separately. If runner assignment or a simulator job fails, rerun failed jobs to retain the passing platform and original source. Never recover an Apple failure by rolling back a completed Stable release. Check for an existing child run before retrying dispatch. A new manual run uses the current selected branch SHA and may differ from Stable.

A network failure after upload can leave one accepted build. Inspect both platform records before retrying. Do not delete or replace accepted binaries. Stable retries can reuse a processed pair with matching source and release date in its notes. A partial or unlabeled upload can require a fresh pair with a higher build number. Resolve missing compliance information, expired profiles or processing errors before trying again. Do not enable automatic group distribution to bypass a failed pair check.

Disable future delivery by clearing the activation variable and check outstanding jobs separately. Keep environment credentials protected and rotate compromised or expired material through the maintainer.
