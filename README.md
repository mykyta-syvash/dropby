<p align="center">
  <img src=".github/icon.png" width="128" height="128" alt="Dropby icon">
</p>

<h1 align="center">Dropby</h1>

<p align="center">
  Your Slack people in the Mac menu bar.<br>
  Drop a file on a face and it lands in your DM with them. Slack stays closed.
</p>

<p align="center">
  macOS 26 or later · Apple silicon · Swift 6 · MIT
</p>

<p align="center">
  <a href="https://mykytasyvash.art/dropby"><strong>Website and download</strong></a>
</p>

<p align="center">
  <img src=".github/demo.gif" width="800" alt="A screenshot is dragged to the faces in the menu bar, dropped under Kai, and arrives in the Slack DM with him">
</p>

---

Sending a file to a colleague in Slack usually means switching apps, finding the conversation and going through an upload dialog. Dropby turns that into one gesture: drag the file to the menu bar and let go under the right face.

## What it does

- **Faces in the menu bar.** Up to six people you pick, with their real Slack photos, next to your other status items. A dot shows who is active, a ring who is away.
- **A drop area under the faces.** Hover the faces, or just drag a file toward them, and a Liquid Glass panel drops down with one strip per person, in menu bar order. Wherever you let go, that's who gets it. You can also drop straight onto a face in the menu bar.
- **Any file, several at once.** Screenshots, PDFs, archives, videos. Several files dropped together arrive as one message. Files that aren't saved yet work too, like a screenshot dragged straight from the floating thumbnail.
- **Click a face to open the chat.** Clicking a face, in the menu bar or in the panel, opens your DM with that person in Slack.
- **Nothing gets lost.** If a send fails, the face says so and why. A screenshot that was never saved is kept in Downloads instead of vanishing.
- **Light and dark.** The panel follows the system appearance.

Folders aren't sent; zip them first. Each file can be up to 1 GB, Slack's limit, and empty files are refused with a note.

## Privacy

Dropby talks to Slack directly. There is no server in between, no account, no analytics and no crash reporting.

| | |
|---|---|
| **Permissions** | `users:read`, `im:read`, `im:write`, `files:write`. It can list people, find and open your DMs, and upload files. It cannot read messages. |
| **Token** | Stored in the login Keychain (service `dev.dropby.slack`), readable only on this Mac and never synced. Never written to a file. |
| **Network** | Only Slack: the Web API at `https://slack.com/api`, Slack's upload URLs (checked to be HTTPS on `slack.com` before any bytes are sent; redirects are followed only to Slack) and avatar images. Requests use an ephemeral session, so no cookies or responses are kept on disk. |
| **On this Mac** | The six people you picked and their photos, cached so the menu bar fills in at launch. |
| **Sign out** | Deletes the token, your people and the cached photos. |

## Set up

Dropby uses a small Slack app that you create in your own workspace, which gives you a personal token without anyone else's server involved. It takes about a minute:

1. Launch Dropby. Its setup panel drops from the menu bar.
2. Click **Open Slack**. Slack opens its "Create app" page with Dropby's manifest already filled in (the same as [`slack-manifest.json`](slack-manifest.json)); pick your workspace and create it.
3. On the app page, click **Install to Workspace**, then copy the **User OAuth Token** (`xoxp-…`) from **OAuth & Permissions**.
4. Paste the token into Dropby and click **Connect**.
5. Pick up to six people. Done.

Some workspaces require an admin to approve new apps; Slack will offer to send them a request when you install.

Right-click the faces for **Edit People**, **Open Slack**, **Settings**, **Open at Login**, **Sign Out** and **Quit Dropby**. ⌘-drag the faces to move them in the menu bar.

## Build from source

Requires macOS 26 with Swift 6.2 and the macOS 26 SDK (Xcode 26 or its Command Line Tools).

```sh
git clone https://github.com/mykyta-syvash/dropby.git
cd dropby
./scripts/run.sh        # builds build/Dropby.app and launches it
```

| Script | What it does |
|---|---|
| `scripts/build.sh` | Builds `build/Dropby.app` for this Mac. |
| `scripts/run.sh` | Builds, quits the running copy and relaunches it. |
| `scripts/package.sh` | Builds a release for Apple silicon and zips it into `dist/`. |

Builds are signed ad hoc and not notarized. On another Mac, the first launch of a zip from `package.sh` needs System Settings › Privacy & Security › Open Anyway. Locally, macOS asks for Keychain access again after each rebuild; set `SIGN_IDENTITY` to your own certificate to keep it.

## How it's built

A native AppKit and SwiftUI app with no dependencies, built with Swift Package Manager.

```
Sources/Dropby/
├── main.swift      App entry: an accessory app with no Dock icon
├── MenuBar.swift   The status item: faces, hover, drops on faces, the context menu
├── Panel.swift     The non-activating panel under the faces and when it opens and closes
├── Views.swift     SwiftUI: the drop area, people picker, setup and settings
├── Store.swift     App state: session, people, presence, uploads
├── Slack.swift     Slack Web API client, the Keychain, the app manifest
├── Inbox.swift     Receives promised files (unsaved screenshots and the like) before upload
├── Media.swift     Avatar cache, in memory and on disk
└── Theme.swift     Colours and materials
```

Some details:

- **Menu bar placement.** The status item is a custom view that draws each face in Slack's rounded square with a presence dot cut into its corner. The panel is a non-activating `NSPanel`, so Dropby never becomes the active app while you drop files into it.
- **Drops.** The menu bar view is an AppKit drag destination; the panel uses SwiftUI's `onDrop`. Both resolve the target from the pointer's position along the same strip layout, so a highlight always matches where the file goes. A system-wide watch on file drags opens the panel as soon as a dragged file nears the faces, before the pointer itself gets there.
- **Uploads.** Slack's current flow: the DM is opened first, then `files.getUploadURLExternal` for each file, the bytes streamed from disk to the returned URL, and one `files.completeUploadExternal` that shares them all in the DM as a single message.
- **Presence.** `users.getPresence` for your six people, once a minute.
- **The dither.** The dots in the panel are drawn in a SwiftUI `Canvas` from a Bayer matrix and light up along a short trail that follows the file.

## Limits

- One Slack workspace at a time. Sign out to switch.
- Not notarized yet, so the first launch needs Open Anyway.
- Requires macOS 26 for Liquid Glass.

## License

[MIT](LICENSE). Dropby is an independent project and isn't affiliated with or endorsed by Slack. Inspired by Hoy.
