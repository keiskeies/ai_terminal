# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Read first

`AGENTS.md` holds the mandatory engineering rules **R1–R9**, each distilled from a real bug (async generation checks, resource ownership, multi-tab isolation, event dedup, terminal-state consistency, cross-platform shell, crypto, defensive coding, API contracts). Read it before editing `lib/`. This file covers commands and architecture; `AGENTS.md` covers what has historically broken.

## Commands

The Flutter project lives in **`ai_terminal/`**, not the repo root. Every `flutter` / `dart` command below runs from `ai_terminal/`.

```bash
flutter pub get
flutter gen-l10n
flutter run
```

`lib/l10n/app_localizations*.dart` (gitignored) are the only generated sources, produced from the ARB files by `flutter gen-l10n`. `flutter test` does **not** regenerate them: on a clean checkout run `flutter gen-l10n` before `flutter test --no-pub` / `flutter analyze --no-pub` (CI does this explicitly). `dart run build_runner build --delete-conflicting-outputs` is **a no-op here** (writes 0 outputs, ~20s): the project has no codegen builders — model serialization is hand-written JSON through `daos.dart`, storage is SQLite not Hive.

| Task | Command |
|---|---|
| Generate localization sources (clean checkout) | `flutter gen-l10n` |
| Analyze | `flutter analyze --no-pub` |
| All tests | `flutter test --no-pub` |
| One file | `flutter test --no-pub test/tool_contract_test.dart` |
| One test by name | `flutter test --no-pub test/knowledge_rules_test.dart --plain-name "分组规则只对该分组主机生效"` |
| Release builds | `./build_all.sh current` / `./build_all.sh [macos\|windows\|linux\|android\|ios\|web\|all]` |
| Terminal-state ratchet (CI gate) | `python3 tools/check_terminal_writes.py` (from repo root) |

**Real-SSH / real-LLM E2E tests skip by default.** They activate when their env vars are set:

```bash
E2E_SSH_HOST=... E2E_SSH_PORT=... E2E_SSH_USER=... E2E_SSH_PASSWORD=... flutter test --no-pub test/docker_e2e_test.dart
E2E_LLM_BASE_URL=... E2E_LLM_API_KEY=... E2E_LLM_MODEL=... flutter test --no-pub test/local_llm_e2e_test.dart
```

`test/support/e2e_ssh.dart` turns a connection failure into "credentials or network problem" — a failure there is not a code defect. Sudo variants take `E2E_SUDO_*`.

**Quality gate** (`.github/workflows/quality.yml`, on push/PR to `main`): `flutter analyze` → `flutter test` → `check_terminal_writes.py`. Release artifacts build on `v*` tags via `.github/workflows/build-release.yml` (Flutter pinned to 3.47.8).

## Architecture

### Runtime shape

AI assistant generates shell commands and executes them over SSH or a local PTY, then renders an "operation sheet" (conclusion → plan → commands/evidence → change ledger). Riverpod for state, GoRouter for routes, xterm.dart for the terminal, Dio for OpenAI-compatible APIs.

Dependency direction is one-way:

```
pages/terminal_page.dart  ──(ref.read/watch)──▶  providers/agent_provider.dart
                                                        │
                                     ┌──────────────────┴──────────────────┐
                                     ▼                                     ▼
                       services/agent_host_registry.dart          services/agent_engine.dart
                          (per-scope container)                  (one instance per scope)
```

`agent_engine.dart` never imports a provider. The largest obstacle to change is that `terminal_page.dart` performs a lot of business orchestration directly (40+ provider accesses).

### Scope isolation is the central invariant

`AgentHostRegistry` keys state/engine/executor/memory by **`scopeId` (terminal tab id)**, not `hostId` — one server can be open in several tabs. The recurring root cause of the project's worst bugs is implicit "who is current": `_currentTabId` (page), `_registry.activeScopeId` (provider), a cached `_engine`. A long-running task captures its scope at start; by the time it finishes the user may have switched tabs. Always address the **task's owning scope**, never the active one (R3).

### Engine layering: stateful core + stateless leaves

`agent_engine.dart` (~5k lines) is deliberately split into pure leaves — `react_parser.dart`, `prompt_builder.dart`, `history_policy.dart`, `event_store.dart`, `command_runner.dart` (five pre-execution guards), `tool_orchestrator.dart` (three pre-tool gates + arg normalization + hallucinated-alias routing). Each header records *why its state stayed behind*: moving a state machine out splits its `Completer` completion between two objects, so the cancel path completes only one side and the other await hangs forever (R1). **Follow the same rule when extracting: move judgement and formatting, keep lifecycle state in the engine.**

Terminal states funnel through `services/termination_guard.dart` — the only sanctioned place `AgentStatus.completed|failed|cancelled` may be written. `tools/check_terminal_writes.py` enforces this with baseline 0, so a bare write fails CI. Order inside the guard is an invariant (status → report → finish → flush → cleanup-in-`finally`); read the `_finishTask` comment before touching it.

### Action protocol: two paths, one parser

Both reach the same `ReActStep`:

- **ReAct text protocol** — Chinese protocol lines from the system prompt (`动作: execute|finish|ask|tool`, `命令:`, `工具:`, `参数:`, `计划:`, `回答:`), parsed by `ReActParser` / `utils/react_stream_parser.dart`. Colon handling accepts ASCII `:` and full-width `：`, taking the first.
- **Native function calling** — OpenAI-style `tools` schema; `onToolCalls` deltas feed the same dispatch, and fenced code in the thought body is *not* executed.

Any change to streaming text format, parser output, or this pipeline needs an **end-to-end test** (input shape → chunk concatenation → parse → expected `toolName`/`toolArgs`), not unit tests alone — see `test/react_parse_e2e_test.dart`. Historical failures were exactly cases where every unit passed and the assembled pipeline silently dropped the tool call (R9).

### Tools

`services/agent_tool.dart` defines ~27 built-in tools plus `AgentToolRegistry`, `ToolKind` (ledger membership derives from `kind`) and `ToolScope` (visibility). Access parameters only through the typed `ToolArgs` helpers — direct `args['key']` on a `Map<String, dynamic>` is banned because one caller forgetting a `List`/`String` coercion is silent corruption (R9).

### Persistence

SQLite, not Hive — storage moved to **SQLite3MultipleCiphers** with whole-DB encryption keyed by an OS master key. `core/db_init.dart` owns schema versioning/migrations; `services/daos.dart` holds the DAOs with **in-memory caches for synchronous read paths** (`HostsDao.cached`), which is why `main.dart`'s init order is load-bearing: `CredentialsStore.loadMasterKey()` → `DbInit.init()` → `DbInit.reloadCaches()` before anything reads synchronously. There is a known `core/db_init.dart ↔ services/daos.dart` cycle (logged as C2, deliberately not fixed). Comments still reference Hive in places — stale, ignore.

Credentials go to `flutter_secure_storage` (OS Keychain/Keystore) with an AES-encrypted DB fallback; the DB stores only endpoint/model metadata.

### Internationalization — three layers, don't mix them up

1. **ARB** (`lib/l10n/app_*.arb`, 14 locales, template `app_zh.arb`) for widget strings → `AppLocalizations`.
2. **`core/l10n_holder.dart` → `L10n.str`** global accessor for non-Widget code (services, parser, tests); falls back to a Chinese instance before setup so service-layer calls never throw.
3. **`core/ui_text.dart` → `UiText.t(zh, en)`** for strings living outside the widget layer: looks the `(zh, en)` pair up in the tracked `core/ui_text_index.dart` and returns the current locale, falling back to en then zh.

Key rule: `ut_ + sha1(zh + "\x1f" + en)[:10]`. **Never run `tools/i18n_arb_merge.py`** — its scan misses keys reachable only via generated `L10n.str.ut_*` getters and its merge deletes all `ut_*` first, which has destroyed ~234 keys in one run. Add entries incrementally to all 14 ARBs plus `ui_text_index.dart`, then `flutter gen-l10n`. An unindexed pair silently shows English in 12 of 14 locales.

### Shell wrappers are shell-specific

`services/command_executor.dart` holds the exit-marker wrapping in one place: POSIX `; echo "MARKER$?"` on a single line (splitting to two lines strands the `echo` in the tty input queue, and a later `/dev/tty` reader such as `sudo` eats it — the marker never appears); Windows PowerShell `;` + `$LASTEXITCODE` vs cmd `&` + `call echo MARKER%^errorlevel^%` (plain `%errorlevel%` expands during line parsing and returns the *previous* command's code). Marker matching must require digits after the marker, or it fires on the command's own echo. Multi-line commands (heredoc) must wrap with a newline. Local PTY and remote Windows SSH share this code — one branch point, not two.

### Known hotspots

`pages/terminal_page.dart` (~7.8k lines, ~35 per-tab parallel maps), `services/agent_engine.dart` (~5.1k), `services/agent_tool.dart` (~3.0k, judged acceptable), `providers/agent_provider.dart` (~2.3k). Treatment order is fixed and documented in `docs/terminal-architecture-refactor-design.md` and `docs/three-god-files-deep-dive.md`: unify state sources → close terminal-state paths → make tab addressing explicit. Extracting leaves before step one just copies the confusion into new modules. `docs/` holds the design record for each feature program.

## Conventions

- Dark theme first; comments and UI source strings in Chinese.
- `flutter_lints` defaults, no custom rule overrides.
- Every new localizable string must reach all 14 ARBs, not just zh/en.
- Prefer a whitelisted status check (`status == completed`) over a blacklist (`!isCancelled`) when gating side effects — new terminal states slip through blacklists (R5).

<!-- gitnexus:start -->
# GitNexus — Code Intelligence

This project is indexed by GitNexus as **ai_terminal** (10535 symbols, 28593 relationships, 420 execution flows).

> Index stale? Run `node .gitnexus/run.cjs analyze --index-only` from the project root — it auto-selects an available runner. No `.gitnexus/run.cjs` yet? Bootstrap with `npx`, `bunx`, or `pnpm dlx` — e.g. `bunx gitnexus@latest analyze` (npm 11 npx crash; #1939).

## Always Do

- **MUST run impact before editing.** Use `impact({target: "symbolName", direction: "upstream"})` or `node .gitnexus/run.cjs impact "symbolName" --direction upstream --repo .`; report callers, processes, and risk. Never substitute grep for graph analysis.
- **MUST analyze graph changes before committing.** Use `detect_changes({scope: "all"})` (MCP) or `node .gitnexus/run.cjs detect-changes --scope all --repo .` (CLI fallback). `partial: true` or `truncated: true` is not a clean check — a zero means unseen, not unaffected; re-run it. For regression review: `detect_changes({scope: "compare", base_ref: "main"})` or `node .gitnexus/run.cjs detect-changes --scope compare --base-ref "main" --repo .`.
- MUST warn on HIGH/CRITICAL `risk` pre-edit; never use `riskSharedAxes` to waive a HIGH/CRITICAL `risk` warning. Compare File/symbol: MCP File omits axes; Graph-RAG expands File.
- **MUST treat `risk: UNKNOWN` as unresolved, not as low.** An empty caller set is not evidence the symbol is unused — it can also mean the callers are not resolvable by the index (plain-object property access, dynamic dispatch, cross-language calls). `impact` pairs `UNKNOWN` with a `riskNote` saying so. Confirm with a text search before treating the symbol as safe to change or delete; do not proceed on the strength of a zero.
- **MUST use `query({search_query: "concept"})` for concepts/flows, `context({name: "symbolName"})` for a named symbol, or `impact` for blast radius, on read-only callers, dependencies, imports, or execution flow.** Graph first; text search only for empty/`UNKNOWN`/literals.
- For security review, `explain({target: "fileOrSymbol"})` lists taint findings (source→sink flows; needs `analyze --pdg`).

## Never Do

- NEVER edit a function, class, or method before MCP/CLI impact analysis.
- NEVER ignore HIGH or CRITICAL risk warnings from impact analysis, and never read `UNKNOWN` as an all-clear — it means the walk could not answer, which is the one verdict that requires confirming by other means.
- NEVER rename symbols with find-and-replace — use `rename` which understands the call graph.
- NEVER commit before MCP/CLI graph change analysis.

## Resources

| Resource | Use for |
| --- | --- |
| `gitnexus://repo/ai_terminal/context` | Codebase overview, check index freshness |
| `gitnexus://repo/ai_terminal/clusters` | All functional areas |
| `gitnexus://repo/ai_terminal/processes` | All execution flows |
| `gitnexus://repo/ai_terminal/process/{name}` | Step-by-step execution trace |

## CLI

| Task | Read this skill file |
| --- | --- |
| Understand architecture / "How does X work?" | `.claude/skills/gitnexus-exploring/SKILL.md` |
| Blast radius / "What breaks if I change X?" | `.claude/skills/gitnexus-impact-analysis/SKILL.md` |
| Trace bugs / "Why is X failing?" | `.claude/skills/gitnexus-debugging/SKILL.md` |
| Rename / extract / split / refactor | `.claude/skills/gitnexus-refactoring/SKILL.md` |
| Tools, resources, schema reference | `.claude/skills/gitnexus-guide/SKILL.md` |
| Index, status, clean, wiki CLI commands | `.claude/skills/gitnexus-cli/SKILL.md` |

<!-- gitnexus:end -->
