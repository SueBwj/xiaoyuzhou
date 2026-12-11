# Compatibility

Build `xyz-axi` from the Rust workspace with Cargo. CI builds and tests the CLI on macOS, Linux, and Windows.

Authentication, inbox/recommendations reads, account history, stats, queue, progress, episode detail, and comment commands (`auth`, `inbox list`, `recommendations list`, `history` without `--input`, `stats`, `queue list|add|remove`, `progress set`, `episode`, `transcript --eid`, and authenticated `xyz-axi` home) use a dedicated non-synchronizable macOS Keychain item (`kSecAttrSynchronizable = false`, `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`), coordinate cross-process session generations and single 401 refresh claims via a private `0600` metadata lock file without persisting tokens to disk, and enforce a closed HTTPS allowlist (`web-api.xiaoyuzhoufm.com` for QR auth and `api.xiaoyuzhoufm.com` for `/app_auth_tokens.refresh`, `/v1/profile/get`, `/v2/inbox/list`, `/v1/top-list/get` with pinned chart categories, `/v1/editor-pick/list-history`, `/v1/discovery-feed/list`, `/v1/episode-played/list-history`, `/v1/playback-progress/list`, `/v1/playback-progress/update`, `/v1/user-stats/get?uid=...`, `/v1/playlist/pull`, `/v1/playlist/patch`, `/v1/episode/get?eid=...`, `/v1/comment/list-primary`, and `/v1/episode-transcript/get`) with proxies, cookies, caches, and HTTP redirects disabled.

Remote transcript downloads (`transcript view|search|export --eid <eid>`) resolve the signed transcript URL via `POST /v1/episode-transcript/get` and fetch the transcript JSON through an independent, uncredentialed HTTPS client that disables proxies, cookies, caches, credential storage, and redirects, enforces a 10 MiB payload ceiling, and never sends account or device headers.

Local `auth login --offline`, `history --input <file>`, and `transcript --input <file>` commands operate offline without touching the Keychain or network.

Local history commands read 1.0.0 JSON snapshots created by the former `xyz-export` program.

The output baseline is TOON specification 4.4.0. JSON represents the same values. Version flags print only the version, irrespective of output format. Invalid or ambiguous `--format` values use TOON for the validation error. All other invalid arguments produce a validation error and exit 2; success exits 0 (including paginated account `history list` with `has_more: true` and bounded account `history summary`), while auth/TTY/input/output failures, partial account `progress_coverage`, invalid `stats` values, and partial or unknown local `--input` history coverage exit 1. A closed stdout pipe is treated as a normal termination.
