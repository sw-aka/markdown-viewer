# Development and Stable releases

The public distribution repository is [`sw-aka/markdown-viewer`](https://github.com/sw-aka/markdown-viewer).

## Branch flow

- Integrate development work into `dev`.
- Every push to `dev`, including a merged pull request, validates the app and publishes a **Development** prerelease.
- Promote `dev` to `main` only when a Stable release is intended.
- Every push to `main` validates and publishes a **Stable** release, marked latest on GitHub.
- Pull requests validate changes without publishing or receiving the signing secret.
- The workflow never merges branches. Require pull requests and restrict direct pushes to `main` in repository rules if you want GitHub to enforce promotion reviews.

The initial public checkout contains only `dev`. Create and promote to `main` when you are ready for the first Stable release, then make `main` the default branch on GitHub. There is no automatic promotion.

## Versions

`RELEASE_SERIES` holds the numeric `major.minor` series. The workflow appends its monotonically increasing run number. For example, run 42 in series `0.1` produces:

| Branch | Display version | Tag | GitHub status |
| :--- | :--- | :--- | :--- |
| `dev` | `0.1.42` | `dev-0.1.42` | Development prerelease |
| `main` | `0.1.42` | `v0.1.42` | Stable release |

The build channel is also embedded in the app and shown in Settings. Both the bundle version and Sparkle feed use the same numeric version. Development users receive newer Development or Stable releases; Stable users receive only newer Stable releases. Switching channels never downgrades the app.

Each release contains a universal `arm64` + `x86_64` application ZIP, its SHA-256 file and its `appcast.xml`. Failed validation or signature verification prevents publication. Existing releases and their assets are never overwritten. If a publication failed after the release was created, inspect the existing release before deciding how to recover it; do not replay it blindly.

## Release jobs

1. **validate** runs the tests and a Debug build.
2. **build** compiles the universal application with `scripts/build-release.sh`. It has no access to secrets.
3. **release** waits for the `release` environment, then runs `scripts/sign-release.sh` on the archive from the build job. It checks the archive's contents, version, channel, architectures and update key, signs the update, verifies the signature, and writes the checksum, feed and notes. Only then does `scripts/publish-release.py` create the GitHub release.

The build archive is kept for 30 days, which is also how long a release can wait for approval. Waiting releases do not hold up later ones: approve the newest and reject the others. A release that is not newer than the last one published on its channel is refused. GitHub can also refuse one whose commit changes a workflow and is no longer the head of its branch; approve the release of the newest commit instead.

## Release notes

`scripts/release-notes.py` lists the `feat`, `fix` and `perf` commits since the previous release: Stable releases since the last Stable one, Development releases since the last release of either kind. Commit subjects therefore appear in the notes and in the app's update window, so write them for the people who use the app. Commits with the scopes `build`, `ci`, `deps`, `release` and `test` are left out.

## One-time GitHub setup

The committed `Config/UpdateSigning.xcconfig` contains the public Ed25519 verification key. **Do not replace it when creating builds.** Existing installations trust that key.

Configure the public repository's **`release` environment** before publishing:

1. Open Settings > Environments > New environment, name it `release`, and configure it.
2. Under Deployment branches and tags, choose Selected branches and tags. Add two Branch rules, exactly `dev` and `main`.
3. To approve each release yourself, enable Required reviewers, select your account and save. Leave Prevent self-review unchecked if you will approve runs you trigger. With this option enabled, Development and Stable releases both wait for approval after validation; ordinary build checks remain automatic.
4. Under Environment secrets, add **`SPARKLE_PRIVATE_KEY`** with the matching base64-encoded private signing seed. Keep a separate secure backup. The private key is not part of the repository.
5. If you previously stored the same key as a repository secret, remove that repository-level copy once the environment copy is in place, so other jobs cannot obtain it through repository scope.

The release job targets this environment and waits for any configured protection rules before accessing its secrets. Configure the environment explicitly; the workflow declaration alone does not create protection rules. Missing signing credentials stop publication.

No Apple Developer ID certificate is configured. Builds are ad-hoc signed and are not notarized. The first launch of a downloaded copy needs approval through macOS Privacy & Security, as described in the [README](README.md#download). Automatic updates are separately authenticated by Sparkle's Ed25519 archive signatures; they do not require the user to disable signature verification.

For a separate distribution with its own trust key, `swift scripts/create-update-key.swift` creates a private seed in the ignored `.private` directory and the matching public configuration. It refuses to overwrite existing keys. Do not use it to rotate an existing distribution's key casually.

### Optional: a stable signing certificate

An ad-hoc signature identifies only one exact build, so macOS can ask again for access to folders such as Documents after every update. Signing each release with the same self-signed certificate avoids that. It does not remove the first-launch approval; only notarization does.

1. In Keychain Access choose **Certificate Assistant > Create a Certificate…**, with identity type **Self-Signed Root** and certificate type **Code Signing**. Choose to override the defaults and set a long validity, for example 3650 days.
2. Export the certificate with its private key as a `.p12` file with a password, and keep a secure backup.
3. Add two secrets to the `release` environment: `MARKDOWN_VIEWER_SIGNING_P12_BASE64` (the output of `base64 -i certificate.p12`) and `MARKDOWN_VIEWER_SIGNING_P12_PASSWORD`.
4. Commit the certificate's SHA-1 fingerprint, 40 uppercase hexadecimal digits without colons, as `Config/signing-certificate.sha1`.

From that commit on, the release job signs with this certificate and fails if the secrets are missing or hold a different one. Installed ad-hoc signed copies accept the change because updates are authenticated by the unchanged Ed25519 key.

For Developer ID and notarization, use the same secrets with the Developer ID certificate, adjust `scripts/sign-app.sh` as its header describes, and submit the signed archive with `notarytool` before `sign_update` runs.

The Sparkle dependency is pinned to version 2.10.0. `scripts/bootstrap-sparkle.sh` verifies the official archive's SHA-256 before extracting the framework and signing tools. The downloaded dependency stays out of Git.

## Local release build

```sh
scripts/build-release.sh development 42
```

This produces a local, ad-hoc signed ZIP in `build/release`, not a publishable update. The publication script runs only inside GitHub Actions.

## In-app updates

The update control appears in the toolbar only when an update is available or a download is in progress or ready to install. It opens a popover with the current update state. **Markdown Viewer → Check for Updates…**, and the equivalent Settings button, open a Software Update window with checking progress and results, even when no document is open. Known updates and pending downloads are shown without repeating the check. Settings controls the release channel and automatic checks on launch.

After **Download Update**, the toolbar and popover show download progress. Writing remains available during download and verification. After verification the update waits at **Ready to install**, with editing still available. Quitting the app at this point installs the update without reopening it, unless an earlier **Install and Restart** could not quit the app; then it reopens. **Install and Restart** begins the restart: editing pauses briefly while a durable recovery snapshot captures the latest buffers. If saving fails, installation stops. If macOS refuses to quit the app, for example because a dialog is open, editing resumes after ten seconds and the update stays ready for another attempt.

The snapshot stores each open document's current text, original file URL, window frame, view mode, split, editor selection and scroll positions. Untitled documents and Scratch Pad text are included. The app does not save unsaved text over the original files to perform an update. On relaunch, it restores the windows and buffers; if an original file is gone, or changed after the snapshot, unsaved text is restored as an untitled document and never replaces the newer file. Editor undo history is not serialized across the restart.

Recovery data is stored locally in Application Support with owner-only permissions. It is removed after successful restoration; a copy, `Last Update Session.json`, stays until the app next quits normally. If the app crashes first, the next launch keeps that copy under another name and says where. A failed installation restores document edited flags and removes the pending update snapshot. A snapshot that version 0.1.6 left behind does not replace a scratch pad or file that is newer. If a document cannot be reopened, only that document stays in the recovery file, for another attempt at the next launch. An unreadable recovery file is renamed and kept, and the app says where.

## Validation

```sh
python3 -m unittest discover -s tests -p 'test_*.py'
scripts/test-swift.sh
```

`tests/update_server.py` is a local signed-update fixture for Debug builds, including unavailable, error, cancelled-download and invalid-signature scenarios. Release builds ignore the test-server command-line option.
