# xiaoyuzhou

macOS local read-only personal record exporter for Xiaoyuzhou (`xyz-export`).

## Scope & Guarantees

- **Read-only local CLI**: Exports subscriptions, collected episodes, collected comments, playback history, and per-episode playback progress into a single private (`0600`) JSON file.
- **Explicit interactive login**: `login` prompts interactively for phone number and hidden SMS verification code, then stores access and refresh tokens in a dedicated non-synchronizable macOS Keychain item.
- **Credential reuse & single-refresh**: `export` reuses saved Keychain credentials without sending SMS, refreshes at most once on explicit token expiry (`401`), atomically replaces full credentials before retrying once, and stops on `403`, challenges, unreadable credentials, or refresh failure.
- **Locked-down HTTPS transport**: Allows only fixed Xiaoyuzhou `POST` endpoints on `podcaster-api.xiaoyuzhoufm.com` (auth) and `api.xiaoyuzhoufm.com` (refresh and 5 read queries), with proxies and HTTP redirects disabled.
- **Honest boundaries**: Distinguishes `0` seconds from missing fields, explicit `null`, unreturned rows, and failed requests; marks `favoriteEpisodes` as single-request unknown boundary; never claims to be a full account backup.

## Build & Test

```sh
swift build
swift test
```

## Usage

```sh
# 1. Explicit first-time login (interactive phone + hidden SMS code)
swift run xyz-export login

# 2. Export personal records to a brand-new JSON file (default max 20 pages/source, max 100)
swift run xyz-export export --output ./xiaoyuzhou-export.json --max-pages 20
```
