# Changelog

What changed in each Zurafa release. On the Mac, Zurafa installs updates itself through Sparkle, so you get these without downloading again. Downloads for every version are on [GitHub releases](https://github.com/devjasha/Zurafa/releases).

## 0.1.74

**January 2, 2027**

- **The iPhone Hermes dashboard sends in the background.** A message typed on the dashboard goes out without opening a chat, and the field empties; if the send fails, your text comes back. Queued messages are kept even if the app closes.
- **"Senden an" picks the chat.** Chips above the composer send to a new chat or to one of your recent chats. A chat that was closed says so instead of quietly sending somewhere else.
- **"Letzte Chats".** The dashboard lists your five newest Hermes chats, with whether each is working, new or failed; a tap opens it.
- **A note when Hermes is done.** While the dashboard is open, a short message tells you when a run ends (failed ones too), with a button to open the chat.
- **Fixed: dashboard messages in the wrong chat.** A message from the dashboard no longer lands in, or opens, a different chat than the one you picked.

## 0.1.73

**January 2, 2027**

- **Hermes prompts survive leaving the iPhone app.** A prompt to Hermes keeps running when you switch away or lock the phone, and a notification tells you when Hermes is done; tapping it opens the chat. A prompt that may not have gone out is never resent blindly: you choose whether to send it again.
- **Hermes on the iPhone is opt-out.** Connecting Hermes is the approval: its notifications, Live Activities and widgets show without asking first. You can mute a single task, or disconnect Hermes, under ⓘ.
- **Live Activities show again.** A Hermes Live Activity that stayed invisible on the Lock Screen now appears.
- **One Hermes button.** On the iPhone a robot button at the bottom right opens Hermes, and "‹ Mac" takes you back to your Mac's panes.
- **Hermes chat shows images and thinks along.** On the Mac and iPhone, Hermes' answers show the images it sends (web images load on a tap) and keep them after a reload. An answer shows its steps in one line, has a menu on a long press, marks dates and addresses (add to Calendar, open in Maps, ask Hermes), turns checklists into boxes you can tick, and offers reply chips above the composer. The Hermes chat is in German, and images are cached.
- This release changes Zurafa's background service: choose **Restart Server to Finish Update** after updating.

## 0.1.72

**January 1, 2027**

- **Approve Hermes asks with a Mac connected.** On the iPhone, ⓘ now lists pending "Neue Live-Aktivität" and "Neues Widget" asks in its Live-Aktivitäten and Widgets sections, with Erlauben and Nicht jetzt. Before, they only showed on the Hermes start screen, which is hidden while a Mac is connected.
- **Hint in the Hermes chat.** The Hermes chat shows "N Anfragen warten auf Freigabe" when asks are pending; tapping it opens ⓘ.
- **Widgets section in German.** ⓘ's widget section is now "Widgets für den Startscreen", with a "Beispiel kopieren" button.

## 0.1.71

**December 31, 2026**

- **Hermes on the Lock Screen.** A scheduled Hermes task can end its answer with a Live Activity: a reminder, a timetable (departure, platform, changes, delay) or a card in Hermes' own design from fixed parts (a countdown, progress, steps or a number, with a symbol and colour). The iPhone asks once per task before showing it on the Lock Screen and in the Dynamic Island; allowed tasks are listed under ⓘ. The countdown reads in words ("in 13 Minuten").
- **Hermes notifications.** Hermes can send its own notifications and start Live Activities on the iPhone through Zurafa's relay, using a connection you copy under ⓘ → Hermes-Verbindung. A notification shows its content only for a task you allowed, and offers Antworten, In 10 Min. erinnern and Erledigt.
- **Run chats fold the Live Activity data.** On the Mac and iPhone, a run's chat folds the Live Activity block under "Daten der Live-Aktivität" instead of showing it raw.

## 0.1.70

**December 30, 2026**

- **Hermes without your Mac.** The iPhone can talk to Hermes directly over Tailscale: Settings → Hermes → Use on This iPhone (or type the address and key). When your Mac is away, the iPhone opens a Hermes start screen with your widgets, a task pill and a composer; when the Mac comes back, a banner offers to open Zurafa. On the Mac, Hermes' API key now lives in the login Keychain ("Zurafa Hermes") instead of hermes.json; a key still in the file moves there by itself. Hermes' tabs are now Hermes' own chat list, and closing one only hides it.
- **Hermes looks like a Zur chat.** On the Mac and iPhone, Hermes gets a header with its status, a task pill and an ⓘ, a list of chats and scheduled tasks, and each task's runs as read-only chats. A scheduled task can fill a widget on the iPhone's Hermes start screen.
- **A new chat layout.** An answer hangs off the work's thread and ends in a dot with a compact bar: copy, thumbs up, reply and the tokens it used. Answers uncover block by block while you're at the bottom. On the iPhone a long press reacts, replies, copies or selects text, and a reply's quote goes ahead of your message.
- **A team pill in the lead's chat.** The team panel becomes one pill under the title: up to four faces and "1 needs you · 2 working". A tap opens the team, grouped by who needs you, who failed and who's working, and requests are answered in place. Deny now sits left of Allow everywhere, and the words read well in light mode.
- **Live Activity ring fits the Island.** The compact and minimal ring sits whole inside the Dynamic Island.
- This release changes Zurafa's background service: choose **Restart Server to Finish Update** after updating.

## 0.1.69

**December 23, 2026**

- **Chats stay at the latest message.** A chat only leaves its last message when you scroll up yourself; a long answer coming in no longer pulls you away. Sending a message takes you back to the end, and a chat you open again starts at its last message. On the iPhone the composer now floats over the chat without the dark band behind it.
- **Team notes fold into the lead's chat.** A note from a crew member shows as a step in the lead's work ("giratina · Report from reshiram"), a note that repeats an earlier one becomes a checkmark, and a run of repeats folds together. Blocked and error notes keep their own line with Review. A crew member's report is no longer sent to its lead twice.
- **A Live Activity per team.** The iPhone Lock Screen and Dynamic Island show one row for each team that is working, with a ring of the team's people around the lead's face and how many of them are busy ("3 of 4 working"). When something needs you, the approval box fits on the Lock Screen and a "+N more" hint tells you about the other teams.
- **Redesigned iPhone dictation.** While you speak, the composer turns into a live pixel field that moves with your voice. One tap puts your words into the message, a swipe down throws them away. With the keyboard open, only the text field turns into the pixel strip, and keys you type land after your words. Recognition is more accurate and adds punctuation on iOS 26.

## 0.1.68

**December 22, 2026**

- **Pick your app icon.** Settings now offers six colour variants of the Zurafa icon: Christmas, Evergreen, Midnight, Pastel, Mint and Sunset. On the iPhone it changes the Home Screen icon; on the Mac it changes the Dock icon. Original stays the default.
- **Notes from other agents in the chat.** A status note from another agent is one quiet line with its pixel avatar; an approval request has a Review button that opens the asking pane; a note with words arrives as a bubble. On the Mac and the iPhone.
- **Your screenshots in the chat.** A screenshot you send shows as a thumbnail in the chat, transparency included. On the iPhone, tap it to zoom or share it.
- **New pixel avatars.** Penguin, Bear, Bunny, Wyrmling, Hatchling and Dragon join the avatars. Existing agents keep the one they have.
- **Calmer chat motion on the iPhone.** An answer's parts come in one after another, the work folds away once the answer is in, and the chat stays at the bottom only while you are there.
- **Fewer, clearer iPhone pushes.** Pushes now come from the Zur that leads a team, not from each crew member, and only while the iPhone app is closed. Permission prompts always push, named after the lead. Push texts are plain, with secrets masked.
- **A redesigned Live Activity.** It shows each Zur's face and name, what its team is doing and how long, and a box with Deny and Approve when something needs you. Nothing from your commands, paths or messages reaches the Lock Screen.
- **iPhone dictation in Deutsch or English.** Pick the language in the + menu; dictation still runs on the device only.

After updating, choose **Restart Server to Finish Update…** in Zurafa's menu bar icon. This ends running terminals.

## 0.1.67

**December 21, 2026**

- **Replies no longer make the chat jump.** While an agent works, a typing bubble holds the place of its answer, and the answer takes that place when it arrives, so the chat stays where you were reading. Finished answers also show up sooner. On the Mac and the iPhone.
- **A new iPhone composer.** The composer is one capsule: a + button for attachments, the chat's model, reasoning, access and plan, the command palette and quick actions; your text; and one round button that sends, stops dictation or starts it.
- **Dictation on the iPhone.** Tap the mic to dictate. Speech is recognised on the device and never leaves it. While you dictate, the capsule turns into a pixel sound track of your voice. Dictation stops when you type, send, take a call or leave the app, and after 60 seconds without words.

## 0.1.66

**December 18, 2026**

- **A slimmer Zur chat header.** A Zur's pane now has one compact bar in place of its title row: its picture, name and status, a crew pill that opens a list of its crew, and the pane buttons at the end. Click it to focus the pane, drag it to move the pane.
- **Wider chat.** Chats use a wider column on the desktop, so long messages and code take fewer lines.
- **Two pane buttons instead of seven.** Each pane's top right now shows only Close (or Send Back) and one ⋯ menu. Split, Zoom, Float and Hide moved into ⋯ with their shortcuts shown. Double-click a pane's header to zoom it.
- **Clearer notifications.** A pane's notification is titled with the Zur's or agent's name, or the program it runs, and says where it is. It no longer says "SSH" or shows the terminal's live title, where your shell puts the running command. Remote panes and new remote tabs are called "Remote terminal". On the iPhone too.

## 0.1.65

**December 17, 2026**

- **Answer permission prompts from anywhere.** When an agent asks for permission, an approval card appears in the corner of the window with what it wants to run and its choices. Press ⇧⌘Y to bring it up and answer from the keyboard. Notifications say what the prompt wants and answer it too, and on the iPhone you can answer from the lock screen, the Live Activity or the Zurs page. An answer only ever goes to the prompt it was shown for, and secrets in a prompt are masked before it leaves your Mac.
- **Approvals in the chat.** A pane's chat shows the same approval card, so you can answer without switching to the terminal.
- **Zurs page on the iPhone.** Every agent shows its status, you can hide the team, and a Waiting on you section collects compact approval rows.
- **One status palette.** The Mac uses the same status colours as the iPhone, and the team panel lists everyone it counts.
- **A Zur's face on its tab.** A Zur's tab shows its picture and name in the tab bar and sidebar.
- **Truer status.** A background task or a subagent's tool call no longer shows an agent as working, and notes from other Zurs show each Zur's picture, colour and host.
- **Attach files to chats in remote workspaces.** A file you attach in a remote workspace's chat is copied to that workspace's device, and pasted images are saved there too.
- **Previews from remote workspaces.** A page an agent previews on another device now opens here, with the files it uses. On the iPhone, a chip in the chat shows the pane's preview.
- This release changes Zurafa's background service: choose **Restart Server to Finish Update** after updating.

## 0.1.64

**December 17, 2026**

- **A Zur's chat as a pane.** Press ⤢ in the Zurs panel or ⇧⌘I and the Zur's own pane moves into the workspace you're in, split right of the focused pane (or split down, or in a new tab, from its ⋯ menu). A Zur bar on top shows its status, lead, requests waiting on you and crew. Send Back (⤺ or ⌘W) returns it to its own workspace, and closing the tab sends it back too, so the Zur keeps running.
- **Zur workspaces fold into the Zurs list.** Each Zur's workspace now sits under its row in the sidebar instead of in the workspace list, with a chevron for its other panes. Turn on Show Zur Workspaces (right-click the Zurs heading) to list them again. Go to Its Workspace takes you there. On the iPhone too.
- **Crew of a Zur on another device, answerable here.** A crew member of a remote Zur that needs you now opens its pane here, from its chip, the Team Dashboard or its menu, and you can answer its prompt, on the Mac and iPhone.
- **A download page.** The website's new Download page lists every platform's files, sizes and checksums.
- **`zurafa send` keeps Enter working.** Zurafa's background service now remembers when a program asked for bracketed paste, so text sent with `zurafa send` to a long-running agent arrives as a paste and the Enter after it isn't dropped.
- This release changes Zurafa's background service: choose **Restart Server to Finish Update** after updating.

## 0.1.63

**December 14, 2026**

- **Team dashboard as one table.** The whole team in a single table, with a strip of the last 24 hours for each agent. ⇧⌘S opens and closes it.
- **A tidier Zur panel.** A row of your team's faces replaces the picker, the header fits on one line, and crew chips appear only when the Zur has crew.
- **Easier-to-read chats.** Messages from other Zurs and their crew show as compact "from NAME" notes, pasted screenshots as small chips, and a compacted conversation as a divider, on the Mac, Windows and iPhone.
- **Your team in one row on the iPhone.** A lead Zur's team shows as a row of avatars.
- **Older messages when you ask.** Chats open on their newest lines and page back to older messages when you ask for them, instead of loading everything at once.
- **The true latest lines.** A chat's first screen now waits until it has caught up, so on a busy machine it shows the newest lines, not older ones.
- This release changes Zurafa's background service: choose **Restart Server to Finish Update** after updating.

## 0.1.62

**December 11, 2026**

- **Team dashboard.** A lead Zur's header has a Team dashboard button: the whole team in place of your panes (they keep running behind it), with counts of who's working, blocked or waiting on you, a Needs you column, a card per Zur with its crew under it, and the team's last 24 hours as swimlanes by state and turns per hour. Esc goes back to your panes.
- **Remote is faster.** The background service now sends each app only the output of terminals it shows, instead of every terminal's. Chats open on their newest lines first and load older ones as you scroll back; the iPhone keeps your recent chats, so reopening one shows it at once.
- **No more stalls from a device that's offline.** When a remote workspace's device couldn't be reached, asking it for its Zurs held up everything else Zurafa was waiting for, for up to 45 seconds at a time: new tabs stayed blank, fish waited 10 seconds before its prompt, and opening or closing tabs seemed to do nothing. That request now runs on its own.
- **Tabs keep the name you gave them.** A tab you renamed, or one an agent opened with a label, shows that name; any other tab shows what its program calls itself, on the Mac, iPhone and Windows.
- **Messages to Zurs no longer hang**, and a typed message is checked to have arrived.
- Most of these fixes are in Zurafa's background service: choose Restart Server to Finish Update after updating.

## 0.1.60

**December 10, 2026**

- **Teams of Zurs.** Give a Zur a team lead (New Zur, or Team Lead in its menu) and it joins that lead's team. The lead hands its members work, hears when one finishes a turn, and sees their requests to you first: it can answer them itself or leave them for you. The sidebar shows each team as a tree, and a lead's panel has a Team row with every member's status and latest word.
- **Zurs work anywhere.** A Zur no longer belongs to one project: leave its folder empty and it picks, for each task, which of your places the work belongs in. Add places in a Zur's info sheet (or `zurafa-orch captain places add PATH`); Claude Code trusts them, so crew agents start without a trust prompt.
- **Members on your other devices.** A lead on this computer can lead a Zur on a Linux host you have a workspace on (`zurafa-orch captain lead NAME@HOST LEAD`): it sends the member work, is told within a minute when it finishes or needs you, and its requests wait in the lead's list. This needs Zurafa's background service from this version: it updates when it next restarts.
- **Tag a Zur in a prompt.** Type `@` and a Zur's name in a new chat or an open chat's message, and the chat joins that Zur's crew: the Zur is told and follows it like the rest of its crew (and is started if it was closed). A new chat works in the folder you picked, else in the Zur's. A file or folder with that exact name still counts as a file mention.
- **Pixel avatars for Zurs.** Pick each Zur's pixel avatar (10 characters, 8 colors) in its menu or settings; it sits small at the corner of the Zur's picture. When a prompt tags a Zur, its avatar slides onto the top edge of the prompt box, hops, and sits there until the tag goes.
- **Zur faces in the bar.** The Zurs button shows the pictures of the Zurs at work, or, when none is working, of the team leads (three at most, then +N).
- **Agent messages stream in.** A new answer in a chat appears from the top and fades into place instead of popping in; history you scroll back to stays still.

## 0.1.58

**December 10, 2026**

- **Each Zur in its own workspace.** A Zur starts in a workspace of its own (`zur-NAME`), one pane, and is found again by its chat, its pane or its tab, so messages, wake-ups and requests always reach the same Zur. Sending to a Zur from several places at once starts it only once. Zurs on Pi keep their chat between starts too.
- **Crew that outlive their Zur.** Closing a Zur no longer closes its crew: they keep working, rejoin the Zur when it starts again, and the Zur is told each time one of them finishes a turn. On every turn a Zur sees its crew, what it still needs from you and its skills.
- **Nothing gets lost.** A message for a Zur that is on a dialog or still starting waits and is typed once it's ready. Asking you the same thing twice keeps one request. `captain wake NAME add "in 30m" -- …` sets a one-time wake-up, and wake-ups missed while the Mac slept run once.
- **Safer typing.** A Zur's message is never typed into a shell left in its tab or into a pane that took its old id after Zurafa restarted. A Zur whose agent won't start is retried after ten minutes instead of opening a tab each minute.
- **Panes find the zurafa-orch Zurafa ships**, after any copy of your own.

## 0.1.57

**December 9, 2026**

- **Captains are called Zurs now, and have a face.** Give a Zur a picture (New Zur, or click its picture in the panel); it shows in the sidebar, on its crew's cards and beside its turns in the chat. Zurs can run on a remote workspace's host too.
- **A Zur's panel is its chat.** ⇧⌘U shows the Zur's own conversation with the full composer, and you answer its permission prompts right there, instead of a one-line field that opened another tab. What it needs from you sits on top, then its crew as cards with each agent's status and latest word: click one to see that agent beside the panel. Digest, wake-ups and rules are behind the info button.
- **One Zur, one tab.** Messaging a running Zur sometimes started a second copy of it in a new tab, and its requests to you failed with "this pane has no Zur". Fixed.
- **No tab switching.** A Zur starts in a tab behind the one you're in, and its chat shows in the panel.
- **No hidden trust prompt.** Claude Code's "trust this folder" question is answered ahead of time for a Zur's folder and for its crew's worktrees of a repository you already trust, so an agent no longer waits on it in a tab nobody looks at.
- **Security fixes** from the fourth audit: the server runs only the apps' own zurafa-orch commands for the iPhone and remote clients, gives up on a hung Tailscale lookup after 10 seconds, and a malformed Zur notification no longer crashes the app.
- **Pixel faces.** A Zur without a picture wears a pixel avatar picked from its name, the same one on the Mac and the iPhone.

## 0.1.53

**December 8, 2026**

- **Captains.** A Captain is an agent that leads a crew of other agents toward a goal you give it. It keeps its rules and plan in its own folder, rereads them every turn, writes a digest of where things stand, and only interrupts you when it needs a decision, an approval or access. Its requests appear in the Captains panel (⇧⌘U) and as notifications, and you can answer them from the Mac or your iPhone. Captains can wake up on a schedule, such as weekdays at 9:00 or every 2 hours. Start one with New Captain (⌥⇧⌘U), from scratch or from the chat you're in.
- **Pi's newest models in the picker.** The model menu reads Pi's list again after half a minute, so a new login or provider shows up without restarting Zurafa, and each model names its provider.
- **Remote tabs by Tailscale address.** A host saved as its 100.x address now uses its ts.net name for the HTTPS certificate.
- **One chat on every Zurafa.** The Mac, iPhone and Windows apps now share the same chat code, so fixes reach all three at once.

## 0.1.49 for Windows (preview 1)

**December 1, 2026**

- **First Windows preview.** A desktop app with workspaces, tabs, splits, agent status, SSH hosts and chats, for testing only. It is not code signed and does not update itself. See the [Windows guide](/docs/windows/).

## 0.1.49

**December 1, 2026**

- **Easier to follow while an agent works.** What the agent says stands out, and the commands and edits in between fold into one line, such as "Ran 5 commands · edited 2 files". Only the call running now is spelled out; click a line for the details.
- **Hermes conversations in chat.** A pane running Hermes now shows its messages, tool calls and answers, on this Mac and on your servers. Restart Hermes panes that were already open to see them.
- **Empty chats explain themselves.** When Zurafa can't read an agent's conversation, the chat says so and offers the terminal instead of showing a blank screen.
- **Chats on Linux hosts.** Finding a Claude Code, Codex or Pi transcript there no longer depends on file creation times, which the Linux build can't read.

## 0.1.48

**November 30, 2026**

- **Safer remote access.** The daemon limits open connections and terminals and drops callers that never finish a request. The Tailscale helper does the same for idle and slow connections.
- **Private files stay private.** Temporary files, pasted images, phone notification tokens and the daemon's socket can only be read by you from the moment they are created.
- **Hermes warns about unencrypted addresses.** Settings → Hermes tells you when your API key would travel over plain http.
- **Windows follow the theme.** A light theme gets light window glass and pane edges even when the appearance is set to dark, and the other way around.

## 0.1.47

**November 29, 2026**

- **Change the theme from your iPhone.** Pick any theme in the iPhone app's Settings or command palette (build 23 or newer): the Mac changes, and the phone follows.
- **Snappier typing.** Terminals draw new output right away instead of waiting for the next frame, and replies to the phone travel in fewer packets.

## 0.1.46

**November 27, 2026**

- **See every agent at a glance.** Hover the agent counters in the top bar to open the agent list right in the window; hover an agent to see its card beside the list.
- **Settings, reorganized.** The Settings sidebar is grouped like System Settings, with colored icons and a search field. General now shows the app version up top with a Check Now button.
- **Done dots clear once you've looked.** The blue dot on a tab's icon goes away after you visit the tab, and comes back only when an agent there finishes again.
- **Tighter text.** Chat, agent cards, the file tree and side panels use slightly smaller type.
- **Cleaner pane edges.** Panes draw a soft white rim, which also looks right on light themes.

## 0.1.45

**November 26, 2026**

- **A new look: Merino Dark and Merino Light.** Two new built-in themes (Settings → Themes). Panes now wash lightly over the window glass with softer corners, and in dark mode the pane you're working in lifts slightly above the rest.
- **Motion that feels right.** Opening, closing and zooming panes and showing or hiding the sidebar now use a quick spring with a slight overshoot. New panes grow in place, closed ones shrink away, and switching tabs or panes is instant.
- **Only the active pane blinks.** The cursor blinks only in the pane you're typing in; the others hold steady.
- **Choose the chat's animation color.** Set the color of an agent's working text, running dots and finish sparkle under Settings → Interface → Animations, or with `animation-color` in your config.
- **Tidier top bar.** Tab icons are a little smaller, and the file tree button is gone from the top bar (⌥⌘B still toggles it).

## 0.1.44

**November 20, 2026**

- **Smoother agent chats.** While an agent works, each new tool call or command glides into view instead of making the chat jump, and the agent's answer now sits in its own bubble, apart from the steps it took to get there. Same on the iPhone app.
- **Context and plan usage at a glance.** Under the chat's composer, two small bars show how full the agent's context is and how much of your plan's usage limit is spent.

## 0.1.43

**November 19, 2026**

- **Your personal agent, grown up (experimental).** The Hermes chat now keeps every conversation as a tab, takes images (paste, drop or attach), and lets you give your agent its own name and a pixel-art avatar in one of eight colors (Settings → Hermes).
- **Agent activity at a glance.** Your agent's avatar sits at the top right of the window and bobs while it works; click it to open the chat. When it finishes a task in a chat you aren't looking at, you get a notification, and a push on your iPhone when you're away.
- **Let your agent see and control Zurafa.** Turn it on in Settings → Hermes and paste the shown snippet into Hermes' config: it can then list and read panes, type into them, and open, split, focus, rename and close tabs over your Tailscale network. Off by default; the token gives full control of your terminals, so keep it private.

## 0.1.42

**November 16, 2026**

- **Hermes chat (experimental).** Connect your Hermes agent under Settings → Hermes (its API server's address and key), then open a chat with it beside your panes with ⇧⌘H. The Zurafa iPhone app can chat with it too, through your Mac.
- **Remote chats.** The chat of an agent on a remote host picks up where it left off after a dropped connection, and stops following when nobody looks at it.

## 0.1.41

**November 13, 2026**

- **Ghostty draws every terminal.** libghostty now runs and draws all terminal panes on the GPU, with input methods, clickable OSC 8 links, kitty images, ⌘A and selecting past the edge to scroll. The old engine and the `terminal-engine` setting are gone; a leftover `terminal-engine` line in config.zurafa is ignored.
- **Faster chats.** Switching to a long chat lays out only the messages on screen, because each message's height is measured once and kept. New messages scroll in smoothly, and a long chat opens with its newest turns and a "Show earlier messages" link.

## 0.1.40

**November 13, 2026**

- **Ghostty's terminal engine, as an option.** Turn it on under Settings → Terminal → Engine (or `terminal-engine = ghostty` in config.zurafa): terminals are then run by libghostty and drawn on the GPU. It supports input methods, clickable OSC 8 links, kitty images, ⌘A and selecting past the edge to scroll. The current engine stays the default.
- **Kitty keyboard protocol.** Programs that ask for it, such as Claude Code, Neovim and Helix, get every key with its modifiers, including key releases where they want them, in either engine. `zurafa key` sends keys the way such programs expect.
- **Fixes.** In a pane open on several devices, keys sent in kitty's encoding now also give the size to the device you type on, and only that device answers the program's terminal queries, so programs no longer get duplicate replies.

## 0.1.39

**November 13, 2026**

- **Chat feels native.** Switching a pane between terminal and chat (⌥⌘C) or coming back to its tab shows the chat at once instead of reloading it, long chats open in one go at the newest message, and the switch fades.
- **Zurafa's star in the chat.** While an agent works, the star turns and a shimmer runs over its clock; waiting on you, it wiggles; when the answer lands, it bursts back into the agent's logo. New messages and steps rise into place. Reduce Motion keeps it all still.
- **Notifications inside the window.** With Zurafa in front, an agent that finishes or needs you in another tab shows a card in the corner instead of a macOS banner. Click it to jump there, or approve and deny a permission prompt right from the card.
- **Remote chats show the whole conversation.** Agents on SSH hosts now show their tool calls and steps in the chat, not just their answers.
- **New Chat picks a session.** Choose which Zurafa session a new chat starts in; it opens in that session's current folder.
- **Snappier on busy agents.** Tab switches and split drags respond at once, and agent panes that update constantly cost much less.
- **Fixes.** Turning on a direct connection for a host that runs the Zurafa login server now tells you how to update it instead of failing.

## 0.1.38

**November 11, 2026**

- **Answer agents' questions in the chat.** When Claude Code asks you something, the chat shows its question with the options to pick (one, several, or your own answer) and answers it in the terminal for you.
- **See which files a turn changed.** Each turn lists the files the agent edited with lines added and removed; click one to open it in the preview.
- **Git status in the file tree.** Changed files show their state (modified, added, untracked, deleted, renamed, conflicted) and folders with changes inside get a dot. It updates while agents work.
- **Chat or terminal is a setting.** Settings → Integrations → Show agents as chat decides how agent panes open; ⌥⌘C still switches one pane.
- **Chats work out of the box.** Zurafa now ships the zurafa-orch helper that chats use, so there's nothing extra to install.
- **Fixes.** A new chat no longer shows another chat's conversation from the same folder, and slash commands like /memory and their output now show in the chat.

## 0.1.37

**November 11, 2026**

- **See what agents changed.** File edits in a chat show how many lines they add and remove; open one to see the diff in the file's syntax colors. Works for Claude Code, Codex and Pi, on Mac and iPhone.
- **Better code in chats.** Code blocks show their language, syntax colors and a copy button.
- **Paste images into a chat.** Paste or drop a screenshot or image and it shows as a thumbnail above your message; remove it with ×, or click it to open it in Preview.
- **Smoother chats.** Long conversations open and scroll faster, and new output no longer redraws the whole chat.
- **Panes animate.** Opening, closing and swapping panes now moves the others smoothly, and the terminal inside resizes only once.
- **Background textures.** Dither, ASCII, halftone, scanlines and haze effects for the background image, an opacity slider, and a choice of a solid or transparent focused pane (Settings → Appearance).
- **Fixes.** Switching tabs no longer shows another tab's chat, and the model menu is only as tall as its list.

## 0.1.36

**November 9, 2026**

- **Agent panes are chats.** A pane running Claude Code, Codex or Pi shows the conversation: your messages, the agent's work folded into "Claude worked for 1m 56s" (tap to see each step), and its answers. Switch a pane back to its terminal from the pane's menu.
- **The composer picks the model, reasoning effort and access.** Choose them per chat from the menus under the message; on a running Claude Code they change right away. **New Chat** (⇧⌘O) starts an agent in a folder you pick, with those settings.
- **Chats on iPhone too.** Agent panes open as a chat on the phone, with the same menus and New Chat in the pane's ••• menu.
- **File tree.** Show the focused pane's project beside your panes with ⌥⌘B; click a file to preview it, or right-click to insert its path in the pane.
- The iPhone's tab list counts the agents in each tab that need you, are working, or are done.
- One download for Apple silicon and Intel Macs.
- Chats need `zurafa-orch` in `~/.local/bin`.
- This update needs a server restart (**Restart Server to Finish Update…** in the menu bar); it closes open terminals, and their layout comes back afterwards.

## 0.1.35

**November 8, 2026**

- **The iPhone no longer flickers on a pane that is also open on the Mac.** When a program asked the terminal a question, the Mac and the iPhone both answered, and each answer took over the terminal's size, so it resized hundreds of times a second. Now only typing or focusing a pane takes it over.
- This update needs a server restart (**Restart Server to Finish Update…** in the menu bar); it closes open terminals, and their layout comes back afterwards.

## 0.1.34

**November 3, 2026**

- **Floating and hidden panes.** Float a pane over its tab with ⌥⌘F or the float button in its header; drag the header to move it and the bottom-right corner to resize it. Hide a pane with ⌃⌘H: it keeps running and is listed under its workspace in the sidebar, where a click brings it back. From the terminal: `zurafa float`, `zurafa hide` and `zurafa show`.
- **Let agents drive the app.** Turn on **Settings → Integrations → Allow agents to control Zurafa**, and agents can switch workspaces and tabs, focus or zoom a pane, open a preview, toggle the sidebar and change the font size with `zurafa actions` and `zurafa do` (also as MCP tools). It is off by default, and nothing an agent can do this way closes anything.
- **Mac and iPhone no longer fight over a terminal's size.** The device you type on or focus sizes the terminal; the other one shows it at that size instead of resizing it back.
- **Zurafa agents Live Activity on iPhone.** Working and blocked agents show on the Lock Screen and in the Dynamic Island, with an alert when one becomes blocked.
- The command palette moved to ⇧⌘P; ⌘K now changes session.
- Delete a workspace from its header on iPhone.
- Remote panes show the program running in them instead of a globe, and pi panes show the Pi icon.
- This update needs a server restart (**Restart Server to Finish Update…** in the menu bar); it closes open terminals, and their layout comes back afterwards.

## 0.1.33

**November 2, 2026**

- **Teach your coding agents Zurafa.** Turn on **Settings → Integrations → Integrate with available agents** (or run `zurafa skill setup`) to install a Zurafa skill for Claude Code, Codex, OpenCode and Pi, plus session hooks for Claude Code and Codex. Agents then know how to open tabs and splits, read and type into panes, and wait for other agents.
- **Cursor settings.** Settings → Terminal has a new Cursor section: shape (block, bar or underline), blink, and color. In config.zurafa they are `cursor-style`, `cursor-style-blink` and `cursor-color`.
- **Choose which way a tab's pane icons stack:** right, left, down or up, under Settings → Interface → Tabs, or `tab-icon-stack` in config.zurafa.
- The Settings window follows your theme's colors and its light or dark look.
- The selected tab's highlight slides from tab to tab, and tabs fade in and out as they open and close.
- Closing the selected tab now selects the tab before it, not the first tab.
- This update needs a server restart (**Restart Server to Finish Update…** in the menu bar); it closes open terminals, and their layout comes back afterwards.

## 0.1.32

**November 2, 2026**

- **Agent orchestration has moved out of Zurafa** into a separate project, zurafa-orch. `zurafa spawn`, `zurafa worktree`, `zurafa wait --children`, the notes typed into the agent that spawned a child, and closing spawned agents with their parent are gone from Zurafa, and so is the MCP `spawn` tool. Zurafa still shows agents started by an orchestrator under their parent's tab, and `send`, `read`, `wait`, `prompt` and status reporting work as before.
- Claude Code and Codex are no longer told about `zurafa spawn` at session start, and their built-in subagents are no longer turned away in a Zurafa pane. Run `zurafa setup claude` (and `zurafa setup codex`) once to drop the old hooks.
- This update needs a server restart (**Restart Server to Finish Update…** in the menu bar); it closes open terminals, and their layout comes back afterwards.

## 0.1.31

**November 1, 2026**

- **Zurafa now has its own Tailscale device**, as Rex does. Turn on **Settings → Server → Serve over Tailscale** and sign in once; Zurafa joins your tailnet as "<your Mac>-zurafa" and serves it over HTTPS with a Tailscale certificate. Your Mac's own Tailscale stays as it is, and **Sign Out** only signs out Zurafa's device. If you had "Allow connections from your devices" on, sign in once more after updating: the iPhone app now connects to the new address.
- **Settings → Server** is rebuilt: a **Remote Address** with Copy and a **Pair** QR code your iPhone's camera opens in the Zurafa app, **Limit access to your Tailscale account**, the device's **Tags**, and a **Preferred Hostname**.
- The menu bar shows the Zurafa giraffe while the server is running.
- Pasting a file copied in Finder into a terminal now pastes the file's path, not a picture of its Finder icon.
- Agent cards, the iPhone app and `zurafa` commands now agree on which status a pane shows.
- This update needs a server restart (**Restart Server to Finish Update…** in the menu bar); it closes open terminals, and their layout comes back afterwards.

## 0.1.30

**October 30, 2026**

- **Settings → Server → Stay reachable with the lid closed** keeps your Mac running when you close it on power, so your other devices can still reach Zurafa. On battery it sleeps as usual, and unplugging with the lid closed puts it to sleep. It asks for your password once.
- While connections from your devices are allowed, Zurafa keeps the Mac from idle sleep as long as a device is connected or an agent is working.
- Light mode now uses Zurafa's terminal colors and your theme's colors; before, they were ignored and terminals fell back to plain defaults.
- Groundwork for the Zurafa iPhone app: your Mac shares its appearance and theme with it, and sends it notifications when an agent finishes, fails or needs permission while you're away from the Mac.
- This update needs a server restart (**Restart Server to Finish Update…** in the menu bar); it closes open terminals, and their layout comes back afterwards.

## 0.1.29

**October 30, 2026**

- Zurafa has a new app icon: a giraffe peeking up from the bottom of an orange tile.

## 0.1.28

**October 30, 2026**

- After a server restart, your workspaces, tabs and splits come back, each pane in the folder it was in, and Claude Code and Codex sessions resume in their panes. Programs that were running don't come back, and commands aren't run again.
- Zurafa tells you when an update left its server on the old version: the menu bar item turns into circular arrows with **Restart Server to Finish Update…**, and `zurafa` explains the problem instead of failing with "unknown field". This update needs that one restart; it closes open terminals, and from now on their layout comes back afterwards.
- **Settings → Server** shows whether Zurafa's server is running and for how long, restarts it, and can let your other Tailscale devices connect to this Mac (your own Tailscale account only, port 7297).
- Zurafa stays in the menu bar after you close its last window. The menu bar item shows whether the server is running and has Check for Updates, Settings and Quit.
- `--help` prints help for every command; `zurafa tab new --help` used to open a tab. A `zurafa spawn` that fails removes the worktree it made, and a successful one says where its worktree is. `zurafa send` confirms where the text went, and agent answers longer than 1,200 characters end in `…`.
- Spawned agents finish with their final answer, which `zurafa wait` prints, and send their parent only questions, so the parent no longer gets each result twice.

## 0.1.27

**October 29, 2026**

- Agents started with `zurafa spawn` report back to the agent that started them. When a child is blocked, hits an error or exits, Zurafa types a short `<zurafa from="t7 review">` note into its parent, and children close with their parent unless started with `--outlive-parent`. Set `agent-notes = false` in `config.zurafa` to turn the notes off.
- `zurafa wait` prints the agent's final answer next to its status, and `--json` gives the pane, state, kind, message and turn. `wait --children any|all` waits on every agent a pane started, and `wait --next` skips a status left from an earlier turn. A freshly spawned agent counts as starting, so waiting on it no longer returns at once.
- `zurafa send --enter`, `key enter` and `prompt` now submit in Claude Code: the text goes in as a paste and Enter follows on its own. Put `--` before text that starts with `-`.
- `zurafa read -n N` returns the history of an idle full-screen agent like Claude Code, not just its visible screen.
- `zurafa spawn` passes options to the agent after `--`, as in `zurafa spawn claude "TASK" -- --model haiku`, and sets `ZURAFA_PARENT` so a child can report back with `zurafa send $ZURAFA_PARENT`.
- Claude Code's question prompts show as blocked, and a failed turn (a rate limit or an API error) shows as an error. Run `zurafa setup claude` again to add the new hooks.
- The agent summary shows finished agents with a green checkmark and waiting ones with a yellow icon.
- The background image has a Filter picker with Floyd-Steinberg, Atkinson, Bayer 8x8, PICO-8 and C64 dithers.

## 0.1.26

**October 29, 2026**

- Every tab and sidebar row shows its program as a colored badge with the tool's logo: Claude, Codex, Gemini, Pi, Emacs, Git, Kali, GitHub and Copilot, plus common tools like Node, Python, Neovim, Vim, Docker, Rust, Go, tmux and htop. Black logos switch to white in dark mode.
- Subagents that Claude Code and Codex start on their own show as rows in the agent's card, the tab mark and its hover list, with their last answer on hover. They go away once the agent quits.
- In a Zurafa pane, Claude Code and Codex are pointed to `zurafa spawn` for real work instead of their built-in subagents; read-only lookups still run inside the agent. Run `zurafa setup claude` or `zurafa setup codex` again to add the new hooks.
- Go to Directory opens as a small popup at the cursor, starting at `~/`. Tab completes, and at a shell prompt it runs `cd` in that pane instead of opening a new tab.

## 0.1.25

**October 29, 2026**

- Agents started with `zurafa spawn` open in the background and no longer crowd the tab bar. The tab that started them shows a purple mark with how many there are; hover it to see each agent's status and branch, and pick one to open its live terminal beside your tab. Click into it or press ⌘[ and ⌘] to type there without leaving your tab, and ↗ opens the agent's own tab.
- The sidebar card shows the purple mark too, and each agent's row shows its `-l` label and the worktree branch it works on.
- `zurafa setup codex` connects Codex: it adds the status hooks to Codex's `hooks.json`, and Settings has a button for it. Trust the hooks once in Codex's `/hooks`. Pi 1.1 and later report their status without any setup.
- Working tabs show the same spinner as the status bar, and tabs no longer repeat the program's name under its logo.
- ⌘B hides and shows the sidebar.
- A spawned agent's icon no longer follows the words in its task, so `pi "ask claude"` shows Pi.

## 0.1.24

**October 29, 2026**

- Zurafa has a Settings window (⌘,). Change the theme and every terminal color, fonts, pane spacing, window opacity, tabs and the sidebar, and manage your saved remote connections, all without editing the config file.
- Settings can start Zurafa when you log in, turn automatic updates on or off, install the command-line tool, and set up Claude Code's status hooks.
- Zurafa now uses the current macOS look on macOS 26 and later.
- When an agent starts other agents with `zurafa spawn`, the sidebar shows them together on one card under the agent that started them.
- `zurafa spawn claude "fix the login bug" --worktree fix-login` gives the agent its own git worktree, so agents in the same repository don't edit each other's files. `zurafa worktree add` and `zurafa worktree remove` manage them, and the MCP `spawn` tool takes a worktree too.

## 0.1.23

**October 29, 2026**

- `zurafa setup claude` connects Claude Code in one step: it adds the status hooks to your Claude settings, keeps your other settings, and saves a backup of the old file.
- When Claude Code asks for permission while you're looking elsewhere, its notification has Approve and Deny buttons. Zurafa only presses a key if the prompt is still waiting; otherwise it takes you to the pane.
- `zurafa spawn claude "fix the flaky test"` starts an agent with a task in a new tab, or beside the current pane with `--split`, and prints the new pane so you can `zurafa wait` on it.
- `zurafa panes` lists every pane with its tab, program, status, and directory.
- `zurafa mcp` lets agents drive Zurafa through MCP: start other agents, list panes, type into them, read them, and wait for them. Add it with `claude mcp add --scope user zurafa -- zurafa mcp`.

## 0.1.22

**October 28, 2026**

- Go to Directory (⌘⇧G) opens the highlighted folder when you press Return, instead of the partly typed path.
- Go to Directory now works in remote workspaces: it suggests folders from the remote machine and opens the new tab there. Suggestions need SSH key or agent login; you can always type a full path.

## 0.1.21

**October 28, 2026**

- Zurafa notifies you when an agent needs you, fails, or finishes while its pane is out of view. Click the notification to go straight to that pane.
- The Dock icon shows how many panes are waiting on you.
- Press ⌘J to jump to the next pane that needs you, across every workspace. When nothing is waiting, it cycles through finished panes.
- New CLI commands let agents drive other panes: `zurafa send`, `key`, `read`, `wait`, `prompt`, `events`, and `report`. Run `zurafa help` for details.

## 0.1.20

**October 28, 2026**

- Panes keep their content after Zurafa restarts or installs an update, instead of showing up blank until you resize them.
- An agent status indicator shows how many agents in the current workspace need attention, are working, or are done. It sits at the bottom of the vertical sidebar, or at the top right with horizontal tabs.
- The vertical sidebar can sit on the right: use "Move Sidebar to Right" in the command palette, or set `sidebar-position = right` in config.zurafa.
- Splitting a pane shares space evenly across every pane in that row or column.

## 0.1.19

**October 27, 2026**

- The vertical sidebar shows every workspace as a section, with its tabs listed underneath. Click any tab to jump straight to it, even in another workspace.
- Sidebar tabs are more compact, and the workspace switcher moved to the button at the bottom of the sidebar.
- Add Host lists VMs on your Mac's shared network (UTM, Tart, Apple Virtualization) next to tailnet machines. VM tabs get a VM icon, and Kali VMs show the Kali Linux logo.

## 0.1.18

**October 26, 2026**

- Direct connections over Tailscale: click the bolt button next to a saved Linux host to install a Zurafa service there. Its tabs then connect straight to the host over your tailnet, without SSH, and only your Tailscale account can get in.
- Tabs try HTTPS through Tailscale Serve first, then the tailnet port 7297, then SSH as before. A tab keeps its route when it reconnects.
- New login server for shared hosts: `sudo zurafa-daemon install-login-server` gives each Tailscale caller the local account `/etc/zurafa/accounts.jsonc` allows. Save a host as `root@host` to ask for root.
- Zurafa shows when an update is available, in the command picker and the bar.
- Terminal Emacs (Doom) shows its icons instead of `?`, and Emacs panes get the Doom icon.
- New guide with diagrams: [Direct over Tailscale](https://zurafa-website.vercel.app/docs/remote-access/).

## 0.1.17

**October 22, 2026**

- Delete saved remote hosts from the session picker with the trash button or ⌘⌫.
- New panes take keyboard focus reliably.
- Tabs show the working directory and fade long titles instead of cutting them off; the active tab uses clear glass.
- The sidebar toggle button is gone from the tab bar; ⌥⌘T still switches layouts.

## 0.1.16

**October 21, 2026**

- Fix: Add Remote Host now lists your Tailscale machines again. With the Tailscale app from tailscale.com or the App Store, the list stayed empty.

## 0.1.15

**October 21, 2026**

- Add Remote Host lists your online Linux and Mac Tailscale machines; pick one to save it and connect.
- Tailnet machines work even when "Use Tailscale DNS" is off: Zurafa falls back to their Tailscale IP.
- The SSH docs now explain remote sessions that survive dropped connections.

## 0.1.14

**October 21, 2026**

- Switch workspaces with ⇧⌘] (next) and ⇧⌘[ (previous).
- The top bar now lines up with the window buttons and is a little shorter.

## 0.1.13

**October 19, 2026**

- Remote shells keep running in a Zurafa daemon on the remote host, so they survive dropped connections and sleep.
- Theme picker: ⌘K › Change Theme… previews themes live as you move through the list. Includes your Ghostty themes, 14 bundled themes and Ghostty.app's.
- Cleaner top bar: lighter controls, a sidebar toggle and a command palette button.
- New split panes slide in from the side they open on.
- The command palette no longer shows a scrollbar.

## 0.1.12

**October 15, 2026**

- New app icon: Zurafa's rainbow-maned unicorn.

## 0.1.11

**October 15, 2026**

- HTML files open as live pages in the preview, so coding agents can show explanations you interact with: step-through animations, updating charts, Mermaid diagrams.
- Clicking an element on such a page can put a follow-up question in the agent's prompt, ready for you to edit and send. Nothing is submitted until you press Enter.
- Preview pages run offline: they cannot reach the network or navigate away, and can only read files in their own folder.

## 0.1.10

**October 15, 2026**

- Fixes a crash when opening a preview after updating to 0.1.9: the in-app update left out the math fonts the preview needs.

## 0.1.9

**October 15, 2026**

- Markdown and Org previews render LaTeX math: `$…$`, `\(…\)`, `$$…$$`, `\[…\]`, and `equation`/`align`/`gather` environments.
- Previews blend into the pane instead of sitting on a separate dark page, with a body size that fits the side pane.
- Each workspace keeps its own preview; switching workspaces no longer carries it along.

## 0.1.8

**October 15, 2026**

- `zurafa preview <file>` opens a file in the preview pane from the command line.
- ⌘-click opens bare file names like `README.md` in terminal output, not just paths.
- Emacs Org files (`.org`) preview as formatted documents.

## 0.1.7

**October 13, 2026**

- File previews render Markdown with headings, lists, tables, and highlighted code blocks.
- Code and text previews are syntax highlighted and scroll horizontally instead of wrapping.
- Previews of files in a git repository show a status badge (modified, untracked, …) with added and removed line counts.
- Fixes installing the `zurafa` command-line tool when macOS needs your password.

## 0.1.6

**October 13, 2026**

- New configuration file: press ⌘, to open `~/.config/config.zurafa` and set a theme, accent color, window opacity, pane spacing and more. Changes apply when you save.
- Imported Ghostty and configured themes now color the whole app, including the command palette and workspace picker.
- Vertical tabs take the full window height, with the new-tab button in the sidebar; panes reach the top edge.
- Tabs show stacked icons for every program open in their panes again.
- Redesigned workspace picker, with ⌘1–⌘9 to switch workspaces while it is open.
- Cleaner command palette with a solid background and a single tab-layout switch.
- ⇧⌘A now switches between light and dark in one press.

## 0.1.5

**October 13, 2026**

- Offers to install the `zurafa` command-line tool on first launch.
- Opens file previews from paths in terminal output.
- Tabs are simpler: a smaller icon, the title, and a close button.
- New panes fade in, and panes you are not using fade into the background.

## 0.1.4

**October 13, 2026**

- Fixes a bug introduced in 0.1.3 where the app would not launch: the bundled `zurafa` CLI binary was overwriting the app's own executable on case-insensitive filesystems, so opening Zurafa.app ran the CLI instead of the GUI. The CLI now ships at `Zurafa.app/Contents/Resources/zurafa`.

## 0.1.3

**October 13, 2026**

- Shows the Pi app icon in tab tiles when Pi is launched through Node or the pi-coding-agent package.
- Adds the early `zurafa` CLI to app bundles for daemon/session/pane automation.
- Documents the CLI and updates the IPC/build documentation for the bundled command-line tool.

## 0.1.2

**October 13, 2026**

- Adds image paste support: pasted clipboard images are saved as temporary PNG files and inserted as paths in the terminal.
- Shows branded agent icons in tabs and status badges when available.

## 0.1.1

**October 12, 2026**

- Adds Sparkle in-app updates.
- Ships as a signed and notarized DMG for first install.
- Refreshes the website download flow so new users get the current DMG.

## 0.1.0 beta 2

**October 12, 2026**

- Keyboard shortcuts for renaming a workspace (`⇧⌘E`), deleting a workspace (`⌥⇧⌘W`), and toggling the tab layout (`⌥⌘T`).
- The command picker and the docs list the new shortcuts.
- Terminal transparency stays inside Zurafa's own window, so panes no longer reveal the desktop or other Zurafa windows behind them.

## 0.1.0 beta 1

**October 11, 2026**

- The first public beta: a Rust backed terminal workspace with tabs, split panes, sessions, system SSH remote hosts, an event driven UI, Ghostty settings import, and an optional dithered background image.
- Built for Apple Silicon Macs on macOS 14 or newer.
