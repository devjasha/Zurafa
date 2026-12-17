# Commands & shortcuts

The command picker is the quickest way to discover an action. Press `⌘K`, type part of a command name, and press Return. The picker also exposes appearance, Ghostty import, background image, and remote-host actions.

## Keyboard shortcuts

| Action | Shortcut |
| --- | --- |
| Command picker | `⌘K` |
| Jump to the next pane needing you | `⌘J` |
| Answer the next approval card: the oldest first, then the next (`Ctrl+Shift+Y` on Windows and Linux) | `⇧⌘Y` |
| New tab | `⌘T` |
| Close focused pane | `⌘W` |
| Close tab | `⌥⌘W` |
| New session | `⇧⌘N` |
| Rename workspace | `⇧⌘E` |
| Delete workspace | `⌥⇧⌘W` |
| Go to directory | `⇧⌘G` |
| Refresh sessions | `⌘R` |
| Toggle tab layout | `⌥⌘T` |
| Open config file | `⌘,` |
| Split pane right | `⌘D` |
| Split pane down | `⇧⌘D` |
| Zoom or unzoom pane | `⇧⌘↩` |
| Float or dock pane | `⌥⌘F` |
| Hide pane | `⌃⌘H` |
| Show the last hidden pane | `⇧⌃⌘H` |
| Next pane | `⌘]` |
| Previous pane | `⌘[` |
| Swap pane with the next one | `⌥⌘]` |
| Swap pane with the previous one | `⌥⌘[` |
| Next workspace | `⇧⌘]` |
| Previous workspace | `⇧⌘[` |
| Select tab 1–9 (workspace 1–9 while the workspace picker is open) | `⌘1`–`⌘9` |
| Switch light / dark | `⇧⌘A` |
| Show the Zurs panel's Zur full size, with its requests and crew (`Ctrl+Shift+I` on Windows and Linux) | `⇧⌘I` |

## Command picker actions

You can change or rename a workspace, rename a tab, add a remote host, create workspaces and tabs, open a directory in a new local tab, close a tab or workspace, refresh workspaces, switch the tab layout, choose Follow System / Light / Dark, import or clear Ghostty settings, set and toggle a dithered background image, split panes, toggle pane zoom, float, dock or hide a pane, and show hidden panes.

## Approval cards

When an agent you aren't looking at asks for permission, a card in the window's corner shows what it wants to do and every option of its prompt. With a card focused (`⇧⌘Y`), `1`–`9` picks an option, `Esc` says No, and `⌘↩` (`Ctrl+Enter`) says Yes. Plain Return never approves. The option that switches to auto mode needs a second press within 4 seconds. A card answers only the prompt it was drawn for; if the agent moved on, the pane opens instead.

## Input focus

Keyboard input goes to the focused terminal pane when no picker or editor is open. Click inside a pane to focus it. The Rust daemon receives terminal input and owns the PTY process; the Swift app does not launch a second process for a pane.
