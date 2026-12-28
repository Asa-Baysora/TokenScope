# CLAUDE.md

TokenScope is a macOS menu bar app (SwiftPM, SwiftUI `MenuBarExtra`) that meters
local LLM token usage — live, per call, per session, per day — for Claude Code
(native Anthropic or pointed at Ollama), Codex local sessions, any Ollama client
routed through its local proxy, and completed LM Studio LLM generations (via an
output-only `lms log stream --source model` telemetry feed — counts/stats only,
never retained prompt/reply text). It also tracks claude.ai plan limits,
observed Codex quota windows, experimental ChatGPT web limits, and Claude/OpenAI
service status.

**`docs/REFERENCE.md` is the complete, authoritative reference** — every subsystem,
rule, and constant, written so an AI can understand the app without reading source.
Read it before any non-trivial change. `docs/ARCHITECTURE.md` is a one-screen overview
that points there. The sections below are the terse always-loaded working checklist;
`REFERENCE.md` carries the full rationale for each item.

UI uses a fixed three-zone popup: aggregate-status header + adaptive pinned limit
rail, one fixed-height facet at a time, and bottom tabs (Usage / Activity / History /
Settings). Supporting provider/session/settings detail drills in within its facet;
legacy section visibility preferences are retained under Usage-chart settings.

## Build, verify, install

```sh
swift build -c release                       # compile
./build-app.sh                               # build TokenScope.app (bundle + icon)

# Pure regression suites (framework-free so CommandLineTools-only Macs work):
swiftc Sources/TokenScope/Models.swift Sources/TokenScope/LimitRailPresentation.swift Sources/TokenScope/EventReconciler.swift Sources/TokenScope/PerformanceAggregator.swift Sources/TokenScope/ProcessReaper.swift Sources/TokenScope/Fmt.swift Sources/TokenScope/PollSupport.swift Sources/TokenScope/LimitPace.swift Sources/TokenScope/UsageFacetLayout.swift tools/verify-models.swift -o /tmp/tokenscope-model-checks && /tmp/tokenscope-model-checks   # also rail pace text, facet height budget, Fmt.usd/share
swiftc Sources/TokenScope/Models.swift Sources/TokenScope/HTTPRequestScanner.swift Sources/TokenScope/HTTPIdentityEncodingRewriter.swift Sources/TokenScope/HTTPResponseFramer.swift Sources/TokenScope/ResponseScanner.swift tools/verify-protocols.swift -o /tmp/tokenscope-protocol-checks && /tmp/tokenscope-protocol-checks
swiftc Sources/TokenScope/Models.swift Sources/TokenScope/LMStudioEventParser.swift tools/verify-lmstudio.swift -o /tmp/tokenscope-lmstudio-checks && /tmp/tokenscope-lmstudio-checks
swiftc Sources/TokenScope/ClaudeProjectRoots.swift Sources/TokenScope/TranscriptWalk.swift tools/verify-claude-roots.swift -o /tmp/tokenscope-roots-checks && /tmp/tokenscope-roots-checks
swiftc Sources/TokenScope/Models.swift Sources/TokenScope/CodexHistory.swift tools/verify-codex.swift -o /tmp/tokenscope-codex-checks && /tmp/tokenscope-codex-checks
swiftc Sources/TokenScope/Models.swift Sources/TokenScope/EventReconciler.swift Sources/TokenScope/ClaudeTranscriptParser.swift Sources/TokenScope/ProjectResolver.swift Sources/TokenScope/TranscriptIO.swift Sources/TokenScope/HistoryFold.swift Sources/TokenScope/CodexHistory.swift tools/verify-transcript.swift -o /tmp/tokenscope-transcript-checks && /tmp/tokenscope-transcript-checks
swiftc Sources/TokenScope/Models.swift Sources/TokenScope/ClaudeTranscriptParser.swift Sources/TokenScope/ProjectResolver.swift Sources/TokenScope/Pricing.swift tools/verify-pricing.swift -o /tmp/tokenscope-pricing-checks && /tmp/tokenscope-pricing-checks   # list prices, TTL split, Haiku tier, unpriced cases
swiftc Sources/TokenScope/Models.swift Sources/TokenScope/CodexHistory.swift Sources/TokenScope/HistoryFold.swift tools/verify-window.swift -o /tmp/tokenscope-window-checks && /tmp/tokenscope-window-checks
swiftc Sources/TokenScope/{Models,Fmt,PollSupport,TranscriptIO,HistoryFold,CodexHistory,EventReconciler,UsageStore,ResponseScanner,HTTPResponseFramer,HTTPRequestScanner,HTTPIdentityEncodingRewriter,TranscriptWatcher,TranscriptWalk,ClaudeProjectRoots,ClaudeTranscriptParser,ProjectResolver,Pricing,UsageBreakdown,UsageStoreInsights}.swift tools/verify-store.swift -o /tmp/tokenscope-store-checks && /tmp/tokenscope-store-checks   # real UsageStore on a scratch TOKENSCOPE_SUPPORT_DIR
swiftc Sources/TokenScope/PollSupport.swift tools/verify-lightness.swift -o /tmp/tokenscope-lightness-checks && /tmp/tokenscope-lightness-checks   # backoff, publish-on-change, today binary search, log rotation
# read-only corpus sanity: /tmp/tokenscope-transcript-checks --corpus ~/.claude/projects/<project-dir>

# VERIFY UI BEFORE INSTALLING — render the menu with real data:
.build/release/TokenScope --snapshot /tmp/menu.png
SNAPSHOT_PERIOD=month SNAPSHOT_HIDE_WEEKENDS=1 .build/release/TokenScope --snapshot /tmp/menu-28d.png
# SNAPSHOT_PERIOD=today|week|month, SNAPSHOT_HIDE_WEEKENDS=0|1, SNAPSHOT_BAR_STYLE=stacked|grouped, SNAPSHOT_INCLUDE_CACHE=0|1, SNAPSHOT_CHART_MODE=bar|line
# SNAPSHOT_TAB=usage|now|history|settings, SNAPSHOT_LIMITS=all|three|two|one|none|stale
# SNAPSHOT_DETAIL=providers|sessions|projects (Usage drill-ins), SNAPSHOT_PANEL=connections|menuBar|colors|chart|notifications (Settings panels)
# SNAPSHOT_PACE=1 (rail pace fixture), SNAPSHOT_SCROLL=<pt> (see below the fold), SNAPSHOT_TIMING=1 (view render ms)
# Switches write the bare binary's `TokenScope` defaults and PERSIST between runs: set every switch explicitly in a render script.

# Full redesign checkpoint (requires a complete Xcode toolchain):
./scripts/verify-redesign.sh
# Command Line Tools only (parsing and non-UI regressions; no app/snapshots):
CLI_ONLY=1 ./scripts/verify-redesign.sh

# install (the login item points at /Applications — ALWAYS re-ditto after rebuild):
pkill -x TokenScope; ./build-app.sh
rm -rf /Applications/TokenScope.app && ditto TokenScope.app /Applications/TokenScope.app
open /Applications/TokenScope.app
```

Never ship a UI change without looking at a snapshot first. In snapshots,
AppKit-backed controls (segmented `Picker`, checkbox `Toggle`, `ScrollView`,
`ProgressView`) render as placeholders or not at all — that's an `ImageRenderer`
limitation, not a bug. The snapshot renders the scroll content inline for this
reason (`MenuView(snapshotInline: true)`).

## Hard-won gotchas — do not regress these

- **MenuBarExtra windows size to the view's IDEAL height.** A `ScrollView`'s
  ideal height is ~0, so it MUST get a fixed `.frame(height:)`. Using only
  `maxHeight` collapses the entire middle of the menu invisibly (this shipped
  broken for several rounds before being caught).
- **The events window is whole days.** `UsageStore.eventsCutoff` is
  startOfDay(now) − **28** days (`HistoryFold.retentionDays`; Claude Code deletes
  transcripts by mtime at ~30 days, so a live day must never outlive its files).
  A calendar day is either entirely live (in `events`) or entirely frozen (in
  `history`) — `trim()`/`fold()`/backfill all rely on this; don't reintroduce a
  rolling timestamp cutoff. Window/fold/journal logic is pure in `HistoryFold.swift`
  (checks: `tools/verify-window.swift`; the real store: `tools/verify-store.swift`). The
  whole-day age-out advances the watermarks to the cutoff; the 150k overflow fold folds
  the oldest WHOLE day and advances them to that day's end. The watermark is
  authoritative: both ingest paths drop transcript events below it (`isFolded`), and
  dropped dedup keys WOULD be re-appended without that. A fold into an existing
  day+provider bucket merges by max, not sum. Journaled local events that aged out while
  closed are folded at load (LM Studio) or held until the transcript backfill supplies
  their Ollama twins (proxy/Desktop), then folded, then the journal is compacted.
  **Claude watermarks are PER ROOT** (`rootCompleteThrough`, schema 3): a shared one made
  Cowork (older mtimes) start at EOF and lose 78 days. Backfill merges ADDITIVELY across
  roots (`HistoryFold.mergeAdditive`); max-merge (`mergeByMax`) is only for re-folding the
  same records. History/journal writes are deterministic (sorted keys, stable sort, skipped
  when unchanged). Snapshot waits on `store.replayComplete`, not a fixed sleep.
  `TOKENSCOPE_SUPPORT_DIR` redirects the support dir and the log (testing).
  `events` must stay sorted: an in-place dedup replacement keeps the first-seen timestamp.
- **Double-count prevention.** A Claude Code call routed through the proxy is
  seen twice (proxy + transcript). Live: ±90s output-token match marks the proxy
  copy `shadowed`. Startup: `replayFinished` re-reconciles persisted proxy
  events; shadow decisions on journaled events are persisted (tombstone lines) so a
  restart cannot resurrect them. Totals exclude shadowed events; don't count them anywhere else.
- **Claude transcript accuracy** (`ClaudeTranscriptParser.swift`). A message with no
  `stop_reason` (6 of 17,105) keeps the `message_start` output snapshot (1–10 tokens) on
  every line; for every provider such a line is `.estimated` + `.running`, and a finalized
  line outranks it in `EventReconciler` before token sums. `thinking_tokens` →
  `reasoningTokens` (subset of output). `projectName` comes from `ProjectResolver`. One content block per line: chars are
  accumulated per `message.id:requestId`, output = max(observed, ceil(chars/4)),
  `tokenAccuracy = .estimated`; a finalized line is `.exact` and always beats it in
  `EventReconciler`. `usage.iterations[]` entries with type ≠ "message" (advisor
  calls) are a separate model's tokens → extra events `"<key>:iter<i>"`, model
  suffixed " (advisor)". Missing `timestamp` → previous line's in that file, else
  file mtime, never `Date()` (same rule in the Codex watcher). Carry-forward updates from
  any decoded line with a timestamp; estimated output is capped at 128k and measured in
  UTF-8 bytes. Cowork transcripts sit under hidden `.claude/` dirs: the enumerator
  descends into them for the Cowork root only.
- **Transcript dedup** is `message.id:requestId`; `EventReconciler` keeps the
  strongest observation so a final rewrite upgrades a partial/zero record and a
  later stale replay cannot downgrade it.
- **Codex accounting.** `fold()` must advance the Codex watermark too (else the next
  backfill doubles folded days); backfill guards are per provider. Codex
  `cached_input_tokens` ⊂ `input_tokens` → store input − cached. Dedup keys are
  `rollout stem + timestamp + totals`, never file path (sessions/ ↔ archived_sessions/
  moves); skip a `token_count` identical to the previous total. `daily-history.json`
  `schema` < 2 triggers a one-time Codex strip + rebuild. Rules in `CodexHistory.swift`.
- **Byte-level pre-filters** in `TranscriptWatcher.parse` (`"assistant"`,
  `"type":"summary"`, `"type":"user"` markers) keep the 30-day replay fast.
  Don't JSON-decode every line. They are SIMD scans over the raw chunked read buffer
  (`TranscriptIO`): no per-line `Data` copies, no `readToEnd()` of whole files, no
  per-line `ISO8601DateFormatter` (`FastTimestamp`). Launch replay batches store ingest
  (`ingest(batch:)`, 500 events); live tailing stays per-line.
- **The proxy is a transparent TCP relay.** It never rewrites response bytes;
  the only request mutation is forcing `Accept-Encoding: identity` so responses
  stay scannable. Request and response transport use bounded HTTP/1.1 framing
  (Content-Length, chunked, keep-alive, close-delimited); NDJSON/SSE body records
  are parsed only after transfer framing is removed.
- Claude Code transcript classification is `UsageOrigin.isClaudeModelID` (`claude…`,
  `anthropic.claude…`, `<region>.anthropic.claude…`, `anthropic/claude…`) →
  `claudeCode`, else `ollama`; Codex comes only from its explicit local watcher.
  Transcript `model == "<synthetic>"` lines are skipped.
- **Session names** come from Claude Code's `{"type":"ai-title","aiTitle":…}`
  line (the exact `/resume` name), then older `"summary"` lines, then first user
  message. ai-title overwrites; fallback only fills gaps.
- **UI rules.** Type scale 10/11/12/13/15 (+38 headline), nothing under 10 pt; `.tertiary`
  only for decoration. Limit percentage TEXT uses `LimitColors.text` (darker in light mode),
  bars/dials use `LimitColors.fill`. Stale limits (`LimitRailPresentation.staleCause`: authentication / reset passed /
  update failed after backoff) render dimmed/gray everywhere, each with its own wording. Never put a bare `Divider()` in an overlay (draws vertical).
  Chart switches are plain pills in Settings (no Picker/Toggle for them).
- **One token definition.** "Tokens" = fresh input + output, plus cache when `ChartIncludeCache`
  is on — menu bar (`menuTitle(includeCache:)`), headline, provider/model/project/session rows,
  History models, Activity's active sessions. Never add a surface with its own rule. A total that includes estimated calls gets a `~`. Every $ is "≈ $X API-equivalent" (an
  ESTIMATE; `ShowAPIDollars` hides all), say "· N calls unpriced", never $0 for unpriced/local.
  The Usage summary's plot height / session rows come from `UsageFacetLayout` (fixed 304 pt facet).
- **Notifications** must be gated on `Bundle.main.bundleIdentifier != nil` —
  `UNUserNotificationCenter.current()` raises an NSException in the bare
  `--snapshot` binary. See `Notifier.available`.
- **Tab bar is a custom button row, not a segmented Picker** — deliberately, so
  it renders in snapshots. Don't "simplify" it to a Picker.
- The **claude.ai and ChatGPT usage endpoints are unofficial** and their cookies
  are session credentials stored in UserDefaults (matches the upstream
  ClaudeUsageBar; a Keychain move is the obvious hardening if this graduates
  beyond personal use). Keep ChatGPT's parser isolated: it may change without
  affecting local Claude/Codex/Ollama tracking.
- **The menu bar drops elements from a multi-part SwiftUI label** and forces
  text monochrome. Compose the WHOLE label (gauges + text) into ONE bitmap via
  ImageRenderer and hand the bar a single `Image(nsImage:)` — see `MenuBarRender`.
  A multi-element `HStack { Image; Label; Text }` silently rendered only the
  trailing text. Gauges are non-template `NSImage` (`MenuBarGauge`) so their
  color survives. Text color tracks light/dark via `AppearanceWatcher`
  (re-render on `AppleInterfaceThemeChangedNotification`). `NSApp` is nil in the
  `--snapshot`/`--menubar` paths — guard it.
- **Verify the menu bar with `screencapture`**, not snapshots (the bar isn't in
  the popup): `screencapture -x` full screen, then crop the top-right strip.
  `--menubar <png>` dumps the composited label offline for a quick check (both gauge
  styles, light/dark backdrops, stale rows).
  (`screencapture` needs Screen Recording permission; in headless/sandboxed
  runs it writes nothing — fall back to `--menubar`, which uses the identical
  `MenuBarRender.image` path the live bar does.)
- **Provider brand marks** (`BrandMark`/`BrandMarkView`) identify Claude / Codex
  / Ollama everywhere a provider appears (menu-bar gauges, provider rows, session
  filter, heatmap legend, title chips) — one source of truth for the mark and its
  accent color (`BrandMark.color`). They're base64-embedded alpha-mask PNGs, NOT
  bundled resources: `Bundle.module` is unreliable in the bare `--snapshot`/
  `--menubar` binary, so the constants keep every entry point identical. Tint via
  `.renderingMode(.template).foregroundStyle(color)` — works both in-app and
  inside the ImageRenderer-composited menu-bar label. Regenerate with
  `scripts/regen-brand-marks.sh` (fetches the Simple Icons SVGs, rasterizes via
  `qlmanage -t -s 128`, converts black-on-white → alpha mask `alpha = 255 −
  luminance` in a CGContext, base64s, and re-emits `BrandMarks.swift`) — don't
  hand-edit the base64. The heatmap legend tints marks with the richer cell hues
  (`heatHue`), not the flat accent colors, so the key matches the cells.
- **Liquid Glass: the MenuBarExtra(.window) popup is ALREADY system glass.**
  Per Apple ("avoid glass on glass; glass is only the navigation layer above
  content"), add NO `glassEffect` inside the popup — that was the "mess of radius
  and glass." Controls are flat (the tab bar is a plain segmented control with a
  solid accent selection); content groups use the subtle `.sectionCard()` fill.
- **ImageRenderer renders `glassEffect` as opaque WHITE** — another reason not to
  use it here; everything now snapshots faithfully.

## Efficiency (it's a 24/7 menu-bar app — keep idle cost ~0)

Measured footprint (installed v0.1.7, 2026-10-19, 4d20h uptime, ~17.7k events in
window): **~0.6% CPU lifetime average**, 2.5–2.9% while a session is writing
(the old "~0.2%" figure was from 2026-06-11 with ~7.9k events). The measured
hot spot was `menuTitle` filtering every event with `Calendar.isDateInToday` on
each scene re-run (141 ms of a 219 ms/20 s sample), plus limits/status pollers
re-publishing unchanged values every 1–5 min. **Target after the lightness work
(binary-searched + cached today total, publish-on-change pollers, backoff, 1 MB
log cap, 0.3 s watcher timer leeway): back to ~0.2% average, ≲1% while a session
writes — not yet re-measured against an installed build.** ~165 MB RSS (almost
all SwiftUI/AppKit baseline), 8 threads, log capped at ~1 MB + one `.1` copy
(was 7 MB / 104k lines, 63k of them `limits:`). CPU is the metric to guard;
memory is framework baseline and not cheaply reducible without leaving SwiftUI.

Idle CPU must stay near zero. Measured regressions that were fixed; don't undo:
- **TranscriptWatcher** stats only recently-modified ("hot") files each second
  and runs a cheap discovery pass every 10th tick (`TranscriptWalk`: lstat each directory,
  list only those whose mtime changed, raw-lstat every known file for cold appends;
  unconditional full walk at startup and every 300 ticks) — NOT a full stat of every file every second (that alone was ~3–20%
  idle CPU; the old per-10 s enumerator walk was ~0.11–0.13 s CPU over ~2,000 files; the new pass is ~0.005 s).
- **UsageStore's clock timer runs only while calls are live** (`startTickingIfNeeded`),
  stopping itself when `liveCalls` empties — no idle wakeups recomputing the label.
- **FileLog holds one file handle open** and does NOT log per-event (per-event at
  replay scale produced a 17 MB / 178k-line log). Lifecycle summaries only, and
  pollers log only on change / state transition (ok→error, error→ok), never per poll.
  Capped at ~1 MB: truncate-and-rename to `TokenScope.log.1` on the logging queue
  (`LogRotator`, checked in `tools/verify-lightness.swift`).
- Pollers: Claude limits 60 s, ChatGPT limits 60 s, status 5 min, Ollama health +
  `/api/ps` 10 s, LM Studio status + loaded models 30 s. Claude/ChatGPT limits and
  status back off after 3 consecutive failures (interval doubles, cap 30 min, reset
  on success; `PollScheduler`/`PollBackoff` in `PollSupport.swift`; the backed-off
  state shows in the error text the limits card displays). Ollama Desktop DB/WAL
  observation is vnode-driven and debounced. Don't add per-second work. The 1 s
  watcher timers carry 0.3 s leeway (coalescing) — watcher logic counts ticks, never
  assumes an exact 1 s cadence.
- **Today total is cached, not re-filtered.** `events` is sorted, so
  `events(in:)` binary-searches the window start (`EventRange`), and `menuTitle(includeCache:)`
  reads a cache (both token definitions) keyed on (calendar day) and cleared by `events.didSet` (any
  ingest/shadow/trim/fold) and a one-shot midnight timer. Never filter all events
  per scene re-run.
- **Publish only on significant change.** Limits/status managers follow the same
  rule (`LimitWindow.displayEquals`: 0.1 pt, 1 s): assign only when different;
  `lastUpdated` moves only on a changed payload, first fetch, or recovery from a
  failure (not every identical poll). `updateRuntimeHealth` gates on
  `RuntimeHealth.significantlyDiffers` (excludes the `lastSuccess`/`lastEvent`
  heartbeats — kept in a non-published pulse map, overlaid by the computed
  `runtimeHealth`); `setLoadedModels` gates on `LoadedModel.displayEquals`
  (excludes Ollama's `expiresAt` countdown). Unconditional publishing re-rendered
  the scene — incl. the ImageRenderer menu-bar bitmap — every 10 s poll and took
  idle CPU from ~0.2% to ~2%. If a new poller stamps timestamps, keep them out of
  the published comparison.
- **Never leak the `lms log stream` child.** Three layers, all required: headless
  paths (`--snapshot`/`--menubar`/`--gauges`) never start the LM Studio services
  (side effect: LM Studio's Settings row shows its not-started default in
  snapshots — that's expected, not a bug); the app terminates the child in
  `applicationWillTerminate` AND via a SIGTERM DispatchSource (`pkill -x
  TokenScope` is our own install flow); `ProcessReaper` runs once at startup and
  kills launchd-adopted (`ppid == 1`) strays matching the stream argv — this
  covers SIGKILL/crash. Before these, 28 orphans (~1.6 GB) had accumulated.
- **Never spawn `lms` while LM Studio isn't running**
  (`LMStudioCLI.appIsRunning`, bundle id ai.elementlabs.lmstudio), first launch
  included: any `lms` command starts LM Studio headless. The 30 s recheck never
  stops, so the watcher connects once the app opens.

## Runtime files

- `~/Library/Application Support/TokenScope/usage-events-v2.jsonl` — versioned,
  compacted journal for non-replayable Ollama proxy, Ollama Desktop metadata, and LM
  Studio observations.
  A legacy `proxy-events.jsonl` is migrated once when the v2 journal is absent.
- `~/Library/Application Support/TokenScope/daily-history.json` — frozen per-day
  aggregates + `completeThrough`; outlives Claude Code's transcript cleanup.
  If absent, it is rebuilt with a one-time backfill (≤366 days) on next launch.
- Codex raw session logs remain in `~/.codex/sessions/**/*.jsonl`; TokenScope
  reads only `session_meta` and `token_count` records, then retains the same
  28-day event window and permanent day aggregates as other local sources. Its
  own persisted watermark drives the one-time ≤366-day history backfill.
- `~/Library/Logs/TokenScope.log` — lifecycle summaries and sanitized diagnostics;
  first place to look when verifying behavior. Per-event logging is deliberately off.
- `defaults write com.tokenscope ExtraClaudeProjectDirs -array "<dir>/projects"` adds Claude Code transcript roots (CLAUDE_CONFIG_DIR sessions); ports via `defaults write com.tokenscope ProxyPort|OllamaPort -int N`
  (defaults 11435 → 11434).
