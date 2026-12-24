# Snatch - Universal Video Downloader

## Architecture

Two files: a bash orchestrator and a Node.js CDP extractor.

### `download.sh` — Main CLI
- `VERSION` at top (bumped by semantic-release via `.version-hook.sh`)
- Deps auto-installed via brew: `node`, `ffmpeg`, `yt-dlp`. Homebrew itself is only required when one of them is missing
- **Must run on Bash 3.2** (stock macOS `/bin/bash`): no `local -n` (use `set_array`), no `mapfile`/`declare -A`, and an array that can be empty is expanded as `${arr[@]+"${arr[@]}"}`. CI runs `test.sh` a second time with `/bin/bash`
- The curl and ffmpeg fallbacks download into a folder this run creates (`mktemp -d`, `PART_DIR`, next to the final name) and move the video out of it only when `is_complete_media` agrees: complete structure (`--check-media`), then `ffprobe` when installed. A failure deletes that folder and nothing else. A forwarded `--no-overwrites` (`keeps_existing`) stops them when the file exists
- **No secret in a message**: anything that quotes a URL or another tool goes through `redact` / `safe_url`, yt-dlp arguments through `safe_args` (values shown for known-harmless options only). Same rules as `redact()` in the extractor: change both, `test.sh` compares them. The dry-run's stdout (URLs, command, plan) is the product and stays complete. yt-dlp's own live output is not filtered
- Flags: `-o/--output` (a folder for playlists), `-q/--quality`, `-c/--cookies`, `-b/--browser`, `-n/--dry-run`, `-a/--all-servers`, `-i/--interactive`, `--remove-from-wl`, `-d/--verbose`, `-h/--help`, `-v/--version`
- All options requiring a value have safe `$# -lt 2` check
- **yt-dlp passthrough** (`YTDLP_EXTRA`): everything after `--` is forwarded verbatim. An unknown option is forwarded too, and the next token counts as its value unless it starts with `-` or contains `://`. yt-dlp exits 2 on an option error: snatch stops there (`ytdlp_bad_options`) instead of falling back to CDP
- Shared yt-dlp args built via `build_ytdlp_args()` (output, quality + `build_ytdlp_auth_args()`). `build_ytdlp_auth_args()` = `--cookies`, `--cookies-from-browser`, then `YTDLP_EXTRA` **last**, so user options win. The `-g` peeks and dry-run use the same auth args as the download
- Cookie browser lives in `COOKIE_BROWSER` (from `-b` or `SNATCH_BROWSER`). Not `BROWSER`: that's a standard env var other tools read, and overwriting it would leak into child processes
- **YouTube bot check**: `run_ytdlp` tees yt-dlp's stderr into `YTDLP_ERR`. If `ytdlp_wants_login` matches ("Sign in to confirm you're not a bot") and `has_user_credentials` is false, `adopt_browser_cookies` sets `COOKIE_BROWSER=$(default_browser)` and yt-dlp is retried once. `default_browser` reads the https handler from LaunchServices (`plutil` + `node`) on macOS, and `xdg-settings` on Linux. It maps the result through the pure `browser_from_id`, which returns empty for browsers yt-dlp can't read (Arc)
- `is_youtube_url` also accepts yt-dlp keywords (`:ytwatchlater`, `:ytfav`…) so they never reach CDP. `ytdlp_bot_check` matches the "not a bot" wording only; `ytdlp_wants_login <log> [url]` adds the private-list phrases ("The playlist does not exist", "Private video"…) when the URL (default `$URL`) is YouTube. `use_default_browser_cookies <log prefix>` is the shared "set `COOKIE_BROWSER` from `default_browser`" step
- On YouTube URLs (`is_youtube_url`) the CDP fallback is skipped: googlevideo needs player-minted tokens and the extractor ranks youtube hosts last. `youtube_failure_hint` explains the failure instead, quoting yt-dlp's `ERROR:` line. The trailer peek is skipped there too
- Per-candidate args come from the extraction plan via `plan_ytdlp_args()`; `plan_get()` reads a single field; `cookie_header_for()` builds a `Cookie:` header for the ffmpeg fallback (RFC 6265 domain and path match) and curl reads the jar itself, so all three downloaders present the same identity
- `PLAN_JSON` / `COOKIE_JAR` are allocated in `main()`, NOT in `extract_with_cdp()` — that function runs inside a command substitution, so assignments and `TMPFILES` registration made there would be discarded
- **YouTube playlists** (`is_youtube_playlist_url`: `/playlist`, `/feed/…`, `:yt…` keyword, or `list=` without `v=` — `watch?v=x&list=WL` stays a single video):
  - `is_personal_youtube_list` (`list=WL|LL|LM`, `/feed/watch_later|history|liked|playlists|subscriptions`, `:ytwatchlater|fav|history|subs|rec|notif`) without `has_user_credentials` → `use_default_browser_cookies` up front, in `main()` before the first yt-dlp call (download and dry-run)
  - `try_ytdlp` → `try_ytdlp_playlist` → `resolve_playlist_dir`: the `--flat-playlist -I 0 -O "playlist:%(title)s"` peek is the auth probe (retried once via `adopt_browser_cookies`), then sets the global `PLAYLIST_DIR` (`-o`, else the `sanitize_dirname`d title) and `mkdir -p`s it. Called in the main shell, never inside `$(...)`, or `PLAYLIST_DIR`/`COOKIE_BROWSER` would be lost
  - `PLAYLIST_DIR` non-empty switches `build_ytdlp_args` to playlist mode: `-o "<dir>/%(playlist_index)03d - %(title).150B [%(id)s].%(ext)s"` (`%` doubled in the dir), `--download-archive <dir>/.snatch-archive` (literal path, yt-dlp doesn't expand templates there), `--no-abort-on-error`, `--sleep-requests 1 --sleep-interval 5 --max-sleep-interval 15` — all before `YTDLP_EXTRA`. Empty → args byte-for-byte as before
  - The download is retried with cookies only on a bot check (`ytdlp_bot_check`), never on a private/deleted entry. Exit 1 with `PLAYLIST_DIR` set means the list opened: `playlist_failure_summary` counts `^ERROR:` lines and says to rerun (the archive skips done videos), no `youtube_failure_hint` unless it was a bot check
  - Dry-run: `--flat-playlist --print url` instead of `-g` — one watch URL per stdout line, count on stderr
- **`--remove-from-wl`** (opt-in, `REMOVE_FROM_WL`): after a Watch Later download, remove every video in `$PLAYLIST_DIR/.snatch-archive`, or in a forwarded `--download-archive` (`download_archive`; `youtube <id>` lines, `archive_video_count`), from Watch Later:
  - `parse_args` refuses it unless `is_watch_later_url` (`list=WL` exact id and only `list=` on a playlist URL, no parameter name with a `%`, `/feed/watch_later`, `:ytwatchlater`; `watch?v=x&list=WL` is not, and the fragment is never read) — before any network call
  - One account: `wl_identity` finds the single source of cookies, `WL_FILE` (`-c` or a forwarded `--cookies`) or `WL_BROWSER` (`-b`, `SNATCH_BROWSER`, a forwarded `--cookies-from-browser`). Several of them, a forwarded `Cookie:`/`Authorization:` header or `--no-cookies*` is refused up front: yt-dlp would mix them or keep the last, and the removal could act on another account. `build_ytdlp_auth_args` then turns the other kind of source off (`--no-cookies` / `--no-cookies-from-browser`), so yt-dlp's config file can't add one either
  - Cookies: `WL_COOKIE_JAR` is exported fresh from the browser right before the removal, because Google rotates session cookies during a long download (a jar dumped when the download exits got a 302 from the Watch Later page). Without a `WL_FILE`, `main()` allocates it (mktemp, chmod 600, TMPFILES — never in a subshell) and `remove_archived_from_watch_later` → `refresh_watch_later_jar` runs `yt-dlp --flat-playlist -I 0 -O "playlist:%(title)s" <auth args> --cookies "$WL_COOKIE_JAR" "$URL"` (stdout discarded): yt-dlp dumps its whole cookie jar, `--cookies-from-browser` ones included, into the `--cookies FILE` on exit (`YoutubeDL.close` → `save_cookies`), and opening the list proves the session still works. If it fails, the removal fails before any API call (downloads kept, rerun retries). Our `--cookies` comes last, so it is where the session goes. The jar starts with the `# Netscape HTTP Cookie File` line: yt-dlp reads the file too and **refuses an empty one**. The download itself never gets the jar (`build_ytdlp_args` is the same with or without the flag). With a `WL_FILE`, `WL_COOKIE_JAR` is that file, used as-is, no refresh
  - `remove_archived_from_watch_later` runs after the download, on success and on a partial failure (`PLAYLIST_DIR` set). A failed removal exits 1 even when the download succeeded; the files stay. Rerunning retries it (the archive skips the downloads)
  - Dry-run never calls the API: the `--flat-playlist` listing also prints the title (tagged `snatch-playlist-title:`, filtered out of stdout) so `playlist_dir_name` finds the archive, and snatch logs how many it would remove
- Sourcing with `SNATCH_SOURCE_ONLY=1` loads the functions without running the CLI (used by `test.sh`)
- Flow:
  1. Try `yt-dlp` directly (retried with the default browser's cookies on a YouTube bot check)
  2. If fails → CDP extraction via `extract_video_url.mjs` (never for YouTube URLs)
  3. Download extracted URL via yt-dlp, curl (mp4), or ffmpeg (m3u8/mpd)
- Referer header passed to all download fallbacks (yt-dlp `--referer`, curl `-e`, ffmpeg `-headers`) when the plan has one. Without one, or without a plan, none is sent
- Error detection from CDP stderr: 401/403, paywall, DRM, timeout
- Dry-run mode: `yt-dlp -g` + CDP extraction, prints URLs without downloading. URLs followed by an error (yt-dlp, a playlist, or the extractor: `extract_with_cdp` returns 3) are printed, reported as incomplete, and exit 1
- Cleanup trap for temp files on exit

### `extract_video_url.mjs` — CDP-based video URL extractor
- **No Playwright** — raw Chrome DevTools Protocol via `ws` WebSocket package
- Isolated Chrome profile per run via `mkdtempSync` (cleaned up on exit)
- CDPClient class with `send()`, `sendToSession()`, `evaluate()`, `on()`, `disconnect()`
- Chrome discovery: macOS paths + Linux paths (`/usr/bin/google-chrome`, `/snap/bin/chromium`, etc.) + `which` fallback
- Env vars: `SNATCH_VERBOSE=1`, `SNATCH_COOKIES=<path>`, `EXTRACT_TIMEOUT=<ms>`, `SNATCH_REFERER=<url>`, `SNATCH_ALL_SERVERS=1`, `SNATCH_JSON_OUT=<path>`, `SNATCH_COOKIE_JAR=<path>`
- **Extraction plan** (`SNATCH_JSON_OUT`) — the handoff to yt-dlp. stdout stays URL-only; the plan is a side channel whose `candidates[]` are in the SAME order as the stdout lines, so index N addresses both. Per candidate: `url`, `kind`, `score`, `format`, `manifest` (master|variant), `qualities`, `drm`, `referer`, `origin`, `frame_url`, `http_status`, `content_type`, `verified` (ok|failed|unverified), `ytdlp_args`
- **Request context capture** — `Network.requestWillBeSent` + `requestWillBeSentExtraInfo` (authoritative post-referrer-policy headers) + `Network.responseReceived` (real status). Keyed by `(sessionId, requestId)`: requestIds are only unique within a session, and OOPIF auto-attach means many sessions at once
- **Manifest bodies** read on `Network.loadingFinished` via `Network.getResponseBody` on the emitting session (bodies get evicted — cannot wait). Yields master-vs-variant, qualities, DRM
- **Live validation** — only for candidates the browser never fetched (DOM-scraped). A captured status is ground truth, and re-fetching can burn a one-shot signed token. Fetched from the owning frame's session so the Referer matches the handoff. Only a definite 4xx/5xx demotes; anything else stays `unverified` and unpenalized
- **Cookie jar** (`SNATCH_COOKIE_JAR`) — Netscape format, 7 tab-separated fields, `#HttpOnly_` domain prefix, `0` for session cookies, chmod 600. `download.sh` owns the path (mktemp + TMPFILES), so the extractor never leaves temp files behind
- **`--render` mode** — `node extract_video_url.mjs --render <plan.json> list|args|cmd|get [index] [field]`. Pure, no browser. Keeps `jq` out of the dependency list: `args` is NUL-separated for `read -r -d ''`, `cmd` is shell-quoted for humans
- **`--check-media` mode** — `node extract_video_url.mjs --check-media <file>`: is this a whole MP4/MOV, Matroska/WebM or MPEG-TS, from its structure alone. Exit 0 yes, 1 no (truncated, header only, text), 3 unknown format
- **`--remove-from-wl` mode** — `node extract_video_url.mjs --remove-from-wl <cookies.txt> <archive>`. No browser, global `fetch` + `node:crypto`. Archive ids (`parseArchiveIds`) → GET `/playlist?list=WL` with the youtube.com cookies (`youtubeCookies`: domain-matched, unexpired) → `ytcfg.set({...})` merged (`INNERTUBE_CLIENT_VERSION`, `INNERTUBE_CONTEXT`, `DATASYNC_ID`, `SESSION_INDEX`, `VISITOR_DATA`, `LOGGED_IN`) and `ytInitialData`'s `playlistVideoRenderer.videoId`s → POST `/youtubei/v1/browse/edit_playlist?prettyPrint=false` with `ACTION_REMOVE_VIDEO_BY_VIDEO_ID`, 25 per batch, success = HTTP 200 + `STATUS_SUCCEEDED`. stdout: one removed id per line; stderr `WL_ERROR:`; exit 1 if any batch failed, or no SAPISID-like cookie, or `LOGGED_IN` false
  - Only archived ids the page lists are removed. The page shows ~100 videos: with a continuation (or no readable list), archived ids it doesn't show are attempted anyway
  - Auth, as yt-dlp's `_base.py` (`_get_sid_authorization_header`, `_generate_cookie_auth_headers`): sid = `SAPISID` || `__Secure-3PAPISID`; `SAPISIDHASH`(sid), `SAPISID1PHASH`(`__Secure-1PAPISID`), `SAPISID3PHASH`(`__Secure-3PAPISID`), each `<scheme> <ts>_<sha1("[<user> ]<ts> <sid> https://www.youtube.com")>[_u]`, space-joined. `DATASYNC_ID` is `delegated||user` (secondary channel → `X-Goog-PageId: delegated`) or `user||`; `DELEGATED_SESSION_ID`/`USER_SESSION_ID` win when present. Plus `X-Origin`/`Origin`, `X-Goog-AuthUser` (`SESSION_INDEX`, default 0), `X-Youtube-Client-Name`/`-Version`, `X-Goog-Visitor-Id`, `X-Youtube-Bootstrap-Logged-In`, `Cookie`
  - `redirect: 'manual'`: a redirect means sign-in or consent, and following it would hand the Cookie header to another host
  - `SNATCH_YT_BASE` (tests only) points it at a fake YouTube; anything but `http://127.0.0.1|localhost:<port>` is refused

#### Invariants worth not breaking

- **Never fabricate a header.** If `requestWillBeSentExtraInfo` shows Chrome sent no Referer, the plan must send none: some CDNs reject a Referer they never issued the token for. `documentURL` is context, NOT the Referer. The same goes for Origin. Only when no request was seen does `browserReferer` work out what a browser would send (the document's referrer policy; by default the origin alone to another host, never the page's query)
- **An outage is not "no video".** `Page.navigate` refused or failed, and a page (or followed embed) answering HTTP 4xx/5xx with nothing found, come out as `EXTRACT_ERROR:` with the reason
- **Only a definite HTTP status may demote a candidate**, and only when it came from that URL's own frame session. A 4xx obtained from a guessed frame is our wrong Referer, not a dead URL
- **Only ever live-validate URLs the browser never requested** (`ctx.requested`). "No status yet" also means "response still in flight", and re-fetching would spend a one-shot signed token on the probe
- **A penalty is not a disqualification.** Candidates known broken (4xx, lone segment) are force-demoted below every usable one after scoring; DRM candidates are skipped by `download.sh` in favour of a clear stream ranked lower
- **stdout lines and plan candidates must stay index-aligned** — URLs containing newlines are dropped for exactly this reason
- **Never print a cookie value or an auth header** — not in `--remove-from-wl` errors, not with `SNATCH_VERBOSE=1`. Diagnostics give counts and yes/no flags; `test.sh` greps every output for the fixture's secrets
- **Known limitation**: redirect hops reuse one `requestId`, and both `reqById` and `extraInfoPending` hold a single entry per key, so a delayed ExtraInfo event for hop A can attach to hop B. Correlating properly needs FIFO arrays per requestId, as devtools-frontend does
- Cookie injection: parses Netscape-format cookie files (`parseNetscapeCookies`, `#HttpOnly_` lines included), injects via `Network.setCookie`
- Network interception: `Network.responseReceived` + `Network.requestWillBeSent`
- Smart page load: waits for `Page.loadEventFired` (with TIMEOUT fallback) + 2s grace period
- Anti-bot: user-agent override, `navigator.webdriver` spoofing, ad domain blocking via `Network.setBlockedURLs`
- Auto-click: consent banners (14 selectors), play buttons (9 selectors), and server/source selection buttons
- Server button clicking: tries `startPlayer()`, onclick handlers matching streaming patterns, `[data-server]`/`[data-value*="server"]` elements
- Captcha detection: detects captcha forms after server click, outputs `CAPTCHA_REQUIRED` on stderr
- DOM extraction: JWPlayer, Video.js, Plyr, Flowplayer, Clappr, hls.js, dash.js, HTML5 video/audio, iframes
- If no URLs found: polls 6x every 1.5s (network + DOM re-extraction)
- URL filtering: extended `isVideoUrl` patterns (chunklist, media, /hls/, /dash/), junk filter (analytics, tracking pixels)
- Priority: m3u8 > mpd > mp4 > others
- Iframes: outputs `IFRAME:<url>` for bash script to handle recursively

### Project structure
```
download.sh              — Main CLI script
extract_video_url.mjs    — CDP video extractor
package.json             — Only dep: ws
test.sh                  — CLI tests
.github/workflows/release.yml — Semantic release on push to main
.releaserc               — semantic-release config
.version-hook.sh         — Updates VERSION in download.sh during release
LICENSE                   — MIT
README.md                — User-facing docs
```

### Release pipeline
- Push to `main` triggers `.github/workflows/release.yml`
- Uses `cycjimmy/semantic-release-action@v6` with `@semantic-release/exec` + `@semantic-release/git`
- `.version-hook.sh` patches `VERSION=` in `download.sh` via sed
- Commits `download.sh` back with new version, creates GitHub release
- Homebrew tap at `maxgfr/homebrew-tap` auto-updated on release via workflow in that repo

### Homebrew install path
When installed via `brew install maxgfr/tap/snatch`:
- `download.sh` installed as `snatch` in bin
- `extract_video_url.mjs` + `package.json` in libexec, `npm install` runs there
- `SCRIPT_DIR` patched to point to libexec
- Depends on `yt-dlp`, `ffmpeg`, `node` (brew formulae)

## Conventions
- All logs via stderr (`>&2`), only video URLs on stdout
- Color output: red=error, green=ok, yellow=warn, blue=info
- Debug output only when `VERBOSE=true` / `SNATCH_VERBOSE=1`
- No external deps except `ws` npm package