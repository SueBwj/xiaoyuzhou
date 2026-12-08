# xiaoyuzhou

macOS local read-only personal record exporter for Xiaoyuzhou (`xyz-export`).

## Scope & Guarantees

- **Read-only local CLI**: Exports subscriptions, collected episodes, collected comments, playback history, and per-episode playback progress into a single private (`0600`) JSON file.
- **Explicit interactive login**: `login` requires a local interactive terminal and hides both the phone number and SMS code. If Xiaoyuzhou requires a slider, request the code in the official app and use `login --use-app-code`. The CLI saves tokens in a dedicated non-synchronizable macOS Keychain item only after verification succeeds.
- **Credential reuse & single-refresh**: `export` reuses saved Keychain credentials without sending SMS, refreshes at most once on explicit token expiry (`401`), atomically replaces full credentials before retrying once, and stops on `403`, challenges, unreadable credentials, or refresh failure.
- **Locked-down HTTPS transport**: Allows only fixed `POST` endpoints on `api.xiaoyuzhoufm.com` (login, refresh, and five read queries), with proxies and HTTP redirects disabled.
- **Honest boundaries**: Distinguishes `0` seconds from missing fields, explicit `null`, unreturned rows, and failed requests; marks `favoriteEpisodes` as single-request unknown boundary; never claims to be a full account backup.

## Build & Test

```sh
swift build
swift test
```

## Offline AXI interface

`xyz-axi` is a separate offline executable. It reads only explicitly supplied local transcript or export files, and offers a synthetic offline login demonstration. It does not access an account, Keychain, or the network. The existing `xyz-export` commands and behavior remain separate. The package targets macOS 14 or later.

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

The default structured output is TOON 4.4.0; `--format json` selects equivalent JSON. Help and validation errors use the same format. Version flags `-v`, `-V`, and `--version` print only the version. Exit codes are 0 for success, 1 for an input or output failure or incomplete history coverage, and 2 for invalid arguments. If `--format` is missing, invalid, or repeated, errors use TOON. No real login or network data-reading commands are available in this interface.

### Synthetic offline login

`xyz-axi auth login --offline [--format toon|json]` establishes a synthetic session in private temporary storage, then removes it before returning. Success describes only this invocation; ordinary commands cannot reuse the session. It never accepts credentials or contacts a service. Missing `--offline` and other invalid arguments are rejected before storage is created.

### Local history

`xyz-axi history list --input export.json` reads an existing 1.0.0 export without changing it. It retains file order and duplicates, and shows matching saved progress without treating unknown values as zero. The result identifies the local snapshot, file row count, display truncation, and history-source coverage; the file count is not an account total. Partial or unknown history coverage returns available rows and exits 1. `--limit` defaults to 20 and accepts 1–100; `--fields` selects comma-separated `eid`, `title`, `podcast_title`, `progress_seconds`, and `progress_status`. Input must be a regular file, with no symbolic links in its path, at most 10 MiB. No network lookup or account access occurs.

`xyz-axi history recent --input export.json` shows only the first history row in file order and any matching saved progress, with the same snapshot and coverage fields. An empty snapshot returns no rows; a missing ID or progress does not select a later row or become zero. It accepts `--fields` but not `--limit`.

### Local transcripts

Provide a local UTF-8 JSON array of objects with nonnegative integer `startMs` (milliseconds) and `text` fields. Input must be a regular file, not a symbolic link, and is limited to 10 MiB. Segments are sorted, equal timestamps are merged in input order, and empty or control-only text is removed. No URL is fetched. For example:

```sh
xyz-axi transcript view --input transcript.json
xyz-axi transcript view --input transcript.json --from 600 --to 900 --full
xyz-axi transcript search 'keyword' --input transcript.json --context 1 --limit 20
xyz-axi transcript export --input transcript.json --output transcript.md
xyz-axi transcript export --input transcript.json --output transcript-copy.json --file-format json --format json
```

Time bounds are seconds and the interval is `[from,to)`. View defaults to the first 1,000 characters and reports truncation; `--full` removes that limit. Search is case-sensitive literal text; context counts adjacent segments within the requested interval and limit counts matching segments. Export writes a private new file atomically and refuses any existing destination. Markdown uses millisecond timestamps; JSON uses the same `startMs` and `text` input schema. `--file-format` controls the file independently of stdout's `--format`.

For an agent that supports on-demand skills, copy `skills/xiaoyuzhou` into its skill directory. No session hook is installed. See [compatibility](docs/compatibility.md), [API research](docs/api-research.md), and the [capability ledger](docs/endpoints.yaml) for scope and evidence.

## Usage

1. To request a code and sign in interactively, run:

   ```sh
   swift run xyz-export login
   ```

   If the CLI reports a slider challenge, request a code for your existing account in the official Xiaoyuzhou app and complete the slider there. Enter the code in the CLI rather than submitting it in the app:

   ```sh
   swift run xyz-export login --use-app-code
   ```

   This command verifies the code without requesting another SMS. Use `--area-code` if your number's area code is not `+86`.

   If SMS verification fails, the CLI reports the HTTP status and any numeric service error code without printing the response body or personal data.

2. Export personal records to a new JSON file (default 20 pages per source, maximum 100):

   ```sh
   swift run xyz-export export --output ./xiaoyuzhou-export.json --max-pages 20
   ```

## Login verification

The QR state machine is exercised with an injected offline transport only. The executable does not accept `login --qr` or contact QR authentication endpoints.

`xyz-axi history summary --input <file>` summarizes only rows in an explicit local
export. It reports distinct episode and podcast IDs, missing IDs, repeated ID
occurrences after the first, and history coverage. Counts are not account totals;
no listening duration or date is inferred. Partial or unknown coverage exits 1.
