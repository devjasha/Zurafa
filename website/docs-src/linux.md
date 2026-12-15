# Zurafa for Linux (preview)

A first test build of Zurafa for Linux, for x64 and ARM64 PCs. It is **not code signed** and is new, so do not keep important work in it yet.

## Download and install

Choose one package for your PC:

- **Ubuntu, Debian and their relatives:** the .deb for [Intel and AMD PCs]({{linux.x64.deb.url}}) or for [ARM PCs]({{linux.arm64.deb.url}}).
- **Other distributions:** the AppImage for [Intel and AMD PCs]({{linux.x64.appimage.url}}) or for [ARM PCs]({{linux.arm64.appimage.url}}).

On Ubuntu 24.04 and newer, use the .deb. Ubuntu restricts the sandbox an AppImage needs, and the .deb installs the profile that allows it.

Check the file, as described below, then install it.

The .deb:

```sh
sudo apt install ./Zurafa-{{linux.version}}-linux-x64.deb
```

The AppImage:

```sh
chmod +x Zurafa-{{linux.version}}-linux-x64.AppImage
./Zurafa-{{linux.version}}-linux-x64.AppImage
```

The .deb installs the app in `/opt/Zurafa`, adds it to your app launcher, and puts the `zurafa` and `zurafa-orch` commands on your PATH. The app itself starts with `zurafa-app`. Release notes are on the [release page]({{linux.notes}}).

## Verify the download

In the folder that holds the file:

```sh
sha256sum Zurafa-{{linux.version}}-linux-x64.deb
```

The expected SHA-256 values are:

- .deb, Intel and AMD: `{{linux.x64.deb.sha256}}`
- .deb, ARM: `{{linux.arm64.deb.sha256}}`
- AppImage, Intel and AMD: `{{linux.x64.appimage.sha256}}`
- AppImage, ARM: `{{linux.arm64.appimage.sha256}}`

## What it includes

- Workspaces, tabs, resizable splits, and agent status.
- Desktop notifications when an agent finishes, fails or needs you while Zurafa is in the background. Clicking one opens that pane.
- SSH hosts, agent chats, Hermes, and serving over Tailscale. These are untested on Linux so far.
- Terminals that keep running when the window closes, and a layout that comes back after the server restarts.
- Captains: agents that lead a crew toward a goal and ask you only what needs you (`Ctrl+Shift+U`).
- The `zurafa` command line tool and zurafa-orch.

Terminals start your login shell.

## Shortcuts

- `Ctrl+Shift+T`: new tab
- `Ctrl+Shift+D` and `Ctrl+Shift+E`: split right and split down
- `Ctrl+Shift+W`: close the pane
- `Ctrl+Shift+Z`: zoom the pane
- `Ctrl+Shift+H`: hide the pane
- `Ctrl+Shift+U`: Captains
- `Ctrl+Tab`: next tab
- `Ctrl+Shift+C` and `Ctrl+Shift+V`: copy and paste
- `Ctrl+,`: settings

## Not there yet

- Code signing.
- Phone notifications, and remote tabs over HTTPS.
- The file tree and previews, themes, agent control of the app, and dragging floating panes.
- .rpm and pacman packages.

## Updating and removing it

Zurafa checks for updates when it starts and every six hours, and downloads them in the background. When one is ready it asks first. Choose **Later** to keep working; it asks again at the next check. Installing an update leaves the running Zurafa server in place, and Zurafa tells you when that server is out of date. To restart it, quit Zurafa and run `pkill -f "zurafa-daemon --socket"`; that closes its terminals.

To remove the .deb, run `sudo apt remove zurafa`. That also ends the server and its terminals. To remove the AppImage, quit Zurafa and run `pkill -f "zurafa-daemon --socket"` (that closes its terminals), then delete the AppImage file and the `~/.zurafa/app` folder.

Found a problem? [Report it on GitHub](https://github.com/devjasha/Zurafa/issues).
