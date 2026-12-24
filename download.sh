#!/usr/bin/env bash
set -euo pipefail

# ============================================================================
# snatch - Universal video downloader
# Tries yt-dlp first, falls back to CDP-based browser extraction
# Dependencies managed via brew (node, ffmpeg, yt-dlp)
# ============================================================================

VERSION="1.8.5"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
EXTRACT_SCRIPT="$SCRIPT_DIR/extract_video_url.mjs"
NODE_PROJECT="$SCRIPT_DIR"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

OUTPUT=""
DRY_RUN=false
VERBOSE=false
COOKIES=""
QUALITY=""
ALL_SERVERS=false
INTERACTIVE=false
# Browser to read cookies from (yt-dlp --cookies-from-browser). Also set by
# the automatic retry when YouTube answers with its "not a bot" check.
COOKIE_BROWSER="${SNATCH_BROWSER:-}"
# Options snatch doesn't know, forwarded to yt-dlp verbatim.
YTDLP_EXTRA=()
# yt-dlp's stderr from the last run_ytdlp call, kept to recognise the error.
YTDLP_ERR=""
# Folder a YouTube playlist is downloaded into. Set by resolve_playlist_dir
# once yt-dlp has proven it can open the list; empty for everything else, which
# keeps build_ytdlp_args in single-video mode.
PLAYLIST_DIR=""
# --remove-from-wl: once a Watch Later download is done, remove the videos
# its archive records from the list (InnerTube API, see extract_video_url.mjs).
REMOVE_FROM_WL=false
# Netscape cookie file the removal reads: -c when given, else a temp jar
# exported fresh from the browser right before the removal (see
# remove_archived_from_watch_later): Google rotates session cookies during a
# long download, so a jar dumped when the download exits can already be
# stale. Allocated in main(), like PLAN_JSON.
WL_COOKIE_JAR=""

# Extraction plan (JSON) + cookie jar produced by extract_video_url.mjs.
# We allocate both here rather than letting the extractor mktemp them, so the
# files live in paths this script owns and its EXIT trap cleans up — the
# extractor never leaves anything behind. Allocated in main(), because
# extract_with_cdp runs inside a command substitution (a subshell) and any
# assignment made there would be lost.
PLAN_JSON=""
COOKIE_JAR=""
CDP_STDERR=""

# --- Cleanup ---------------------------------------------------------------

TMPFILES=()
cleanup() {
  # `${a[@]+"${a[@]}"}` here and below: macOS ships Bash 3.2, where expanding
  # an empty array under `set -u` is an "unbound variable" error.
  local f
  for f in ${TMPFILES[@]+"${TMPFILES[@]}"}; do
    rm -f "$f"
  done
  discard_part
}

# The folder a curl / ffmpeg fallback downloads into. Made by this run, so it is
# always ours to delete.
PART_DIR=""
discard_part() {
  if [ -n "$PART_DIR" ]; then rm -rf -- "$PART_DIR"; fi
  PART_DIR=""
}
trap cleanup EXIT

# --- Logging ---------------------------------------------------------------

log()   { echo -e "${BLUE}[snatch]${NC} $*" >&2; }
ok()    { echo -e "${GREEN}[ok]${NC} $*" >&2; }
warn()  { echo -e "${YELLOW}[!!]${NC} $*" >&2; }
err()   { echo -e "${RED}[err]${NC} $*" >&2; }
debug() { $VERBOSE && echo -e "${BLUE}[debug]${NC} $*" >&2 || true; }

# redact — filter for every message that quotes a URL or another tool: hides the
# credentials of a URL, the values of its parameters (query, fragment and
# `/exp=…~hmac=…/` in the path, all but YouTube's v= and list=), and Cookie /
# Authorization values. Same rules as redact() in extract_video_url.mjs.
redact() {
  # The bare-parameter rule runs twice: its matches overlap, sed's can't.
  local keep=$'\001'
  LC_ALL=C sed -E \
    -e 's!([A-Za-z][A-Za-z0-9+.-]*://)[^/?#[:space:]@]*@!\1***@!g' \
    -e "s!([?&#;])(v|list)=!\\1\\2${keep}!g" \
    -e "s!([?&#;])([^=&#[:space:]\"<>?${keep}]+)=[^&#[:space:]\"<>]*!\\1\\2=***!g" \
    -e "s!([?&])([^*=&#[:space:]\"<>${keep}][^=&#[:space:]\"<>${keep}]*)([&#[:space:]\"<>]|\$)!\\1***\\3!g" \
    -e "s!([?&])([^*=&#[:space:]\"<>${keep}][^=&#[:space:]\"<>${keep}]*)([&#[:space:]\"<>]|\$)!\\1***\\3!g" \
    -e 's!([/~])([A-Za-z0-9_.%-]+)=[^/?#[:space:]"<>]*!\1\2=***!g' \
    -e 's!([Aa]uthorization|AUTHORIZATION|[Cc]ookie|COOKIE)("?[[:space:]]*:).*!\1\2 ***!' \
    -e 's!([Bb]earer)[[:space:]]+[^[:space:]]+!\1 ***!g' \
    -e "s!${keep}!=!g"
}
safe_url() { printf '%s\n' "$1" | redact; }

shows_value() {
  case "$1" in
    -o|--output|-P|--paths|-f|--format|-S|--format-sort|--cookies|--cookies-from-browser) ;;
    --concurrent-fragments|--retries|--fragment-retries|--retry-sleep|--download-archive) ;;
    --sleep-requests|--sleep-interval|--max-sleep-interval|--sub-langs|--referer|--user-agent) ;;
    *) return 1 ;;
  esac
}

# Options whose value is a secret, and may start with a dash like an option.
takes_secret() {
  case "$1" in
    -p|--password|--video-password|--ap-password|--client-certificate-password) ;;
    -u|--username|--ap-username|-2|--twofactor) ;;
    --add-headers|--add-header|--extractor-args|--proxy|--geo-verification-proxy) ;;
    *) return 1 ;;
  esac
}

# safe_args <args...> — yt-dlp arguments as one line for a message. Any option
# can carry a secret (--add-headers, --password, --extractor-args…), so a value
# is only shown for the options known not to.
safe_args() {
  local a shown="" show=true secret=false
  for a in "$@"; do
    if $secret; then shown+=" ***"; secret=false; show=true; continue; fi
    if takes_secret "$a"; then shown+=" $a"; secret=true; continue; fi
    case "$a" in
      --*=*) if shows_value "${a%%=*}"; then shown+=" $a"; else shown+=" ${a%%=*}=***"; fi; show=true ;;
      --*|-?) shown+=" $a"; if shows_value "$a"; then show=true; else show=false; fi ;;
      -*) if shows_value "${a:0:2}"; then shown+=" $a"; else shown+=" ${a:0:2}***"; fi; show=true ;;
      *) if $show; then shown+=" $a"; else shown+=" ***"; fi; show=true ;;
    esac
  done
  printf '%s\n' "${shown# }" | redact
}
debug_ytdlp() { if $VERBOSE; then debug "yt-dlp $(safe_args "$@")"; fi; }

# --- Usage -----------------------------------------------------------------

usage() {
  cat >&2 <<EOF
snatch $VERSION - Universal video downloader

Usage: snatch [options] <URL>

Options:
  -o, --output <name>   Output filename (without extension). For a playlist,
                        the folder to download it into (default: its title)
  -q, --quality <fmt>   Quality/format selector (passed to yt-dlp -f)
  -c, --cookies <file>  Cookies file (Netscape format, passed to yt-dlp & CDP)
  -b, --browser <name>  Use cookies from this browser (yt-dlp
                        --cookies-from-browser: brave, chrome, firefox,
                        safari, edge, ... or e.g. 'brave:Profile 1').
                        When YouTube asks to sign in, snatch retries with
                        your default browser automatically.
  -n, --dry-run         Extract video URLs without downloading
  -a, --all-servers     Try every server on streaming sites (slower, finds
                        fallbacks when the default server is dead)
  -i, --interactive     Try every server and prompt for which URL to use
                        (implies -a)
  --remove-from-wl      After downloading your Watch Later list, remove the
                        downloaded videos from it (needs a signed-in session)
  -d, --verbose         Enable verbose/debug output
  -h, --help            Show this help
  -v, --version         Show version
  -- <yt-dlp options>   Everything after -- goes to yt-dlp as-is. Unknown
                        options before it are forwarded too.

Examples:
  snatch 'https://youtube.com/watch?v=dQw4w9WgXcQ'
  snatch -o my_video 'https://voe.sx/e/abc123'
  snatch -n 'https://example.com/video'
  snatch -q 'bestvideo[height<=720]+bestaudio' 'https://youtube.com/watch?v=...'
  snatch -c cookies.txt 'https://premium-site.com/video'
  snatch -b firefox 'https://youtube.com/watch?v=...'
  snatch 'https://youtube.com/watch?v=...' -- --embed-subs --sub-langs fr
  snatch -i 'https://streamer.com/episode'   # pick a server interactively
  snatch 'https://www.youtube.com/playlist?list=WL'   # your Watch Later list
  snatch --remove-from-wl 'https://www.youtube.com/playlist?list=WL'

Playlists go into a folder, with your default browser's cookies for personal
lists (Watch Later, Liked, :ytwatchlater, ...). Rerun the same command to
resume: videos already downloaded are skipped.
EOF
  exit 0
}

# --- Argument parsing ------------------------------------------------------

URL=""

parse_args() {
  local url_seen=false
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -h|--help) usage ;;
      -v|--version) echo "snatch $VERSION"; exit 0 ;;
      -o|--output)
        if [[ $# -lt 2 ]]; then err "Missing value for $1"; exit 1; fi
        OUTPUT="$2"; shift 2 ;;
      -q|--quality)
        if [[ $# -lt 2 ]]; then err "Missing value for $1"; exit 1; fi
        QUALITY="$2"; shift 2 ;;
      -c|--cookies)
        if [[ $# -lt 2 ]]; then err "Missing value for $1"; exit 1; fi
        COOKIES="$2"; shift 2 ;;
      -b|--browser)
        if [[ $# -lt 2 ]]; then err "Missing value for $1"; exit 1; fi
        COOKIE_BROWSER="$2"; shift 2 ;;
      -n|--dry-run) DRY_RUN=true; shift ;;
      -a|--all-servers) ALL_SERVERS=true; shift ;;
      -i|--interactive) INTERACTIVE=true; ALL_SERVERS=true; shift ;;
      -d|--verbose) VERBOSE=true; shift ;;
      --remove-from-wl) REMOVE_FROM_WL=true; shift ;;
      --) shift; YTDLP_EXTRA+=("$@"); break ;;
      -*)
        # Not ours: hand it to yt-dlp. We can't know whether it takes a
        # value, so the next token counts as one unless it looks like an
        # option or a URL — `--cookies-from-browser brave URL` and
        # `--embed-subs URL` both parse. Use `--` when that guess is wrong.
        YTDLP_EXTRA+=("$1"); shift
        if [[ $# -gt 0 && "$1" != -* && "$1" != *://* ]]; then
          YTDLP_EXTRA+=("$1"); shift
        fi
        ;;
      *)
        if $url_seen; then
          # Not quoted unless it is a URL: it may be half of an unquoted header.
          local extra="another word"
          case "$1" in *://*) extra="'$(safe_url "$1")'" ;; esac
          err "snatch takes one URL at a time (got $extra after the URL)"
          warn "If it is the value of a yt-dlp option, put that option after --"
          exit 1
        fi
        URL="$1"; url_seen=true; shift ;;
    esac
  done
  if [[ -z "$URL" ]]; then
    err "Missing URL. Run 'snatch --help' for usage."
    exit 1
  fi
  # Refused before any request: removing from a list that isn't Watch Later
  # is never what was meant.
  if $REMOVE_FROM_WL && ! is_watch_later_url "$URL"; then
    err "--remove-from-wl only works on your Watch Later list (https://www.youtube.com/playlist?list=WL, :ytwatchlater)"
    exit 1
  fi
  if $REMOVE_FROM_WL && ! wl_identity; then
    err "--remove-from-wl needs the cookies of one single account: the videos are removed from the account they were downloaded with"
    warn "Give one cookies file (-c) or one browser (-b, SNATCH_BROWSER), not both, and no Cookie or Authorization header"
    exit 1
  fi
}

# --- Dependency check & install -------------------------------------------

check_brew() {
  if ! command -v brew &>/dev/null; then
    err "Homebrew not found. Install it: https://brew.sh"
    exit 1
  fi
}

ensure_dep() {
  local cmd="$1" pkg="${2:-$1}"
  if ! command -v "$cmd" &>/dev/null; then
    warn "$cmd not found, installing via brew..."
    check_brew
    brew install "$pkg"
  fi
}

ensure_deps() {
  ensure_dep ffmpeg
  ensure_dep yt-dlp
  ensure_dep node

  if [ ! -d "$NODE_PROJECT/node_modules/ws" ] || [ ! -d "$NODE_PROJECT/node_modules/@ghostery/adblocker" ]; then
    log "Installing npm dependencies..."
    (cd "$NODE_PROJECT" && npm install --silent) 2>&1 | tail -1 >&2
  fi
}

# --- Common yt-dlp args ---------------------------------------------------

# set_array <name> <values...> — fills the caller's array. A nameref
# (`local -n`) needs Bash 4.3, which stock macOS doesn't have. The values are
# never evaluated, only the name.
set_array() {
  local _name="$1"; shift
  if [ $# -eq 0 ]; then eval "$_name=()"; else eval "$_name=(\"\$@\")"; fi
}

build_ytdlp_args() {
  local _arr=(
    --no-check-certificates
    --no-warnings
    --progress
    --concurrent-fragments 4
    --retries 20
    --fragment-retries 30
    --retry-sleep "linear=1:5:1"
    --retry-sleep "fragment:linear=1:5:1"
  )
  if [ -n "$PLAYLIST_DIR" ]; then
    # The folder is literal text: double any % so yt-dlp doesn't read it as
    # part of the template. The archive path is never expanded by yt-dlp, so
    # it takes the folder as-is. Sleeps keep a long list under YouTube's rate
    # limit; YTDLP_EXTRA comes later, so `-- --sleep-interval 0` still wins.
    _arr+=(
      -o "${PLAYLIST_DIR//%/%%}/%(playlist_index)03d - %(title).150B [%(id)s].%(ext)s"
      --download-archive "$PLAYLIST_DIR/.snatch-archive"
      --no-abort-on-error
      --sleep-requests 1
      --sleep-interval 5
      --max-sleep-interval 15
    )
  elif [ -n "$OUTPUT" ]; then
    _arr+=(-o "${OUTPUT}.%(ext)s")
  fi
  if [ -n "$QUALITY" ]; then
    _arr+=(-f "$QUALITY")
  fi
  local auth=()
  build_ytdlp_auth_args auth
  _arr+=(${auth[@]+"${auth[@]}"})
  set_array "$1" "${_arr[@]}"
}

# Identity + user options: everything that changes what yt-dlp is allowed to
# see. Shared by the real download and by the `-g` peeks, so a peek never hits
# a bot check that the download itself would have passed.
build_ytdlp_auth_args() {
  local _auth=()
  # yt-dlp's own config file may name cookies too, and it would mix them with
  # ours: --remove-from-wl must know whose list it is.
  if $REMOVE_FROM_WL && wl_identity; then
    if [ -n "$WL_FILE" ]; then _auth+=(--no-cookies-from-browser)
    elif [ -n "$WL_BROWSER" ]; then _auth+=(--no-cookies); fi
  fi
  if [ -n "$COOKIES" ]; then
    _auth+=(--cookies "$COOKIES")
  fi
  if [ -n "$COOKIE_BROWSER" ]; then
    _auth+=(--cookies-from-browser "$COOKIE_BROWSER")
  fi
  # Last, so the user's options override snatch's defaults (yt-dlp keeps the
  # last value of a repeated option).
  _auth+=(${YTDLP_EXTRA[@]+"${YTDLP_EXTRA[@]}"})
  set_array "$1" ${_auth[@]+"${_auth[@]}"}
}

# --- YouTube sign-in / bot check ------------------------------------------

# Also true for yt-dlp's YouTube keywords (:ytwatchlater, :ytfav, ...), so
# they never reach the CDP fallback either.
# The host is compared as a browser reads it: `https://evil.test/?.youtube.com/`
# and `https://youtube.com:80@evil.test/` are not YouTube.
is_youtube_url() {
  grep -qiE '^(:yt[a-z]+$|([a-z]+://)?([^/?#@]*@)?([^/?#@:]*\.)?(youtube\.com|youtu\.be|youtube-nocookie\.com)(:[0-9]*)?([/?#]|$))' <<< "$1"
}

# A whole list rather than one video: /playlist, a /feed/ page, a :yt keyword,
# or list= without v=. `watch?v=x&list=WL` stays a single video. Like the two
# below, it ignores the fragment: that part never reaches YouTube.
is_youtube_playlist_url() {
  local u="${1%%#*}"
  is_youtube_url "$u" || return 1
  case "$u" in :*) return 0 ;; esac
  if grep -qiE '^([a-z]+://)?[^/?]*/(playlist|feed/[^/?]+)([/?]|$)' <<< "$u"; then
    return 0
  fi
  # youtu.be/<id>?list=... names a video, like watch?v=.
  if grep -qiE '^([a-z]+://)?([^/?]*\.)?youtu\.be/[^/?]' <<< "$u"; then
    return 1
  fi
  grep -qE '[?&]list=' <<< "$u" && ! grep -qE '[?&]v=' <<< "$u"
}

# Lists only the signed-in owner can see: Watch Later (WL), Liked (LL, LM),
# the matching /feed/ pages and yt-dlp keywords. Without cookies YouTube
# answers "The playlist does not exist" for them.
is_personal_youtube_list() {
  local u="${1%%#*}"
  if grep -qiE '^:yt(watchlater|fav|history|subs|rec|notif)$' <<< "$u"; then
    return 0
  fi
  is_youtube_url "$u" || return 1
  if grep -qE '[?&]list=(WL|LL|LM)(&|$)' <<< "$u"; then
    return 0
  fi
  grep -qiE '^([a-z]+://)?[^/?]*/feed/(watch_later|history|liked|playlists|subscriptions)([/?]|$)' <<< "$u"
}

# Your Watch Later list as a whole: list=WL (exact id), /feed/watch_later or
# :ytwatchlater. `watch?v=x&list=WL` is one video, not the list. This is what
# allows a removal, so anything ambiguous is a no: a second list= parameter, a
# parameter whose name is encoded (%6cist= is list= too), or list=WL on a page
# that shows something else (/feed/history?list=WL).
is_watch_later_url() {
  local u="${1%%#*}" lists
  grep -qiE '^:ytwatchlater$' <<< "$u" && return 0
  is_youtube_playlist_url "$u" || return 1
  if grep -qE '[?&][^=&]*%' <<< "$u"; then return 1; fi
  lists=$(grep -oE '[?&]list=[^&]*' <<< "$u" || true)
  case "$lists" in
    "") grep -qiE '^([a-z]+://)?[^/?]*/feed/watch_later/?(\?|$)' <<< "$u" ;;
    [?\&]list=WL) grep -qiE '^([a-z]+://)?[^/?]*/(playlist|watch|feed/watch_later)/?\?' <<< "$u" ;;
    *) return 1 ;;
  esac
}

# wl_identity — whose cookies this run uses: sets WL_FILE (-c, or a --cookies
# given to yt-dlp) or WL_BROWSER (-b, SNATCH_BROWSER, --cookies-from-browser).
# Fails when there is more than one source: yt-dlp would mix them or prefer the
# last one, and the removal could then act on another account than the download.
WL_FILE=""
WL_BROWSER=""
wl_identity() {
  local a prev="" value one=true
  WL_FILE="$COOKIES" WL_BROWSER="$COOKIE_BROWSER"
  for a in ${YTDLP_EXTRA[@]+"${YTDLP_EXTRA[@]}"}; do
    if [ -n "$prev" ]; then
      value="$a"; a="$prev"; prev=""
    else
      case "$a" in
        --*=*) value="${a#*=}" ;;
        --cookies|--cookies-f*|--add-h*) prev="$a"; continue ;;
        *) value="" ;;
      esac
    fi
    case "$a" in
      --cookies|--cookies=*)
        if [ -n "$WL_FILE" ] && [ "$WL_FILE" != "$value" ]; then one=false; fi
        WL_FILE="$value" ;;
      --cookies-f*)
        if [ -n "$WL_BROWSER" ] && [ "$WL_BROWSER" != "$value" ]; then one=false; fi
        WL_BROWSER="$value" ;;
      --no-cookies*) one=false ;;
      --add-h*) if grep -qiE '^[[:space:]]*(cookie|authorization)[[:space:]]*:' <<< "$value"; then one=false; fi ;;
    esac
  done
  if [ -n "$WL_FILE" ] && [ -n "$WL_BROWSER" ]; then one=false; fi
  $one
}

# yt-dlp's wording for YouTube's "not a bot" check — the IP needs a signed-in
# session, whatever the URL.
ytdlp_bot_check() {
  [ -s "$1" ] && grep -qiE "confirm you.?re not a bot|Sign in to confirm|--cookies-from-browser or --cookies" "$1"
}

# ytdlp_wants_login <logfile> [url] — cookies could fix this failure. Beyond
# the bot check, that covers lists and videos YouTube only shows to a
# signed-in account (Watch Later reads "The playlist does not exist" without
# cookies). Those phrases only mean that on YouTube; <url> defaults to $URL.
ytdlp_wants_login() {
  ytdlp_bot_check "$1" && return 0
  [ -s "$1" ] && is_youtube_url "${2:-$URL}" \
    && grep -qiE "The playlist does not exist|This playlist is private|members-only|Private video" "$1"
}

# The user already chose an identity — never second-guess it with ours.
has_user_credentials() {
  if [ -n "$COOKIES" ] || [ -n "$COOKIE_BROWSER" ]; then return 0; fi
  local a
  for a in ${YTDLP_EXTRA[@]+"${YTDLP_EXTRA[@]}"}; do
    case "$a" in
      --cookies|--cookies=*|--cookies-f*) return 0 ;;
    esac
  done
  return 1
}

# browser_from_id <macOS bundle id | Linux .desktop name> — the matching
# yt-dlp --cookies-from-browser name, empty when yt-dlp can't read that
# browser (Arc, …).
browser_from_id() {
  case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
    com.brave.browser*|brave*) echo brave ;;
    com.google.chrome*|google-chrome*) echo chrome ;;
    org.chromium.chromium*|chromium*) echo chromium ;;
    com.microsoft.edgemac*|microsoft-edge*) echo edge ;;
    org.mozilla.firefox*|firefox*) echo firefox ;;
    com.apple.safari*) echo safari ;;
    com.vivaldi.vivaldi*|vivaldi*) echo vivaldi ;;
    com.operasoftware.opera*|opera*) echo opera ;;
  esac
}

# The browser the user actually browses with — the one most likely to hold a
# signed-in YouTube session.
default_browser() {
  local id=""
  local plist="$HOME/Library/Preferences/com.apple.LaunchServices/com.apple.launchservices.secure.plist"
  if [ "$(uname -s)" = "Darwin" ] && [ -f "$plist" ]; then
    id=$(plutil -extract LSHandlers json -o - "$plist" 2>/dev/null | node -e '
      let s = "";
      process.stdin.on("data", d => s += d).on("end", () => {
        try {
          const h = JSON.parse(s).find(h => h.LSHandlerURLScheme === "https");
          if (h && h.LSHandlerRoleAll) console.log(h.LSHandlerRoleAll);
        } catch {}
      });' 2>/dev/null) || id=""
  elif command -v xdg-settings &>/dev/null; then
    id=$(xdg-settings get default-web-browser 2>/dev/null) || id=""
  fi
  browser_from_id "$id"
}

# run_ytdlp <args...> — runs yt-dlp with its stderr still on screen, and also
# copied into $YTDLP_ERR so the caller can tell a bot check from a dead URL.
# A plain pipeline rather than `2> >(tee …)`: a process substitution may still
# be writing when the file is grepped. Returns yt-dlp's own exit code
# (pipefail reports the rightmost failure, and tee doesn't fail).
run_ytdlp() {
  local rc=0
  if [ -z "$YTDLP_ERR" ]; then
    yt-dlp "$@" || rc=$?
    return $rc
  fi
  { yt-dlp "$@" 2>&1 1>&3 3>&- | tee "$YTDLP_ERR" >&2; } 3>&1 || rc=$?
  return $rc
}

# use_default_browser_cookies <log prefix> — point yt-dlp at the default
# browser's cookies. Fails, with a warning, when there is no browser yt-dlp
# can read. Call it outside any subshell: COOKIE_BROWSER is a global, and
# every later yt-dlp call of this run reuses it.
use_default_browser_cookies() {
  local b
  b=$(default_browser)
  if [ -z "$b" ]; then
    warn "Couldn't detect a default browser yt-dlp can read cookies from — use -b <browser>"
    return 1
  fi
  COOKIE_BROWSER="$b"
  log "$1 cookies from $COOKIE_BROWSER (choose another with -b)"
  return 0
}

# Called after a failed yt-dlp run: when YouTube wants a signed-in session and
# the user gave no identity of their own, adopt the default browser's cookies.
# Succeeds when the caller should retry.
adopt_browser_cookies() {
  ytdlp_wants_login "$YTDLP_ERR" || return 1
  has_user_credentials && return 1
  use_default_browser_cookies "YouTube asks for a signed-in session — retrying with"
}

# yt-dlp exits 2 when it rejects its options. Falling back to CDP would only
# bury a typo under an unrelated "no video found".
ytdlp_bad_options() {
  err "yt-dlp rejected its options (see its error above)"
  if [ ${#YTDLP_EXTRA[@]} -gt 0 ]; then
    warn "Forwarded to yt-dlp: $(safe_args "${YTDLP_EXTRA[@]}") — check them with 'yt-dlp --help'"
  fi
}

# ytdlp_reason — the first error yt-dlp gave, safe to quote. Empty without one.
ytdlp_reason() {
  if [ -s "$YTDLP_ERR" ]; then grep -m1 '^ERROR:' "$YTDLP_ERR" | redact || true; fi
}

# incomplete_listing <count> — after a dry-run in which yt-dlp printed URLs and
# then failed: they are not the whole answer.
incomplete_listing() {
  local reason
  reason=$(ytdlp_reason)
  err "Incomplete: yt-dlp failed after $1 URL(s)"
  if [ -n "$reason" ]; then warn "yt-dlp: ${reason#ERROR: }"; fi
}

# Explain a yt-dlp failure on YouTube. The CDP fallback can't help there:
# googlevideo streams need tokens only YouTube's own player mints, and the
# extractor deliberately ranks youtube hosts last.
youtube_failure_hint() {
  if ytdlp_bot_check "$YTDLP_ERR"; then
    if [ -n "$COOKIE_BROWSER" ]; then
      err "YouTube still asks to sign in, even with cookies from $COOKIE_BROWSER"
      warn "Sign in to YouTube in $COOKIE_BROWSER, or pick another browser: snatch -b firefox '<url>'"
    else
      err "YouTube asks to sign in to confirm you're not a bot"
      warn "Use your browser's session: snatch -b brave '<url>' (or chrome, firefox, safari…)"
    fi
    warn "Or export cookies: snatch -c cookies.txt '<url>'"
    warn "  https://github.com/yt-dlp/yt-dlp/wiki/FAQ#how-do-i-pass-cookies-to-yt-dlp"
  elif ytdlp_wants_login "$YTDLP_ERR"; then
    # Private list or video: only the right signed-in account can open it.
    local reason
    reason=$(ytdlp_reason)
    if has_user_credentials; then
      local from="your cookies"
      if [ -n "$COOKIE_BROWSER" ]; then from="cookies from $COOKIE_BROWSER"; fi
      if is_personal_youtube_list "$URL"; then
        err "YouTube didn't recognise your account, even with $from"
      else
        err "YouTube refused access, even with $from"
      fi
      if [ -n "$reason" ]; then warn "yt-dlp: ${reason#ERROR: }"; fi
      if [ -n "$COOKIE_BROWSER" ]; then
        warn "Sign in to YouTube in $COOKIE_BROWSER, or pick another browser: snatch -b firefox '<url>'"
      fi
    else
      err "YouTube only shows this to a signed-in account"
      if [ -n "$reason" ]; then warn "yt-dlp: ${reason#ERROR: }"; fi
      warn "Use your browser's session: snatch -b brave '<url>' (or chrome, firefox, safari…)"
    fi
    warn "Or export cookies: snatch -c cookies.txt '<url>'"
  else
    # Quote yt-dlp's own reason: in dry-run its stderr was never shown.
    local reason
    reason=$(ytdlp_reason)
    err "yt-dlp failed on this YouTube URL (the browser fallback can't help on YouTube)"
    if [ -n "$reason" ]; then warn "yt-dlp: ${reason#ERROR: }"; fi
    if [ -n "$COOKIE_BROWSER" ] && echo "$reason" | grep -qi "cookie"; then
      warn "Couldn't read cookies from $COOKIE_BROWSER — pick another browser with -b"
    else
      warn "Try updating yt-dlp: brew upgrade yt-dlp"
    fi
  fi
}

# --- YouTube playlists ------------------------------------------------------

# sanitize_dirname <title> — a playlist title made safe as one folder name.
# Bash strings can't hold NUL, so dropping control characters covers it.
sanitize_dirname() {
  local s="$1"
  s="${s//\//_}"
  s="${s//:/_}"
  s=$(printf '%s' "$s" | tr -d '\001-\037\177')
  # No hidden folder, no leading or trailing blanks.
  s="${s#"${s%%[![:space:].]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  if [ -z "$s" ]; then s="youtube-playlist"; fi
  printf '%s' "$s"
}

# playlist_dir_name <title> — the folder a playlist goes into: -o when given,
# else its sanitized title (first line only: a forwarded --print could add
# more).
playlist_dir_name() {
  if [ -n "$OUTPUT" ]; then
    printf '%s' "$OUTPUT"
  else
    sanitize_dirname "${1%%$'\n'*}"
  fi
}

# resolve_playlist_dir <url> — set PLAYLIST_DIR: -o when given, else the
# playlist's title. Reading the title is also the auth probe: when it fails
# for want of a signed-in session, retry once with the default browser's
# cookies. Must run in the main shell (never inside $(...)), or both
# PLAYLIST_DIR and COOKIE_BROWSER would be lost. Returns 0 on success, 2 when
# yt-dlp rejected the options, 1 otherwise (PLAYLIST_DIR stays empty).
resolve_playlist_dir() {
  local url="$1" auth=() title="" rc=0
  build_ytdlp_auth_args auth
  title=$(run_ytdlp --no-check-certificates --no-warnings --flat-playlist -I 0 \
    -O "playlist:%(title)s" ${auth[@]+"${auth[@]}"} "$url") || rc=$?
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 2 ] && adopt_browser_cookies; then
    build_ytdlp_auth_args auth
    rc=0
    title=$(run_ytdlp --no-check-certificates --no-warnings --flat-playlist -I 0 \
      -O "playlist:%(title)s" ${auth[@]+"${auth[@]}"} "$url") || rc=$?
  fi
  if [ "$rc" -eq 2 ]; then return 2; fi
  if [ "$rc" -ne 0 ]; then return 1; fi

  local dir
  dir=$(playlist_dir_name "$title")
  # Created up front so the archive always has a home.
  if ! mkdir -p -- "$dir"; then
    err "Couldn't create the folder: $dir"
    return 1
  fi
  PLAYLIST_DIR="$dir"
  return 0
}

# Download a whole YouTube playlist into PLAYLIST_DIR. The archive makes a
# rerun skip what is already there; --no-abort-on-error keeps one dead video
# from stopping the rest. Same return codes as try_ytdlp.
try_ytdlp_playlist() {
  local url="$1" rc=0
  resolve_playlist_dir "$url" || return $?
  log "Downloading the playlist into: $PLAYLIST_DIR/"

  local ytdlp_args=()
  build_ytdlp_args ytdlp_args
  debug_ytdlp "${ytdlp_args[@]}" "$url"
  run_ytdlp "${ytdlp_args[@]}" "$url" || rc=$?
  # The list opened, but the videos may still hit the bot check. Only that is
  # worth a second pass with cookies — the archive skips what already landed.
  # A private or deleted entry is not: cookies won't bring it back.
  if [ "$rc" -eq 1 ] && ytdlp_bot_check "$YTDLP_ERR" && adopt_browser_cookies; then
    build_ytdlp_args ytdlp_args
    debug_ytdlp "${ytdlp_args[@]}" "$url"
    rc=0
    run_ytdlp "${ytdlp_args[@]}" "$url" || rc=$?
  fi
  case "$rc" in
    0) return 0 ;;
    2) return 2 ;;
    *) return 1 ;;
  esac
}

# After a playlist run that downloaded some videos but not all.
playlist_failure_summary() {
  local n=0
  if [ -s "$YTDLP_ERR" ]; then
    n=$(grep -c '^ERROR:' "$YTDLP_ERR" || true)
  fi
  if [ "${n:-0}" -gt 0 ]; then
    warn "Playlist finished — $n video(s) failed (see above). Rerun the same command to retry them; downloaded videos are skipped."
  else
    warn "Playlist finished with errors (see above). Rerun the same command to retry; downloaded videos are skipped."
  fi
  log "Videos saved to $PLAYLIST_DIR/"
}

# download_archive <folder> — the archive yt-dlp records a playlist's videos in:
# the folder's own, unless the user forwarded another one, or none.
download_archive() {
  local archive="$1/.snatch-archive" a prev=""
  for a in ${YTDLP_EXTRA[@]+"${YTDLP_EXTRA[@]}"}; do
    if [ "$prev" = --download-archive ]; then archive="$a"; prev=""; continue; fi
    case "$a" in
      --download-archive=*) archive="${a#*=}" ;;
      --no-download-archive) archive="" ;;
    esac
    prev="$a"
  done
  # shellcheck disable=SC2088  # a literal ~, as yt-dlp expands it itself
  case "$archive" in "~/"*) archive="$HOME/${archive#??}" ;; esac
  printf '%s' "$archive"
}

# archive_video_count <archive> — YouTube videos a download archive records
# (`youtube <id>` lines, the ones --remove-from-wl acts on). 0 without one.
archive_video_count() {
  local n=0
  if [ -f "$1" ]; then
    n=$(grep -cE '^[[:space:]]*youtube[[:space:]]+[A-Za-z0-9_-]+[[:space:]]*$' "$1" || true)
  fi
  printf '%s' "${n:-0}"
}

at_terminal() { [ -t 0 ] && [ -t 2 ]; }

# confirm_forwarded_archive — the folder's own archive only holds this list's
# videos, but one forwarded after -- may hold every video ever downloaded, and
# all of them leave Watch Later. Asked before the download, in a terminal only:
# a script goes on.
confirm_forwarded_archive() {
  local archive n reply=""
  archive=$(download_archive "")
  [ "$archive" != "/.snatch-archive" ] || return 0
  n=$(archive_video_count "$archive")
  [ "$n" -gt 0 ] || return 0
  warn "$archive already records $n video(s): --remove-from-wl removes from Watch Later those that are in it too, wherever they were downloaded from"
  at_terminal || return 0
  read -rp "Go on? [y/N] " reply || true
  case "$reply" in
    y|Y|yes|Yes) return 0 ;;
  esac
  err "Stopped: nothing was downloaded or removed"
  return 1
}

# refresh_watch_later_jar — export the current session into WL_COOKIE_JAR
# right before the removal. Google rotates session cookies during a long
# download, so a jar taken when the download started (or dumped when it
# exited) can be stale and get a 302 from the Watch Later page. yt-dlp
# rewrites its --cookies file on exit with every cookie it holds, the
# --cookies-from-browser ones included. Opening the list (title only, stdout
# discarded) also proves the session still works. Same auth args as every
# other call; our --cookies comes last, so that nothing else receives the
# session. Only called when the session comes from a browser (see wl_identity).
refresh_watch_later_jar() {
  local auth=() rc=0
  build_ytdlp_auth_args auth
  run_ytdlp --no-check-certificates --no-warnings \
    --flat-playlist -I 0 -O "playlist:%(title)s" ${auth[@]+"${auth[@]}"} \
    --cookies "$WL_COOKIE_JAR" "$URL" \
    >/dev/null || rc=$?
  return "$rc"
}

# remove_archived_from_watch_later — --remove-from-wl, after the playlist
# download: remove every video recorded in the download's archive from Watch
# Later. Fails when any removal failed; the downloads stay either way.
remove_archived_from_watch_later() {
  local archive n
  archive=$(download_archive "$PLAYLIST_DIR")
  n=$(archive_video_count "$archive")
  if [ "$n" -eq 0 ]; then
    log "Watch Later left as is: no downloaded video to remove"
    return 0
  fi
  # Same account as the download, or nothing.
  if ! wl_identity; then
    err "More than one set of cookies: not removing anything from Watch Later"
    return 1
  fi
  # A cookies file is the user's own (and yt-dlp has just updated it): used
  # as-is. Otherwise take a fresh copy of the browser session now, not the one
  # the download started with.
  if [ -n "$WL_FILE" ]; then
    WL_COOKIE_JAR="$WL_FILE"
  elif ! refresh_watch_later_jar; then
    err "Couldn't read your current YouTube session to remove the downloaded videos from Watch Later"
    warn "The videos are downloaded and kept in $PLAYLIST_DIR/ — rerun the same command to retry: downloaded videos are skipped."
    return 1
  fi
  log "Removing the $n downloaded video(s) from Watch Later..."
  local out="" rc=0 removed=0
  out=$(SNATCH_VERBOSE="$($VERBOSE && echo 1 || echo 0)" \
    node "$EXTRACT_SCRIPT" --remove-from-wl "$WL_COOKIE_JAR" "$archive") || rc=$?
  if [ -n "$out" ]; then
    removed=$(grep -c . <<< "$out" || true)
  fi
  if [ "$rc" -ne 0 ]; then
    err "Couldn't remove every downloaded video from Watch Later (removed ${removed})"
    warn "The videos are downloaded and kept in $PLAYLIST_DIR/ — rerun the same command to retry: downloaded videos are skipped."
    return 1
  fi
  if [ "$removed" -gt 0 ]; then
    ok "Removed $removed video(s) from Watch Later"
  else
    log "Watch Later already had none of the downloaded videos"
  fi
  return 0
}

# --- Download logic --------------------------------------------------------

# Returns 0 on success, 2 when yt-dlp rejected the options, 1 otherwise.
try_ytdlp() {
  local url="$1"
  log "Trying yt-dlp..."

  if is_youtube_playlist_url "$url"; then
    local prc=0
    try_ytdlp_playlist "$url" || prc=$?
    return "$prc"
  fi

  local ytdlp_args=()
  build_ytdlp_args ytdlp_args

  debug_ytdlp "${ytdlp_args[@]}" "$url"

  # Peek at what yt-dlp would download before committing. If yt-dlp's
  # generic extractor is about to pull a YouTube trailer from a non-YouTube
  # page (common on streaming aggregators that embed a trailer iframe),
  # skip yt-dlp and fall through to CDP extraction instead. Skipped on
  # YouTube itself, where it is pointless and one more request for the bot
  # check to flag.
  if ! is_youtube_url "$url"; then
    local auth=() peek
    build_ytdlp_auth_args auth
    # `|| true`: head closes the pipe after 5 lines and yt-dlp then fails, but
    # what it printed is what we came for.
    peek=$(yt-dlp --no-check-certificates --no-warnings ${auth[@]+"${auth[@]}"} -g "$url" 2>/dev/null | head -5) || true
    if [ -n "$peek" ] && echo "$peek" | grep -qi 'googlevideo\.com\|youtube\.com'; then
      warn "yt-dlp returned a YouTube URL for a non-YouTube page (likely a trailer) — skipping to CDP extraction"
      return 1
    fi
  fi

  local rc=0
  run_ytdlp "${ytdlp_args[@]}" "$url" || rc=$?
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 2 ] && adopt_browser_cookies; then
    build_ytdlp_args ytdlp_args
    debug_ytdlp "${ytdlp_args[@]}" "$url"
    rc=0
    run_ytdlp "${ytdlp_args[@]}" "$url" || rc=$?
  fi
  case "$rc" in
    0) return 0 ;;
    2) return 2 ;;
    *) return 1 ;;
  esac
}

# Prints the URLs. Returns 1 without any, 3 when the extractor failed after
# printing some.
extract_with_cdp() {
  local url="$1"
  log "yt-dlp failed, extracting video URL with CDP..."

  # Reuse the caller-owned scratch file. A mktemp here would be registered in
  # TMPFILES inside a command-substitution subshell, so the EXIT trap would
  # never see it and the file — which holds verbose signed URLs — would be
  # left in /tmp. Each `2>` redirection truncates, so one file serves every hop.
  local stderr_output="${CDP_STDERR:-}"
  if [ -z "$stderr_output" ]; then stderr_output=$(mktemp); fi

  local env_args=()
  if $VERBOSE; then env_args+=(SNATCH_VERBOSE=1); fi
  if [ -n "$COOKIES" ]; then env_args+=(SNATCH_COOKIES="$COOKIES"); fi
  if $ALL_SERVERS; then env_args+=(SNATCH_ALL_SERVERS=1); fi
  # Ask the extractor for the full plan: per-URL Referer/Origin of the frame
  # that actually fetched it, plus the browser's cookie jar. Each iframe hop
  # below reuses these same paths, so the last hop — the one that produced
  # the URLs we return — is the one whose context we keep.
  if [ -n "$PLAN_JSON" ]; then env_args+=(SNATCH_JSON_OUT="$PLAN_JSON"); fi
  if [ -n "$COOKIE_JAR" ]; then env_args+=(SNATCH_COOKIE_JAR="$COOKIE_JAR"); fi

  local result rc=0
  if [ ${#env_args[@]} -gt 0 ]; then
    result=$(env ${env_args[@]+"${env_args[@]}"} node "$EXTRACT_SCRIPT" "$url" 2>"$stderr_output") || rc=$?
  else
    result=$(node "$EXTRACT_SCRIPT" "$url" 2>"$stderr_output") || rc=$?
  fi

  if [ -f "$stderr_output" ]; then
    local errmsg
    errmsg=$(cat "$stderr_output")

    if $VERBOSE && [ -n "$errmsg" ]; then
      debug "CDP stderr output:"
      redact <<< "$errmsg" >&2
    fi

    # Diagnostic error codes — only trust them when no URLs were extracted.
    # Site pages routinely include `401`/`403` as substrings in tokens, ASNs,
    # timestamps, and debug URLs; matching those as auth failures while real
    # URLs are being returned is a false positive.
    if [ -z "$result" ]; then
      if echo "$errmsg" | grep -qi "BRAVE_SHIELDS_BLOCK\|ERR_BLOCKED_BY_CLIENT"; then
        err "Brave Shields blocked this streaming-embed host"
        warn "Brave's built-in adblocker can't be disabled via CLI. Install Chromium and retry:"
        warn "  brew install --cask chromium"
        warn "Or set SNATCH_CHROME=/path/to/another/chromium-browser"
        return 1
      fi
      if echo "$errmsg" | grep -qi "CAPTCHA_REQUIRED"; then
        err "This site requires a captcha"
        warn "Export cookies from your browser and use: snatch -c cookies.txt '$(safe_url "$url")'"
        warn "Tip: use a browser extension like 'Get cookies.txt LOCALLY' to export cookies"
        return 1
      fi
      if echo "$errmsg" | grep -qi "unauthorized\|forbidden\|HTTP/[12][^0-9]*40[13]"; then
        err "This site requires authentication"
        return 1
      fi
      if echo "$errmsg" | grep -qi "paywall\|premium\|subscribe"; then
        err "Premium content, login required"
        return 1
      fi
      if echo "$errmsg" | grep -qi "widevine\|encrypted.*media"; then
        err "DRM-protected content cannot be downloaded"
        return 1
      fi
      if echo "$errmsg" | grep -qi "timeout\|timed.out"; then
        err "Page took too long to load"
        return 1
      fi
    fi
  fi

  if [ -z "$result" ]; then
    return 1
  fi

  # Handle iframe results (recursive extraction, up to 3 levels deep).
  # Embed hosts often chain (site → embed gateway → final player) so allow
  # several hops before giving up.
  local current_url="$url"
  local depth=0
  local max_depth=3
  local first_line
  first_line=$(echo "$result" | head -1)

  # If the extractor already followed the chain internally in its existing
  # Chrome session (cookies preserved) and still came back with only an
  # IFRAME: result, do not re-spawn a pristine Chrome to repeat the dead
  # chain. The token URLs would just fail again and the user gets a
  # confusing duplicate error.
  if grep -q "INTERNAL_FOLLOW_EXHAUSTED" "$stderr_output" 2>/dev/null; then
    if [[ "$first_line" == IFRAME:* ]]; then
      err "No video found (followed embed chain in same browser session)"
      return 1
    fi
  fi

  while [[ "$first_line" == IFRAME:* && $depth -lt $max_depth ]]; do
    local iframe_url="${first_line#IFRAME:}"
    if [[ "$iframe_url" == //* ]]; then
      iframe_url="https:$iframe_url"
    elif [[ "$iframe_url" == /* ]]; then
      local base
      base=$(echo "$current_url" | grep -oE '^https?://[^/?#]+')
      iframe_url="${base}${iframe_url}"
    fi
    warn "Following iframe (depth $((depth+1))): $(safe_url "$iframe_url")"
    # Same file, truncated per hop — see the note above about subshell TMPFILES.
    local next_stderr="$stderr_output"
    # Build a fresh env-arg array that also includes SNATCH_REFERER, so embed
    # hosts (cloudnestra, vidsrc, streamtape, …) that enforce referer checks
    # or Cloudflare challenges don't 403 the recursion.
    local iframe_env=(${env_args[@]+"${env_args[@]}"} "SNATCH_REFERER=$current_url")
    rc=0
    result=$(env "${iframe_env[@]}" node "$EXTRACT_SCRIPT" "$iframe_url" 2>"$next_stderr") || rc=$?
    if $VERBOSE && [ -s "$next_stderr" ]; then
      debug "CDP stderr (iframe depth $((depth+1))):"
      redact < "$next_stderr" >&2
    fi
    if [ -z "$result" ]; then
      if grep -qi "BRAVE_SHIELDS_BLOCK\|ERR_BLOCKED_BY_CLIENT" "$next_stderr" 2>/dev/null; then
        err "Brave Shields blocked the embed host: $(safe_url "$iframe_url")"
        warn "Brave's built-in adblocker can't be disabled via CLI. Install Chromium:"
        warn "  brew install --cask chromium"
        warn "Or set SNATCH_CHROME=/path/to/another/chromium-browser"
      fi
      return 1
    fi
    current_url="$iframe_url"
    first_line=$(echo "$result" | head -1)
    depth=$((depth + 1))
  done

  if [[ "$first_line" == IFRAME:* ]]; then
    err "Iframe nesting exceeded max depth ($max_depth)"
    return 1
  fi

  echo "$result"
  # URLs, but the extractor died before it was done: the list may be cut short.
  [ "$rc" -eq 0 ] || return 3
}

# no_video_found — why the extraction came back empty. A page that never
# opened, or a missing browser, is not a page without a video.
no_video_found() {
  local reason=""
  if [ -s "$CDP_STDERR" ]; then
    reason=$(grep -m1 '^EXTRACT_ERROR:' "$CDP_STDERR" | redact || true)
    reason="${reason#EXTRACT_ERROR:}"
  fi
  case "$reason" in
    ""|NO_VIDEO_URL_FOUND) err "No video URL found on this page" ;;
    *) err "Couldn't look for a video in the browser: $reason" ;;
  esac
}

# --- Extraction plan helpers ----------------------------------------------
# The plan is what makes a CDP-extracted URL actually downloadable: the
# Referer/Origin of the *frame that fetched it* (for a nested embed that is
# the embed host, not the page the user typed), the Chrome UA the token was
# issued to, and the session cookie jar. Reading it goes through the
# extractor's `--render` mode so bash never parses JSON and `jq` stays out of
# the dependency list.

have_plan() { [ -n "$PLAN_JSON" ] && [ -s "$PLAN_JSON" ]; }

# plan_get <index> <field> — prints the value, empty when unavailable.
plan_get() {
  have_plan || return 0
  node "$EXTRACT_SCRIPT" --render "$PLAN_JSON" get "$1" "$2" 2>/dev/null || true
}

# plan_ytdlp_args <array-name> <index> — fills the array with the yt-dlp args
# for that candidate. NUL-separated on the wire so URLs and header values
# survive any quoting. Empty when there's no usable plan — the extractor may
# have died before writing one: we then don't know which Referer the browser
# sent, and never make one up.
plan_ytdlp_args() {
  local index="$2" _pargs=() a
  if have_plan; then
    while IFS= read -r -d '' a; do
      _pargs+=("$a")
    done < <(node "$EXTRACT_SCRIPT" --render "$PLAN_JSON" args "$index" 2>/dev/null)
  fi
  if [ ${#_pargs[@]} -eq 0 ]; then
    debug "No plan args for candidate $index — no Referer to send"
  fi
  set_array "$1" ${_pargs[@]+"${_pargs[@]}"}
}

# Build a `Cookie: a=b; c=d` header for <url> out of the Netscape jar, so the
# ffmpeg fallback presents the same session as yt-dlp does via --cookies (curl
# reads the jar itself). Matches a cookie domain against the host, honouring the leading
# dot for subdomains.
cookie_header_for() {
  local target="$1" host scheme path
  [ -s "$COOKIE_JAR" ] || return 0
  scheme=$(printf '%s' "$target" | sed -E 's#^([a-zA-Z]+)://.*#\1#')
  host=$(printf '%s' "$target" | sed -E 's!^[a-zA-Z]+://([^/?#]*).*!\1!' | tr '[:upper:]' '[:lower:]')
  host="${host##*@}"   # user:password@host
  host="${host%%:*}"
  path=$(printf '%s' "$target" | sed -E 's!^[a-zA-Z]+://[^/?#]*!!; s![?#].*!!')
  [ -n "$path" ] || path="/"
  awk -v host="$host" -v scheme="$scheme" -v path="$path" '
    /^#HttpOnly_/ { sub(/^#HttpOnly_/, "") }
    /^#/ { next }
    NF < 7 { next }
    {
      d = $1; sub(/^\./, "", d)
      ok = 0
      if (host == d) {
        ok = 1
      } else if ($2 == "TRUE") {
        # Parent-domain match, and ONLY when the cookie opted into
        # subdomains. index() returns 0 when the suffix is absent, which for
        # two equal-length names also equals length(host)-length(d) — that
        # arithmetic alone would hand good.com cookies to evil.com.
        pos = index(host, "." d)
        if (pos > 0 && pos == length(host) - length(d)) ok = 1
      }
      if (!ok) next
      if ($4 == "TRUE" && scheme != "https") next   # Secure: https only
      p = $3; if (p == "") p = "/"
      # RFC 6265 path match: /foo covers /foo and /foo/x, never /foobar.
      if (path != p) {
        if (substr(path, 1, length(p)) != p) next
        if (p !~ /\/$/ && substr(path, length(p) + 1, 1) != "/") next
      }
      printf "%s%s=%s", (n++ ? "; " : ""), $6, $7
    }
  ' FS='\t' "$COOKIE_JAR"
}

# The user named the output through yt-dlp's own option (`-- -o ...`).
forwards_output() {
  local a
  for a in ${YTDLP_EXTRA[@]+"${YTDLP_EXTRA[@]}"}; do
    case "$a" in -o|-o?*|--output|--output=*) return 0 ;; esac
  done
  return 1
}

# fallback_name — set FALLBACK_NAME, the file the curl / ffmpeg fallbacks write:
# what yt-dlp would have used, from -o or from a forwarded `-- -o` and `-- -P`.
# Fails when only yt-dlp could work it out.
fallback_name() {
  FALLBACK_NAME="${OUTPUT:-video}.mp4"
  local a prev="" value name="" dir=""
  for a in ${YTDLP_EXTRA[@]+"${YTDLP_EXTRA[@]}"}; do
    value=""
    case "$prev" in
      -o|--output|-P|--paths) value="$a"; a="$prev" ;;
      *)
        case "$a" in
          --output=*|--paths=*) value="${a#*=}" ;;
          -o?*|-P?*) value="${a:2}" ;;
        esac ;;
    esac
    if [ -z "$value" ]; then prev="$a"; continue; fi
    prev=""
    # "thumbnail:..." and the like name something else than the video.
    case "$a" in
      -o*|--output*)
        if ! [[ "$value" =~ ^[a-z_]+: ]] || [[ "$value" == default:* ]]; then name="${value#default:}"; fi ;;
      -P*|--paths*)
        if ! [[ "$value" =~ ^[a-z_]+: ]] || [[ "$value" == home:* ]]; then dir="${value#home:}"; fi ;;
    esac
  done
  if [ -n "$name" ]; then
    FALLBACK_NAME="${name//'%(ext)s'/mp4}"
    if [ "$name" = "-" ] || [[ "$FALLBACK_NAME" == *'%('* ]]; then
      err "Only yt-dlp can write to '-o $name', and it failed: retry with a plain name, e.g. -o my-video"
      return 1
    fi
    FALLBACK_NAME="${FALLBACK_NAME//%%/%}"
  fi
  if [ -n "$dir" ] && [[ "$FALLBACK_NAME" != /* ]]; then FALLBACK_NAME="${dir%/}/$FALLBACK_NAME"; fi
  case "$FALLBACK_NAME" in -*) FALLBACK_NAME="./$FALLBACK_NAME" ;; esac
}

# The user told yt-dlp not to replace a file (`-- --no-overwrites`).
keeps_existing() {
  local a keep=1
  for a in ${YTDLP_EXTRA[@]+"${YTDLP_EXTRA[@]}"}; do
    case "$a" in
      -w|--no-overwrites|--no-force-overwrites) keep=0 ;;
      --force-overwrites|--yes-overwrites) keep=1 ;;
    esac
  done
  return "$keep"
}

# is_complete_media <file> — true for a video (or audio) file that is all there
# and that can be read; false for what a server sends instead of it (an HTML
# page, a JSON error, an image) and for a truncated file. The structure comes
# first, because ffprobe is happy with a file whose end is missing. ffprobe then
# confirms, and decides alone for the containers we can't check.
is_complete_media() {
  local info rc=0
  [ -s "$1" ] || return 1
  node "$EXTRACT_SCRIPT" --check-media "$1" >/dev/null 2>&1 || rc=$?
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 3 ]; then return 1; fi
  if ! command -v ffprobe &>/dev/null; then
    [ "$rc" -eq 0 ]
    return
  fi
  info=$(ffprobe -v error -show_entries format=duration:stream=codec_type \
    -of default=noprint_wrappers=1 -i "file:$1" 2>/dev/null) || return 1
  grep -qE '^codec_type=(video|audio)$' <<< "$info" || return 1
  [ "$rc" -eq 0 ] || grep -qE '^duration=[0-9.]*[1-9]' <<< "$info"
}

download_extracted_url() {
  local video_url="$1"
  local index="${2:-0}"

  # Refuse early on real DRM rather than letting yt-dlp grind through
  # fragments and fail with an opaque error.
  if [ "$(plan_get "$index" drm)" = "true" ]; then
    err "DRM-protected content cannot be downloaded"
    return 1
  fi

  local ytdlp_args=()
  build_ytdlp_args ytdlp_args

  local plan_args=()
  plan_ytdlp_args plan_args "$index"
  ytdlp_args+=(${plan_args[@]+"${plan_args[@]}"})

  # Same identity for the curl / ffmpeg fallbacks: a CDN that checks Referer
  # usually checks Origin and User-Agent too, and a mismatch between our three
  # downloaders would make failures impossible to reason about.
  # Empty means the browser sent none (or we don't know): neither do we.
  local referer origin user_agent
  referer=$(plan_get "$index" referer)
  origin=$(plan_get "$index" origin)
  user_agent=$(plan_get "$index" user_agent)

  # When the user didn't pass -o, the generic extractor would use the raw m3u8
  # URL (with query string) as title — that blows past the 255-byte filename
  # limit. Force a sane template derived from the source page.
  if [ -z "$OUTPUT" ] && ! forwards_output; then
    ytdlp_args+=(-o "%(extractor)s-%(id).100B.%(ext)s")
  fi

  debug "Downloading extracted URL: $(safe_url "$video_url") (referer: $(safe_url "${referer:-none}"))"

  # Try yt-dlp on the extracted URL first (handles m3u8 well)
  if yt-dlp "${ytdlp_args[@]}" "$video_url"; then
    return 0
  fi

  local curl=false
  case "$video_url" in
    *.mp4*) curl=true ;;
    *m3u8*|*mpd*) ;;
    *) return 1 ;;
  esac

  # Both fallbacks download into a new folder next to the final name, and only a
  # complete video moves out of it: an interrupted or refused download must
  # neither look like a finished one nor touch any file that was already there.
  fallback_name || return 1
  local fname="$FALLBACK_NAME" dir part done=true
  dir=$(dirname "$fname")
  if [ -d "$fname" ]; then
    err "Can't save the video: $fname is a folder"
    return 1
  fi
  if [ -e "$fname" ] && keeps_existing; then
    err "Not replacing $fname, as asked (--no-overwrites)"
    return 1
  fi
  mkdir -p -- "$dir" || return 1
  PART_DIR=$(mktemp -d "$dir/.snatch-part.XXXXXX") || { PART_DIR=""; return 1; }
  part="$PART_DIR/video.mp4"

  if $curl; then
    log "Falling back to curl..."
    # -f: without it curl saves the body of a 403 or 404 and exits 0.
    local curl_args=(-fL --progress-bar -o "$part")
    if [ -n "$referer" ]; then curl_args+=(-e "$referer"); fi
    if [ -n "$user_agent" ]; then curl_args+=(-A "$user_agent"); fi
    if [ -n "$origin" ]; then curl_args+=(-H "Origin: $origin"); fi
    # The jar itself rather than a Cookie header: curl then picks the cookies for
    # each host of a redirect, and `ps` doesn't show them.
    if [ -s "$COOKIE_JAR" ]; then curl_args+=(-b "$COOKIE_JAR"); fi
    if ! curl "${curl_args[@]}" -- "$video_url"; then
      warn "curl failed to download the URL"
      done=false
    fi
  else
    log "Falling back to ffmpeg..."
    local hdrs="" cookie_hdr ff_args=(-y) fflog="$PART_DIR/ffmpeg.log"
    cookie_hdr=$(cookie_header_for "$video_url")
    if [ -n "$referer" ]; then hdrs+="Referer: ${referer}"$'\r\n'; fi
    if [ -n "$origin" ]; then hdrs+="Origin: ${origin}"$'\r\n'; fi
    if [ -n "$cookie_hdr" ]; then hdrs+="Cookie: ${cookie_hdr}"$'\r\n'; fi
    if [ -n "$hdrs" ]; then ff_args+=(-headers "$hdrs"); fi
    if [ -n "$user_agent" ]; then ff_args+=(-user_agent "$user_agent"); fi
    if ! ffmpeg "${ff_args[@]}" -i "$video_url" -c copy -bsf:a aac_adtstoasc "$part" 2>&1 \
         | tee "$fflog" | tail -5 | redact >&2; then
      warn "ffmpeg failed to download the stream"
      done=false
    # ffmpeg skips a segment it can't get, and still exits 0.
    elif grep -qiE 'Failed to open segment|failed too many times, skipping|Stream ends prematurely' "$fflog"; then
      warn "Parts of the stream are missing"
      done=false
    fi
  fi

  if $done && ! is_complete_media "$part"; then
    warn "What was downloaded is not a complete video — the URL may be a player page"
    done=false
  fi
  if $done && ! mv -f -- "$part" "$fname"; then done=false; fi
  discard_part
  $done
}

# --- Main ------------------------------------------------------------------

main() {
  parse_args "$@"
  # yt-dlp doesn't mind: it creates the missing file and goes on signed out.
  if [[ -n "$COOKIES" ]] && [[ ! -r "$COOKIES" || -d "$COOKIES" ]]; then
    case "$COOKIES" in
      *=*) err "-c takes a cookies file, not the cookies themselves" ;;
      *) err "Cookies file not found: $COOKIES" ;;
    esac
    exit 1
  fi
  local url="$URL"

  ensure_deps

  # Allocate the plan + cookie-jar paths here rather than inside
  # extract_with_cdp: that function runs in a command substitution, i.e. a
  # subshell, where both the assignments and the TMPFILES registration would
  # be discarded on return.
  PLAN_JSON=$(mktemp)
  COOKIE_JAR=$(mktemp)
  CDP_STDERR=$(mktemp)
  YTDLP_ERR=$(mktemp)
  TMPFILES+=("$PLAN_JSON" "$CDP_STDERR" "$YTDLP_ERR")
  # In dry-run the whole point is a command the user can paste later, so the
  # jar it references has to outlive us. Everywhere else it is scratch.
  if ! $DRY_RUN; then
    TMPFILES+=("$COOKIE_JAR")
  fi

  # The cookies --remove-from-wl calls YouTube with, filled by
  # refresh_watch_later_jar right before the removal. yt-dlp refuses an empty
  # --cookies file ("does not look like a Netscape format cookies file"), so
  # the jar starts with the Netscape header. chmod 600 first: it will hold the
  # whole browser session.
  if $REMOVE_FROM_WL && ! $DRY_RUN; then
    wl_identity || exit 1
    confirm_forwarded_archive || exit 1
    if [ -n "$WL_FILE" ]; then
      WL_COOKIE_JAR="$WL_FILE"
    else
      WL_COOKIE_JAR=$(mktemp)
      TMPFILES+=("$WL_COOKIE_JAR")
      chmod 600 "$WL_COOKIE_JAR"
      printf '# Netscape HTTP Cookie File\n' > "$WL_COOKIE_JAR"
    fi
  fi

  # Watch Later & co. never work anonymously — YouTube just says the list
  # doesn't exist. Use the default browser's session from the first request.
  if is_youtube_playlist_url "$url" && is_personal_youtube_list "$url" \
     && ! has_user_credentials; then
    use_default_browser_cookies "Personal YouTube list — using" || true
  fi

  # Dry-run mode: extract URLs without downloading
  if $DRY_RUN; then
    log "Dry-run mode: extracting URLs only"

    # A playlist lists its videos (watch URLs), not stream URLs: -g would
    # resolve every entry, one request each.
    if is_youtube_playlist_url "$url"; then
      # The jar is only for CDP's ready-to-run command, never reached here.
      rm -f "$COOKIE_JAR"
      local entries="" pauth=() prc=0 tprint=() tmark="snatch-playlist-title:"
      # --remove-from-wl reads the archive in the playlist's folder, named
      # after its title: print it too, tagged, rather than ask a second time.
      if $REMOVE_FROM_WL; then tprint=(--print "playlist:${tmark}%(title)s"); fi
      build_ytdlp_auth_args pauth
      entries=$(run_ytdlp --no-check-certificates --no-warnings --flat-playlist \
        --print url ${tprint[@]+"${tprint[@]}"} ${pauth[@]+"${pauth[@]}"} "$url" 2>/dev/null) || prc=$?
      if [ "$prc" -ne 0 ] && [ "$prc" -ne 2 ] && adopt_browser_cookies; then
        build_ytdlp_auth_args pauth
        prc=0
        entries=$(run_ytdlp --no-check-certificates --no-warnings --flat-playlist \
          --print url ${tprint[@]+"${tprint[@]}"} ${pauth[@]+"${pauth[@]}"} "$url" 2>/dev/null) || prc=$?
      fi
      local ptitle=""
      if $REMOVE_FROM_WL; then
        ptitle=$(grep -m1 "^$tmark" <<< "$entries" || true)
        ptitle="${ptitle#"$tmark"}"
        entries=$(grep -v "^$tmark" <<< "$entries" || true)
      fi
      if [ "$prc" -eq 2 ]; then
        tail -3 "$YTDLP_ERR" | redact >&2
        ytdlp_bad_options
        exit 1
      fi
      if [ "$prc" -ne 0 ]; then
        if [ -n "$entries" ]; then
          printf '%s\n' "$entries"
          incomplete_listing "$(grep -c . <<< "$entries")"
        else
          youtube_failure_hint
        fi
        exit 1
      fi
      if [ -z "$entries" ]; then
        err "This playlist is empty"
        exit 1
      fi
      log "Videos in this playlist: $(printf '%s\n' "$entries" | grep -c .)"
      printf '%s\n' "$entries"
      # Never calls the API in dry-run: only says what a real run would do.
      if $REMOVE_FROM_WL; then
        local wl_archive
        wl_archive=$(download_archive "$(playlist_dir_name "$ptitle")")
        log "Would remove $(archive_video_count "$wl_archive") archived video(s) from Watch Later (${wl_archive:-no archive}) after the download"
      fi
      exit 0
    fi

    local ytdlp_urls="" auth=() rc=0
    build_ytdlp_auth_args auth
    ytdlp_urls=$(run_ytdlp --no-check-certificates --no-warnings ${auth[@]+"${auth[@]}"} -g "$url" 2>/dev/null) || rc=$?
    if [ "$rc" -ne 0 ] && [ "$rc" -ne 2 ] && adopt_browser_cookies; then
      build_ytdlp_auth_args auth
      rc=0
      ytdlp_urls=$(run_ytdlp --no-check-certificates --no-warnings ${auth[@]+"${auth[@]}"} -g "$url" 2>/dev/null) || rc=$?
    fi
    if [ "$rc" -eq 2 ]; then
      tail -3 "$YTDLP_ERR" | redact >&2
      ytdlp_bad_options
      exit 1
    fi

    # Reject yt-dlp output if it's a YouTube URL and the input page isn't
    # YouTube — that's the generic extractor pulling a trailer iframe.
    if [ -n "$ytdlp_urls" ]; then
      if ! is_youtube_url "$url" \
         && echo "$ytdlp_urls" | grep -qi 'googlevideo\.com\|youtube\.com'; then
        warn "yt-dlp returned a YouTube URL for a non-YouTube page (likely a trailer) — ignoring"
        ytdlp_urls=""
      fi
    fi

    local extracted="" xrc=0
    if is_youtube_url "$url"; then
      if [ -z "$ytdlp_urls" ]; then
        youtube_failure_hint
        exit 1
      fi
    else
      extracted=$(extract_with_cdp "$url") || xrc=$?
    fi

    if [ -n "$ytdlp_urls" ]; then
      log "URLs from yt-dlp:"
      echo "$ytdlp_urls"
    fi
    if [ -n "$extracted" ]; then
      log "URLs from CDP extraction:"
      echo "$extracted"

      # A bare URL is rarely enough: the signed token is bound to the embed
      # host's Referer, the Chrome UA and the session cookies. Hand the user
      # the exact command that reproduces what snatch would run.
      if have_plan; then
        local cmd
        cmd=$(node "$EXTRACT_SCRIPT" --render "$PLAN_JSON" cmd 0 2>/dev/null) || cmd=""
        if [ -n "$cmd" ]; then
          log "Ready-to-run yt-dlp command:"
          echo "$cmd"
        fi
        log "Full extraction plan (JSON):"
        cat "$PLAN_JSON"
        if [ -s "$COOKIE_JAR" ]; then
          warn "Session cookies kept at $COOKIE_JAR so the command above still works."
          warn "It holds live session cookies — delete it when you're done."
        fi
      fi
    fi
    if [ -z "$ytdlp_urls" ] && [ -z "$extracted" ]; then
      no_video_found
      exit 1
    fi
    # Some URLs, then a failure: say so, and let a script see it.
    if [ -n "$ytdlp_urls" ] && [ "$rc" -ne 0 ]; then
      incomplete_listing "$(grep -c . <<< "$ytdlp_urls")"
      exit 1
    fi
    if [ -n "$extracted" ] && [ "$xrc" -ne 0 ]; then
      err "Incomplete: the browser extraction failed before it was done"
      exit 1
    fi
    exit 0
  fi

  # Step 1: Try yt-dlp directly
  local rc=0
  try_ytdlp "$url" || rc=$?
  if [ "$rc" -eq 0 ]; then
    if [ -n "$PLAYLIST_DIR" ]; then
      ok "Playlist saved to $PLAYLIST_DIR/"
      # The download worked; a failed removal still fails the run, so a
      # script can tell Watch Later wasn't cleaned up.
      if $REMOVE_FROM_WL && ! remove_archived_from_watch_later; then
        exit 1
      fi
    else
      ok "Download complete!"
    fi
    exit 0
  fi
  if [ "$rc" -eq 2 ]; then
    ytdlp_bad_options
    exit 1
  fi
  # PLAYLIST_DIR is only set once yt-dlp opened the list, so the download did
  # run: some videos failed, not the list. A private or deleted entry is not a
  # sign-in problem; only the bot check deserves the hint on top.
  if [ -n "$PLAYLIST_DIR" ]; then
    if ytdlp_bot_check "$YTDLP_ERR"; then youtube_failure_hint; fi
    playlist_failure_summary
    # What the archive records did download: those can go.
    if $REMOVE_FROM_WL; then remove_archived_from_watch_later || true; fi
    exit 1
  fi
  if is_youtube_url "$url"; then
    youtube_failure_hint
    exit 1
  fi

  # Step 2: Extract video URL with CDP
  local extracted xrc=0
  extracted=$(extract_with_cdp "$url") || xrc=$?

  if [ -z "$extracted" ]; then
    no_video_found
    exit 1
  fi
  if [ "$xrc" -ne 0 ]; then
    warn "The browser extraction failed before it was done: a better source may be missing"
  fi

  # Interactive picker — list every extracted URL and let the user choose.
  # The index is what matters downstream: plan candidates are emitted in the
  # same order as these lines, so index N indexes both.
  local best_url
  local best_index=0
  if $INTERACTIVE; then
    local -a urls=()
    while IFS= read -r line; do
      if [ -n "$line" ]; then urls+=("$line"); fi
    done <<< "$extracted"

    if [ ${#urls[@]} -eq 0 ]; then
      err "No video URL found on this page"
      exit 1
    fi

    if [ ${#urls[@]} -eq 1 ]; then
      best_url="${urls[0]}"
      log "Only one URL found, using it: $(safe_url "$best_url")"
    else
      # Prefer the annotated listing from the plan — format, master/variant,
      # qualities, HTTP status. A bare URL tells the user nothing about which
      # server is actually alive.
      local -a labels=()
      if have_plan; then
        while IFS= read -r line; do
          if [ -n "$line" ]; then labels+=("$line"); fi
        done < <(node "$EXTRACT_SCRIPT" --render "$PLAN_JSON" list 2>/dev/null)
      fi
      log "Multiple sources found — pick one to download:"
      local i=1
      for u in "${urls[@]}"; do
        if [ "${#labels[@]}" -ge "$i" ]; then
          echo "  [$i] $(safe_url "${labels[$((i - 1))]}")" >&2
        else
          echo "  [$i] $(safe_url "$u")" >&2
        fi
        i=$((i + 1))
      done
      local choice
      read -rp "Choice [1]: " choice </dev/tty
      choice="${choice:-1}"
      if ! [[ "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -lt 1 ] || [ "$choice" -gt ${#urls[@]} ]; then
        err "Invalid choice: $choice"
        exit 1
      fi
      best_url="${urls[$((choice - 1))]}"
      best_index=$((choice - 1))
    fi
  else
    # Take the best URL (first line = highest priority). Parameter expansion
    # rather than `echo | head -1`: under `set -o pipefail` head closing the
    # pipe early makes echo die of SIGPIPE and the assignment return 141.
    best_url="${extracted%%$'\n'*}"
    # Skip candidates the plan flagged as DRM. Failing on the top one would
    # hide a perfectly downloadable clear stream ranked just below it.
    if have_plan; then
      local n=0 chosen=""
      while IFS= read -r cand; do
        if [ -n "$cand" ] && [ "$(plan_get "$n" drm)" != "true" ]; then
          chosen="$cand"
          best_index="$n"
          break
        fi
        if [ -n "$cand" ]; then
          warn "Skipping DRM-protected candidate $((n + 1))"
        fi
        n=$((n + 1))
      done <<< "$extracted"
      if [ -n "$chosen" ]; then best_url="$chosen"; fi
    fi
  fi

  log "Found video: $(safe_url "$best_url")"

  # Step 3: Download the extracted URL
  if download_extracted_url "$best_url" "$best_index"; then
    ok "Download complete!"
    exit 0
  fi

  err "All download methods failed."
  warn "Extracted URLs (keys hidden: 'snatch -n <url>' prints them in full, with a ready-to-run command):"
  redact <<< "$extracted" >&2
  exit 1
}

# Sourcing with SNATCH_SOURCE_ONLY=1 loads the functions without running the
# CLI, so the plan/cookie/header helpers can be unit-tested directly.
if [ "${SNATCH_SOURCE_ONLY:-}" != "1" ]; then
  main "$@"
fi
