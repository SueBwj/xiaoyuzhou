# Compatibility

`xyz-axi` is the package's SwiftPM executable targeting macOS 14 or later (see the validation record for the system actually tested). It has no Node.js runtime dependency.

Authentication, account history, stats, and queue commands (`auth`, `history` without `--input`, `stats`, `queue list`, and authenticated `xyz-axi` home) use a dedicated non-synchronizable macOS Keychain item (`kSecAttrSynchronizable = false`, `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`), support an isolated Keychain service override via `XYZ_AXI_KEYCHAIN_SERVICE`, coordinate cross-process session generations and single 401 refresh claims via a private `0600` metadata lock file without persisting tokens to disk, and enforce a closed HTTPS allowlist (`web-api.xiaoyuzhoufm.com` for QR auth and `api.xiaoyuzhoufm.com` for `/app_auth_tokens.refresh`, `/v1/profile/get`, `/v1/episode-played/list-history`, `/v1/playback-progress/list`, `/v1/user-stats/get?uid=...`, `/v1/playlist/pull`, and `/v1/episode/get?eid=...`) with proxies, cookies, caches, and HTTP redirects disabled.

Local `auth login --offline`, `history --input <file>`, and `transcript --input <file>` commands operate offline without touching the Keychain or network. Other operating systems have not been validated.

The standalone `xyz-export` executable and its `login` and `export` commands are no longer built or supplied. Earlier versions generated 1.0.0 JSON snapshots, which remain readable by `xyz-axi`; neither the offline login nor any other AXI command creates new history snapshots. Existing snapshots and installed binaries are not modified. The public `XiaoyuzhouExporterCore` library and its regression tests remain in the package.

The output baseline is TOON specification 4.4.0. JSON represents the same values. Version flags print only the version, irrespective of output format. Invalid or ambiguous `--format` values use TOON for the validation error. All other invalid arguments produce a validation error and exit 2; success exits 0, and auth/TTY/input/output failures and partial or unknown history coverage exit 1. A closed stdout pipe is treated as a normal termination.
