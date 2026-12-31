<p align="center">
  <img src="./docs/logo.png" width="112" height="112" alt="AI Terminal Logo" />
  <h1 align="center">AI Terminal</h1>
  <p align="center">
    <strong>Operate servers in natural language. AI runs the commands.</strong>
  </p>
  <p align="center">
    <a href="https://ai-terminal.keiskei.top">Website</a> ·
    <a href="https://github.com/keiskeies/ai_terminal/releases">Download</a> ·
    <a href="https://github.com/keiskeies/ai_terminal/issues">Issues</a>
  </p>
  <p align="center">
    <img src="https://img.shields.io/badge/version-1.5.11-orange?style=flat-square" alt="Version" />
    <img src="https://img.shields.io/badge/Flutter-3.47.8-02569B?style=flat-square&logo=flutter" alt="Flutter" />
    <img src="https://img.shields.io/badge/platforms-5-green?style=flat-square" alt="Platforms" />
    <img src="https://img.shields.io/badge/languages-14-blue?style=flat-square" alt="Languages" />
    <img src="https://img.shields.io/badge/license-MIT-blue?style=flat-square" alt="License" />
  </p>
</p>

**Language:**
[中文](./README_ZH.md) | **English** | [日本語](./README_JA.md) | [Deutsch](./README_DE.md) | [Français](./README_FR.md) | [Español](./README_ES.md) | [한국어](./README_KO.md) | [Русский](./README_RU.md) | [Português](./README_PT.md) | [Italiano](./README_IT.md)

**Navigate:**
[Highlights](#highlights) · [Screenshots](#screenshots-server-management--operations) · [Download](#download) · [Run from source](#run-from-source) · [Security model](#security-model) · [Star History](#star-history)

---

<p align="center">
  <img src="./docs/screenshots/session-dark-en.png" width="960" alt="AI agent session analysing disk usage on a Debian host" />
  <br />
  <sub>A real Agent session: analysing disk usage on a Debian host — evidence rows with command, duration and a status badge, SSH terminal and SFTP on the left, AI panel on the right; English UI / dark theme</sub>
</p>

<p align="center">
  <a href="https://github.com/keiskeies/ai_terminal/releases"><strong>Download v1.5.11</strong></a>
  ·
  <a href="https://ai-terminal.keiskei.top">Visit the website</a>
</p>

## Why AI Terminal

A chat assistant tells you what to run. AI Terminal runs it on your servers and leaves a traceable operation sheet behind.

| Chat-style assistant | AI Terminal |
|---|---|
| Hands you a command you may need to edit | Executes and verifies it over SSH or a local terminal |
| Loses context when the chat ends | Keeps plan, commands, exit codes, evidence, and conclusion layered together |
| Makes you re-describe the problem after a failure | Retries, reconnects, resumes the task, and offers targeted recovery |
| File changes by manual copy-paste | SFTP upload/download, atomic writes, byte-level patches, and rollback |
| Switching between machines by hand | Multi-host orchestration, batch execution, per-host result matrix |

## At a glance

`5 platforms` · `14 UI languages` · `22 AI providers` · `90+ preset models` · `27 built-in tools` · `8 slash commands` · `11 web search backends`

## New in 1.5.11

This release gives the interface a new material layer and status grammar — "industrial instrument": colour is a signal only (blue = happening now, green = done / online, amber = waiting on you, red = failed / blocked), cards are separated by hairlines instead of shadows, controls are square-cornered, and the event area sits on a 24px graph-paper grid. Type moves to bundled Inter and Roboto Mono, while the terminal keeps JetBrains Mono as an option. Capabilities and layout are unchanged; two bugs are fixed along the way — white SFTP editor fields under the dark theme, and the SFTP path-bar back arrow failing to leave edit mode.

- **Status grammar**: the `cBrand` series becomes run blue (focus / primary action / running) and a new NVIDIA-green accent covers done / online / brand marks; amber is reserved for waiting on a decision and red for failure or interception. A new `lib/widgets/instrument.dart` kit ships a 7-state `StatusBadge` (executed / running / waiting for confirmation / blocked / rolled back / connected / untested), `TickedProgressBar`, `GridBackground`, `InstrumentScrim`, plus field and switch materials
- **Material layer**: six surface steps (inset → canvas → s1 → s2 → s3 → s4, locked strictly ascending by `theme_surface_ladder_test`), 2–4px radii, `boxShadow: none` on cards with hairlines doing the layering and only floating layers carrying `shadowFloat`; all three dark secondary grays clear 4.5:1 on every surface
- **Fonts bundled offline**: Inter (400/500/600/700) for the UI, Roboto Mono for readouts / identifiers / table headers, MiSans as the CJK fallback; JetBrains Mono stays selectable in the terminal; both new families ship under SIL OFL 1.1 with the licence text bundled and registered in the app's licence list
- **Terminal workspace**: a 42px canvas top bar with a bottom line, mono 11.5px tabs with an s1 fill and a 2px run underline on the active tab; the connection dot of a running tab becomes a spinner, otherwise a green connected or red failed dot; the context menu is s3 with a strong outline and the floating shadow; the command palette (Ctrl+K) gets mono uppercase group titles, s4 selected rows with an accent icon and a scanline scrim
- **AI panel**: fixed 436px column on desktop (the old `aiPanelWidthV2` key is ignored; widths dragged in this version are stored under `aiPanelWidthV3`); evidence rows carry a 2px status slot and `$` prompt on the left, the conclusion card is s1 with a kicker, the execution plan is a checklist, user messages become a left tick bar plus a mono `YOU` label, and the event area gets the 24px grid; the send button is a 30×30 square in run blue with a 9×9 red square for stop; the bottom dock uses 14 on all four sides and the input 10 inside, starting as a single line
- **Drawers and pages**: drawers move to an s1 fill with a left line and no shadow, section tabs get a 2px blue bottom bar, selected list rows sit on s2 with a 2px blue bar on the left; ledger / audit / settings / hosts / runbooks / SFTP / monitor headers and readouts switch to mono, section titles to 19/700, host cards to s1 without shadows and a blue bar when selected
- **Two fixes**: the dark theme had been using the light `inputDecorationTheme`, which turned SFTP editor fields white — it now takes the canvas fill and focus / error outlines per theme; in the SFTP path bar, the back arrow and an empty submit both leave edit mode and return to the breadcrumb
- **Tests**: four new UI contract test files (dock gutters, AI panel width V3 key, dark input theme, SFTP path-bar back) and updated surface-ladder / terminal-theme / empty-state / layout tests; 3,353 passing and 34 skipped in total, `flutter analyze` with 0 errors and 0 warnings

## New in 1.5.10

This release takes the interface from usable to readable: AI answer prose moves up to 13px under one Markdown hierarchy, the three secondary gray tones clear 4.5:1 on every dark surface, the phone bottom stack gets a layering budget, empty sessions offer clickable examples, and the narrow metrics bar shows progress and context first with the rest behind "More metrics". Touch targets and keyboard focus are brought up to accessibility requirements too.

- **Prose that reads** — AI answer Markdown levels now go through a single `buildAgentMarkdownStyle` (body `fAgentBody` moves from 10px to 13px); the three dark-theme secondary gray tones clear 4.5:1 on every surface, with a light-theme screenshot review
- **A budget for the bottom stack** — the new pure `resolveBottomStack` rule keeps at most two persistent layers on a phone in portrait, folds them to one line, stops duplicate reporting, and moves the rest into a collapsible list; desktop layout is unchanged
- **An empty session you can act on** — the AI empty state offers three clickable example tasks (they fill the input, never send); the host list FAB is the real "Add host" action again, and the AI tip becomes a text link in the empty state
- **Metrics stop hiding sideways** — a narrow panel keeps rounds/steps and the context ring visible, tucks the rest behind a "More metrics" overlay at constant height, and falls back to the old scroll layout when very narrow
- **Focus you can see** — theme-button focus rings, drawer and top-bar actions, semantic hit regions and `ActivateIntent` make keyboard Tab visible
- **Phone touch targets** — top-bar actions, drawer icon boxes and SFTP header / path bar / rows all get a 40dp floor
- **Searchable settings, one icon set** — the full settings page gets the same search as the drawer (with an empty state); runbook emoji icons become Material icons with an old-value mapping; SFTP row time switches to full form by panel width; the unused `tab_bar_widget.dart` is gone
- **Tests** — 12 new UI contract tests and 3,270 passing in total, plus fixes to the fake SSH server's connect-time channel race, host-key trust in the sudo E2E test, and the demo sweep assertions

## New in 1.5.9

The change ledger becomes something you can actually read, audit and trust: every record now says what the command meant, what it touched, whether it can be rolled back and what happened when it was — with SQL-backed filtering, a per-host overview and a 90-day retention policy that exports before it deletes. The 14-language UI is realigned, and the phone build gets its rough edges filed off.

- **Records that explain themselves** — each change card carries a plain-language explanation, affected scope and rollback method computed from the command text (read-only records never wear a "not reversible" badge; uncertain verdicts say so). Filter by type/status/keyword, search with debounce, and load more in pages instead of hitting a silent 200-row ceiling
- **Rollback outcomes are written down** — the single `rolledBack` flag becomes a full status (success / failed / skipped / pending) with timestamp and error; task-level rollback reports each item's outcome back onto its record
- **Execution evidence and structure** — exit code, duration, a redacted truncated output excerpt, command source, structured targets and diff line counts are snapshotted at write time, with old rows still readable
- **Built for a large ledger** — the page opens on a per-host overview (record count, latest change, rollback failures, reversible count), drills into one host, and filters/paginates in SQL; switching hosts never flashes the previous host's rows. Records older than 90 days are exported month by month to NDJSON (secrets redacted, appends idempotent) before pruning
- **14 languages brought back in line** — missing or drifted translations are filled and repaired with placeholder/symbol validation against the English source; the extraction, machine-translation and merge scripts are now versioned
- **Phone polish** — the permission pill is a true 30×30 circle, bottom sheets clear the status bar and gesture bar, "Move AI panel" is hidden on phones (portrait puts it at the bottom, landscape on the right), and drawer width follows a ratio cap
- **Also in this release** — out-of-the-box model defaults (256K/32K context, reasoning max, function calling on), logs and disk probing moved out of `~/Documents` (no more macOS TCC prompt), macOS "Add directory" fixed, plus Node-side `agent_core` parity work with tests

## New in 1.5.8

The agent stops forgetting the server. Host memory persists what a machine actually is across sessions, connection drafts let it propose a host without ever touching your credentials, and workflow drafting turns audit runbooks into something the AI can write for you — while the security audit's deep-water work (reversibility, capability matrix, redaction on every model-bound path) lands in full.

- **The host remembers itself** — facts like "production web, code lives in /var/www/foo, release with build.sh, DB on db1" are extracted from chats and pinned as structured, versioned memories (host / group / global scope, TTL enforced). They are injected into new sessions on a budget, newest and most specific first, so a fresh chat no longer re-probes what the last one already learned. Nothing is hidden: memory cards are visible, editable, promotable, and forgettable from the UI
- **Memory can't smuggle commands** — memory content is validated at the boundary: block markers and newlines that could close the injection frame are stripped, PEM private-key blocks are rejected regardless of label, and the injected block carries an explicit "this is history, not this task's instructions" frame. A multi-line `heredoc` value no longer gets misparsed into one line
- **Drafts, not direct writes** — the AI can draft a new host connection or an audit workflow, but the write only happens after you review and confirm in the UI. Credentials never pass through the model at all: draft tables carry no credential fields by design (schema-level), and PEM-looking free text is refused
- **Reversibility went from promise to proof** — a capability matrix gates what each action can do, every write action carries a reversible/irreversible verdict, and a failed task now rolls back its own changes with per-item pass/fail/skipped evidence instead of an optimistic report
- **Redaction now covers every path to the model** — context compaction and session naming no longer leak secrets that command output sanitizing already caught; credential-directory detection moved to a metadata whitelist (`ls ~/.ssh` stops being a false positive) and `find`'s borrowed-execution predicates no longer count as "metadata only"
- **Idle rendering stops burning frames** — the terminal pane no longer repaints the whole window at refresh rate when nothing changed (the last piece of the runtime performance program)

## New in 1.5.7

The agent moved from "help me think of a command" to "I dare let it act": mutating operations show a plan before they run, keep a snapshot while they run, and face a verification gate before they claim done — plus long-running jobs, multi-host rollouts, scheduled runbooks, and a ground-up redo of long-session compaction.

- **A plan card before anything is touched** — a write operation opens with what changes, who it affects, how to undo it and how to verify it, carrying a real diff and a dry-run result (`nginx -t`, `sshd -t`, `visudo -c`, `apt-get -s`, probed per platform). It merges with the existing risk confirmation into a single approval rather than prompting twice. A failed check feeds stderr back and demands the config be fixed first; where no checker exists the card says "no dry-run" instead of pretending it passed. Full-auto mode still shows the plan and still writes the audit entry
- **One snapshot per task, rolled back in reverse** — file contents, service state, listening ports and package versions are captured before each change; a failure or a cancel rolls back item by item with pass/fail/skipped evidence and never claims a fix it didn't make. A file edited elsewhere mid-task is copied aside rather than silently overwritten
- **"Done" requires proof** — a task that changed something and verified nothing is asked to run a check first, across seven kinds (service, port, HTTP, config, logs, process, disk), each reporting expected against actual. It may proceed after two reminders, but the operation sheet then reads "not verified" instead of showing green
- **Host profiles** — services, ports, scheduled tasks, certificates and package versions persist as a baseline and survive a restart, so "a port appeared that shouldn't be there" and "what changed in the last 24 hours" have an answer on file
- **Long jobs stop running naked** — backups, builds and rsyncs can be started, polled, tail-logged and cancelled as a process group, with an honest exit code. A job keeps running on the remote through a disconnect and is still readable after reconnect
- **Multi-host rollouts gained batches and a canary** — one host goes first, each batch passes a health gate, and a failing batch stops everything behind it and rolls back only the hosts already touched
- **Inspection runs on a schedule** — runbooks execute on a cron or an interval, missed runs are caught up or skipped per policy, and results are stored and pushed to your notification webhook; mutating actions still default to asking first
- **Long-session compaction redone** — triggered at 80% of the model's context window with a 90% fuse. Constraints, changes, failures, plans and results are extracted deterministically from typed events by code while the model only merges progress, so nothing depends on the model remembering. A manual compaction really compacts
- **Phones stay portrait** — landscape asked the top bar, the AI panel and the terminal's column floor to rearrange simultaneously, and rotating scrambled all three. Orientation is now graded by device: phones lock to portrait, tablets and iPad keep landscape

## New in 1.5.6

Android gained a local terminal you can actually type into, and the SSH link stopped failing quietly: the login banner survives a narrower pane, pre-connect output reaches the screen even on a locked display, and idle connections are probed instead of assumed alive.

- **A local terminal on Android** — a bundled Termux userland (`bash` + `busybox`, loaded from `nativeLibraryDir`) runs on the system kernel alongside `/system/bin/sh`, so the device executes commands locally: no SSH, no root. The phone terminal was rebuilt around where a thumb actually reaches — six top-bar entries collapsed to three, long-press brings up copy/paste, quick keys keep sticky modifiers, and the local monitor panel reports only what an Android device can measure.
- **The login banner survives a narrow pane** — it is printed once, at the column count the shell really started with; drag a split pane narrower and that block is redrawn at the new width instead of shearing its right border onto the next line.
- **Pre-connect output stops vanishing** — the banner and MOTD arrive before anything is listening, and an output stream with no subscriber drops every byte. They are buffered and replayed now, so a screen-off frame stall cannot swallow the connect window; login chatter is normalized (cut at the first escape sequence, line endings unified, dangling prompt tail dropped) so the prompt appears exactly once.
- **Idle connections are probed, not assumed** — nothing watched the link between commands, which is precisely the window where a server reaps a session, silently: no FIN, so `onDone` never fires. A transport-level ping every 20s owns that gap, defers to any in-flight command, and declares the link dead only after consecutive misses.
- **The pool stopped killing live connections** — a 10-minute idle sweep disposed connections still held by open tabs; the tab kept painting, keystrokes went nowhere, and the disconnect never surfaced. Reaping is reference-counted now, and a reconnect inherits the measured viewport instead of falling back to 80×24.
- **Keyboard open/close stops rebuilding everything** — one animation used to fire dozens of resizes per tab (every SIGWINCH repaints the remote screen) and 509 page-level rebuilds. Resizes are coalesced into one beat and size reads are scoped: per-frame build time on a real device fell from 1838µs to 1072µs.
- **Copy on select** — terminal selections hit the clipboard on their own (switch it off in settings), and a selection inside a full-screen program survives scrolling; `vi` / `less` / `htop` used to drop it mid-scroll, leaving nothing to copy.

## New in 1.5.5

This release buries three classes of hazard in the command execution path — hangs, fake successes, and forged completion markers — and lands a full security-hardening pass: host key verification, command intent grading, and encrypted mobile databases.

- **Unclosed commands never reach the terminal** — a missing quote or heredoc terminator leaves the shell parked at PS2 waiting for input, so the completion marker never fires and the task stares down a timeout. A static shell-syntax precheck now rejects these before dispatch with a repair suggestion; two consecutive rejects of the same kind stop the task and ask for a human. Perpetually blocking commands (`tail -f`, `top`, vim) are intercepted the same way and answered with one-shot equivalents (`tail -n 50`, `ps aux`); three fully-blocked rounds hard-stop the task instead of burning AI turns.
- **Fake successes stop fooling the AI** — trailing `&` background jobs and modifying pipelines report the exit code of only the last segment, so the model used to receive a confident "success" observation for work that never ran. Those unreliable-exit-code commands are now intercepted with rewrite suggestions, while read-only query pipelines (`ps | head`) still pass through.
- **Completion markers can't be forged** — the exit-code marker now carries a per-execution random nonce, so text like `EXITCODE_1:0` appearing in command output (e.g. from grepping old logs) no longer reads as "command finished" and truncates the real output.
- **Ctrl+C stops misfiring** — after an interrupt the app waits 300ms before sending the follow-up newline, so an empty password never feeds sudo and a dangling continuation state can't swallow the next command.
- **Host key verification everywhere** — SSH/SFTP direct and jump-host connections confirm the fingerprint on first use (TOFU) and refuse to connect when it changes; known_hosts import and export included.
- **Command intent admits uncertainty** — safety grading gained an unknown verdict, local directory access became task-scoped authorization, and destructive operations confirm by severity.
- **Encrypted databases on mobile** — the Android/iOS local database moves fully behind SQLCipher with keys in Keystore/Keychain, rotation and migration support; `fetch_url` gained SSRF protection; a failed database init now shows a readable failure page instead of a white screen.

## New in 1.5.3

One agent task waits on dozens of commands, and the worst failure is not a command erroring out but the link going silent — the user just watches a spinner until something times out. 1.5.3 detects that in seconds and lets the task carry on, and makes the session list and the command cards say what they are actually doing.

- **Half-open disconnects surface in seconds** — when a NAT drops its mapping or a server loses power, no FIN/RST ever reaches the client and every previous check missed it: the keepalive wrote a fire-and-forget newline into the PTY (which cannot throw), while disconnects came only from the output stream's `onDone` (which never arrives half-open). An activity watchdog now owns the waiting period — only after output stays quiet past a threshold does it send a transport-level ping, with its own timeout and two consecutive failures before the link is declared dead — so a task closes honestly as disconnected instead of being dressed up as a timeout
- **Reconnect mid-task and keep going** — reconnecting is no longer refused outright while a task runs (that was the single entry point, so refusing once meant never retrying); it now swaps only the executor, leaving the task and the terminal view untouched, and the backoff window grows from 7s to 63s to cover a peer restart. On success the engine for that tab is told: the consecutive-failure budget relaxes and a one-shot "the new session lost its state" note lands in the conversation so a non-idempotent command is never blindly re-run
- **Connection settings stop lying** — the connection-timeout slider used to be stored and ignored, and now applies; sockets request TCP keepalive at connect time (best effort on Windows); initialization neutralizes `TMOUT`, so the 300s idle logout common in hardening baselines no longer kicks your shell out mid-task
- **Session titles become readable** — the placeholder takes the first 50 characters of the opening request instead of a hard 20, and the history list shows 60 across two lines; the AI names a session after its first completed turn but never overwrites a name you set (new `titleSource` gate, existing rows treated as user-named), and a session that errors on turn one and succeeds on turn two is named from the real answer rather than the error
- **Command cards know they are running** — while the engine ran a 25-second command the card still read "executable", because the running signal was never wired in. It now derives from the task `phase`, so the header shows "running" with a progress ring and elapsed time refreshing every second (`12s` / `3m05s`), measured from when execution actually starts rather than including the confirmation wait
- **One bundle id per platform** — the Android `applicationId` and the iOS/macOS `PRODUCT_BUNDLE_IDENTIFIER` move under one namespace with the `com.example` leftovers removed, and the Android/iOS display names match the other platforms, so an upgrade no longer leaves two apps installed side by side

## New in 1.5.2

Agent is the product, so 1.5.2 puts that claim under the microscope: the engine's god files are split into testable layers, every terminal-state write funnels through one guard, safety rules now understand Windows commands, and the whole UI follows one theme-token ladder in light and dark.

- **Engine architecture governance** — the single-file engine is split into pure, unit-tested layers: `ReActParser` (protocol parsing), `EventStore` (event dedup and id allocation), `HistoryPolicy` (conversation trimming), `PromptBuilder` (prompt assembly), `TerminationGuard` (all terminal-state writes), `CommandRunner` (preflight + execution), and `ToolOrchestrator` (the three tool gates). Same behavior, one test per unit, and the parser gets feature-tested against CI
- **Terminal-state consistency** — every path that ends a task now exits through `TerminationGuard`; the lazy-race that could flip a finished task back to "running" (U2/U4/U5/U6) is closed and hard-wired as a test baseline of zero
- **Safety guard understands Windows** — read-only mode no longer lets `Set-Content` / `Out-File` / `Remove-Item` through; write cmdlets, drive-letter redirection and CMD write verbs are graded warn, disk-level destruction is blocked, and `powershell -Command "…"` wrappers are unwrapped so grading hits the real command
- **UI theme-token unification** — ~200 legacy hard-coded colors across 24 files replaced with theme-aware tokens so light theme can meet contrast everywhere; dividers and input outlines follow one spec, radius/font sizes climb one ladder, and desktop controls gain hover/press states and pointer cursors

## New in 1.5.1

When a command failed, the observation handed back to the model was always "(no output)" — the real error sat in the executor's stdout while the observation read the always-empty stderr, so the AI could only guess and retry. 1.5.1 rebuilds that observation path and closes the execution, parsing and rendering boundary defects confirmed by the audit (F1-F3, H1-H2, M1-M5, P1-P2, D1, N1-N3).

- **Failure observations are real** — a failed command's observation now carries its actual output, exit code and failure category all the way to the model. Field-verified: running `foo --version` on a remote host produces an answer quoting `-bash: foo: command not found` with exit code 127, and the agent declines to guess an install
- **Sanitizing stops eating content** — residual escape sequences are only stripped when a real ESC byte is present and the pattern is tightened to ECMA-48 parameter form, so `[INFO]`, JSON arrays and timestamps survive; the trailing prompt now needs an exact full-line match, so the last content line is no longer shaved off. Colored output was re-checked with `cat -v` and `od -c` for intact escape bytes
- **Exit codes stop bleeding across commands** — the cmd wrapper reads a fresh `%errorlevel%` (the old form returned the previous command's stale 0), marker detection requires a numeric boundary so 137 is no longer truncated into 1, and SSH probes whether the remote is Windows and picks the matching wrapper
- **Half a response never executes** — an AI stream that stalls mid-flight is discarded and retried (at most twice per task), so a half-written heredoc never reaches the terminal. Analysis prose with no action declaration is likewise never extracted as commands, and file writes skip interactive-prompt detection so content containing `Password:` or `[Y/n]` lands verbatim
- **Old sessions become readable** — protocol text in event-less history now renders and exports structurally, while ordinary Markdown is no longer parsed into command cards with an execute button
- **Web search settings rebuilt** — the standalone page becomes an inline drawer; SearXNG accepts a self-hosted instance URL plus optional token, and result count, concurrency, timeout and HTTP proxy are configured per backend capability
- **Server monitor detail window** — network and disk metrics open a dedicated detail window with a table layout and virtual interfaces collapsed to one line; the hover overlay stays a quick glance and the panel pauses its polling while the window is open

## Earlier releases

The v1.5.0 internationalization release: all 188 `AgentUiText` members moved behind ARB keys in 14 languages, singular variants ("1 command" vs "3 commands") became separate keys selected on `n == 1`, MCP count interpolation moved to template keys, and the last two stale README screenshots were recaptured from a live run.

The v1.4.3 stability release: pure questions stopped being forced into command execution, follow-up questions stopped re-narrating the previous answer, 484 strings across 56 files moved behind the bilingual layer, the AI panel stopped overflowing when narrowed, and the assistant got a hand-drawn fox avatar.

The v1.4.2 field-report release for the agent capability program: fenced code samples stopped being typed into the PTY line by line, a late early-execution callback could no longer flip a finished task back to "running", `Continue? y` PTY echoes stopped coming back as commands, "don't run anything" stopped burning finish-gate retries, command-shaped knowledge queries stopped breaking the FTS5 match, and flattened and nested `{"args": {…}}` tool parameters both dispatch.

The v1.4.1 agent capability program: native Function Calling for commands and finish/ask, token-measured context compaction with a rolling whole-conversation summary, mid-task interjection, bridged interactive prompts with an opt-in auto-responder, plan tracking with a finish gate, observation-grade output truncation plus `sftp_file_read`, a `knowledge_search` tool, read-only pipelines, split panes with per-pane AI routing, and the rebuilt settings drawer.

Also includes the v1.4.0 runtime performance program: local message rebuilds instead of whole-page, batched terminal output, monitor slowdown during tasks, incremental streaming markdown, and background-serialized persistence.

## Highlights

### Agent Operation Sheet

Instead of stacking thinking, commands, and output into one long chat transcript, the Agent answer is layered:

- **Conclusion first**: the result, current state, changes, and recommended next steps — the answer body supports Markdown (headings, lists, code blocks, bold)
- **Answer controls**: a copy button under every answer; the whole conversation is one selection region, so a cross-paragraph drag works instead of selecting one block at a time
- **Layered by state**: plan, change ledger and next actions fold when a run ends; evidence and command output start collapsed; long user messages collapse to two lines with an explicit expand
- **Streamed thinking**: model `reasoning_content` appears in a collapsible thinking block, and the live ReAct thought streams while the task runs
- **Process timeline**: one row per thought, tool call, or terminal command with its status and duration; successful steps collapse to a single line while failures and multi-host results stay expanded
- **Execution plan**: model-declared steps, progress counts, and the active step
- **Process & evidence**: commands, output, duration, exit code, and failure category on demand
- **Change ledger**: file and command changes are traceable, auditable, and rollback-ready
- **Failure recovery**: targeted actions for permission, disconnect, and timeout failures
- **Multi-host matrix**: batch/broadcast operations show per-host status, duration, and output

### Goal Mode & Run Metrics

A one-shot command that stops when the turn ends is an assistant. Something that keeps pushing until the goal is met — and knows what it spent — is an operations tool.

- **`/goal <objective>`**: the objective is stored per session, and when a round finishes the next round starts on its own — until the goal is met, you end it, or a stop condition fires
- **Round budget**: 24 rounds by default, 256 at most. Auto-continuation cannot turn into an unbounded loop
- **It stops when it should**: you pressed stop, the task errored, a confirmation timed out with nobody to approve it, the terminal dropped, you switched sessions, or two rounds executed no commands at all — each parks the goal with the reason shown, and it never revives itself
- **Stoppable while it runs**: pause / edit / finish live on the goal banner at the top of the panel, because the input box is disabled during a task — a command-only exit would be no exit at all
- **Bottom run metrics**: rounds, steps, tokens, tok/s, and a context-usage ring. Real numbers when the provider returns `usage`; the moment any round had to be estimated, the total is prefixed with `≈`. Cache-hit rate is omitted entirely when the provider doesn't report `cached_tokens` — showing 0% for unknown would be a fake conclusion
- **8 slash commands**: `/new` `/compact` `/goal` `/plan` `/model` `/permission` `/export` `/help`. `/plan` produces a plan without executing anything: it sets read-only temporarily and restores *your* previous setting afterwards, not simply "off"
- **The Agent panel opens on the right by default**, and remembers the side you chose plus the width you dragged it to

### Servers & connections

- SSH remote terminal and local PTY terminal with a shared connection pool across tabs
- Server groups, search, quick connect, and one-click terminal or SFTP
- Live CPU, memory, disk, network, logon sessions, uptime, and process counts across multiple hosts
- Local monitoring works on Windows, macOS and Linux without an SSH server; Windows reads CIM through an encoded PowerShell command, so non-English system locales no longer return zeros or dashes
- Reconnect handling, disconnect notices, session persistence, and per-tab isolation

### Terminal workspace

The terminal is not only where you watch the Agent work — it is a full workspace:

- **Right-click, grouped by intent**: copy / paste (with a confirmation for multi-line text) / select all; copy the whole transcript or save it to a file; clear the buffer or scrollback; change or reset the font size
- **Act on a selection**: send it to the Agent as context, save it as a reusable snippet, or run it after an explicit confirmation
- **Context-aware actions**: a URL under the pointer offers open / copy link; a file path offers copy path and "ask the Agent"; remote sessions add SFTP (opening at the path's directory), change records, and the audit log
- Row targeting uses the terminal renderer's own hit-testing, so the menu refers to the line you right-clicked — a path containing the word "error" is not mistaken for an error

### File transfer & editing

- `sftp_upload` / `sftp_download`: upload and download files, including recursive directories
- `file_write` / `file_patch`: write files or apply string replacements without shell escaping
- Atomic transfer: uploads/downloads write to a temporary file before replacing, so failures never truncate the original
- Byte-level patches preserve BOM, CRLF, and non-UTF-8 bytes
- Plain-text `content` / `old` / `new` parameters avoid model-generated base64 errors for Chinese text
- The SFTP editor refuses oversized/non-UTF-8 files and restores the original on save failure

### Local file tools

The Agent can also read and write the computer this app runs on, not just your servers:

- 7 tools: `local_file_read` / `local_dir_list` / `local_file_search` to read, `local_file_write` / `local_file_patch` / `local_file_move` / `local_file_delete` to change
- **Off by default**: enable it under Settings → Agent → Local file access and authorize folders one by one; if the stored config cannot be read it falls back to disabled rather than open
- **Blacklist beats allowlist**: even inside an authorized folder, `~/.ssh`, `*.key`, `*.pem`, `.env` and similar credential files stay off limits; symlinks resolve against the deepest existing ancestor, so `..` and symlink escapes are rejected
- Reads need no confirmation; writes and deletions land in the change ledger and can be restored. `local_file_delete` moves files into the trash (`.ai_terminal_trash`, a reserved directory the Agent itself cannot touch); pass `hard: true` to skip the trash
- Every delete call requires an explicit "Run" click in the UI — cancelling or letting it time out changes nothing. Read-only mode blocks all write tools as well
- Available inside SSH sessions too: those edits touch this computer, and restoring them never goes through the remote host
- **Local commands**: inside an SSH session, `local_exec` runs commands on this computer (PowerShell on Windows, bash on macOS/Linux by default). Its `cwd` uses the same folder authorization and prompts when the folder is not yet listed; server commands keep using normal `execute`

### Operations toolbelt

- **Runbooks**: built-in inspection, security, deployment, and maintenance templates, plus custom runbooks
- **Change records & audit log**: operator, time, command, result, and exit code
- **Safe hours**: restrict when changes are allowed
- **Notification center**: task completion, anomalies, and security alerts
- **Multi-host orchestration**: run on one host, selected hosts, or a group of hosts

### AI

- Works with any OpenAI-compatible API; 22 built-in provider presets and 90+ preset models
- Per-model fallback, context window, max output, and Function Calling settings
- Web search with 11 selectable backends: Bing RSS, DuckDuckGo, SearXNG, Brave, Tavily, Serper.dev, Mojeek, Exa and Parallel, plus OpenAI and Anthropic grounded search; Bing RSS, DuckDuckGo and SearXNG need no key (SearXNG takes an optional token and a self-hosted URL)
- API keys stay in OS secure storage; no plaintext keys in logs or config files

### Experience & security

- **Instrument palette and status semantics**: dark and light sets; blue = happening now (focus, primary action, running), green = done / online / brand mark, amber = waiting on your decision, red = failed / blocked — every state carries an icon and a word as well, so colour is never the only signal
- **Surfaces and materials**: six base steps (inset / canvas / s1–s4) layered by hairlines, no shadows on cards and shadows only on floating layers, 2–4px radii; rigid text (readouts, identifiers, table headers) uses one mono face with tabular figures, and the event area sits on a 24px grid
- **Cleaner controls**: a 30×30 square send button (a red square while stopping), equal gutters on all four sides of the bottom dock, a fixed 436px AI column on desktop, and only the per-tab status dot in the top bar (a spinner while that tab runs)
- **Structured Agent log**: filter by level, tag, or current task; one line per event; copy the filtered view
- **Interface language coverage**: the Agent operation sheet, Web Search, MCP servers, Diagnostics, built-in runbooks, and the terminal context menu follow the interface language in all 14 locales
- **14 UI languages**: 简体中文, English, 日本語, 한국어, Deutsch, Français, Русский, Español, Português, العربية, Italiano, हिन्दी, ไทย, Tiếng Việt
- **5 platforms**: macOS, Linux, Windows, Android, iOS
- OS Keychain / Keystore credential storage, SafetyGuard command classification, and confirmation for risky operations

## Screenshots: server management & operations

| Analysis answer and tables | Server inventory |
|:---:|:---:|
| <img src="./docs/screenshots/analysis-dark-en.png" width="440" /> | <img src="./docs/screenshots/server-list-dark-en.png" width="440" /> |

| Agent session in progress | Terminal context menu |
|:---:|:---:|
| <img src="./docs/screenshots/server-audit-dark-en.png" width="440" /> | <img src="./docs/screenshots/terminal-context-menu-dark-en.png" width="440" /> |

| SFTP file manager | Activity log & audit |
|:---:|:---:|
| <img src="./docs/screenshots/sftp-dark-en.png" width="440" /> | <img src="./docs/screenshots/activity-log-dark-en.png" width="440" /> |

| Built-in runbooks | Settings drawer |
|:---:|:---:|
| <img src="./docs/screenshots/runbooks-dark-en.png" width="440" /> | <img src="./docs/screenshots/settings-overview-dark-en.png" width="440" /> |

| Appearance & themes | Command palette |
|:---:|:---:|
| <img src="./docs/screenshots/settings-dark-en.png" width="440" /> | <img src="./docs/screenshots/command-palette-dark-en.png" width="440" /> |

- **Analysis answer and tables**: the Agent breaks disk usage into a Markdown table with sizes (a level-by-level walk of the 93G `/home/cjm`), calls out "three identical 5.18G database copies", and explains the `/var/lib/docker` that `du` could not read for lack of permission; terminal and SFTP sit beside the panel.
- **Server inventory**: groups, search and a new-host button, with one-click terminal or SFTP; the hosts shown are a private demo environment (public addresses are pixelated).
- **Agent session in progress**: evidence rows show the command, duration and an "Executed" status badge, key points are quoted with a blue bar, and the green dot on the tab means connected; SFTP on the left is parked in the session's working directory (`checkpoints` / `jobs`).
- **Terminal context menu**: grouped by purpose — edit and export, font size, split panes, remote SFTP / audit / change-record entry points; square dark surface with the destructive `Clear scrollback` in red.
- **SFTP file manager**: a side panel next to the terminal — browse remote directories, upload/download, preview and edit; sizes and times use mono type; remote paths use POSIX separators on every client OS.
- **Activity log & audit**: each row records the command, time, host and safety verdict (`Allowed` green / `Not run` amber), with search and copy-with-output.
- **Built-in runbooks**: host inspection, service down, high CPU, memory and OOM, disk, slow query, and application release templates, run in one tap.
- **Settings drawer**: grouped cards for terminal, AI model, Agent, security and MCP servers; settings you changed are pinned on top under `CHANGED`, with a search field above.
- **Appearance & themes**: dark / light / system, eight terminal palettes (including the default Instrument palette) with a live prompt preview, and font size.
- **Command palette**: opened with `Ctrl+K`, lists runnable actions and navigation in groups; the selected row is s4 with an accent icon, and the footer shows the keys.

## Download

Get the latest build from [GitHub Releases](https://github.com/keiskeies/ai_terminal/releases):

| Platform | File |
|---|---|
| macOS | `AI_Terminal_v1.5.11_macOS.zip` |
| iOS | `AI_Terminal_v1.5.11_iOS.ipa` (unsigned) |
| Android | `AI_Terminal_v1.5.11_Android.apk` |
| Windows | `AI_Terminal_v1.5.11_Windows.zip` |
| Linux x64 | `AI_Terminal_v1.5.11_Linux_x64.tar.gz` |

If macOS reports that the developer cannot be verified:

```bash
xattr -cr "/Applications/AI Terminal.app"
```

The iOS IPA is unsigned and must be installed with your own signing method.

## Run from source

Requirements: Flutter 3.44+ (tested with 3.47.8 / Dart 3.13) and the platform build tools.

```bash
git clone https://github.com/keiskeies/ai_terminal.git
cd ai_terminal/ai_terminal

flutter pub get
flutter gen-l10n   # generates lib/l10n/app_localizations*.dart (gitignored; required on a clean checkout)
flutter run
```

Linux packages:

```bash
sudo apt-get install -y libgtk-3-dev libblkid-dev liblzma-dev ninja-build \
  libgcrypt20-dev libsecret-1-dev libjsoncpp-dev
```

Build release packages:

```bash
flutter build macos --release
flutter build windows --release
flutter build linux --release
flutter build apk --release
flutter build ios --release
```

## Configure AI models

1. Open **Settings → AI Model Config**
2. Add an endpoint and choose a provider or any OpenAI-compatible URL
3. Enter the API key, display name, and API URL; one endpoint can hold multiple models
4. Maintain the model catalog (context window, max output, reasoning tiers) or use "Fetch available models"
5. Back in the Agent input footer, tap the model capsule to pick a model and reasoning tier

There is no "default model": the model in use is whatever the footer picker selected, and the choice is remembered. Unspecified context window / max output default to 256K / 32K and can be overridden per model. API keys are stored in OS secure storage; the local database keeps only endpoint and model metadata.

## Security model

- **Credentials**: OS Keychain/Keystore plus an AES-encrypted database; no plaintext storage
- **Command classification**: SafetyGuard classifies commands as blocked / warn / info / safe; risky operations require confirmation
- **Local files**: off by default, and limited to folders you authorize one by one; the credential blacklist outranks the allowlist, `..` and symlink escapes are rejected, and the trash is a reserved directory the Agent can neither read nor delete
- **File safety**: backups before writes, rollback on failure, atomic transfers, uniqueness and concurrent-change checks for patches
- **Traceability**: commands, file changes, exit codes, and failure reasons are recorded in the change ledger and audit log
- **Boundary**: the AI is an execution assistant, not a privilege-escalation tool; keep least privilege, firewalls, and backups

## Architecture

```
Flutter (Dart)
├── Riverpod                 State management
├── GoRouter                 Routing
├── SQLite3MultipleCiphers   Encrypted local database
├── flutter_secure_storage   Credential storage
├── dartssh2                 SSH / SFTP
├── flutter_pty              Local PTY
├── xterm.dart               Terminal rendering
└── Dio                      OpenAI-compatible API
```

The repository root contains project docs; the Flutter app is in `ai_terminal/`.

## Tests

```bash
cd ai_terminal
flutter analyze
flutter test
```

Real SSH and real-LLM E2E tests are enabled through environment variables and do not run by default. Coverage includes:

- Operation-sheet parsing/rendering, plan counts, recovery, and rollback
- Whole-answer copy: report/thought/command formatting, duplicate-line suppression, and whole-block dedup
- Answer controls and selection: hover/press state, copied feedback, and the real ancestor widget chain
- Information hierarchy: plan auto-collapse, evidence expansion on failure, timeline tail and output-preview bounds, and collapsible user text
- Reasoning: `reasoning_content` extraction, throttled live-thought display, and protocol-label stripping
- Terminal context menu: intent mapping, multi-line paste guard, URL/path detection without error false positives, and menu sizing
- Windows monitor: encoded PowerShell command, CIM output parsing, and the monitor strip rendering real values
- Process timeline: the collapse window, failures expanded by default, tool calls never rendered twice, and end-to-end parsing of the `回答:` (answer) protocol block
- Goal auto-continuation: every row of the terminal-state matrix is asserted (cancel / failure / confirmation timeout / disconnect / switched session / budget exhausted / two rounds without progress / model declares completion), plus the three guards in front of queueing the next round
- Metric display rules: measured vs estimated `≈`, omitting an item instead of rendering missing data, divide-by-zero guard, context usage capped at 100%, and wrapping rather than overflowing in a narrow panel
- Slash-command parsing: command name separated from its argument, and subcommands disambiguated from natural language (`/etc/nginx 目录权限` still goes to the model as text)
- Agent panel persistence: a user who explicitly chose the bottom layout is not flipped by the new right-side default, dirty values fall back, and the ratio is clamped into the legal range
- Local file tools: folder allowlist, `..` and symlink escapes, credential blacklist, backup/trash/restore, and read-only gating
- Local commands: PowerShell misrouting detection, exit codes across four shells, folder authorization/denial/cancellation, and read-only/full-auto gating
- Tool contract: typed `ToolArgs` access, scope visibility, and ledger membership derived from `kind`
- SFTP upload/download, recursive directories, binary/large-file SHA-256
- file_write / file_patch with UTF-8, CRLF, BOM, non-UTF-8 bytes, and concurrent-change checks
- Local/remote file edits and real-model upload/download/edit flows

## Known limits

- macOS/iOS builds are not notarized/signed; iOS requires your own signing
- Token counts prefer the provider's `usage`; a call that doesn't return one falls back to a character estimate and the total is then shown with `≈`. Cache-hit rate needs `prompt_tokens_details.cached_tokens` and is simply hidden when the provider omits it
- Goal auto-continuation only runs while the goal's own session is in the foreground — switch away and the goal parks itself rather than acting on a machine you are not looking at
- No model is bundled; bring an OpenAI-compatible API key
- The Agent executes real commands; review confirmations and keep backups in production
- Once local file access is on, the Agent edits this computer (authorized folders only); trash copies never expire on their own — check the usage and empty it under Settings → Agent when you want the space back
- 14 languages carry the full string set, including the agent's own operation sheet; roughly a dozen strings per locale remain in English (product and protocol names, plus some of the newest web-search help text)
- Directory uploads use adaptive concurrency and can be cancelled; directory downloads are still sequential, and symbolic links are skipped by default
- The terminal context menu derives its line from the visible viewport, because xterm does not expose its scroll offset: while you are scrolled up, contextual link/path items may not match the line under the pointer. Those items only copy or open text — they never execute a command

## Star History

<a href="https://www.star-history.com/?repos=keiskeies%2Fai_terminal&type=date&legend=top-left">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=keiskeies/ai_terminal&type=date&theme=dark&legend=top-left&sealed_token=FyozRNo4egxPOTdwfQfIh_ItOuNI-LZtpst2jeS2Gij7eQM6E1dCuh5rEFqtt1tsTUl-Xd_dLxLB3EmT6sUa_1idF4fWaEt4sbKFPGffv_7NHI0x_IMAmogzraL-oGSWWLk9Uz3J1Zt9FOQP4i6fwNr1HlQKFadRU2OQvJlETxLesUzXwkg3xpd9wRia" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=keiskeies/ai_terminal&type=date&legend=top-left&sealed_token=FyozRNo4egxPOTdwfQfIh_ItOuNI-LZtpst2jeS2Gij7eQM6E1dCuh5rEFqtt1tsTUl-Xd_dLxLB3EmT6sUa_1idF4fWaEt4sbKFPGffv_7NHI0x_IMAmogzraL-oGSWWLk9Uz3J1Zt9FOQP4i6fwNr1HlQKFadRU2OQvJlETxLesUzXwkg3xpd9wRia" />
   <img alt="Star History Chart" src="https://api.star-history.com/chart?repos=keiskeies/ai_terminal&type=date&legend=top-left&sealed_token=FyozRNo4egxPOTdwfQfIh_ItOuNI-LZtpst2jeS2Gij7eQM6E1dCuh5rEFqtt1tsTUl-Xd_dLxLB3EmT6sUa_1idF4fWaEt4sbKFPGffv_7NHI0x_IMAmogzraL-oGSWWLk9Uz3J1Zt9FOQP4i6fwNr1HlQKFadRU2OQvJlETxLesUzXwkg3xpd9wRia" />
 </picture>
</a>

## Links

- [Website](https://ai-terminal.keiskei.top)
- [Releases](https://github.com/keiskeies/ai_terminal/releases)
- [Operation Sheet design doc](./docs/agent-operation-sheet-design.md)
- [Issue Tracker](https://github.com/keiskeies/ai_terminal/issues)

## License

[MIT License](./LICENSE)

---

<p align="center">
  If this project helps you, please consider giving it a star.
</p>
