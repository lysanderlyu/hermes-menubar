# HermesBar

Tiny macOS menu-bar chat widget for Hermes Agent. Native Swift/AppKit; no Electron.

## Demo

![Multi-session tabs: local chat, remote SSH tab, file preview](docs/screenshots/multi-session.gif)

*Multiple chats with per-tab state, scope badges (`L` local / blue `R` remote) and switchable tabs — the GIF cycles through a local chat, a remote SSH tab and a file-preview tab.*

**Local chat — Markdown, inline images, sent-image thumbnails, multi-line composer**

![Local chat with markdown and inline image](docs/screenshots/local-chat.png)

**Remote SSH tab — `Remote [<host>]` badge, remote image copied over SSH and rendered inline, remote file paths clickable to open in nvim on the host**

![Remote SSH tab](docs/screenshots/remote-session.png)

**File preview — `MEDIA:` / text-document preview card with syntax highlighting; file links open in nvim, images in the in-app preview**

![File preview card](docs/screenshots/file-preview.png)

**Menu-bar status — approvals, clarify, running/queued, unread done, stopped, error (combined across tabs with `·`)**

![HermesBar menu-bar states](docs/screenshots/menubar-status.png)

The status item aggregates every tab: `Approval` / `Clarify` while a tab waits for you, `Running`, `Running +N` (queued messages in the active tab) or `Running N` (multiple tabs replying), and `Done` / `Done N` / `Stopped` / `Error` for replies finished while the panel was hidden or inactive. Unread badges clear as soon as the tab is viewed; approval/clarify stay until answered. Remote-tab connectivity shows on the tab header instead: `Remote [<host>]`, `· offline`, or `· busy` (a turn still running on the host). Items render with the real `NSStatusItem` button; the sheet above is a reference chart of all states.

## Features

- Menu-bar icon defaults to a monochrome chat-bubbles template; right-click → `Choose Icon…` to pick any image, or `Reset Icon` to restore the default.
- Right-click → `Set Media Storage…` to choose where pasted media cache is stored, or `Reset Media Storage` to use the default Application Support folder.
- Restores the active input method when the panel opens.
- Usage line above the tab strip: DeepSeek account balance (from `~/.hermes/.env`'s `DEEPSEEK_API_KEY`) and today's call count / estimated cost from `~/.hermes/state.db`; refreshes every 30 s.
- Current conversation and session ID persist across app restarts; `Cmd+N` clears the saved session.
- Custom app icon (`AppIcon.icns`).
- Adjustable UI font size with `Cmd+=` / `Cmd+-` (persisted); header, buttons, status, transcript, slash list, and context menu all follow it.
- Slash-command completion: type `/` to see all CLI commands; filter by typing; use ↑/↓ and Enter/Tab or click to complete.
- User messages are right-aligned; Hermes replies are left-aligned with Markdown rendering.
- Global hotkey `Ctrl+Option+Space` from any app; `Esc` hides the panel.
- Text input, streaming replies, Markdown rendering (headings, lists, bold/italic, inline code, code blocks, links), and persistent session context (`--resume`).
- Attach files with the paperclip button; a single image is passed via `--image`.
- Right-click the menu-bar icon to quit.
- System notification when a reply finishes while the panel is not active; click it to open the panel.
- Menu-bar unread count for replies completed while the panel was hidden; cleared when the panel opens.
- Up/Down arrow keys walk the inputs sent in this tab when slash suggestions are not open (Ctrl+J/K and Ctrl+U/D scroll the conversation).
- Multiple messages can be queued while Hermes is replying; they run in order.
- While a turn is running, the left assistant area shows `Replying…`; the `Hermes` label appears once text arrives.
- Code blocks get syntax highlighting (keywords, strings, comments, numbers) for common languages; headings, inline code and links are colored.
- Replies reveal progressively instead of appearing all at once, even when the CLI returns the final text in one burst.
- Multiline input: `Shift+Enter` or `Option+Enter` inserts a newline; `Enter` sends.
- Multimedia input: attach arbitrary files; paste images/screenshots with `Cmd+V`; drag files onto the window; images are passed to Hermes as image inputs.
- Right-click menu → `Launch at Login` toggles auto-start.
- Default transport is the Hermes gateway API (`/v1/runs` + SSE) when `API_SERVER_KEY` is present in `~/.hermes/.env`; falls back to CLI if the gateway API is unreachable.
- Gateway mode surfaces dangerous-command requests as an approval prompt with clickable `1 Approve Once` / `2 Approve Session` / `3 Approve Always` / `4 Deny` buttons inside the active task-activity block when the panel is open (and as an approval sheet when hidden), resolving them through `/v1/runs/{id}/approval`. With the input focused, you can also press `1`–`4` directly or send a message containing just that number for a quick reply.
- When any tab is waiting for approval, the menu bar shows `Approval` (or `Approval N`) and the affected tab shows an orange `⚠` status at its tail.
- Right-click menu → `Use Gateway API (Approvals)` toggles transport; `Auto-approve Dangerous Commands` (CLI fallback only) passes `--yolo`.
- Single-instance guard; graceful shutdown kills the Hermes child process and cleans stale session locks; replies use a per-message render cache for long conversations.
- Queued messages and the current input draft survive app restarts; restored queued messages resume after launch.
- Shortcuts: `Cmd+K` clear transcript, `Cmd+N` compress current session (`/compress`), `Cmd+T` `L` new local chat, `Cmd+T` `R` `<1-9>` new tab on a saved SSH remote host, `Cmd+W` close tab, `Cmd+Shift+C` copy last reply; attachments are removed only by clicking the × on their chip.
- Remote tabs: the `+` button (or right-click menu → `New Remote Tab…`) adds an SSH host (alias from `~/.ssh/config` or `user@host`, key auth); hosts persist in `HermesBarRemoteHosts` and are numbered 1..9; adding a host runs an ssh probe (`import hermes_cli.gateway_client` on the remote venv) first and refuses to save unreachable hosts or hosts whose Hermes is too old. `Edit SSH Remote Hosts…` (tray right-click menu, `+` menu, or `Cmd+T` `R` `E`) opens an editable list: rename/change a host in place, `−` to remove a row, blank row or `＋ Add another host` to add hosts, order = `Cmd+T R 1..9` order; new or changed hosts are probed before saving and a single replaced entry renames open tabs to the new host. A remote tab runs `hermes_gateway_bridge.py` on that host (`~/.hermes/hermesbar/`, copied once over scp) against the host's own Hermes gateway, so sessions/memory/skills/slash/approvals all live there; the header shows a `Local` / `Remote [<host>]` badge left of the status text, every tab title carries an `L` / blue `R` scope letter, and tab tooltips repeat the scope; Tok/Cost labels are `—` (they live in the remote `state.db`). Clicking a text/code/directory path link in a remote tab opens it with `ssh -t <host> cd … \&\& nvim …` in kitty (Terminal fallback), not on the local disk.
- Remote media: in a remote tab, outgoing attachments are archived locally (media categories) and then copied to the host's `~/.hermes/hermesbar/incoming/`, and the prompt lists those host paths; the bubble tags them `local → remote [<host>]`. Hermes `MEDIA:` lines and Markdown images from a remote tab point at files on the SSH host; HermesBar copies them on first render over ssh into `<media dir>/remote/<host>/<hash>-<name>` and renders the cached copy (images preview in-app, text files show the preview card, missing files show a `🖼 name · remote [<host>]` link that opens on the host). Remote-origin items are tagged `remote [<host>]` and local ones `local`, and hovering an image shows its remote source path plus the local cached copy; nothing copied from a remote host ever lands in the local `images/`/`documents/` folders.
- Parallel chats: `Cmd+T` `L` / `Option+T` adds a new chat and `Cmd+W` closes the current tab (hides the panel when only one tab remains); (no tab-count limit — all tabs share the strip width equally and long names ellipsize; `Cmd+1` … `Cmd+9` reach the first nine and `Cmd+0` the tenth, `Ctrl+Tab` cycles all); top tabs (Ghostty-style, title from first message) show and switch chats; `Cmd+1` … `Cmd+9` jumps to that tab and `Cmd+0` to tab 10 (also `Ctrl+1` … `Ctrl+9`, `Ctrl+0`); `Ctrl+Shift+←/→` cycles chats; each chat keeps its own session, history, draft, pending attachments and queue, and runs continue in the background; all tabs, their histories, drafts, pending attachments and the selected tab are restored after an app restart. Double-click a tab or right-click it and choose `Rename Tab…` to give it a custom name; once named, the tab keeps that name instead of the automatic first-message title (clear the name to restore the automatic title). Each tab shows its state at the trailing edge: blue `●` running, green `✓` done, orange `■` stopped, red `!` failed.
- Images: sent image attachments show as thumbnails; Markdown `![alt](path-or-url)` and Hermes `MEDIA:/path` lines render inline; clicking exactly on an image opens an in-app preview (Esc closes). Non-image attachments and local file links are clickable and open with the default macOS app; text documents (`.txt`, `.md`, `.log`, code, etc.) show a compact 4-line preview on a tinted card inside the bubble, with syntax highlighting for recognized file types. Right-click any file attachment, media item or attachment chip to copy its absolute path or the file itself.
- Task activity: each assistant reply shows a compact live `Task activity` block with reasoning and tool/shell steps (command, result preview, duration, running/done/failed status); after the reply completes it collapses to a one-line summary, and clicking the block expands or collapses the full step-by-step process. Activity steps persist with the session.
- Each completed assistant reply shows its total elapsed time next to the `Hermes` label (for example `Hermes · Total 42.3s` or `Total 1m 12s`); saved with the session.
- Streaming updates only rebuild and replace the active assistant reply tail in the text storage; earlier messages, bubbles and content blocks stay untouched, so per-frame streaming cost does not scale with total conversation length.
- Cache policy: message render cache skips heavy messages (`text length + attachments*4000 > 12000`) and caps total cached weight at 80,000; image caches are bounded by `NSCache` (24MB / 12 items each), and local image source caching is skipped for messages over 2000 chars or with more than 2 attachments. Displayed local images are decoded as downsampled thumbnails (400px for attachments, 680px for markdown images).
- Image render budget: only the most recent 40 messages render inline images, capped at 8 images total and 4 per message (newest first); older or excess images render as compact clickable `🖼 filename` links. A 1-second memory monitor trims image/message caches above 185MB and switches to placeholder-only images above 195MB, restoring them below 165MB.
- While the panel is visible, a 0.25-second pasteboard monitor handles copied content even when HermesBar is not the focused app: copied files attach as file URLs, copied images save as `pasted-*.png` attachments, and copied plain text is appended directly to the composer input. Opening the panel snapshots the current pasteboard so pre-existing clipboard content is not attached, and HermesBar's own Copy actions are ignored.
- A manually renamed tab's title is sent as the conversation topic on every request (`instructions` for Gateway API, `HERMES_EPHEMERAL_SYSTEM_PROMPT` for CLI), so Hermes prioritizes skills and tools matching that tab topic (e.g. a tab named `notes` prioritizes notes/knowledge-base skills).
- Streaming text reveal is paced at the active display's refresh rate (`maximumFramesPerSecond`, e.g. 60Hz / 120Hz / 144Hz) with the reveal duration kept around 1.5s.
- `Ctrl+C` interrupts the current reply (queued messages continue).

## Requirements

- macOS 13+
- Xcode Command Line Tools (`xcode-select --install`)
- Hermes Agent installed with `~/.hermes/hermes-agent/.hermes/bin/hermes` (or `hermes` in `PATH`; override with `HERMES_BIN`)

## Install

```bash
git clone https://github.com/lysanderlyu/hermes-menubar.git
cd hermes-menubar
./install.sh
```

Or one command without cloning first:

```bash
curl -fsSL https://raw.githubusercontent.com/lysanderlyu/hermes-menubar/main/install.sh | bash
```

The app is installed to `/Applications/HermesBar.app` when that folder is writable, otherwise `~/Applications/HermesBar.app`, and launched. Re-run `./install.sh` to update.

## Usage

| Action | Shortcut |
|---|---|
| Show / hide panel | `Ctrl+Option+Space` |
| Hide panel | `Esc` |
| Send | `Enter` |
| Font size | `Cmd+=` / `Cmd+-` |
| New local session | `Cmd+T` `L` / `Option+T` |
| New remote tab (SSH host) | `Cmd+T` `R` `<1-9>` |
| Edit SSH remote hosts | `Cmd+T` `R` `E` (or tray menu `Edit SSH Remote Hosts…`) |
| Compress session | `Cmd+N` / `Ctrl+N` |
| Close tab | `Cmd+W` |
| Attach files | Paperclip button (or drag/drop, `Cmd+V`) |
| Remap shortcuts / preferences | Tray icon right-click → `Preferences…` |

## Notes

- Each message runs `hermes chat --format stream-json --source cli` and resumes the stored session ID.
- Non-interactive Hermes sessions may not have a TTY for approval prompts; avoid prompt-requiring dangerous commands or use Hermes normally for those.
- To start HermesBar at login, add `/Applications/HermesBar.app` in System Settings → General → Login Items (or create a LaunchAgent).
- All in-panel shortcuts and the global show/hide hotkey are remappable: right-click the menu-bar icon → `Preferences…`, click a shortcut and press the new keys (`Esc` cancels; only combos with ⌘/⌃/⌥ are accepted; `Reset All to Defaults` restores the built-in bindings). Overrides are stored in UserDefaults `HermesBarShortcuts` and apply immediately. Chord sub-keys (`L` / `R` / `E` / `1–9` after the chord leader), `Enter` / `Shift+Enter`, `Esc`, and the digit keys in approval/clarify prompts stay fixed.

## Uninstall

```bash
rm -rf /Applications/HermesBar.app
```
