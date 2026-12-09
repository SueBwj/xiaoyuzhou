# API research and evidence

This stage implements Xiaoyuzhou QR login (`auth login`), sanitized profile verification (`auth status`), local-only credential clearing (`auth logout`), subscription inbox updates (`inbox list`), episode recommendations (`recommendations list`), account listening history (`history list|recent|summary` alongside `--input 1.0.0` snapshot compatibility), listening stats (`stats`), playback queue reading and idempotent writes (`queue list|add|remove`), playback progress updates (`progress set`), content-first home (`xyz-axi`), episode detail (`episode view`), read-only primary comments (`episode comments`), and remote transcript retrieval (`transcript view|search|export --eid`) behind a closed HTTPS allowlist (`XYZAXINetworkPolicy`). Reference implementation evidence is not proof of platform permission or long-term API compatibility; endpoints are internal Xiaoyuzhou client routes.

- `xyz_tui` at `2c7d0c8f4f32c8b6dcd2d49032a8d31aeb790e35`: reference feature inventory and protocol research (`docs/research/xiaoyuzhou-api.md`); no license was found at the reviewed snapshot. No source code or prose was copied.
- Protocol cross-references reviewed at fixed snapshots: [ultrazg/xyz](https://github.com/ultrazg/xyz/tree/22cfe7848a98b393a5f9f62c5e9a4eea2592eb1b), [dsh-xiaoyuzhou](https://github.com/jerryqx/dsh-xiaoyuzhou/tree/ac6a2defc85d4379a38f6b0406b2d4d171cc3627), [r266-tech/xiaoyuzhou](https://github.com/r266-tech/xiaoyuzhou/tree/24cc933197080082e9e7828beb3fd4583191e363), [cosmos-wormhole](https://github.com/sorosliu1029/cosmos-wormhole/tree/a40fff0e2854d04cb4ab3f1e65bb1be32e2ec2c1), and [xiaoyuzhoufm-mcp](https://github.com/MosesHe/xiaoyuzhoufm-mcp/tree/b0c7098e39485b38c731628b67bc8e89458dd61e). Each is MIT licensed. They provide protocol evidence, not access authorization.
- [AXI](https://github.com/kunchenguid/axi/tree/90338e16e40089b83b58ab779dae2fa4e3879910), [gh-axi](https://github.com/kunchenguid/gh-axi), [otter-axi](https://github.com/JarvusInnovations/otter-axi), the [TOON specification](https://github.com/toon-format/spec/tree/v4.4.0), and its [official implementation](https://github.com/toon-format/toon/releases/tag/v4.4.0) are MIT licensed. TOON 4.4.0 is the output compatibility baseline. The reference projects inform independent interface design; they are not runtime dependencies.
- Enabled in `xyz-axi` (`auth-and-live-smoke`, `history-stats-queue`, `inbox-recommendations`, `episode-comments-transcript`, and `cloud-writes` stages):
  - `POST https://web-api.xiaoyuzhoufm.com/v1/auth/qrcode/create`
  - `POST https://web-api.xiaoyuzhoufm.com/v1/auth/qrcode/login`
  - `GET https://web-api.xiaoyuzhoufm.com/web/user/get-me`
  - `POST https://api.xiaoyuzhoufm.com/app_auth_tokens.refresh`
  - `GET https://api.xiaoyuzhoufm.com/v1/profile/get` (listener identity cross-check, `auth status`, and `stats`)
  - `POST https://api.xiaoyuzhoufm.com/v2/inbox/list` (`inbox list` paginated subscription updates)
  - `GET https://api.xiaoyuzhoufm.com/v1/top-list/get` (pinned `category` values for `hot`, `trending`, `new` in `recommendations list`)
  - `POST https://api.xiaoyuzhoufm.com/v1/editor-pick/list-history` (`recommendations list --kind editor`)
  - `POST https://api.xiaoyuzhoufm.com/v1/discovery-feed/list` (`recommendations list --kind for-you`)
  - `POST https://api.xiaoyuzhoufm.com/v1/episode-played/list-history` (`history list|recent|summary` and `xyz-axi` home)
  - `POST https://api.xiaoyuzhoufm.com/v1/playback-progress/list` (`<= 20` episodes per batch for `history` and `queue list`)
  - `GET https://api.xiaoyuzhoufm.com/v1/user-stats/get?uid=<uid>` (`stats` and `xyz-axi` home)
  - `POST https://api.xiaoyuzhoufm.com/v1/playlist/pull` (`queue list|add|remove` and `xyz-axi` home)
  - `POST https://api.xiaoyuzhoufm.com/v1/playlist/patch` (`queue add|remove` with `sha` optimistic locking)
  - `GET https://api.xiaoyuzhoufm.com/v1/episode/get?eid=<eid>` (episode detail, `transcriptMediaId`/`transcript.mediaId`/`media.id` lookup, and metadata/duration for `queue list` and `progress set`)
  - `POST https://api.xiaoyuzhoufm.com/v1/playback-progress/update` (`progress set` with RFC 3339 `Local-Time`)
  - `POST https://api.xiaoyuzhoufm.com/v1/comment/list-primary` (read-only primary comment pagination)
  - `POST https://api.xiaoyuzhoufm.com/v1/episode-transcript/get` (signed transcript URL lookup, downloaded with an independent uncredentialed HTTPS client capped at 10 MiB with proxies, cookies, and redirects disabled)
- Local transcript view, search, and export (`--input`) and local history list/recent/summary accept explicit local files only; no API is involved.

The retained `XiaoyuzhouExporterCore` library implements separate offline-tested account/export mechanisms; its network allowlist and `ExportEngine` are unchanged. No standalone `xyz-export` command is supplied.
