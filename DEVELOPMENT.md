# Development

The native app lives in `MarkdownViewer/Sources`. Its WebKit renderer is in `renderer/src`, with generated output committed under `MarkdownViewer/Resources/Renderer`.

`project.yml` defines the Xcode project. Run `xcodegen generate` after adding Swift files or editing the specification, and include the regenerated project in the same change.

## Local checks

```sh
cd renderer
npm ci
npm test
npm run build
cd ..
python3 -m unittest discover -s tests -p 'test_*.py'
scripts/test-swift.sh
scripts/bootstrap-sparkle.sh
xcodebuild -project MarkdownViewer.xcodeproj -scheme MarkdownViewer \
  -configuration Debug -derivedDataPath build/DerivedData build
```

`npm run build` also writes `THIRD-PARTY-NOTICES.txt`. Commit it with dependency changes.

Node.js 26 or later is required for renderer development. The app requires macOS 26 or later.

## Branches

Work is integrated into `dev`. Promotion to `main` is a separate, explicit release decision.

- Updates to `dev` produce **Development** prereleases.
- Updates to `main` produce **Stable** releases.
- Pull requests run validation without publishing a release.

Release and update configuration is described in [RELEASING.md](RELEASING.md).

## Update components

- `UpdateRelease.swift` selects compatible GitHub releases and validates asset locations.
- `UpdateController.swift` checks releases and drives Sparkle through a custom user interface.
- `UpdateViews.swift` provides the toolbar progress indicator, popover, and Settings.
- `SessionRecovery.swift` snapshots windows and unsaved buffers before installation and restores them on relaunch. It never replaces a file that changed in the meantime.

Run `scripts/test-swift.sh` and the Python tests in `tests` for release and recovery-model validation. Sparkle handles archive authentication, extraction, installation and relaunch.
