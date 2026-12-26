# Internal TestFlight onboarding

Wait for [simulator acceptance](APPLE_TESTING.md). Enrollment, account agreements, export compliance determinations, tester access and release activation belong to the maintainer.

## App Store Connect

1. Create the Apple Account, enroll in the Apple Developer Program and complete the required agreements.
2. Register one explicit application identifier. Create the iOS app record and [add tvOS](https://developer.apple.com/help/app-store-connect/create-an-app-record/add-platforms/) under the same bundle identifier. Verify availability of the proposed identifier before signing.
3. Prepare one Apple Distribution identity and a separate App Store provisioning profile for each platform. Both must use the same team, bundle and certificate. Create a team App Store Connect API key authorized to upload and manage internal tests. Record the key ID and issuer ID privately.
4. Create **AlreadyOn Internal Testers** as an internal group. Leave automatic distribution off. The workflow assigns both processed builds together. Do not leave testers in other groups with automatic access to every build.
5. Invite eligible household members as App Store Connect users with the minimum necessary role and app access. Then add them to the internal group. Membership provides team access beyond installing a beta. Review [Apple's internal tester requirements](https://developer.apple.com/help/app-store-connect/test-a-beta-version/add-internal-testers) before inviting anyone. People who should have no team access must wait for the external beta.

## GitHub configuration

Create the protected environment `apple-testflight`. Limit deployment branches to dev and main, restrict who can modify those branches and workflows, and review revisions before allowing signing access. A build of dev runs code from dev. Configure any required environment reviewers accordingly.

| Environment variables | Value |
| --- | --- |
| `APPLE_TEAM_ID` | Developer team identifier |
| `APPLE_BUNDLE_ID` | Registered identifier, default `io.github.alreadyonapp.alreadyon` |

| Environment secrets | Value |
| --- | --- |
| `APPLE_DISTRIBUTION_CERTIFICATE_BASE64` | Base64 PKCS#12 with certificate and private key |
| `APPLE_DISTRIBUTION_CERTIFICATE_PASSWORD` | PKCS#12 password |
| `APPLE_IOS_PROVISIONING_PROFILE_BASE64` | Base64 iOS profile |
| `APPLE_TVOS_PROVISIONING_PROFILE_BASE64` | Base64 tvOS profile |
| `APPLE_ASC_KEY_ID` | App Store Connect key identifier |
| `APPLE_ASC_ISSUER_ID` | API issuer UUID |
| `APPLE_ASC_PRIVATE_KEY` | Original multiline API private key text |

Both apps declare `ITSAppUsesNonExemptEncryption` as `false` with maintainer approval for their use of Apple's system encryption. Review the declaration with the maintainer if the apps or their dependencies change how they use encryption. Resolve any compliance request in App Store Connect before distribution. [Apple's export compliance guidance](https://developer.apple.com/documentation/security/complying-with-encryption-export-regulations).

Never put credentials in the repository, workflow inputs or issue tracker. After owner review, set the **repository variable** `APPLE_DISTRIBUTION_ENABLED` to `true`. This enables both automatic and manual publication. Validate [both paths](APPLE_RELEASES.md) before expanding household use.

## Household installation

Install TestFlight on each supported device with the invited Apple Account. Accept the internal invitation and select AlreadyOn. Check the build source, connect to the home server and use your own AlreadyOn account and PIN. No separate server is required. Provide platform, build number, channel and reproduction steps with feedback. Leave PINs, addresses, tokens and personal media out of reports.
