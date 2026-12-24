# snatch

Universal video downloader. Tries yt-dlp first, falls back to CDP-based browser extraction for stubborn sites.

[![GitHub Release](https://img.shields.io/github/v/release/maxgfr/snatch)](https://github.com/maxgfr/snatch/releases)

## Install

```bash
brew install maxgfr/tap/snatch
snatch --help
```

Or manually:

```bash
git clone https://github.com/maxgfr/snatch.git
cd snatch
npm install
chmod +x download.sh
./download.sh --help
```

## Usage

```bash
snatch https://youtube.com/watch?v=dQw4w9WgXcQ
```

Options:

```
-o, --output <name>   Output filename (without extension); for a playlist, the folder
-q, --quality <fmt>   Quality/format selector (passed to yt-dlp -f)
-c, --cookies <file>  Cookies file (Netscape format, passed to yt-dlp & CDP)
-b, --browser <name>  Use cookies from this browser (yt-dlp --cookies-from-browser)
-n, --dry-run         Extract video URLs without downloading
-a, --all-servers     Try every server on streaming sites
-i, --interactive     Try every server and prompt for which URL to use
--remove-from-wl      After downloading Watch Later, remove the downloaded videos from it
-d, --verbose         Enable verbose/debug output
-h, --help            Show this help
-v, --version         Show version
-- <yt-dlp options>   Everything after -- goes to yt-dlp as-is
```

Options snatch doesn't know are forwarded to yt-dlp, so
`snatch --cookies-from-browser brave <url>` works. snatch treats the next word
as the option's value unless it looks like an option or a URL. When that guess
is wrong, put yt-dlp's options after `--`.

When yt-dlp itself fails on a video, snatch retries with curl or ffmpeg. They
follow `-o` and `-P` given after `--`, and refuse a name only yt-dlp can fill in,
such as `%(title)s`.

### Examples

```bash
# Download in 720p max
snatch -q 'bestvideo[height<=720]+bestaudio' 'https://youtube.com/watch?v=dQw4w9WgXcQ'

# Just list found video URLs without downloading
snatch -n 'https://example.com/video-page'

# Use cookies for authenticated sites
snatch -c cookies.txt 'https://premium-site.com/video'

# Use your browser's session (brave, chrome, firefox, safari, edge, …)
snatch -b firefox 'https://youtube.com/watch?v=dQw4w9WgXcQ'

# Pass any yt-dlp option through
snatch 'https://youtube.com/watch?v=dQw4w9WgXcQ' -- --embed-subs --sub-langs fr

# Debug mode to see what's happening
snatch -d 'https://stubborn-site.com/video'
```

## How it works

1. **yt-dlp** - tries direct download first (supports YouTube, Twitch, Twitter, and 1800+ sites)
2. **CDP fallback** - if yt-dlp fails, launches headless Chrome via raw Chrome DevTools Protocol, intercepts network requests to find video URLs (m3u8, mp4, mpd), extracts from player APIs (JWPlayer, Video.js, Plyr, Flowplayer, Clappr, hls.js, dash.js), and auto-clicks consent/play buttons
3. **Download** - downloads the extracted URL via yt-dlp, curl (mp4), or ffmpeg (m3u8/mpd)

### Why the extracted URL actually works

A signed stream URL is rarely usable on its own: the CDN checks who asked for
it. So the CDP step doesn't just record the URL, it records how the browser
fetched it, and replays that:

- **Referer / Origin of the frame that made the request** — on a streaming
  site that is the embed host (`cloudnestra`, `vidcdn`, …), *not* the page you
  passed. Sending the page URL is the classic cause of "extraction worked, but
  the download 403s".
  When the browser sent no Referer, snatch sends none.
- **The browser's User-Agent** — Cloudflare's `cf_clearance` and many signed
  tokens are bound to it.
- **The session cookie jar**, exported in Netscape format and handed to
  yt-dlp via `--cookies`.
- **The real HTTP status** Chrome got, so a URL that already returned 403 in
  the browser never wins the ranking.
- **The manifest itself**, read from the response body: this is how snatch
  prefers a master playlist over a single variant (so `-q` still works),
  reports DRM up front, and detects when a signed master's children need the
  query propagated (`--extractor-args generic:variant_query;…`).

`snatch -n` prints all of it: the URLs, a ready-to-paste `yt-dlp` command with
those headers, and the full JSON plan. If the extraction
stopped halfway, it prints what it has, says it is incomplete and exits with an
error. Dry-run deliberately keeps the exported cookie jar on disk (and says
where) so that command still works later — delete it when you're done, it holds
live session cookies.

A DRM-protected stream is reported rather than attempted, and if one happens to
rank first, snatch falls through to the best clear stream below it instead of
giving up.

The curl and ffmpeg fallbacks only replace a file once the new one is a complete
video. On screen, snatch hides the keys in URLs, headers and cookies, also with
`-d`; only the output of `-n` has them in full.

## YouTube: "Sign in to confirm you're not a bot"

YouTube often blocks anonymous downloads with this message. When that happens
and you gave no cookies of your own, snatch detects your default browser and
retries once with its cookies:

```
[snatch] YouTube asks for a signed-in session — retrying with cookies from brave (choose another with -b)
```

- Be signed in to YouTube in that browser.
- On macOS, the first time, the system asks to let yt-dlp read the browser's
  cookie key ("Brave Safe Storage", "Chrome Safe Storage", …). Safari needs
  Full Disk Access for your terminal.
- Choose the browser or profile with `-b` (`-b chrome`, `-b 'brave:Profile 1'`)
  or with `SNATCH_BROWSER=firefox`. You can also pass a cookie file with `-c`.

The browser fallback (CDP) is skipped on YouTube. It can't produce a
downloadable stream there, so snatch explains what went wrong instead.

## YouTube playlists and Watch Later

```bash
snatch 'https://www.youtube.com/playlist?list=WL'   # your Watch Later list
snatch :ytwatchlater                                # same, with yt-dlp's keyword
snatch -o music 'https://www.youtube.com/playlist?list=PL...'
```

- **Personal lists** (Watch Later, Liked videos, `/feed/...` pages, `:ytfav`,
  …) only exist for a signed-in account: without cookies YouTube says "The
  playlist does not exist". snatch uses your default browser's cookies from
  the start (choose another with `-b`, or pass a file with `-c`).
- **One folder per playlist**, named after the playlist, or after `-o` (for a
  playlist, `-o` names the folder). Files are named
  `001 - <title> [<id>].<ext>`.
- **Resumable.** A download archive (`.snatch-archive` in that folder) records
  every finished video, so rerunning the same command skips them and only
  retries what failed. A dead or private video doesn't stop the rest: snatch
  reports how many failed at the end.
- **Rate limiting.** snatch waits 1 s between requests and 5 to 15 s between
  videos, to stay under YouTube's limits on long lists. Override with yt-dlp's
  own options, e.g. `snatch '<playlist>' -- --sleep-interval 0
  --max-sleep-interval 0 --sleep-requests 0`. Set both intervals together:
  yt-dlp refuses a `--sleep-interval` above the max (15 s by default here).
- `snatch -n '<playlist>'` lists the videos' watch URLs without downloading.

### Emptying Watch Later as you go: `--remove-from-wl`

```bash
snatch --remove-from-wl 'https://www.youtube.com/playlist?list=WL'
```

Opt-in. Once the download is over, snatch removes from your Watch Later list
every video recorded in the folder's download archive (`.snatch-archive`, or
the file you passed yourself with `-- --download-archive`):
what downloaded, in this run or an earlier one. Nothing else is touched: a
video that failed stays in the list, and so do the ones the archive doesn't
know. If some videos failed, the ones that did download are still removed.

- Watch Later only (`list=WL`, `/feed/watch_later`, `:ytwatchlater`); any
  other URL is refused before anything is downloaded.
- It needs a signed-in session: the same browser as the download (your
  default browser's, `-b`), read again right before the removal because
  Google renews the session cookies during a long download; or the file given
  with `-c`, used as-is. One of them only: with several sources of cookies
  (`-c` and `-b`, or another `--cookies` after `--`) snatch refuses to start,
  since the removal could then act on another account than the download. snatch calls
  YouTube's own API with them, no browser window involved.
- If the removal fails, the videos stay downloaded and snatch exits with an
  error. Rerun the same command: the archive skips what's already there and
  the removal is tried again.
- With an archive of your own (`-- --download-archive`) that already records
  videos, snatch asks before it starts: they all leave the list. Run from a
  script, it only says so.
- With `-n`, snatch only says how many archived videos it would remove.
- Only the first page of the list (about 100 videos) is read to check what's
  in it. Archived videos further down are still removed.

`watch?v=…&list=…` URLs (a video opened from a playlist) are left to yt-dlp as
before.

## Captcha-protected sites

Some streaming sites (e.g. 123movies) require solving a captcha before serving video. Snatch detects this and tells you to use cookies:

```
[err] This site requires a captcha
[!!] Export cookies from your browser and use: snatch -c cookies.txt '<URL>'
```

**How to fix it:**

1. Install a cookie export extension in your browser (e.g. [Get cookies.txt LOCALLY](https://chromewebstore.google.com/detail/get-cookiestxt-locally/cclelndahbckbenkjhflpdbgdldlbecc))
2. Visit the site in your browser, solve the captcha, and start playing the video
3. Export cookies to a `cookies.txt` file (Netscape format)
4. Run snatch with the `-c` flag:

```bash
snatch -c cookies.txt 'https://example.com/video-page'
```

The cookies provide your authenticated session so snatch can bypass the captcha.

## Supported sites

Everything yt-dlp supports (1800+ sites), plus any site that loads video via standard HTML5 players or streaming protocols — even those that try to hide their video URLs.

## License

[MIT](LICENSE)
