# Chrome Codespaces Container

[![Open in GitHub Codespaces](https://github.com/codespaces/badge.svg)](https://codespaces.new/himanshu-mahendra-jain/chrome-codespaces-container)

Google Chrome in a **GitHub Codespaces** dev container, shown in a tab of your own browser. The container runs Chrome on a small Linux desktop and serves that desktop over the web with noVNC, so you need nothing installed locally.

https://github.com/user-attachments/assets/c2e0b84d-ce0c-4496-9b62-123f2b35ee77

## Quick start

1. Click the badge above. Or, on the repository page, choose **Code**, then **Codespaces**, then **Create codespace on main**.
2. Wait for the codespace to build and start.
3. Open the **Ports** tab in the editor and click the globe icon next to **Google Chrome (6901)**. Chrome opens in a new browser tab.

Chrome is already running, maximized, when the tab connects. The desktop resizes to fit the tab.

Codespaces also tries to open that tab by itself when the codespace starts. A pop-up blocker stops it, so allow pop-ups for the codespace's page if you want to skip step 3.

## Features

- **Starts by itself**: Chrome launches with the container and reopens if you close it or it crashes.
- **Runs in a browser tab**: noVNC connects on its own and reconnects after a dropped connection.
- **Keeps your profile**: bookmarks, logins, extensions and downloads live in a Docker volume and survive a stop, a start and a container rebuild.
- **Private by default**: Chrome policies turn off usage reporting and block third-party cookies. See [Chrome policies](#chrome-policies).
- **Loads unpacked extensions**: developer mode is allowed on `chrome://extensions`.
- **Shows CJK text and emoji**: the Noto fonts for both are installed.
- **Recovers from failures**: if the display server, the window manager or the noVNC proxy exits, all three restart.

**No audio**: VNC carries the screen, the keyboard, the mouse and the clipboard, but no sound, so video plays silently. Xpra, which does carry sound, was tried in place of noVNC. The sound lagged behind the picture, and the container used more than twice the memory, so the project stays with noVNC.

## How it works

The image is Debian (`stable-slim`) with Google Chrome from Google's apt repository. `.devcontainer/start.sh` is the container's main process. It starts three services and restarts all of them when one exits:

| Service | Role | Port |
|---|---|---|
| `Xtigervnc` | X display `:1` and the VNC server | 5901, reachable only inside the container |
| `openbox-session` | Window manager. Its autostart file runs Chrome in a loop | none |
| `websockify` | Serves the noVNC client and proxies it to VNC | 6901, forwarded by Codespaces |

Opening port 6901 redirects to the noVNC client with auto-connect turned on. The container gets 2 GB of shared memory, which Chrome needs for large pages.

The Containerfile has two stages. The first, `base`, holds the Debian packages and the user account. A GitHub Actions workflow builds it, runs the smoke test on the finished container, and publishes `base` to ghcr.io. `devcontainer.json` passes that image to the build as `BASE_IMAGE`, so a new codespace downloads it and builds only the Chrome stage. The published image contains no Chrome. Chrome is downloaded from Google when the image is built, so a new codespace starts with the current release.

## Chrome policies

Policies come from two files in `.devcontainer/`:

- `chrome_policies_managed.json`: locked. You can't change these in Chrome's settings.
- `chrome_policies_recommended.json`: defaults. Change them in Chrome's settings whenever you like.

| Policy | Value | Locked | Effect |
|---|---|---|---|
| `MetricsReportingEnabled` | `false` | Yes | No usage statistics or crash reports go to Google |
| `UrlKeyedAnonymizedDataCollectionEnabled` | `false` | Yes | Visited URLs are not sent to Google |
| `DefaultBrowserSettingEnabled` | `false` | Yes | No default-browser check or prompt |
| `ExtensionDeveloperModeSettings` | `0` | Yes | Developer mode is allowed, so unpacked extensions load |
| `HighEfficiencyModeEnabled` | `true` | Yes | Memory Saver is on and unloads inactive tabs |
| `MemorySaverModeSavings` | `1` | Yes | Memory Saver level: Balanced (`0` Moderate, `2` Maximum) |
| `BlockThirdPartyCookies` | `true` | No | Third-party cookies are blocked |
| `SafeBrowsingProtectionLevel` | `1` | No | Standard Safe Browsing (`2` is Enhanced, which shares more with Google) |
| `NetworkPredictionOptions` | `2` | No | Pages are not preloaded and DNS is not prefetched |
| `RestoreOnStartup` | `1` | No | Chrome reopens the last session's tabs |
| `HomepageIsNewTabPage` | `false` | No | The Home button goes to `HomepageLocation` |
| `HomepageLocation` | `https://www.google.com` | No | Homepage URL |
| `ShowHomeButton` | `true` | No | The Home button is shown in the toolbar |
| `BookmarkBarEnabled` | `true` | No | The bookmarks bar is shown |
| `BackgroundModeEnabled` | `false` | No | Chrome exits fully when its last window closes |

The two reporting policies are locked on purpose. The other four locked ones are locked because Chrome doesn't accept them as recommended policies.

To change a policy, edit its file and rebuild the container (**Codespaces: Rebuild Container** in the Command Palette). Open `chrome://policy` in Chrome to see which policies are active and at what level.

## Persistence

The home directory `/home/chromer` is the Docker volume `chrome-data`. It holds the Chrome profile and the `Downloads` folder, and it is kept when you stop and start the codespace and when you rebuild the container (**Codespaces: Rebuild Container**).

The volume is erased by a full rebuild (**Codespaces: Full Rebuild Container**) and when the codespace is deleted. GitHub deletes a codespace that stays unused past its retention period, so export anything you can't lose.

The editor opens `/home/chromer`, so files Chrome downloads appear in the Explorer under `Downloads`. Right-click one and choose **Download** to copy it to your computer.

## Security

Chrome runs with `--no-sandbox`, because its sandbox needs kernel features that a container doesn't get by default. A page that exploits Chrome therefore gets the whole container. In there, the `chromer` user has passwordless `sudo`, and the codespace holds a GitHub token for the repository it was created from (read and write if you can push to it). Browse sites you trust, and don't use this container to open links you're unsure about.

The VNC server has no password. It listens only inside the container, and port 6901 is the one way in. `devcontainer.json` tells Codespaces not to forward the VNC port, 5901, by itself. Codespaces forwards ports as private by default, which means only you can open them, after signing in to GitHub. Keep port 6901 set to **Private** in the Ports tab.

## Troubleshooting

- **The tab shows "Disconnected" or "Failed to connect to server".** A connection that drops comes back by itself after a few seconds. If the very first connection failed, reload the tab.
- **Port 6901 doesn't respond.** Run `cat /tmp/start.log` in the codespace terminal. `start.sh` logs every service start there, and names the service whose exit made it restart the desktop.
- **Chrome shows "Restore pages?".** Chrome was killed instead of closed the last time it ran. Click **Restore** to reopen the tabs it had open.
- **Chrome is behind the current release.** **Codespaces: Rebuild Container** reuses the image layer that Chrome was installed in, so it keeps that version. To update, run `sudo apt-get update && sudo apt-get install -y google-chrome-stable` in the codespace terminal, then open `chrome://restart`. The update lasts until the next rebuild. A full rebuild installs the current release, but it also erases the profile.
- **The codespace opens in recovery mode.** The container failed to build, and the creation log says why. If the log says the `base` image on ghcr.io was not found or access was denied, delete the `args` block from `.devcontainer/devcontainer.json` and rebuild. The build then installs the Debian packages itself, which takes about 20 seconds longer.
- **The image is amd64 only.** The Containerfile installs Chrome from Google's amd64 repository, so it doesn't build on ARM. Codespaces machines are amd64.

## Project structure

```
chrome-codespaces-container/
├── .devcontainer/
│   ├── Containerfile                      # Image: Debian packages, then Chrome
│   ├── devcontainer.json                  # Dev container settings and the forwarded port
│   ├── start.sh                           # Main process: starts and restarts the services
│   ├── openbox-autostart-chrome.sh        # Runs Chrome and reopens it when it exits
│   ├── novnc-index-redirect.html          # Sends port 6901 straight to the noVNC client
│   ├── chrome_policies_managed.json       # Locked Chrome policies
│   └── chrome_policies_recommended.json   # Default Chrome policies
├── .github/
│   ├── dependabot.yml                     # Weekly updates for the workflow's actions
│   └── workflows/
│       └── container-test-and-publish-base-image.yml   # Lint, test, publish the base image
├── tests/
│   └── container-smoke-test.sh            # Checks a running container from the host
├── LICENSE
└── README.md
```

## Testing a change

The workflow runs on every pull request. To run the same test on your own machine you need Docker and Node.js:

```bash
npx @devcontainers/cli up --workspace-folder .
tests/container-smoke-test.sh <container-id>
```

The first command prints the container ID in its last line. The test stops, restarts and kills services inside the container, and at the end it kills the container and builds a new one on the same volume. Point it at a container you don't mind losing, and remove the container and the `chrome-data` volume before you run the test again.

The build starts from the published `base` image. If you changed the `base` stage, build it first under the name in `devcontainer.json`, and Docker uses your local image in place of the published one:

```bash
docker build --target base \
  --tag "$(node -p "require('./.devcontainer/devcontainer.json').build.args.BASE_IMAGE")" \
  --file .devcontainer/Containerfile .devcontainer
```

## Disclaimer

This project is not affiliated with, endorsed by or sponsored by Google or GitHub. Google and Chrome are trademarks of Google LLC, and GitHub is a trademark of GitHub, Inc.

## License

This project is licensed under the [MIT License](LICENSE). The license covers the files in this repository only. Each build downloads Chrome from Google, and Google's terms apply to it.
