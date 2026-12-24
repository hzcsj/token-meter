<p align="center">
  <img src="Resources/AppIcon.png" width="160" alt="TokenMeter app icon">
</p>

<h1 align="center">TokenMeter</h1>

<p align="center">
  A native macOS menu bar app for tracking local AI coding token usage, estimated cost, and Codex quotas.
</p>

TokenMeter shows local usage across Codex, Qoder and Antigravity by model family. It runs without a Dock icon, refreshes automatically, and keeps usage processing on the Mac.

## Features

- Tracks Codex usage and model-aware estimated cost from local sessions, including side and temporary chats found only in the local SQLite log database.
- Imports Claude Code and OpenCode history once, preserving daily tokens, calls and cost.
- Tracks named Qoder models in default and enterprise mode across persistent desktop sessions, automations, CLI sessions and subagents. Skips routing tiers and messages without token usage.
- Counts completed Antigravity Desktop and CLI model steps. Gemini and Claude costs are API equivalents, not charges against a subscription.
- Shows the official Antigravity 5H and 7D remaining allowance separately for each model group when the signed-in `agy` CLI reports it. Token tracking works without the CLI.
- Refreshes the official Codex main quota every five minutes while locally active, every 30 minutes while idle, and on menu open with a shared 60-second debounce.
- Aggregates daily, weekly, monthly, and all-time token counts, calls, and cost.
- Hover over tokens, calls or cost to see GPT, Gemini, Claude, Qwen, GLM, DeepSeek, MiniMax, Kimi, Ling and Step across clients. Active families are sorted by tokens in the selected period. Unidentified models appear last under `Other`. Each model keeps its own pricing.
- Codex and Antigravity quotas share percentage, reset countdown and cycle-time columns. Either can appear without the other. [Antigravity quotas](https://antigravity.google/docs/plans/) are specific to that product, not a Google AI plan balance.
- A full Antigravity 5H window shows 100% without a countdown; the CLI can return a moving five-hour deadline while it is idle. Once any quota is used, the reported deadline is shown. A full-looking window whose deadline stays unchanged across two reads at least 30 seconds apart is treated as started, and its countdown appears. After a temporary query failure, unexpired readings from this run are marked “上次读取” for at most 45 minutes from the last success; unverified accounts and successful empty replies clear them.
- Uses incremental caches for quick refreshes after the first scan.
- Supports USD and CNY price tables through `Resources/pricing.json`.

## Requirements and compatibility

| Requirement | Support |
| --- | --- |
| macOS | macOS 13 Ventura or later |
| GitHub Release CPU support | Universal binary: Apple Silicon (`arm64`) and Intel (`x86_64`) |
| Source build tools | Xcode Command Line Tools with Swift 5.9 or later |

TokenMeter is a menu bar app (`LSUIElement`) and does not show a Dock icon.

## Install

### 1. Download from GitHub Releases

1. Open the [TokenMeter Releases page](https://github.com/hzcsj/token-meter/releases).
2. Download the release's `TokenMeter-v<version>-macos-universal.zip` and `SHA256SUMS`.
3. Optionally verify the download from the directory containing both files:

   ```bash
   shasum -a 256 -c SHA256SUMS
   ```

4. Unzip the archive and move `TokenMeter.app` to `/Applications`.
5. Open TokenMeter. Use **设置与退出…** to control **随系统启动**, or quit with `⌘Q`.

See [Signing, notarization, and Gatekeeper](#signing-notarization-and-gatekeeper) before the first launch.

### 2. Build and install from source

```bash
git clone https://github.com/hzcsj/token-meter.git
cd token-meter
bash scripts/install.sh
```

The source installer builds for the current Mac architecture, installs `/Applications/TokenMeter.app`, and creates the `io.github.hzcsj.tokenmeter` LaunchAgent. First installs enable login start by default. Later installer runs preserve an explicit disabled choice made in the app. Upgrading also removes the legacy `com.user.tokenmeter` LaunchAgent to prevent duplicate processes.

To create a release bundle without installing anything or changing `launchctl` state:

```bash
bash scripts/package.sh --arch universal --output-dir dist
```

This produces `dist/TokenMeter.app` and `dist/TokenMeter-v3.1.0-macos-universal.zip` without writing to `/Applications`.

## Signing, notarization, and Gatekeeper

The packager applies an ad hoc signature to the complete app bundle and verifies it after copying. These builds have no Apple Developer ID signature or Apple notarization. Gatekeeper may block the first launch of a downloaded build.

Do not disable Gatekeeper globally. In Finder, Control-click `TokenMeter.app`, choose **Open**, then confirm **Open**. If macOS still blocks the app, review it under System Settings → Privacy & Security.

## Privacy

TokenMeter scans supported logs and databases locally and read-only:

- Codex and Qoder JSONL logs are opened for local parsing only. Claude Code logs are read during the one-time history import.
- Antigravity reads the canonical `brain/<conversation>/.system_generated/logs/transcript.jsonl` in `~/.gemini/antigravity/` and `~/.gemini/antigravity-cli/`. Exported copies, prompts and thinking text are not used to compute usage. Quotas come from `agy usage --json` with its existing sign-in, never inferred from token volume.
- Codex, OpenCode and the optional AI Panel usage index are opened in read-only mode. TokenMeter leaves their SQLite databases and WAL files unchanged.
- Token usage, prompts, logs, and derived cost data are not uploaded by TokenMeter.
- The incremental usage cache remains local under `~/Library/Caches/token-meter/`.
- Quota refresh delegates to the installed official Codex app-server using its existing authentication. TokenMeter never reads credential files, starts a login flow, or stores account identifiers. The official client contacts its account service; only quota values are cached locally.

The app contains no telemetry or analytics service. Its bundled pricing table is local.

## How it works

On the first launch of 3.0.1 or later, TokenMeter imports Claude Code history from `~/.claude/projects/**/*.jsonl` and OpenCode history from `~/.local/share/opencode/opencode.db` (or `OPENCODE_DB_PATH`). Each completed import freezes daily totals and family breakdowns in `~/Library/Application Support/TokenMeter/` as `claude-history-v1.json` and `openCode-history-v1.json`. These files contain no prompts or request identifiers. Removing an archive permits another import on the next launch. A failed import retains the previous snapshot and retries on the next launch.

Every five minutes TokenMeter refreshes active sources.

1. Scan Codex sessions in `~/.codex/sessions/**/*.jsonl` and supplement them with deduplicated side or temporary chats from `~/.codex/logs_2.sqlite`.
2. Read completed model steps from Antigravity. Uncached input, cache reads and output are counted separately. Recorded output already includes reasoning.
3. Scan Qoder project JSONL files and their `<session>/subagents/*.jsonl` files under `~/.qoder/projects/`. The first scan includes existing history. Later scans update changed files and deduplicate requests across sessions. Input already includes cached tokens. CLI sessions started with `--no-session-persistence` are excluded.
4. Calculate cost using each record's date and the bundled price table. Combine these daily totals with archived history for the day, week, month and all-time views.

If the app can list Qoder sessions but macOS denies reading a main log, TokenMeter can use the matching Qoder counters in AI Panel's local `~/.r2c/logs/session-capture.db`. It reads only request accounting fields in `session_model_usage`. Fallback covers only indexed requests. Subagent requests absent from AI Panel cannot be recovered from this index. A readable log with no usage stays empty. Routing tiers are always excluded.

For Qoder selections that need a model name, TokenMeter checks existing Stop metadata in the matching workspace and shared session directories under `~/.qoder/logs/sessions/`. It matches the session, selection and turn. An index row without a turn requires a unique match within that session. When a subagent has neither a turn ID nor its own diagnostic directory, its selection must match a unique model in the parent session. Stop events supply names only. Repeated events add no usage. Unrecognized names are stored as local keyed digests and can be resolved after an upgrade if the diagnostic records remain available. Conflicting evidence stays excluded. No additional hook or remote lookup is required.

Version 3.1.0 checks the previous Qoder caches against daily totals, then rescans visible sessions once. The first import for a blocked session is limited to the remaining index and cached records. TokenMeter saves de-identified counters in `~/Library/Application Support/TokenMeter/qoder-history-v2.json`. It retains request digests, timestamps, token counts, public model names and local correlation digests. It omits prompts, raw identifiers, paths and diagnostic text. Confirmed usage survives log rotation and deletion of the original conversations. Old caches stay in place for rollback. A missing or damaged history that cannot be reconciled keeps the previous Qoder summary visible. [Pricing audit for 3.1.0](docs/pricing-2026-12-24.md).

On startup, the last complete local-usage summary is restored immediately while scans refresh in the background. Summary snapshots are keyed by the bundled pricing catalog. Qoder re-estimates retained requests at their original timestamps when the catalog changes. First launches and missing/corrupt snapshots show a loading row rather than hiding usage or displaying a false zero; completed empty scans show an empty state. Incremental caches and summary snapshots are saved atomically. Open menus keep their current rows until closed to preserve menu tracking and settings interactions.

Codex quotas refresh separately every five minutes while active and every 30 minutes while idle, using the installed Codex/ChatGPT desktop app or Codex CLI. Activity is inferred locally from session-file modification times and recent thread-scoped inference/tool events in the read-only log database, with a five-minute lookback. This detection never starts a client or network request; a running desktop app or threadless account-client housekeeping does not count as activity. A one-minute local timer checks the schedule and keeps reset countdowns current. Startup performs one read; wake follows the active/idle cadence. Opening the menu requests a read on demand, with one rolling 60-second debounce shared by all triggers, including failures. In-flight reads are not duplicated.

Both the nested `codex-cli/CodexCLI.app` layout and legacy desktop layouts are discovered on every attempt, including under launchd's minimal PATH. Only the official `codex` bucket is selected; auxiliary/Spark buckets cannot replace it. A successful live read takes priority. If a read fails, a newer valid local main-bucket observation with the same plan can replace the cached observation, including its entire set of reset windows. Old caches cannot permanently mask new local records. Signed-out, API-key-only, Free, and Go accounts show usage without quotas or login prompts; logs alone do not establish an active subscription. These accounts use the 30-minute background cadence even during local activity; menu-open checks can still detect a later normal login. Fixed error categories are recorded in macOS unified logging without account data or raw RPC responses. Local usage tracking does not require Codex authentication or a subscription.

## Pricing

Model prices are defined in `Resources/pricing.json`:

- `models_usd_per_mtok` contains Claude, Gemini, Qwen, GLM, DeepSeek, and other model rates; CNY entries declare `currency: "CNY"`.
- `codex_models_usd_per_mtok` contains Codex/GPT rates.
- `qoder_models` maps legacy Qoder selections to catalog IDs. Named versions retain their identity and use exact prices or a supported same-tier estimate. Unpriced usage displays a pending price or a lower bound. [Qoder pricing and historical estimates](docs/pricing-2026-12-21-qoder.md)
- `long_context_threshold` and `long_*` contain optional long-context rates.
- `cache_write` and `service_tier_multipliers` describe Codex cache writes and per-model `fast`/`priority`/`ultrafast` rates.

Virtual costs use official on-demand API rates, including past promotions at the time of the request. GPT-5.6 Sol uses its verified post-promotion rates from December 1, 2026. Batch/Flex discounts, regional uplifts, and time-based cache-storage charges are excluded. Sonnet 5 remains $2/$10 per million input/output tokens; its planned September increase was canceled. Models whose names contain `dogfooding` are counted but remain free.

The September 5, 2026 catalog adds GPT-6 Astra and Claude Fable/Mythos 5.1. GPT-6 Astra costs $10 input / $1 cache read / $12.50 cache write / $50 output per million tokens, with long-context rates above 272K input tokens and 2× API Fast/Priority rates. Fable/Mythos 5.1 cost $10 input / $50 output with $0.25 cache reads; their 5m/1h cache-write rates remain $12.50/$20. Sources: [OpenAI pricing](https://developers.openai.com/api/docs/pricing), [OpenAI changelog](https://developers.openai.com/api/docs/changelog), and [Anthropic pricing](https://platform.claude.com/docs/en/about-claude/pricing).

### Historical pricing

The September 23, 2026 catalog adds Claude Opus 5.5 ($4 input / $20 output / $0.20 cache read / $5 5m cache write / $8 1h cache write per million tokens), GPT-6 Sol ($2 input / $10 output / $0.20 cached input / $2.50 cache write), and GPT-6 Luna ($0.10 / $0.50 / $0.01 / $0.125). GPT-6 Sol/Luna use long-context rates above 272K input tokens and 2× API Fast/Priority rates in Codex. Opus 5.5 uses standard rates throughout its context window. Sources: [Anthropic pricing](https://platform.claude.com/docs/en/about-claude/pricing), [OpenAI pricing](https://developers.openai.com/api/docs/pricing), [GPT-6 Sol](https://developers.openai.com/api/docs/models/gpt-6-sol), and [GPT-6 Luna](https://developers.openai.com/api/docs/models/gpt-6-luna).

The September 29, 2026 catalog adds Sonnet 5.5, Gemini 3.7/3.8 Flash, Qwen3.8 and GLM-5.3 mappings. Gemini promotions and DeepSeek peak/off-peak prices now follow each request's timestamp. Existing OpenAI/Anthropic rates, fallback choices, and historical revisions are retained. Newly recognized model IDs are recalculated at their own rates instead of their previous fallback estimates. See the [pricing audit](docs/pricing-2026-09-29.md) for rates, sources and known estimation boundaries.

The October 2, 2026 catalog adds GPT-6.1 Sol to both the general and Codex catalogs: $2 input / $0.10 cache read / $2.50 cache write / $10 output per million tokens. Above 272K input tokens, the full request uses $4 / $0.20 / $5 / $15. Codex Fast/Priority use 2× these API rates. GPT-6 Sol retains its original $0.20 short-context cached-input price, and existing historical revisions are unchanged. Previously unrecognized GPT-6.1 Sol records are recalculated at their own prices when cost caches rebuild. Sources: [OpenAI pricing](https://developers.openai.com/api/docs/pricing) and [GPT-6.1 Sol](https://developers.openai.com/api/docs/models/gpt-6.1-sol).

The October 8, 2026 catalog adds Haiku 5.5, including its higher rates for prompts over 100K tokens, and applies Sonnet 5.5's October 7 cache-read reduction from $0.20 to $0.10 per million tokens. Older Sonnet records keep their original rates. Codex GPT-6 Astra records explicitly marked `ultrafast` use 6× API rates from its September 29 launch; Standard and Fast remain unchanged. See the [October 8 pricing audit](docs/pricing-2026-10-08.md) for provider checks and estimation boundaries.

The October 11, 2026 catalog adds GPT-6.1 Sol's explicit Ultrafast tier at 6× standard API rates from October 8. Gemini 3.5 Flash follows its October 8 automatic migration to 3.6: $0.75 input / $3.75 output / $0.075 cache read per million tokens through December 31, then $1.50 / $7.50 / $0.15 from January 1, 2027. Pre-migration Gemini records and pre-launch Sol tier estimates retain the complete previous entries. Standard/Fast Sol prices and Gemini Flash-Lite are unchanged. See the [October 11 pricing audit](docs/pricing-2026-10-11.md) for sources and scope.

The October 26, 2026 catalog adds Gemini 4 Argon: $2 input / $10 output / $0.10 implicit cache read per million tokens through November 30, then $4 / $20 / $0.20 from December 1. There is no separate long-context tier. Existing model entries and historical segments are unchanged. See the [October 26 pricing audit](docs/pricing-2026-10-26.md) for provider checks and estimation boundaries.

The November 6, 2026 catalog adds GPT-6.1 Terra to both general and Codex mappings: $1 input / $5 output / $0.05 cache read / $1.25 short cache write per million tokens. Above 272K input tokens, the full request uses $2 / $7.50 / $0.10 / $2.50. Explicit Codex Fast/Priority uses 2× API rates; no Ultrafast rate is inferred. Existing model prices and historical segments remain unchanged. See the [latest pricing audit](docs/pricing-2026-11-06.md) for official sources, provider rechecks and the updated GPT-5.6 Sol promotion notice.

`price_history` stores prior rates with exclusive `effective_until` cutoffs. Claude, Codex, and OpenCode pass each usage record's timestamp to the pricing engine; the earliest matching cutoff is selected after resolving the exact model or longest variant prefix. Only models listed in a revision are overridden, so a new model never inherits an unrelated old fallback.

- Terra/Luna retain prior prices before July 30, 2026.
- Sol (including the `gpt-5.6` alias) retains $5/$30 before August 21, then uses $4/$20.
- From July 30, GPT-5.6 `fast` and `priority` both use 2× API rates. Earlier catalog estimates are retained.
- Official announcements specify dates without an exact time; cutoffs use 00:00 UTC (08:00 Asia/Shanghai).
- Gemini 3.6 retains earlier estimates before the September 29 catalog adoption date; Flash introductory pricing expires on January 1, 2027. Exact official DeepSeek change instants override the date-only convention.
- `time_schedules` applies DeepSeek weekday peak hours, off-peak multipliers and the 2026–2027 Chinese holiday calendar in provider timezones, never the local computer timezone. Later years require a catalog update.

When updating an existing price, append a dated revision containing the **complete previous rate entry** before editing the current table; never overwrite earlier revisions. The catalog fingerprint automatically invalidates cost caches. A rebuild uses event-time prices, not today's prices for all records. Existing cache files are left intact. Earlier unverified price history retains the previous catalog baseline; correcting a missing model or a counting bug can still change past estimates. These are virtual API-equivalent costs, not subscription bills. Provider-specific verification dates are recorded in `_meta.provider_last_verified`.

Version 0.2.12 reads both plain `.jsonl` and compressed `.jsonl.zst` Codex rollouts in active and archived session directories. Streaming decompression is built into the app; no external tools or extracted files are required. Unchanged rollouts use the incremental cache, and unchanged caches are not rewritten. Historical totals still reflect local source files, not a separate permanent ledger. See the [archive compatibility notes](docs/codex-archive-recovery.md).

The November 13 catalog adds Fable/Mythos 5.2, Gemini 4 Carbon and Hydrogen, plus dated Gemini 2.5 Pro migration rates. Existing historical prices are preserved. See the [November 13 pricing audit](docs/pricing-2026-11-13.md).

The November 18 catalog (0.2.13) adds GPT-6.2 Astra/Sol to general and Codex mappings, including long-context prices and the dated Ultrafast promotion. It also adds Qwen4 Max and updates Qwen3.7 Plus pricing while preserving earlier estimates. See the [November 18 pricing audit](docs/pricing-2026-11-18.md) for official sources, Pacific-time boundaries and scope.

The [November 25 pricing audit](docs/pricing-2026-11-25.md) adds Gemini 4 Neon and extends DeepSeek holiday pricing through 2027. Subscription quota is independent of these API-equivalent estimates.

The [December 7 pricing audit](docs/pricing-2026-12-07.md) adds Qwen4-35B-A3B and GLM-5.4, and archives the previous GPT-5.6 Sol promotion.

The [December 14 pricing audit](docs/pricing-2026-12-14.md) adds GPT-6.3 Astra to the general and Codex mappings, with long-context rates and 2× Fast/Priority and no Ultrafast tier.

## Development

```bash
swift test
swift build -c release
bash -n scripts/*.sh
```

Release metadata is centralized in `scripts/app-config.sh`. A Git tag must match the configured app version before the release workflow packages and retains its release assets. Publishing the public GitHub Release remains a separate, explicit step.

Before every version update, recheck the catalog providers' official pricing and record the results in `docs/`, including releases primarily about fixes or performance. Bundle confirmed mapping/rate changes with dated historical protection. If no prices changed, leave the pricing JSON unchanged to avoid unnecessary cache rebuilds. This is a release-time check, not background network polling by the app; see `AGENTS.md`.

## Uninstall

```bash
launchctl unload ~/Library/LaunchAgents/io.github.hzcsj.tokenmeter.plist 2>/dev/null || true
rm -f ~/Library/LaunchAgents/io.github.hzcsj.tokenmeter.plist
rm -rf /Applications/TokenMeter.app
rm -rf ~/Library/Caches/token-meter/

# Legacy pre-v0.1.0 LaunchAgent cleanup, if still present
launchctl unload ~/Library/LaunchAgents/com.user.tokenmeter.plist 2>/dev/null || true
rm -f ~/Library/LaunchAgents/com.user.tokenmeter.plist
```

## License

[MIT](LICENSE)
