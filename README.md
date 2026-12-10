# xiaoyuzhou

`xyz-axi` is a macOS command-line interface for Xiaoyuzhou authentication, subscription inbox updates, episode recommendations, account listening history, listening stats, playback queue, playback progress updates, episode details, read-only primary comments, local 1.0.0 history snapshots, and local or remote transcripts.

## Build & Test

```sh
swift build
swift test
```

The Rust workspace is a parallel implementation under development. It supports authentication, account summaries, history (including local 1.0.0 snapshots), statistics, queue reads, inbox updates, and recommendations. Episode details, transcripts, queue changes, progress updates, and hooks remain in development; the Swift executable remains the complete implementation until cutover. Build and test the Rust workspace separately with:

```sh
cargo build --workspace --locked
cargo test --workspace --locked
```

The Rust authentication store is separate from the Swift store, so switching implementations requires a new login. Offline tests use synthetic sessions rather than system credentials.

## AXI interface

The Rust CLI offers two optional ways to provide agent context: run `xyz-axi setup hooks install` for session-start integrations in Claude Code, Codex and OpenCode, or install `skills/xiaoyuzhou/SKILL.md` as an on-demand skill. Either path may be used alone. Use `xyz-axi setup hooks status` to inspect integrations and `xyz-axi setup hooks uninstall` to remove managed entries. Add `--scope project` for project-scoped integrations; Codex's shared user feature switch remains enabled after uninstall. Codex also requires trusting the hook in `/hooks`; writing its configuration alone does not establish trust. User-scope configuration follows `CODEX_HOME` and `CLAUDE_CONFIG_DIR` when set. OpenCode uses `OPENCODE_CONFIG_DIR`, or `XDG_CONFIG_HOME` when that override is absent. Ordinary commands never install hooks.

The package targets macOS 14 or later.

Build and install the executable locally:

```sh
swift build -c release --product xyz-axi
mkdir -p "$HOME/.local/bin"
cp "$(swift build -c release --show-bin-path)/xyz-axi" "$HOME/.local/bin/xyz-axi"
xyz-axi
xyz-axi --help
xyz-axi --format json
xyz-axi --version
```

The default structured output is TOON 4.4.0; `--format json` selects equivalent JSON. Help and validation errors use the same format. Version flags `-v`, `-V`, and `--version` print only the version. Exit codes are 0 for success (including paginated account `history list` with `has_more: true` and bounded account `history summary`), 1 for an operational, auth, input/output, partial account `progress_coverage`, invalid `stats` duration, or partial/unknown local `--input` history coverage failure, and 2 for invalid arguments. If `--format` is missing, invalid, or repeated, errors use TOON.

### Authentication

`xyz-axi auth login` signs in via the Xiaoyuzhou official app QR flow (`web-api.xiaoyuzhoufm.com` + `api.xiaoyuzhoufm.com/v1/profile/get` identity cross-check) in a local interactive terminal (`TTY_REQUIRED` and exit 1 otherwise). Credentials are saved exclusively in a dedicated non-synchronizable macOS Keychain item (`kSecAttrSynchronizable = false`, `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`) paired with a cross-process generation and 401 single-refresh lock. Set `XYZ_AXI_KEYCHAIN_SERVICE` to isolate test Keychain items from the default service. Credentials, phone numbers, codes, and tokens are never accepted via CLI arguments or echoed in output.

`xyz-axi auth status` checks local Keychain state and, when credentials exist, performs a sanitized minimal read-only probe (`GET /v1/profile/get`) with single-refresh recovery on 401 and immediate circuit-breaking on terminal auth errors (`403`, challenge/slider, or expired refresh).

`xyz-axi auth logout` deletes the local Keychain item and advances the cross-process session tombstone, reporting `revocation: local_only` (no server-side revocation endpoint exists).

`xyz-axi auth login --offline [--format toon|json]` establishes a synthetic session in private temporary storage, then removes it before returning. Success describes only that invocation; ordinary commands cannot reuse the synthetic session.

### Content-first home

Running `xyz-axi` (or `xyz-axi --format json`) without a subcommand checks local Keychain state:
- When not logged in, it makes zero network requests and reports `status: not_logged_in` with next-step help.
- When logged in, it fetches a lightweight content-first summary (`total_played_seconds`, `total_played_formatted`, `queue_count`, and up to 3 `recent_history` rows) with 401 single-refresh recovery and contextual `help`.

### Subscription inbox & recommendations

`xyz-axi inbox list [--limit N] [--cursor TOKEN] [--fields ...]` fetches one paginated page of subscription updates (`POST /v2/inbox/list`, default `--limit 20`, range `1–100`) using the authenticated local Keychain session.

`xyz-axi recommendations list --kind hot|trending|new|editor|for-you [--cursor TOKEN] [--max-pages N] [--fields ...]` fetches recommended episodes from the three top-list charts (`GET /v1/top-list/get`), editor picks (`POST /v1/editor-pick/list-history`), and personalized discovery feed (`POST /v1/discovery-feed/list`), preserving cursor-loop detection and the 1–8 `--max-pages` budget guardrail (default `1`).

Both commands default to the four minimal fields `eid`, `title`, `podcast_title`, and `pub_date` (with optional `duration_seconds`, `pid`, `description`, and `rank` on recommendations via `--fields`), emit explicit `empty`, `has_more`, `next_cursor`, `stop_reason`, `description_truncated`, and contextual `help` hints, and never expose credentials or raw cursors in errors. On `recommendations list`, `rank` is populated only for chart kinds (`hot`, `trending`, `new`) and is `null` for `editor` and `for-you`. When `--fields` includes `description`, previews truncate at 1,000 characters and set `description_truncated: true` with a contextual help hint.

### History, stats, and playback queue

- `xyz-axi history list [--limit N] [--cursor TOKEN] [--fields ...]` reads account listening history (`POST /v1/episode-played/list-history`) and playback progress (`POST /v1/playback-progress/list`, batched at `<= 20` episodes per request), defaulting to 4 fields (`eid`, `title`, `podcast_title`, `progress_seconds`). Passing `--input <file>` preserves full 1.0.0 local snapshot compatibility.
- `xyz-axi history recent [--fields ...]` reads the most recent account history entry and its saved progress (or the first row of `--input <file>`).
- `xyz-axi history summary [--max-pages N]` summarizes distinct episodes, podcasts, duplicates, and coverage across up to `max-pages` (default 2, range 1–20) account pages, or summarizes `--input <file>`.
- `xyz-axi stats [--fields ...]` fetches `GET /v1/profile/get` and `GET /v1/user-stats/get?uid=...`, reporting `total_played_seconds`, `total_played_formatted`, and `total_played_status` (strictly distinguishing `0` from `missing`, `explicit_null`, and `invalid_value`, without exposing raw `uid`).
- `xyz-axi queue list [--limit N] [--fields ...]` reads `POST /v1/playlist/pull`, resolves `GET /v1/episode/get?eid=...` and `<= 20`-per-batch `/v1/playback-progress/list`, and computes `remaining_seconds` only when both `duration` and `progress` are present and valid (never coercing unknown values to zero).
- `xyz-axi queue add <eid>` and `xyz-axi queue remove <eid>` idempotently update the playback queue via `POST /v1/playlist/patch` with `sha` optimistic locking (`x-jike-device-id` and `x-jike-device-name`), read-back verification after `ACK`, bounded retries on HTTP 409/`FIX`/`REJECT`, and exit `0` `noop` when already in the target state.
- `xyz-axi progress set <eid> --seconds <N>` resolves episode `pid` via `GET /v1/episode/get?eid=...` and updates playback progress via `POST /v1/playback-progress/update` with an RFC 3339 `Local-Time` header (rejecting invalid IDs or non-integer/negative `--seconds` with exit `2`).

### Local history snapshots (`--input`)

`xyz-axi history list --input export.json` reads an existing 1.0.0 export without changing it. It retains file order and duplicates, and shows matching saved progress without treating unknown values as zero. The result identifies the local snapshot, file row count, display truncation, and history-source coverage; the file count is not an account total. Partial or unknown history coverage returns available rows and exits 1. `--limit` defaults to 20 and accepts 1–100; `--fields` selects comma-separated `eid`, `title`, `podcast_title`, `progress_seconds`, and `progress_status`. Input must be a regular file, with no symbolic links in its path, at most 10 MiB. No network lookup or account access occurs.

`xyz-axi history recent --input export.json` shows only the first history row in file order and any matching saved progress, with the same snapshot and coverage fields. An empty snapshot returns no rows; a missing ID or progress does not select a later row or become zero. It accepts `--fields` but not `--limit`.

### Episode details and primary comments

`xyz-axi episode view <eid> [--full]` retrieves episode metadata and sanitized `shownotes` and `description` via `GET /v1/episode/get`. By default, `description` and `shownotes` are truncated to 1,000 characters with total character counts (`description_characters`, `shownotes_characters`) and a `--full` hint when truncated; `--full` returns the full sanitized text.

`xyz-axi episode comments <eid> [--limit N] [--cursor <token>] [--order hot|time|timestamp] [--fields ...]` reads primary comments via `POST /v1/comment/list-primary` (read-only). `--limit` defaults to 20 (range 1–100), `--order` defaults to `hot`, and `--cursor` accepts the opaque `next_cursor` token from the prior page. `--fields` selects from `id`, `author_nickname`, `text`, `like_count`, `reply_count`, `pinned`, and `created_at`.

### Local and remote transcripts

`xyz-axi transcript view|search|export` accepts either `--input <file>` (local file) or `--eid <eid>` (remote episode transcript, mutually exclusive with `--input`).

For `--eid <eid>`, `xyz-axi` fetches episode metadata (`GET /v1/episode/get`, resolving `transcriptMediaId`, `transcript.mediaId`, or `media.id`), requests the transcript URL (`POST /v1/episode-transcript/get`), and downloads the transcript JSON using an independent uncredentialed HTTPS client (`XYZAXITranscriptCDNClient`, limited to 10 MiB, with proxies, cookies, caches, and HTTP redirects disabled and zero account/device headers attached). Missing `transcriptMediaId` (`TRANSCRIPT_MEDIA_ID_MISSING`) is reported distinctly from episodes without a transcript (`TRANSCRIPT_NOT_AVAILABLE`).

For local files, provide a UTF-8 JSON array of objects with nonnegative integer `startMs` (milliseconds) and `text` fields. Input must be a regular file, not a symbolic link, and is limited to 10 MiB. Segments are sorted, equal timestamps are merged in input order, and empty or control-only text is removed. No URL is fetched for `--input`. For example:

```sh
xyz-axi transcript view --input transcript.json
xyz-axi transcript view --eid <eid> --from 600 --to 900 --full
xyz-axi transcript search 'keyword' --eid <eid> --context 1 --limit 20
xyz-axi transcript export --input transcript.json --output transcript.md
xyz-axi transcript export --eid <eid> --output transcript-copy.json --file-format json --format json
```

Time bounds are seconds and the interval is `[from,to)`. View defaults to the first 1,000 characters and reports truncation; `--full` removes that limit. Search is case-sensitive literal text; context counts adjacent segments within the requested interval and limit counts matching segments. Export writes a private new file atomically and refuses any existing destination. Markdown uses millisecond timestamps; JSON uses the same `startMs` and `text` input schema. `--file-format` controls the file independently of stdout's `--format`.

For an agent that supports on-demand skills, copy `skills/xiaoyuzhou` into its skill directory. No session hook is installed. See [compatibility](docs/compatibility.md), [API research](docs/api-research.md), and the [capability ledger](docs/endpoints.yaml) for scope and evidence.

### History summary

`xyz-axi history summary --input <file>` summarizes only rows in an explicit local export. It reports distinct episode and podcast IDs, missing IDs, repeated ID occurrences after the first, and history coverage. Counts are not account totals; no listening duration or date is inferred. Partial or unknown coverage exits 1.

## Legacy snapshot compatibility

Existing 1.0.0 JSON snapshots produced by earlier `xyz-export` versions remain readable. This release no longer builds or supplies the `xyz-export` executable: its `login` and `export` commands are unavailable in new builds, and `xyz-axi` does not generate new history snapshots. Existing files and installed binaries are not changed. The `XiaoyuzhouExporterCore` library and its regression tests remain available. See [compatibility](docs/compatibility.md) for details.
