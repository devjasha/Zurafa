# Zurafa for Windows (preview)

A first test build of Zurafa for Windows. It is **not code signed** and has not been tried on a Windows desktop yet, so do not keep important work in it yet.

## Download and install

1. Download [the installer for Intel and AMD PCs](https://github.com/devjasha/Zurafa/releases/download/v0.1.61-windows-preview.14/Zurafa-0.1.61-windows-x64-setup.exe), or [the one for ARM PCs](https://github.com/devjasha/Zurafa/releases/download/v0.1.61-windows-preview.14/Zurafa-0.1.61-windows-arm64-setup.exe).
2. Check the file, as described below.
3. Run it. Windows will probably warn about an unknown publisher. If the checksum matches, choose **More info → Run anyway**.

It installs for your user only. Zip files and release notes are on the [release page](https://github.com/devjasha/Zurafa/releases/tag/v0.1.61-windows-preview.14).

## Verify the download

In PowerShell, in the folder that holds the file:

```powershell
Get-FileHash .\Zurafa-0.1.61-windows-x64-setup.exe
```

The expected SHA-256 values are:

- Intel and AMD: `1b44b0b94372d19969b8febf171e33b1378c573f27be6c7bc4a02d4c97757037`
- ARM: `f3ac1430a69138bc8579eebe4c0ca0d9c6dd0522114c97f799b86cb968686933`

## What it includes

- Workspaces, tabs, resizable splits, and agent status.
- Windows notifications when an agent finishes, fails or needs you while Zurafa is in the background. Clicking one opens that pane.
- SSH hosts, agent chats, Hermes, and serving over Tailscale. These are untested on Windows so far.
- Terminals that keep running when the window closes, and a layout that comes back after the server restarts.
- Captains: agents that lead a crew toward a goal and ask you only what needs you (`Ctrl+Shift+U`).
- The `zurafa` command line tool and zurafa-orch.

Terminals start PowerShell 7 when it is installed, and Windows PowerShell otherwise.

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
- The file tree and previews, themes, phone notifications, agent control of the app, and dragging floating panes.

## Updating and removing it

From preview 2 on, Zurafa checks for updates when it starts and every six hours, and downloads them in the background. When one is ready it asks first, because installing ends your running Zurafa server and its terminals. Choose **Later** to keep working; it asks again at the next check. Preview 1 can't update itself: install the current preview by hand once.

To remove Zurafa, use **Settings → Apps**. That also ends the server and its terminals.

Found a problem? [Report it on GitHub](https://github.com/devjasha/Zurafa/issues).
