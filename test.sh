#!/usr/bin/env bash
set -euo pipefail

# ============================================================================
# snatch test suite
# Run: ./test.sh
# ============================================================================

SCRIPT="./download.sh"
PASS=0
FAIL=0

RED='\033[0;31m'
GREEN='\033[0;32m'
NC='\033[0m'

assert_exit() {
  local desc="$1" expected="$2"
  shift 2
  local actual
  set +e
  "$@" &>/dev/null
  actual=$?
  set -e
  if [ "$actual" -eq "$expected" ]; then
    echo -e "${GREEN}PASS${NC} $desc"
    PASS=$((PASS + 1))
  else
    echo -e "${RED}FAIL${NC} $desc (expected exit $expected, got $actual)"
    FAIL=$((FAIL + 1))
  fi
}

assert_output() {
  local desc="$1" pattern="$2"
  shift 2
  local output
  set +e
  output=$("$@" 2>&1)
  set -e
  if echo "$output" | grep -qE "$pattern"; then
    echo -e "${GREEN}PASS${NC} $desc"
    PASS=$((PASS + 1))
  else
    echo -e "${RED}FAIL${NC} $desc (pattern '$pattern' not found in output)"
    FAIL=$((FAIL + 1))
  fi
}

# --- Helper: source only functions from download.sh (skip main) ------------

source_functions() {
  # download.sh skips its CLI entrypoint when this is set, so the functions
  # can be loaded as a library. Beats stripping `main "$@"` with sed, which
  # broke the moment that line was indented.
  SNATCH_SOURCE_ONLY=1 . "$SCRIPT"
}

echo "=== snatch CLI tests ==="
echo ""

# --- Version / Help --------------------------------------------------------

echo "-- version & help --"

assert_output "--version prints version" "^snatch [0-9]+\.[0-9]+\.[0-9]+" \
  bash "$SCRIPT" --version

assert_output "-v prints version" "^snatch [0-9]+\.[0-9]+\.[0-9]+" \
  bash "$SCRIPT" -v

assert_exit "--help exits 0" 0 \
  bash "$SCRIPT" --help

assert_output "--help shows usage" "Usage:" \
  bash "$SCRIPT" --help

assert_output "--help shows --dry-run" "\-\-dry-run" \
  bash "$SCRIPT" --help

assert_output "--help shows --cookies" "\-\-cookies" \
  bash "$SCRIPT" --help

assert_output "--help shows --quality" "\-\-quality" \
  bash "$SCRIPT" --help

assert_output "--help shows --browser" "\-\-browser" \
  bash "$SCRIPT" --help

assert_output "--help shows --verbose" "\-\-verbose" \
  bash "$SCRIPT" --help

assert_output "--help shows --output" "\-\-output" \
  bash "$SCRIPT" --help

assert_output "--help shows examples" "Examples:" \
  bash "$SCRIPT" --help

# --- Argument validation ---------------------------------------------------

echo ""
echo "-- argument validation --"

assert_exit "no args exits 1" 1 \
  bash "$SCRIPT"

assert_output "no args shows error" "Missing URL" \
  bash "$SCRIPT"

# Unknown flags are forwarded to yt-dlp now, so without a URL the only
# complaint left is the missing URL.
assert_exit "unknown flag without URL exits 1" 1 \
  bash "$SCRIPT" --bogus

assert_output "unknown flag without URL shows Missing URL" "Missing URL" \
  bash "$SCRIPT" --bogus

assert_exit "multiple unknown flags exits 1" 1 \
  bash "$SCRIPT" --foo --bar

assert_output "-- without URL shows Missing URL" "Missing URL" \
  bash "$SCRIPT" -- --embed-subs

# --- Missing values for flags requiring arguments --------------------------

echo ""
echo "-- missing flag values --"

for flag in -o --output -q --quality -c --cookies -b --browser; do
  assert_exit "$flag without value exits 1" 1 \
    bash "$SCRIPT" "$flag"
  assert_output "$flag without value shows error" "Missing value" \
    bash "$SCRIPT" "$flag"
done

# --- Flags without URL ----------------------------------------------------

echo ""
echo "-- flags without URL --"

assert_exit "--dry-run without URL exits 1" 1 \
  bash "$SCRIPT" --dry-run

assert_output "--dry-run without URL shows error" "Missing URL" \
  bash "$SCRIPT" --dry-run

assert_exit "--verbose without URL exits 1" 1 \
  bash "$SCRIPT" --verbose

assert_output "--verbose without URL shows error" "Missing URL" \
  bash "$SCRIPT" --verbose

assert_exit "-o val without URL exits 1" 1 \
  bash "$SCRIPT" -o myfile

assert_output "-o val without URL shows error" "Missing URL" \
  bash "$SCRIPT" -o myfile

assert_exit "-q val without URL exits 1" 1 \
  bash "$SCRIPT" -q best

assert_output "-q val without URL shows error" "Missing URL" \
  bash "$SCRIPT" -q best

# --- Version consistency --------------------------------------------------

echo ""
echo "-- version consistency --"

SCRIPT_VERSION=$(grep '^VERSION=' "$SCRIPT" | head -1 | cut -d'"' -f2)
assert_output "--version matches VERSION variable" "^snatch ${SCRIPT_VERSION}$" \
  bash "$SCRIPT" --version

# --- Syntax checks --------------------------------------------------------

echo ""
echo "-- syntax checks --"

assert_exit "download.sh syntax valid" 0 \
  bash -n "$SCRIPT"

assert_exit "extract_video_url.mjs syntax valid" 0 \
  node --check extract_video_url.mjs

# --- Function unit tests (sourced in subshell) -----------------------------

echo ""
# --- Extraction plan rendering ---------------------------------------------
# `--render` is a pure JSON→argv function with no browser, so it is fully
# testable here. It is the seam download.sh depends on for the Referer, UA and
# cookie jar that make a CDP-extracted URL downloadable.

echo ""
echo "-- extraction plan rendering --"

PLAN_FIXTURE=$(mktemp)
cat > "$PLAN_FIXTURE" <<'PLANEOF'
{
  "version": 1,
  "page_url": "https://site.test/watch/42",
  "user_agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) Chrome/131.0.0.0 Safari/537.36",
  "cookie_jar": "/tmp/snatch-jar.txt",
  "internal_follow_exhausted": false,
  "candidates": [
    {
      "url": "https://cdn.test/hls/master.m3u8?token=abc",
      "kind": "video", "score": 250, "format": "hls", "manifest": "master",
      "qualities": ["1080p", "720p"], "drm": false,
      "referer": "https://embed.test/e/xyz", "origin": "https://embed.test",
      "frame_url": "https://embed.test/e/xyz", "http_status": 200,
      "content_type": "application/vnd.apple.mpegurl", "verified": "ok",
      "ytdlp_args": ["--referer", "https://embed.test/e/xyz",
                     "--user-agent", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) Chrome/131.0.0.0 Safari/537.36",
                     "--add-headers", "Origin:https://embed.test",
                     "--cookies", "/tmp/snatch-jar.txt"]
    },
    {
      "url": "https://cdn.test/hls/dead.m3u8?token=old",
      "kind": "video", "score": -50, "format": "hls", "manifest": null,
      "qualities": [], "drm": true,
      "referer": "https://embed.test/e/xyz", "origin": "https://embed.test",
      "frame_url": "https://embed.test/e/xyz", "http_status": 403,
      "content_type": "text/plain", "verified": "failed",
      "ytdlp_args": ["--referer", "https://embed.test/e/xyz"]
    },
    {
      "url": "IFRAME:https://embed.test/e/xyz",
      "kind": "iframe", "score": 70, "format": "other", "manifest": null,
      "qualities": [], "drm": false, "referer": "", "origin": "",
      "frame_url": "", "http_status": null, "content_type": "",
      "verified": "unverified", "ytdlp_args": []
    }
  ]
}
PLANEOF

RENDER=(node ./extract_video_url.mjs --render "$PLAN_FIXTURE")

assert_output "render list annotates format, manifest and status" \
  "hls master 1080p/720p ✓200" "${RENDER[@]}" list
assert_output "render list marks a failed candidate" \
  "✗403" "${RENDER[@]}" list
assert_output "render list marks an unverified iframe" \
  "\[iframe \?\]" "${RENDER[@]}" list

assert_output "render cmd emits a shell-quoted yt-dlp command" \
  "^yt-dlp .*'--referer' 'https://embed.test/e/xyz'" "${RENDER[@]}" cmd 0
assert_output "render cmd puts the URL last" \
  "'https://cdn.test/hls/master.m3u8\?token=abc'$" "${RENDER[@]}" cmd 0

assert_output "render get reads a candidate field" "^master$" "${RENDER[@]}" get 0 manifest
assert_output "render get joins array fields"      "^1080p 720p$" "${RENDER[@]}" get 0 qualities
assert_output "render get reports DRM"             "^true$" "${RENDER[@]}" get 1 drm
assert_output "render get falls back to plan-level fields" \
  "Chrome/131" "${RENDER[@]}" get 0 user_agent

assert_exit "render rejects a missing plan file" 1 \
  node ./extract_video_url.mjs --render /nonexistent/plan.json args 0
assert_exit "render rejects an out-of-range index" 1 "${RENDER[@]}" args 99
assert_exit "render rejects an unknown mode" 1 "${RENDER[@]}" bogus 0

# The command it prints must be syntactically valid shell, or the "copy this"
# promise of dry-run mode is a lie.
"${RENDER[@]}" cmd 0 > "$PLAN_FIXTURE.cmd"
assert_exit "the rendered command is valid shell" 0 bash -n "$PLAN_FIXTURE.cmd"

# args mode is NUL-separated: a UA full of spaces must survive as ONE argv
# entry. Counting the NULs is the direct check.
NARGS=$("${RENDER[@]}" args 0 | tr -dc '\0' | wc -c | tr -d ' ')
assert_output "render args emits 8 NUL-terminated arguments" "^8$" echo "$NARGS"

rm -f "$PLAN_FIXTURE" "$PLAN_FIXTURE.cmd"

# --- Is this file a whole video? --------------------------------------------
# fixtures/clip.mp4 is a real one: one second of H.264 and AAC, made by ffmpeg.

echo ""
echo "-- media check (node mode) --"

MEDIA=$(mktemp -d)
CLIP="$PWD/fixtures/clip.mp4"
# media_file <name> <js expression over clip, a Buffer>
media_file() {
  node -e 'const fs = require("fs"); const clip = fs.readFileSync(process.argv[1]);
fs.writeFileSync(process.argv[2], new Function("clip", "return (" + process.argv[3] + ")")(clip));' "$CLIP" "$MEDIA/$1" "$2"
}
media_file header.mp4 'clip.subarray(0, 32)'
media_file zeros.mp4 'Buffer.concat([clip.subarray(0, 32), Buffer.alloc(4096)])'
media_file cut.mp4 'clip.subarray(0, clip.length - 200)'
media_file padded.mp4 'Buffer.concat([clip, Buffer.alloc(64)])'
media_file fragments.mp4 'Buffer.concat([clip, Buffer.from("\0\0\0\x08moof\0\0\0\x0cmdatdata", "latin1")])'
media_file cut-fragment.mp4 'Buffer.concat([clip, Buffer.from("\0\0\0\x08moof", "latin1")])'
media_file page.mp4 '"\n<!DOCTYPE html><title>player</title>"'
media_file json.mp4 'JSON.stringify({ error: "expired" })'
media_file image.mp4 'Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=", "base64")'
media_file whole.webm 'Buffer.from("1a45dfa3801853806785" + "1f43b67580", "hex")'
media_file cut.webm 'Buffer.from("1a45dfa3801853806795" + "1f43b67580", "hex")'
media_file whole.ts 'Buffer.concat(Array(4).fill(Buffer.concat([Buffer.from([0x47]), Buffer.alloc(187)])))'
media_check() { node ./extract_video_url.mjs --check-media "$1"; }
assert_exit "a real clip is a complete video" 0 media_check "$CLIP"
assert_exit "padding after the last box is fine" 0 media_check "$MEDIA/padded.mp4"
assert_exit "a fragmented video is recognised" 0 media_check "$MEDIA/fragments.mp4"
assert_exit "a complete WebM is recognised" 0 media_check "$MEDIA/whole.webm"
assert_exit "a complete MPEG-TS is recognised" 0 media_check "$MEDIA/whole.ts"
for bad in header.mp4 zeros.mp4 cut.mp4 cut-fragment.mp4 page.mp4 json.mp4 cut.webm; do
  assert_exit "$bad is not a complete video" 1 media_check "$MEDIA/$bad"
done
assert_exit "an image is not vouched for" 3 media_check "$MEDIA/image.mp4"

# --- Watch Later removal: the node mode ------------------------------------
# `--remove-from-wl` runs against a fake YouTube on 127.0.0.1 (SNATCH_YT_BASE
# only accepts loopback). The harness serves a list page, answers
# edit_playlist, and records every request so the Cookie and Authorization
# headers can be checked here — the SAPISIDHASH is recomputed with shasum.

echo ""
echo "-- watch later removal (node mode) --"

WL_TMP=$(mktemp -d)
WL_ORIGIN="https://www.youtube.com"

cat > "$WL_TMP/harness.mjs" <<'HARNESSEOF'
import http from 'node:http';
import { spawn } from 'node:child_process';
import { readFileSync, writeFileSync } from 'node:fs';

const [script, jar, archive, page, scenario, outDir] = process.argv.slice(2);
const requests = [];
const server = http.createServer((req, res) => {
  let body = '';
  req.on('data', (c) => { body += c; });
  req.on('end', () => {
    requests.push({ method: req.method, url: req.url, headers: req.headers, body });
    if (req.method === 'GET') {
      if (scenario === 'redirect') {
        res.writeHead(302, { location: 'http://127.0.0.1:1/ServiceLogin' });
        res.end();
        return;
      }
      res.writeHead(200, { 'content-type': 'text/html' });
      res.end(readFileSync(page));
      return;
    }
    if (scenario === 'refuse') {
      res.writeHead(400, { 'content-type': 'application/json' });
      res.end('{"responseContext":{"visitorData":"visitor-secret"},"error":{"code":400,"message":"Precondition check failed."}}');
      return;
    }
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end('{"status":"STATUS_SUCCEEDED"}');
  });
});
server.listen(0, '127.0.0.1', () => {
  const { port } = server.address();
  const child = spawn(process.execPath, [script, '--remove-from-wl', jar, archive], {
    env: { ...process.env, SNATCH_YT_BASE: `http://127.0.0.1:${port}`, SNATCH_VERBOSE: '1' },
  });
  let out = '';
  let err = '';
  child.stdout.on('data', (d) => { out += d; });
  child.stderr.on('data', (d) => { err += d; });
  child.on('close', (code) => {
    writeFileSync(`${outDir}/stdout`, out);
    writeFileSync(`${outDir}/stderr`, err);
    writeFileSync(`${outDir}/rc`, String(code));
    writeFileSync(`${outDir}/requests.json`, JSON.stringify(requests));
    server.close();
  });
});
HARNESSEOF

# wl_run <name> <jar> <archive> <page> [scenario] — results in $WL_TMP/<name>/
wl_run() {
  mkdir -p "$WL_TMP/$1"
  node "$WL_TMP/harness.mjs" ./extract_video_url.mjs "$2" "$3" "$4" "${5:-ok}" "$WL_TMP/$1"
}
# wl_req <name> <js expression over r = recorded requests>
wl_req() {
  node -e 'const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
const v = new Function("r", "return (" + process.argv[2] + ")")(r);
console.log(typeof v === "string" ? v : JSON.stringify(v));' "$WL_TMP/$1/requests.json" "$2"
}
# wl_page <file> <ytcfg json> <continuation: yes|no> <video ids...>
wl_page() {
  local file="$1" cfg="$2" more="$3" items="" id
  shift 3
  # Braces and an escaped quote inside a title: the ytInitialData reader
  # must match braces outside strings only.
  for id in "$@"; do
    items+="{\"playlistVideoRenderer\":{\"videoId\":\"$id\",\"title\":{\"runs\":[{\"text\":\"a } tricky \\\" {title\"}]}}},"
  done
  if [ "$more" = yes ]; then
    items+='{"continuationItemRenderer":{"continuationEndpoint":{}}},'
  fi
  printf '<html><script>ytcfg.set({"CLIENT_CANARY_STATE":"none"});</script><script>ytcfg.set(%s);</script><script>var ytInitialData = {"responseContext":{},"contents":{"playlistVideoListRenderer":{"contents":[%s]}}};</script></html>\n' \
    "$cfg" "${items%,}" > "$file"
}
# sid_hash <hash input> — what SAPISIDHASH should carry, computed by shasum.
sid_hash() { printf '%s' "$1" | shasum -a 1 | cut -d' ' -f1; }

# Every cookie value contains "secret": none may ever reach stdout or stderr.
printf '%s\n' \
  '# Netscape HTTP Cookie File' \
  $'.youtube.com\tTRUE\t/\tTRUE\t0\tSAPISID\tsapisid-secret' \
  $'.youtube.com\tTRUE\t/\tTRUE\t0\t__Secure-1PAPISID\tone-secret' \
  $'.youtube.com\tTRUE\t/\tTRUE\t0\t__Secure-3PAPISID\tthree-secret' \
  $'#HttpOnly_.youtube.com\tTRUE\t/\tTRUE\t0\tLOGIN_INFO\tlogin-secret' \
  $'.youtube.com\tTRUE\t/\tTRUE\t1\tEXPIRED\texpired-secret' \
  $'.google.com\tTRUE\t/\tTRUE\t0\tSID\tgoogle-secret' > "$WL_TMP/jar.txt"
printf '%s\n' '# Netscape HTTP Cookie File' \
  $'.youtube.com\tTRUE\t/\tFALSE\t0\tPREF\tf6=40000000' > "$WL_TMP/anon.txt"
printf '%s\n' 'youtube vidAAAAAAAA' 'youtube vidBBBBBBBB' 'youtube vidCCCCCCCC' 'vimeo 12345' > "$WL_TMP/archive"

CFG_BASE='"INNERTUBE_CLIENT_VERSION":"2.20261201.00.00","LOGGED_IN":true,"VISITOR_DATA":"visitor123","INNERTUBE_CONTEXT":{"client":{"clientName":"WEB","clientVersion":"2.20261201.00.00","hl":"fr"}}'
wl_page "$WL_TMP/delegated.html" "{$CFG_BASE,\"DATASYNC_ID\":\"pageid42||usersess\",\"SESSION_INDEX\":\"2\"}" no \
  vidAAAAAAAA vidBBBBBBBB vidXXXXXXXX
wl_page "$WL_TMP/primary.html" "{$CFG_BASE,\"DATASYNC_ID\":\"usersess||\"}" no vidAAAAAAAA
wl_page "$WL_TMP/nosync.html" "{$CFG_BASE}" no vidBBBBBBBB
wl_page "$WL_TMP/loggedout.html" '{"INNERTUBE_CLIENT_VERSION":"2.20261201.00.00","LOGGED_IN":false}' no vidAAAAAAAA

# Delegated account: DATASYNC_ID "pageid42||usersess".
wl_run delegated "$WL_TMP/jar.txt" "$WL_TMP/archive" "$WL_TMP/delegated.html"
assert_output "remove-from-wl exits 0 when YouTube accepts" "^0$" cat "$WL_TMP/delegated/rc"
assert_output "remove-from-wl prints the removed ids, archived AND listed only" "^vidAAAAAAAA,vidBBBBBBBB$" \
  bash -c "paste -sd, '$WL_TMP/delegated/stdout'"
assert_output "remove-from-wl makes one GET then one POST" '^\["GET","POST"\]$' wl_req delegated 'r.map((x) => x.method)'
assert_output "remove-from-wl reads the Watch Later page" '^/playlist\?list=WL$' wl_req delegated 'r[0].url'
assert_output "remove-from-wl posts to browse/edit_playlist" '^/youtubei/v1/browse/edit_playlist\?prettyPrint=false$' wl_req delegated 'r[1].url'
assert_output "remove-from-wl sends youtube.com cookies, HttpOnly ones included" '^yes$' \
  wl_req delegated '["SAPISID=sapisid-secret", "LOGIN_INFO=login-secret"].every((c) => r[0].headers.cookie.split("; ").includes(c)) ? "yes" : "no"'
assert_output "remove-from-wl leaves out other domains and expired cookies" '^yes$' \
  wl_req delegated '!/google-secret|expired-secret/.test(r[0].headers.cookie + r[1].headers.cookie) ? "yes" : "no"'
assert_output "remove-from-wl removes by video id from WL" \
  '^\{"playlistId":"WL","actions":\[\{"action":"ACTION_REMOVE_VIDEO_BY_VIDEO_ID","removedVideoId":"vidAAAAAAAA"\},\{"action":"ACTION_REMOVE_VIDEO_BY_VIDEO_ID","removedVideoId":"vidBBBBBBBB"\}\]\}$' \
  wl_req delegated '(({ playlistId, actions }) => ({ playlistId, actions }))(JSON.parse(r[1].body))'
assert_output "remove-from-wl sends the WEB client in English" '^WEB 2.20261201.00.00 en$' \
  wl_req delegated '(({ clientName, clientVersion, hl }) => [clientName, clientVersion, hl].join(" "))(JSON.parse(r[1].body).context.client)'
assert_output "remove-from-wl sends InnerTube's headers" \
  '^https://www.youtube.com https://www.youtube.com 1 2.20261201.00.00 2 pageid42 visitor123 true application/json$' \
  wl_req delegated '["origin", "x-origin", "x-youtube-client-name", "x-youtube-client-version", "x-goog-authuser", "x-goog-pageid", "x-goog-visitor-id", "x-youtube-bootstrap-logged-in", "content-type"].map((h) => r[1].headers[h]).join(" ")'

WL_AUTH=$(wl_req delegated 'r[1].headers.authorization')
read -r s1 v1 s2 v2 s3 v3 <<< "$WL_AUTH"
WL_TS="${v1%%_*}"
assert_output "SAPISIDHASH uses all three schemes, in yt-dlp's order" "^SAPISIDHASH SAPISID1PHASH SAPISID3PHASH$" \
  echo "$s1 $s2 $s3"
assert_output "SAPISIDHASH hashes '<user session> <ts> <SAPISID> <origin>' and ends in _u" "^ok$" \
  bash -c "[ '$v1' = '${WL_TS}_$(sid_hash "usersess $WL_TS sapisid-secret $WL_ORIGIN")_u' ] && echo ok"
assert_output "SAPISID1PHASH hashes __Secure-1PAPISID" "^ok$" \
  bash -c "[ '$v2' = '${WL_TS}_$(sid_hash "usersess $WL_TS one-secret $WL_ORIGIN")_u' ] && echo ok"
assert_output "SAPISID3PHASH hashes __Secure-3PAPISID" "^ok$" \
  bash -c "[ '$v3' = '${WL_TS}_$(sid_hash "usersess $WL_TS three-secret $WL_ORIGIN")_u' ] && echo ok"

# Primary account: DATASYNC_ID "usersess||" — user session id, no page id.
wl_run primary "$WL_TMP/jar.txt" "$WL_TMP/archive" "$WL_TMP/primary.html"
read -r _ v1 _ <<< "$(wl_req primary 'r[1].headers.authorization')"
WL_TS="${v1%%_*}"
assert_output "SAPISIDHASH reads 'user||' as the user session id" "^ok$" \
  bash -c "[ '$v1' = '${WL_TS}_$(sid_hash "usersess $WL_TS sapisid-secret $WL_ORIGIN")_u' ] && echo ok"
assert_output "remove-from-wl sends no X-Goog-PageId for a primary account" "^none 0$" \
  wl_req primary '(r[1].headers["x-goog-pageid"] || "none") + " " + r[1].headers["x-goog-authuser"]'

# No DATASYNC_ID: plain "<ts>_<sha1(ts sid origin)>".
wl_run nosync "$WL_TMP/jar.txt" "$WL_TMP/archive" "$WL_TMP/nosync.html"
read -r _ v1 _ <<< "$(wl_req nosync 'r[1].headers.authorization')"
WL_TS="${v1%%_*}"
assert_output "SAPISIDHASH without a user session id has no _u part" "^ok$" \
  bash -c "[ '$v1' = '${WL_TS}_$(sid_hash "$WL_TS sapisid-secret $WL_ORIGIN")' ] && echo ok"

# Past the first page (continuation), archived ids the page doesn't show are
# still attempted; batches hold 25 videos.
WL_MANY=(); for i in $(seq -w 1 30); do WL_MANY+=("vid${i}xxxxxx"); done
wl_page "$WL_TMP/long.html" "{$CFG_BASE}" yes "${WL_MANY[@]}"
{ printf 'youtube %s\n' "${WL_MANY[@]}"; echo 'youtube vidZZZZZZZZ'; } > "$WL_TMP/long-archive"
wl_run long "$WL_TMP/jar.txt" "$WL_TMP/long-archive" "$WL_TMP/long.html"
assert_output "remove-from-wl batches 31 removals as 25 + 6" '^\[25,6\]$' \
  wl_req long 'r.filter((x) => x.method === "POST").map((x) => JSON.parse(x.body).actions.length)'
assert_output "remove-from-wl attempts an archived id beyond the first page" '^vidZZZZZZZZ$' \
  wl_req long 'JSON.parse(r[2].body).actions.at(-1).removedVideoId'
assert_output "remove-from-wl prints every removed id" "^31$" bash -c "grep -c . '$WL_TMP/long/stdout'"

# Failures.
wl_run refuse "$WL_TMP/jar.txt" "$WL_TMP/archive" "$WL_TMP/delegated.html" refuse
assert_output "remove-from-wl exits 1 when YouTube refuses" "^1$" cat "$WL_TMP/refuse/rc"
assert_output "remove-from-wl reports the HTTP status and a body excerpt" "WL_ERROR: .*HTTP 400.*Precondition check failed" \
  cat "$WL_TMP/refuse/stderr"
assert_output "remove-from-wl prints no id when nothing was removed" "^0$" bash -c "grep -c . '$WL_TMP/refuse/stdout' || true"

wl_run anon "$WL_TMP/anon.txt" "$WL_TMP/archive" "$WL_TMP/delegated.html"
assert_output "remove-from-wl exits 1 without a signed-in session" "^1$" cat "$WL_TMP/anon/rc"
assert_output "remove-from-wl says the session isn't signed in" "no signed-in YouTube session" cat "$WL_TMP/anon/stderr"
assert_output "remove-from-wl makes no request without a session" '^0$' wl_req anon 'r.length'

wl_run loggedout "$WL_TMP/jar.txt" "$WL_TMP/archive" "$WL_TMP/loggedout.html"
assert_output "remove-from-wl exits 1 when the page says LOGGED_IN false" "^1$" cat "$WL_TMP/loggedout/rc"
assert_output "remove-from-wl never posts when logged out" '^\["GET"\]$' wl_req loggedout 'r.map((x) => x.method)'

wl_run redirect "$WL_TMP/jar.txt" "$WL_TMP/archive" "$WL_TMP/delegated.html" redirect
assert_output "remove-from-wl stops on a redirect instead of following it" '^1 1$' \
  bash -c "echo \"\$(cat '$WL_TMP/redirect/rc') \$(node -p 'JSON.parse(require(\"fs\").readFileSync(process.argv[1], \"utf8\")).length' '$WL_TMP/redirect/requests.json')\""

: > "$WL_TMP/empty-archive"
wl_run empty "$WL_TMP/jar.txt" "$WL_TMP/empty-archive" "$WL_TMP/delegated.html"
assert_output "remove-from-wl does nothing for an empty archive" '^0 0$' \
  bash -c "echo \"\$(cat '$WL_TMP/empty/rc') \$(node -p 'JSON.parse(require(\"fs\").readFileSync(process.argv[1], \"utf8\")).length' '$WL_TMP/empty/requests.json')\""

assert_output "remove-from-wl never prints a cookie value or auth header (verbose)" "^clean$" \
  bash -c "cat '$WL_TMP'/*/stdout '$WL_TMP'/*/stderr | grep -qE 'secret|SAPISID[13P]*HASH' && echo leaked || echo clean"
assert_exit "remove-from-wl refuses a non-loopback SNATCH_YT_BASE" 1 \
  env SNATCH_YT_BASE=http://example.com node ./extract_video_url.mjs --remove-from-wl "$WL_TMP/jar.txt" "$WL_TMP/archive"
assert_exit "remove-from-wl needs both a jar and an archive" 1 \
  node ./extract_video_url.mjs --remove-from-wl "$WL_TMP/jar.txt"

rm -rf "$WL_TMP"

# --- CLI: --remove-from-wl is for Watch Later only ---------------------------

assert_exit "--remove-from-wl with another list exits 1" 1 \
  bash "$SCRIPT" --remove-from-wl 'https://www.youtube.com/playlist?list=LL'
assert_output "--remove-from-wl with another list says why" "only works on your Watch Later list" \
  bash "$SCRIPT" --remove-from-wl 'https://www.youtube.com/playlist?list=LL'
assert_output "--help shows --remove-from-wl" "\-\-remove-from-wl" \
  bash "$SCRIPT" --help

echo ""
echo "-- function unit tests --"

FUNC_RESULTS=$(mktemp)
trap "rm -f $FUNC_RESULTS" EXIT

(
  source_functions

  p=0; f=0

  run_test() {
    local desc="$1" result="$2"
    if [ "$result" = "true" ]; then
      echo -e "${GREEN}PASS${NC} $desc"
      p=$((p + 1))
    else
      echo -e "${RED}FAIL${NC} $desc"
      f=$((f + 1))
    fi
  }

  # --- parse_args ---

  parse_args "https://example.com/video"
  run_test "parse_args sets URL" "$([ "$URL" = "https://example.com/video" ] && echo true || echo false)"

  OUTPUT="" URL=""
  parse_args -o myfile "https://example.com/video"
  run_test "parse_args -o sets OUTPUT" "$([ "$OUTPUT" = "myfile" ] && [ "$URL" = "https://example.com/video" ] && echo true || echo false)"

  QUALITY="" URL=""
  parse_args -q 'bestvideo[height<=720]' "https://example.com/video"
  run_test "parse_args -q sets QUALITY" "$([ "$QUALITY" = 'bestvideo[height<=720]' ] && echo true || echo false)"

  COOKIES="" URL=""
  parse_args -c cookies.txt "https://example.com/video"
  run_test "parse_args -c sets COOKIES" "$([ "$COOKIES" = "cookies.txt" ] && echo true || echo false)"

  DRY_RUN=false URL=""
  parse_args -n "https://example.com/video"
  run_test "parse_args -n sets DRY_RUN" "$($DRY_RUN && echo true || echo false)"

  VERBOSE=false URL=""
  parse_args -d "https://example.com/video"
  run_test "parse_args -d sets VERBOSE" "$($VERBOSE && echo true || echo false)"

  OUTPUT="" QUALITY="" COOKIES="" DRY_RUN=false VERBOSE=false URL=""
  parse_args -o out -q best -c cook.txt -n -d "https://example.com/video"
  run_test "parse_args all flags combined" "$([ "$OUTPUT" = "out" ] && [ "$QUALITY" = "best" ] && [ "$COOKIES" = "cook.txt" ] && $DRY_RUN && $VERBOSE && [ "$URL" = "https://example.com/video" ] && echo true || echo false)"

  OUTPUT="" QUALITY="" COOKIES="" DRY_RUN=false VERBOSE=false URL=""
  parse_args --output out --quality best --cookies cook.txt --dry-run --verbose "https://example.com/video"
  run_test "parse_args long flags" "$([ "$OUTPUT" = "out" ] && [ "$QUALITY" = "best" ] && [ "$COOKIES" = "cook.txt" ] && $DRY_RUN && $VERBOSE && echo true || echo false)"

  # URL before flags
  OUTPUT="" URL=""
  parse_args "https://example.com/video" -o myfile
  run_test "parse_args URL before flags" "$([ "$OUTPUT" = "myfile" ] && [ "$URL" = "https://example.com/video" ] && echo true || echo false)"

  # --- build_ytdlp_args ---

  OUTPUT="" QUALITY="" COOKIES=""
  build_ytdlp_args _t
  args="${_t[*]}"
  run_test "build_ytdlp_args base args" "$(echo "$args" | grep -q "\-\-no-check-certificates" && echo "$args" | grep -q "\-\-concurrent-fragments" && echo true || echo false)"

  OUTPUT="myvid" QUALITY="" COOKIES=""
  build_ytdlp_args _t
  args="${_t[*]}"
  run_test "build_ytdlp_args includes -o with OUTPUT" "$(echo "$args" | grep -q "myvid.%(ext)s" && echo true || echo false)"

  OUTPUT="" QUALITY="best" COOKIES=""
  build_ytdlp_args _t
  args="${_t[*]}"
  run_test "build_ytdlp_args includes -f with QUALITY" "$(echo "$args" | grep -q "\-f best" && echo true || echo false)"

  OUTPUT="" QUALITY="" COOKIES="cookies.txt"
  build_ytdlp_args _t
  args="${_t[*]}"
  run_test "build_ytdlp_args includes --cookies with COOKIES" "$(echo "$args" | grep -q "\-\-cookies cookies.txt" && echo true || echo false)"

  OUTPUT="" QUALITY="" COOKIES=""
  build_ytdlp_args _t
  args="${_t[*]}"
  run_test "build_ytdlp_args omits optional flags when empty" "$( ! echo "$args" | grep -q "\-o " && ! echo "$args" | grep -q "\-f " && ! echo "$args" | grep -q "\-\-cookies" && echo true || echo false)"

  OUTPUT="v" QUALITY="q" COOKIES="c"
  build_ytdlp_args _t
  args="${_t[*]}"
  run_test "build_ytdlp_args all options" "$(echo "$args" | grep -q "v.%(ext)s" && echo "$args" | grep -q "\-f q" && echo "$args" | grep -q "\-\-cookies c" && echo true || echo false)"

  # --- yt-dlp passthrough -------------------------------------------------

  YTDLP_EXTRA=() COOKIE_BROWSER="" URL=""
  parse_args --cookies-from-browser brave "https://www.youtube.com/watch?v=x"
  run_test "parse_args forwards an unknown option with its value" \
    "$([ "${YTDLP_EXTRA[*]}" = "--cookies-from-browser brave" ] && [ "$URL" = "https://www.youtube.com/watch?v=x" ] && echo true || echo false)"

  YTDLP_EXTRA=() URL=""
  parse_args --embed-subs "https://www.youtube.com/watch?v=x"
  run_test "parse_args doesn't let a forwarded flag swallow the URL" \
    "$([ "${YTDLP_EXTRA[*]}" = "--embed-subs" ] && [ "$URL" = "https://www.youtube.com/watch?v=x" ] && echo true || echo false)"

  YTDLP_EXTRA=() URL=""
  parse_args --embed-subs --sub-langs fr "https://www.youtube.com/watch?v=x"
  run_test "parse_args forwards consecutive unknown options" \
    "$([ "${YTDLP_EXTRA[*]}" = "--embed-subs --sub-langs fr" ] && echo true || echo false)"

  YTDLP_EXTRA=() OUTPUT="" URL=""
  parse_args "https://example.com/v" -- -o "%(title)s.%(ext)s" "not a url"
  run_test "parse_args forwards everything after -- verbatim" \
    "$([ ${#YTDLP_EXTRA[@]} -eq 3 ] && [ "${YTDLP_EXTRA[1]}" = "%(title)s.%(ext)s" ] && [ "${YTDLP_EXTRA[2]}" = "not a url" ] && [ -z "$OUTPUT" ] && [ "$URL" = "https://example.com/v" ] && echo true || echo false)"

  COOKIE_BROWSER="" URL=""
  parse_args -b "brave:Profile 1" "https://example.com/v"
  run_test "parse_args -b sets COOKIE_BROWSER" "$([ "$COOKIE_BROWSER" = "brave:Profile 1" ] && echo true || echo false)"

  OUTPUT="" QUALITY="best" COOKIES="" COOKIE_BROWSER="firefox"
  YTDLP_EXTRA=(-f "bv*+ba")
  build_ytdlp_args _t
  run_test "build_ytdlp_args passes --cookies-from-browser" \
    "$(echo "${_t[*]}" | grep -q "\-\-cookies-from-browser firefox" && echo true || echo false)"
  run_test "build_ytdlp_args puts forwarded options last (they win)" \
    "$([ "${_t[${#_t[@]}-2]}" = "-f" ] && [ "${_t[${#_t[@]}-1]}" = "bv*+ba" ] && echo true || echo false)"
  QUALITY="" COOKIE_BROWSER="" YTDLP_EXTRA=()

  # --- YouTube sign-in handling --------------------------------------------

  run_test "browser_from_id maps Brave's bundle id" "$([ "$(browser_from_id com.brave.Browser)" = brave ] && echo true || echo false)"
  run_test "browser_from_id maps Chrome's bundle id" "$([ "$(browser_from_id com.google.Chrome)" = chrome ] && echo true || echo false)"
  run_test "browser_from_id maps Firefox" "$([ "$(browser_from_id org.mozilla.firefox)" = firefox ] && echo true || echo false)"
  run_test "browser_from_id maps Safari" "$([ "$(browser_from_id com.apple.Safari)" = safari ] && echo true || echo false)"
  run_test "browser_from_id maps Edge" "$([ "$(browser_from_id com.microsoft.edgemac)" = edge ] && echo true || echo false)"
  run_test "browser_from_id maps a Linux .desktop name" "$([ "$(browser_from_id google-chrome.desktop)" = chrome ] && [ "$(browser_from_id brave-browser.desktop)" = brave ] && echo true || echo false)"
  run_test "browser_from_id is empty for a browser yt-dlp can't read (Arc)" "$([ -z "$(browser_from_id company.thebrowser.Browser)" ] && echo true || echo false)"
  run_test "browser_from_id is empty for nothing" "$([ -z "$(browser_from_id "")" ] && echo true || echo false)"

  YE=$(mktemp)
  printf '%s\n' "ERROR: [youtube] xu3-frEe4jQ: Sign in to confirm you’re not a bot. This helps protect our community. Use --cookies-from-browser or --cookies for the authentication." > "$YE"
  run_test "ytdlp_wants_login spots YouTube's bot check" "$(ytdlp_wants_login "$YE" && echo true || echo false)"
  printf '%s\n' "ERROR: [generic] Unable to download webpage: HTTP Error 404: Not Found" > "$YE"
  run_test "ytdlp_wants_login ignores an ordinary failure" "$(ytdlp_wants_login "$YE" && echo false || echo true)"
  run_test "ytdlp_wants_login is false without a log" "$(ytdlp_wants_login /nonexistent/log && echo false || echo true)"
  rm -f "$YE"

  COOKIES="" COOKIE_BROWSER="" YTDLP_EXTRA=()
  run_test "has_user_credentials is false by default" "$(has_user_credentials && echo false || echo true)"
  YTDLP_EXTRA=(--cookies-from-browser=chrome)
  run_test "has_user_credentials sees a forwarded --cookies-from-browser" "$(has_user_credentials && echo true || echo false)"
  YTDLP_EXTRA=()
  COOKIES="c.txt"
  run_test "has_user_credentials sees -c" "$(has_user_credentials && echo true || echo false)"
  COOKIES=""

  run_test "is_youtube_url matches watch URLs" "$(is_youtube_url "https://www.youtube.com/watch?v=x" && is_youtube_url "https://youtu.be/x" && is_youtube_url "https://m.youtube.com/shorts/x" && echo true || echo false)"
  run_test "is_youtube_url ignores other sites" "$(is_youtube_url "https://notyoutube.com/v" || is_youtube_url "https://site.test/?ref=youtube.com" && echo false || echo true)"
  run_test "is_youtube_url compares the real host" "$(is_youtube_url "https://evil.test/?x=.youtube.com/" || is_youtube_url "https://www.youtube.com:80@evil.test/playlist?list=WL" || is_youtube_url "https://evil.test#.youtube.com/" && echo false || echo true)"
  run_test "is_youtube_url accepts yt-dlp's :ytwatchlater keyword" "$(is_youtube_url ":ytwatchlater" && echo true || echo false)"

  # --- YouTube playlists ---------------------------------------------------

  run_test "is_youtube_playlist_url matches the Watch Later playlist" "$(is_youtube_playlist_url "https://www.youtube.com/playlist?list=WL" && echo true || echo false)"
  run_test "is_youtube_playlist_url matches /feed/watch_later" "$(is_youtube_playlist_url "https://www.youtube.com/feed/watch_later" && echo true || echo false)"
  run_test "is_youtube_playlist_url matches :ytwatchlater" "$(is_youtube_playlist_url ":ytwatchlater" && echo true || echo false)"
  run_test "is_youtube_playlist_url matches a public PL list" "$(is_youtube_playlist_url "https://www.youtube.com/playlist?list=PLFgquLnL59alCl_2TQvOiD5Vgm1hCaGSI" && echo true || echo false)"
  run_test "is_youtube_playlist_url leaves watch?v=x&list=WL a single video" "$(is_youtube_playlist_url "https://www.youtube.com/watch?v=x&list=WL" && echo false || echo true)"
  run_test "is_youtube_playlist_url rejects a plain watch URL" "$(is_youtube_playlist_url "https://www.youtube.com/watch?v=x" && echo false || echo true)"
  run_test "is_youtube_playlist_url rejects other sites" "$(is_youtube_playlist_url "https://site.test/playlist?list=WL" && echo false || echo true)"

  run_test "is_personal_youtube_list matches WL" "$(is_personal_youtube_list "https://www.youtube.com/playlist?list=WL" && echo true || echo false)"
  run_test "is_personal_youtube_list matches LL" "$(is_personal_youtube_list "https://www.youtube.com/playlist?list=LL" && echo true || echo false)"
  run_test "is_personal_youtube_list matches /feed/watch_later" "$(is_personal_youtube_list "https://www.youtube.com/feed/watch_later" && echo true || echo false)"
  run_test "is_personal_youtube_list matches :ytwatchlater" "$(is_personal_youtube_list ":ytwatchlater" && echo true || echo false)"
  run_test "is_personal_youtube_list rejects a public PL list" "$(is_personal_youtube_list "https://www.youtube.com/playlist?list=PLxxxx" && echo false || echo true)"
  run_test "is_personal_youtube_list needs the exact list id (WLx)" "$(is_personal_youtube_list "https://www.youtube.com/playlist?list=WLx" && echo false || echo true)"

  YE=$(mktemp)
  printf '%s\n' "ERROR: [youtube:tab] WL: YouTube said: The playlist does not exist." > "$YE"
  run_test "ytdlp_wants_login spots a personal list read anonymously (YouTube)" \
    "$(URL="https://www.youtube.com/playlist?list=WL"; ytdlp_wants_login "$YE" && echo true || echo false)"
  run_test "ytdlp_wants_login takes the URL as an optional argument" \
    "$(URL=""; ytdlp_wants_login "$YE" "https://www.youtube.com/playlist?list=WL" && echo true || echo false)"
  run_test "ytdlp_wants_login ignores 'playlist does not exist' off YouTube" \
    "$(URL="https://site.test/playlist"; ytdlp_wants_login "$YE" && echo false || echo true)"
  run_test "ytdlp_bot_check ignores 'playlist does not exist'" \
    "$(ytdlp_bot_check "$YE" && echo false || echo true)"
  rm -f "$YE"
  URL=""

  run_test "sanitize_dirname replaces / and : and strips leading dots" \
    "$([ "$(sanitize_dirname "..My/List: 2 ")" = "My_List_ 2" ] && echo true || echo false)"
  run_test "sanitize_dirname falls back when nothing is left" \
    "$([ "$(sanitize_dirname " .. ")" = "youtube-playlist" ] && echo true || echo false)"

  OUTPUT="" QUALITY="" COOKIES="" COOKIE_BROWSER="" PLAYLIST_DIR=""
  YTDLP_EXTRA=(--sleep-interval 0)
  build_ytdlp_args _t
  single=(--no-check-certificates --no-warnings --progress --concurrent-fragments 4
    --retries 20 --fragment-retries 30 --retry-sleep "linear=1:5:1"
    --retry-sleep "fragment:linear=1:5:1" --sleep-interval 0)
  run_test "build_ytdlp_args is unchanged outside playlist mode" \
    "$([ "${_t[*]}" = "${single[*]}" ] && [ ${#_t[@]} -eq ${#single[@]} ] && echo true || echo false)"

  PLAYLIST_DIR="Watch later" OUTPUT="ignored"
  build_ytdlp_args _t
  args="${_t[*]}"
  run_test "build_ytdlp_args (playlist) writes into PLAYLIST_DIR" \
    "$(grep -qF -- "-o Watch later/%(playlist_index)03d - %(title).150B [%(id)s].%(ext)s" <<< "$args" && echo true || echo false)"
  run_test "build_ytdlp_args (playlist) keeps an archive in the folder" \
    "$(grep -qF -- "--download-archive Watch later/.snatch-archive" <<< "$args" && echo true || echo false)"
  run_test "build_ytdlp_args (playlist) survives per-video errors and sleeps" \
    "$(grep -qF -- "--no-abort-on-error" <<< "$args" && grep -qF -- "--sleep-requests 1 --sleep-interval 5 --max-sleep-interval 15" <<< "$args" && echo true || echo false)"
  run_test "build_ytdlp_args (playlist) ignores -o as a filename" \
    "$(grep -qF "ignored.%(ext)s" <<< "$args" && echo false || echo true)"
  run_test "build_ytdlp_args (playlist) still puts forwarded options last" \
    "$([ "${_t[${#_t[@]}-2]}" = "--sleep-interval" ] && [ "${_t[${#_t[@]}-1]}" = "0" ] && echo true || echo false)"
  PLAYLIST_DIR="100% hits"
  build_ytdlp_args _t
  run_test "build_ytdlp_args (playlist) escapes % in the folder template only" \
    "$(grep -qF -- "-o 100%% hits/" <<< "${_t[*]}" && grep -qF -- "--download-archive 100% hits/.snatch-archive" <<< "${_t[*]}" && echo true || echo false)"
  # shellcheck disable=SC2034  # read by the sourced build_ytdlp_args
  PLAYLIST_DIR="" OUTPUT="" YTDLP_EXTRA=()

  # --- Watch Later removal (--remove-from-wl) -----------------------------

  wl() { is_watch_later_url "$1" && echo true || echo false; }
  run_test "is_watch_later_url matches playlist?list=WL" "$(wl "https://www.youtube.com/playlist?list=WL")"
  run_test "is_watch_later_url matches list=WL with more parameters" "$(wl "https://www.youtube.com/playlist?list=WL&si=abc")"
  run_test "is_watch_later_url matches /feed/watch_later" "$(wl "https://www.youtube.com/feed/watch_later")"
  run_test "is_watch_later_url matches :ytwatchlater" "$(wl ":ytwatchlater")"
  run_test "is_watch_later_url rejects Liked (LL)" "$([ "$(wl "https://www.youtube.com/playlist?list=LL")" = false ] && echo true || echo false)"
  run_test "is_watch_later_url rejects a public PL list" "$([ "$(wl "https://www.youtube.com/playlist?list=PLFgquLnL59alCl_2TQvOiD5Vgm1hCaGSI")" = false ] && echo true || echo false)"
  run_test "is_watch_later_url needs the exact list id (WLx)" "$([ "$(wl "https://www.youtube.com/playlist?list=WLx")" = false ] && echo true || echo false)"
  run_test "is_watch_later_url rejects watch?v=x&list=WL (one video)" "$([ "$(wl "https://www.youtube.com/watch?v=x&list=WL")" = false ] && echo true || echo false)"
  run_test "is_watch_later_url rejects other keywords and sites" "$([ "$(wl ":ytfav")" = false ] && [ "$(wl "https://site.test/playlist?list=WL")" = false ] && echo true || echo false)"

  run_test "is_watch_later_url never reads the fragment" "$([ "$(wl "https://www.youtube.com/playlist?list=LL#?list=WL")" = false ] && [ "$(wl "https://www.youtube.com/playlist?list=LL#&list=WL")" = false ] && [ "$(wl "https://www.youtube.com/feed/history#/feed/watch_later")" = false ] && echo true || echo false)"
  run_test "is_watch_later_url still accepts WL with a fragment" "$(wl "https://www.youtube.com/playlist?list=WL#top")"
  run_test "is_watch_later_url rejects a second list=" "$([ "$(wl "https://www.youtube.com/playlist?list=LL&list=WL")" = false ] && [ "$(wl "https://www.youtube.com/playlist?list=WL&list=LL")" = false ] && echo true || echo false)"
  run_test "is_watch_later_url rejects an encoded second list=" "$([ "$(wl "https://www.youtube.com/playlist?%6cist=LL&list=WL")" = false ] && [ "$(wl "https://www.youtube.com/playlist?list=WL&lis%74=LL")" = false ] && echo true || echo false)"
  run_test "is_watch_later_url accepts an encoded value" "$(wl "https://www.youtube.com/playlist?list=WL&si=a%3Db")"
  run_test "is_watch_later_url rejects list=WL on another page" "$([ "$(wl "https://www.youtube.com/feed/history?list=WL")" = false ] && [ "$(wl "https://www.youtube.com/@someone?list=WL")" = false ] && [ "$(wl "https://www.youtube.com/feed/watch_later?list=LL")" = false ] && echo true || echo false)"
  run_test "is_personal_youtube_list never reads the fragment" "$(is_personal_youtube_list "https://www.youtube.com/playlist?list=PLx#?list=WL" && echo false || echo true)"
  run_test "is_youtube_playlist_url never reads the fragment" "$(is_youtube_playlist_url "https://www.youtube.com/watch?v=x#/playlist" || is_youtube_playlist_url "https://www.youtube.com/about#?list=PLx" && echo false || echo true)"

  # One account only: yt-dlp mixes several sources of cookies or keeps the last.
  accounts() { ( REMOVE_FROM_WL=false COOKIES="" COOKIE_BROWSER="" YTDLP_EXTRA=(); parse_args --remove-from-wl :ytwatchlater "$@" ) >/dev/null 2>&1; }
  run_test "--remove-from-wl accepts one source of cookies" "$(accounts && accounts -c A && accounts -b brave && accounts -- --cookies-from-browser brave && accounts -- --cookies=A && accounts -c A -- --cookies A && echo true || echo false)"
  run_test "--remove-from-wl refuses -c A with -- --cookies B" "$(accounts -c A -- --cookies B && echo false || echo true)"
  run_test "--remove-from-wl refuses -c with -b" "$(accounts -c A -b brave && echo false || echo true)"
  run_test "--remove-from-wl refuses two browsers" "$(accounts -b brave -- --cookies-from-browser=firefox && echo false || echo true)"
  run_test "--remove-from-wl refuses a file and a browser given to yt-dlp" "$(accounts -- --cookies B --cookies-from-browser chrome && echo false || echo true)"
  run_test "--remove-from-wl refuses a Cookie header" "$(accounts -b brave -- --add-headers 'cookie: SID=x' && echo false || echo true)"
  run_test "--remove-from-wl refuses --no-cookies" "$(accounts -c A -- --no-cookies && echo false || echo true)"
  REMOVE_FROM_WL=true OUTPUT="" QUALITY="" COOKIES="" COOKIE_BROWSER="brave" YTDLP_EXTRA=()
  build_ytdlp_auth_args _t
  run_test "--remove-from-wl keeps yt-dlp's config from adding a cookies file" "$([ "${_t[0]}" = "--no-cookies" ] && echo true || echo false)"
  COOKIES="A" COOKIE_BROWSER=""
  build_ytdlp_auth_args _t
  run_test "--remove-from-wl keeps yt-dlp's config from adding a browser" "$([ "${_t[0]}" = "--no-cookies-from-browser" ] && echo true || echo false)"
  COOKIES="" REMOVE_FROM_WL=false

  parse_args --remove-from-wl "https://www.youtube.com/playlist?list=WL"
  run_test "parse_args sets REMOVE_FROM_WL" "$($REMOVE_FROM_WL && echo true || echo false)"
  run_test "parse_args keeps --remove-from-wl away from yt-dlp" "$([ ${#YTDLP_EXTRA[@]} -eq 0 ] && echo true || echo false)"
  REMOVE_FROM_WL=false
  set +e
  ( parse_args --remove-from-wl "https://www.youtube.com/playlist?list=LL" ) >/dev/null 2>&1
  WLRC=$?
  ( parse_args --remove-from-wl ":ytwatchlater" ) >/dev/null 2>&1
  WLRC_OK=$?
  set -e
  run_test "parse_args refuses --remove-from-wl on another list" "$([ "$WLRC" -eq 1 ] && echo true || echo false)"
  run_test "parse_args accepts --remove-from-wl with :ytwatchlater" "$([ "$WLRC_OK" -eq 0 ] && echo true || echo false)"
  REMOVE_FROM_WL=false URL=""

  OUTPUT="" QUALITY="" COOKIES="" COOKIE_BROWSER="brave" WL_COOKIE_JAR=""
  PLAYLIST_DIR="Watch later" YTDLP_EXTRA=(--sleep-interval 0)
  build_ytdlp_args _t
  without_jar=("${_t[@]}")
  WL_COOKIE_JAR="/tmp/wl jar.txt"
  build_ytdlp_args _t
  # The jar is refreshed right before the removal: the download must neither
  # read nor write it (a jar dumped after a long download is stale).
  run_test "build_ytdlp_args (playlist, --remove-from-wl) never passes the jar to the download" \
    "$(! grep -qF -- "--cookies " <<< "${_t[*]}" && echo true || echo false)"
  run_test "build_ytdlp_args (playlist) is the same with or without --remove-from-wl" \
    "$([ "${_t[*]}" = "${without_jar[*]}" ] && [ ${#_t[@]} -eq ${#without_jar[@]} ] && echo true || echo false)"
  COOKIES="user.txt" WL_COOKIE_JAR="user.txt"
  build_ytdlp_args _t
  run_test "build_ytdlp_args (playlist, --remove-from-wl) passes a -c file only once" \
    "$([ "$(grep -o -- "--cookies " <<< "${_t[*]}" | grep -c .)" -eq 1 ] && echo true || echo false)"
  PLAYLIST_DIR="" WL_COOKIE_JAR=""
  build_ytdlp_args _t
  run_test "build_ytdlp_args (single video) ignores the Watch Later jar" \
    "$([ "$(grep -o -- "--cookies " <<< "${_t[*]}" | grep -c .)" -eq 1 ] && echo true || echo false)"
  # shellcheck disable=SC2034  # read by the sourced build_ytdlp_args
  COOKIES="" COOKIE_BROWSER="" YTDLP_EXTRA=()

  OUTPUT=""
  run_test "playlist_dir_name uses the sanitized title" "$([ "$(playlist_dir_name "My/List")" = "My_List" ] && echo true || echo false)"
  OUTPUT="custom"
  run_test "playlist_dir_name prefers -o" "$([ "$(playlist_dir_name "My/List")" = "custom" ] && echo true || echo false)"
  OUTPUT=""

  WLDIR=$(mktemp -d)
  printf 'youtube aaaaaaaaaaa\nyoutube bbbbbbbbbbb\nvimeo 12345\n\n' > "$WLDIR/.snatch-archive"
  run_test "archive_video_count counts youtube lines only" "$([ "$(archive_video_count "$WLDIR/.snatch-archive")" = "2" ] && echo true || echo false)"
  run_test "archive_video_count is 0 without an archive" "$([ "$(archive_video_count "$WLDIR/none")" = "0" ] && echo true || echo false)"

  # remove_archived_from_watch_later against a stand-in for the node mode:
  # prints FAKE_IDS, exits FAKE_RC, logs its arguments.
  cat > "$WLDIR/fake.mjs" <<'FAKEEOF'
import { appendFileSync } from 'node:fs';
appendFileSync(process.env.FAKE_LOG, process.argv.slice(2).join('|') + '\n');
if (process.env.FAKE_IDS) process.stdout.write(process.env.FAKE_IDS.split(',').join('\n') + '\n');
process.exitCode = Number(process.env.FAKE_RC || 0);
FAKEEOF
  # A stand-in yt-dlp on PATH for the jar refresh: logs one line per call
  # (arguments joined by |), exits FAKE_YTDLP_RC. Never reaches YouTube.
  mkdir -p "$WLDIR/bin"
  cat > "$WLDIR/bin/yt-dlp" <<'FAKEEOF'
#!/usr/bin/env bash
(IFS='|'; printf '%s\n' "$*") >> "$FAKE_YTDLP_LOG"
echo "Watch later"
exit "${FAKE_YTDLP_RC:-0}"
FAKEEOF
  chmod +x "$WLDIR/bin/yt-dlp"
  REAL_PATH="$PATH" REAL_YTDLP_ERR="$YTDLP_ERR"
  export PATH="$WLDIR/bin:$PATH" FAKE_YTDLP_LOG="$WLDIR/ytdlp-calls"
  REAL_EXTRACT_SCRIPT="$EXTRACT_SCRIPT"
  EXTRACT_SCRIPT="$WLDIR/fake.mjs" PLAYLIST_DIR="$WLDIR" WL_COOKIE_JAR="$WLDIR/jar.txt"
  URL="https://www.youtube.com/playlist?list=WL" COOKIES="" COOKIE_BROWSER="brave" YTDLP_ERR=""
  export FAKE_LOG="$WLDIR/calls"
  FAKE_IDS="aaaaaaaaaaa,bbbbbbbbbbb" FAKE_RC=0 remove_archived_from_watch_later > "$WLDIR/out" 2>&1 && rmrc=0 || rmrc=$?
  run_test "remove_archived_from_watch_later succeeds when every removal did" "$([ "$rmrc" -eq 0 ] && echo true || echo false)"
  run_test "remove_archived_from_watch_later passes --remove-from-wl <jar> <archive>" \
    "$([ "$(head -1 "$FAKE_LOG")" = "--remove-from-wl|$WLDIR/jar.txt|$WLDIR/.snatch-archive" ] && echo true || echo false)"
  run_test "remove_archived_from_watch_later reports the removed count" "$(grep -q "Removed 2 video(s) from Watch Later" "$WLDIR/out" && echo true || echo false)"
  ytcall=$(head -1 "$FAKE_YTDLP_LOG")
  run_test "remove_archived_from_watch_later refreshes the jar once, before the removal" \
    "$([ "$(grep -c . "$FAKE_YTDLP_LOG")" -eq 1 ] && echo true || echo false)"
  run_test "the jar refresh writes into the jar (--cookies <jar>)" \
    "$(grep -qF -- "|--cookies|$WLDIR/jar.txt|" <<< "|$ytcall|" && echo true || echo false)"
  run_test "the jar refresh reads the browser session (--cookies-from-browser)" \
    "$(grep -qF -- "|--cookies-from-browser|brave|" <<< "|$ytcall|" && echo true || echo false)"
  run_test "the jar refresh only opens the list (flat, no entry) on the URL" \
    "$(grep -qF -- "|--flat-playlist|-I|0|" <<< "|$ytcall|" && grep -qF -- "|https://www.youtube.com/playlist?list=WL|" <<< "|$ytcall|" && echo true || echo false)"
  run_test "the jar refresh keeps yt-dlp's stdout out of the run's output" \
    "$(! grep -q "^Watch later$" "$WLDIR/out" && echo true || echo false)"
  # yt-dlp downloads with the file given after --: the removal uses it too.
  YTDLP_EXTRA=(--cookies "$WLDIR/user-forwarded.txt") COOKIE_BROWSER=""
  : > "$FAKE_YTDLP_LOG"; : > "$FAKE_LOG"
  FAKE_IDS="" FAKE_RC=0 remove_archived_from_watch_later > "$WLDIR/out" 2>&1 || true
  run_test "the removal uses the --cookies file forwarded to yt-dlp" \
    "$([ "$(head -1 "$FAKE_LOG")" = "--remove-from-wl|$WLDIR/user-forwarded.txt|$WLDIR/.snatch-archive" ] && [ ! -s "$FAKE_YTDLP_LOG" ] && echo true || echo false)"
  COOKIES="$WLDIR/other.txt"
  : > "$FAKE_LOG"
  FAKE_IDS="" FAKE_RC=0 remove_archived_from_watch_later > "$WLDIR/out" 2>&1 && rmrc=0 || rmrc=$?
  run_test "the removal never runs with two accounts" "$([ "$rmrc" -eq 1 ] && [ ! -s "$FAKE_LOG" ] && echo true || echo false)"
  COOKIES="" COOKIE_BROWSER="brave" WL_COOKIE_JAR="$WLDIR/jar.txt"
  YTDLP_EXTRA=()
  : > "$FAKE_LOG"; : > "$FAKE_YTDLP_LOG"
  FAKE_YTDLP_RC=1 FAKE_IDS="aaaaaaaaaaa" FAKE_RC=0 remove_archived_from_watch_later > "$WLDIR/out" 2>&1 && rmrc=0 || rmrc=$?
  run_test "remove_archived_from_watch_later fails when the jar refresh fails" "$([ "$rmrc" -eq 1 ] && echo true || echo false)"
  run_test "a failed jar refresh never calls the removal API" "$([ ! -s "$FAKE_LOG" ] && echo true || echo false)"
  run_test "a failed jar refresh says why and that the downloads are kept" \
    "$(grep -q "current YouTube session" "$WLDIR/out" && grep -q "kept in $WLDIR/" "$WLDIR/out" && echo true || echo false)"
  COOKIES="$WLDIR/user-jar.txt" COOKIE_BROWSER="" WL_COOKIE_JAR="$WLDIR/user-jar.txt"
  : > "$FAKE_LOG"; : > "$FAKE_YTDLP_LOG"
  FAKE_YTDLP_RC=1 FAKE_IDS="aaaaaaaaaaa" FAKE_RC=0 remove_archived_from_watch_later > "$WLDIR/out" 2>&1 && rmrc=0 || rmrc=$?
  run_test "remove_archived_from_watch_later uses a -c file as-is (no refresh)" \
    "$([ "$rmrc" -eq 0 ] && [ ! -s "$FAKE_YTDLP_LOG" ] && [ "$(head -1 "$FAKE_LOG")" = "--remove-from-wl|$WLDIR/user-jar.txt|$WLDIR/.snatch-archive" ] && echo true || echo false)"
  COOKIES="" COOKIE_BROWSER="brave" WL_COOKIE_JAR="$WLDIR/jar.txt"
  : > "$FAKE_LOG"
  FAKE_IDS="aaaaaaaaaaa" FAKE_RC=1 remove_archived_from_watch_later > "$WLDIR/out" 2>&1 && rmrc=0 || rmrc=$?
  run_test "remove_archived_from_watch_later fails when a removal failed" "$([ "$rmrc" -eq 1 ] && echo true || echo false)"
  run_test "remove_archived_from_watch_later says the downloads are kept" "$(grep -q "removed 1" "$WLDIR/out" && grep -q "kept in $WLDIR/" "$WLDIR/out" && echo true || echo false)"
  # yt-dlp records the videos in the archive given after --.
  printf 'youtube ccccccccccc\n' > "$WLDIR/custom.archive"
  for form in "--download-archive $WLDIR/custom.archive" "--download-archive=$WLDIR/custom.archive"; do
    # shellcheck disable=SC2206  # split on purpose
    YTDLP_EXTRA=($form)
    : > "$FAKE_LOG"
    FAKE_IDS="ccccccccccc" FAKE_RC=0 remove_archived_from_watch_later > "$WLDIR/out" 2>&1 || true
    run_test "the removal reads the archive forwarded to yt-dlp (${form%"$WLDIR"*})" \
      "$([ "$(head -1 "$FAKE_LOG")" = "--remove-from-wl|$WLDIR/jar.txt|$WLDIR/custom.archive" ] && echo true || echo false)"
  done
  # Every video of a forwarded archive goes, whatever list it came from: asked first, in a terminal.
  if declare -F at_terminal >/dev/null; then REAL_AT_TERMINAL=$(declare -f at_terminal); fi
  asks_archive() { # <in a terminal?> <answer>
    eval "at_terminal() { $1; }"
    confirm_forwarded_archive <<< "$2" > "$WLDIR/out" 2>&1
  }
  run_test "a forwarded archive is confirmed before its videos leave Watch Later" \
    "$(asks_archive true y && grep -q "1 video(s)" "$WLDIR/out" && echo true || echo false)"
  run_test "a forwarded archive is refused by default" "$(asks_archive true "" && echo false || echo true)"
  run_test "a script goes on with a forwarded archive, told what it removes" \
    "$(asks_archive false "" && grep -q "1 video(s)" "$WLDIR/out" && echo true || echo false)"
  YTDLP_EXTRA=()
  run_test "the folder's own archive asks nothing" "$(asks_archive true "" && [ ! -s "$WLDIR/out" ] && echo true || echo false)"
  eval "${REAL_AT_TERMINAL:-}"
  YTDLP_EXTRA=(--no-download-archive)
  : > "$FAKE_LOG"
  FAKE_RC=0 remove_archived_from_watch_later > "$WLDIR/out" 2>&1 || true
  run_test "the removal does nothing when yt-dlp keeps no archive" "$([ ! -s "$FAKE_LOG" ] && echo true || echo false)"
  YTDLP_EXTRA=()
  : > "$WLDIR/.snatch-archive"; : > "$FAKE_LOG"
  FAKE_RC=1 remove_archived_from_watch_later > "$WLDIR/out" 2>&1 && rmrc=0 || rmrc=$?
  run_test "remove_archived_from_watch_later skips the API with an empty archive" "$([ "$rmrc" -eq 0 ] && [ ! -s "$FAKE_LOG" ] && echo true || echo false)"
  # shellcheck disable=SC2034  # read by the sourced functions
  EXTRACT_SCRIPT="$REAL_EXTRACT_SCRIPT" PLAYLIST_DIR="" WL_COOKIE_JAR="" \
    URL="" COOKIES="" COOKIE_BROWSER="" YTDLP_ERR="$REAL_YTDLP_ERR"
  export PATH="$REAL_PATH"
  unset FAKE_LOG FAKE_YTDLP_LOG
  rm -rf "$WLDIR"

  # --- messages without secrets -------------------------------------------

  # Both implementations, on the same text: --check-media quotes the name of a
  # file it can't open.
  hides() { # <text> <what must be left>
    local said
    said=$(node ./extract_video_url.mjs --check-media "/none/$1" 2>&1) || true
    [ "$(redact <<< "$1")" = "$2" ] && [[ "$said" == *"/none/$2"* ]]
  }
  run_test "redact hides the parameters of a URL" "$(hides "https://cdn.test/a.m3u8?token=s3cret/x==&e=1#k=s3cret end" "https://cdn.test/a.m3u8?token=***&e=***#k=*** end" && echo true || echo false)"
  run_test "redact hides a bare query" "$(hides "https://cdn.test/a.mp4?s3cret&s3cret" "https://cdn.test/a.mp4?***&***" && echo true || echo false)"
  run_test "redact hides the credentials of a URL" "$(hides "socks5://me:s3cret@proxy.test:1/x" "socks5://***@proxy.test:1/x" && echo true || echo false)"
  run_test "redact hides a key in the path" "$(hides "https://cdn.test/exp=12~acl=/*~hmac=s3cret/a.ts" "https://cdn.test/exp=***/*~hmac=***/a.ts" && echo true || echo false)"
  run_test "redact hides headers" "$(hides "Authorization: Bearer s3cret" "Authorization: ***" && hides "Set-Cookie: a=s3cret" "Set-Cookie: ***" && echo true || echo false)"
  run_test "redact keeps YouTube's ids and ordinary text" "$(hides "https://www.youtube.com/watch?v=abc&list=WL&si=s3cret" "https://www.youtube.com/watch?v=abc&list=WL&si=***" && hides "why? HTTP Error 404: Not Found" "why? HTTP Error 404: Not Found" && echo true || echo false)"
  run_test "safe_args shows a value only for options that can't hold a secret" \
    "$([ "$(safe_args -o my.mp4 --add-headers 'X-Key: s3cret' --password=s3cret -ps3cret --extractor-args youtube:po_token=s3cret --embed-subs -f best 'https://a.test/?k=s3cret')" \
       = "-o my.mp4 --add-headers *** --password=*** -p*** --extractor-args *** --embed-subs -f best https://a.test/?k=***" ] && echo true || echo false)"

  run_test "safe_args hides a password that looks like an option" \
    "$([ "$(safe_args --video-password -Pas3cret -p --s3cret -u -o -f best)" = "--video-password *** -p *** -u *** -f best" ] && echo true || echo false)"

  # --- plan helpers -------------------------------------------------------
  # These decide what identity the downloader presents to the CDN, so their
  # failure modes matter more than their happy path.

  PF=$(mktemp)
  cat > "$PF" <<'PLANEOF2'
{
  "version": 1,
  "page_url": "https://site.test/watch/42",
  "user_agent": "UA With Spaces/1.0",
  "cookie_jar": "/tmp/jar.txt",
  "candidates": [
    { "url": "https://cdn.test/master.m3u8", "kind": "video",
      "referer": "https://embed.test/e/xyz", "origin": "https://embed.test",
      "drm": false,
      "ytdlp_args": ["--referer", "https://embed.test/e/xyz",
                     "--user-agent", "UA With Spaces/1.0"] }
  ]
}
PLANEOF2

  URL="https://site.test/watch/42"
  VERBOSE=false
  PLAN_JSON="$PF"

  plan_ytdlp_args _pa 0
  run_test "plan_ytdlp_args uses the frame referer, not the page" \
    "$(echo "${_pa[*]}" | grep -q "https://embed.test/e/xyz" && echo true || echo false)"
  # The UA has spaces; if the NUL transport were broken it would arrive split.
  run_test "plan_ytdlp_args keeps a spaced value as one argument" \
    "$([ "${_pa[3]}" = "UA With Spaces/1.0" ] && echo true || echo false)"

  PLAN_JSON="/nonexistent/plan.json"
  plan_ytdlp_args _pb 0
  run_test "plan_ytdlp_args makes up no referer with no plan" \
    "$([ ${#_pb[@]} -eq 0 ] && echo true || echo false)"

  echo 'this is not json' > "$PF.bad"
  PLAN_JSON="$PF.bad"
  plan_ytdlp_args _pc 0
  run_test "plan_ytdlp_args survives a corrupt plan" \
    "$([ ${#_pc[@]} -eq 0 ] && echo true || echo false)"

  PLAN_JSON="$PF"
  plan_ytdlp_args _pd 99
  run_test "plan_ytdlp_args makes up no referer for an out-of-range index" \
    "$([ ${#_pd[@]} -eq 0 ] && echo true || echo false)"

  run_test "plan_get reads a candidate field" \
    "$([ "$(plan_get 0 origin)" = "https://embed.test" ] && echo true || echo false)"

  # cookie_header_for: domain matching is the part that silently leaks or
  # drops cookies if it is wrong.
  JF=$(mktemp)
  printf '# Netscape HTTP Cookie File\n' > "$JF"
  printf 'exact.test\tFALSE\t/\tFALSE\t0\thost_only\tv1\n' >> "$JF"
  printf '.cdn.test\tTRUE\t/\tFALSE\t0\twildcard\tv2\n' >> "$JF"
  printf '#HttpOnly_.cdn.test\tTRUE\t/\tTRUE\t0\thidden\tv3\n' >> "$JF"
  printf 'evil.test\tFALSE\t/\tFALSE\t0\tleak\tv4\n' >> "$JF"
  COOKIE_JAR="$JF"

  H=$(cookie_header_for "https://media.cdn.test/x.m3u8")
  run_test "cookie_header_for matches a dotted parent domain" \
    "$(echo "$H" | grep -q "wildcard=v2" && echo true || echo false)"
  run_test "cookie_header_for includes HttpOnly cookies" \
    "$(echo "$H" | grep -q "hidden=v3" && echo true || echo false)"
  run_test "cookie_header_for excludes unrelated domains" \
    "$(echo "$H" | grep -q "leak=v4" && echo false || echo true)"
  run_test "cookie_header_for excludes a non-matching host-only cookie" \
    "$(echo "$H" | grep -q "host_only=v1" && echo false || echo true)"
  H2=$(cookie_header_for "https://exact.test:8443/x.m3u8")
  run_test "cookie_header_for matches a host-only cookie, ignoring the port" \
    "$(echo "$H2" | grep -q "host_only=v1" && echo true || echo false)"

  # Equal-length unrelated hosts: awk's index() returns 0 when the suffix is
  # absent, and for two names of the same length length(host)-length(d) is
  # also 0 — so a naive arithmetic match hands good.com's cookies to evil.com.
  JF2=$(mktemp)
  printf '# Netscape HTTP Cookie File\n' > "$JF2"
  printf '.good.com\tTRUE\t/\tFALSE\t0\tsid\tsecret\n' >> "$JF2"
  COOKIE_JAR="$JF2"
  run_test "cookie_header_for does not leak to an equal-length foreign domain" \
    "$([ -z "$(cookie_header_for "https://evil.com/video.mp4")" ] && echo true || echo false)"
  run_test "cookie_header_for still matches its own domain" \
    "$(cookie_header_for "https://www.good.com/video.mp4" | grep -q "sid=secret" && echo true || echo false)"

  # A host-only cookie (includeSubdomains FALSE) must not travel to subdomains.
  JF3=$(mktemp)
  printf '# Netscape HTTP Cookie File\n' > "$JF3"
  printf 'example.com\tFALSE\t/\tFALSE\t0\thostonly\tv\n' >> "$JF3"
  printf 'secure.test\tFALSE\t/\tTRUE\t0\tsec\tv\n' >> "$JF3"
  printf 'pathy.test\tFALSE\t/account\tFALSE\t0\tscoped\tv\n' >> "$JF3"
  COOKIE_JAR="$JF3"
  run_test "cookie_header_for honours includeSubdomains=FALSE" \
    "$([ -z "$(cookie_header_for "https://sub.example.com/v.mp4")" ] && echo true || echo false)"
  run_test "cookie_header_for withholds a Secure cookie over http" \
    "$([ -z "$(cookie_header_for "http://secure.test/v.mp4")" ] && echo true || echo false)"
  run_test "cookie_header_for sends a Secure cookie over https" \
    "$(cookie_header_for "https://secure.test/v.mp4" | grep -q "sec=v" && echo true || echo false)"
  run_test "cookie_header_for honours the cookie path" \
    "$([ -z "$(cookie_header_for "https://pathy.test/public/v.mp4")" ] && echo true || echo false)"
  run_test "cookie_header_for sends within the cookie path" \
    "$(cookie_header_for "https://pathy.test/account/v.mp4" | grep -q "scoped=v" && echo true || echo false)"

  run_test "cookie_header_for stops the cookie path at a folder boundary" \
    "$([ -z "$(cookie_header_for "https://pathy.test/accountant.mp4")" ] && [ -z "$(cookie_header_for "https://pathy.test/account-2/v.mp4")" ] && echo true || echo false)"
  run_test "cookie_header_for sends for the cookie path itself" \
    "$(cookie_header_for "https://pathy.test/account?x=/other" | grep -q "scoped=v" && echo true || echo false)"
  run_test "cookie_header_for reads the real host of a URL" \
    "$([ -z "$(cookie_header_for "https://secure.test:443@evil.test/v.mp4")" ] && cookie_header_for "https://me@SECURE.test?x" | grep -q "sec=v" && echo true || echo false)"

  COOKIE_JAR="/nonexistent/jar.txt"
  run_test "cookie_header_for is empty with no jar" \
    "$([ -z "$(cookie_header_for "https://cdn.test/x")" ] && echo true || echo false)"

  # A failed download must never be reported as a completed one. Port 1 on
  # loopback refuses instantly, so this stays offline and deterministic.
  DEADPLAN=$(mktemp)
  cat > "$DEADPLAN" <<'DEADEOF'
{
  "version": 1, "page_url": "https://site.test/w", "user_agent": "UA/1.0",
  "cookie_jar": "", "candidates": [
    { "url": "http://127.0.0.1:1/video.mp4", "kind": "video", "drm": false,
      "referer": "https://site.test/w", "origin": "https://site.test",
      "ytdlp_args": ["--referer", "https://site.test/w"] }
  ]
}
DEADEOF
  PLAN_JSON="$DEADPLAN"
  COOKIE_JAR="/nonexistent/jar.txt"
  OUTPUT="deadtest"
  DEAD_TMP=$(mktemp -d)
  # errexit is inherited from download.sh, and a non-zero return is exactly
  # what this asserts, so it has to be off for the call itself.
  set +e
  ( cd "$DEAD_TMP" && download_extracted_url "http://127.0.0.1:1/video.mp4" 0 ) >/dev/null 2>&1
  DEADRC=$?
  set -e
  run_test "a refused mp4 download reports failure, not success" \
    "$([ "$DEADRC" -ne 0 ] && echo true || echo false)"
  run_test "a refused mp4 download leaves no stub file behind" \
    "$([ -z "$(find "$DEAD_TMP" -type f -name 'deadtest.*' 2>/dev/null)" ] && echo true || echo false)"
  OUTPUT=""
  rm -rf "$DEAD_TMP" "$DEADPLAN" "$JF2" "$JF3"

  rm -f "$PF" "$PF.bad" "$JF"

  echo "$p $f" > "$FUNC_RESULTS"
) 2>/dev/null

if [ -f "$FUNC_RESULTS" ] && [ -s "$FUNC_RESULTS" ]; then
  read -r sp sf < "$FUNC_RESULTS"
  PASS=$((PASS + sp))
  FAIL=$((FAIL + sf))
fi

# --- Whole runs with stand-in tools -----------------------------------------
# yt-dlp is a stub that always fails (as on a site it doesn't know), ffmpeg and
# brew are stubs, curl and node are real, and the "site" is a server on
# loopback. SNATCH_CHROME points at a node script that speaks just enough CDP,
# so no browser and no network are needed.

echo ""
echo "-- whole runs with stand-in tools --"

E2E=$(mktemp -d)
E2E_ROOT="$PWD"
mkdir -p "$E2E/bin" "$E2E/out" "$E2E/home" "$E2E/tmp"
cat > "$E2E/bin/yt-dlp" <<'E2EEOF'
#!/bin/bash
for a in "$@"; do printf '%s\n' "$a"; done >> "$E2E_YTDLP_LOG"
if [ -n "${E2E_YTDLP_OUT:-}" ]; then printf '%s\n' "$E2E_YTDLP_OUT"; fi
echo "${E2E_YTDLP_SAYS:-ERROR: Unsupported URL}" >&2
exit "${E2E_YTDLP_RC:-1}"
E2EEOF
# Writes half a video and fails, as an interrupted ffmpeg does, unless told
# otherwise. Never the real one: only its result matters here.
cat > "$E2E/bin/ffmpeg" <<'E2EEOF'
#!/bin/bash
for last in "$@"; do :; done
printf '%s\n' "$@" > "$E2E_FFMPEG_ARGS"
cat "${E2E_FFMPEG_FILE:-$E2E_CUT}" > "$last"
echo "${E2E_FFMPEG_SAYS:-}" >&2
exit "${E2E_FFMPEG_RC:-1}"
E2EEOF
export E2E_CUT="$MEDIA/cut.mp4" E2E_FFMPEG_ARGS="$E2E/ffmpeg-args"
chmod +x "$E2E/bin/yt-dlp" "$E2E/bin/ffmpeg"

cat > "$E2E/server.mjs" <<'E2EEOF'
import http from 'node:http';
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
const [portFile, clipFile, media] = process.argv.slice(2);
const clip = readFileSync(clipFile);
const server = http.createServer((req, res) => {
  const path = new URL(req.url, 'http://x').pathname;
  writeFileSync(portFile + '.headers', JSON.stringify(req.headers));
  if (path === '/good.mp4' || path === '/foobar.mp4') { res.setHeader('content-type', 'video/mp4'); return res.end(clip); }
  if (path === '/empty.mp4') return res.end();
  if (path === '/cut.mp4') { res.setHeader('content-length', clip.length); res.write(clip.subarray(0, 2000)); return setTimeout(() => res.destroy(), 100); }
  // The rest is served as it is, under the name of a video.
  const file = media + path.replace('/served-', '/');
  if (path.startsWith('/served-') && existsSync(file)) { res.setHeader('content-type', 'video/mp4'); return res.end(readFileSync(file)); }
  res.statusCode = 404; res.setHeader('content-type', 'application/octet-stream'); res.end(Buffer.from([1, 2, 3, 4]));
});
server.listen(0, '127.0.0.1', () => writeFileSync(portFile, String(server.address().port)));
E2EEOF
node "$E2E/server.mjs" "$E2E/port" "$CLIP" "$MEDIA" & E2E_SERVER=$!
trap 'rm -f "$FUNC_RESULTS"; kill "$E2E_SERVER" 2>/dev/null; rm -rf "$E2E" "$MEDIA"' EXIT
for _ in $(seq 1 100); do [ -s "$E2E/port" ] && break; sleep 0.05; done
E2E_BASE="http://127.0.0.1:$(cat "$E2E/port")"

# The extractor downloads its ad blocklist: not here.
cat > "$E2E/offline.cjs" <<'E2EEOF'
const { fetch } = globalThis;
globalThis.fetch = async (url, ...rest) => {
  if (new URL(url).hostname !== '127.0.0.1') throw new Error('no network in the tests');
  return fetch(url, ...rest);
};
E2EEOF

# A browser that only knows how to fail: every CDP command succeeds with an
# empty result, and Page.navigate answers with FAKE_NAV_ERROR, or is refused with
# FAKE_NAV_REFUSED. FAKE_EVENTS (a JSON list) are sent just before that answer,
# and FAKE_DOM is what the page's own scripts find in it.
cat > "$E2E/chrome" <<E2EEOF
#!/usr/bin/env node
const { WebSocketServer } = require('$E2E_ROOT/node_modules/ws');
const server = require('node:http').createServer((req, res) =>
  res.end(JSON.stringify({ webSocketDebuggerUrl: 'ws://127.0.0.1:' + server.address().port + '/devtools' })));
const wss = new WebSocketServer({ server });
server.listen(0, '127.0.0.1', () =>
  console.error('DevTools listening on ws://127.0.0.1:' + server.address().port + '/devtools'));
require('node:fs').writeFileSync('$E2E/chrome-args', process.argv.slice(2).join('\\n'));
// Chrome's helpers go on writing to the profile for a moment after the kill.
const lateWrites = () => {
  const { existsSync, mkdirSync } = require('node:fs');
  const dir = process.argv.find((a) => a.startsWith('--user-data-dir=')).split('=')[1] + '/Default';
  mkdirSync(dir, { recursive: true });
  require('node:child_process').spawn('/bin/sh', ['-c',
    'i=0; while [ \$i -lt 3000 ]; do echo > "\$0/\$i" || exit; i=\$((i + 1)); done', dir],
    { detached: true, stdio: 'ignore' }).unref();
  while (!existsSync(dir + '/200'));
};
wss.on('connection', (ws) => ws.on('message', (data) => {
  const { id, method, sessionId } = JSON.parse(data);
  if (method === 'Page.navigate' && process.env.FAKE_LATE_WRITES) lateWrites();
  const result = method === 'Target.createTarget' ? { targetId: 't' }
    : method === 'Target.attachToTarget' ? { sessionId: 's' }
    : method === 'Page.navigate' ? { frameId: 'f', errorText: process.env.FAKE_NAV_ERROR }
    : method === 'Runtime.evaluate' && process.env.FAKE_DOM && data.includes('IFRAME:') ? { result: { value: process.env.FAKE_DOM } }
    : {};
  if (method === 'Page.navigate') {
    for (const event of JSON.parse(process.env.FAKE_EVENTS || '[]')) ws.send(JSON.stringify({ ...event, sessionId }));
    if (process.env.FAKE_NAV_REFUSED) {
      return ws.send(JSON.stringify({ id, sessionId, error: { code: -32000, message: process.env.FAKE_NAV_REFUSED } }));
    }
  }
  ws.send(JSON.stringify({ id, result, sessionId }));
}));
E2EEOF
chmod +x "$E2E/chrome"

# e2e_run <args...> — snatch in $E2E/out; output in $E2E/log, status in E2E_RC.
e2e_run() {
  set +e
  ( cd "$E2E/out" && env HOME="$E2E/home" TMPDIR="$E2E/tmp" PATH="${E2E_PATH:-$E2E/bin:$PATH}" \
      E2E_YTDLP_LOG="$E2E/ytdlp" EXTRACT_TIMEOUT=300 \
      NODE_OPTIONS="--require=$E2E/offline.cjs" \
      SNATCH_CHROME="${E2E_CHROME:-$E2E/chrome}" \
      bash "${E2E_SCRIPT:-$E2E_ROOT/download.sh}" "$@" ) > "$E2E/log" 2>&1
  E2E_RC=$?
  set -e
}

# e2e_download <url> [yt-dlp options...] — only the download step, as after a
# successful extraction. E2E_PLAN and E2E_JAR stand for what it left.
e2e_download() {
  set +e
  ( SNATCH_SOURCE_ONLY=1 . "$E2E_ROOT/download.sh"; set +e
    YTDLP_EXTRA=("${@:2}")
    PLAN_JSON="${E2E_PLAN:-}" COOKIE_JAR="${E2E_JAR:-}"
    cd "$E2E/out" && PATH="${E2E_PATH:-$E2E/bin:$PATH}" E2E_YTDLP_LOG="$E2E/ytdlp" \
      URL="$1" OUTPUT="${E2E_OUTPUT-clip}" download_extracted_url "$1" 0 ) > "$E2E/log" 2>&1
  E2E_RC=$?
  set -e
}

e2e_check() {
  if eval "$2"; then
    echo -e "${GREEN}PASS${NC} $1"; PASS=$((PASS + 1))
  else
    echo -e "${RED}FAIL${NC} $1"; FAIL=$((FAIL + 1)); sed 's/^/    /' "$E2E/log"
  fi
}

# Everything a run without Homebrew, and without ffprobe, can use.
mkdir -p "$E2E/nobrew"
for tool in bash env node sed grep awk cat rm mktemp uname dirname head tail tee tr chmod plutil curl mkdir mv ls; do
  if command -v "$tool" >/dev/null; then ln -sf "$(command -v "$tool")" "$E2E/nobrew/$tool"; fi
done

# A failed download must neither pass for a video nor cost the user a file that
# was there before: neither the one it would replace, nor any other.
precious() {
  rm -rf "$E2E/out/"*
  echo precious > "$E2E/out/clip.mp4"; echo mine > "$E2E/out/clip.part.mp4"
}
kept='[ "$(cat "$E2E/out/clip.mp4")" = precious ] && [ "$(cat "$E2E/out/clip.part.mp4")" = mine ] && [ "$(ls -A "$E2E/out" | wc -l)" -eq 2 ]'
replaced='cmp -s "$CLIP" "$E2E/out/clip.mp4" && [ "$(cat "$E2E/out/clip.part.mp4")" = mine ] && [ "$(ls -A "$E2E/out" | wc -l)" -eq 2 ]'

# Checked with ffprobe when this machine has it, and always without.
for probe in "this machine's tools" "no ffprobe"; do
  if [ "$probe" = "no ffprobe" ]; then E2E_PATH="$E2E/bin:$E2E/nobrew"; fi
  precious
  e2e_download "$E2E_BASE/good.mp4"
  e2e_check "curl fallback saves a real video ($probe)" '[ "$E2E_RC" -eq 0 ] && '"$replaced"
  for bad in missing empty cut served-header served-zeros served-cut served-page served-json served-image; do
    precious
    e2e_download "$E2E_BASE/$bad.mp4"
    e2e_check "curl fallback fails on a $bad response, existing files kept ($probe)" '[ "$E2E_RC" -ne 0 ] && '"$kept"
  done

  precious
  e2e_download "$E2E_BASE/live.m3u8"
  e2e_check "a failed ffmpeg fallback fails, existing files kept ($probe)" '[ "$E2E_RC" -ne 0 ] && '"$kept"
  export E2E_FFMPEG_RC=0
  for bad in /dev/null "$MEDIA/header.mp4" "$MEDIA/cut.mp4" "$MEDIA/image.mp4"; do
    precious
    E2E_FFMPEG_FILE="$bad"; export E2E_FFMPEG_FILE
    e2e_download "$E2E_BASE/live.m3u8"
    e2e_check "ffmpeg exiting 0 with ${bad##*/} is a failure, existing files kept ($probe)" '[ "$E2E_RC" -ne 0 ] && '"$kept"
  done
  precious
  E2E_FFMPEG_FILE="$CLIP"
  e2e_download "$E2E_BASE/live.m3u8"
  e2e_check "a finished ffmpeg fallback replaces the file ($probe)" '[ "$E2E_RC" -eq 0 ] && '"$replaced"
  precious
  export E2E_FFMPEG_SAYS="[hls @ 0x1] Failed to open segment 1 of playlist 0"
  e2e_download "$E2E_BASE/live.m3u8"
  e2e_check "a stream with missing segments is a failure, existing files kept ($probe)" '[ "$E2E_RC" -ne 0 ] && '"$kept"
  unset E2E_FFMPEG_SAYS E2E_FFMPEG_FILE E2E_FFMPEG_RC
done
unset E2E_PATH
rm -rf "$E2E/out/"*
mkdir "$E2E/out/clip.mp4"
e2e_download "$E2E_BASE/good.mp4"
e2e_check "a folder under the video's name is refused, and left empty" \
  '[ "$E2E_RC" -ne 0 ] && [ -z "$(ls -A "$E2E/out/clip.mp4")" ]'
rm -rf "$E2E/out/"*

# The fallbacks replay what the browser sent, and nothing more.
printf '{"user_agent":"UA/1.0","candidates":[{"url":"x","referer":"","origin":"","ytdlp_args":["--user-agent","UA/1.0"]}]}' > "$E2E/plan"
printf '# Netscape HTTP Cookie File\n127.0.0.1\tFALSE\t/foo\tFALSE\t0\tscoped\ts3cret\n127.0.0.1\tFALSE\t/\tFALSE\t0\tsession\tv1\n' > "$E2E/jar"
E2E_PLAN="$E2E/plan" E2E_JAR="$E2E/jar"
e2e_download "$E2E_BASE/foobar.mp4"
e2e_check "curl sends the cookies of the page, not those of another path" \
  '[ "$E2E_RC" -eq 0 ] && grep -q "\"cookie\":\"session=v1\"" "$E2E/port.headers"'
e2e_check "curl sends no Referer when the browser sent none" '! grep -qi referer "$E2E/port.headers"'
: > "$E2E/ytdlp"
e2e_download "$E2E_BASE/foobar.m3u8"
e2e_check "ffmpeg gets no Referer when the browser sent none, and only the right cookies" \
  '! grep -qi "referer" "$E2E/ffmpeg-args" "$E2E/ytdlp" && grep -q "Cookie: session=v1" "$E2E/ffmpeg-args" && ! grep -q s3cret "$E2E/ffmpeg-args"'
unset E2E_PLAN E2E_JAR
rm -f "$E2E/out/"*
E2E_OUTPUT="new folder/it's 100% été" 
e2e_download "$E2E_BASE/good.mp4"
e2e_check "curl fallback creates the -o folder, as yt-dlp does" \
  "[ \"\$E2E_RC\" -eq 0 ] && [ -s \"\$E2E/out/new folder/it's 100% été.mp4\" ]"
unset E2E_OUTPUT
rm -rf "$E2E/out/"*

# yt-dlp's own protection holds for the fallbacks too; its last word wins.
for option in -w --no-overwrites --no-force-overwrites; do
  precious
  e2e_download "$E2E_BASE/good.mp4" "$option"
  e2e_check "the curl fallback replaces nothing with -- $option" '[ "$E2E_RC" -ne 0 ] && '"$kept"
done
precious
e2e_download "$E2E_BASE/good.mp4" --no-overwrites --force-overwrites
e2e_check "the curl fallback replaces the file with a later --force-overwrites" '[ "$E2E_RC" -eq 0 ] && '"$replaced"
rm -rf "$E2E/out/"*

# The name can also come from yt-dlp's own options, after --.
e2e_forwarded() {
  local want="$1"; shift
  e2e_download "$E2E_BASE/good.mp4" "$@"
  e2e_check "curl fallback honours -- $*" \
    "[ \"\$E2E_RC\" -eq 0 ] && [ \"\$(cd \"\$E2E/out\" && find . -type f)\" = './$want' ]"
  rm -rf "$E2E/out/"*
}
e2e_forwarded "my name.mp4" -o "my name.mp4"
e2e_forwarded "sub/mine.mp4" "--output=sub/mine.%(ext)s"
e2e_forwarded "dir/last.mp4" -ofirst.mp4 -P dir -o last.mp4
e2e_forwarded "100%.mp4" -o "100%%.mp4"
e2e_forwarded "clip.mp4" -o "thumbnail:thumb.%(ext)s"
e2e_download "$E2E_BASE/good.mp4" -o "%(title)s.%(ext)s"
e2e_check "a template only yt-dlp can fill is refused, not saved under another name" \
  '[ "$E2E_RC" -ne 0 ] && [ -z "$(ls "$E2E/out")" ] && grep -q "Only yt-dlp can write to" "$E2E/log"'

# yt-dlp would create a missing cookies file and carry on signed out.
: > "$E2E/ytdlp"
e2e_run -c typo.txt "$E2E_BASE/watch"
e2e_check "-c with a missing file is refused by name, before yt-dlp runs" \
  '[ "$E2E_RC" -eq 1 ] && grep -q "Cookies file not found: typo.txt" "$E2E/log" && [ ! -s "$E2E/ytdlp" ]'

e2e_run "$E2E_BASE/one" "$E2E_BASE/two"
e2e_check "a second URL is refused, not silently preferred to the first" \
  '[ "$E2E_RC" -eq 1 ] && grep -q "one URL" "$E2E/log" && [ ! -s "$E2E/ytdlp" ]'

# An outage is not "this page has no video".
export FAKE_NAV_ERROR=net::ERR_NAME_NOT_RESOLVED
e2e_run "$E2E_BASE/watch"
e2e_check "a page that can't be opened is reported as such" \
  '[ "$E2E_RC" -eq 1 ] && grep -q "ERR_NAME_NOT_RESOLVED" "$E2E/log" && ! grep -q "No video URL found" "$E2E/log"'
e2e_run -n "$E2E_BASE/watch"
e2e_check "a page that can't be opened is reported as such in dry-run" \
  '[ "$E2E_RC" -eq 1 ] && grep -q "ERR_NAME_NOT_RESOLVED" "$E2E/log" && ! grep -q "No video URL found" "$E2E/log"'
unset FAKE_NAV_ERROR
export FAKE_NAV_REFUSED="Cannot navigate to invalid URL"
e2e_run "$E2E_BASE/watch"
e2e_check "a navigation the browser refuses is reported as such" \
  '[ "$E2E_RC" -eq 1 ] && grep -q "could not be opened (Cannot navigate" "$E2E/log" && ! grep -q "No video URL found" "$E2E/log"'
unset FAKE_NAV_REFUSED
# page_answer <url> <status> — the events of a page answering that status.
page_answer() {
  printf '[{"method":"Network.responseReceived","params":{"type":"Document","frameId":"f","requestId":"1","response":{"url":"%s","status":%s,"headers":{"content-type":"text/html"}}}}]' "$1" "$2"
}
FAKE_EVENTS=$(page_answer "$E2E_BASE/watch" 503); export FAKE_EVENTS
for mode in "" -n; do
  e2e_run ${mode:+"$mode"} "$E2E_BASE/watch"
  e2e_check "a page answering 503 is an outage, not a page without a video${mode:+ ($mode)}" \
    '[ "$E2E_RC" -eq 1 ] && grep -q "answered HTTP 503" "$E2E/log" && ! grep -q "No video URL found" "$E2E/log"'
done
# The page is fine, but its player is down.
FAKE_EVENTS=$(page_answer "https://embed.test/e/abc" 502)
export FAKE_DOM='["IFRAME:https://embed.test/e/abc"]'
e2e_run "$E2E_BASE/watch"
e2e_check "a player that is down is reported as such" \
  '[ "$E2E_RC" -eq 1 ] && grep -q "embedded player answered HTTP 502" "$E2E/log"'
unset FAKE_EVENTS FAKE_DOM
export FAKE_NAV_ERROR=net::ERR_NAME_NOT_RESOLVED FAKE_LATE_WRITES=1
e2e_run "$E2E_BASE/watch"
unset FAKE_LATE_WRITES
sleep 1
e2e_check "the browser profile (cookies included) is removed even while it is being written" \
  '! ls -d "$E2E/tmp/snatch-chrome-"* >/dev/null 2>&1'
unset FAKE_NAV_ERROR
e2e_run "$E2E_BASE/watch"
e2e_check "a page without a video still says so" \
  '[ "$E2E_RC" -eq 1 ] && grep -q "No video URL found" "$E2E/log"'
e2e_check "the browser never waits for the system keychain" \
  'grep -qx -- "--use-mock-keychain" "$E2E/chrome-args" && grep -qx -- "--password-store=basic" "$E2E/chrome-args"'
E2E_CHROME="$E2E/no-such-browser"
e2e_run "$E2E_BASE/watch"
e2e_check "SNATCH_CHROME pointing nowhere is reported" \
  '[ "$E2E_RC" -eq 1 ] && grep -q "SNATCH_CHROME" "$E2E/log" && ! grep -q "No video URL found" "$E2E/log"'
unset E2E_CHROME

# What the browser sent for the video is what the command replays.
# video_request <requestWillBeSent extras> <ExtraInfo headers, or nothing>
video_request() {
  printf '[{"method":"Network.requestWillBeSent","params":{"requestId":"9","documentURL":"https://embed.test/e/x?key=dummy","request":{"url":"https://cdn.test/v.mp4?token=t0ken","headers":{}%s}}}' "$1"
  if [ -n "${2:-}" ]; then printf ',{"method":"Network.requestWillBeSentExtraInfo","params":{"requestId":"9","headers":%s}}' "$2"; fi
  printf ']'
}
export FAKE_EVENTS
FAKE_EVENTS=$(video_request "" "{}")
e2e_run -n "$E2E_BASE/watch"
e2e_check "no Referer and no Origin are made up when the browser sent none" \
  '[ "$E2E_RC" -eq 0 ] && grep -q "^yt-dlp .*cdn.test" "$E2E/log" && grep -q "\"referer\": \"\"" "$E2E/log" && ! grep -qE -- "--referer|Origin:" "$E2E/log"'
FAKE_EVENTS=$(video_request "" '{"referer":"https://embed.test/"}')
e2e_run -n "$E2E_BASE/watch"
e2e_check "the Referer the browser sent is kept, and no Origin added to it" \
  '[ "$E2E_RC" -eq 0 ] && grep -q -- "--referer. .https://embed.test/. " "$E2E/log" && ! grep -q "Origin:" "$E2E/log"'
FAKE_EVENTS=$(video_request "")
e2e_run -n "$E2E_BASE/watch"
e2e_check "an unseen Referer is the one browsers send to another host: the origin only" \
  '[ "$E2E_RC" -eq 0 ] && grep -q -- "--referer. .https://embed.test/. " "$E2E/log" && ! grep -q "referer.*key=dummy" "$E2E/log"'
FAKE_EVENTS=$(video_request ',"referrerPolicy":"no-referrer"')
e2e_run -n "$E2E_BASE/watch"
e2e_check "an unseen Referer respects the page's no-referrer policy" \
  '[ "$E2E_RC" -eq 0 ] && ! grep -qE -- "--referer|Origin:" "$E2E/log"'

# Two frames ask for the same video, and the CDN only serves one of them.
# asked <id> <referer> / answered <id> <status>
asked() {
  printf '{"method":"Network.requestWillBeSent","params":{"requestId":"%s","documentURL":"%s","request":{"url":"https://cdn.test/v.mp4","headers":{}}}},' "$1" "$2"
  printf '{"method":"Network.requestWillBeSentExtraInfo","params":{"requestId":"%s","headers":{"Referer":"%s"}}}' "$1" "$2"
}
answered() {
  printf '{"method":"Network.responseReceived","params":{"type":"Media","requestId":"%s","response":{"url":"https://cdn.test/v.mp4","status":%s,"headers":{"content-type":"video/mp4"}}}}' "$1" "$2"
}
good=$(asked 1 https://good.test/) bad=$(asked 2 https://bad.test/)
for order in "$good,$(answered 1 200),$bad,$(answered 2 403)" "$good,$bad,$(answered 1 200),$(answered 2 403)" \
             "$good,$bad,$(answered 2 403),$(answered 1 200)" "$bad,$(answered 2 403),$good,$(answered 1 200)"; do
  FAKE_EVENTS="[$order]"
  e2e_run -n "$E2E_BASE/watch"
  e2e_check "the Referer handed over is the one that was served, not refused" \
    '[ "$E2E_RC" -eq 0 ] && grep -q -- "--referer. .https://good.test/. " "$E2E/log" && grep -q "\"http_status\": 200" "$E2E/log"'
done

# Nothing said on screen holds a key, even in verbose mode.
FAKE_EVENTS=$(video_request "" '{"referer":"https://embed.test/?k=t0ken"}')
e2e_run -d "$E2E_BASE/watch?key=t0ken"
e2e_check "a failed run shows no key of a URL, even with -d" \
  '[ "$E2E_RC" -eq 1 ] && grep -q "Found video: https://cdn.test/v.mp4?token=" "$E2E/log" && grep -q "Extracted URLs" "$E2E/log" && ! grep -q t0ken "$E2E/log"'
# The plan is half of the answer: a full disk is not a success.
FAKE_EVENTS=$(video_request "")
set +e
NODE_OPTIONS="--require=$E2E/offline.cjs" EXTRACT_TIMEOUT=300 SNATCH_CHROME="$E2E/chrome" TMPDIR="$E2E/tmp" \
  SNATCH_JSON_OUT="$E2E/no such folder/plan" node ./extract_video_url.mjs "$E2E_BASE/watch" > "$E2E/log" 2>&1
E2E_RC=$?
set -e
e2e_check "a plan that can't be written prints the URLs and fails" \
  '[ "$E2E_RC" -eq 1 ] && grep -q "^https://cdn.test/v.mp4" "$E2E/log" && grep -q "EXTRACT_ERROR:could not write the extraction plan" "$E2E/log"'
unset FAKE_EVENTS
for mode in "" -d -n; do
  E2E_YTDLP_RC=2 E2E_YTDLP_SAYS="yt-dlp: error: no such option: --typo" \
    e2e_run ${mode:+"$mode"} "$E2E_BASE/watch" -- --add-headers 'Authorization:Bearer t0ken' --video-password t0ken --typo
  e2e_check "a rejected option shows no header or password ${mode:+($mode)}" \
    '[ "$E2E_RC" -eq 1 ] && grep -q "Forwarded to yt-dlp: --add-headers \*\*\* --video-password \*\*\* --typo" "$E2E/log" && ! grep -q t0ken "$E2E/log"'
done
e2e_run --add-headers Authorization: Bearer t0ken "$E2E_BASE/watch"
e2e_check "an unquoted header is refused without being shown" \
  '[ "$E2E_RC" -eq 1 ] && grep -q "one URL" "$E2E/log" && ! grep -q t0ken "$E2E/log"'
e2e_run -c "SID=t0ken" "$E2E_BASE/watch"
e2e_check "cookies given instead of a file are refused without being shown" \
  '[ "$E2E_RC" -eq 1 ] && grep -q "cookies file" "$E2E/log" && ! grep -q t0ken "$E2E/log"'

# Some URLs, then an error: not a success.
export E2E_YTDLP_OUT="https://cdn.test/one" E2E_YTDLP_SAYS="ERROR: [youtube] b: HTTP Error 503"
for page in "https://www.youtube.com/watch?v=a" "https://www.youtube.com/playlist?list=PLx" "$E2E_BASE/watch"; do
  e2e_run -n "$page"
  e2e_check "a dry-run yt-dlp didn't finish prints what it has and fails (${page##*/})" \
    '[ "$E2E_RC" -eq 1 ] && grep -q "^https://cdn.test/one" "$E2E/log" && grep -q "Incomplete: .*1 URL" "$E2E/log" && grep -q "HTTP Error 503" "$E2E/log"'
done
E2E_YTDLP_RC=0 e2e_run -n "https://www.youtube.com/watch?v=a"
e2e_check "a dry-run that worked still exits 0" '[ "$E2E_RC" -eq 0 ] && ! grep -q Incomplete "$E2E/log"'
unset E2E_YTDLP_OUT E2E_YTDLP_SAYS
mkdir "$E2E/dying"
cp "$E2E_ROOT/download.sh" "$E2E/dying/"; ln -s "$E2E_ROOT/node_modules" "$E2E/dying/node_modules"
echo 'console.log("https://cdn.test/one.mp4"); process.exitCode = 1;' > "$E2E/dying/extract_video_url.mjs"
E2E_SCRIPT="$E2E/dying/download.sh"
e2e_run -n "$E2E_BASE/watch"
e2e_check "a dry-run whose extractor died prints what it has and fails" \
  '[ "$E2E_RC" -eq 1 ] && grep -q "^https://cdn.test/one.mp4" "$E2E/log" && grep -q "Incomplete" "$E2E/log"'
unset E2E_SCRIPT

# The account that downloads is the one that loses its Watch Later videos.
: > "$E2E/ytdlp"
e2e_run --remove-from-wl -c "$E2E/jar" :ytwatchlater -- --cookies "$E2E/plan"
e2e_check "--remove-from-wl with two cookies files stops before any request" \
  '[ "$E2E_RC" -eq 1 ] && grep -q "one single account" "$E2E/log" && [ ! -s "$E2E/ytdlp" ]'
e2e_run --remove-from-wl 'https://www.youtube.com/playlist?list=LL#?list=WL'
e2e_check "--remove-from-wl is not authorised by a fragment" \
  '[ "$E2E_RC" -eq 1 ] && grep -q "only works on your Watch Later" "$E2E/log" && [ ! -s "$E2E/ytdlp" ]'

# A page with several trailers: yt-dlp prints each one as it finds it, and dies
# of a closed pipe once the peek has read enough.
mkdir "$E2E/trailers"
cat > "$E2E/trailers/yt-dlp" <<'E2EEOF'
#!/bin/bash
for a in "$@"; do printf '%s\n' "$a"; done >> "$E2E_YTDLP_LOG"
case " $* " in *" -g "*) ;; *) exit 0 ;; esac
for i in 1 2 3 4 5; do echo "https://rr$i.googlevideo.com/videoplayback"; done
sleep 0.5
echo "https://rr6.googlevideo.com/videoplayback" || exit 1
E2EEOF
chmod +x "$E2E/trailers/yt-dlp"
: > "$E2E/ytdlp"
E2E_PATH="$E2E/trailers:$E2E/bin:$PATH"
e2e_run "$E2E_BASE/watch"
e2e_check "a page with many YouTube trailers is not downloaded as one" \
  '[ "$E2E_RC" -eq 1 ] && grep -q "likely a trailer" "$E2E/log" && ! grep -q "Download complete" "$E2E/log"'
unset E2E_PATH

# Homebrew is only needed to install something.
E2E_PATH="$E2E/bin:$E2E/nobrew"
e2e_run "$E2E_BASE/watch"
e2e_check "Homebrew is not required when every dependency is there" \
  '! grep -q "Homebrew not found" "$E2E/log" && grep -q "No video URL found" "$E2E/log"'
mv "$E2E/bin/ffmpeg" "$E2E/ffmpeg.off"
e2e_run "$E2E_BASE/watch"
e2e_check "without Homebrew, a missing dependency is named" \
  '[ "$E2E_RC" -eq 1 ] && grep -q "ffmpeg" "$E2E/log"'
unset E2E_PATH

# --- Summary ---------------------------------------------------------------

echo ""
echo "=== Results: ${PASS} passed, ${FAIL} failed ==="

if [ "$FAIL" -gt 0 ]; then
  exit 1
fi
