# Your personal agent

Zurafa can chat with your own Hermes Agent, the agent you keep running on a machine of yours, from a panel beside your panes on the Mac and from the iPhone app. You give it a name and a pixel-art avatar, it shows when it is working, and it notifies you when it answers. If you allow it, it can also see and control your Zurafa terminals. This is experimental.

On the Mac, the Zurafa daemon talks to Hermes' API server and keeps the key in your Keychain. The iPhone app goes through your Mac, or talks to Hermes itself once you [use it on the iPhone](#hermes-without-your-mac). Both list Hermes' own chats, so the phone sees the same chats as the Mac.

## Turn on Hermes' API server

Zurafa talks to the API server that `hermes gateway` runs. Turn it on in `~/.hermes/.env` on the machine that runs Hermes:

```
API_SERVER_ENABLED=true
API_SERVER_KEY=<a long random secret>
```

Then start the gateway:

```
hermes gateway
```

The API server listens on `http://127.0.0.1:8642`, which is also the URL Zurafa starts with. If Hermes runs on the same Mac as Zurafa, that is all you need.

## Hermes on another machine

`127.0.0.1` only reaches the machine itself. To use Hermes running on another computer, put its API server on your tailnet with Tailscale Serve. On the machine that runs Hermes:

```
tailscale serve --bg --https=8443 http://127.0.0.1:8642
```

Any free port works in place of `8443`. The Hermes URL is then `https://<machine>.<tailnet>.ts.net:<port>`, for example `https://hermes-box.example-tailnet.ts.net:8443`. Tailscale gives it a real HTTPS certificate, and only devices on your tailnet can reach it. The API key still guards it.

> Point Serve at the API server on port 8642, not at Hermes' web dashboard. The dashboard redirects to `/login`, and Zurafa then reports "Hermes answered with something other than JSON".

## Connect Zurafa

Open **Settings → Hermes** on the Mac:

1. **Server URL**: Hermes' API server, `http://127.0.0.1:8642` or your `https://….ts.net:<port>` address. It must start with `http://` or `https://`.
2. **API Key**: the `API_SERVER_KEY` from `~/.hermes/.env`.
3. Click **Connect**. Zurafa checks the key against Hermes and shows **Connected**, or what went wrong.

The key is saved in your login Keychain, as "Zurafa Hermes", and Zurafa never shows it again: the field then says **In the Keychain**. Type a new one and click **Connect** to replace it. The other settings stay in `~/Library/Application Support/Zurafa/hermes.json`, which only your user can read. A key that an older Zurafa kept in that file moves to the Keychain on the first start; if the Keychain refuses it, it stays in the file and Settings says why. Zurafa passes the key to `curl` on its standard input, never on a command line.

### Name and avatar

- **Name**: what Zurafa calls your agent, up to 40 characters. Empty means "Hermes". It is saved when you click **Connect**.
- **Avatar**: pick one of ten 12×12 pixel-art avatars (Robot, Cat, Fox, Ghost, Owl, Frog, Alien, Slime, Knight, Wizard) and one of eight colors (Red, Orange, Yellow, Green, Teal, Blue, Purple, Pink). A pick is saved at once, without **Connect**.

The name and avatar show in the chat's header, beside each answer, on the activity indicator and in notifications, on the Mac and on your iPhone.

## Chat on the Mac

Press `⇧⌘H` (**Hermes Chat**) to open the chat beside your panes, and again to close it (on Windows and Linux, `Ctrl+Shift+G`). Like a Zur's chat, its header shows your agent's avatar and name, whether it is ready, answering or unreachable, the [scheduled tasks](#scheduled-tasks) pill and **ⓘ**. Under the message field it says how Zurafa reaches Hermes, such as "Direct · my-server · Hermes 0.23.1". The sidebar lists the chats and Hermes' scheduled tasks; the sidebar button in the header hides it:

- **New Chat** starts a new chat.
- The chats are Hermes' own chats from its API server, newest first, also those started on your iPhone. Scheduled runs and chats that Hermes hides or archives are left out.
- A chat's title comes from Hermes, or from your first message until Hermes names it. A spinner shows on a chat while Hermes answers in it.
- Hover a chat and click its **×** to close it. Zurafa hides it, on the Mac and the iPhone, but the session stays in Hermes. Zurafa never deletes a Hermes session.

Hermes' answers stream in as it writes them, with the tools it runs and their results, like the [agent chats](/docs/chat/). You can't send another message in a chat until Hermes finishes answering there, but other chats stay free.

### Images

Attach images to a message in any of three ways: paste them into the message field, drop them on the panel, or click the **Attach Images** button. Thumbnails show above the message field until you send. Hermes takes PNG, JPEG, GIF and WebP images, up to 7 MB in all per message. Other files are refused. If a send fails, your text and images are put back.

## Chat on iPhone

The [iPhone app](/docs/iphone/) uses the same chats, through your Mac or [directly](#hermes-without-your-mac):

- On the sessions screen, the row with your agent's name and avatar at the top opens the chat. It shows while Hermes can be reached.
- In a terminal, the agent's button sits in the pane bar under **New Pane**. On a hardware keyboard, `⌘⇧H` opens the chat too.
- The chat opens like a Zur's, with your agent's status, the scheduled tasks pill and **ⓘ** at the top. The list button at the top right shows all chats: tap one to switch, **New Chat** to start one, or swipe a chat to close it.
- The paperclip attaches images from **Photo Library** or **Files**. The same image types and size limit apply.

### Hermes without your Mac

The iPhone app can talk to Hermes itself, over Tailscale, so the chat works while your Mac is off or asleep. Open **Settings → Hermes** in the app:

- **Use on This iPhone** takes Hermes' address and key from Zurafa on your Mac, once, while the app is connected to it. The Mac gives the key only to a device connected over Tailscale, never to a program on the Mac itself.
- Or type Hermes' address (`https://….ts.net:<port>`) and its `API_SERVER_KEY` under **Or Enter Them**.

The key goes into the iPhone's Keychain, for this iPhone only and never synced to iCloud. From then on the chat always goes directly to Hermes, and its title shows **Direct**. **Remove Key** goes back to using your Mac. The app talks only to `https` addresses on your tailnet, so Tailscale must be on.

When Hermes can't be reached, the chat says "Hermes isn't reachable. Is Tailscale on?" above the last messages the iPhone kept, and your draft stays in the message field. Nothing is sent later on its own.

Chats you close on the Mac are hidden on the iPhone too, and chats you close on the iPhone are hidden on the Mac, as long as the iPhone can reach your Mac. A chat closed on the iPhone while the Mac is off stays visible on the Mac.

While going directly, the iPhone notifies you only while the app is open, and Hermes still needs your Mac to see and control Zurafa.

### The Hermes start screen

With a key on the iPhone, the app checks your Mac and Hermes separately. When only Hermes answers, the app opens on Hermes' start screen: your agent's name, whether Hermes and the Mac can be reached, its scheduled tasks and its widgets, and a message field that starts a chat. Zurs, sessions and panes are left out until your Mac is back. When neither answers, the start screen shows what the iPhone kept, greyed out, with "Hermes isn't reachable. Is Tailscale on?".

The app waits about 10 seconds before it switches, and never leaves an open chat, sheet or message you are typing. When your Mac comes back, a banner offers **Open Zurafa**; the next start opens the usual app. Without a key on the iPhone, there is no start screen.

## Scheduled tasks

Hermes runs tasks on a schedule itself (its cron jobs). Zurafa shows them read only: the pill under Hermes' name says how many there are and when the next one runs. The list shows active and paused tasks, whether the last run worked, the schedule, and where the answer goes ("→ Telegram"). A task's page shows its prompt, its status and its recent runs; a run opens as a chat you can read. To add, change, pause or remove a task, ask Hermes in the chat.

Hermes doesn't say which task a run came from. Zurafa marks a run "probably from" a task only when its title holds the task's exact name and it started with the task's last run; a run whose title holds the exact name but that started at another time is listed under the task's "Earlier runs"; all other runs are listed as unassigned. In a run's chat, the answer's widget block isn't shown as raw text: the iPhone shows the widget it makes as a preview, the Mac and Windows fold its data under "Widget data".

## Widgets

A scheduled task can leave a card on the iPhone's start screen: it ends its answer with a `zurafa-widget` block. Ask Hermes for such a task in the chat; **ⓘ** shows an example to copy:

````
```zurafa-widget
{"v":1,"id":"mails","type":"list","title":"Mails today","items":[{"text":"Invoice due 5 Jan","state":"warn"}],"caption":"14 newsletters","tint":"orange","ask":"Show me the invoice","stale_after":"36h"}
```
````

- Types: `stat` (`value`, `caption`), `list` (up to 5 `items` with `text` and `state`), `note` (`text`, up to 280 characters) and `progress` (`value` from 0 to 1, `caption`). `state` is `ok`, `warn` or `error`; `tint` is one of the avatar colours.
- Only the last block of a scheduled run's last answer counts, never one in a chat. Text is plain and cut short; HTML, links and images are left out. At most 8 cards show.
- A new widget asks first: "Add to start screen?". Until you add it, nothing of it shows. An added widget is filled only by runs of the task you added it from: another task ending with the same id changes nothing. Remove a card from its menu.
- Tapping a card puts its `ask` text into the message field; you send it yourself.
- A card older than `stale_after` (36 hours unless it says) is marked stale.

## Live Activities

A scheduled task can also put a reminder or a departure on the iPhone's Lock Screen and in the Dynamic Island: it ends its answer with a `zurafa-live` block. **ⓘ** shows an example:

````
```zurafa-live
{"id":"dentist","type":"reminder","start_at":"2026-12-31T08:00:00+01:00","end_at":"2026-12-31T10:30:00+01:00","title":"Dentist","at":"2026-12-31T10:00:00+01:00","leave_at":"2026-12-31T09:45:00+01:00","place":"Dr. Lenz"}
```
````

- Types: `reminder` (`title`, `at`, optional `leave_at`, `place`, `note`; or up to 5 `items` with `text` and `at` for a day list) and `timetable` (`line`, `to`, `dep`, optional `delay_min`, `platform`, up to 4 `stops`, `change_at`). All times are ISO times. Without `start_at` it starts with the run, without `end_at` it ends 8 hours later (the most iOS keeps one).
- `card` lets Hermes design one from fixed parts: `title`, 1 to 3 `lines`, exactly one `value` (`countdown_to`, `progress` from 0 to 1 with a `label`, `steps` as `[done, total]`, or `number`), and optionally `symbol` (from a fixed list of generic SF Symbols), `tint` (one of the 8 widget colours), `badge` (up to 6 letters or digits, no emoji) and `island` (`lead`: `symbol` or `badge`, `trail`: `value` or `badge`). Anything else is dropped, never guessed; a block over 2 KB is refused. Example:

````
```zurafa-live
{"id":"newyear","type":"card","title":"Countdown 2027","symbol":"sparkles","tint":"pink","value":{"countdown_to":"2027-01-01T00:00:00+01:00"},"lines":["Chill the sparkling wine at 23:30"],"badge":"Fri","end_at":"2027-01-01T00:15:00+01:00"}
```
````
- The same rules as widgets: only the last block of a scheduled run's last answer, and a new id asks first, "Auf dem Sperrbildschirm zeigen, solange Zurafa offen ist?" (Live Activity texts are German). It is shown only for the task you allowed it from, and its header always reads "Hermes · " and that task's name, drawn by the app. A Live Activity whose id and task aren't allowed shows only "Hermes · nicht freigegeben", with nothing from the block. Allowed ones are listed under **ⓘ**; swipe one to remove it.
- The iPhone app starts the Live Activity while it is open, between `start_at` and `end_at`; it can't start one by itself while closed. The countdown runs on the iPhone and reads "in 13 Minuten"; clock times follow the iPhone's format. Erledigt and +10 Min. on a reminder change only the iPhone. A run's chat folds the block under "Daten der Live-Aktivität", like a widget's.

### Hermes sends its own

With the Hermes-Verbindung, a scheduled task sends its own notification or starts a Live Activity at the right time, with the app closed and without your Mac:

1. On iPhone, open **ⓘ** on the Hermes screen, then **Hermes-Verbindung kopieren**. It holds the relay's address and two handles, no Apple token: with a handle the relay sends only Hermes notifications and Hermes Live Activities, and the iPhone shows only what you allowed.
2. On Hermes' machine, put `scripts/zurafa-live-send` on the path and run `zurafa-live-send connect`, then paste. It keeps the connection in `~/.config/zurafa/hermes-connection` (0600), never in an environment variable or a prompt.
3. Ask Hermes for a scheduled task that runs `zurafa-live-send notify '{…}'` or `zurafa-live-send live '{…}'`.

- `notify` takes `{"id","task","kind","title","body"?,"reply"?,"snooze"?}`, with `kind` `reminder` (time-sensitive), `result` or `info` (quiet). The lock screen shows "Hermes · <task>", the title and the text, only for an id and task you allowed; a new one shows "Hermes · nicht freigegeben" and asks under **ⓘ** and on the start screen. Should the iPhone not get to check it in time, it reads "Neue Nachricht von Hermes · in Zurafa öffnen". Antworten writes your reply into a new Hermes chat (or keeps it as the Hermes draft if Hermes can't be reached), In 10 Min. erinnern and Erledigt act on the iPhone only.
- `live` takes a `zurafa-live` block plus its `task`, and optionally `"alert": {"title","body"}` for a sound. One its id and task don't allow ends at once and asks on the start screen.
- At most 10 an hour and 30 a day, in the script and in the relay. When a token changes, the app says "Verbindung neu kopieren"; the script then stops with the same words.

## Activity and notifications

Once an API key is saved, your agent's avatar sits in the Mac's top bar and in the iPhone's sessions and terminal toolbars. It bobs while Hermes is answering in any chat. Click it to open the chat Hermes is busy in, or the chat panel when it is idle.

When Hermes finishes in a chat you aren't looking at, Zurafa notifies you under your agent's name, with the chat's title and the start of the answer, or "Failed" if the run failed:

- **On the Mac**, the notification works like a pane's. Click it to open the panel on that chat.
- **On iPhone**, you see a banner while the app is open. When you haven't used your Mac for two minutes, a push notification reaches the phone too. Tap either to open that chat.

## Let your agent see and control Zurafa

Hermes can also use Zurafa's agent tools, the same ones [`zurafa mcp`](/docs/agents/#let-agents-drive-zurafa) gives agents in your panes. Zurafa serves them as an MCP endpoint that Hermes reaches over your tailnet, so this needs **Settings → Server → Serve over Tailscale** on.

1. In **Settings → Hermes**, turn on **Let Hermes see and control Zurafa** (it uses your agent's name).
2. **Endpoint** shows the address, `https://<your Zurafa address>/mcp`. Until Serve over Tailscale is on it says "Turn on Serve over Tailscale to get an address."
3. **Token** shows the bearer token. **New Token** makes a new one, and the old one stops working at once.
4. Copy the block under **Add to ~/.hermes/config.yaml** into Hermes' config:

```
mcp_servers:
  zurafa:
    url: "https://<your Zurafa address>/mcp"
    headers:
      Authorization: "Bearer <token>"
```

Hermes then has these tools:

| Tool | What it does |
| --- | --- |
| `list_panes` | Lists every pane in every session with its program, title, status and directory |
| `read` | Reads a pane's screen, or its last lines including scrollback |
| `send` | Types text into a pane, then presses Enter |
| `key` | Presses keys in a pane, such as Enter, Escape, arrows or Ctrl+C |
| `wait` | Waits until a pane stops working and returns its status and message |
| `prompt` | Sends a message to a pane's agent, waits for it to finish and returns the screen |
| `new_tab` | Opens a tab with a shell, optionally running a command |
| `split` | Splits a pane right or down, optionally running a command |
| `focus` | Selects a pane and switches to its tab, so you see it |
| `rename_tab` | Renames the tab that holds a pane |
| `close` | Closes a pane and ends its program. This can't be undone |
| `list_actions`, `do_action` | Use the app's own actions, only while **Settings → Integrations → Allow agents to control Zurafa** is on |

Hermes uses these tools without asking you each time.

> **The token is full control of your terminals.** Anyone on your tailnet who has it can read every pane, type any command into your shells, and open and close terminals, as your user on this Mac. The endpoint checks only the token, so **Limit access to your Tailscale account** does not stop someone who has it. Keep it out of shared files and chats, and click **New Token** if it leaks. Turn the switch off when you don't need it: while it is off, Zurafa refuses every request, token or not.

The switch and token are kept in `~/Library/Application Support/Zurafa/hermes-mcp.json`, readable only by your user. The switch is off until you turn it on.

## Limits

- The integration is experimental, and Hermes' API may change under it.
- Zurafa lists Hermes' API chats, those started in Zurafa and in other API clients, up to 1,000. Closing hides a chat; to delete it, use Hermes itself.
- One message at a time per chat. Hermes must finish, or fail, before the next.
- Images only, PNG, JPEG, GIF or WebP, up to 7 MB in all per message.
- The MCP endpoint is reachable only over your tailnet and only while Serve over Tailscale is on.

## Troubleshooting

### Cannot reach Hermes at …

Hermes' API server isn't answering at that URL. Check that `hermes gateway` is running and that `~/.hermes/.env` has `API_SERVER_ENABLED=true`. For Hermes on another machine, check that its Tailscale Serve entry still points at `http://127.0.0.1:8642` and that the URL includes the port.

### Hermes refused the API key

The key in Zurafa doesn't match `API_SERVER_KEY`. Type it again and click **Connect**.

### Hermes answered with something other than JSON

The URL reaches something other than the API server, most often Hermes' web dashboard. Point it at port 8642.

### Hermes is not connected. Set it up in Settings → Hermes.

No API key is saved yet. The avatar in the top bar also stays hidden until one is.

### Zurafa can't read Hermes' key from the Keychain

macOS didn't let this Zurafa read the key it saved, which can happen after an update. Open **Keychain Access**, find **Zurafa Hermes**, and on **Access Control** allow Zurafa. Or type the key again in **Settings → Hermes** and click **Connect**. The iPhone's **Settings → Hermes** shows the same message under **On Your Mac**.

### Hermes did not answer in time

Hermes took longer than 20 seconds to answer, or 5 seconds to accept the connection. Try **Connect** again once it has started.

### Hermes can't use Zurafa's tools

The endpoint answers "Zurafa control is off" while the switch is off, and "Wrong or missing bearer token" when the token in `config.yaml` is old or mistyped. After **New Token**, copy the config again.
