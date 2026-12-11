# Install Zurafa on macOS

The current release supports **Apple silicon and Intel** Macs with **macOS 14 or newer**. On Windows, see the [Windows preview](/docs/windows/).

## Download and install

1. Download [Zurafa 0.1.62 for macOS](/releases/Zurafa-0.1.62-macos-universal.dmg).
2. Open the DMG.
3. Drag `Zurafa.app` into your Applications folder and open it.

Zurafa is signed with Developer ID and notarized by Apple.

## Verify the download

To check the DMG in Terminal, run:

```sh
shasum -a 256 Zurafa-0.1.62-macos-universal.dmg
```

The expected SHA-256 is `5ab40b0559181f6506fce3e5d394fc348e58acfbdae8d6730e10fb6f685ad0bc`.

## What starts with the app

Zurafa connects to a per-user Rust daemon over a Unix socket. If no daemon is running, the app starts the bundled one. Closing the app does not immediately stop that daemon or its terminal processes. Sessions and PTYs remain available while that daemon is alive; they are not restored after it exits.

## Updating from an older build

Zurafa includes Sparkle auto-updates. Use **Zurafa → Check for Updates…** to update from inside the app. If an older daemon is still running with an incompatible protocol, stop that daemon before launching the new build. Stopping it ends its active terminal processes. See [Troubleshooting](/docs/troubleshooting/) for the command and its consequences.
