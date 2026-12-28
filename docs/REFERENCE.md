# TokenScope — Complete Reference

> **This is the single source of truth for how TokenScope works.** It is written so
> that an AI (or a new engineer) can understand every subsystem, rule, and constant
> *without reading the Swift source*. Where a fact is load-bearing, the file and the
> exact value are named so you can jump to it.
>
> **Reflects:** v0.1.8 (`CFBundleVersion` 8), 2026-10-19.
> When you change behavior, update this file in the same commit.
>
> **Companion docs:** `CLAUDE.md` is the always-loaded working checklist for coding
> agents (build commands + terse do-not-regress reminders). `docs/ARCHITECTURE.md`
> is a one-screen overview that points here. `README.md` is user-facing. This file
> supersedes and expands all three on any point of detail.

---

## Table of contents

1. [What TokenScope is](#1-what-tokenscope-is)
2. [Scope: what it measures and what it does not](#2-scope-what-it-measures-and-what-it-does-not)
3. [Data flow at a glance](#3-data-flow-at-a-glance)
4. [Core concepts / glossary](#4-core-concepts--glossary)
5. [The data model](#5-the-data-model)
6. [Data sources (the eight inputs)](#6-data-sources-the-eight-inputs)
7. [UsageStore: the reconciliation engine](#7-usagestore-the-reconciliation-engine)
8. [Provider identity, colors, and brand marks](#8-provider-identity-colors-and-brand-marks)
9. [The UI](#9-the-ui)
10. [The menu-bar label and gauge](#10-the-menu-bar-label-and-gauge)
11. [Notifications](#11-notifications)
12. [Preferences reference (every key)](#12-preferences-reference-every-key)
13. [Runtime files and directories](#13-runtime-files-and-directories)
14. [Build, verify, install, release](#14-build-verify-install-release)
15. [Footprint and efficiency invariants](#15-footprint-and-efficiency-invariants)
16. [Do-not-regress invariants](#16-do-not-regress-invariants)
17. [Known limitations](#17-known-limitations)
18. [Module index](#18-module-index)
19. [Licensing and attribution](#19-licensing-and-attribution)

---

## 1. What TokenScope is

TokenScope is a **macOS menu-bar app** (SwiftPM executable, SwiftUI `MenuBarExtra`,
no Dock icon via `LSUIElement`) that meters **local LLM token usage** — live, per
call, per session, per day — and displays **plan-limit utilization** for the hosted
services. It has **no third-party Swift dependencies**; everything (OKLab color math,
proxy, JSON scanning, charts) is hand-rolled.

- **Language/toolchain:** Swift 5.9, `platforms: [.macOS(.v14)]` (macOS 14 Sonoma+),
  Apple Silicon builds shipped.
- **Bundle id:** `com.tokenscope`. (Historically `com.baysora.tokenscope`; that id is
  cursed — see [§16](#16-do-not-regress-invariants).)
- **Entry point:** `@main enum Main` in `TokenScopeApp.swift` dispatches on CLI args:
  `--snapshot <png>`, `--gauges <dir>`, `--menubar <png>`, else the normal app.
- **Service wiring:** `AppServices.shared` (singleton) constructs and starts every
  watcher/poller/manager once, and holds the shared `UsageStore`.

The product answers two different questions that share **neither units nor window nor
source**, and the UI is deliberately split along that seam:

1. **"How many tokens have I actually used locally?"** — exact counts from Claude
   Code, Codex, Ollama, and LM Studio on *this Mac*. (The tabs.)
2. **"How close am I to being throttled?"** — account-wide plan utilization % for
   claude.ai and ChatGPT/Codex. (The always-visible header.)

---

## 2. Scope: what it measures and what it does not

| Surface | Measured? | How | Ground-truth token source |
|---|---|---|---|
| Claude Code (native Anthropic) | ✅ exact | transcript tail | `message.usage.*` in the JSONL |
| Claude Code → Ollama (`ANTHROPIC_BASE_URL`) | ✅ exact | transcript tail (classified as Ollama) | same JSONL usage |
| Codex app / CLI (local) | ✅ exact | Codex session-log tail | `token_count.last_token_usage` |
| Ollama via proxy (`ollama run`, scripts, any client → :11435) | ✅ exact + **live** | TCP relay + response scan | `eval_count` / `prompt_eval_count` |
| Ollama Desktop app's own chats | ✅ activity; tokens unavailable | metadata-only SQLite watcher | model/chat/timestamps; DB has no runtime token counts |
| Ollama Desktop chats with the opt-in GUI routing (§6.3) | ✅ exact + **live** | GUI → existing proxy via `OLLAMA_HOST` | same `eval_count` fields; metadata rows auto-shadowed |
| LM Studio completed LLM generations visible in shared model telemetry | ✅ exact | output-only `lms log stream` tap | `stats.{promptTokensCount, predictedTokensCount}` |
| claude.ai web / Claude desktop | limits-only | claude.ai usage endpoint | utilization %, not tokens |
| ChatGPT web / desktop | limits-only (experimental) | ChatGPT usage endpoint | utilization %, not tokens |
| Gemini (any surface) | ❌ (roadmap) | — | — |

**Privacy rule (hard invariant):** TokenScope persists **only operational metadata**:
counts, model/source identity, lifecycle, sanitized error category, and performance
metrics. It never stores or transmits prompt text, reply text, tool payloads, raw
provider errors, or conversation content. LM Studio is launched with `--filter output`
so formatted prompts do not enter TokenScope's process.

**Two units, never mixed:** local sources produce **token counts**; the limit panels
produce **utilization percentages**. They are never added together or shown in the
same figure.

---

## 3. Data flow at a glance

```
  Claude Code ── api.anthropic.com            ┌────────────────────────┐
       │                                       │  ~/.claude/projects/   │
       └── writes transcripts ──────────────► │  **/*.jsonl            │
                                               └──────────┬─────────────┘
  Codex app/CLI ─► ~/.codex/sessions/**/*.jsonl ──────────┤
  Claude Code ──┐                                          │ tail (1s poll)
  ollama run ───┤                                          ▼
  any client ───┴─► 127.0.0.1:11435 ─────────►  ┌──────────────────────┐
                    OllamaProxy (TCP relay)      │      UsageStore      │ ─► MenuView
                      │            │             │  events (28 days)    │   (MenuBarExtra)
                      ▼            ▼             │  history (forever)   │
                 127.0.0.1:11434  ResponseScanner ─► live + per-call    │
                    (Ollama)                     └──────────┬───────────┘
  LM Studio (GUI + CLI + :1234) ─► `lms log stream` ────────┘

  claude.ai/usage ─► LimitsManager ─┐
  chatgpt.com/usage ─► ChatGPTLimits ┼─► header cards + menu-bar gauge (utilization %)
  Codex local quota ─► OpenAILimits ─┘
  status.claude.com / status.openai.com ─► StatusManager ×2 ─► footer
```

Everything funnels into **one `UsageStore`**, which owns the 28-day live event window,
the permanent daily history, and all reconciliation. The UI is a pure function of the
store plus the limit/status managers.

---

## 4. Core concepts / glossary

- **UsageEvent** — one observed model call (input/output/cache/reasoning tokens +
  provider + source + optional session/project). The atom of local metering.
- **Provider (`UsageOrigin`)** — *what produced the tokens*: `claudeCode`, `codex`,
  `ollama`, `lmStudio`. Not inferred from a model name alone (see classification rule).
- **Source (`EventSource`)** — *how we observed it*: `transcript`, `codexTranscript`,
  `proxy`, `lmStudioLog`. Two sources can observe the same call (→ shadowing).
- **Live call (`LiveCall`)** — an in-flight call the proxy is currently streaming;
  drives the `↓` counter. Only the proxy produces these.
- **Events window** — the last **28 whole days** of raw `UsageEvent`s, kept in memory.
- **History (`DayAgg`)** — frozen per-day totals for days that have aged out of the
  window, persisted forever so the 6-month heatmap survives transcript deletion.
- **Whole-day rule** — a calendar day is *entirely* live or *entirely* frozen, never
  split. Everything downstream relies on this.
- **Shadowing** — when the same call is seen by two sources (Claude Code routed
  through the proxy), one copy is marked `shadowed` and excluded from all totals but
  kept in the call log.
- **Backfill** — a one-time-per-gap scan of old transcripts to populate history for
  days before the app first ran.
- **Utilization** — a plan-limit percentage (0–100) for a rolling window (5h/7d),
  distinct from token counts.

---

## 5. The data model

Defined in `Models.swift`. All token integers; money/percent never here.

### `UsageOrigin` (the provider enum)
`enum UsageOrigin: String, CaseIterable { claudeCode, codex, ollama, lmStudio }`
- `displayName` → `"Claude"`, `"Codex"`, `"Ollama"`, `"LM Studio"`.
- **Classification rule** (`classifyClaudeCode(model:)`): a Claude Code transcript
  line is `.claudeCode` iff `isClaudeModelID(model)` (case-insensitive prefix `claude`,
  or the Bedrock/gateway forms `anthropic.claude…`, `<region>.anthropic.claude…` with a
  short alphabetic region such as `us.`/`eu.`/`apac.`, and `anthropic/claude…`; never a
  substring match), otherwise `.ollama`. **Known limitation:** the proxy-twin matchers require `provider == .ollama` on the transcript copy, so an Ollama-served model whose name looks like a gateway Claude id (`anthropic/claude-…`, `us.anthropic.claude-…`) is classified `.claudeCode` and no longer shadows its proxy copy (double count). Making the twin match provider-independent would let a real Claude call shadow an unrelated local call with the same output tokens within the window, so it is left as is. This is how "Claude Code pointed at Ollama" is attributed to Ollama even
  though the durable record is a Claude Code transcript. Codex and LM Studio never go
  through this path — they come only from their own watchers.

### `EventSource`
`enum EventSource: String { transcript, codexTranscript, proxy, lmStudioLog }`

### `UsageEvent` (the atom)
`Identifiable`. Fields: `id: UUID`, `timestamp: Date`, `provider: UsageOrigin`,
`source: EventSource`, `model: String`, `sessionId: String?`, `projectName: String?`,
`inputTokens`, `outputTokens`, `cacheReadTokens`, `cacheCreationTokens`, and
`reasoningTokens` (a **subset of output**, never re-added to the headline). Operational
fields include token accuracy, operation, status, execution location, endpoint/request
id, HTTP/finish/error category, duration breakdown, TTFT, and tokens/sec. Errors are
sanitized categories only. The type is versioned-journal `Codable` and `Equatable`.
Claude-transcript-only fields (decoded with `decodeIfPresent` defaults, so older journals
load): `isSubagent` (`isSidechain` / `agentId` / a `subagents/` component in the transcript's path RELATIVE to its root, so a root that itself lives under a `subagents/` directory is not misflagged; advisor iteration events inherit the flag),
`agentType` (`attributionAgent`, interned), `gitBranch` (interned), and
`cacheCreation1hTokens` (a **subset** of `cacheCreationTokens`; the 5-minute share is the
remainder). `projectName` is the git-resolved project (`ProjectResolver`: strips
`/.claude/worktrees/<name>`, walks up to the nearest ancestor containing `.git`, never
claiming `/` or `$HOME`; falls back to the last path component; cached per cwd).

### `LiveCall`
`id, provider, model, inputTokens, outputTokens, outputAccuracy, operation, startedAt,
lastUpdate`. The proxy upserts these;
`inputTokens` here = `input + cacheRead`, `outputTokens` = the streaming display count.

### `Totals`
Accumulator: `input, output, cacheRead, cacheCreate, reasoning, calls`; `add(_ e:)`.

### `SessionAgg`
`id, title, project, provider, totals, lastActivity, models: Set<String>`.
`isActive` ⟺ `Date().timeIntervalSince(lastActivity) < 15*60` (**15-minute** window —
this is the green dot in the Sessions list).

### `StatsPeriod`
`enum { today, week, month }`. `label` → `"Today"`, `"7 Days"`, `"28 Days"`;
`days` → `1`, `7`, `28` (the live events window is 28 whole days; a 30+ day view needs the frozen history and is a follow-up)

### `DayStat` (in-memory chart/heatmap bucket)
`day: Date` + `providers: [UsageOrigin: Int]` (accessors `claude, codex, ollama,
lmStudio`); `total` = their sum. `providers` holds what the chart **plots** — fresh
in+out, plus cache when `ChartIncludeCache` is on — so every geometry consumer reads
it directly and does no arithmetic.
- `cached: [UsageOrigin: Int]` carries the cache portion **always**, regardless of the
  toggle, and `cache(_:)` / `fresh(_:includeCache:)` derive the split. `fresh`
  subtracts cache back out only when the toggle folded it in, and clamps at 0.
- **Why the split is data and not geometry:** cache routinely runs >98% of the total,
  so a fresh segment is sub-point in the 42pt lane and `stackedSegments`' 1.5pt floor
  would inflate it several-fold while clawing the difference out of the cache segment.
  The split is therefore reported in the hover tooltips, where text resolves the ratio
  honestly, and the bars keep one shade per provider.

### `DayAgg` (persisted frozen day) — `Codable, Equatable`
Provider-keyed `ProviderDayAgg` values (input/output/cache/reasoning/calls). The
decoder migrates legacy fixed Claude/Codex/Ollama/LM Studio fields; the encoder writes
the extensible provider map.
- Computed: `claude/codex/ollama/lmStudio` = In+Out; `*WithCache` = +Cache; `total` = sum.
- **Back-compat is deliberate:** a custom `init(from:)` decodes every key with
  `decodeIfPresent(...) ?? 0`. Old history files predate Codex, LM Studio, and the
  cache fields; absent keys decode to 0 so a user's accumulated heatmap survives
  upgrades. Days frozen before cache tracking have `*Cache == 0`, so `*WithCache`
  equals the fresh-only figure for them (graceful degradation).
- `add(_ e: UsageEvent)` routes by `provider` and folds `cacheRead+cacheCreation` into
  `*Cache`. `merge(_ o:)` sums two aggregates (used by backfill).

---

## 6. Data sources (the eight inputs)

Each subsection: **what it reads → how it parses → ground-truth count → timing →
how it feeds the store → privacy → limitations.** Source file named in the heading.

### 6.1 Claude Code transcripts — `TranscriptWatcher.swift`

- **Cowork root:** transcripts live under
  `local-agent-mode-sessions/<a>/<b>/local_<id>/.claude/projects/...`, so
  `ClaudeProjectRoots.enumerateTranscripts` descends into hidden `.claude` directories
  for the Cowork kind only (hidden files, other hidden dirs, `node_modules` and
  `audit.jsonl` stay skipped; primary/extra roots skip every hidden directory as
  before). Real tree: 139 non-audit transcripts. Census of duplicate message ids there:
  the only repeats are 201 keys that appear in two session files of the same `local_`
  dir (resumed sessions, same `id:requestId`, so the normal dedup collapses them);
  `subagents/` files share no keys with anything, so no further file class needs
  ignoring beyond `audit.jsonl`.
- **Reads:** `~/.claude/projects/<project>/<session>.jsonl` plus any
  built-in Cowork root + `ExtraClaudeProjectDirs` roots (`ClaudeProjectRoots.swift`; for `CLAUDE_CONFIG_DIR`
  sessions) via one enumeration loop, re-resolved on each full walk. Every API response Claude
  Code receives is appended here with exact usage. Covers **native Anthropic and
  Claude Code → Ollama** with no configuration.
- **Poll discipline:** a `DispatchSourceTimer`, `deadline: .now()+3.0, repeating: 1.0`
  (starts 3s after launch, then every **1 s**). Tracks a per-file **byte offset**;
  only advances past **complete lines** (a trailing partial line is left for next
  tick). Stats only recently-modified ("hot") files each tick. Every **10th** tick runs a
  discovery pass (the timer carries 0.3 s leeway, so the cadence is ~1 s, not exact;
  idle-CPU discipline — see [§15](#15-footprint-and-efficiency-invariants)): an
  INCREMENTAL `TranscriptWalk` (one raw `lstat` per known directory, `readdir` only of
  directories whose mtime changed; new files/directories appear as a changed parent
  mtime) plus a prune of cold files from the hot set (symlinked `.jsonl` files and symlinked directories are skipped
  by both the walk and the startup enumerator: a link's `lstat` size is the link's, not the file's; a directory whose
  `opendir` fails keeps its recorded state and known children and is retried on the next pass, never recorded as empty); an unconditional FULL walk (every
  directory re-listed) runs at startup and every **300th** tick (~5 min,
  `fullBackstopEveryTicks`). Every 10th-tick pass also raw-`lstat`s EVERY known transcript
  (size + mtime): an append to a COLD file (idle >3 min; appends never change the directory
  mtime) is read within ~10 s as before, and the hot set is recomputed from that stat.
- **Byte pre-filters (before any JSON decode):** a line is decoded as a usage event
  only if it contains the literal bytes `"assistant"` (`assistantMarker`); title
  extraction keys off `"ai-title"`, `"summary"`, and a user marker (the first two are
  only searched in lines <= 16 KB; titles are tiny). Markers are `TranscriptIO.Needle`s
  searched with a 16-byte SIMD scan over the raw read buffer (`TranscriptIO.contains`;
  libc `memmem` was ~half of the replay's remaining time), and a `Data` wrapper is only
  built for a line that hits. This keeps the 30-day replay fast.
- **I/O (`TranscriptIO.swift`, shared with the Codex watcher):** files are read with
  `pread` in 2 MB chunks (`forEachLine`), newlines found with `memchr`, each complete
  line handed to the parser straight out of the buffer. A partial trailing line is a
  carry-over that is moved to the front of the buffer; the buffer doubles for lines
  longer than a chunk (max observed 4.46 MB), so peak memory is ~one chunk or twice the
  longest line, not the file. Returned offset = first byte after the last complete line
  (partial tail re-read next tick). One `autoreleasepool` per file. Per-file values
  (path, session stem, lazily-resolved mtime) are computed once per read in a
  `FileContext`, not per line.
- **Timestamps:** `FastTimestamp.parse` (in `ClaudeTranscriptParser.swift`) is a
  hand-rolled parser for the fixed `yyyy-MM-ddTHH:mm:ss.SSSZ` form; anything else falls
  back to `ISO8601DateFormatter`. Carry-forward / mtime fallbacks are unchanged.
- **Replay batching:** while the initial replay runs (`bulkReplay`), events are
  accumulated on the watcher queue and handed to `UsageStore.ingest(batch:)` every 500
  events and at the end (Codex does the same for its launch/refresh replays). The store
  folds repeats inside the batch and against existing keys with
  `EventReconciler.preferred` (identical semantics to the per-event path), merges new
  events chronologically with one pass (`EventMerge.merge`), publishes `events` once and
  trims once. The per-event live matcher `reconcileDuplicates` is NOT run for batches:
  `replayFinished` performs the full proxy/desktop shadowing pass over the whole window
  afterwards. Live tailing after replay stays per-line (`addTranscriptEvent`).
- **Measure it:** `tools/bench-transcript.swift` (build line in its header) times a full
  read+parse of `~/.claude/projects` and prints a result checksum; run under
  `/usr/bin/time -l` for peak RSS. Use `BENCH_QUIET_MIN=15` so repeat runs see identical
  bytes. 954 MB / 156k lines: 7.0 s / 1.5 GB RSS before, 1.9 s / 82 MB after.
- **Usage parse:** decodes `type == "assistant"`, reads `message.model` and
  `message.usage.{input_tokens, output_tokens, cache_read_input_tokens,
  cache_creation_input_tokens}` plus `output_tokens_details.thinking_tokens` →
  `reasoningTokens` (a subset of output, never added to totals again) and
  `cache_creation.ephemeral_1h_input_tokens` → `cacheCreation1hTokens` (logic in `ClaudeTranscriptParser.swift`, unit-tested by
  `tools/verify-transcript.swift`). Provider = `classifyClaudeCode(model:)`. **Skips
  `model == "<synthetic>"`** lines entirely.
- **Unfinalized messages (estimated):** a line with no `stop_reason` is a streaming
  snapshot for EVERY provider: `tokenAccuracy = .estimated`, `status = .running`, never
  `.exact`. (Measured 2026-12: only 6 of 17,105 messages never get a `stop_reason`;
  the older "about half" figure predates Claude Code writing final usage on tool_use
  messages.) For such a message every line carries the `message_start` usage snapshot (output ~1–10)
  although the content holds thinking + text + tool input. Input/cache fields are
  correct. Claude Code writes one content block per line, so the parser accumulates
  content chars (text + thinking + compact-JSON tool input, de-duplicated by block)
  per dedup key (measured in UTF-8 bytes for text, thinking and tool input alike) and
  reports `min(max(observed, ceil(bytes / 4)), 128_000)` (`maxEstimatedOutput`; exact
  lines are never capped) with
  `tokenAccuracy = .estimated` (`ClaudeTranscriptParser.charsPerToken`, measured ≈4
  chars/token on finalized messages). `EventReconciler` ranks `.exact` > `.estimated`
  before token sum, so a later finalized line replaces the estimate and an estimate
  never downgrades an exact record. A finalized observation also outranks a non-final one
  before token sums are compared (a non-final Ollama-routed `message_start` prompt
  estimate used to beat the final line). Ollama-routed non-final lines keep their observed
  counts (no content estimate), flagged estimated/running; the proxy twin match needs an
  exact transcript line, so a message that never finalizes cannot shadow its proxy copy. The UI already
  renders `.estimated` with the `~` prefix / "estimated tokens" tooltip.
- **Advisor iterations:** finalized lines may carry `usage.iterations[]`; entries of
  type `message` sum to the top-level usage (not re-emitted), while other types
  (`advisor_message`) hold a SEPARATE model's tokens the top level excludes. Each
  becomes an extra exact event: model `"<advisor model> (advisor)"`, dedup key
  `<message.id>:<requestId>:iter<i>`, `finishReason = "advisor_message"`.
- **Timestamps:** a usage line without `timestamp` inherits the last timestamp seen
  earlier in the same file (carry-forward, assistant lines), else the file mtime —
  never the wall clock or replay time.
- **Ground truth:** the `usage` object Anthropic returns — exact, but only present when
  a message *completes* (no mid-call number for direct Anthropic traffic).
- **Session titles** (best → fallback):
  1. `{"type":"ai-title","aiTitle":…}` — the exact name shown in `/resume`;
     **overwrites** (authoritative).
  2. older `{"type":"summary","summary":…}` lines.
  3. first real user message — **fallback only fills a gap**, 60-char-ish cap, skips
     lines starting with `<` (e.g. `<command-…>`) or `Caveat:`.
- **Feeds store:** `addTranscriptEvent(_, dedupKey:)`. **Dedup key = `message.id:requestId`**;
  `EventReconciler` retains the strongest observation so final rewrites upgrade partial
  usage and stale replays cannot downgrade it.
- **Launch replay:** replays transcripts newer than the events cutoff (~seconds for a
  month) so today is populated immediately; then a one-time backfill covers the gap
  `(historyCompleteThrough, cutoff)` from whatever old transcripts still exist (≤366d);
  then calls `replayFinished(coverThrough:)`.
- **Privacy:** reads only usage numbers, model, session/project ids, and titles.

### 6.2 Codex session telemetry — `CodexTranscriptWatcher.swift`

- **Reads:** `~/.codex/sessions/YYYY/MM/DD/*.jsonl` **and** `~/.codex/archived_sessions/*.jsonl`. Same complete-line + hot-file
  polling as above (`deadline: .now()+3, repeating: 1` → **1 s**).
- **Byte pre-filters:** `"token_count"` (`tokenCountMarker`), `"session_meta"`
  (`sessionMetaMarker`), and a `turn_context` marker. Only lines matching are decoded.
- **Parse:**
  - `session_meta` → session/project attribution.
  - `turn_context` → names the model for the turn's subsequent `token_count` records
    (turn_context precedes its token_counts in file order; the watcher tracks the
    latest model per file).
  - `event_msg` with `payload.type == "token_count"` → the usage event, taken from
    `payload.info.last_token_usage` (input, cached input, output, reasoning output).
    `cached_input_tokens` is a **subset** of `input_tokens` (OpenAI semantics), so Codex
    stores `inputTokens = input − cached` and `cacheReadTokens = cached`; cache-inclusive
    totals then equal raw input + output once. A record whose `total_token_usage` equals
    the previous one in the same file is skipped (`CodexHistory.DuplicateGate`). `payload.rate_limits.{primary,secondary}` → the observed Codex quota
    windows, forwarded to `OpenAILimitsManager.observe(...)`.
- **Ground truth:** `last_token_usage` — exact local counts.
- **Feeds store:** as `provider = .codex, source = .codexTranscript`; deduped by
  `codex:<rollout file-name stem>:<timestamp>:<total in/out>` — path-independent, so a
  rollout moving sessions/ → archived_sessions/ never double-counts. Has its **own persisted watermark**
  (`codexHistoryCompleteThrough`) because the Codex log tree is independent of the
  Claude transcript tree; backfills ≤366 days of daily history exactly once, matching
  Claude's launch behavior. Both sources still merge into the *same* day aggregate.
- **Source independence:** local session-token scanning always runs. Selecting the
  cookie limits source disables only local quota-window observation; cookie telemetry
  does not contain per-turn token usage.
- **Privacy:** no prompt/reply/tool payload is ever read.

### 6.3 Local Ollama proxy — `OllamaProxy.swift` → `Relay` → `ResponseScanner.swift`

- **What it is:** a **transparent TCP relay**, default `127.0.0.1:11435 → 127.0.0.1:11434`
  (ports overridable via `ProxyPort` / `OllamaPort`). It forwards bytes **verbatim in
  both directions**. The **only** request mutation is forcing
  `Accept-Encoding: identity` so responses stay uncompressed and scannable (gzip would
  blind the scanner).
- **Scanning:** `HTTPRequestScanner` frames Content-Length/chunked requests and keeps
  only method/path/model/stream/request id/location. `HTTPResponseFramer` removes
  Content-Length/chunked/close-delimited transport framing and supports keep-alive;
  `ResponseScanner` then parses NDJSON, SSE, or single JSON bodies. Split request
  headers are handled by `HTTPIdentityEncodingRewriter` before forwarding.
- **Three wire formats understood:**

  | Format | Detected by | Input tokens | Output tokens | End of call |
  |---|---|---|---|---|
  | Ollama native | `"done"` key | `prompt_eval_count` | `eval_count` | `"done":true` |
  | Anthropic | `"type"` events | `usage.input_tokens` (`message_start`) | `usage.output_tokens` (`message_delta`) | `message_stop` / `"type":"message"` |
  | OpenAI | `"object"`/Responses lifecycle | `prompt_tokens`/`input_tokens` | `completion_tokens`/`output_tokens` | object completion / `[DONE]` |
  | Embedding | endpoint attribution | input usage when returned | n/a | framed response end |

- **Live counter:** while streaming, chunk counts approximate output (`approxOutput`)
  until a real count arrives (`displayOutput = output > 0 ? output : approxOutput`) —
  this is the only source that sees tokens *mid-stream*, and the only one that sees
  **non-Claude-Code** Ollama clients (`OLLAMA_HOST=127.0.0.1:11435`). Every usage field
  is merged with `max(existing, new)` so a late/duplicate/stale chunk can never regress
  a count; live updates are throttled to ~5/s (0.2 s), forced only on `message_start`.
- **Finalize is idempotent** — `message_stop`, `chat.completion`, `"done":true`,
  `[DONE]`, the regex fallback, and connection-close all call it; it no-ops once the
  call state is cleared. A 4 MB carry-buffer cap guards a runaway un-newlined stream.
- **Feeds store:** `upsertLiveCall(...)` during streaming; `finishLiveCall(...)` at end.
  Finalize retains token-bearing calls and failures (including input-only embeddings),
  while dropping empty successful pings. Finished
  proxy events are `provider = .ollama, source = .proxy, sessionId = "ollama-direct"`,
  and are **persisted** to the shared `usage-events-v2.jsonl` journal.
- **Health:** `/api/version` distinguishes daemon health from proxy-listener health;
  failures, cancellation, exact/estimated accuracy, cloud-model location, Ollama
  nanosecond durations, derived tokens/sec, and observed TTFT are retained.
- **Privacy:** relays bytes but stores only extracted counts + model.

### 6.3.1 Ollama Desktop metadata — `OllamaDesktopWatcher.swift`

- **Why it exists:** Ollama Desktop connects directly to its daemon on `:11434`,
  bypassing TokenScope's `:11435` proxy.
- **Source:** read-only access to `~/Library/Application Support/Ollama/db.sqlite`.
  The query selects only message row id, chat id, model, start/update timestamps, and
  streaming state. It never selects content, thinking, tool, or attachment columns.
- **Wakeups/history:** startup replays only the live 28-day metadata window using
  stable chat/row dedup keys. After that, vnode notifications on the SQLite DB/WAL
  trigger debounced reads; there is no idle polling loop.
- **Accuracy boundary:** the desktop schema does not store `prompt_eval_count` or
  `eval_count`. Completed calls therefore use `tokenAccuracy = unknown` with zero
  invented tokens and render as `tokens unavailable`; model and duration remain exact
  to the DB metadata.
- **Deduplication:** if a matching model/start/end/duration proxy observation exists,
  the metadata-only desktop record is shadowed and the proxy's stronger evidence wins.

**Opt-in exact GUI metering (verified live 2026-07-13, Ollama app 0.31.2–0.32.0):**
the Desktop app's GUI never talks to the daemon directly — its UI server
reverse-proxies to `envconfig.ConnectableHost()`, i.e. **the `OLLAMA_HOST` the app
process sees** (`app/ui/ui.go`). The daemon's env is built by the app, and
`OLLAMA_HOST` is overridden to `0.0.0.0` (→ port 11434) **only when Ollama's
"Expose to network" setting is on** (`app/server/server.go`). So with Expose ON:
`launchctl setenv OLLAMA_HOST 127.0.0.1:11435` + app restart splits the two — daemon
stays on 11434, **GUI chats route through TokenScope's existing proxy** with exact
counts, and the SQLite metadata rows shadow automatically. Constraints: `launchctl
setenv` is session-scoped (gone after reboot); while set, the GUI needs TokenScope
running (revert: `launchctl unsetenv OLLAMA_HOST` + reopen Ollama); survives Ollama
auto-updates (observed across 0.31.2 → 0.32.0). Not yet productized — a Settings
toggle + login-persistent setup is the planned feature pass.

### 6.4 LM Studio — `LMStudioLogWatcher.swift`

- **What it does:** spawns
  `lms log stream --source model --filter output --stats --json` and reads its NDJSON
  output. This captures completed LLM-generation telemetry exposed by LM Studio's
  shared model log without requiring the HTTP API server. The coverage is deliberately
  not described as "every inference" (embeddings and events lacking stats are absent).
- **CLI discovery** (`cliCandidates`, first that exists):
  `~/.lmstudio/bin/lms`, `/usr/local/bin/lms`, `/opt/homebrew/bin/lms`. If none exist,
  the provider is simply **off** (no subprocess, no respawn churn).
- **Parse:** each line is JSON; keeps only records where `data.type ==
  "llm.prediction.output"`, then reads `data.stats.promptTokensCount` (→ input) and
  `data.stats.predictedTokensCount` (→ output), model = `data.modelIdentifier` ??
  `data.modelPath` ?? `"LM Studio"`, and `obj.timestamp` as **epoch milliseconds**
  (epoch seconds/milliseconds or ISO8601). Records with both counts zero are dropped.
  Reasoning, stop reason, tokens/sec, TTFT, load/duration fields are retained when present.
- **Ground truth:** LM Studio's own `stats` counts — exact, matches the tokens/sec the
  GUI shows.
- **Feeds store:** `addLocalEvent(...)` with `provider = .lmStudio,
  source = .lmStudioLog, sessionId = "lmstudio:<model>"`. The stream has no session id,
  so events group per model. **Dedup key** =
  `"lmstudio:<ts>:<prompt>:<predicted>:<model>"`.
- **Resilience:** `lms log stream` is spawned only while the LM Studio app is running
  (`LMStudioCLI.appIsRunning`), on the first attempt as well as on retries: any `lms`
  command starts LM Studio headless when it is closed. The watcher rechecks every
  **30 s** and relaunches the stream after an exit.
- **Requires:** the CLI's `--source model --stats` flags (LM Studio **v0.3.26+**).
- **Limitation:** **live-only** — no history before the app launched (there is no
  backfill from `~/.lmstudio/conversations/*.json`; that is a documented fast-follow).
- **Privacy:** requests output-only events and persists only stats/model/lifecycle;
  content fields and raw stderr are discarded.

### 6.5 Runtime status/model pollers — `OllamaStatusPoller.swift`, `LMStudioStatusPoller.swift`

- **Ollama reads:** documented `/api/version` and `/api/ps` every **10 s**
  (`deadline: .now()+2, repeating: 10.0`, 3 s request timeout). A failed poll blanks
  `loadedModels` rather than keeping the last value.
- **LM Studio reads:** `lms --version`, `lms server status --json --quiet`, and
  `lms ps --json` every **30 s**. Both publish `RuntimeHealth` plus provider-owned
  `LoadedModel` records; the UI shows version/server/collector coverage and available
  size, VRAM, context, generation, parallel, and queue metadata. Not token sources.

### 6.6 claude.ai plan limits — `LimitsManager.swift`

- **Endpoints:**
  `GET https://claude.ai/api/organizations/<orgId>/usage` (primary);
  `GET https://claude.ai/api/bootstrap` (org-id fallback).
- **Auth:** the user's pasted **claude.ai Cookie header**, sent verbatim as `Cookie`,
  with `Accept: */*`, `Origin`/`Referer: https://claude.ai`, a Chrome desktop
  `User-Agent`, `timeoutInterval = 15`. **No bearer exchange** — the cookie authorizes
  directly.
- **Org-id derivation:** first from the `lastActiveOrg=` crumb in the cookie; else
  `/api/bootstrap` → first membership's `organization.uuid`.
- **Parse:** top-level dict; for each of `five_hour`, `seven_day`, `seven_day_sonnet`
  reads `utilization` (Double|Int→Double, default 0) and `resets_at` (ISO8601, with or
  without fractional seconds). Produces `LimitWindow`s labeled `"Session · 5h"`,
  `"Weekly · 7d"`, `"Weekly Sonnet · 7d"`.
- **Timing:** `start()` polls every **60 s** (a `PollScheduler`) and refreshes
  immediately; 3 consecutive failures start doubling the interval (cap 30 min), a
  success resets it. Logs only on change/transition.
- **UI-facing:** `@Published windows, connected, lastUpdated, errorMessage,
  notificationsEnabled`; computed `sessionPercent` (`five_hour`), `weeklyPercent`
  (`seven_day`). Also the app-wide **color ramp** lives here — see
  [§10](#10-the-menu-bar-label-and-gauge).
- **Degradation (exact `errorMessage` strings):** no cookie → silent no-op;
  no org id → `"Couldn't find org ID in cookie"`; 401/403 →
  `"Cookie rejected (expired?) — re-copy it"`; other non-200 → `"HTTP <code>"`;
  bad JSON → `"Couldn't parse usage response"`; network → `"Network error: …"`.
- **Pace (`LimitPace.swift`, in memory only):** each successful poll appends one
  `LimitSample(at, utilization, resetsAt)` per window to a ring of ≤360 (`LimitSampleRing`;
  a changed `resetsAt` beyond 60 s, or a utilization drop >1 pt, clears the ring — never
  mixes two windows). `LimitsManager.pace(for: "five_hour")` computes on demand (not
  published, no timers): least-squares slope over the last 60 min → `LimitPace(slopePerHour,
  projectedFullAt, reachesBeforeReset)`; nil when <3 samples, <30 min of span, the samples span a
  reset, or the slope ≤ 0. Checked in `tools/verify-models.swift`.
- **Scope:** covers claude.ai web + desktop + Claude Code; **excludes Ollama**.
  Unofficial endpoint. Adapted from ClaudeUsageBar.

### 6.7 Codex quota (two interchangeable sources)

Codex has **one active quota source at a time**, chosen by the `CodexSource`
preference (`"local"` | `"cookie"` | `""`=auto). Both feed the **same** "CODEX LIMITS"
header card and the same menu-bar gauges, and both emit `LimitWindow`s with ids
`"codex-primary"` / `"codex-secondary"`.

**(a) Local — `OpenAILimitsManager.swift`.** *No network.* Codex writes rolling-window
quota state (`rate_limits.primary/secondary`) alongside its token counts;
`CodexTranscriptWatcher` forwards it via `observe(primary:secondary:at:)`. Windows are
labeled `"Session · <dur>"` / `"Weekly · <dur>"` where duration is derived from the
observed window minutes (`Nd` / `Nh` / `Nm` / `"limit"`). Gated on
`monitoringEnabled` (`CodexMonitoringEnabled`, default true); ignores out-of-order
(stale) replays via a `lastUpdated` guard.

**(b) Cookie — `ChatGPTLimitsManager.swift`.** *Two-step web auth, experimental.*
- `GET https://chatgpt.com/api/auth/session` (cookie-authenticated) → mints a
  short-lived `accessToken`.
- `GET https://chatgpt.com/backend-api/wham/usage` with `Authorization: Bearer <token>`.
- **Cloudflare gotcha:** the `User-Agent` must match the browser the cookie was copied
  from (`Version/26.5 Safari/605.1.15`) because `cf_clearance` is UA-bound.
- **Parse is defensive** — the private response has changed across ChatGPT releases, so
  it recursively walks all dicts collecting any `used_percent`/`utilization` (0–100),
  window seconds/minutes (`window_seconds`/`window_minutes`/…), and reset
  (`resets_at`/`reset_at`/`reset_time`, epoch or ISO8601). Dedups, sorts by window
  length, takes the first two → primary/secondary.
- **Timing:** polls every **60 s** while active (`PollScheduler`); after 3 consecutive
  failures — including "No recognized limits returned", which this endpoint has
  returned since 2026-08-07 — the interval doubles to a 30 min cap and the error text
  says "(retrying every N min)"; success resets. `stop()` when cookie is not the
  selected source.
- **Degradation:** distinct strings for signed-out (`"Signed out on chatgpt.com — …"`),
  rejected cookie, HTTP errors, and "No recognized limits returned — ChatGPT's web
  response may have changed."

**Shared notification identity:** both (a) and (b) use the **same** ThresholdTracker
keys (`chatgpt_limit_notified_primary/secondary`) and the same notification ids
(`codex-limit-primary-<t>` / `codex-limit-secondary-<t>`), so switching sources does
**not** re-fire a band already alerted.

**Startup source selection** (`AppServices.init`): if `CodexSource` is unset, default
to `"cookie"` when a ChatGPT cookie is already connected, else `"local"`. Only the
selected *quota* source runs — `openAILimits.monitoringEnabled = !cookie`, and
`chatGPTLimits.start()` is called only when cookie is the source. The Codex session
watcher always runs for local per-turn token tracking.

### 6.8 Service status — `StatusManager.swift` (×2 instances)

- **Endpoints (public, no auth):**
  `GET https://status.claude.com/api/v2/summary.json` and
  `.../status.openai.com/...`, every **300 s** (5 min; backs off on failure like the
  limits pollers), `timeoutInterval = 15`,
  `cachePolicy = .reloadIgnoringLocalCacheData`.
- **Parse:** `status.{indicator, description}`; `components[]` (drop `operational`,
  drop `group == true`); `incidents[]` (drop `resolved`/`postmortem`, `update` = first
  `incident_updates[].body`). **Government/FedRAMP filter:** components/incidents whose
  name contains `"government"` (Claude) or `"fedramp"`/`"fed ramp"` (OpenAI) are
  excluded, and if *only* those were elevated, the indicator is forced back to `"none"`
  / `"All systems operational"`.
- **UI-facing:** `indicator` (`none|minor|major|critical`), `summary`, `degraded`,
  `incidents`, `color` (green/yellow/orange/red/gray), `allOperational`.
- **Notifications:** **state-change**, not threshold — fires only when the indicator
  changes after the first fetch, gated on `notificationsEnabled`. "Back online" vs a
  degraded-state message.
- **No error surfacing:** network/parse failures return silently (stale state stays);
  HTTP status codes are not checked.

---

## 7. UsageStore: the reconciliation engine

`UsageStore.swift` — an `ObservableObject` on the main queue that owns all local
metering state and every reconciliation rule. `AppServices` holds one instance.

### 7.1 State it publishes
`events: [UsageEvent]` (oldest→newest), `liveCalls`, `proxyStatus`/`proxyHealthy`,
provider-owned `loadedModels`, `runtimeHealth`, `history: [String: DayAgg]` (keyed `yyyy-MM-dd`), `sessionNames`,
`now`. Plus non-published watermarks `historyCompleteThrough`,
`codexHistoryCompleteThrough`, and the resolved `proxyPort`/`upstreamPort`.

### 7.2 The live window — 28 whole days
- `HistoryFold.retentionDays = 28`. Claude Code deletes transcripts by mtime at about
  30 days (`cleanupPeriodDays`), so a day still live in memory could already have lost
  files and, replayed after a restart, be folded permanently short. 28 leaves margin.
  (Was 31 until this change.)
- `eventsCutoff` = `startOfDay(now) − 28 days` — **aligned to a day boundary** so a
  day is entirely live or entirely frozen. `trim()`, `fold()`, backfill, and time-based
  reconciliation all depend on this; **never** reintroduce a rolling timestamp cutoff.
- Hard cap: if `events.count > 150_000` (`HistoryFold.overflowCap`), the oldest WHOLE
  calendar day(s) are folded out (every event of the day, never a slice; the newest
  day is never folded, so one over-cap day just stays live). The overflow fold advances
  the Claude watermark to the end of the last folded day (Codex too, only when a Codex
  event was folded — its watermark doubles as "never backfilled") and drops the folded
  events' dedup keys. Dropping the keys means a later line with the same key **would be
  re-appended** (the reverse of "not re-appended"); that is why the watermark is
  authoritative: both ingest paths (`addTranscriptEvent`/`ingest(batch:)`, via
  `UsageStore.isFolded`) drop any transcript event whose timestamp is below its
  provider's watermark, and the watchers route through `HistoryFold.route` (live /
  backfill / drop). With a watermark above `eventsCutoff` events in
  `[cutoff, watermark)` are therefore NOT ingested live, and `backfilling` is false.
  Journal records in that range are dropped at load (already folded).
- **Shrink 31 → 28 on upgrade.** The Claude watermark sits at the old (31-day) cutoff, so
  the transcript backfill range `(watermark, new cutoff)` now covers the 3 days that left
  the live window; they are aggregated into history once and the watermark advances.
  Local journal records in that gap fold via 7.3 below.
- All of this logic is pure in `HistoryFold.swift` (checks: `tools/verify-window.swift`).

### 7.3 Permanent history + backfill
- Days leaving the window are **folded** into `history` (`HistoryFold.fold`), summing
  non-shadowed events into `DayAgg`s, then `saveHistory()`. If history already holds that
  day+provider (overflow fold replayed after restart, journal record already folded at
  runtime) the fold **merges by max per field** instead of summing, and logs it.
- **Local journal aging.** At load, journaled Ollama/Desktop/LM Studio records older than
  the cutoff (aged out while the app was closed) are folded into history instead of
  dropped. LM Studio records fold at load. **Proxy / Ollama Desktop records are held**
  (`pendingAged`) until the transcript backfill delivers its Claude-Code-via-Ollama
  twins (`mergeHistorical(_:ollamaTwins:)`, or `replayFinished` when no backfill ran);
  they are then shadowed against those twins (±2 tokens / 120 s) and against each other
  (`desktopAndProxyOverlap`), the survivors fold (BEFORE the backfill sums its own
  buckets — the fold max-merges, the backfill adds), and only then is the journal
  rewritten with live records (`compactJournal`; the journal is not compacted past held
  records, so quitting early loses nothing). Folding them at load was a double count
  (true 150 became 300). History is loaded first and saved before the rewrite (same
  serial queue). Local providers have no watermark; max-merge makes a repeated fold
  harmless if the rewrite is ever lost.
- **Shadow flags are persisted.** Journal records are written unshadowed; when
  reconcile (live, `replayFinished`, or the aged pass) shadows a journaled event, a
  `{"schema":2,"shadowedKey":…}` tombstone line is appended and the loader applies it by
  key (compaction folds it into the rewritten record). Older builds ignore these lines.
- `history` persists to `daily-history.json` as
  `{completeThrough, codexCompleteThrough, days:{…}}`. This outlives Claude Code's own
  transcript cleanup — it is what lets the 6-month heatmap accumulate.
- **Backfill:** each watcher, once per gap, scans old transcripts/logs for the range
  `(completeThrough, cutoff)` (≤366 days) and calls `mergeHistorical` /
  `mergeCodexHistorical`. Deleting `daily-history.json` triggers a fresh one-time
  backfill on next launch.
- **Watermarks are per provider.** `fold()` advances `historyCompleteThrough` and, when
  Codex events folded, `codexHistoryCompleteThrough` (clamped to `eventsCutoff` for
  age-out, to the end of the folded day for an overflow fold). Missing
  the Codex advance re-reads folded days next launch and doubles them. Both watchers read
  their watermark via `store.claudeWatermark()` / `store.codexWatermark()` (main-queue FIFO with the merge write) so a
  replay cannot backfill twice. Logic lives in `CodexHistory.swift`
  (checks: `tools/verify-codex.swift`).
- **History schema.** `daily-history.json` carries `schema` (now 3). Loading a file
  with schema < 2 strips the `codex` provider from every day (recomputing `calls`),
  resets only the Codex watermark, and saves — once; the backfill rebuilds Codex from
  the rollout files.
- **Per-root Claude watermarks (schema 3).** One shared watermark could not serve
  several roots: a root added later (Cowork) had files older than it and was started at
  EOF, so 78 days / 4,971 calls were never ingested. `daily-history.json` now also holds
  `rootCompleteThrough: {rootPath: epoch}` (`UsageStore.rootHistoryCompleteThrough`).
  The watcher bootstraps **per root**: a root's files with mtime >= its watermark are read
  from offset 0; events `< eventsCutoff` and `>=` that root's watermark backfill, events
  below it drop (`HistoryFold.route` gets the ROOT's watermark), events `>= cutoff` go
  live (normal dedup). A root with no entry starts at `ancient` (now − 366 d). **Upgrade
  from schema < 3:** `resolveRootWatermarks` seeds the primary and extra roots with the old
  shared watermark and persists; Cowork post-dates schema 2, so it is "never seen". Until
  seeded, `saveHistory` keeps writing schema 2 so a save can never strand a schema-3 file
  with no entries (that would re-backfill the primary root and double it). Backfilled days
  and their root watermarks advance in ONE main-queue block (`mergeHistorical(_:coveredRoots:coverThrough:)`);
  `replayFinished(coverThrough:roots:)` gives every present root an entry. Age-out/overflow
  folds advance all entries together. The global `historyCompleteThrough` is now the FLOOR
  `min(root watermarks)`, still read by the journal partition and `isFolded`. A root removed
  from the config keeps its entry. **Merge rules** (`HistoryFold`): `mergeAdditive` for
  backfill (different roots hold different messages; idempotence = the per-root watermark);
  `mergeByMax` only for `fold()` re-folding the same records.
- **Deterministic files.** `daily-history.json` is encoded with `.sortedKeys`; the journal
  rewrite sorts by (timestamp, key) with sorted-key lines; both writes are skipped when the
  bytes equal what is on disk (an unchanged launch writes nothing; run N and N+1 are
  byte-identical).

### 7.4 Double-count prevention (shadowing)
A Claude Code call routed through the proxy is observed **twice** (proxy + transcript).
Exactly one copy is counted:
- **Runtime** (`reconcileDuplicates`, either arrival order): scans the last ~80 events
  for the counterpart source (proxy↔transcript) within **±90 s** and **±2 output
  tokens**; the proxy copy is marked `shadowed`.
- **Startup:** `replayFinished` sorts events, indexes transcript Ollama events by
  output count, and shadows any persisted proxy event matching within **±120 s** and
  **±2 tokens** (the wider window covers bulk replay ordering). The same pure rule
  (`EventReconciler.TranscriptTwinIndex` / `shadowProxyTwins` / `shadowDesktopOverlaps`)
  is applied to aged journal records against the backfilled twins (§7.3).
- **Accuracy rule (both paths):** only the **transcript** side of a pair must be
  `tokenAccuracy == .exact` (it always is, by construction). The **proxy** side may be
  `.estimated` (stream ended without a usage record) or `.unknown` (migrated from the
  legacy `proxy-events.jsonl`) — its counts came from the same relayed bytes, so the
  ±2-token match stays meaningful. Requiring `.exact` on both sides is a known-bad
  regression: it permanently double-counts every non-exact proxy copy.
- **Ollama Desktop** metadata events are separately shadowed against overlapping proxy
  observations (`EventReconciler.desktopAndProxyOverlap`), so a Desktop call that was
  also proxied (the GUI-redirect setup) counts once. The match: completion times
  within **4 s** (the strong anchor — both sides stamp at stream end), same model
  (an **empty** Desktop `model_name` wildcards — unknown ≠ different; the proxy side
  never wildcards), and **containment** on starts — the DB row must not start more
  than 4 s *before* the HTTP request. Starts are deliberately not compared for
  equality: the app inserts the row only after prompt evaluation, so the row start
  lags the request start by an unbounded prompt-eval time (measured 5 s on a small
  chat). There is no duration gate — the two anchors imply it.
- Shadowed events are excluded from **every** aggregate and from the heatmap, but kept
  in the "Latest calls" log.

### 7.5 Dedup
- Claude Code transcript events: **`message.id:requestId`**, strongest observation wins.
  An in-place replacement keeps the **first-seen timestamp** and `shadowed` flag
  (`EventReconciler.replacement`), so the slot stays in sorted position: `events` MUST
  stay sorted (`EventRange`, `EventMerge`, trim and the today cache depend on it;
  `UsageStore.assertSorted()` / `eventsAreSorted`, used by `tools/verify-store.swift`).
  First-seen = the message's first line (what the ground-truth script uses); chosen over
  "strongest line's timestamp" because it is stable across streaming rewrites and
  duplicate files. Real Cowork corpus: 201 resumed-session duplicate keys, copies ≤24 s
  apart, none across a local day.
- Codex events: `codex:<rollout stem>:<timestamp>:<total in/out>` (NOT file path/offset).
- LM Studio: prediction id when present, else
  `"lmstudio:<ts>:<prompt>:<predicted>:<model>"`.
- `eventIDByDedupKey` plus `EventReconciler` upgrades an existing record in place. The
  slot is found with `eventStampByKey` (dedup key → first-seen timestamp, which a
  replacement never changes): `indexOfEvent` binary-searches the sorted `events` to that
  timestamp and scans the equal-timestamp run for the id (was a linear `firstIndex` over
  ~17k events per live line, and a full id→index map per batch). The stamp map is written
  beside every key-map write and pruned in `trim()`; a key with no stamp falls back to a
  linear scan. Checked against a reference fold in `tools/verify-store.swift`.

### 7.6 Aggregates (computed on demand, no caches to invalidate)
- `events(in:)` — filters to the period and **excludes shadowed**.
- `totals(for:in:)`, `modelTotals(for:in:)`, `sessions(in:)`.
- `chartTokens(_, includeCache:)` = `input + output (+ cache if enabled)`. Cache is
  **included by default** because cache reads/writes are real context processed per
  call and usually dwarf fresh input; the Settings toggle drops them for a billing-ish
  view.
- `dailyTotals(in:includeCache:)` — one `DayStat` per day in the period, future days
  present but empty.
- `hourlyTotals(includeCache:)` — today bucketed into 24 hour slots.
- `heatmapDays(weeks:includeCache:)` — `weeks*7` consecutive days: live-window events
  **plus** frozen `history` for each day (using `*WithCache` when cache is on).
- All three producers also fill `DayStat.cached` unconditionally — from the event's
  `cacheReadTokens + cacheCreationTokens`, or from `*WithCache - *` for frozen history
  days — so the tooltips report the split in either toggle state.
- `sessionTitle(for:sample:)` — proxy → `"Ollama (direct)"`; desktop metadata →
  `"Ollama Desktop"`; else the transcript
  title; LM Studio → `"LM Studio · <model>"`; Codex → `"Codex · <project>"` or
  `"Codex session <id8>"`; else `"Session <id8>"`.
- `menuTitle(includeCache:)` — a live `↓<compact output>` if a call updated within **8 s**,
  else today's tokens compacted under the ONE app-wide token definition (`ChartIncludeCache`:
  fresh input + output, plus cache reads/writes when on). The cache holds both variants per
  (calendar day, events mutation); `TokenScopeApp` observes the setting so toggling it rebuilds
  the bar bitmap.

### 7.7 Persistence & the clock
- `usage-events-v2.jsonl` — versioned shared journal for non-replayable Ollama proxy,
  Ollama Desktop metadata, and LM Studio observations, compacted and strongest-per-key on load. If absent,
  legacy `proxy-events.jsonl` migrates once with unknown accuracy. Written on a serial
  utility `ioQueue`.
- `daily-history.json` — rewritten on each fold/backfill/replay-finish.
- The 1 Hz clock timer runs **only while `liveCalls` is non-empty**
  (`startTickingIfNeeded`) and stops itself when they drain — no idle wakeups.

### 7.8 Pricing — `Pricing.swift`
API-equivalent LIST prices (not subscription cost), pure and table-driven;
`Pricing.cost(of:) -> Double?` returns **nil ("unpriced")** for any model not in
`Pricing.table` and for every non-Claude provider (local models cost $0 and are never
priced from Claude's table). `Pricing.asOf` is the price date. Cache writes: 5-minute TTL
= 1.25× input, 1-hour = 2× input (split by `cacheCreation1hTokens`; events recorded before
that field existed price as 5-minute writes, a floor). Reasoning is a subset of output, never
added again. Advisor events (" (advisor)") price as their base model; a `[1m]` suffix and case are
ignored; Bedrock/gateway ids are unpriced. Estimated-output events yield a floor cost.

| Model | in / out / cache read ($/MTok) | Validation vs Claude Code `cost-state` |
|---|---|---|
| fable-5-2 | 8 / 40 / 0.20 | aggregate: 5/5 rows ≤2% (n small; no per-call-matchable session) |
| fable-5-1 | 10 / 50 / 0.25 | per-call: 8/8 sessions ≤2% (max 1.1%); aggregate 47/49 rows, median 1.0000 |
| opus-5-5 | 4 / 20 / 0.20 | per-call: 32/32 exact; aggregate 148/151 rows, median 1.0000 |
| opus-5 | 5 / 25 / 0.50 | aggregate: 22/22 rows ≤0.13% |
| opus-4-8 | 5 / 25 / 0.50 | aggregate: 2/2 rows exact (thin evidence) |
| sonnet-5-5 | 2 / 10 / 0.10 | per-call: 41/42 sessions ≤2% (max 4.6%); aggregate 72/78, median 1.0000 |
| sonnet-5 | 2 / 10 / 0.20 | aggregate: 9/9 rows exact |
| haiku-5-5 | 0.10 / 0.50 / 0.01 | flat fails (0/26); **prompt > 100,000 tokens ⇒ every class ×5, per call: 26/26 sessions ≤2%** (boundary is `>`; the exact 100,000 edge is untested) |

`claude-opus-5-6` and `claude-sonnet-5-6` are absent from the table on purpose (Claude Code
itself marks them unknown-cost): unpriced. Residual aggregate outliers are multi-million-token
session totals where the TTL split cannot be reconstructed exactly. Method: per session ×
model, Claude Code's own token counts plus the transcript-derived 1h share, compared with
`costUSD`; sessions with `hasUnknownModelCost` excluded. `tools/verify-pricing.swift` is the pure
regression (rates, TTL split, tier edge, advisor, unpriced cases).

### 7.9 On-demand insights — `UsageStoreInsights.swift`, `UsageBreakdown.swift`
Computed when called (no timers, no publishing, no caches) from the sorted `events` window via
`EventRange`; shadowed events excluded. `UsageBreakdown` = fresh input / output / cache read /
cache write 5m / 1h / reasoning (subset of output) / calls / estimatedCalls / `costUSD` (priced
calls only) / `unpricedCalls` (Claude + Codex calls `Pricing` can't price; local models are $0,
not unpriced). API: `breakdown(in:provider:)`, `delegation(in:)` (main vs subagent, by model,
`subagentCounterfactual` — an ESTIMATE: non-advisor subagent tokens at the main-thread model's
rates vs at their own rates), `projects(in:provider:)` (per resolved project with per-branch split),
`activeSessions(since:)` (fresh + cache + estimated-call counts), `previousPeriodRange(for:calendar:)` /
`previousPeriodTotals(for:provider:)` / `previousPeriodTokenTotals(for:provider:)` (tokens only, no
pricing; used by the summary comparison line) (Today → the same wall-clock span yesterday, i.e. `now`
minus one CALENDAR day clamped to yesterday's bounds, so DST days neither overlap nor drift an hour;
7 days → the contiguous preceding window of equal length; nil when that window starts before
`eventsCutoff` or before ANY history watermark (Claude per root / floor, Codex) — folded events would make
the comparison partial — so always nil for 28 days),
`advisorTotals(in:)` (consults, usage, mean prompt size per consult), `events(from:to:)`.
`topProject(in:includeCache:)` is a one-dictionary pass for the Usage chip (the full
`projects(in:)` costs about 4.7x as much, measured, and only the Projects drill-in needs it).
`Pricing.rates(forModel:)` / `baseModelID` are memoized by model string (pure, lock-protected, capped),
and `projects` prices each event once for its project and branch rows. `ActiveSession.title`
uses `sessionTitle(for:sample:)` (the sessions-list rule; its "<project> · HH:mm" fallback uses
the first event inside the queried span). Checked in `tools/verify-store.swift` §6.

**One token definition (UI).** "Tokens" = fresh input + output, plus cache reads and writes when
`ChartIncludeCache` is on. The menu bar, Usage headline, provider bars/rows, model rows, projects,
sessions and History models all use it (`MenuView.tokens(_:)`); the headline names the unit
("tokens in/out" / "tokens incl. cache"). Dollars are always "≈ $X API-equivalent" estimates at
public list prices as of `Pricing.asOf`; unpriced Claude/Codex calls are counted ("· N calls
unpriced"), a slice with nothing priceable (local models) shows nothing, never $0. Every total that
includes calls with estimated output (`UsageBreakdown.estimatedCalls` / `Totals.estimated`) is prefixed
`~` with an explanatory `.help` (headline, provider bars and rows, model rows, project/branch rows, the
top-project chip, main/subagent rows, History models, session and active-session rows); dollar figures
built from those calls are floors and the ≈ $ line's `.help` says so.

---

## 8. Provider identity, colors, and brand marks

### 8.1 ProviderPalette — `ProviderPalette.swift`
The single source of truth for every provider color (bars, heatmap, gauges, brand
marks all read it). A plain `ObservableObject` singleton (`ProviderPalette.shared`) —
**not** `@AppStorage` — because colors must be read synchronously from non-View
contexts (`BrandMark.color`, and the headless `--snapshot`/`--menubar` binaries where
`NSApp` is nil), which `@AppStorage` can't serve.

- **Default hex (`fallbackHex`):**
  Claude `#F5942E` (orange), Codex `#34C759` (green), Ollama `#5A9EFA` (blue),
  LM Studio `#B052DE` (purple). Chosen byte-identical to the first preset swatches so a
  provider's default highlights its own swatch out of the box.
- **Persistence keys (`key(_:)`):** `ProviderColorClaude`, `ProviderColorCodex`,
  `ProviderColorOllama`, `ProviderColorLMStudio` — `#RRGGBB` strings in UserDefaults. A
  user pick overrides the default; `resetAll()` removes all four keys; `isDefault` is
  true only when all four are absent. **We never stomp a user's stored pick** — but a
  stale persisted value *does* override the code default (this bit us once: a red
  `ProviderColorCodex` survived a default change until `defaults delete`d).
- **`blend(claude:codex:ollama:lmStudio:)`** — perceptual **OKLab** mean weighted by
  each provider's share of a day's tokens (returns nil if all weights ≤0). It restores
  chroma after averaging near-complementary hues (scale factor capped at **1.6×**) so a
  mixed Claude+Ollama day doesn't collapse to grey. Pure-Swift OKLab transforms
  (Björn Ottosson), no dependency.
- **Preset swatches** offered in Settings (same 7 for every provider):
  `#F5942E, #B052DE, #5A9EFA, #34C759, #FF3B30, #FF2D80, #30C7C0` (orange, purple,
  blue, green, red, pink, teal). No `NSColorPanel` — it would dismiss the popup.

### 8.2 Brand marks — `BrandMarks.swift` + `scripts/regen-brand-marks.sh`
- `BrandMark.image(_:)` returns a tinted template `NSImage` per provider; `BrandMarkView`
  is the SwiftUI wrapper (observes the palette so a color edit re-renders).
- Marks are **base64-embedded alpha-mask PNGs**, *not* bundled resources —
  `Bundle.module` is unreliable in the bare `--snapshot`/`--menubar` binary, so
  embedding keeps every entry point identical. Tint with
  `.renderingMode(.template).foregroundStyle(color)`.
- **Regeneration pipeline** (`regen-brand-marks.sh`, don't hand-edit the base64):
  fetch Simple Icons SVGs (`claude`, `openai`, `ollama`, `lmstudio`) → rasterize with
  `qlmanage -t -s 128` → convert black-on-white to an alpha mask
  (`alpha = 255 − luminance`) in an RGBA8 `CGContext` → base64 → emit `BrandMarks.swift`.

---

## 9. The UI

`MenuView.swift` — the `MenuBarExtra(.window)` popup. Structure: an aggregate-status
**header**, an adaptive pinned **limits rail**, one fixed-height **facet body**, and a
custom bottom **tab bar**. Only the facet body changes; the popup remains 430 pt wide
and does not resize when tabs change.

### 9.1 Persistent header + adaptive limit rail
The header collapses Claude/OpenAI service status to one `operational` label when both
are healthy and names affected services when either is degraded. The limit rail sits
below it on every facet because "how close to the wall" is the primary glance.

The rail is data-driven: only available Codex primary/secondary and Claude 5h/7d
windows render. One to four cells divide the full width equally, so a missing window
leaves no hole. Display order is Codex primary → Codex secondary → Claude 5h → Claude
7d. The nearest cell (highest non-stale utilization) is marked by its tint plus a 1.5 pt
stroke in the severity color. With no windows, a single 81 pt connect/awaiting row
("Connect claude.ai / ChatGPT to show limits ›", links to Settings → Connections)
replaces the cells; it keeps the populated rail's height so the popup never resizes.

Each cell: window label (11 pt), percentage, 3 pt bar, and a 10 pt `.secondary` reset
line from `LimitRailPresentation.resetText` — `resets in 1h 59m` under 24 h, else
`resets Fri 09:00` (weekday + local 24 h time). Fill colors (`LimitColors.fill`): `<60%`
green, `60...85%` amber, `>85%` red. Percentage TEXT uses darker light-mode variants
(`LimitColors.text`: #1E7B3C / #9A5A00 / #C42B30) because the bright fills fail contrast
on white; dark mode keeps the bright colors.

**Pace line.** Claude cells whose `LimitsManager.pace(for:)` projects 100% **before the window
resets** (`reachesBeforeReset == true`) add a second 10 pt amber (`LimitColors.text(.warning)`) line under
the reset line from `LimitRailPresentation.paceText`: `→100% ~15:40` (local time; another day:
`→100% Fri 12:40`, no `~`, to fit ~85 pt at four cells; more than 6 days away: the date only, `→100% 31 Dec`,
so a weekday is never ambiguous). When the projection lands after the reset, or the reset time is unknown,
there is no pace line at all (a moment that can never happen is not shown). Nothing when pace is nil or the
cell is stale. All cells share the compact spacing (top 8, bottom 5) so labels stay aligned; the rail stays
81 pt. Fixture: `SNAPSHOT_PACE=1`.

**Stale readings.** `LimitRailReading.staleCause` (`stale` = non-nil) comes from
`LimitRailPresentation.staleCause(resetsAt:fault:now:)` (pure, `now` injected), where `fault` is the
source's `LimitSourceFault` published by the claude.ai / ChatGPT cookie managers (`fault`, next to
`errorMessage`; nil for the local Codex source). The managers keep the last `windows` on failure, so without
this the rail would show an old percentage in full color. Causes, in priority order:
1. `authentication` (401/403, missing org id, signed out): line `stale · reconnect`, tapping opens
   Settings → Connections.
2. `resetPassed` (`resetsAt` in the past with no newer reading): line `reset passed · awaiting update`
   (wraps to two lines), no reconnect prompt, tapping does nothing special (a local Codex source has nothing
   to reconnect; the next observation replaces the reading).
3. `updateFailed` (network / HTTP 5xx / parse failures): shown only once the manager is in its
   failure-backoff state (3 consecutive failures, `PollBackoff.isBackedOff`), line `last update failed`,
   tapping opens Settings → Connections. A single failed poll after wake does not gray the rail.
A stale cell renders at 45% opacity, percentage `.secondary`, is never "nearest", and the menu-bar
gauges use the same rule (`isStale`). Staleness is evaluated whenever the view re-renders; there is no
extra timer. Fixture: `SNAPSHOT_LIMITS=stale` shows all three causes.

### 9.2 The tab bar
A **custom button row** (`HStack` of `Button`s), deliberately **not** a segmented
`Picker`, because AppKit-backed pickers render as blank placeholders in `--snapshot`.
Four tabs (raw value / title / SF Symbol):

| raw (persisted) | title | icon |
|---|---|---|
| `now` | **Activity** | `bolt.fill` |
| `usage` | **Usage** | `chart.bar.fill` |
| `history` | **History** | `calendar` |
| `settings` | **Settings** | `gearshape.fill` |

Default/fallback tab `usage`; the persisted raw value `now` remains Activity for
backward compatibility.

### 9.3 Facet viewport and motion
The live facet body is a 304 pt scroll viewport; snapshot mode renders the same height
inline because `NSScrollView` is invisible to `ImageRenderer`. Tab/detail transitions
use a 150 ms ease-in-out animation and become immediate with Reduce Motion.

### 9.4 Activity (`now`) facet
- **Now**: in-flight calls first (Ollama proxy only, with spinner; provider/model/operation +
  `↑ input ↓ ~estimated-output`), then **Active in the last 15 min** from
  `activeSessions(since:)` (up to 4 rows, `+ N more`): green dot under 2 min since the last call,
  provider mark, session title (sessions-list fallback rule), project · relative time, and tokens ·
  calls in that span under the one token definition (cache counted when `ChartIncludeCache` is on, same as
  the Sessions drill-in; `ActiveSession` accumulates fresh and cache separately; `~` when any call's output
  is estimated). "Idle" only when both are empty. Loaded Ollama/LM Studio
  models follow.
- **Latest calls**: up to **8** rows from the most recent **non-shadowed** events (not
  period-scoped), found by walking `events` backwards (stops once 8 groups are complete).
  Consecutive calls with the same provider, model, session and failed/not-failed outcome collapse into
  one row (`× N`, summed tokens; running / unfinalized / succeeded do not split a group). A transcript event
  still `.running` after 5 minutes (`UsageEvent.unfinalizedAfter`; the message never received a
  `stop_reason`) is shown as `unfinalized` (tooltip: output is an estimate), not as running. Second line: operation · session title (project when no session).
  Detail `↑in ↓out` (cache in `.help`), failed state/HTTP code, accuracy marker, and a single
  call's duration/throughput.

### 9.5 Usage facet
- Default resting facet. Plain-SwiftUI Today / 7 Days / 28 Days selector.
- Large monospaced headline under the one token definition, with its unit beside it ("tokens
  incl. cache" / "tokens in/out"). Under it one 11 pt `.secondary` line: `≈ $X API-equivalent`
  (+ `· N calls unpriced`; `.help` explains list prices as of `Pricing.asOf`, subscription not
  billed this way; when the slice has estimated-output calls the `.help` also says the figure is a floor) and `▲/▼ N% vs previous 7 days` / `vs same time yesterday` (only when
  `previousPeriodTokenTotals` (tokens only, no pricing) is non-nil and non-empty; never for 28 days). They share one line when
  short (`UsageFacetLayout.moneyLines`), else stack. Hidden by Settings → "Show API-equivalent $".
- Compact provider bars lead to a provider/model detail facet. The set is
  **data-driven**: every origin enabled in Settings that has usage in the period, so
  Ollama and LM Studio appear alongside Claude Code and Codex. `splitMax` spans the
  displayed set, and because the headline counts every origin the bars now reconcile
  with it. (They previously could not: the pair was hardcoded while the headline
  summed all four.) Origins with no usage in the period are omitted rather than
  holding an empty bar open, matching `providerTotalChip`'s `calls > 0` rule.
- **Tokens over time** chart (`UsageChartMode`, default **bar**): per-**hour** for Today
  and per-**day** otherwise; `· incl. cache` in the facet header when `ChartIncludeCache`
  is on. The Bars/Line, Stacked/Grouped and Hide-weekends switches live in **Settings →
  Usage chart** (plain pills; Stacked/Grouped only when ≥ 2 providers have data in the
  period). The plot is ~85 pt tall with one provider, shrinking to a 44 pt floor (`UsageFacetLayout.minPlot`) as
  provider bars take facet height (the chip row must never clip). The slot row shows
  edge labels plus `peak <value> · <date>` (10 pt `.secondary`); the current, partial
  hour/day bar is drawn at 50% opacity; the bar plot carries a spoken summary label.
  With one provider the full-width bar collapses to a one-line legend.
- **Provider/model drill-in**: one `providerRow` per provider (Claude, Codex, Ollama, LM
  Studio), omitting providers with no calls in the period, **two lines each**: name + call count on the first line (name at natural
  width — never a fixed column, which split "LM Studio"), metrics on their own indented
  line (`↑in +cache ↓out · reasoning`, every `Text` `fixedSize()`d so wide numbers can
  never wrap mid-word). Then up to **5** per-model rows (`+ N more models` beyond that).
  **Unmetered rule:** calls observed without token data (`tokenAccuracy == .unknown`
  and zero in/out — Ollama Desktop metadata) are tracked in `Totals.unmetered` and
  displayed honestly: all-unmetered providers/models/sessions say **"tokens
  unavailable"** / **"no token data"**, mixed ones append `· N unmetered` — the UI
  never fabricates a `↑ 0 ↓ 0`. (Same rule `callDetail` applies in Latest calls.)
- Bottom chips: `fresh in/out`, `cache read`, `cache write`, and `top project` (resolved name,
  tail-truncated, + its total; taps through to the **Projects** drill-in). Below them, the top 3
  sessions of the period (dot, title, total; same ranking as the sessions drill-in) and
  `All sessions ›`. The facet is a fixed 304 pt, so `UsageFacetLayout.plan` (pure, checked in
  `verify-models`) gives the chart plot 44–85 pt and adds session rows only as far as they fit:
  typically 1–2 with one provider, none with 2+ providers (then the link only, or nothing when even
  the link does not fit; Sessions stays reachable from the Projects drill-in's `Sessions ›`).
  The bar chart carries a dashed horizontal **average** line labelled `avg 72M/day` (completed
  days; none for Today or Grouped bars).
- **Projects drill-in** (`SNAPSHOT_DETAIL=projects`): projects ranked by the headline token
  definition: total, share of period, calls, ≈ $, and its git branches nested (top 3 by tokens,
  the rest as `+ N more branches`); top 8 projects.
- **Providers drill-in, Claude:** `Main thread` / `Subagents` rows (tokens, share, calls, ≈ $),
  an `Advisor` row (consults · ≈ $ · average context · "uncached"). Advisor iteration events inherit the
  calling message's `isSubagent`, so a consult's tokens are counted in whichever thread made it (real
  data: 115 of 205 consults came from subagents); the tooltips give the main / subagent consult counts
  (`AdvisorSummary.inMainThread` / `inSubagents`). When subagents exist, one counterfactual line
  "Subagent tokens at <mainModel> rates: ≈ $Y vs ≈ $X at their own rates (estimates)" — the same
  tokens priced at list rates twice (main model's vs the models that actually ran them); nothing here is
  a bill and it is not a savings claim. Advisor consults are excluded from BOTH sides; the line is omitted
  when the main model or any compared subagent call is unpriced (`DelegationSummary.subagentCounterfactual`). Model rows: name, tokens, share of provider, then `↑ ↓ · calls ·
  N% thinking · ≈ $`; ranked by the headline definition.
- **Session drill-in**: an origin filter pill row (All / Claude / Codex / Ollama / LM Studio,
  `SessionOriginFilter`), then up to **6** sessions (`+ N more`), **ranked by the tokens
  shown** (`UsageStore.sessions(in:includeCache:)`, cache follows `ChartIncludeCache`;
  ties by recency). Row: title (tail-truncated) + total (12 pt semibold mono, `fixedSize`)
  / `project · relative time`; models and call count are in `.help`. Title: AI title →
  summary (not "This session is being continued…") → `<project> · <start HH:mm>`, never a
  bare session id. Green dot = active in the last **15 min**.

### 9.6 History facet
- **Last 6 months**: a `26×7` heatmap (`weeks = 26`), 13 pt cells, 2 pt gaps, month
  labels along the top, a provider legend, and a per-cell `.help` tooltip with the
  exact split. Cell **hue** = OKLab `blend(...)` weighted by each provider's share;
  **opacity** = `0.32 + 0.68·√(day/maxInWindow)` (0.32 floor for any non-zero day, 1.0
  at the busiest day). Zero days and future days render as faint gray / clear.
- **Models · last 28 days**: up to five models (all providers) ranked by the headline token
  definition: tokens, share, ≈ $ (or "unpriced"); `+ N more models`. Calls, in/out, cache split and
  (where the runtime reports them) the `PerformanceAggregator` medians (tok/s, TTFT) are in `.help`;
  unsupported metrics are never faked.

### 9.7 Settings facet
Five resting rows drill into one settings panel at a time:
- **Connections:** claude.ai cookie `SecureField` + Save/Disconnect; Codex method pills
  (Cookie *recommended* vs Local sessions) with the matching cookie field or status;
  Ollama daemon + proxy-listener health and **Copy Ollama env**; LM Studio
  install/version/telemetry/API-server health. Each states its actual coverage.
- **Menu bar shows:** five checkboxes → `MenuBarItems` and the gauge-style pills
  (`MenuBarGaugeStyle`). The root row's subtitle is built from the actual selection.
- **Provider colors:** seven swatches + hex field per provider, Reset.
- **Usage chart:** "Count cache in totals, chart & heatmap" and "Show API-equivalent $" toggles, chart switches (Bars/Line, Hide weekends, Stacked/Grouped),
  and legacy supporting-detail visibility controls.
- **Notifications:** Claude thresholds, Codex thresholds, Anthropic status changes,
  OpenAI status changes.

### 9.8 Legacy section preferences
Two comma-joined `@AppStorage` string sets: `CollapsedSections` (body chevron-collapsed,
header still shown) and `HiddenSections` (removed entirely, re-enabled from Settings).
The stored values are preserved non-destructively for compatibility. Resting facets
no longer stack collapsible cards; advanced visibility controls remain available in
the Usage-chart settings detail. The pinned limit rail cannot be hidden.

### 9.9 Service status and Quit relocation
Service status moved from the footer into the persistent header. **Quit TokenScope** is
the last row of the Settings root list. Root rows are separated by an explicit 0.5 pt
`Rectangle` (a `Divider()` in an overlay drew a vertical line through the list).

### 9.9a Type scale and accessibility
`MenuView` text sizes: 10 (caption, axis/unit labels), 11 (secondary), 12 (body), 13 (row
title), 15 (header, rail percentage), plus the 38 pt headline; nothing below 10 pt.
`.tertiary` is only for decoration (chevrons); section headers, axis/unit labels and notes
are `.secondary`. Rail cells, provider rows, session rows and call rows are single
accessibility elements with full-sentence labels; the bar chart and heatmap carry text
summaries; `BrandMarkView` is labeled with the provider name.

### 9.10 Snapshot rendering
`MenuView(snapshotInline: true)` renders the active facet in the same fixed 304 pt
viewport without `ScrollView`, because `NSScrollView` will not draw in `ImageRenderer`.
`SNAPSHOT_LIMITS=all|three|two|one|none` injects deterministic rail fixtures for visual
coverage without changing production data sources. It waits (up to 30 s) for
`store.replayComplete` (set by `replayFinished`), then settles 1.5 s for Codex/pollers,
instead of a fixed 8 s sleep that under-waited on a first-run backfill. Env var semantics
are unchanged. Further switches: `SNAPSHOT_DETAIL=providers|sessions|projects`,
`SNAPSHOT_PACE=1` (Claude rail cells get a pace fixture: 5h projects before its reset and shows the amber line; 7d projects after its reset and shows none), `SNAPSHOT_LIMITS=stale` (the three stale causes),
`SNAPSHOT_SCROLL=<pt>` (shift the clipped facet up to inspect below the fold),
`SNAPSHOT_TIMING=1` (prints the ImageRenderer view-render time). Usage-tab totals carry a leading `~` (+ tooltip) when any contributing
call's output is estimated (`Totals.estimated`).

---

## 10. The menu-bar label and gauge

`TokenScopeApp.swift` builds the label; `MenuBarRender.swift` composites it;
`MenuBarGauge.swift` draws each gauge; the color ramp lives in `LimitsManager`.

- **One bitmap, always.** The macOS bar drops elements from a multi-part SwiftUI label
  and forces text monochrome, so the whole label (gauges + brand marks + `%` + token
  count) is drawn once via `ImageRenderer` into a single **non-template** `NSImage`
  (non-template so its colors survive). `.fixedSize()` is required or the renderer
  truncates (`28%`→`2…`). Light/dark comes from `AppearanceWatcher` (re-renders on
  `AppleInterfaceThemeChangedNotification`; defaults to dark when `NSApp` is nil).
- **What shows** is driven by `MenuBarItems` (default `tokens`): any of the Claude
  session/weekly gauges, the Codex primary/secondary gauges (persisted ids are the
  **legacy** `chatgptPrimary`/`chatgptSecondary` even though the UI says "Codex" — do
  not rename them or you silently reset users' choices), and the daily token count.
  Token count always shows if nothing else resolves, so the bar is never empty. A live
  `↓` counter replaces it while a proxied call streams. Codex gauges read whichever
  source is active (auto-prefer cookie when connected unless the user chose local).
- **Gauge style** (`MenuBarGaugeStyle`, Settings → Menu bar shows): `dial` (default,
  dial + brand mark + `%`) or `percent` (brand mark + severity-colored `%`, no dial; light
  mode uses the darker `LimitColors.text` variants). The `5h`/`7d` suffix appears only
  when the same provider shows more than once. A **stale** gauge (source error or reset
  time passed — `LimitRailPresentation.isStale`) renders gray, evaluated when the scene
  re-renders (no timer). The bitmap's `accessibilityDescription` and the label `Image`'s
  `accessibilityLabel` read the values as a sentence
  (`MenuBarRender.accessibilityLabel`). `--menubar` dumps both styles, light and dark
  backdrops, and stale rows.
- **The gauge** (`MenuBarGauge`): a ~250° dial (start 215°, sweep 250°), 20×15 canvas,
  neutral gray track always drawn; when connected, a filled arc + needle + hub tinted
  by the percent ramp. No fill/needle when disconnected (`fraction == nil`).
- **The color ramp** (`LimitsManager.rgb/color/nsColor(forPercent:)`) — one scale,
  `LimitSeverity` (`LimitRailPresentation.swift`), shared by the rail, header bars and
  gauge: `< 60%` green `#30B85C`, `60–85%` amber `#E8981B`, `> 85%` red `#E5484D`
  (hard steps, no gradient). These breakpoints are **distinct** from the notification
  threshold bands (25/50/75/90) below.

---

## 11. Notifications

`Notifier.swift`. All local, via `UNUserNotificationCenter`.

- **Bundle-id gate (hard requirement):** `Notifier.post`/`requestAuthorization` are
  silent no-ops when `Bundle.main.bundleIdentifier == nil`. The bare
  `--snapshot`/`--menubar` binary has no bundle id, and `UNUserNotificationCenter.current()`
  raises an `NSException` there — so this gate must stay.
- **ThresholdTracker** (shared by all limit managers): fires each band **once per
  climb** and **re-arms on drop**, persisting the last-fired band in UserDefaults so a
  relaunch mid-window doesn't re-alert. A multi-band jump in one poll fires only the
  **highest** crossed band.
- **Threshold bands:** session/primary `[25, 50, 75, 90]`; weekly/secondary/sonnet
  `[50, 75, 90]`.
- **Persisted tracker keys:** `limit_notified_session`, `limit_notified_weekly`,
  `limit_notified_weekly_sonnet` (Claude); `chatgpt_limit_notified_primary`,
  `chatgpt_limit_notified_secondary` (Codex — **shared** by the local and cookie
  sources so switching doesn't double-fire).
- **Status notifications** are state-change (indicator changed after first fetch), not
  threshold-based.
- Each manager builds its own title/body/id; the tracker only decides *whether* and
  *which band*.

---

## 12. Preferences reference (every key)

All in `UserDefaults.standard` (domain `com.tokenscope`). `@AppStorage` keys are
View-bound; the rest are read directly.

### Display / UI (mostly `@AppStorage`, set in `MenuView`)
| Key | Type | Default | Meaning |
|---|---|---|---|
| `ActiveTab` | String | `usage` | selected tab (`now` remains Activity) |
| `StatsPeriod` | String | `today` | Usage period picker |
| `BarChartStyle` | String | `stacked` | chart stacked vs grouped (bar mode) |
| `UsageChartMode` | String | `bar` | usage chart: `bar` (per-provider bars) vs `line` (sparkline) |
| `HideWeekends` | Bool | `false` | weekend filter (daily views) |
| `ChartIncludeCache` | Bool | `true` | THE token definition for every surface (menu bar, headline, provider/model/project/session rows, chart, heatmap); Settings label "Count cache in totals, chart & heatmap" |
| `ShowAPIDollars` | Bool | `true` | show every ≈ $ API-equivalent figure; off hides them all (Settings → Usage chart → "Show API-equivalent $") |
| `CollapsedSections` | String (CSV) | `""` | collapsed section ids |
| `HiddenSections` | String (CSV) | `""` | hidden section ids |
| `HiddenFrontPageOrigins` | String (CSV) | `""` | origins switched off for the front-page split (`Settings → Usage chart → Show on front page`); the headline total still counts every origin |
| `MenuBarGaugeStyle` | String | `dial` | menu-bar gauge style: `dial` or `percent` |
| `MenuBarItems` | String (CSV) | `tokens` | menu-bar gauges/count: `session,weekly,chatgptPrimary,chatgptSecondary,tokens` |
| `SessionOriginFilter` | String | `all` | Sessions-list provider filter |

### Provider colors (via `ProviderPalette`, read synchronously — not `@AppStorage`)
| Key | Type | Default | Meaning |
|---|---|---|---|
| `ProviderColorClaude` | String `#RRGGBB` | `#F5942E` | Claude color override |
| `ProviderColorCodex` | String `#RRGGBB` | `#34C759` | Codex color override |
| `ProviderColorOllama` | String `#RRGGBB` | `#5A9EFA` | Ollama color override |
| `ProviderColorLMStudio` | String `#RRGGBB` | `#B052DE` | LM Studio color override |

### Sources / auth
| Key | Type | Default | Meaning |
|---|---|---|---|
| `ProxyPort` | Int | `11435` | proxy listen port |
| `OllamaPort` | Int | `11434` | Ollama upstream port |
| `IncludeCoworkSessions` | Bool | `true` | include the built-in Claude Cowork / Desktop agent-session root `~/Library/Application Support/Claude/local-agent-mode-sessions` (second root: after `~/.claude/projects`, before extras; only when the directory exists; deduped against `ExtraClaudeProjectDirs`). Treated like the primary root at launch (history replayed within the window); `audit.jsonl` files there are skipped because they duplicate the session/`subagents` transcripts. Labelled "Cowork" (`ClaudeProjectRoots.Kind`). `defaults write com.tokenscope IncludeCoworkSessions -bool false` to opt out; restart to apply. |
| `ExtraClaudeProjectDirs` | [String] | `[]` | extra Claude Code transcript roots (absolute, `~` ok) for `CLAUDE_CONFIG_DIR` sessions (`<dir>/projects`); additive to `~/.claude/projects`, deduped after `~`/path standardisation, missing dirs skipped and re-checked on the 10 s discovery pass; entries are symlink-resolved, `<dir>` is mapped to `<dir>/projects` when that exists, `/` and `$HOME` are rejected. Restart TokenScope to import existing history from a newly added root; before restart only new activity is counted. History older than the 28-day window is never backfilled for roots added later. e.g. `defaults write com.tokenscope ExtraClaudeProjectDirs -array "~/Projects/local-llm-subagents/lean-config/projects"` |
| `CodexSource` | String | `""` (auto) | `local` \| `cookie` \| `""` |
| `CodexMonitoringEnabled` | Bool | `true` | local Codex scan on/off |
| `claude_session_cookie` | String | — | claude.ai cookie (secret) |
| `chatgpt_session_cookie` | String | — | ChatGPT cookie (secret) |

### Notification toggles + tracker state
| Key | Type | Meaning |
|---|---|---|
| `limit_notifications_enabled` | Bool | Claude limit alerts |
| `chatgpt_limit_notifications_enabled` | Bool | Codex limit alerts (shared local/cookie) |
| `status_notifications_enabled` | Bool | Anthropic status alerts |
| `openai_status_notifications_enabled` | Bool | OpenAI status alerts |
| `limit_notified_session` / `_weekly` / `_weekly_sonnet` | Int | last-fired band (Claude) |
| `chatgpt_limit_notified_primary` / `_secondary` | Int | last-fired band (Codex) |

> **Cookies are session credentials stored in plain UserDefaults** (matching the
> upstream ClaudeUsageBar). A Keychain move is the obvious hardening if this graduates
> beyond personal use.

---

## 13. Runtime files and directories

- All three files below move under `$TOKENSCOPE_SUPPORT_DIR` when that env var is set
  (see "Testing" in §14); the log then lives in that directory as `TokenScope.log`.
- `~/Library/Application Support/TokenScope/usage-events-v2.jsonl` — versioned,
  compacted local-event journal for Ollama proxy, Ollama Desktop metadata, and LM
  Studio observations.
- `~/Library/Application Support/TokenScope/proxy-events.jsonl` — legacy proxy-only
  journal, read only for one-time migration when the v2 journal is absent.
- `~/Library/Application Support/TokenScope/daily-history.json` — frozen per-day
  aggregates + `completeThrough` + `codexCompleteThrough`. Outlives Claude Code's
  transcript cleanup. If absent, it is rebuilt with a one-time backfill (≤366d).
- `~/Library/Logs/TokenScope.log` — every lifecycle step (replay complete, proxy,
  limits, status, folds/backfills). **Not** per-event (that produced a 17 MB log). One
  file handle held open, serialized on a dedicated queue. First place to look when
  verifying behavior.
- **Read-only inputs:** `~/.claude/projects/**/*.jsonl` (+ Cowork `local-agent-mode-sessions` root, + `ExtraClaudeProjectDirs` roots), `~/.codex/sessions/**/*.jsonl`,
  `~/.lmstudio/bin/lms` (spawned). Codex raw logs are never modified.

---

## 14. Build, verify, install, release

```sh
swift build -c release            # compile
./build-app.sh                    # bundle TokenScope.app (Info.plist + icon + ad-hoc codesign)

# Framework-free domain/protocol/LM Studio regression suites: see CLAUDE.md
```

**Testing.** `tools/verify-store.swift` compiles the real `UsageStore` and drives it
against a scratch directory. `TOKENSCOPE_SUPPORT_DIR=<path>` (absolute or `~/…`) is
read once at startup (`AppPaths` in `Fmt.swift`) and redirects the journal, the
daily-history file AND the log (`<path>/TokenScope.log`); unset = the `~/Library`
locations. Use it for an end-to-end run against a COPY of real data:
`cp -R ~/Library/Application\ Support/TokenScope /tmp/ts-copy &&
TOKENSCOPE_SUPPORT_DIR=/tmp/ts-copy .build/release/TokenScope --snapshot /tmp/x.png`.
The 28-day "month" period is the live window; a longer history-backed view (history
holds frozen per-day aggregates only) is a follow-up.

`build-app.sh` writes the `Info.plist` (bundle id `com.tokenscope`,
`CFBundleShortVersionString` = 0.1.8, `CFBundleVersion` = 8, `LSUIElement true`),
generates the icon from `tools/make-icon.swift` if missing, and `codesign --force
--sign -` (ad-hoc). `Package.swift` is a single executable target, no dependencies.

**Verify UI before installing — always look at a snapshot:**

For a source-only checkpoint on a machine with Command Line Tools but without
full Xcode, run `CLI_ONLY=1 ./scripts/verify-redesign.sh`. This parses every Swift
source and runs the model, adaptive-rail, protocol, and LM Studio regressions;
the release build and snapshot matrix remain intentionally skipped.

```sh
.build/release/TokenScope --snapshot /tmp/menu.png
SNAPSHOT_PERIOD=month SNAPSHOT_HIDE_WEEKENDS=1 .build/release/TokenScope --snapshot /tmp/menu-28d.png
```
`--snapshot` boots the real services, waits (up to 30 s) for `store.replayComplete`, then settles 1.5 s, and renders the active
tab inline at 2× via `ImageRenderer`. Env overrides (pre-seed the matching prefs):
`SNAPSHOT_PERIOD`, `SNAPSHOT_HIDE_WEEKENDS`, `SNAPSHOT_BAR_STYLE`, `SNAPSHOT_INCLUDE_CACHE`,
`SNAPSHOT_TAB`, `SNAPSHOT_PROVIDER_{CLAUDE,CODEX,OLLAMA}`, `SNAPSHOT_APPEARANCE`, plus
`SNAPSHOT_DETAIL=providers|sessions|projects` and `SNAPSHOT_PANEL=<settings panel id>` (seeded into
`MenuView.SnapshotSeed`, never read in the real app). Switches persist in the bare binary's
`TokenScope` defaults domain between runs, so set all of them every time.
AppKit-backed controls (segmented pickers, checkboxes, `SecureField`, `ScrollView`,
`ProgressView`) render as placeholders — that's an `ImageRenderer` limit, not a bug.
The **menu-bar label** isn't in the popup: verify it with `screencapture` of the top
strip, or render offline with `--menubar out.png` (identical `MenuBarRender.image` path).
`--gauges <dir>` dumps the gauge at representative levels.

**Install (login item points at `/Applications` — re-ditto after every rebuild):**
```sh
pkill -x TokenScope; ./build-app.sh
rm -rf /Applications/TokenScope.app && ditto TokenScope.app /Applications/TokenScope.app
open /Applications/TokenScope.app
```

**Release:** bump `CFBundleShortVersionString` + `CFBundleVersion` in `build-app.sh`,
clean-build, verify (version prints, watchers start, app stays alive), zip the app, and
`gh release create vX.Y.Z TokenScope.zip`. Builds are **ad-hoc signed, not notarized**
(first launch needs right-click → Open, or `xattr -dr com.apple.quarantine`) and
**Apple-Silicon only**.

---

## 15. Footprint and efficiency invariants

It runs 24/7, so idle cost is a design constraint. Measured idle (~7.9k events in
window, 2026-06-11): ~0.2% CPU. **Re-measured 2026-10-19** (v0.1.7, ~17.7k events,
4d20h uptime): **~0.6% lifetime-average CPU**, 2.5–2.9% while a session writes; the
cost was `menuTitle` re-filtering all events with `Calendar.isDateInToday` on every
scene re-run plus unchanged-value publishes from the pollers. The lightness work below
targets ~0.2% average / ≲1% under write (not yet re-measured on an installed build).
~165 MB RSS (SwiftUI/AppKit baseline), 8 threads, log capped ~1 MB + one `.1` copy.
**CPU is the metric to guard.** Do not undo:
- **TranscriptWatcher/CodexWatcher** stat only recently-modified ("hot") files each
  second (a full stat of every file per second was ~3–20% idle CPU). The Claude watcher's
  10-tick discovery pass is incremental (`TranscriptWalk`: stat directories, list only
  changed ones; full walk only at startup and every ~5 min). Measured on this machine
  (2,005 files, 2,168 directories, `tools/bench-walk.swift`; load-dependent): old per-10 s walk
  0.107–0.132 s CPU (~1.1% of a core); new 10 s pass (directory lstat + lstat of every known
  file) 0.0048–0.0050 s (~0.05%; directories alone 0.003 s); full backstop 0.075–0.106 s every
  5 min (~0.03%).
- **UsageStore's clock timer runs only while calls are live** and stops itself when
  `liveCalls` empties — no idle wakeups recomputing the label.
- **FileLog** holds one handle open and logs lifecycle only, never per-event; pollers
  log only on change or state transition. Rotation: when the file passes ~1 MB (also
  checked at open) it is closed and renamed to `TokenScope.log.1` (replacing any older
  copy; a file >2 MB keeps only its last ~1 MB of whole lines), then a fresh file opens
  with a "log rotated" line — all on the logging queue (`LogRotator`, `PollSupport.swift`).
- **Today total** (menu-bar label): `events` is kept sorted, so `events(in:)` finds the
  window start/end with a binary search (`EventRange.firstIndex`) and filters only that
  slice; `menuTitle` reads `todayCache` keyed on the calendar day, cleared by
  `events.didSet` (every ingest/shadow/trim/fold/replay sort) and by a one-shot midnight
  timer that also bumps `now` so the label rolls over while idle.
- **Poll backoff:** `PollBackoff` (pure) / `PollScheduler` (one-shot `Timer`, 10%
  tolerance, re-arms on every fire and every success/failure report). After 3
  consecutive failures the interval doubles (60 → 120 → 240 → … → 1800 s cap; status
  300 → 600 → … 1800); one success resets. Used by Claude limits, ChatGPT limits and
  both status pollers; the backed-off state is appended to the error text the limits
  card shows ("… (retrying every 8 min)"). Ollama/LM Studio pollers are local and keep
  fixed cadences.
- **Poll cadence:** Claude limits 60 s (not 5 min), ChatGPT limits 60 s, status 300 s (all
  three back off on failure, see below), Ollama health/models 10 s, LM Studio
  health/models 30 s, transcript/codex 1 s with 0.3 s timer leeway (hot-file only; the
  180 s hot window and 10-tick full walk count ticks/wall time, not an exact 1 s
  cadence), LM Studio relaunch backoff 30 s. Don't add per-second work.
- **Publish only on significant change** (2026-07-14, fixed a ~0.2%→~2% idle-CPU
  regression): `updateRuntimeHealth` gates on `RuntimeHealth.significantlyDiffers`,
  which excludes the `lastSuccess`/`lastEvent` heartbeats — those live in a
  non-published pulse map and are overlaid by the computed `runtimeHealth` at read
  time, so the UI still shows fresh values whenever it renders. `setLoadedModels`
  Limits/status managers follow the same rule: values are assigned only when they
  differ (`LimitWindow.displayEquals` compares utilization at 0.1 pt and reset at 1 s;
  status compares indicator/summary/components/incidents). `lastUpdated` moves only on
  a changed payload, the first fetch, or recovery after a failure — **not** on every
  identical poll (nothing displays it; `OpenAILimitsManager` keeps its newest-observation
  watermark in a non-published `observedAt`). `setLoadedModels`
  gates on `LoadedModel.displayEquals`, which excludes Ollama's `expiresAt`
  keep-alive countdown (displayed nowhere). An unconditional publish re-runs the
  SwiftUI scene body and re-rasterizes the menu-bar bitmap (ImageRenderer) — at a
  10 s poll cadence that alone is ~2% CPU around the clock.
- **LM Studio spawns are skipped while the app is closed** (`LMStudioCLI.appIsRunning`,
  bundle id `ai.elementlabs.lmstudio`, checked on main — AppKit): both the
  log-stream relaunch and the status poller's two CLI invocations. The 30 s retry
  cadence itself never stops, so a wrong/renamed bundle id degrades to the old
  spawn-per-cycle behavior, never to a dead collector.

---

## 16. Do-not-regress invariants

These have each broken before. `CLAUDE.md` carries the terse always-loaded checklist;
the rationale lives here.

1. **Bundle id must stay `com.tokenscope`.** `com.baysora.tokenscope` triggers a cursed
   per-bundle-id macOS state where the `MenuBarExtra` scene self-terminates ~1 s after
   launch (clean exit 0, no crash), surviving reboots and cache clears. This is *not* a
   code bug; the only fix was changing the id. Never revert it.
2. **The events window is whole days.** Keep `eventsCutoff = startOfDay − 28d`; never a
   rolling timestamp cutoff.
3. **Shadowed events count nowhere** except the call log. Keep both runtime directions
   and the startup reconcile.
4. **Transcript dedup = `message.id:requestId`, strongest wins.** A final rewrite must
   upgrade partial usage and a stale replay must not downgrade it.
5. **Byte pre-filters before JSON decode** (`"assistant"`, `"token_count"`,
   `"session_meta"`, …) — keep them; they make the 30-day replay fast. They run as SIMD
   scans over the raw read buffer (`TranscriptIO.contains`); don't wrap every line in
   `Data` or use `Data.range`/`firstIndex` in the read loop.
6. **The proxy never rewrites response bytes**; the only mutation is forcing
   `Accept-Encoding: identity`. Gzip would blind the scanner.
7. **Skip `model == "<synthetic>"`** transcript lines.
8. **Notifications gated on a non-nil bundle id** (NSException otherwise).
9. **The tab bar is a custom button row, not a segmented Picker** (so it renders in
   snapshots). Don't "simplify" it.
10. **The menu bar takes ONE composited bitmap** (`MenuBarRender`), non-template so
    color survives; `.fixedSize()` to avoid truncation. A multi-element label renders
    only the trailing text.
11. **Menu-bar item ids keep the legacy `chatgpt*` spelling** even though the domain is
    "Codex" — renaming resets users' choices.
12. **`ScrollView` needs a fixed `.frame(height:)`** — `MenuBarExtra` sizes to the
    view's *ideal* height and a ScrollView's ideal height is ~0 (collapses the middle).
13. **Provider colors read synchronously via `ProviderPalette`**, not `@AppStorage`
    (needed in the headless binary). Never stomp a user's stored pick.
14. **Regenerate brand marks with the script**, never hand-edit the base64;
    embed, don't bundle (`Bundle.module` is unreliable headless).
15. **`glassEffect` is banned inside the popup** — it's already system glass, and
    `ImageRenderer` renders glass as opaque white. Use `.sectionCard()` (a flat fill).
16. **Privacy:** persist only operational metadata; never persist prompt/reply/tool
    content or raw provider/CLI errors. Keep LM Studio's `--filter output` boundary.
17. **Never leak the `lms log stream` child** — three layers, all required
    (28 orphans ≈ 1.6 GB accumulated before them): headless paths
    (`--snapshot`/`--menubar`/`--gauges`) never start the LM Studio services
    (side effect: snapshots show LM Studio's not-started default row — expected);
    `applicationWillTerminate` **and** a SIGTERM `DispatchSource` (our own install
    flow uses `pkill -x TokenScope`) call `lmStudio.stopAndWait()` before exit;
    `ProcessReaper.reapStaleLMStudioLogStreams()` runs once at startup, killing
    only launchd-adopted (`ppid == 1`) processes matching the stream's stable
    argv core (covers SIGKILL/crash; a live instance's child or a user's
    shell-run `lms` never matches).
18. **Publish gating stays** (§15): `significantlyDiffers`/`displayEquals` gate
    `runtimeHealth`/`loadedModels` publishes; heartbeat timestamps and
    `expiresAt` are deliberately excluded from the comparisons. If code ever
    needs to *react* to heartbeat changes, subscribe to something else — they no
    longer publish.
19. **Desktop/proxy shadow gates** (§7.4): completion-within-4s + model (empty
    Desktop side wildcards) + start containment. Do NOT reintroduce start
    *equality* or a duration gate — the DB row start lags the request start by
    unbounded prompt-eval time, and those gates silently double-counted every
    routed GUI chat.

---

## 17. Known limitations

- **Direct-to-Anthropic calls have no mid-call live counter** — the API reports usage
  only at completion. Live streaming numbers require routing through the proxy.
- **Proxy events carry no session identity** — they group under "Ollama (direct)".
- **Ollama Desktop token counts are not meterable** — its DB exposes completed-call
  metadata but no runtime token counts. TokenScope shows those calls, model, and
  duration as `tokens unavailable`; exact counts still require the proxy.
- **LM Studio history begins at first observation** — no backfill before first launch;
  events persist thereafter; a `lms`
  older than v0.3.26 (no `--source model --stats`) means the provider stays off.
- **Heatmap hue/intensity trade-off** — a heavy single-provider day and a light mixed
  day can look similar; the tooltip carries the exact split.
- **claude.ai / ChatGPT limit endpoints are unofficial** — they may break without
  notice; cookies expire; ChatGPT's UA must match the cookie's origin browser.
- **Fast-follows (documented, not built):** LM Studio history backfill from
  `~/.lmstudio/conversations/*.json`; dedup if Claude Code/Codex are pointed *at* LM
  Studio (double-count risk); Gemini and an in-app updater (roadmap).

---

## 18. Module index

| File | Responsibility |
|---|---|
| `TokenScopeApp.swift` | `@main` dispatch, `AppServices` wiring, `MenuBarExtra` scene, menu-bar image assembly, `--snapshot/--gauges/--menubar` |
| `Models.swift` | `UsageOrigin`, `EventSource`, `UsageEvent`, `LiveCall`, `Totals`, `SessionAgg`, `StatsPeriod`, `DayStat`, `DayAgg` |
| `UsageFacetLayout.swift` | pure height budget for the Usage summary facet (plot 44–85 pt, session rows) |
| `UsageStoreInsights.swift` / `UsageBreakdown.swift` | on-demand totals/delegation/projects/active sessions/previous period/advisor; see §7.9 |
| `Pricing.swift` | API-equivalent list prices + `Pricing.cost(of:)` (nil = unpriced); see §7.8 |
| `ProjectResolver.swift` | cwd → git-root project name (worktrees folded, cached) |
| `TranscriptWalk.swift` | incremental per-root transcript discovery (dir-mtime pruned) |
| `LimitRailPresentation.swift` | pure adaptive-rail ordering, nearest selection, and limit severity thresholds |
| `UsageStore.swift` | event window, history, backfill, shadowing, dedup, aggregates, persistence, clock |
| `TranscriptWatcher.swift` | Claude Code transcript tail + session titles + backfill |
| `CodexTranscriptWatcher.swift` | Codex session-log tail (token_count/rate_limits) + backfill |
| `OllamaProxy.swift` | transparent TCP relay + connection handling |
| `HTTPRequestScanner.swift` / `HTTPIdentityEncodingRewriter.swift` | request attribution + split-safe identity-encoding rewrite |
| `HTTPResponseFramer.swift` / `ResponseScanner.swift` | HTTP transport framing + Ollama/Anthropic/OpenAI/Responses usage/lifecycle parse |
| `EventReconciler.swift` / `PerformanceAggregator.swift` | strongest-observation merge + provider-neutral operational summaries |
| `LMStudioLogWatcher.swift` / `LMStudioEventParser.swift` | output-only model telemetry + privacy-boundary parser |
| `LMStudioCLI.swift` / `LMStudioStatusPoller.swift` | bounded CLI execution + LM runtime/model health |
| `OllamaStatusPoller.swift` | `/api/version` health + `/api/ps` resident-model poll |
| `PollSupport.swift` | `LimitWindow` + display comparator, `PollBackoff`/`PollScheduler`, `EventRange` binary search, `LogRotator` (Foundation-only; checked by `tools/verify-lightness.swift`) |
| `LimitsManager.swift` | claude.ai usage + the shared percent→color ramp |
| `OpenAILimitsManager.swift` | local Codex quota (event-driven `observe`) |
| `ChatGPTLimitsManager.swift` | ChatGPT web usage (cookie→bearer, defensive parse) |
| `StatusManager.swift` | Statuspage summary for Claude & OpenAI |
| `Notifier.swift` | `UNUserNotificationCenter` wrapper + `ThresholdTracker` |
| `MenuView.swift` | the entire popup UI |
| `MenuBarRender.swift` | composited menu-bar bitmap + `AppearanceWatcher` |
| `MenuBarGauge.swift` | the dial gauge drawing |
| `ProviderPalette.swift` | provider colors + OKLab blend (single source of truth) |
| `BrandMarks.swift` | base64 alpha-mask brand marks (generated) |
| `Fmt.swift` | `Fmt.compact` number formatting + `FileLog` |
| `Glassy.swift` | `.sectionCard()` flat card modifier |
| `Snapshot.swift` | `--snapshot` boot + render |

**`Fmt.compact`:** `< 1000` → raw; `< 1M` → `N.Nk` (1 dp below 100k, 0 dp to 999k);
else → `N.NNM`.

---

## 19. Licensing and attribution

MIT (`LICENSE`, © 2026 Asa Laws). Plan-limit tracking + threshold-notification logic
adapted from **ClaudeUsageBar** (MIT). Brand marks rendered from **Simple Icons**
(CC0-1.0; the CC0 covers the icon files, not the underlying trademarks). Full text in
`THIRD-PARTY-NOTICES.md`. Claude/Anthropic, ChatGPT/OpenAI, Ollama, and LM Studio names
and marks are trademarks of their owners; TokenScope is independent and unaffiliated.
```
