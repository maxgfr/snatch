// CDP-based video URL extractor using raw Chrome DevTools Protocol
// No Playwright - uses WebSocket directly via ws package

import { execSync, spawn } from 'node:child_process';
import { createHash } from 'node:crypto';
import {
  readFileSync, writeFileSync, chmodSync, existsSync, mkdtempSync, rmSync, openSync, readSync, fstatSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { format } from 'node:util';
import WebSocket from 'ws';
import { FiltersEngine, Request as AdblockRequest } from '@ghostery/adblocker';

// Desktop Chrome on macOS. Defined up here because the pure modes below run
// before the rest of the module is evaluated (a `const` further down would
// still be in its temporal dead zone). UA_METADATA, next to the extractor
// setup, holds the matching Client Hints.
const UA_STRING =
  'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

// --- Diagnostics without secrets -------------------------------------------
// Everything written to stderr goes through here: the credentials of a URL, the
// values of its parameters (query, fragment, and `/exp=…~hmac=…/` in the path;
// all but YouTube's v= and list=) and Cookie / Authorization values are hidden.
// Same rules as redact() in download.sh. stdout and the plan are the product,
// and keep complete URLs.
const redact = (s) =>
  String(s)
    .replace(/([a-z][a-z0-9+.-]*:\/\/)[^/?#\s@]*@/gi, '$1***@')
    .replace(/([?&#;])([^=&#\s"<>?]+)=[^&#\s"<>]*/g, (m, sep, name) =>
      /^(v|list)$/.test(name) ? m : `${sep}${name}=***`)
    .replace(/([?&])([^=&#\s"<>]+)(?=[&#\s"<>]|$)/g, '$1***')
    .replace(/([/~])([\w.%-]+)=[^/?#\s"<>]*/g, '$1$2=***')
    .replace(/(authorization|cookie)("?\s*:).*/gi, '$1$2 ***')
    .replace(/(bearer)\s+\S+/gi, '$1 ***');
const writeError = console.error.bind(console);
console.error = (...args) => writeError('%s', redact(format(...args)));

// --- Cookie parsing (Netscape format) -------------------------------------
// Pure, shared by the extractor (SNATCH_COOKIES) and `--remove-from-wl`.
// Exporters mark HttpOnly cookies with a `#HttpOnly_` domain prefix: those
// lines are cookies, not comments. Returns objects shaped for
// Network.setCookie — add no other fields.
function parseNetscapeCookies(content) {
  const cookies = [];
  for (const rawLine of String(content).split('\n')) {
    let line = rawLine.replace(/\r$/, '');
    let httpOnly = false;
    if (line.startsWith('#HttpOnly_')) {
      line = line.slice('#HttpOnly_'.length);
      httpOnly = true;
    }
    if (line.startsWith('#') || !line.trim()) continue;
    const parts = line.split('\t');
    if (parts.length >= 7) {
      cookies.push({
        name: parts[5],
        value: parts[6],
        domain: parts[0].replace(/^\./, ''),
        path: parts[2],
        secure: parts[3] === 'TRUE',
        httpOnly,
        expires: parseInt(parts[4]) || -1,
      });
    }
  }
  return cookies;
}

// --- `--render` mode ------------------------------------------------------
// Pure JSON → yt-dlp rendering. No browser, no temp profile. This exists so
// download.sh can consume the extraction plan without parsing JSON in bash
// (and without `jq` becoming a dependency).
//
//   node extract_video_url.mjs --render <plan.json> list
//   node extract_video_url.mjs --render <plan.json> args <index>   (NUL-separated)
//   node extract_video_url.mjs --render <plan.json> cmd  <index>   (shell one-liner)
//
// Must run before anything below touches Chrome or mkdtempSync.

// Wrap for /bin/sh: single-quote everything, escaping embedded single quotes.
const shQuote = (s) => `'${String(s).replace(/'/g, `'\\''`)}'`;

// One human-readable line per candidate, for the `-i` picker.
const renderLabel = (c) => {
  const bits = [];
  bits.push(c.kind === 'iframe' ? 'iframe' : c.format || 'other');
  if (c.manifest) bits.push(c.manifest);
  if (c.qualities?.length) bits.push(c.qualities.slice(0, 4).join('/'));
  if (c.drm) bits.push('DRM');
  if (c.verified === 'failed') bits.push(`✗${c.http_status || 'err'}`);
  else if (c.http_status) bits.push(`✓${c.http_status}`);
  else bits.push('?');
  return `[${bits.join(' ')}] ${c.url}`;
};

if (process.argv[2] === '--render') {
  const jsonPath = process.argv[3];
  const mode = process.argv[4];
  const index = parseInt(process.argv[5] || '0', 10);

  let plan;
  try {
    plan = JSON.parse(readFileSync(jsonPath, 'utf8'));
  } catch (e) {
    console.error(`RENDER_ERROR: cannot read plan: ${e.message}`);
    process.exit(1);
  }
  const candidates = Array.isArray(plan?.candidates) ? plan.candidates : [];

  if (mode === 'list') {
    if (candidates.length === 0) {
      console.error('RENDER_ERROR: no candidates in plan');
      process.exit(1);
    }
    for (const c of candidates) console.log(renderLabel(c));
    process.exit(0);
  }

  const c = candidates[index];
  if (!c) {
    console.error(`RENDER_ERROR: no candidate at index ${index}`);
    process.exit(1);
  }
  const args = Array.isArray(c.ytdlp_args) ? c.ytdlp_args : [];

  if (mode === 'args') {
    // NUL-separated so bash can `mapfile -t -d ''` without quoting hazards.
    process.stdout.write(args.map((a) => a + '\0').join(''));
    process.exit(0);
  }
  if (mode === 'cmd') {
    console.log(['yt-dlp', ...[...args, c.url].map(shQuote)].join(' '));
    process.exit(0);
  }
  if (mode === 'get') {
    // Single field lookup, so bash can branch on `drm` / `verified` / … .
    const field = process.argv[6];
    // Candidate field first, then plan-level (user_agent, cookie_jar, …).
    const v = c[field] !== undefined ? c[field] : plan[field];
    if (v === undefined) {
      console.error(`RENDER_ERROR: no field "${field}"`);
      process.exit(1);
    }
    console.log(Array.isArray(v) ? v.join(' ') : v === null ? '' : String(v));
    process.exit(0);
  }

  console.error(`RENDER_ERROR: unknown mode "${mode}" (list|args|cmd|get)`);
  process.exit(1);
}

// --- `--check-media` mode --------------------------------------------------
// Is this file a whole video? Read from its structure, so it needs no ffprobe:
//
//   node extract_video_url.mjs --check-media <file>
//
// Exit 0: a complete MP4/MOV, Matroska/WebM or MPEG-TS. 1: it is not (truncated,
// only a header, a text answer). 3: a format this check doesn't know.

const MEDIA_OK = 0;
const MEDIA_BAD = 1;
const MEDIA_UNKNOWN = 3;

function checkMedia(path) {
  const fd = openSync(path, 'r');
  const { size } = fstatSync(fd);
  const read = (pos, length) => {
    const buf = Buffer.alloc(Math.max(0, Math.min(length, size - pos)));
    return buf.subarray(0, readSync(fd, buf, 0, buf.length, pos));
  };
  const head = read(0, 512);
  if (head.length === 0) return MEDIA_BAD;
  // An HTML page, a JSON or XML answer, a playlist.
  if (/^\s*(<|\{|\[|#EXTM3U)/.test(head.toString('utf8').replace(/^\uFEFF/, ''))) return MEDIA_BAD;
  if (/^(ftyp|styp|moov|mdat|free|skip|wide)$/.test(head.toString('latin1', 4, 8))) return checkMp4(read, size);
  if (head.length >= 4 && head.readUInt32BE(0) === 0x1a45dfa3) return checkMatroska(read, size);
  if (size >= 188 * 3 && [0, 188, 376].every((at) => head[at] === 0x47)) {
    return size % 188 === 0 ? MEDIA_OK : MEDIA_BAD;
  }
  return MEDIA_UNKNOWN;
}

// Top-level boxes, each one whole: moov (with a track) says what the samples
// are, mdat holds them. In a fragmented file each moof announces an mdat.
function checkMp4(read, size) {
  let moov = false;
  let mdat = false;
  let announced = false;
  let lastChunk = 0;
  let pos = 0;
  while (pos < size) {
    const h = read(pos, 16);
    let length = h.length >= 8 ? h.readUInt32BE(0) : -1;
    const type = h.toString('latin1', 4, 8);
    let header = 8;
    if (length === 1 && h.length === 16) {
      length = Number(h.readBigUInt64BE(8));
      header = 16;
    } else if (length === 0) length = size - pos; // "up to the end of the file"
    // Padding after the last box is harmless; before moov and mdat it isn't.
    if (length < header || !/^[\x20-\x7e\xa9]{4}$/.test(type)) break;
    if (pos + length > size) {
      if (/^(moov|mdat|moof)$/.test(type)) return MEDIA_BAD;
      break;
    }
    if (type === 'moov') {
      const box = read(pos, Math.min(length, 64 * 1024 * 1024));
      moov = box.includes('trak');
      lastChunk = Math.max(lastChunk, lastChunkOffset(box));
    }
    if (type === 'moof') announced = true;
    if (type === 'mdat') {
      announced = false;
      if (length > header) mdat = true;
    }
    pos += length;
  }
  return moov && mdat && !announced && lastChunk < size ? MEDIA_OK : MEDIA_BAD;
}

// The highest offset the stco / co64 tables point at: past the end of the file,
// samples are missing.
function lastChunkOffset(moov) {
  let last = 0;
  for (const [type, width] of [['stco', 4], ['co64', 8]]) {
    for (let at = moov.indexOf(type); at >= 0; at = moov.indexOf(type, at + 4)) {
      if (at + 12 > moov.length) break;
      const end = at + 12 + moov.readUInt32BE(at + 8) * width;
      if (end > moov.length) continue;
      for (let i = at + 12; i < end; i += width) {
        last = Math.max(last, width === 4 ? moov.readUInt32BE(i) : Number(moov.readBigUInt64BE(i)));
      }
    }
  }
  return last;
}

// EBML header, then one Segment that fits in the file (or is of unknown length,
// as in a live recording) and has at least one Cluster of frames.
function checkMatroska(read, size) {
  // An element: its id, where its content starts, and its length (-1: unknown).
  const element = (pos) => {
    const h = read(pos, 12);
    if (h.length < 2 || h[0] === 0) return null;
    const idLength = Math.clz32(h[0]) - 23;
    const lengthBytes = Math.clz32(h[idLength]) - 23;
    if (lengthBytes > 8 || h.length < idLength + lengthBytes) return null;
    let length = h[idLength] & (0xff >> lengthBytes);
    let unknown = length === 0xff >> lengthBytes;
    for (let i = 1; i < lengthBytes; i++) {
      const byte = h[idLength + i];
      unknown &&= byte === 0xff;
      length = length * 256 + byte;
    }
    return { id: h.toString('hex', 0, idLength), start: pos + idLength + lengthBytes, length: unknown ? -1 : length };
  };
  const ebml = element(0);
  const segment = ebml && element(ebml.start + ebml.length);
  if (segment?.id !== '18538067') return MEDIA_BAD;
  if (segment.length >= 0 && segment.start + segment.length > size) return MEDIA_BAD;
  for (let pos = segment.start; pos < size; ) {
    const child = element(pos);
    if (!child) break;
    if (child.id === '1f43b675') return MEDIA_OK;
    if (child.length < 0) break;
    pos = child.start + child.length;
  }
  return MEDIA_BAD;
}

if (process.argv[2] === '--check-media') {
  let verdict = MEDIA_BAD;
  try {
    verdict = checkMedia(process.argv[3]);
  } catch (e) {
    console.error(`MEDIA_ERROR: ${e.message}`);
  }
  process.exit(verdict);
}

// --- `--remove-from-wl` mode ----------------------------------------------
// After snatch downloaded the Watch Later list, remove from it every video
// the playlist's download archive records. No browser: one GET of the list
// page (for ytcfg and the ids currently in the list), then InnerTube's
// browse/edit_playlist with the cookies yt-dlp used.
//
//   node extract_video_url.mjs --remove-from-wl <cookies.txt> <archive>
//
// stdout: one removed video id per line. stderr: diagnostics, prefixed
// WL_ERROR: for failures. Exit 0 when every removal succeeded (or there was
// nothing to do), 1 otherwise. Cookie values and the Authorization header
// are never printed, verbose or not.

const YT_ORIGIN = 'https://www.youtube.com';
const WL_BATCH_SIZE = 25;

// yt-dlp archive lines read `<extractor> <id>`; only YouTube's are ours.
function parseArchiveIds(content) {
  const ids = [];
  const seen = new Set();
  for (const raw of String(content).split('\n')) {
    const m = raw.trim().match(/^youtube\s+([A-Za-z0-9_-]+)$/);
    if (m && !seen.has(m[1])) {
      seen.add(m[1]);
      ids.push(m[1]);
    }
  }
  return ids;
}

// Cookies a browser would send to https://www.youtube.com/: domain-match the
// host, drop expired ones. One value per name, the most specific domain
// winning, as a browser would list it first.
function youtubeCookies(cookies, host = 'www.youtube.com', now = Date.now() / 1000) {
  const byName = new Map();
  for (const c of cookies) {
    const d = String(c.domain || '').toLowerCase();
    if (!d || !(host === d || host.endsWith('.' + d))) continue;
    if (c.expires > 0 && c.expires < now) continue;
    const prev = byName.get(c.name);
    if (!prev || d.length > prev.domain.length) byName.set(c.name, { ...c, domain: d });
  }
  return [...byName.values()];
}

// yt-dlp's _parse_data_sync_id: "delegated||user" on a secondary channel,
// "user||" on the primary one. Returns [delegatedSessionId, userSessionId].
function parseDataSyncId(dataSyncId) {
  if (!dataSyncId) return [null, null];
  const i = dataSyncId.indexOf('||');
  const first = i < 0 ? dataSyncId : dataSyncId.slice(0, i);
  const second = i < 0 ? '' : dataSyncId.slice(i + 2);
  return second ? [first, second] : [null, first];
}

// yt-dlp's _make_sid_authorization: "<scheme> <ts>_<sha1>" and, with a user
// session id, "<scheme> <ts>_<sha1>_u" where the hash covers
// "<user_session_id> <ts> <sid> <origin>".
function sidAuthorization(scheme, sid, origin, userSessionId, timestamp) {
  const hashParts = [];
  if (userSessionId) hashParts.push(userSessionId);
  hashParts.push(timestamp, sid, origin);
  const hash = createHash('sha1').update(hashParts.join(' ')).digest('hex');
  const parts = [timestamp, hash];
  if (userSessionId) parts.push('u');
  return `${scheme} ${parts.join('_')}`;
}

// yt-dlp's _get_sid_authorization_header. Null when no SAPISID-like cookie.
function sidAuthorizationHeader(cookieMap, origin, userSessionId, timestamp) {
  const sapisid = cookieMap.get('SAPISID') || cookieMap.get('__Secure-3PAPISID');
  const schemes = [
    ['SAPISIDHASH', sapisid],
    ['SAPISID1PHASH', cookieMap.get('__Secure-1PAPISID')],
    ['SAPISID3PHASH', cookieMap.get('__Secure-3PAPISID')],
  ];
  const auths = schemes
    .filter(([, sid]) => sid)
    .map(([scheme, sid]) => sidAuthorization(scheme, sid, origin, userSessionId, timestamp));
  return auths.length ? auths.join(' ') : null;
}

// Every `ytcfg.set({...});` on the page, merged (yt-dlp's regex, which only
// reads the first, misses keys some pages split across several calls).
function extractYtcfg(html) {
  const cfg = {};
  for (const m of html.matchAll(/ytcfg\.set\s*\(\s*(\{.+?\})\s*\)\s*;/g)) {
    try {
      Object.assign(cfg, JSON.parse(m[1]));
    } catch {}
  }
  return cfg;
}

// The JSON object that starts at html[start] ('{'), brace-matched with
// string awareness. Null when unbalanced or invalid.
function jsonObjectAt(html, start) {
  let depth = 0;
  let inString = false;
  for (let i = start; i < html.length; i++) {
    const ch = html[i];
    if (inString) {
      if (ch === '\\') i++;
      else if (ch === '"') inString = false;
      continue;
    }
    if (ch === '"') inString = true;
    else if (ch === '{') depth++;
    else if (ch === '}' && --depth === 0) {
      try {
        return JSON.parse(html.slice(start, i + 1));
      } catch {
        return null;
      }
    }
  }
  return null;
}

function extractInitialData(html) {
  const m = /(?:window\s*\[\s*["']ytInitialData["']\s*\]|ytInitialData)\s*=\s*\{/.exec(html);
  return m ? jsonObjectAt(html, m.index + m[0].length - 1) : null;
}

// Video ids the list page shows (playlistVideoRenderer.videoId) and whether
// it has more to load (a continuation: the first page holds ~100 videos).
function watchLaterContents(initialData) {
  const ids = new Set();
  let hasMore = false;
  const walk = (node) => {
    if (Array.isArray(node)) {
      for (const n of node) walk(n);
      return;
    }
    if (!node || typeof node !== 'object') return;
    for (const [k, v] of Object.entries(node)) {
      if (k === 'playlistVideoRenderer' && typeof v?.videoId === 'string') ids.add(v.videoId);
      else if (k === 'continuationItemRenderer') hasMore = true;
      walk(v);
    }
  };
  walk(initialData);
  return { ids, hasMore };
}

// Test seam: lets test.sh point the mode at a local fake YouTube. Loopback
// only, so the session cookies can never be sent anywhere else.
function youtubeBase() {
  const override = process.env.SNATCH_YT_BASE || '';
  if (!override) return YT_ORIGIN;
  if (/^http:\/\/(127\.0\.0\.1|localhost):\d+$/.test(override)) return override;
  console.error('WL_ERROR: SNATCH_YT_BASE must be http://127.0.0.1:<port> (tests only)');
  process.exit(1);
}

async function removeFromWatchLater(jarPath, archivePath) {
  const verbose = process.env.SNATCH_VERBOSE === '1';
  // Counts and flags only: never a cookie value or a header.
  const note = (...a) => { if (verbose) console.error('[wl]', ...a); };
  const fail = (msg) => {
    console.error(`WL_ERROR: ${msg}`);
    return 1;
  };

  let archived;
  try {
    archived = parseArchiveIds(readFileSync(archivePath, 'utf8'));
  } catch (e) {
    if (e.code === 'ENOENT') archived = [];
    else return fail(`cannot read the download archive: ${e.message}`);
  }
  if (archived.length === 0) {
    note('the archive lists no YouTube video: nothing to remove');
    return 0;
  }

  let jar;
  try {
    jar = parseNetscapeCookies(readFileSync(jarPath, 'utf8'));
  } catch (e) {
    return fail(`cannot read the cookie file: ${e.message}`);
  }
  const cookies = youtubeCookies(jar);
  const cookieMap = new Map(cookies.map((c) => [c.name, c.value]));
  note(`${cookies.length} youtube.com cookie(s) out of ${jar.length}`);
  if (!cookieMap.get('SAPISID') && !cookieMap.get('__Secure-3PAPISID') && !cookieMap.get('__Secure-1PAPISID')) {
    return fail('no signed-in YouTube session in the cookies (no SAPISID cookie). Sign in to YouTube in your browser, or pass -c with a cookies.txt from a signed-in session');
  }
  const cookieHeader = cookies.map((c) => `${c.name}=${c.value}`).join('; ');
  const base = youtubeBase();

  // 1. The list page: client config + the ids currently in Watch Later.
  // redirect: 'manual' — a redirect means sign-in or consent, and following
  // it would hand our Cookie header to another host.
  let html;
  try {
    const res = await fetch(`${base}/playlist?list=WL`, {
      headers: {
        'User-Agent': UA_STRING,
        'Accept-Language': 'en-US,en;q=0.9',
        Cookie: cookieHeader,
      },
      redirect: 'manual',
      signal: AbortSignal.timeout(30000),
    });
    if (res.status !== 200) {
      return fail(`the Watch Later page answered HTTP ${res.status}${res.status >= 300 && res.status < 400 ? ' (a redirect: YouTube did not accept the session)' : ''}`);
    }
    html = await res.text();
  } catch (e) {
    return fail(`cannot load the Watch Later page: ${e.message}`);
  }

  const cfg = extractYtcfg(html);
  if (Object.keys(cfg).length === 0) return fail("cannot read YouTube's page config (ytcfg)");
  if (cfg.LOGGED_IN === false) {
    return fail('YouTube says this session is not signed in. Sign in to YouTube in your browser, or pass -c with a cookies.txt from a signed-in session');
  }
  const ctx = cfg.INNERTUBE_CONTEXT && typeof cfg.INNERTUBE_CONTEXT === 'object' ? cfg.INNERTUBE_CONTEXT : {};
  const clientVersion = cfg.INNERTUBE_CLIENT_VERSION || ctx.client?.clientVersion;
  if (!clientVersion) return fail('cannot read the InnerTube client version from the page');
  const initialData = extractInitialData(html);

  const dataSyncId = cfg.DATASYNC_ID || initialData?.responseContext?.mainAppWebResponseContext?.datasyncId;
  const [syncDelegated, syncUser] = parseDataSyncId(typeof dataSyncId === 'string' ? dataSyncId : '');
  const delegatedSessionId = (typeof cfg.DELEGATED_SESSION_ID === 'string' && cfg.DELEGATED_SESSION_ID) || syncDelegated;
  const userSessionId = (typeof cfg.USER_SESSION_ID === 'string' && cfg.USER_SESSION_ID) || syncUser;
  const sessionIndex = Number.isInteger(Number.parseInt(cfg.SESSION_INDEX, 10)) ? Number.parseInt(cfg.SESSION_INDEX, 10) : 0;
  const visitorData = cfg.VISITOR_DATA || ctx.client?.visitorData;
  note(`client ${clientVersion}, session index ${sessionIndex}, user session id ${userSessionId ? 'yes' : 'no'}, delegated ${delegatedSessionId ? 'yes' : 'no'}`);

  // 2. Which archived videos to remove. The page lists the first ~100 only:
  // past that, an archived id it doesn't show may still be further down, so
  // it is attempted anyway. Without a readable list at all, attempt them all.
  let targets;
  const contents = initialData ? watchLaterContents(initialData) : null;
  if (contents && contents.ids.size > 0 && !contents.hasMore) {
    targets = archived.filter((id) => contents.ids.has(id));
    note(`${archived.length} archived, ${contents.ids.size} in Watch Later, ${targets.length} to remove`);
  } else if (contents && contents.ids.size > 0) {
    const shown = archived.filter((id) => contents.ids.has(id));
    const unseen = archived.filter((id) => !contents.ids.has(id));
    targets = [...shown, ...unseen];
    note(`Watch Later has more than one page: ${shown.length} archived video(s) seen, ${unseen.length} attempted blind`);
  } else {
    targets = archived;
    note(`could not read the videos in Watch Later: attempting all ${archived.length} archived video(s)`);
  }
  if (targets.length === 0) return 0;

  // 3. Remove, in batches. Headers mirror yt-dlp's generate_api_headers.
  const context = { ...ctx, client: { ...(ctx.client || {}), clientName: ctx.client?.clientName || 'WEB', clientVersion, hl: 'en' } };
  let failed = 0;
  for (let i = 0; i < targets.length; i += WL_BATCH_SIZE) {
    const batch = targets.slice(i, i + WL_BATCH_SIZE);
    const timestamp = String(Math.round(Date.now() / 1000));
    const headers = {
      'Content-Type': 'application/json',
      'User-Agent': UA_STRING,
      Origin: YT_ORIGIN,
      'X-Origin': YT_ORIGIN,
      'X-Youtube-Client-Name': String(cfg.INNERTUBE_CONTEXT_CLIENT_NAME || 1),
      'X-Youtube-Client-Version': clientVersion,
      'X-Goog-AuthUser': String(sessionIndex),
      Cookie: cookieHeader,
    };
    const auth = sidAuthorizationHeader(cookieMap, YT_ORIGIN, userSessionId, timestamp);
    if (auth) headers.Authorization = auth;
    if (delegatedSessionId) headers['X-Goog-PageId'] = delegatedSessionId;
    if (visitorData) headers['X-Goog-Visitor-Id'] = visitorData;
    if (cfg.LOGGED_IN === true) headers['X-Youtube-Bootstrap-Logged-In'] = 'true';

    const body = {
      context,
      playlistId: 'WL',
      actions: batch.map((id) => ({ action: 'ACTION_REMOVE_VIDEO_BY_VIDEO_ID', removedVideoId: id })),
    };
    let status = 0;
    let text = '';
    try {
      const res = await fetch(`${base}/youtubei/v1/browse/edit_playlist?prettyPrint=false`, {
        method: 'POST',
        headers,
        body: JSON.stringify(body),
        redirect: 'manual',
        signal: AbortSignal.timeout(30000),
      });
      status = res.status;
      text = await res.text();
    } catch (e) {
      console.error(`WL_ERROR: request failed for ${batch.length} video(s): ${e.message}`);
      failed += batch.length;
      continue;
    }
    let json = null;
    try { json = JSON.parse(text); } catch {}
    if (status === 200 && json?.status === 'STATUS_SUCCEEDED') {
      for (const id of batch) console.log(id);
      continue;
    }
    // Never the body itself: it starts with the session's visitor data.
    const excerpt = String(json?.error?.message || '').replace(/\s+/g, ' ').trim().slice(0, 200);
    console.error(`WL_ERROR: YouTube refused to remove ${batch.length} video(s): HTTP ${status}${json?.status ? ` ${json.status}` : ''}${excerpt ? ` — ${excerpt}` : ''}`);
    failed += batch.length;
  }
  return failed > 0 ? 1 : 0;
}

if (process.argv[2] === '--remove-from-wl') {
  const [jarPath, archivePath] = process.argv.slice(3);
  if (!jarPath || !archivePath) {
    console.error('Usage: node extract_video_url.mjs --remove-from-wl <cookies.txt> <archive>');
    process.exit(1);
  }
  const rc = await removeFromWatchLater(jarPath, archivePath);
  // stdout is asynchronous on a macOS pipe: let the removed ids drain before
  // exiting, or download.sh would undercount them.
  await new Promise((resolve) => process.stdout.write('', resolve));
  process.exit(rc);
}

const url = process.argv[2];
if (!url) {
  console.error('Usage: node extract_video_url.mjs <URL>');
  console.error('       node extract_video_url.mjs --render <plan.json> list|args|cmd [index]');
  console.error('       node extract_video_url.mjs --remove-from-wl <cookies.txt> <archive>');
  process.exit(1);
}

const TIMEOUT = parseInt(process.env.EXTRACT_TIMEOUT || '30000', 10);
const VERBOSE = process.env.SNATCH_VERBOSE === '1';
const COOKIES_FILE = process.env.SNATCH_COOKIES || '';
// Referer passed in from the parent page during iframe recursion — some
// embed hosts (cloudnestra, streamtape, …) 403 without a matching Referer.
const REFERER = process.env.SNATCH_REFERER || '';
// When set, exhaustively click every server candidate instead of breaking on
// the first high-confidence URL. Used by `snatch -a` / `snatch -i` so the
// user gets fallback URLs when the default server is dead.
const ALL_SERVERS = process.env.SNATCH_ALL_SERVERS === '1';
// Where to write the full extraction plan (JSON): every candidate with the
// request context needed to actually fetch it. download.sh creates the file
// with mktemp and registers it for cleanup, so we only write into a path the
// caller already owns — no orphan temp dirs.
const JSON_OUT = process.env.SNATCH_JSON_OUT || '';
// Where to export the browser cookie jar (Netscape format) so yt-dlp can
// replay the session the signed URLs are bound to (cf_clearance, embed
// session cookies). Same caller-owns-the-path rule as JSON_OUT.
const COOKIE_JAR_OUT = process.env.SNATCH_COOKIE_JAR || '';

const CHROME_PROFILE = mkdtempSync(join(tmpdir(), 'snatch-chrome-'));

// Client Hints metadata matching UA_STRING (defined at the top of the file).
// Cloudflare Bot Fight Mode flags requests where Sec-CH-UA-* headers
// disagree with the UA string or contain "HeadlessChrome", so we override
// both the UA and the Client Hints together.
const UA_METADATA = {
  brands: [
    { brand: 'Google Chrome', version: '131' },
    { brand: 'Chromium', version: '131' },
    { brand: 'Not_A Brand', version: '24' },
  ],
  fullVersionList: [
    { brand: 'Google Chrome', version: '131.0.6778.86' },
    { brand: 'Chromium', version: '131.0.6778.86' },
    { brand: 'Not_A Brand', version: '24.0.0.0' },
  ],
  fullVersion: '131.0.6778.86',
  platform: 'macOS',
  platformVersion: '10.15.7',
  architecture: 'x86',
  model: '',
  mobile: false,
  bitness: '64',
  wow64: false,
};

const debug = (...args) => {
  if (VERBOSE) console.error('[debug]', ...args);
};

// Response bodies live in a capped per-target buffer. The defaults are small
// enough that a busy streaming page can evict a manifest before we get to
// read it, which would cost us the master-vs-variant signal.
const NETWORK_ENABLE_PARAMS = {
  maxTotalBufferSize: 100 * 1024 * 1024,
  maxResourceBufferSize: 50 * 1024 * 1024,
};

// --- CDP Client -----------------------------------------------------------

class CDPClient {
  constructor(ws) {
    this.ws = ws;
    this.nextId = 0;
    this.pending = new Map();
    this.events = new Map();
    ws.on('message', (data) => {
      const msg = JSON.parse(data.toString());
      if (msg.id !== undefined && this.pending.has(msg.id)) {
        const { resolve, reject, timer } = this.pending.get(msg.id);
        clearTimeout(timer);
        this.pending.delete(msg.id);
        if (msg.error) reject(new Error(msg.error.message));
        else resolve(msg.result);
      } else if (msg.method) {
        const handlers = this.events.get(msg.method) || [];
        for (const h of handlers) h(msg.params, msg.sessionId);
      }
    });
  }

  static connect(wsUrl, timeout = 10000) {
    return new Promise((resolve, reject) => {
      const ws = new WebSocket(wsUrl, { perMessageDeflate: false });
      const timer = setTimeout(() => {
        ws.close();
        reject(new Error('CDP connection timeout'));
      }, timeout);
      ws.on('open', () => {
        clearTimeout(timer);
        resolve(new CDPClient(ws));
      });
      ws.on('error', (e) => {
        clearTimeout(timer);
        reject(e);
      });
    });
  }

  send(method, params = {}, timeout = 60000) {
    return new Promise((resolve, reject) => {
      const id = ++this.nextId;
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`CDP timeout: ${method}`));
      }, timeout);
      this.pending.set(id, { resolve, reject, timer });
      this.ws.send(JSON.stringify({ id, method, params }));
    });
  }

  sendToSession(sessionId, method, params = {}, timeout = 60000) {
    return new Promise((resolve, reject) => {
      const id = ++this.nextId;
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`CDP timeout: ${method}`));
      }, timeout);
      this.pending.set(id, { resolve, reject, timer });
      this.ws.send(JSON.stringify({ id, method, params, sessionId }));
    });
  }

  on(event, handler) {
    if (!this.events.has(event)) this.events.set(event, []);
    this.events.get(event).push(handler);
  }

  async evaluate(sessionId, expr) {
    const result = await this.sendToSession(sessionId, 'Runtime.evaluate', {
      expression: expr,
      returnByValue: true,
      awaitPromise: true,
    });
    if (result.exceptionDetails) {
      throw new Error(result.exceptionDetails.text || 'Evaluation failed');
    }
    return result.result?.value;
  }

  disconnect() {
    for (const { timer } of this.pending.values()) clearTimeout(timer);
    this.pending.clear();
    this.ws.close();
  }
}

// --- Find Chrome/Chromium -------------------------------------------------

function findChrome() {
  if (process.env.SNATCH_CHROME) {
    if (existsSync(process.env.SNATCH_CHROME)) return process.env.SNATCH_CHROME;
    throw new Error(`SNATCH_CHROME is set to ${process.env.SNATCH_CHROME}, which does not exist`);
  }
  // Browser priority: prefer browsers without built-in content blockers that
  // flag streaming-embed hosts. Brave's Shields can't be disabled via CLI,
  // so Brave is LAST — only picked if nothing cleaner is installed.
  const paths = [
    // macOS — pure Chromium / Chrome / Edge / Arc / Vivaldi / Opera / Thorium
    '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    '/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary',
    '/Applications/Google Chrome Beta.app/Contents/MacOS/Google Chrome Beta',
    '/Applications/Google Chrome Dev.app/Contents/MacOS/Google Chrome Dev',
    '/Applications/Chromium.app/Contents/MacOS/Chromium',
    '/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge',
    '/Applications/Microsoft Edge Beta.app/Contents/MacOS/Microsoft Edge Beta',
    '/Applications/Microsoft Edge Dev.app/Contents/MacOS/Microsoft Edge Dev',
    '/Applications/Arc.app/Contents/MacOS/Arc',
    '/Applications/Vivaldi.app/Contents/MacOS/Vivaldi',
    '/Applications/Opera.app/Contents/MacOS/Opera',
    '/Applications/Thorium.app/Contents/MacOS/Thorium',
    // macOS — Brave last (built-in Shields blocks many streaming-embed hosts)
    '/Applications/Brave Browser.app/Contents/MacOS/Brave Browser',
    '/Applications/Brave Browser Beta.app/Contents/MacOS/Brave Browser Beta',
    '/Applications/Brave Browser Nightly.app/Contents/MacOS/Brave Browser Nightly',
    // Linux
    '/usr/bin/google-chrome',
    '/usr/bin/google-chrome-stable',
    '/usr/bin/chromium',
    '/usr/bin/chromium-browser',
    '/usr/bin/microsoft-edge',
    '/usr/bin/vivaldi',
    '/snap/bin/chromium',
    '/usr/bin/brave-browser',
    '/snap/bin/brave',
  ];
  for (const p of paths) {
    if (existsSync(p)) return p;
  }
  for (const cmd of [
    'google-chrome',
    'google-chrome-stable',
    'chromium',
    'chromium-browser',
    'microsoft-edge',
    'vivaldi',
    'brave-browser',
    'brave',
  ]) {
    try {
      const found = execSync(`which ${cmd}`, { stdio: 'pipe' }).toString().trim();
      if (found) return found;
    } catch {}
  }
  throw new Error(
    'No Chromium-based browser found. Install one of: Chrome, Chromium, Edge, Arc, Vivaldi, Brave. ' +
    'Note: Brave Shields blocks many streaming-embed hosts; prefer Chromium for streaming extraction. ' +
    'Override with SNATCH_CHROME=/path/to/browser'
  );
}

// --- Launch Chrome --------------------------------------------------------

function launchChrome() {
  const chromePath = findChrome();
  debug('Chrome path:', chromePath);

  const args = [
    '--headless=new',
    '--disable-gpu',
    '--no-sandbox',
    '--disable-dev-shm-usage',
    '--disable-web-security',
    '--disable-features=VizDisplayCompositor',
    '--disable-blink-features=AutomationControlled',
    `--user-data-dir=${CHROME_PROFILE}`,
    '--remote-debugging-port=0',
    '--mute-audio',
    // A throwaway profile has nothing to protect: without these, a keychain
    // that is locked, or that asks the user, stops the browser until it answers.
    '--use-mock-keychain',
    '--password-store=basic',
    // Let the auto-play daemon actually start playback — without this,
    // Chrome's autoplay policy rejects video.play() when no user gesture
    // has occurred, so players like cloudnestra never fetch their m3u8.
    '--autoplay-policy=no-user-gesture-required',
    '--window-size=1920,1080',
    '--block-new-web-contents',
    '--disable-popup-blocking=false',
    'about:blank',
  ];

  // Ignore stdout (nothing useful, avoids buffer stalls). Keep stderr piped —
  // we need it to discover the DevTools WS URL.
  const proc = spawn(chromePath, args, {
    stdio: ['ignore', 'ignore', 'pipe'],
    detached: false,
  });

  // On any early rejection, kill the child so we don't orphan the browser.
  const killChild = () => {
    try { proc.kill('SIGKILL'); } catch {}
  };

  return new Promise((resolve, reject) => {
    let stderrBuf = '';
    let resolved = false;

    const timer = setTimeout(() => {
      if (resolved) return;
      resolved = true;
      killChild();
      reject(new Error('Chrome launch timeout'));
    }, 15000);

    const onData = (chunk) => {
      if (resolved) return;
      stderrBuf += chunk.toString();
      const match = stderrBuf.match(/DevTools listening on (ws:\/\/[^\s]+)/);
      if (match) {
        resolved = true;
        clearTimeout(timer);
        // Stop collecting stderr to avoid unbounded growth.
        proc.stderr.removeListener('data', onData);
        proc.stderr.resume(); // let further chunks drain without buffering
        stderrBuf = '';
        resolve({ proc, wsUrl: match[1] });
      }
    };
    proc.stderr.on('data', onData);

    proc.on('error', (e) => {
      if (resolved) return;
      resolved = true;
      clearTimeout(timer);
      killChild();
      reject(e);
    });

    proc.on('exit', (code) => {
      if (resolved) return;
      resolved = true;
      clearTimeout(timer);
      reject(new Error(`Chrome exited before DevTools ready (code ${code})`));
    });
  });
}

// --- URL helpers ----------------------------------------------------------

const isVideoUrl = (u) =>
  /\.(m3u8|mp4|webm|mkv|ts|mpd)(\?|$|&)/i.test(u) ||
  /master\.m3u8|index\.m3u8|playlist\.m3u8|chunklist.*\.m3u8|media.*\.m3u8/i.test(u) ||
  /manifest\.mpd|video.*\.mp4/i.test(u) ||
  /\/hls\/|\/dash\//i.test(u);

// Generic ad/tracker filtering — no hardcoded vendor list to rot over time.
// Signals used: ad-ish URL path segments, ad-ish hostnames, and analytics pixels.

// Ad path segments — works across any CDN. Matches whole segment (bounded by /).
const AD_PATH_RE = /\/(ads?|adv|advert|advertising|advertisement|video[_-]?ads?|vast(ads?)?|preroll|midroll|postroll|sponsor(ed)?|promo|banner|affiliate|popunder|popup|interstitial|tracking|tracker|pixel|beacon|telemetry|impression|conversion|adserver|adcontent)(\/|$)/i;

// Ad-ish hostnames — subdomain literally is "ads", "adserver", etc., OR obvious ad-tech vendors
const AD_HOST_RE = /(^|\.)(ads?|adx|adserver|adservers?|adnetwork|adsystem|adtech|adroll|adnxs|adform|rubicon|pubmatic|openx|criteo|smartadserver|outbrain|taboola|mgid|adskeeper)\.[a-z0-9.-]+\.[a-z]{2,}/i;

// Analytics/privacy pixels — never content
const TRACKER_HOST_RE = /(^|\.)(googletagmanager|googlesyndication|googleadservices|doubleclick|adservice\.google|google-analytics|scorecardresearch|quantserve|hotjar|mixpanel|amplitude|segment\.io|segment\.com|yandex\.ru)(\/|$)|facebook\.com\/tr|bing\.com\/bat/i;

const isJunk = (u) =>
  /test-videos\.co\.uk|blob:|^data:|^about:|^javascript:/i.test(u) ||
  /\.(js|css|png|jpg|jpeg|gif|svg|woff|woff2|ico|json|xml|html)(\?|$)/i.test(u) ||
  AD_PATH_RE.test(u) ||
  AD_HOST_RE.test(u) ||
  TRACKER_HOST_RE.test(u);

// Heuristic: URL looks like a video-embed host page (iframe target), not a direct media file.
const isEmbedPage = (u) =>
  /\/(embed|e|v|watch|player|stream|iframe)(\/|[?#])/i.test(u) ||
  /\/(embed|e|v)-[a-z0-9]+/i.test(u);

const isVideoContentType = (ct) =>
  ct.includes('mpegurl') ||
  ct.includes('video/') ||
  ct.includes('application/dash') ||
  ct.includes('application/x-mpegURL') ||
  ct.includes('application/vnd.apple.mpegurl');

// Looks like a streaming manifest — worth reading the body of.
const isManifestUrl = (u, ct = '') =>
  /\.m3u8(\?|$|&)|\.mpd(\?|$|&)/i.test(u) ||
  /mpegurl|application\/dash/i.test(ct);

// Individual media segments. yt-dlp wants the playlist that lists these, never
// one of these — a segment URL as the "winner" produces a 4-second file.
const isSegmentUrl = (u) =>
  /\/seg-\d+|[/-]chunk[-_]?\d+|\.ts(\?|$|&)|\.m4s(\?|$|&)/i.test(u);

// --- Manifest introspection -----------------------------------------------

// Classify a manifest body. Shared by the passive capture path
// (Network.getResponseBody) and the live-validation path so both agree on
// what "master", "variant" and "DRM" mean.
function classifyManifest(body, contentType = '') {
  const out = { manifest: null, qualities: [], drm: false };
  if (!body) return out;

  if (/<MPD[\s>]/i.test(body) || /application\/dash/i.test(contentType)) {
    out.manifest = 'master';
    out.drm = /<ContentProtection/i.test(body);
    const heights = new Set();
    for (const m of body.matchAll(/\bheight="(\d+)"/gi)) heights.add(parseInt(m[1], 10));
    out.qualities = [...heights].sort((a, b) => b - a).map((h) => `${h}p`);
    return out;
  }

  if (!/#EXTM3U/i.test(body)) return out;
  if (/#EXT-X-STREAM-INF/i.test(body)) {
    out.manifest = 'master';
    const heights = new Set();
    for (const m of body.matchAll(/RESOLUTION=\d+x(\d+)/gi)) heights.add(parseInt(m[1], 10));
    out.qualities = [...heights].sort((a, b) => b - a).map((h) => `${h}p`);
  } else if (/#EXTINF/i.test(body)) {
    out.manifest = 'variant';
  }
  // Plain AES-128 is standard HLS encryption that yt-dlp and ffmpeg handle
  // fine — only real key systems make a download impossible, so don't cry
  // DRM on every encrypted stream.
  out.drm =
    /#EXT-X-KEY:[^\n]*METHOD=SAMPLE-AES/i.test(body) ||
    /com\.apple\.streamingkeydelivery|com\.widevine|com\.microsoft\.playready/i.test(body);
  return out;
}

// --- DOM extraction script ------------------------------------------------

const DOM_EXTRACT_SCRIPT = `(function() {
  const results = [];
  // THEOplayer
  try {
    document.querySelectorAll('.theoplayer-container, .video-js, [class*="theoplayer"]').forEach(el => {
      if (el.player && el.player.source && el.player.source.sources) {
        el.player.source.sources.forEach(s => { if (s.src) results.push(s.src); });
      }
    });
    if (typeof THEOplayer !== 'undefined') {
      document.querySelectorAll('div').forEach(el => {
        try {
          if (el.player && el.player.src) results.push(el.player.src);
        } catch(e) {}
      });
    }
  } catch(e) {}
  // Look for video source URLs in inline scripts (THEOplayer, generic player configs)
  try {
    document.querySelectorAll('script:not([src])').forEach(s => {
      const t = s.textContent || '';
      const m3u8s = t.match(/https?:\\/\\/[^'\"\\s]+\\.m3u8[^'\"\\s]*/g) || [];
      const mpds = t.match(/https?:\\/\\/[^'\"\\s]+\\.mpd[^'\"\\s]*/g) || [];
      const mp4s = t.match(/https?:\\/\\/[^'\"\\s]+\\.mp4[^'\"\\s]*/g) || [];
      [...m3u8s, ...mpds, ...mp4s].forEach(u => {
        if (!/tracking|analytics|pixel/i.test(u)) results.push(u);
      });
    });
  } catch(e) {}
  // JWPlayer
  if (typeof jwplayer !== 'undefined') {
    try {
      const pl = jwplayer().getPlaylist();
      if (pl) pl.forEach(i => {
        if (i.file) results.push(i.file);
        if (i.sources) i.sources.forEach(s => { if (s.file) results.push(s.file); });
      });
    } catch(e) {}
  }
  // Plyr
  if (typeof Plyr !== 'undefined') {
    try {
      document.querySelectorAll('.plyr').forEach(el => {
        if (el.plyr && el.plyr.source && el.plyr.source.sources)
          el.plyr.source.sources.forEach(s => results.push(s.src));
      });
    } catch(e) {}
  }
  // Video.js
  if (typeof videojs !== 'undefined') {
    try {
      document.querySelectorAll('.video-js').forEach(el => {
        const p = videojs(el.id);
        if (p && p.currentSrc()) results.push(p.currentSrc());
      });
    } catch(e) {}
  }
  // Flowplayer
  if (typeof flowplayer !== 'undefined') {
    try {
      const fp = flowplayer();
      if (fp && fp.video && fp.video.src) results.push(fp.video.src);
    } catch(e) {}
  }
  // Clappr
  try {
    document.querySelectorAll('[data-player]').forEach(el => {
      if (el.player && el.player.options && el.player.options.source)
        results.push(el.player.options.source);
    });
  } catch(e) {}
  // hls.js instances
  try {
    document.querySelectorAll('video').forEach(v => {
      if (v.hlsPlayer && v.hlsPlayer.url) results.push(v.hlsPlayer.url);
      if (v._hls && v._hls.url) results.push(v._hls.url);
    });
  } catch(e) {}
  // dash.js
  if (typeof dashjs !== 'undefined') {
    try {
      const p = dashjs.MediaPlayer();
      if (p && p.getSource) results.push(p.getSource());
    } catch(e) {}
  }
  // HTML5 video/audio and source elements
  document.querySelectorAll('video, video source, source, audio, audio source').forEach(el => {
    ['src', 'data-src', 'data-file', 'data-video-src', 'data-stream-url'].forEach(attr => {
      const v = el.getAttribute(attr);
      if (v && !v.startsWith('blob:') && !v.includes('test-videos')) results.push(v);
    });
  });
  // Iframes — capture any with an external http(s) src (filter junk later in host)
  document.querySelectorAll('iframe').forEach(el => {
    const s = el.getAttribute('src') || el.getAttribute('data-src') || el.src;
    if (!s) return;
    if (s.startsWith('about:') || s.startsWith('blob:') || s.startsWith('data:') || s.startsWith('javascript:')) return;
    // Accept protocol-relative, absolute http(s), and root-relative paths
    if (/^https?:\\/\\//i.test(s) || s.startsWith('//') || s.startsWith('/')) {
      results.push('IFRAME:' + s);
    }
  });
  return JSON.stringify(results);
})()`;

// --- Consent / Play click script ------------------------------------------

const CLICK_CONSENT_AND_PLAY_SCRIPT = `(function() {
  const clicked = [];
  // Cookie consent buttons
  const consentSelectors = [
    '[id*="accept" i][id*="cookie" i]',
    '[class*="accept" i][class*="cookie" i]',
    '[id*="consent" i] button',
    '[class*="consent" i] button',
    'button[id*="accept" i]',
    'button[class*="accept" i]',
    '[aria-label*="accept" i]',
    '[aria-label*="agree" i]',
    '.cookie-banner button',
    '.cookie-notice button',
    '#onetrust-accept-btn-handler',
    '.cc-accept',
    '.cc-allow',
    '.gdpr-accept',
  ];
  for (const sel of consentSelectors) {
    try {
      const btn = document.querySelector(sel);
      if (btn && btn.offsetParent !== null) {
        btn.click();
        clicked.push('consent:' + sel);
        break;
      }
    } catch(e) {}
  }
  // Play buttons
  const playSelectors = [
    '.vjs-big-play-button',
    '.ytp-large-play-button',
    '[class*="play-button" i]',
    '[class*="play_button" i]',
    '[aria-label*="play" i]',
    'button[class*="play" i]',
    '.jw-icon-display',
    '.plyr__control--overlaid',
    '.flowplayer .fp-ui',
  ];
  for (const sel of playSelectors) {
    try {
      const btn = document.querySelector(sel);
      if (btn && btn.offsetParent !== null) {
        btn.click();
        clicked.push('play:' + sel);
        break;
      }
    } catch(e) {}
  }
  return JSON.stringify(clicked);
})()`;

// --- Cookie parsing (Netscape format) -------------------------------------

function parseCookiesFile(filePath) {
  if (!filePath || !existsSync(filePath)) return [];
  try {
    return parseNetscapeCookies(readFileSync(filePath, 'utf8'));
  } catch (e) {
    debug('Failed to parse cookies file:', e.message);
    return [];
  }
}

// --- Main extraction ------------------------------------------------------

let chromeProc = null;

async function extract() {
  const videoUrls = new Set();
  // Set when we exhausted the embed chain in-session, so the bash wrapper
  // doesn't re-follow it in a pristine browser that lacks our cookies.
  let internalFollowExhausted = false;

  // Launch Chrome
  const { proc, wsUrl } = await launchChrome();
  chromeProc = proc;

  // Get browser WebSocket endpoint (bounded; Chrome may have launched but
  // hung its DevTools HTTP server)
  const port = new URL(wsUrl).port;
  const res = await fetch(`http://127.0.0.1:${port}/json/version`, {
    signal: AbortSignal.timeout(5000),
  });
  const { webSocketDebuggerUrl } = await res.json();

  // Connect to browser
  const browser = await CDPClient.connect(webSocketDebuggerUrl);

  // Create a new tab
  const { targetId } = await browser.send('Target.createTarget', { url: 'about:blank' });
  const { sessionId } = await browser.send('Target.attachToTarget', { targetId, flatten: true });

  const send = (method, params = {}) => browser.sendToSession(sessionId, method, params);

  // --- Request context ----------------------------------------------------
  // The point of the whole handoff: remember HOW the browser fetched each URL,
  // not just that it did. Referer/Origin belong to the frame that actually
  // issued the request — for a nested embed that is the embed host, NOT the
  // page the user typed. Handing yt-dlp the wrong Referer is the classic
  // "extraction succeeded, download 403s" failure.
  //
  // Declared here, above every handler that uses it, so no event can fire
  // into a temporal dead zone.
  const reqContext = new Map(); // url → ctx
  // Keyed by (sessionId, requestId): requestIds are only unique WITHIN a
  // session, and with OOPIF auto-attach we listen to many sessions at once.
  // Keying on requestId alone silently cross-wires an iframe's response onto
  // the top frame's request.
  const reqById = new Map();
  // requestWillBeSentExtraInfo can arrive before or after requestWillBeSent,
  // so headers that land early wait here for their context.
  const extraInfoPending = new Map();
  // What Chrome sent for each single request: several frames can ask for the
  // same URL, and the headers to replay are those of the request that worked.
  const sentHeaders = new Map(); // idKey → { c, headers }
  const idKey = (sid, requestId) => `${sid ?? 'top'}:${requestId}`;
  // In-flight Network.getResponseBody reads, so scoring can wait for them.
  const pendingBodies = new Set();

  const ctxFor = (u) => {
    let c = reqContext.get(u);
    if (!c) {
      c = {
        url: u,
        referer: '',
        origin: '',
        frameUrl: '',
        documentURL: '',
        referrerPolicy: '',
        sessionId: undefined,
        status: null,
        contentType: '',
        manifestBody: null,
      };
      reqContext.set(u, c);
    }
    return c;
  };

  // Header names are case-insensitive on the wire and CDP passes them through
  // as the sender wrote them, so never index headers directly.
  const header = (headers, name) => {
    if (!headers) return '';
    const key = Object.keys(headers).find((k) => k.toLowerCase() === name);
    return key ? String(headers[key]) : '';
  };

  const originOf = (u) => {
    try {
      return new URL(u).origin;
    } catch {
      return '';
    }
  };

  // The Referer a browser sends for `target` from the document at `from`. Only
  // for a request nobody saw: what Chrome did send always wins, silence
  // included. By default another host gets the origin alone, so the page's own
  // address, and any key in it, stays private.
  const browserReferer = (from, target, policy = '') => {
    let page, dest;
    try {
      page = new URL(from);
      dest = new URL(target);
    } catch {
      return '';
    }
    if (!/^https?:$/.test(page.protocol)) return '';
    page.username = page.password = page.hash = '';
    const origin = page.origin + '/';
    const same = page.origin === dest.origin;
    const downgrade = page.protocol === 'https:' && dest.protocol === 'http:';
    switch (policy) {
      case 'no-referrer': return '';
      case 'unsafe-url': return page.href;
      case 'origin': return origin;
      case 'same-origin': return same ? page.href : '';
      case 'origin-when-cross-origin': return same ? page.href : origin;
      case 'strict-origin': return downgrade ? '' : origin;
      case 'no-referrer-when-downgrade': return downgrade ? '' : page.href;
      default: return same ? page.href : downgrade ? '' : origin;
    }
  };

  // Referer and Origin of a URL we are about to hand over.
  const identityOf = (c, u) => {
    if (c.headersObserved) return { referer: c.referer, origin: c.origin };
    const from = c.documentURL || c.frameUrl || url;
    const referer = c.referer || browserReferer(from, u, c.referrerPolicy);
    return { referer, origin: c.origin || (referer ? originOf(from) : '') };
  };

  // DOM-scraped URLs carry no network context of their own, so remember which
  // frame we scraped them from. Without this, live validation re-fetches them
  // from the TOP page and sends the wrong Referer — turning a perfectly good
  // embed URL into a 403 and demoting it below junk.
  const absorbDomUrls = (list, sid, frameUrl) => {
    for (const raw of list || []) {
      if (!raw || isJunk(raw)) continue;
      if (raw.startsWith('IFRAME:')) {
        videoUrls.add(raw);
        continue;
      }
      // Players routinely emit relative or protocol-relative sources. Resolve
      // them against their own frame, or we hand yt-dlp a path with no host.
      let u = raw;
      if (frameUrl && !/^https?:\/\//i.test(raw)) {
        try { u = new URL(raw, frameUrl).toString(); } catch { u = raw; }
      }
      videoUrls.add(u);
      const c = ctxFor(u);
      if (c.sessionId === undefined && sid !== undefined) c.sessionId = sid;
      if (!c.frameUrl && frameUrl) c.frameUrl = frameUrl;
    }
  };

  // Headers from requestWillBeSentExtraInfo are what Chrome actually put on
  // the wire, after referrer-policy trimming — they beat anything we inferred
  // from documentURL, which is only "the document this load belongs to".
  const applyExtraInfoHeaders = (c, headers, key) => {
    sentHeaders.set(key, { c, headers });
    if (c.servedBy && c.servedBy !== key) return;
    const ref = header(headers, 'referer');
    const org = header(headers, 'origin');
    // Authoritative, including by its silence: if Chrome sent no Referer
    // (Referrer-Policy: no-referrer, rel=noreferrer, …) we must NOT invent
    // one from documentURL. Some CDNs reject a request carrying a Referer
    // they never issued the token for, so a fabricated header turns a working
    // URL into a 403.
    c.referer = ref;
    c.origin = org;
    c.headersObserved = true;
  };

  const recordRequestContext = (u, { headers, documentURL, referrerPolicy, sessionId: sid, requestId }) => {
    if (!u || !/^https?:/i.test(u)) return;
    const c = ctxFor(u);
    // Distinguishes "the browser asked for this" from "we scraped it out of
    // the DOM". Only the latter may be live-validated: re-fetching a request
    // that is merely still in flight can burn a one-shot signed token.
    c.requested = true;
    // First writer wins for the provisional values: the original request is the
    // one the token was signed against. Extra-info may still overwrite them
    // below with the authoritative headers — and once it has, nothing here may
    // fill in what Chrome left out.
    if (!c.headersObserved) {
      if (!c.referer) c.referer = header(headers, 'referer');
      if (!c.origin) c.origin = header(headers, 'origin');
    }
    if (!c.documentURL && documentURL) {
      c.documentURL = documentURL;
      c.referrerPolicy = referrerPolicy || '';
    }
    if (!c.frameUrl && documentURL) c.frameUrl = documentURL;
    if (c.sessionId === undefined && sid !== undefined) c.sessionId = sid;
    if (!requestId) return;
    // A redirect reuses its requestId, so the last hop recorded wins — which
    // is the hop whose URL we actually hand to yt-dlp.
    const key = idKey(sid, requestId);
    reqById.set(key, c);
    const pending = extraInfoPending.get(key);
    if (pending) {
      applyExtraInfoHeaders(c, pending, key);
      extraInfoPending.delete(key);
    }
  };

  // Enable network interception
  await send('Network.enable', NETWORK_ENABLE_PARAMS);
  await send('Page.enable');
  await send('Runtime.enable');

  // --- Ad/tracker blocker (EasyList + EasyPrivacy) -----------------------
  // Full blocklist loaded from @ghostery/adblocker. We intercept every
  // request via Fetch.enable, test against the engine, and fail ad/tracker
  // requests instead of letting them load. Streaming sites pile on pre-roll
  // ads, pop-unders, and analytics that delay or outright block the real
  // player — blocking them upfront often lets the player initialize and
  // emit its signed m3u8.
  let adblockEngine = null;
  try {
    adblockEngine = await FiltersEngine.fromPrebuiltAdsAndTracking(fetch);
    debug('Adblocker engine loaded');
  } catch (e) {
    debug('Adblocker engine load failed:', e.message);
  }

  if (adblockEngine) {
    await send('Fetch.enable', { patterns: [{ urlPattern: '*' }] });
    const setupAdblockForSession = (sid) => {
      browser.sendToSession(sid, 'Fetch.enable', { patterns: [{ urlPattern: '*' }] }).catch(() => {});
    };
    const reply = (method, p, sid) => {
      if (sid) return browser.sendToSession(sid, method, p).catch(() => {});
      return browser.send(method, p).catch(() => {});
    };
    browser.on('Fetch.requestPaused', async (params, sid) => {
      const reqId = params.requestId;
      const reqUrl = params.request?.url || '';
      const resourceType = (params.resourceType || 'other').toLowerCase();
      // Fetch sees every request with the headers it is about to send, so use
      // it as a safety net for URLs whose context we'd otherwise miss. Note
      // Fetch requestIds live in a different namespace from Network ones, so
      // we deliberately don't index this by requestId. Never affects the
      // blocking decision below.
      recordRequestContext(reqUrl, {
        headers: params.request?.headers,
        sessionId: sid,
      });
      // Keep direct media/manifest requests — never block the real video.
      if (resourceType === 'media' ||
          /\.m3u8|\.mpd|mpegurl|master\.m3u8|chunklist/i.test(reqUrl)) {
        reply('Fetch.continueRequest', { requestId: reqId }, sid);
        return;
      }
      try {
        const r = AdblockRequest.fromRawDetails({
          url: reqUrl,
          type: resourceType,
          sourceUrl: url,
        });
        const { match } = adblockEngine.match(r);
        if (match) {
          reply('Fetch.failRequest', { requestId: reqId, errorReason: 'BlockedByClient' }, sid);
          return;
        }
      } catch {}
      reply('Fetch.continueRequest', { requestId: reqId }, sid);
    });
  }

  // Auto-attach to every OOPIF / sub-target in flat mode. Without this,
  // cross-origin iframes (cloudnestra nested inside vsembed, vidcdn nested
  // inside tinyzonetv, etc.) may run as out-of-process frames that don't
  // route Network events to our top session. Flat auto-attach also makes
  // our Page.addScriptToEvaluateOnNewDocument injection propagate to
  // sub-frames, which is what lets the auto-play daemon reach nested
  // players and trigger m3u8 fetches.
  await send('Target.setAutoAttach', {
    autoAttach: true,
    waitForDebuggerOnStart: false,
    flatten: true,
  });
  // When a child target attaches, enable Network/Page/Runtime on it too so
  // its events reach the top event bus. In flat mode all sessions share
  // the same WebSocket so the existing method handlers fire regardless of
  // which session the event came from.
  browser.on('Target.attachedToTarget', async (params) => {
    const childSid = params.sessionId;
    try { await browser.sendToSession(childSid, 'Network.enable', NETWORK_ENABLE_PARAMS); } catch {}
    try { await browser.sendToSession(childSid, 'Runtime.enable', {}); } catch {}
    try { await browser.sendToSession(childSid, 'Page.enable', {}); } catch {}
    try { await browser.sendToSession(childSid, 'Target.setAutoAttach', { autoAttach: true, waitForDebuggerOnStart: false, flatten: true }); } catch {}
    // Same UA + Client Hints override on every child target. Without this
    // each OOPIF requests resources with default headless headers, leaking
    // "HeadlessChrome" in Sec-CH-UA and tripping Cloudflare on nested
    // players (cloudnestra, streamingnow, …).
    try {
      await browser.sendToSession(childSid, 'Network.setUserAgentOverride', {
        userAgent: UA_STRING,
        acceptLanguage: 'en-US,en;q=0.9',
        platform: 'macOS',
        userAgentMetadata: UA_METADATA,
      });
    } catch {}
    if (adblockEngine) {
      try { await browser.sendToSession(childSid, 'Fetch.enable', { patterns: [{ urlPattern: '*' }] }); } catch {}
    }
    // Re-inject stealth + auto-play daemon into every sub-frame, so nested
    // players (cloudnestra, vidcdn, …) also auto-play and emit m3u8.
    try {
      await browser.sendToSession(childSid, 'Page.addScriptToEvaluateOnNewDocument', {
        source: STEALTH_AND_AUTOPLAY_SOURCE,
      });
    } catch {}
    // If the child frame has already committed a document, re-run the
    // daemon manually since addScriptToEvaluateOnNewDocument only takes
    // effect on NEW navigations.
    try {
      await browser.sendToSession(childSid, 'Runtime.evaluate', {
        expression: STEALTH_AND_AUTOPLAY_SOURCE,
        returnByValue: false,
        awaitPromise: false,
      });
    } catch {}
  });

  // Network-layer blocklist — CDP only supports `*` wildcards so we use
  // generic ad/analytics patterns. Keeps ad scripts from triggering popup
  // redirects during headless extraction. Extraction-time filtering handles
  // whatever slips through.
  await send('Network.setBlockedURLs', {
    urls: [
      '*/ads/*',
      '*/adserver/*',
      '*/video_ads/*',
      '*/popunder*',
      '*/popup*',
      '*/tracking/*',
      '*/telemetry/*',
      '*/beacon/*',
      '*googletagmanager*',
      '*googlesyndication*',
      '*googleadservices*',
      '*google-analytics*',
      '*doubleclick*',
      '*facebook.com/tr*',
      '*bing.com/bat*',
      '*hotjar*',
      '*mixpanel*',
    ],
  });

  // Hide headless Chrome signals to bypass bot detection.
  // userAgentMetadata overrides the Sec-CH-UA-* Client Hint headers Chrome
  // sends — without this, headless still leaks "HeadlessChrome" in
  // sec-ch-ua, which Cloudflare Bot Fight Mode flags. Brand list mirrors a
  // real Chrome 131 on macOS.
  await send('Network.setUserAgentOverride', {
    userAgent: UA_STRING,
    acceptLanguage: 'en-US,en;q=0.9',
    platform: 'macOS',
    userAgentMetadata: UA_METADATA,
  });

  // Referer handling moved into the Page.navigate call below — setting a
  // global extra header would leak the parent-page Referer onto every
  // sub-resource request, which trips anti-hotlink logic on some embed
  // hosts (e.g. vidcdn.co returns an interstitial).
  // Runs on every new document — top frame AND every iframe. Anti-bot
  // stealth + an auto-play daemon so nested player iframes (cloudnestra,
  // vidcdn, weneverbeenfree, etc.) fetch their signed m3u8 without
  // requiring user interaction.
  const STEALTH_AND_AUTOPLAY_SOURCE = `
    Object.defineProperty(navigator, 'webdriver', { get: () => undefined });
    Object.defineProperty(navigator, 'plugins', { get: () => [1, 2, 3, 4, 5] });
    Object.defineProperty(navigator, 'languages', { get: () => ['en-US', 'en'] });
    Object.defineProperty(navigator, 'hardwareConcurrency', { get: () => 8 });
    Object.defineProperty(navigator, 'deviceMemory', { get: () => 8 });
    Object.defineProperty(navigator, 'vendor', { get: () => 'Google Inc.' });
    // navigator.userAgentData JS API — read by anti-bot scripts independently
    // of the HTTP Sec-CH-UA-* headers; both must agree to look real.
    try {
      const _brands = [
        { brand: 'Google Chrome', version: '131' },
        { brand: 'Chromium', version: '131' },
        { brand: 'Not_A Brand', version: '24' },
      ];
      const _hv = {
        architecture: 'x86', bitness: '64', brands: _brands,
        fullVersionList: [
          { brand: 'Google Chrome', version: '131.0.6778.86' },
          { brand: 'Chromium', version: '131.0.6778.86' },
          { brand: 'Not_A Brand', version: '24.0.0.0' },
        ],
        mobile: false, model: '', platform: 'macOS', platformVersion: '10.15.7',
        uaFullVersion: '131.0.6778.86', wow64: false,
      };
      Object.defineProperty(navigator, 'userAgentData', {
        get: () => ({
          brands: _brands, mobile: false, platform: 'macOS',
          getHighEntropyValues: () => Promise.resolve(_hv),
          toJSON: () => ({ brands: _brands, mobile: false, platform: 'macOS' }),
        }),
      });
    } catch(e) {}
    // Permissions.query notifications quirk: real Chrome returns 'prompt'
    // when the browser is in default state, headless returns 'denied'.
    try {
      const _origQuery = navigator.permissions && navigator.permissions.query;
      if (_origQuery) {
        navigator.permissions.query = (p) =>
          p && p.name === 'notifications'
            ? Promise.resolve({ state: 'prompt', onchange: null })
            : _origQuery.call(navigator.permissions, p);
      }
    } catch(e) {}
    // WebGL vendor/renderer spoof — many anti-bot fingerprints check this.
    try {
      const _gp = WebGLRenderingContext.prototype.getParameter;
      WebGLRenderingContext.prototype.getParameter = function(p) {
        if (p === 37445) return 'Intel Inc.';
        if (p === 37446) return 'Intel Iris OpenGL Engine';
        return _gp.call(this, p);
      };
    } catch(e) {}
    window.chrome = { runtime: {}, app: { isInstalled: false }, csi: () => {}, loadTimes: () => {} };
    // Some players (cloudnestra, vidsrc, …) gate their start-playback handler
    // behind \`event.isTrusted\` to require a real user click. Synthetic
    // \`element.click()\` fires events with isTrusted=false and is ignored.
    // Force the getter to lie so the auto-play daemon's clicks count.
    try {
      Object.defineProperty(Event.prototype, 'isTrusted', { get: () => true, configurable: true });
    } catch(e) {}
    // Block ad-driven window.open and popups
    window.open = () => null;

    // Auto-play daemon: click any play/consent button and force HTMLVideo
    // elements to play. Runs multiple times at staggered intervals so
    // late-mounted players (JWPlayer, playerjs, dash.js, Plyr…) catch up.
    (function() {
      const PLAY_SEL = [
        '.vjs-big-play-button','.ytp-large-play-button',
        '[class*="play-button" i]','[class*="play_button" i]',
        '[aria-label*="play" i]','button[class*="play" i]',
        '.jw-icon-display','.plyr__control--overlaid','.flowplayer .fp-ui',
        '#pl_but','.play','[id*="player" i] [class*="play"]',
      ];
      const CONSENT_SEL = [
        '[id*="accept" i][id*="cookie" i]',
        'button[id*="accept" i]','button[class*="accept" i]',
        '[aria-label*="accept" i]','[aria-label*="agree" i]',
        '#onetrust-accept-btn-handler','.cc-accept','.cc-allow','.gdpr-accept',
      ];
      function tick() {
        try {
          for (const s of CONSENT_SEL) {
            const b = document.querySelector(s);
            if (b && b.offsetParent !== null) { try { b.click(); } catch(e) {} break; }
          }
          for (const s of PLAY_SEL) {
            const b = document.querySelector(s);
            if (b && b.offsetParent !== null) { try { b.click(); } catch(e) {} }
          }
          document.querySelectorAll('video').forEach(v => {
            try { v.muted = true; const p = v.play(); if (p && p.catch) p.catch(() => {}); } catch(e) {}
          });
        } catch(e) {}
      }
      // Kick on DOMContentLoaded + at multiple delays to catch late-init
      if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', tick, { once: true });
      } else { tick(); }
      [1000, 3000, 6000, 10000, 15000].forEach(ms => setTimeout(tick, ms));
    })();
  `;
  await send('Page.addScriptToEvaluateOnNewDocument', { source: STEALTH_AND_AUTOPLAY_SOURCE });

  // Inject cookies if provided
  if (COOKIES_FILE) {
    const cookies = parseCookiesFile(COOKIES_FILE);
    if (cookies.length > 0) {
      debug(`Injecting ${cookies.length} cookies`);
      for (const cookie of cookies) {
        try {
          await send('Network.setCookie', cookie);
        } catch (e) {
          debug('Failed to set cookie:', cookie.name, e.message);
        }
      }
    }
  }

  // Track video-looking URLs that turned out to be HTML (player/preview pages)
  const htmlPlayerPages = new Set();

  // Track initiator (loader) for every URL — lets us distinguish real player
  // requests (loaded by page-origin scripts) from ad requests (loaded by
  // third-party iframes/scripts).
  const urlInitiators = new Map(); // url → string[] of initiator URLs

  const recordInitiator = (u, init) => {
    if (!u || urlInitiators.has(u)) return;
    const stack = [];
    if (init?.url) stack.push(init.url);
    const frames = init?.stack?.callFrames || [];
    for (const f of frames) if (f.url) stack.push(f.url);
    urlInitiators.set(u, stack);
  };

  // HTTP status of the pages themselves: by frame for our own tab, and by URL for
  // the embeds. An error page has no video, but that is not what went wrong.
  const documentStatus = new Map();

  // Collect video URLs from network
  browser.on('Network.responseReceived', (params, sid) => {
    const u = params.response?.url || '';
    if (params.type === 'Document' && params.response?.status) {
      if (sid === undefined || sid === sessionId) documentStatus.set(params.frameId, params.response.status);
      documentStatus.set(u, params.response.status);
    }
    const ct = header(params.response?.headers, 'content-type') || params.response?.mimeType || '';
    // Record the real HTTP outcome even for URLs we go on to reject. A 403
    // seen here is precisely what must never be handed to yt-dlp, and it is
    // ground truth — no re-fetch can beat it.
    const key = idKey(sid, params.requestId);
    const byId = reqById.get(key);
    if (byId) {
      const st = params.response?.status ?? null;
      // The same URL can be fetched by several frames. If ANY fetch
      // succeeded, the URL works — never let a later refusal (a second frame
      // with a different Referer) overwrite a success and bury a good URL.
      if (byId.status == null || (byId.status >= 400 && st != null && st < 400)) {
        byId.status = st;
        byId.contentType = ct;
        if (st != null && st < 400) {
          byId.servedBy = key;
          const sent = sentHeaders.get(key);
          if (sent?.c === byId) applyExtraInfoHeaders(byId, sent.headers, key);
        }
      }
      if (byId.sessionId === undefined) byId.sessionId = sid;
    }
    if (isJunk(u)) return;
    // Skip HTML responses even if URL looks like a video (e.g. preview pages)
    if (/text\/html/i.test(ct)) {
      debug('Skipping HTML response:', u);
      // Remove if requestWillBeSent already added it
      if (videoUrls.has(u)) {
        videoUrls.delete(u);
        debug('Removed fake video URL (HTML):', u);
      }
      // Track as potential player page to follow later. Either the URL shape
      // looks video-ish, or the path looks like a video-embed host
      // (/embed/..., /e/..., /player/...).
      if (isVideoUrl(u) || isEmbedPage(u)) htmlPlayerPages.add(u);
      return;
    }
    if (isVideoUrl(u) || isVideoContentType(ct)) {
      debug('Network response:', u);
      videoUrls.add(u);
    }
  });

  browser.on('Network.requestWillBeSent', (params, sid) => {
    const u = params.request?.url || '';
    recordInitiator(u, params.initiator);
    recordRequestContext(u, {
      headers: params.request?.headers,
      documentURL: params.documentURL,
      referrerPolicy: params.request?.referrerPolicy,
      sessionId: sid,
      requestId: params.requestId,
    });
    if (!isJunk(u) && isVideoUrl(u)) {
      debug('Network request:', u);
      videoUrls.add(u);
    }
  });

  // Read manifest bodies the moment they finish. CDP evicts response bodies
  // aggressively, so this cannot wait until scoring time. It gives us
  // master-vs-variant and the quality list for free, from the exact bytes the
  // player received — no extra request, no risk of burning a one-shot token.
  // Authoritative request headers. May arrive before or after the matching
  // requestWillBeSent, so park them when the context isn't registered yet.
  browser.on('Network.requestWillBeSentExtraInfo', (params, sid) => {
    const key = idKey(sid, params.requestId);
    const c = reqById.get(key);
    if (c) applyExtraInfoHeaders(c, params.headers, key);
    else extraInfoPending.set(key, params.headers);
  });

  browser.on('Network.loadingFinished', (params, sid) => {
    const c = reqById.get(idKey(sid, params.requestId));
    if (!c || c.manifestBody !== null) return;
    if (!isManifestUrl(c.url, c.contentType)) return;
    // CDP dispatch does not await handlers, so a body that lands moments
    // before scoring would otherwise be missed entirely — costing us the
    // master/variant and DRM signals. Track the read so scoring can wait.
    const p = readManifestBody(c, params.requestId, sid);
    pendingBodies.add(p);
    p.finally(() => pendingBodies.delete(p));
  });

  async function readManifestBody(c, requestId, sid) {
    try {
      const r = await browser.sendToSession(
        c.sessionId ?? sid ?? sessionId,
        'Network.getResponseBody',
        { requestId },
        5000
      );
      c.manifestBody = r.base64Encoded
        ? Buffer.from(r.body, 'base64').toString('utf8')
        : r.body || '';
      debug('Captured manifest body:', c.url.slice(0, 100), `(${c.manifestBody.length}b)`);
    } catch (e) {
      debug('getResponseBody failed:', e.message);
    }
  }


  // Track page load
  let pageLoaded = false;
  const loadPromise = new Promise((resolve) => {
    browser.on('Page.loadEventFired', () => {
      debug('Page load event fired');
      pageLoaded = true;
      resolve();
    });
    // Fallback timeout in case loadEventFired never fires
    setTimeout(() => {
      if (!pageLoaded) debug('Page load timeout, proceeding anyway');
      resolve();
    }, TIMEOUT);
  });

  // Navigate to URL
  let navigationError = '';
  let mainFrame;
  let navigationTimeout = '';
  // As a browser would: the origin alone when the parent page is on another host.
  const referrer = REFERER ? browserReferer(REFERER, url) : '';
  const failedNavigation = (nav) =>
    nav?.errorText && !/ERR_ABORTED|ERR_BLOCKED_BY_CLIENT/.test(nav.errorText) ? nav.errorText : '';
  debug('Navigating to:', url, referrer ? `(referrer: ${referrer})` : '');
  try {
    // Pass referrer ONLY on the top-level navigation. Chrome/Chromium will
    // then let the document manage Referer for its own sub-resources
    // (which become same-origin vidcdn.co → vidcdn.co, as a real browser
    // would do when the iframe was loaded from its parent page).
    const navParams = { url };
    if (referrer) navParams.referrer = referrer;
    const nav = await send('Page.navigate', navParams);
    // Chrome reports a page it couldn't open here, not as a CDP error. Going on
    // would only search its error page and conclude there is no video.
    // ERR_ABORTED is a navigation that became a download or a 204, and
    // ERR_BLOCKED_BY_CLIENT is told apart below.
    navigationError = failedNavigation(nav);
    mainFrame = nav?.frameId;
  } catch (e) {
    // Refused: there is no page to search. A slow server only times the command
    // out, and its page may still come.
    if (/^CDP timeout/.test(e.message)) navigationTimeout = e.message;
    else navigationError = e.message;
  }
  if (navigationError) throw new Error(`the page could not be opened (${navigationError})`);

  // Wait for page load event (or timeout)
  await loadPromise;
  if (navigationTimeout && documentStatus.size === 0) {
    throw new Error(`the page could not be opened (${navigationTimeout})`);
  }

  // Grace period for dynamic content after load
  await new Promise((r) => setTimeout(r, 2000));

  // Detect Brave Shields hard-block (ERR_BLOCKED_BY_CLIENT) — its built-in
  // adblock flags many streaming-embed hosts and CLI flags can't disable it.
  // Surface a clear error so the user installs a non-Brave Chromium.
  try {
    const blocked = await browser.evaluate(
      sessionId,
      `(document.getElementById('main-frame-error') && /ERR_BLOCKED_BY_CLIENT|bloqu[eé]|blocked/i.test(document.body.innerText || '')) ? document.title + '||' + (document.body.innerText||'').slice(0,200) : ''`
    );
    if (blocked) {
      console.error(
        'BRAVE_SHIELDS_BLOCK: Brave Shields is blocking this embed host. Install Chromium and retry: brew install --cask chromium'
      );
      throw new Error('Brave Shields blocked embed host — install Chromium');
    }
  } catch (e) {
    if (e.message?.includes('Brave Shields')) throw e;
  }

  // Extract from DOM and player APIs BEFORE clicking (in case click navigates away)
  try {
    const earlyResult = await browser.evaluate(sessionId, DOM_EXTRACT_SCRIPT);
    const earlyUrls = JSON.parse(earlyResult || '[]');
    debug('Early DOM extracted:', earlyUrls.length, 'URLs');
    absorbDomUrls(earlyUrls, sessionId, url);
  } catch (e) {
    debug('Early DOM extraction error:', e.message);
  }

  // Click consent banners and play buttons to trigger video loading
  try {
    // Remember current URL to detect unwanted navigation
    const beforeUrl = await browser.evaluate(sessionId, 'window.location.href');
    const clickResult = await browser.evaluate(sessionId, CLICK_CONSENT_AND_PLAY_SCRIPT);
    const clicked = JSON.parse(clickResult || '[]');
    if (clicked.length > 0) {
      debug('Clicked:', clicked);
      // Wait for video to start loading after click
      await new Promise((r) => setTimeout(r, 3000));
      // Check if click caused unwanted navigation
      try {
        const afterUrl = await browser.evaluate(sessionId, 'window.location.href');
        if (afterUrl !== beforeUrl) {
          debug('Click caused navigation to:', afterUrl, '- navigating back');
          navigationError = failedNavigation(await send('Page.navigate', { url: beforeUrl }));
          await new Promise((r) => setTimeout(r, 2000));
        }
      } catch (e) {
        debug('Navigation check error:', e.message);
      }
    }
  } catch (e) {
    debug('Click script error:', e.message);
  }

  // Extract from DOM and player APIs
  try {
    const domResult = await browser.evaluate(sessionId, DOM_EXTRACT_SCRIPT);
    const extracted = JSON.parse(domResult || '[]');
    debug('DOM extracted:', extracted.length, 'URLs');
    absorbDomUrls(extracted, sessionId, url);
  } catch (e) {
    console.error('DOM_EXTRACT_ERROR:' + e.message);
  }

  // A URL is "high-confidence real" if it has cryptographic signing or classic
  // streaming-manifest shape. Unsigned random mp4s from unknown CDNs don't count
  // — those are usually ad decoys firing while the real player is still idle.
  const isHighConfidence = (u) =>
    !u.startsWith('IFRAME:') &&
    (/[?&](token|signature|hmac|expires|exp|acl|sig|sign|policy|hdnts|hdntl)=/i.test(u) ||
      /~hmac=|~st=|~exp=/i.test(u) ||
      /\.m3u8(\?|$|&)/i.test(u) ||
      /\.mpd(\?|$|&)/i.test(u) ||
      /\/(slice|chunklist|manifest|playlist|hls2?|dash)\//i.test(u));

  const hasHighConfidence = () => [...videoUrls].some(isHighConfidence);

  // Parent-page eTLD+1 — used to decide whether an iframe is "external"
  // (i.e. likely an embed host to follow) or just same-site structure.
  const pageHostForMatch = (() => { try { return new URL(url).hostname; } catch { return ''; } })();
  const pageDomainForMatch = (pageHostForMatch || '').split('.').slice(-2).join('.');
  // Known non-video iframe hosts (social/comment widgets). Presence of these
  // does NOT mean the real embed has loaded.
  const SOCIAL_IFRAME_RE = /(^|\.)(disqus|facebook|fb|twitter|x|platform\.twitter|widgets|linkedin|reddit|pinterest|vk|youtube\.com|youtu\.be|vimeo\.com|dailymotion\.com)\.[a-z.]{2,}/i;
  const hasExternalIframe = () =>
    [...videoUrls].some((u) => {
      if (!u.startsWith('IFRAME:')) return false;
      const raw = u.slice('IFRAME:'.length);
      if (SOCIAL_IFRAME_RE.test(raw)) return false;
      try {
        const h = new URL(raw, `https://${pageHostForMatch}`).hostname;
        const d = h.split('.').slice(-2).join('.');
        return !!d && d !== pageDomainForMatch;
      } catch { return false; }
    });

  // Try clicking server/source selection buttons that trigger video loading.
  // Streaming sites often require a server click before the real player URL is
  // issued. We also click if what we have so far looks like ad decoys (no
  // signed tokens, no m3u8/mpd, no streaming path).
  if (
    videoUrls.size === 0 ||
    [...videoUrls].every((u) => u.startsWith('IFRAME:')) ||
    !hasHighConfidence()
  ) {
    debug('Enumerating server candidates...');
    try {
      // Enumerate all plausible server switches on the page. Each candidate
      // is either a global-function call (`type: 'fn'`) or a DOM element
      // click (`type: 'sel'` — we tag the element so we can re-find it).
      const enumResult = await browser.evaluate(
        sessionId,
        `(function() {
          const cands = [];
          const seen = new Set();

          // Well-known player-loader functions
          const loaderFns = [
            'startPlayer','playVideo','loadVideo','selectServer','switchServer',
            'load_film_iframe','load_movie_iframe','load_episode_iframe',
            'loadIframe','loadStream','loadSource','loadServer',
          ];
          for (const fn of loaderFns) {
            if (typeof window[fn] !== 'function') continue;
            // Sniff every onclick calling this fn to enumerate args
            const anchors = document.querySelectorAll('[onclick*="' + fn + '("]');
            for (const a of anchors) {
              const m = (a.getAttribute('onclick') || '').match(
                new RegExp(fn + '\\\\((?:["\\'])([^"\\']+)(?:["\\'])')
              );
              const label = (a.textContent || '').trim().slice(0, 30);
              const cls = (a.className || '').toString().toLowerCase();
              if (/trailer|preview|teaser/i.test(label + ' ' + cls)) continue;
              if (m) {
                const key = fn + ':' + m[1];
                if (!seen.has(key)) { seen.add(key); cands.push({type:'fn', fn, arg: m[1], label}); }
              }
            }
            // Fallback: bare fn call if no sniffable anchor
            if (![...seen].some((k) => k.startsWith(fn + ':')) && anchors.length === 0) {
              cands.push({type:'fn', fn, arg: null, label: fn + '()'});
            }
          }

          // Structural server anchors
          const structuralSel =
            '[data-server],[data-value*="server"],[class*="server"] li,' +
            '[data-box*="serv"] ~ * li,.player_nav a[href^="#tab"],' +
            '.idTabs a,[id^="Nav_"][href^="#"],[class*="server-item"],' +
            '[class*="serverItem"],[class*="srv"],[data-id*="server"]';
          // Collect structural candidates with a "selected" flag so we can
          // prioritize the default server (e.g. lookmovie ships with
          // #Nav_Easycloud.selected — the page expects that one to be
          // loaded first; clicking other servers before it disrupts the
          // expected iframe-chain).
          const structCands = [];
          let idx = 0;
          for (const el of document.querySelectorAll(structuralSel)) {
            if (el.offsetParent === null) continue;
            const label = (el.textContent || '').trim().toLowerCase();
            const cls = (el.className || '').toString().toLowerCase();
            if (/trailer|preview|teaser/.test(label + ' ' + cls)) continue;
            el.setAttribute('data-snatch-idx', String(idx));
            const selected = /\\bselected\\b|\\bactive\\b/i.test(cls) || el.getAttribute('aria-selected') === 'true';
            structCands.push({type:'sel', sel:'[data-snatch-idx="' + idx + '"]', label: label.slice(0,30), selected});
            idx++;
          }
          // Selected-first: move any .selected/.active server to the very
          // front of the candidate list, before fn-type loaders.
          const selected = structCands.filter(c => c.selected);
          const others = structCands.filter(c => !c.selected);
          const finalCands = [...selected, ...cands, ...others];
          return JSON.stringify(finalCands);
        })()`
      );
      const candidates = JSON.parse(enumResult || '[]');
      debug('Server candidates:', candidates.length);

      // Baseline: iframes present before any server click. Anything beyond
      // this set is "produced by a click" — if a click yields a fresh
      // external iframe in default mode, we trust it and stop clicking so
      // subsequent clicks don't overwrite its iframe src.
      const baselineIframes = new Set(
        [...videoUrls].filter((u) => u.startsWith('IFRAME:'))
      );
      const hasFreshExternalIframe = () =>
        [...videoUrls].some((u) => {
          if (!u.startsWith('IFRAME:') || baselineIframes.has(u)) return false;
          const raw = u.slice('IFRAME:'.length);
          if (SOCIAL_IFRAME_RE.test(raw)) return false;
          try {
            const h = new URL(raw, `https://${pageHostForMatch}`).hostname;
            const d = h.split('.').slice(-2).join('.');
            return !!d && d !== pageDomainForMatch;
          } catch { return false; }
        });

      // Click candidates one at a time with a long polling window so the
      // first-clicked embed has time to emit its signed m3u8/mpd request.
      // Default mode stops on the first high-confidence URL OR as soon as
      // a fresh external iframe appears (trust the default/selected
      // server's iframe chain to complete; further clicks overwrite it).
      // ALL_SERVERS keeps going so the user sees every fallback.
      const MAX_SERVERS = Math.min(candidates.length, 5);
      for (let i = 0; i < MAX_SERVERS; i++) {
        if (!ALL_SERVERS && (hasHighConfidence() || hasFreshExternalIframe())) break;
        const c = candidates[i];
        const clickExpr =
          c.type === 'fn'
            ? `try { window[${JSON.stringify(c.fn)}](${c.arg !== null ? JSON.stringify(c.arg) : ''}); 'ok' } catch(e) { 'err:' + e.message }`
            : `(function(){ const el = document.querySelector(${JSON.stringify(c.sel)}); if (!el) return 'missing'; try { el.click(); return 'ok'; } catch(e) { return 'err:'+e.message; } })()`;
        try {
          const outcome = await browser.evaluate(sessionId, clickExpr);
          debug(`Tried server "${c.label}" (${c.type}) →`, outcome);
        } catch (e) {
          debug('Server click threw:', e.message);
          continue;
        }
        // Wait for the server to load its iframe / fire its requests —
        // polling for a high-confidence URL. Streaming sites typically need
        // 3-10 s for the embed to initialize and emit m3u8/mpd requests;
        // we poll every 500 ms and break as soon as a signed streaming URL
        // shows up, so we don't stomp on it with the next server click.
        // Inner wait: with ALL_SERVERS, wait the full window so each
        // server has time to emit its own signed m3u8. In default mode,
        // break early on the first high-confidence hit. We never break
        // on iframe-appearance alone — streaming embeds load in two
        // phases (iframe DOM swap → player init → signed m3u8) and we
        // want the m3u8 on the top-level Network listener.
        for (let w = 0; w < 16; w++) {
          await new Promise((r) => setTimeout(r, 500));
          if (!ALL_SERVERS && hasHighConfidence()) break;
        }
        try {
          const domResult = await browser.evaluate(sessionId, DOM_EXTRACT_SCRIPT);
          const extracted = JSON.parse(domResult || '[]');
          absorbDomUrls(extracted, sessionId, url);
        } catch (e) {
          debug('Post-click DOM extract error:', e.message);
        }
      }

      // After server clicks, if we have a fresh external iframe but no
      // signed URL yet, wait long enough for the nested embed chain
      // (iframe → player init → signed m3u8) to finish. Without this
      // extra window, sites like lookmovie → vsembed → cloudnestra → final
      // player don't get time to emit the m3u8 to our top Network
      // listener (which flat-mode OOPIF attachment routes through).
      if (!hasHighConfidence() && hasFreshExternalIframe()) {
        debug('Fresh embed iframe present, waiting for nested player to emit m3u8...');
        for (let w = 0; w < 40; w++) {
          await new Promise((r) => setTimeout(r, 500));
          if (hasHighConfidence()) break;
        }
      }
    } catch (e) {
      debug('Server enumeration error:', e.message);
    }
  }

  // If nothing found yet, poll with shorter intervals
  if (videoUrls.size === 0) {
    debug('No URLs found yet, polling...');
    for (let i = 0; i < 6; i++) {
      await new Promise((r) => setTimeout(r, 1500));

      // Check network captures
      if (videoUrls.size > 0) {
        debug('Network captured URLs on poll attempt', i + 1);
        break;
      }

      // Retry DOM extraction
      try {
        const retryResult = await browser.evaluate(sessionId, DOM_EXTRACT_SCRIPT);
        const retryUrls = JSON.parse(retryResult || '[]');
        absorbDomUrls(retryUrls, sessionId, url);
        if (videoUrls.size > 0) {
          debug('Found URLs on poll attempt', i + 1);
          break;
        }
      } catch {}
    }
  }

  // Check if we only have iframes but no real video URLs
  const realVideoUrls = [...videoUrls].filter((u) => !u.startsWith('IFRAME:'));
  // Build a ranked list of plausible follow targets: HTML player pages
  // captured by the network handler, plus any external DOM iframe we picked
  // up. Without the DOM-iframe fallback we miss server-injected embeds
  // that haven't emitted an HTML response yet at decision time. Ranking
  // pushes external embed paths (cloudnestra/rcp, /embed/, /player/) to
  // the front and demotes same-origin / mainstream-platform / parent-page
  // self-references.
  const scoreFollowCandidate = (u) => {
    let s = 60;
    let host = '';
    try { host = new URL(u, url).hostname; } catch {}
    const etld = (h) => (h || '').split('.').slice(-2).join('.');
    if (host && pageDomainForMatch && etld(host) === pageDomainForMatch) s -= 50;
    if (/(^|\.)(youtube|youtu\.be|vimeo|dailymotion|twitch|tiktok|instagram)\./i.test(host)) s -= 80;
    if (/\/(rcp|prorcp)\//i.test(u)) s += 40;
    if (/\/(embed|e|v|watch|player|stream|iframe)(\/|[?#]|$)/i.test(u)) s += 20;
    return s;
  };
  const followTargets = (() => {
    const seen = new Set();
    const items = [];
    for (const u of htmlPlayerPages) {
      if (seen.has(u)) continue;
      seen.add(u);
      items.push({ url: u, score: scoreFollowCandidate(u) + 10 });
    }
    for (const u of videoUrls) {
      if (!u.startsWith('IFRAME:')) continue;
      const raw = u.slice('IFRAME:'.length);
      if (SOCIAL_IFRAME_RE.test(raw)) continue;
      let resolved;
      try { resolved = new URL(raw, url).toString(); } catch { resolved = raw; }
      if (seen.has(resolved)) continue;
      seen.add(resolved);
      items.push({ url: resolved, score: scoreFollowCandidate(resolved) });
    }
    return items.sort((a, b) => b.score - a.score).map((i) => i.url);
  })();
  if (realVideoUrls.length === 0 && followTargets.length > 0) {
    // Follow the iframe chain INTERNALLY in this same Chrome instance — do
    // NOT spawn a fresh Chrome per hop. Many embed hosts (cloudnestra,
    // streamingnow, …) bind their signed token URLs to the cookies/session
    // set during the parent navigation, and refuse iframe loads from a
    // pristine browser profile. Reusing the existing browser keeps every
    // cookie set during depth N available when we follow the embed at
    // depth N+1.
    // Inject embed iframes directly into the parent page's document — the
    // page is already loaded in the existing session with its real origin
    // and any cookies it set. Nested players (cloudnestra, vidsrc, …) then
    // see the parent-page origin in their referer / CSP frame-ancestors /
    // Sec-Fetch-Site checks, mirroring what a real browser does. A fresh
    // tab or data: wrapper loses that referrer chain and gets refused.
    const MAX_INTERNAL_DEPTH = 4;
    const visited = new Set();
    let currentPlayerUrl = followTargets[0];
    let internalDepth = 0;

    debug('No video found, following player page:', currentPlayerUrl);

    while (
      internalDepth < MAX_INTERNAL_DEPTH &&
      !hasHighConfidence() &&
      currentPlayerUrl &&
      !visited.has(currentPlayerUrl)
    ) {
      visited.add(currentPlayerUrl);
      debug(`Internal follow depth ${internalDepth}:`, currentPlayerUrl);

      // Snapshot iframes BEFORE this nav so we can detect ones produced by
      // it — that's how we choose the next hop in the chain.
      const baselineIframes = new Set(
        [...videoUrls].filter((u) => u.startsWith('IFRAME:'))
      );

      // Inject (or replace) a full-page iframe in the parent document. This
      // gives the embed a real same-origin parent (the page we're already
      // on), so referer / CSP frame-ancestors / Sec-Fetch checks all see
      // the legitimate site as the embedder.
      const injectExpr = `(function(){
        try {
          var existing = document.getElementById('__snatch_follow_iframe__');
          if (existing) existing.parentNode.removeChild(existing);
          var f = document.createElement('iframe');
          f.id = '__snatch_follow_iframe__';
          f.src = ${JSON.stringify(currentPlayerUrl)};
          f.referrerPolicy = 'origin';
          f.allow = 'autoplay; fullscreen; encrypted-media';
          f.style.cssText = 'position:fixed;top:0;left:0;width:100vw;height:100vh;border:0;z-index:2147483647;background:#000';
          document.body.appendChild(f);
          return 'ok';
        } catch (e) { return 'err:' + e.message; }
      })()`;
      try {
        const r = await browser.evaluate(sessionId, injectExpr);
        debug('Inject iframe result:', r);
      } catch (e) {
        debug('Inject iframe failed:', e.message);
        break;
      }

      // No Page.loadEventFired here — the parent page is already loaded;
      // we're waiting for the injected iframe's chain to settle. Just give
      // it a moment, then poll.
      await new Promise((r) => setTimeout(r, 500));

      // Long polling window — embed chain (player page → nested iframe →
      // signed m3u8) needs time. Flat-mode auto-attach routes child OOPIF
      // network events to our top handlers, so any m3u8 fetched by the
      // nested chain populates videoUrls regardless of which frame fired
      // it.
      // Enumerate every iframe OOPIF in the browser and (a) probe its DOM
      // for video URLs, (b) record its own URL as a follow candidate. The
      // top session's querySelectorAll can't reach into cross-origin iframes,
      // so we query each child target directly. Auto-attach guarantees
      // these targets exist by the time we get here; we just need to
      // walk them.
      const probeAllIframeTargets = async () => {
        let tgs;
        try { tgs = await browser.send('Target.getTargets', {}); } catch { return; }
        for (const ti of (tgs.targetInfos || [])) {
          if (ti.type !== 'iframe') continue;
          if (!ti.url || !ti.url.startsWith('http')) continue;
          // Surface this iframe as a follow candidate so the next-hop
          // selector can rank it. Skip parent self-references.
          videoUrls.add('IFRAME:' + ti.url);
          // DOM-probe the iframe for video URLs / nested iframes.
          try {
            const a = await browser.send('Target.attachToTarget', { targetId: ti.targetId, flatten: true });
            const csid = a.sessionId;
            const value = await browser.evaluate(csid, DOM_EXTRACT_SCRIPT);
            const extracted = JSON.parse(value || '[]');
            // ti.url is this iframe's own document: the frame these URLs
            // belong to, and the Referer their CDN expects.
            absorbDomUrls(extracted, csid, ti.url);
          } catch {}
        }
      };
      for (let poll = 0; poll < 20; poll++) {
        await new Promise((r) => setTimeout(r, 1000));
        if (hasHighConfidence()) break;
        await probeAllIframeTargets();
        if (hasHighConfidence()) break;
      }

      if (hasHighConfidence()) break;

      // Pick next iframe to follow — score candidates so we always go for
      // the highest-confidence embed (cloudnestra/rcp, /embed/, …) before
      // filler frames. Skip social widgets, the parent page itself, and
      // anything we've already visited.
      const nextHopUrl = (() => {
        let parentEtld = '';
        try { parentEtld = new URL(currentPlayerUrl).hostname.split('.').slice(-2).join('.'); } catch {}
        const ranked = [];
        const seen = new Set();
        const consider = (raw, freshBoost) => {
          if (!raw || SOCIAL_IFRAME_RE.test(raw)) return;
          let resolved;
          try { resolved = new URL(raw, currentPlayerUrl).toString(); } catch { resolved = raw; }
          if (seen.has(resolved) || visited.has(resolved)) return;
          seen.add(resolved);
          let host = '';
          try { host = new URL(resolved).hostname; } catch {}
          // Skip parent self-references — following the same page in a loop
          // never resolves to a deeper player.
          if (host && parentEtld && host.split('.').slice(-2).join('.') === parentEtld) return;
          ranked.push({ url: resolved, score: scoreFollowCandidate(resolved) + freshBoost });
        };
        for (const u of videoUrls) {
          if (!u.startsWith('IFRAME:')) continue;
          const raw = u.slice('IFRAME:'.length);
          consider(raw, baselineIframes.has(u) ? 0 : 15);
        }
        ranked.sort((a, b) => b.score - a.score);
        return ranked[0] ? ranked[0].url : null;
      })();

      if (!nextHopUrl) break;
      currentPlayerUrl = nextHopUrl;
      internalDepth++;
    }

    // NOTE: the injected iframe is deliberately NOT removed here. Live
    // validation below re-fetches candidates from the session of the frame
    // that requested them, and tearing the iframe down now would kill those
    // sessions — turning every nested-embed URL into "unverified". It is
    // removed just before teardown instead.

    // Tell the bash wrapper not to spawn a new Chrome to follow our top
    // IFRAME: result. We just exhausted that chain in this session — re-doing
    // it in a pristine browser would lose the cookies that the embed token
    // is bound to, and would just fail again.
    internalFollowExhausted = true;
    const embedStatus = [...visited].map((u) => documentStatus.get(u)).find((status) => status >= 400);
    if (embedStatus) console.error(`EXTRACT_ERROR:the embedded player answered HTTP ${embedStatus}`);
    console.error('INTERNAL_FOLLOW_EXHAUSTED');
  }

  // If we still have nothing, probe for a visible interactive captcha so the
  // shell wrapper can give the user a helpful message. Only emit the signal
  // when no URLs were extracted and the captcha is actually interactive
  // (visible element with an input, iframe, or image) — checking for "captcha"
  // in a class/id is otherwise a common false positive.
  if (videoUrls.size === 0) {
    try {
      const hasInteractiveCaptcha = await browser.evaluate(
        sessionId,
        `(function(){
          const els = document.querySelectorAll('#player-captcha,[id*="captcha" i],.g-recaptcha,.h-captcha,[class*="captcha" i]');
          for (const el of els) {
            if (el.offsetParent === null) continue;
            if (el.querySelector('input,iframe,textarea,img[src*="captcha" i]')) return true;
          }
          return false;
        })()`
      );
      if (hasInteractiveCaptcha) {
        console.error('CAPTCHA_REQUIRED: site requires captcha, export cookies from a browser session where captcha was solved and pass with -c');
      }
    } catch {}
  }

  // --- Build the extraction plan ------------------------------------------
  // Everything from here on needs a LIVE browser session (manifest bodies,
  // live validation, cookie export), so teardown moved to the very end.

  // Let any manifest body still being read land before we classify anything.
  if (pendingBodies.size > 0) {
    debug(`Waiting for ${pendingBodies.size} manifest body read(s)`);
    await Promise.race([
      Promise.allSettled([...pendingBodies]),
      new Promise((r) => setTimeout(r, 3000)),
    ]);
  }

  // A URL containing a newline would print as two stdout lines while staying
  // one plan candidate, desynchronising every index the shell computes.
  const results = [...videoUrls].filter((u) => u && !/[\r\n]/.test(u));
  // An outage or a refusal is not a page without a video.
  const pageStatus = documentStatus.get(mainFrame) ?? documentStatus.get(url);
  const pageError = navigationError
    ? `the page could not be opened (${navigationError})`
    : pageStatus >= 400 ? `the page answered HTTP ${pageStatus}` : '';
  if (results.length === 0) throw new Error(pageError || 'NO_VIDEO_URL_FOUND');
  if (pageError && results.every((u) => u.startsWith('IFRAME:'))) console.error('EXTRACT_ERROR:' + pageError);

  // Page-origin registrable domain (eTLD+1 approximation, good enough for scoring).
  const pageHost = (() => {
    try { return new URL(url).hostname; } catch { return ''; }
  })();
  const etld1 = (h) => {
    const parts = (h || '').split('.');
    return parts.slice(-2).join('.');
  };
  const pageDomain = etld1(pageHost);

  const formatOf = (u, ct = '') => {
    const probe = u + ' ' + ct;
    if (/\.m3u8(\?|$|&)|mpegurl/i.test(probe)) return 'hls';
    if (/\.mpd(\?|$|&)|application\/dash/i.test(probe)) return 'dash';
    if (/\.mp4(\?|$|&)|video\/mp4/i.test(probe)) return 'mp4';
    return 'other';
  };

  // Fold everything we learned about each URL into one candidate record.
  // `url` keeps the raw `IFRAME:` prefix so JSON indices line up exactly with
  // the lines we print on stdout — that's what lets download.sh keep its
  // existing line-based logic and just ask us for args by index.
  const candidates = results.map((raw) => {
    const isIframe = raw.startsWith('IFRAME:');
    const ctx = (!isIframe && reqContext.get(raw)) || {};
    const cls = classifyManifest(ctx.manifestBody, ctx.contentType || '');
    const status = ctx.status ?? null;
    const { referer, origin } = isIframe ? { referer: '', origin: '' } : identityOf(ctx, raw);
    return {
      url: raw,
      kind: isIframe ? 'iframe' : 'video',
      format: isIframe ? 'other' : formatOf(raw, ctx.contentType || ''),
      manifest: cls.manifest,
      qualities: cls.qualities,
      drm: cls.drm,
      referer,
      origin,
      frame_url: ctx.frameUrl || '',
      http_status: status,
      content_type: ctx.contentType || '',
      verified: status == null ? 'unverified' : status >= 400 ? 'failed' : 'ok',
      // Internal only — stripped before the JSON is written.
      _sessionId: ctx.sessionId,
      _manifestBody: ctx.manifestBody || null,
      _requested: !!ctx.requested,
    };
  });

  // Score by format + auth-token presence + streaming-path signals + initiator.
  // Signed/tokenized stream URLs from page-origin-initiated requests are almost
  // always the real video; unsigned .mp4 loaded by third-party scripts = ad decoy.
  const scoreVideo = (c) => {
    const u = c.url;
    let s = 0;
    if (/\.m3u8(\?|$|&)|mpegurl/i.test(u)) s += 100;
    else if (/\.mpd(\?|$|&)|dash/i.test(u)) s += 80;
    else if (/\.mp4(\?|$|&)/i.test(u)) s += 40;
    else s += 10;
    if (/[?&](token|signature|hmac|expires|exp|acl|sig|sign|policy|key|hdnts|hdntl)=/i.test(u)) s += 60;
    if (/~hmac=|~st=|~exp=|~acl=/i.test(u)) s += 30;
    if (/\/(slice|hls|dash|stream|manifest|playlist|chunklist|media|video|hls2|vod|live)\//i.test(u)) s += 30;
    const inits = urlInitiators.get(u) || [];
    if (inits.length > 0 && pageDomain) {
      const initDomains = inits
        .map((iu) => { try { return etld1(new URL(iu).hostname); } catch { return ''; } })
        .filter(Boolean);
      if (initDomains.some((d) => d === pageDomain)) s += 40;
      else if (initDomains.length > 0 && initDomains.every((d) => d !== pageDomain)) s -= 25;
    }
    if (/\/\d{6,}\.mp4(\?|$)/.test(u) && !/[?&]/.test(u.split('.mp4')[1] || '')) s -= 40;

    // --- Signals from what the browser ACTUALLY got ------------------------
    // A URL Chrome itself was refused on is dead. Keep it in the list for the
    // picker and the manual-fallback dump, but never let it win.
    if (c.verified === 'failed') s -= 200;
    else if (c.http_status != null) s += 25;
    // yt-dlp wants the playlist that lists every quality, not one rendition —
    // handing it a variant silently breaks -q/-f.
    if (c.manifest === 'master') s += 60;
    else if (c.manifest === 'variant') s -= 30;
    // A single media segment is never the answer; it yields a few seconds.
    if (isSegmentUrl(u)) s -= 150;
    return s;
  };

  // Iframes get a baseline score that beats low-confidence ad-like videos
  // (~40) but loses to high-confidence real video URLs (>=100). An embed-host
  // iframe is a reliable path to the real video via recursive extraction.
  const scoreIframe = (c) => {
    let s = 70;
    const raw = c.url.slice('IFRAME:'.length);
    let host = '';
    try {
      host = new URL(raw, `https://${pageHost}`).hostname;
    } catch {}
    // Same-origin iframes are usually structural (menus, consent), not players.
    if (host && etld1(host) === pageDomain) s -= 30;
    // Known social/comment/share widgets — never video
    if (/(^|\.)(disqus|facebook|fb|twitter|x|platform\.twitter|widgets|linkedin|reddit|pinterest|vk)\.[a-z.]{2,}/i.test(raw)) s -= 80;
    // Mainstream video platforms embedded on an unrelated site → almost
    // always a trailer/preview, not the content the user asked for. Penalize
    // unless the parent page is on the same platform.
    const platformRe = /(^|\.)(youtube\.com|youtu\.be|vimeo\.com|dailymotion\.com|twitch\.tv|tiktok\.com|instagram\.com|facebook\.com\/watch)/i;
    if (platformRe.test(raw) && !platformRe.test(pageHost)) s -= 80;
    // Path hints for non-video embeds
    if (/\/(comments?|discuss|share|follow|like|tweet|reactions?|social)(\/|[?#]|$)/i.test(raw)) s -= 60;
    // Path hints for video embeds
    if (/\/(embed|e|v|watch|player|stream|iframe)(\/|[?#])|\/(embed|e|v)-[a-z0-9]+/i.test(raw)) s += 20;
    return s;
  };

  const score = (c) => (c.kind === 'iframe' ? scoreIframe(c) : scoreVideo(c));
  const rank = (list) => [...list].sort((a, b) => score(b) - score(a));

  let ranked = rank(candidates);

  // --- Live validation ------------------------------------------------------
  // Only for candidates the browser never actually fetched (DOM-scraped ones).
  // When we already have a real status, that IS ground truth — and re-fetching
  // could burn a one-shot signed token, breaking the very download we're
  // preparing. We fetch from the session of the frame that owns the URL, so
  // the Referer Chrome sends here is exactly the one we hand to yt-dlp.
  const validateCandidate = async (c) => {
    // Only URLs the browser never requested. "No status yet" is NOT the same
    // as "never asked": a request still in flight would be duplicated here,
    // and a one-shot signed token would be spent on our probe instead of on
    // the download we are preparing.
    if (c.kind !== 'video' || c.http_status != null || c._requested) return;
    // Whether we know the frame this URL belongs to. If we don't, we are
    // fetching from the top page and sending a Referer the CDN never issued
    // the token for — so a refusal would say nothing about the URL.
    const ownSession = c._sessionId !== undefined;
    const sid = c._sessionId ?? sessionId;
    const rangeOnly = c.format === 'mp4' || c.format === 'other';
    const expr = `(async () => {
      try {
        const opts = { credentials: 'include', redirect: 'follow' };
        ${rangeOnly ? "opts.headers = { Range: 'bytes=0-1' };" : ''}
        opts.signal = AbortSignal.timeout(6000);
        const r = await fetch(${JSON.stringify(c.url)}, opts);
        const body = ${rangeOnly ? "''" : '(await r.text()).slice(0, 65536)'};
        return JSON.stringify({ status: r.status, ct: r.headers.get('content-type') || '', body });
      } catch (e) {
        return JSON.stringify({ status: 0, err: String((e && e.message) || e) });
      }
    })()`;

    let out = null;
    try {
      out = JSON.parse((await browser.evaluate(sid, expr)) || 'null');
    } catch (e) {
      debug('Validation eval failed:', e.message);
    }
    // Chrome has just asked for this URL: what it sent replaces our guess.
    const sent = reqContext.get(c.url);
    if (sent) Object.assign(c, identityOf(sent, c.url));
    // Non-regression rule: only a definite HTTP status may demote a
    // candidate. A network error, a dead session or a timeout leaves it
    // "unverified" and unpenalized — we can never do worse than before.
    if (!out || !out.status) {
      debug('Validation inconclusive:', c.url.slice(0, 100), out?.err || '');
      return;
    }
    if (out.status >= 400 && !ownSession) {
      // We had to guess which frame to fetch from, so this refusal is most
      // likely our own wrong Referer, not a dead URL. Demoting here would
      // bury a working candidate under ad decoys.
      debug('Validation 4xx from a guessed frame — inconclusive:', c.url.slice(0, 100));
      return;
    }
    c.http_status = out.status;
    c.content_type = out.ct || c.content_type;
    c.verified = out.status >= 400 ? 'failed' : 'ok';
    if (!c.format || c.format === 'other') c.format = formatOf(c.url, c.content_type);
    if (out.body) {
      const cls = classifyManifest(out.body, out.ct || '');
      if (cls.manifest) {
        c.manifest = cls.manifest;
        c.qualities = cls.qualities;
      }
      c.drm = c.drm || cls.drm;
      c._manifestBody = out.body;
    }
    debug(`Validated ${c.url.slice(0, 100)} → ${c.verified} (${c.http_status})`);
  };

  const VALIDATION_BUDGET_MS = 8000;
  const validationDeadline = Date.now() + VALIDATION_BUDGET_MS;
  // Filter BEFORE slicing: otherwise three already-known candidates consume
  // every slot with instant no-ops and the one URL that actually needs
  // checking never gets checked.
  const toValidate = ranked
    .filter((x) => x.kind === 'video' && x.http_status == null && !x._requested)
    .slice(0, 3);
  for (const c of toValidate) {
    if (Date.now() > validationDeadline) {
      debug('Validation budget exhausted');
      break;
    }
    await validateCandidate(c);
  }

  ranked = rank(ranked);

  // If the front-runner is a variant playlist and we captured a master whose
  // body actually lists it, hand yt-dlp the master instead — that is what
  // makes -q/-f work. Matched on manifest CONTENT only: signed URLs can never
  // be rebuilt by string surgery on the path.
  if (ranked[0]?.kind === 'video' && ranked[0].manifest === 'variant') {
    const variant = ranked[0];
    // Resolve each playlist entry against its own master and compare
    // origin+path. Matching on the basename alone would promote an unrelated
    // master from another host that happens to also list a "720.m3u8".
    const sameResource = (a, b) => {
      try {
        const x = new URL(a);
        const y = new URL(b);
        return x.origin === y.origin && x.pathname === y.pathname;
      } catch {
        return false;
      }
    };
    const masterLists = (m, variantUrl) =>
      !!m._manifestBody &&
      m._manifestBody
        .split('\n')
        .map((l) => l.trim())
        .filter((l) => l && !l.startsWith('#'))
        .some((l) => {
          try { return sameResource(new URL(l, m.url).toString(), variantUrl); } catch { return false; }
        });
    const master = ranked.find(
      (c) =>
        c !== variant &&
        c.manifest === 'master' &&
        c.verified !== 'failed' &&
        masterLists(c, variant.url)
    );
    if (master) {
      debug('Promoting master playlist over variant:', master.url.slice(0, 120));
      ranked = [master, ...ranked.filter((c) => c !== master)];
    }
  }

  // A score penalty only makes a bad candidate unlikely to win; it does not
  // make it impossible. Something we KNOW is broken — the browser was refused
  // on it, or it is a lone media segment worth four seconds — must never be
  // handed over as the answer. Keep them listed for the picker and the manual
  // fallback dump, just never first.
  const isDisqualified = (c) =>
    c.kind === 'video' && (c.verified === 'failed' || isSegmentUrl(c.url));
  const usable = ranked.filter((c) => !isDisqualified(c));
  if (usable.length > 0 && usable.length < ranked.length) {
    debug(`Demoting ${ranked.length - usable.length} disqualified candidate(s)`);
    ranked = [...usable, ...ranked.filter(isDisqualified)];
  }

  // --- Cookie jar -----------------------------------------------------------
  // Export the session the signed URLs are bound to (cf_clearance, embed
  // session cookies) so yt-dlp can replay it. download.sh owns the path.
  const exportCookieJar = async () => {
    if (!COOKIE_JAR_OUT) return '';
    let cookies = [];
    try {
      cookies = (await browser.send('Storage.getCookies', {})).cookies || [];
    } catch {
      try {
        cookies = (await send('Network.getAllCookies', {})).cookies || [];
      } catch (e) {
        debug('Cookie export failed:', e.message);
        return '';
      }
    }
    const lines = [
      '# Netscape HTTP Cookie File',
      '# Exported by snatch from the extraction browser session.',
      '',
    ];
    for (const ck of cookies) {
      if (!ck.name) continue;
      const value = ck.value ?? '';
      // A tab or newline in a cookie would corrupt the whole jar for yt-dlp.
      if (/[\t\n\r]/.test(ck.name + value + (ck.domain || '') + (ck.path || ''))) continue;
      const domain = ck.domain || '';
      const includeSub = domain.startsWith('.') ? 'TRUE' : 'FALSE';
      const expires =
        ck.session || typeof ck.expires !== 'number' || ck.expires < 0
          ? 0
          : Math.floor(ck.expires);
      lines.push(
        [
          (ck.httpOnly ? '#HttpOnly_' : '') + domain,
          includeSub,
          ck.path || '/',
          ck.secure ? 'TRUE' : 'FALSE',
          String(expires),
          ck.name,
          value,
        ].join('\t')
      );
    }
    try {
      // mode on create closes the window where a fresh jar would sit
      // world-readable under the default umask before the chmod lands.
      writeFileSync(COOKIE_JAR_OUT, lines.join('\n') + '\n', { encoding: 'utf8', mode: 0o600 });
      chmodSync(COOKIE_JAR_OUT, 0o600); // and enforce it on a pre-existing file
      debug(`Exported ${cookies.length} cookies to ${COOKIE_JAR_OUT}`);
      return COOKIE_JAR_OUT;
    } catch (e) {
      debug('Cookie jar write failed:', e.message);
      return '';
    }
  };
  const cookieJar = await exportCookieJar();

  // --- Teardown -------------------------------------------------------------
  try {
    await browser.evaluate(
      sessionId,
      `(function(){var f=document.getElementById('__snatch_follow_iframe__');if(f)f.parentNode.removeChild(f);return 'ok';})()`
    );
  } catch {}
  try {
    await browser.send('Target.closeTarget', { targetId });
  } catch {}
  browser.disconnect();

  // --- Emit -----------------------------------------------------------------
  // Everything yt-dlp needs to actually fetch this URL, pre-assembled.
  // A signed HLS master lists its variants/segments as RELATIVE paths, and
  // those do NOT inherit the master's signed query. When the CDN expects the
  // same token on the children, yt-dlp's default ffmpeg path fetches them
  // bare and gets a 403 mid-download. Detect it from the manifest we actually
  // read — never guess: forcing query propagation onto children that are
  // independently signed would invalidate them instead.
  const needsQueryPropagation = (c) => {
    if (c.format !== 'hls' || !c._manifestBody) return false;
    let query = '';
    try { query = new URL(c.url).search; } catch { return false; }
    if (!query) return false;
    const children = c._manifestBody
      .split('\n')
      .map((l) => l.trim())
      .filter((l) => l && !l.startsWith('#'));
    let relativeUnqueried = false;
    for (const child of children) {
      if (/^https?:\/\//i.test(child) || child.includes('?')) continue;
      relativeUnqueried = true;
      // Counter-evidence beats the heuristic: if the browser itself fetched
      // this child WITHOUT the query and got a 2xx, the children plainly do
      // not need it, and forcing it on (e.g. cookie-authorised children that
      // reject unknown params) would break a download that works.
      let abs;
      try { abs = new URL(child, c.url).toString(); } catch { continue; }
      const seen = reqContext.get(abs);
      if (seen && seen.status != null && seen.status < 400) {
        debug('Children fetched fine without the query — not propagating');
        return false;
      }
    }
    return relativeUnqueried;
  };

  const buildYtdlpArgs = (c) => {
    const args = [];
    if (c.referer) args.push('--referer', c.referer);
    args.push('--user-agent', UA_STRING);
    // yt-dlp splits --add-headers on the first colon, so no space after it.
    if (c.origin) args.push('--add-headers', `Origin:${c.origin}`);
    if (cookieJar) args.push('--cookies', cookieJar);
    if (needsQueryPropagation(c)) {
      debug('Manifest children are relative and unsigned — propagating query');
      args.push(
        '--downloader', 'm3u8:native',
        '--extractor-args', 'generic:variant_query;fragment_query;key_query'
      );
    }
    return args;
  };

  if (JSON_OUT) {
    const plan = {
      version: 1,
      page_url: url,
      user_agent: UA_STRING,
      cookie_jar: cookieJar,
      internal_follow_exhausted: internalFollowExhausted,
      candidates: ranked.map((c) => ({
        url: c.url,
        kind: c.kind,
        score: score(c),
        format: c.format,
        manifest: c.manifest,
        qualities: c.qualities,
        drm: c.drm,
        referer: c.referer,
        origin: c.origin,
        frame_url: c.frame_url,
        http_status: c.http_status,
        content_type: c.content_type,
        verified: c.verified,
        ytdlp_args: c.kind === 'video' ? buildYtdlpArgs(c) : [],
      })),
    };
    try {
      writeFileSync(JSON_OUT, JSON.stringify(plan, null, 2) + '\n', 'utf8');
      debug('Wrote extraction plan:', JSON_OUT);
    } catch (e) {
      // The URLs below are still good, but nothing says how to fetch them.
      console.error('EXTRACT_ERROR:could not write the extraction plan: ' + e.message);
      process.exitCode = 1;
    }
  }

  if (VERBOSE) {
    for (const c of ranked) {
      debug(
        `score=${score(c)} [${c.verified}/${c.http_status ?? '-'} ${c.format}${c.manifest ? '/' + c.manifest : ''}]`,
        c.url.slice(0, 130)
      );
    }
  }
  // stdout contract is unchanged: one URL per line, best first, IFRAME: kept.
  ranked.forEach((c) => console.log(c.url));
}

// --- Cleanup Chrome profile -----------------------------------------------

function cleanupProfile() {
  // Killed, the browser's helpers still write here for a moment (ENOTEMPTY), and
  // rmSync's own maxRetries gives up at once on that error: without this loop the
  // profile stays behind, cookies included.
  const deadline = Date.now() + 3000;
  for (;;) {
    try {
      rmSync(CHROME_PROFILE, { recursive: true, force: true });
      return;
    } catch {
      if (Date.now() > deadline) return;
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 50);
    }
  }
}

// --- Run ------------------------------------------------------------------

const terminate = (code = 0) => {
  if (chromeProc) {
    try { chromeProc.kill('SIGKILL'); } catch {}
  }
  cleanupProfile();
  process.exit(code);
};

// Handle Ctrl-C / SIGTERM so Chrome is never orphaned.
for (const sig of ['SIGINT', 'SIGTERM', 'SIGHUP']) {
  process.on(sig, () => terminate(130));
}

try {
  await extract();
} catch (e) {
  console.error('EXTRACT_ERROR:' + e.message);
  terminate(1);
} finally {
  if (chromeProc) {
    try { chromeProc.kill('SIGKILL'); } catch {}
    // Give the OS a tick to release Brave's file handles before rm'ing the
    // profile. Without this, Brave's write-on-exit can leave ghost files.
    await new Promise((r) => setTimeout(r, 150));
  }
  cleanupProfile();
}
