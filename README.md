<div align="center">

# Markdown Viewer

**Open, read and edit Markdown files on your Mac.**

Markdown (`.md`) is plain text with simple symbols, such as `#` for a heading.<br>
Type on the left, see the finished page on the right, as GitHub would show it.

**[Download for Mac](https://github.com/sw-aka/markdown-viewer/releases/latest)** · free and open source · needs macOS 26 or later · [how to install](#download)

</div>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/dark-writing.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/light-overview.png">
  <img alt="The Markdown Viewer window, with Markdown source on the left and a live preview on the right." src="docs/screenshots/light-overview.png">
</picture>

## Download

**[Download the latest release](https://github.com/sw-aka/markdown-viewer/releases/latest)** and choose the file ending in `-stable.zip`. It runs on Apple silicon and Intel Macs with **macOS 26 or later**.

1. Open the ZIP to unpack it. Safari does this for you, so you may find **Markdown Viewer** in Downloads already.
2. Drag **Markdown Viewer** into your **Applications** folder.
3. Open it. macOS says **“Markdown Viewer” Not Opened** and that Apple could not verify it is free of malware. It says this about every app that was not sent to Apple for a check (notarized), and this one was not. Click **Done**, not Move to Trash.
4. Open **System Settings → Privacy & Security**, scroll down to **Security** and click **Open Anyway** next to Markdown Viewer. Click **Open Anyway** again and enter an administrator password. The button is there for about an hour after step 3. If it is gone, open the app once more.

You do this once. The app opens with its Scratch Pad, ready to type, and [tells you about updates](#updates).

**To open `.md` files with a double-click:** select one in Finder, press **⌘I**, choose Markdown Viewer under **Open with** and click **Change All…**.

<details>
<summary><strong>Verify your download</strong></summary>

Releases after 0.1.6 come with a `.sha256` file. Download it next to the ZIP and run this in that folder:

```sh
shasum -a 256 -c MarkdownViewer-*.zip.sha256
```

Safari removes the ZIP after unpacking it. To keep it, use another browser or turn off **Safari → Settings → General → Open “safe” files after downloading**. GitHub also shows the SHA-256 of every file on the release page.

Releases are built from this repository by [GitHub Actions](.github/workflows/build.yml). Updates are signed, and the app installs only those that match the key built into it.

</details>

## Write, preview, keep going

For reading a file you were sent, or for writing READMEs and notes.

Start in the **Scratch Pad** and write immediately. It saves itself, including when you quit. Open a file when you need one, or use **Save as File…** to turn your scratch text into a Markdown document.

Switch between **Side by Side**, **Source**, and **Preview**. Your editor, undo history, and preview stay alive as you switch, and the split view keeps scrolling in sync.

- **Familiar rendering.** GitHub-style typography, syntax highlighting, tables, task lists, alerts, footnotes, and emoji.
- **More than text.** Mermaid diagrams, mathematical notation, GeoJSON and TopoJSON maps, and ASCII STL models.
- **Made for macOS.** Light and dark appearance, native file windows, and a Liquid Glass view selector.
- **Comfortable with local files.** Images and links resolve relative to the Markdown document. (The Scratch Pad has no folder: save it as a file to see pictures next to it.)
- **Ready to hand on.** Print a document or choose **File → Export as PDF…**. Paper size and orientation are in **File → Page Setup…**.
- **Easy to read and search.** Make the text larger or smaller, and find words in the editor or the preview.

<img alt="Typing a short travel plan in Markdown while the preview follows, then zooming into its Mermaid flowchart and expanding it." src="docs/screenshots/live-preview.webp">

Opening a file replaces an empty Scratch Pad window. A scratch pad containing text stays open.

## Give your ideas a shape

Mermaid diagrams render directly in the preview. Hover to reveal the controls, pan or zoom to explore, and use the **↔** button to expand a diagram. Close the expanded view with **×** or **Escape**.

![A Mermaid workflow rendered inside a Markdown document, with hover controls for expanding, panning, zooming, and resetting the diagram.](docs/screenshots/mermaid-preview.png)

<details>
<summary><strong>See the expanded diagram</strong></summary>

![The same Mermaid workflow expanded to fill the preview, with pan and zoom controls and a close button.](docs/screenshots/mermaid-expanded.png)

</details>

## A few useful shortcuts

| Action | Shortcut |
| :--- | :--- |
| Scratch Pad | ⌘0 |
| Side by Side | ⌘1 |
| Source | ⌘2 |
| Preview | ⌘3 |
| Larger or smaller text | ⌘+ or ⌘- |
| Actual text size | ⌃⌘0 |
| New document | ⌘N |
| Open a file | ⌘O |
| Save, or save the Scratch Pad as a file | ⌘S |
| Print | ⌘P |
| Page Setup | ⇧⌘P |
| Find, find next, find previous (editor or preview) | ⌘F, ⌘G, ⇧⌘G |
| Close an expanded diagram | Escape |

Drag the divider to resize the panes. Double-click it to return to an even split.

For a tour of the supported Markdown features, choose **Help → Markdown Feature Tour**.

Something wrong or missing? [Open an issue](https://github.com/sw-aka/markdown-viewer/issues), or choose **Help → Report a Problem…**.

## Updates

Choose **Stable** or **Development** in **Settings → Updates**. The app checks on launch by default; you can turn that off and choose **Markdown Viewer → Check for Updates…** in the menu bar to check manually. The toolbar update control stays hidden when no update is available.

When an update is available, choose **Download Update**. Download progress appears in the popover and around the toolbar icon while you keep writing. After verification, **Ready to install** appears. Keep working until you choose **Install and Restart**. The app then saves your current session, installs the update, and restores your windows and unsaved text. If you quit first, the update is installed as the app closes.

See [Releasing](RELEASING.md) for the branch flow, signing setup, and distribution details.

## Privacy

There is no account, no analytics and no tracking. Your documents stay on your Mac. The app connects to the internet only for:

- **Updates.** It asks GitHub for new releases, on launch unless you turn that off, and downloads one when you ask.
- **Maps.** A document with a GeoJSON or TopoJSON map loads map tiles from Esri.
- **Remote images and media.** Those a document refers to load from their own server, which can then see that the document was opened. A link to a video on GitHub loads it only after a click on **Load video**.
- **GitHub's own emoji.** The few that are pictures, such as `:octocat:`, load from github.githubassets.com.

## Uninstall

Quit the app and move **Markdown Viewer** from Applications to the Trash. Your documents stay where you saved them. To remove the Scratch Pad as well, save anything you want to keep, choose **Go → Go to Folder…** in Finder, enter `~/Library/Application Support` and move the **Markdown Viewer** folder to the Trash.

Or remove the Scratch Pad, the settings and the caches in Terminal:

```sh
rm -r "$HOME/Library/Application Support/Markdown Viewer"
defaults delete com.alldeploy.MarkdownViewer
rm -rf "$HOME/Library/Caches/com.alldeploy.MarkdownViewer" \
  "$HOME/Library/WebKit/com.alldeploy.MarkdownViewer" \
  "$HOME/Library/HTTPStorages/com.alldeploy.MarkdownViewer"
```

## Build and run

Requires **macOS 26 or later** and **Xcode with the macOS 26 SDK or later**. The generated Xcode project and bundled renderer are included, so building the app does not require Node.js. Fetch the pinned Sparkle framework once before building:

From the repository root:

```sh
scripts/bootstrap-sparkle.sh

xcodebuild \
  -project MarkdownViewer.xcodeproj \
  -scheme MarkdownViewer \
  -configuration Debug \
  -derivedDataPath build/DerivedData \
  build

open "build/DerivedData/Build/Products/Debug/Markdown Viewer.app"
```

To copy the built app into your Applications folder:

```sh
mkdir -p "$HOME/Applications"
ditto "build/DerivedData/Build/Products/Debug/Markdown Viewer.app" \
  "$HOME/Applications/Markdown Viewer.app"
open "$HOME/Applications/Markdown Viewer.app"
```

<details>
<summary><strong>Working on the renderer or Xcode project</strong></summary>

The app uses SwiftUI and a bundled WebKit preview. The renderer lives in [`renderer/`](renderer/) and uses markdown-it, DOMPurify, and GitHub's Markdown styles, with Mermaid and MathJax loaded when needed.

For renderer development, use **Node.js 26 or later** and npm:

```sh
cd renderer
npm ci
npm run build
```

The renderer build writes to `MarkdownViewer/Resources/Renderer`. Include those generated files with renderer source changes; Xcode does not run the JavaScript build.

[`project.yml`](project.yml) is the source of truth for the Xcode project. After changing the project specification or adding or removing Swift files, regenerate it with [XcodeGen](https://github.com/yonaskolb/XcodeGen):

```sh
xcodegen generate
```

See [`DEVELOPMENT.md`](DEVELOPMENT.md) for the project layout and development notes.

</details>

## License

Copyright (c) 2026 sw-aka.

Markdown Viewer is free software licensed under the **GNU Affero General Public License, version 3 only** (`AGPL-3.0-only`). You may redistribute and modify it under those terms. It is distributed without any warranty, including the implied warranties of merchantability or fitness for a particular purpose. See [LICENSE](LICENSE) for the complete terms. An additional permission allows combining the app with elkjs, see [LICENSE-EXCEPTION.md](LICENSE-EXCEPTION.md).

Third-party components keep their own licenses, listed in [THIRD-PARTY-NOTICES.txt](THIRD-PARTY-NOTICES.txt) and included in the app.
