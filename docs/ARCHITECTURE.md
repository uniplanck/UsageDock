# UsageDock Architecture

## Product goal

UsageDock is a native macOS edge rail for live AI-product quota visibility. It is intentionally lightweight, non-activating, and glanceable: the rail stays at the left or right edge without stealing focus, while provider details appear only on hover or explicit account/settings actions.

## Provider model

The canonical hierarchy remains:

`Provider -> Account -> UsageBucket`

Current providers:

- Claude: live current-session and credential-file usage.
- Codex / OpenAI: live current-session and credential-file usage.
- Kimi: Kimi Code OAuth current-session and credential-file usage.
- Grok: official `grok login` session and the CLI subscription billing endpoint.
- Gemini: branded UI/provider slot exists; live quota acquisition is not connected yet.

A `UsageBucket` represents one independently enforced quota window or pool, for example:

- 5 hour rolling window
- weekly / 7-day window
- model-specific quota such as Fable
- extra usage / credits
- provider-defined custom windows

The UI never collapses unlike windows into one mathematically meaningless percentage. The compact rail shows the highest observed pressure for a provider; the hover detail panel shows the individual quota rows.

## Aggregation contract

UsageDock distinguishes three aggregation states:

1. `exact`: every participating bucket has compatible absolute `used`, `limit`, and unit. Aggregate = `sum(used) / sum(limit)`.
2. `unweightedAverage`: exact capacity weighting is impossible but percentages exist. This fallback is explicitly labeled and is never represented as an exact total capacity percentage.
3. `unavailable`: compatible information is insufficient.

Aggregation is scoped to the same quota identity/window. 5h, weekly, Fable/model-specific, credits, and unrelated custom windows remain independent.

## Edge rail interaction

The main rail is rendered by SwiftUI inside a borderless AppKit `NSPanel`.

Required window behavior:

- `.borderless` + `.nonactivatingPanel`
- `.floating` level
- joins all Spaces
- `.fullScreenAuxiliary`
- does not become main/key window
- persisted left/right placement
- repositions on display parameter changes

The rail is a dark glass surface with provider-branded vector icons, gradient pressure rings, hover glow, subtle material/border/shadow treatment, and compact percentage chips.

### Placement context rule

The context menu never shows a no-op placement choice:

- while docked right, only `Move to Left` is shown;
- while docked left, only `Move to Right` is shown.

The same inverse-only rule is used in the menu-bar menu.

## Hover detail panel

Hovering a provider row opens a second borderless, non-activating `NSPanel` rather than a normal activating popover.

The detail panel:

- never steals focus;
- ignores mouse events so the source rail owns hover lifetime;
- opens inward from the screen edge: left of a right rail, right of a left rail;
- aligns vertically to the hovered row and clamps to the visible screen;
- shows provider name/icon, live status, provider pressure, account count, reset countdowns, and up to six aggregated quota rows;
- renders dynamic labels such as `5h`, `1w`, Fable/model-specific labels, and provider custom/extra pools.

Because detail rows are driven by `UsageAggregate`, Claude Fable and future provider/model windows appear without hard-coding them into the rail UI.

## Context menu, Settings, and account management

Right-clicking the rail exposes:

- `Settings…`
- `Accounts` submenu
  - `Add Current Login` when a supported local provider login is discoverable
  - provider profile login where supported
  - account `Edit…`
  - account `Delete`
- inverse-only edge movement
- `Refresh Now`

Settings is owned by a retained AppKit `SettingsWindowController`; the app no longer depends on a selector being routed into SwiftUI's implicit Settings scene. Both the rail context menu and menu-bar Settings action call the same controller, which activates the app and makes the concrete settings window visible/frontmost.

`Edit…` opens that settings window, where account name, enabled state, multiplier controls, display overrides, ordering, and delete remain available.

## Brand asset boundary

Provider marks are bundled in `Assets.xcassets` as vector SVG image sets:

- Claude
- OpenAI for Codex
- Google Gemini
- Kimi
- Grok

`ProviderBrand` owns asset lookup plus provider accent gradient/glow presentation. Business/domain code does not depend on visual asset names.

## Persistence and credential boundary

`PlacementStore` persists the edge in `UserDefaults`.

`UsageStore` persists only non-secret account metadata such as:

- account UUID/provider/name
- enabled state
- account source (`currentSession`, `profile`, or the read-only Kimi `cloudSnapshot`)
- profile metadata paths created by UsageDock's authenticated profile-login flow
- per-account plan multiplier and manual/automatic mode
- per-provider Fusion-mode preference
- last cached non-secret quota buckets

UsageDock does **not** copy provider access tokens or refresh tokens into its preferences. Where a provider adapter supports refreshing an expired login, it uses that provider's existing credential file rather than storing a separate token in preferences.

A discovered local provider credential is **not** automatically registered as a UsageDock account. `Add Current Login` is an explicit user action. Additional local profiles are created only through the supported provider login flow. When the cloud config exists, the one-time Kimi migration creates Vivace or converts an existing Vivace profile, preserves its account ID and cached 5-hour/weekly buckets, and orders it before the local Kimi profiles. Deleting it later does not recreate it automatically. Unsupported legacy account-source values are discarded during migration while valid accounts are preserved.

## Plan multiplier contract

Claude and Codex accounts may carry a numeric plan multiplier from ×1 through ×999.

- Manual mode: the user types the multiplier directly in Settings.
- Auto mode: UsageDock inspects only non-secret plan/tier metadata already encoded in provider-owned credential metadata. It accepts a numeric multiplier only when metadata explicitly encodes a value such as ×5 or ×20.
- Ambiguous plan names are never guessed into numeric multipliers. For example, a Codex plan label such as `prolite` can be reported but is not silently mapped to ×5/×20.

The compact provider ring displays the resolved multiplier in a bottom-right `×N` badge. In normal mode the provider badge uses the largest enabled account multiplier. In Fusion mode enabled account multipliers are summed, so two enabled ×20 accounts render ×40.

## Live provider adapters

All acquisition conforms to `UsageProviderAdapter` and returns domain `UsageAccount` values.

### Claude

The Claude adapter resolves the official local Claude OAuth credential, queries the usage endpoint, and parses both legacy named windows and newer `limits` rows. Supported result shapes include 5h, weekly, model-scoped/Fable, and future dynamically identified windows.

Claude's 5h row follows the usage response, not a fixed plan assumption. The display layer (`UsageStore` summaries via `ClaudeQuotaDisplay`) shows `5h` (only when the latest response has a `five_hour` / `limits` `session` window), then `1w`, then `fable`; other Claude model windows stay hidden. Every refresh replaces the stored windows (`mergeRefreshedBuckets` drops windows the response no longer has), so a plan downgrade that adds 5h or an upgrade that removes it shows up on the next fetch, consistently in the menu bar, rail, hover detail, Settings rows, Fusion and the pressure value. The single plan-based exception keeps the earlier Ultra behavior: when the account's plan is Ultra, an empty 5h window (0% and no reset time) is hidden; a 5h window with real usage is shown. A rail slot set to 5h while there is no shown 5h, or to a Claude quota that is not shown, uses 1w, then fable, then Auto (1w is the all-model limit, the closest stand-in for the all-model 5h); a slot set to fable or 1w keeps it. Parsed and stored buckets keep every window. Other providers show whatever windows their responses report.

Each Claude account also stores optional plan metadata (`UsageAccount.claudePlan`: subscription type, rate-limit tier, display name such as Pro / Max 5x / Max 20x / Ultra). It comes from the non-secret `subscriptionType` / `rateLimitTier` fields of the credential the usage fetch already read (no extra Keychain access) and, on the first fetch after a sign-in and then at most hourly per account, from `GET /api/oauth/profile` with the same bearer token. A profile failure never fails the usage fetch. Settings shows it as one line ("Plan: Max 5x · 5h window", Japanese "プラン: Max 5x · 5h枠あり", always a half-width `·` with one space on each side). Without a known plan name the line reads "5h window" only when 5h exists and is omitted otherwise. The plan name is reference only, because credential metadata can lag a plan change; the response decides the 5h row.

Claude credentials first use `~/.claude/.credentials.json` or the selected profile/`CLAUDE_CONFIG_DIR` equivalent. A present provider file remains authoritative even if unreadable or malformed. If absent, UsageDock reads the Claude Code-owned item through the absolute `/usr/bin/security` executable using only `find-generic-password -s <service> -w`. The default service is `Claude Code-credentials`; profiles use the existing configuration-directory hash suffix. The child gets `/dev/null` as stdin, its stderr is discarded, and stdout is captured only in memory and parsed as JSON. It is stopped on a five-second timeout. UsageDock never calls `SecItem*` for this item and never consumes or rotates Claude Code's refresh token.

Source reads run outside the cache lock and coalesce; main-thread observers see only cached records or file existence. Missing or inaccessible sources show the existing warning indicator and can produce a rate-limited notification. Security exit statuses 36, 51 and 128, and a timeout, are treated as requiring Keychain interaction. Background recovery does not run `claude auth status` or automatically open Terminal. The Settings import button uses the same CLI reader and, on success, primes the in-memory source cache and copies only an unexpired access token, expiry and optional plan metadata to a private file. That snapshot is not a fallback for an unavailable provider file and CLI read. File-backed UsageDock state lives under `~/Library/Application Support/UsageDock/`; the directory is mode 0700 and atomically replaced files are mode 0600. Migration does not read, delete or modify the old `com.uniplanck.UsageDock.ClaudeCredentials` Keychain item. Notification authorization is requested once, and notifications are limited to one per hour. Secrets are never placed in logs, account metadata or UserDefaults. Hosted tests inject subprocess results and block the real security binary.

#### Why Keychain prompts recurred

The user reported that Claude Code created its item through `/usr/bin/security`, that a separate scheduled job can read it using that executable without a prompt, and that direct `SecItemCopyMatching` reads from UsageDock triggered prompts. Local Debug builds were verified as ad-hoc signed, with designated requirements tied to a cdhash that changed between two inspected builds. That makes an ACL approval tied to an earlier UsageDock build a plausible cause of repeated prompts. The mitigation is to use the same read-only `/usr/bin/security` route for both background reads and explicit imports. ACLs vary by machine and can still require interaction; the timeout and warning do not guarantee prompt-free access. The current CLI behavior has not been verified against a live Keychain by the hosted tests.

For optional stable local signing, create a suitable local self-signed code-signing identity using the normal macOS tools, then override signing for that build only, for example:

```sh
xcodebuild build -scheme UsageDock -destination 'platform=macOS' CODE_SIGN_IDENTITY="<name>" CODE_SIGN_STYLE=Manual
```

The project defaults remain compatible with ad-hoc builds. A stable identity does not guarantee access to another application's Keychain item; ACLs and user authorization still apply.

### Codex / OpenAI

The Codex adapter resolves the official ChatGPT/Codex auth state and queries the Codex usage endpoint. Primary/secondary/additional model rate-limit windows are converted dynamically into domain buckets rather than assuming every account has one fixed 5h + 1w pair.

### Kimi

Vivace is fetched only by the other machine and published by the Cloudflare Worker. UsageDock reads `~/.usage-widget/cloud.json`'s `read_key`, then requests `GET /u/<read_key>` from `https://usage-widget.naoyamao-world.workers.dev` with `User-Agent: usage-widget/1.0` and a 10-second timeout. The key is not written to account metadata or error messages. Only the `kimi_vivace` 5-hour and weekly windows are displayed. Missing, invalid, failed, or stale snapshots retain the last observed buckets as stale with `クラウド未取得`; they never request a local login. Settings identifies the source as `box から取得 (クラウド)`. The one-time migration runs when the config exists. No live Worker request is made by unit tests.

Allegro and other local profiles use the Kimi Code adapter, which integrates with Kimi Code credentials without taking ownership of them. A missing Kimi profile does not automatically open Terminal.

Current-session resolution:

1. read `~/.kimi-code/config.toml`;
2. resolve the managed Kimi provider base URL and OAuth credential key;
3. read the referenced credential JSON from `~/.kimi-code/credentials/`;
4. use its access token only in memory for the request;
5. if the Code token is expired, refresh it and attempt to write the result back to that same credential file.

Each Kimi profile resolves its own config and configured credential file. A profile with no usable path does not fall back to the current session, and an unconfigured directory containing multiple credential files is treated as ambiguous. During refresh, Settings warns when two Kimi logins have matching JWT `sub` or `user_id` claims; this is an advisory comparison of locally decoded, unverified claims, and it neither deletes accounts nor stores the claims in preferences.

The adapter targets the managed Kimi coding usage surface and parses:

- weekly/top-level usage summary;
- provider `limits` rows including rolling 5h windows;
- reset times;
- optional extra-usage/credit limits.

The parser accepts provider numeric fields encoded as either JSON numbers or strings and derives window labels from duration + time unit.

A direct token-bearing Kimi live probe is intentionally not part of automated verification in this environment. The local credential structure is inspected without exposing token values, while usage parsing is covered by a non-secret fixture test.

### Grok

The Grok adapter has two login-backed sources. The weekly percentage shown in grok.com Settings → Usage is preferred. The official Grok CLI billing session is the fallback. Neither path copies a token or cookie into UsageDock preferences.

Current-session resolution reads `~/.grok/auth.json`. Profile login runs `grok login` with `GROK_HOME` pointed at a UsageDock profile directory, which is the CLI's documented config-directory override. The access token stays in that CLI-owned file. UsageDock does not copy it into preferences. When the stored session includes an OIDC issuer, client id, and refresh token, an expired access token is refreshed with the standard refresh-token grant and written back to the same auth file.

Live usage is `GET https://cli-chat-proxy.grok.com/v1/billing?format=credits` with `Authorization: Bearer` and `X-XAI-Token-Auth: xai-grok-cli`. That is the endpoint the Grok CLI uses for Settings → Usage / `/usage`.

The parser follows the Grok CLI function that feeds both `/usage` and Settings → Usage (`credit_balance_from_config`):

- `config.creditUsagePercent` as used percent on a 0–100 scale when the field is present;
- otherwise `used.val / monthlyLimit.val` when that limit is greater than zero;
- otherwise 0% when `currentPeriod` is present and the monthly limit is missing or zero.

That 0% is the CLI's reading of a proto3 body. `creditUsagePercent` is a scalar, so the API omits it at zero, while zero money values still arrive as `{"val":0}`. The reset time comes from `config.currentPeriod.end`, then `billingPeriodEnd`. The window label comes from the period type or the start/end span. On-demand extra usage is shown only when `onDemandCap.val` is greater than zero.

`GET /v1/billing` without `format=credits` is not the CLI usage source. A body whose `monthlyLimit` is 0 cannot be turned into a percentage, even when `used` is nonzero, and UsageDock does not invent 0% from that ledger. `productUsage` rows are shares of the same subscription pool and are not drawn as separate CLI limits. A console API key in `auth.json` is not a consumer login. The login session is the `key` field under a scope such as `https://auth.x.ai::<uuid>`, with `expires_at` and `auth_mode` `oidc`.

The web source is an in-app `WKWebView` opened at `https://grok.com/?_s=usage`. Each Grok account gets its own persistent `WKWebsiteDataStore` identifier. The cookies that sign the page in stay in that store. UsageDock does not read them into preferences, the clipboard, or the diagnostic log. After sign-in, refresh loads grok.com in that same store and runs the page's own request:

`POST https://grok.com/grok_api_v2.GrokBuildBilling/GetGrokCreditsConfig`

The body is an empty gRPC-web data frame (`application/grpc-web+proto`). A decoded `[1,1]` value is the used percent on a 0–100 scale. `[1,5]` is the reset, `[1,4]` the period start, and `[1,7]` optional per-product messages. Known product enums are API, Grok Build, Other, Chat, Imagine, and Voice. Any other enum is labeled `Product N` until a capture confirms it. A response with no `[1,1]` percent is undecodable and is not shown as 0%. HTTP 401/403, an HTML page, or gRPC status 7 or 16 means the web session needs sign-in again. In that case the CLI reading is shown and the account status says so. Copy diagnostics copies the decoded field paths and values only.

The CLI OAuth bearer is not sent to this grok.com method. The short grok.com `/rest/rate-limits` query window is still unused.

### Gemini

Gemini is present in the domain and branded UI, but live quota acquisition remains intentionally unimplemented until a stable supported account-level quota source is selected.

## Refresh and failure semantics

`UsageStore` refreshes registered login-backed accounts (`currentSession` or `profile`) and the read-only Kimi cloud snapshot using the existing cadence. Unsupported providers remain idle.

Provider state can be:

- idle
- refreshing
- live
- partial
- failed

Authentication/credential failures clear stale live buckets where appropriate. Transient HTTP or response failures do not silently replace usage with zero, and UsageDock never fabricates provider-authenticated utilization.

## Verification contract

F12 acceptance requires:

- XcodeGen project generation succeeds;
- asset catalog compiles and links;
- all app Swift sources compile for arm64 macOS;
- app and XCTest bundle link;
- unit tests pass for aggregation, placement persistence, login-backed account persistence/migration, multiplier normal/Fusion semantics, Claude parser, Codex dynamic windows, Kimi weekly/5h/extra usage parsing, and Grok subscription-pool parsing;
- a focused AppKit regression test proves `SettingsWindowController.show()` makes the concrete settings window visible;
- source inspection confirms main and hover panels remain non-activating;
- source inspection confirms context placement is inverse-only;
- `git diff --check` and scoped whitespace checks pass;
- the latest built app launches successfully and persisted F12 account migration can be inspected without exposing credential values.

Automated pixel-level native visual QA is a separate environment capability and is not required to claim source/build/test acceptance.
