# Zurafa for Windows (preview)

A first test build of Zurafa for Windows. It is **not code signed** and has not been tried on a Windows desktop yet, so do not keep important work in it yet.

## Download and install

1. Download [the installer for Intel and AMD PCs](https://github.com/devjasha/Zurafa/releases/download/v0.1.49-windows-preview.1/Zurafa-0.1.49-windows-x64-setup.exe), or [the one for ARM PCs](https://github.com/devjasha/Zurafa/releases/download/v0.1.49-windows-preview.1/Zurafa-0.1.49-windows-arm64-setup.exe).
2. Check the file, as described below.
3. Run it. Windows will probably warn about an unknown publisher. If the checksum matches, choose **More info → Run anyway**.

It installs for your user only. Zip files and release notes are on the [release page](https://github.com/devjasha/Zurafa/releases/tag/v0.1.49-windows-preview.1).

## Verify the download

In PowerShell, in the folder that holds the file:

```powershell
Get-FileHash .\Zurafa-0.1.49-windows-x64-setup.exe
```

The expected SHA-256 values are:

- Intel and AMD: `677844bd38ea99f3816baa9be834c4dc682e6e93c69d9c0e10171e2b8fd5c3de`
- ARM: `08bb1d8ef31a91497491b1c4e84f1e1cfa7cfab9f07c56463ebc7ed6da9d15b5`

## What it includes

- Workspaces, tabs, resizable splits, and agent status.
- SSH hosts, agent chats, and serving over Tailscale. These are untested on Windows so far.
- Terminals that keep running when the window closes, and a layout that comes back after the server restarts.
- The `zurafa` command line tool and zurafa-orch.

Terminals start PowerShell 7 when it is installed, and Windows PowerShell otherwise.

## Shortcuts

- `Ctrl+Shift+T`: new tab
- `Ctrl+Shift+D` and `Ctrl+Shift+E`: split right and split down
- `Ctrl+Shift+W`: close the pane
- `Ctrl+Shift+Z`: zoom the pane
- `Ctrl+Shift+H`: hide the pane
- `Ctrl+Tab`: next tab
- `Ctrl+Shift+C` and `Ctrl+Shift+V`: copy and paste
- `Ctrl+,`: settings

## Not there yet

- Code signing and automatic updates. Download a new preview to update.
- Hermes, the file tree and previews, themes, phone notifications, agent control of the app, and dragging floating panes.

## Updating and removing it

Run a newer installer, or remove Zurafa in **Settings → Apps**. Both end your running Zurafa server and its terminals.

Found a problem? [Report it on GitHub](https://github.com/devjasha/Zurafa/issues).
