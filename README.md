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

`xyz-axi` is a separate offline executable. It does not access an account, Keychain, podcast data, or the network. The existing `xyz-export` commands and behavior remain separate. The package targets macOS 14 or later.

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

The default structured output is TOON 4.4.0; `--format json` selects equivalent JSON. Help and validation errors use the same format. Version flags `-v`, `-V`, and `--version` print only the version. Exit codes are 0 for success, 1 for an output failure, and 2 for invalid arguments. If `--format` is missing, invalid, or repeated, errors use TOON. No login, data-reading, or transcript commands are available in this interface yet.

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
