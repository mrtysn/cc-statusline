#!/usr/bin/env -S -u NODE_USE_ENV_PROXY node
'use strict';

// Started without NODE_USE_ENV_PROXY: it makes node load its proxy machinery at
// startup, doubling the cost of a launch (~30 ms of CPU to ~60), and a redraw
// never goes on the web. The processes that do are started with it put back —
// see networkEnv — so their requests still go through the proxy.

const { execFileSync, spawn } = require('child_process');
const {
  appendFileSync,
  closeSync,
  existsSync,
  mkdirSync,
  openSync,
  readdirSync,
  readFileSync,
  readSync,
  renameSync,
  statSync,
  unlinkSync,
  utimesSync,
  writeFileSync,
  writeSync,
  constants,
} = require('fs');
const { homedir, tmpdir } = require('os');
const { dirname, isAbsolute, join } = require('path');
const { render, tabLines, summarize, segments, cleanTopic, isFable, TOPIC_TARGET_CHARS } = require('./lib/render.js');

// The Fable weekly quota is not in the statusline input; it comes from the
// account usage endpoint, cached once for every session on the machine.
const CACHE_DIR = process.env.CC_STATUSLINE_CACHE_DIR || join(homedir(), '.cache', 'cc-statusline');
// The app's own files (sounds.json lives here too).
const APP_SUPPORT_DIR = join(homedir(), 'Library', 'Application Support', 'Agent Bar Hopping');
// The app's session tags: { tags: [{ name, hex }], sessions: { <id>: [name] },
// dots: { <id>: [hex] }, repos: [{ path, tags: [name], colors: { name: hex } }] }.
// A session shows what was set on it by hand plus the local-repos-list tags
// of the most specific folder over its launch directory, which the app copies
// into repos.
const TAGS_FILE = join(APP_SUPPORT_DIR, 'tags.json');
// What a session works on, for tools that sort sessions into work: one file per
// session, <id>.json, { name, hex, task, light }. Written by a hook of the repo
// the session runs in; `name` alone is required.
const LABEL_DIR = join(process.env.CLAUDE_CONFIG_DIR || join(homedir(), '.claude'), 'session-labels');
// The app's preset dots, in its order: TagColour.all in src/main.swift.
const PRESET_DOTS = ['E06C75', 'D19A66', 'E5C07B', '98C379', '61AFEF', 'C678DD', '7D828F'];
const USAGE_FILE = join(CACHE_DIR, 'usage.json');
const LOCK_FILE = join(CACHE_DIR, 'refresh.lock');
const ERROR_LOG = join(CACHE_DIR, 'error.log');
const USAGE_URL = 'https://api.anthropic.com/api/oauth/usage';
const REFRESH_MS = 5 * 60000;
// Floor for the early refresh when the 7-day figure moves mid-turn.
const MIN_REFRESH_MS = 60000;
// Pause after a 429 that names no Retry-After; one that names one is waited out, capped.
const RATE_LIMIT_PAUSE_MS = 15 * 60000;
const RATE_LIMIT_MAX_PAUSE_MS = 60 * 60000;
const LOCK_STALE_MS = 30000;
// Wait before the one retry of a 401; 10s + this + 10s of timeouts stays under LOCK_STALE_MS.
const AUTH_RETRY_MS = 8000;
const LOG_MAX_BYTES = 256 * 1024;
// Session topics: a manual one set by /statusline-topic, else one Haiku derives
// from the transcript in the background.
const TOPIC_DIR = join(CACHE_DIR, 'topics');
// One file per session, rewritten on every redraw, for the live view to watch.
const LIVE_DIR = join(CACHE_DIR, 'live');
// Running totals read from each session's transcript, for the live view.
const SCAN_DIR = join(CACHE_DIR, 'scan');
// A session is finished once its Claude Code process is gone. A spool from
// before pids were recorded has only its redraws to go on: Claude Code redraws
// every refreshInterval while the process lives, so one that has not redrawn for
// this long has ended.
const LIVE_STALE_MS = 30 * 60000;
// Finished sessions kept for the app's history, newest first.
const LIVE_HISTORY_MAX = 500;
// In iTerm2 a refresh waits for the tab to be focused, so a short floor is
// enough; elsewhere focus is unknown and the floor is the only limit.
const TOPIC_FOCUSED_REFRESH_MS = 2 * 60000;
const TOPIC_REFRESH_MS = 10 * 60000;
const TOPIC_LOCK_STALE_MS = 2 * 60000;
const TOPIC_KEEP_MS = 30 * 86400000;
// A changed topic is yellow for one refreshInterval from the first redraw that
// shows it, so the next idle tick is the one that returns it to normal.
const TOPIC_HIGHLIGHT_MS = 60000;
const TRANSCRIPT_TAIL_BYTES = 512 * 1024;
const TRANSCRIPT_EXCERPT_CHARS = 8000;

// `--flag value` from the command line, for the serve subcommand's options.
function argValue(flag) {
  const i = process.argv.indexOf(flag);
  return i === -1 ? null : process.argv[i + 1];
}

function readStdin() {
  try {
    return readFileSync(0, 'utf8');
  } catch {
    return '';
  }
}

// The repository's git directory, found on disk rather than with a second git
// process: the nearest .git up from cwd, following the `gitdir:` pointer that a
// worktree or submodule keeps in a .git file.
function findGitDir(cwd) {
  for (let dir = cwd; ; dir = dirname(dir)) {
    const dotGit = join(dir, '.git');
    try {
      if (statSync(dotGit).isDirectory()) return dotGit;
      const pointer = /^gitdir:\s*(.+)$/m.exec(readFileSync(dotGit, 'utf8'))?.[1].trim();
      return pointer ? (isAbsolute(pointer) ? pointer : join(dir, pointer)) : null;
    } catch {}
    if (dirname(dir) === dir) return null;
  }
}

// The last redraw's git state, when nothing can have moved it. Claude Code
// redraws every open session each refreshInterval, and a git status per tick in
// a session nobody touches is wasted. The index and HEAD change with staging,
// commits and checkouts, and a new message is when Claude edits files. An edit
// made outside Claude in an idle session shows on its next message: the mark is
// there to say whether the session left uncommitted work, which is Claude's.
function gitStamp(cwd) {
  const dir = findGitDir(cwd);
  if (!dir) return null;
  const mtime = (name) => {
    try {
      return statSync(join(dir, name)).mtimeMs;
    } catch {
      return null;
    }
  };
  return { cwd, index: mtime('index'), head: mtime('HEAD') };
}

function cachedGit(cwd, previous, lastAt) {
  const stamp = gitStamp(cwd);
  const before = previous?.git_stamp;
  const same =
    stamp &&
    before &&
    before.cwd === stamp.cwd &&
    before.index === stamp.index &&
    before.head === stamp.head &&
    previous.last_message_at === lastAt;
  if (same) return { info: previous.args?.git ?? null, stamp: before };
  return { info: git(cwd), stamp };
}

function git(cwd) {
  try {
    const opts = { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] };
    const out = execFileSync(
      'git',
      ['-C', cwd, 'status', '--porcelain=v2', '--branch'],
      opts
    );

    const info = {
      branch: null,
      ahead: 0,
      behind: 0,
      staged: 0,
      unstaged: 0,
      untracked: 0,
      conflicts: 0,
      action: null,
    };
    let oid = null;
    let detached = false;

    for (const line of out.split('\n')) {
      if (!line) continue;
      if (line.startsWith('# branch.oid ')) {
        oid = line.slice(13);
      } else if (line.startsWith('# branch.head ')) {
        const head = line.slice(14);
        if (head === '(detached)') detached = true;
        else info.branch = head;
      } else if (line.startsWith('# branch.ab ')) {
        const m = line.match(/\+(\d+) -(\d+)/);
        if (m) {
          info.ahead = parseInt(m[1], 10);
          info.behind = parseInt(m[2], 10);
        }
      } else if (line[0] === '1' || line[0] === '2') {
        const xy = line.slice(2, 4);
        if (xy[0] !== '.') info.staged++;
        if (xy[1] !== '.') info.unstaged++;
      } else if (line[0] === 'u') {
        info.conflicts++;
      } else if (line[0] === '?') {
        info.untracked++;
      }
    }

    if (detached && oid) info.branch = '@' + oid.slice(0, 7);
    if (!info.branch) return null;

    try {
      const absGitDir = findGitDir(cwd);
      if (!absGitDir) throw null;
      const actionMap = [
        ['rebase-merge', 'rebase'],
        ['rebase-apply', 'rebase'],
        ['MERGE_HEAD', 'merge'],
        ['CHERRY_PICK_HEAD', 'cherry-pick'],
        ['REVERT_HEAD', 'revert'],
        ['BISECT_LOG', 'bisect'],
      ];
      for (const [file, name] of actionMap) {
        if (existsSync(join(absGitDir, file))) {
          info.action = name;
          break;
        }
      }
    } catch {}

    return info;
  } catch {
    return null;
  }
}

function readUsageCache() {
  try {
    return JSON.parse(readFileSync(USAGE_FILE, 'utf8'));
  } catch {
    return null;
  }
}

// The Console's API credit (the monthly grant shown under Billing) has no balance
// endpoint. The estimate is the grant minus the organization's API spend since it
// was granted, from the cost report. Set up with scripts/set-api-credit.zsh, which
// writes the config (grant, dates) and stores the key in the Keychain.
const API_CREDIT_FILE = join(CACHE_DIR, 'api-credit.json');
const API_CREDIT_CONFIG = join(APP_SUPPORT_DIR, 'api-credit.json');
const API_CREDIT_KEY_SERVICE = 'cc-statusline-analytics-key';
const API_CREDIT_URL = process.env.CC_STATUSLINE_API_CREDIT_URL || 'https://api.anthropic.com/v1/organizations/analytics/cost';
// The report is exported about every four hours, so asking more often reads the same figures.
const API_CREDIT_REFRESH_MS = 30 * 60000;
const API_CREDIT_MAX_RANGE_MS = 31 * 86400000;
// The least time between two requests to one endpoint, whoever asks: a double click on a
// Query now button sends one.
const MANUAL_MIN_MS = 15000;

function readApiCreditCache() {
  try {
    return JSON.parse(readFileSync(API_CREDIT_FILE, 'utf8'));
  } catch {
    return null;
  }
}

function readApiCreditConfig() {
  try {
    const config = JSON.parse(readFileSync(API_CREDIT_CONFIG, 'utf8'));
    const grantedAt = Date.parse(config.granted_at);
    const expiresAt = Date.parse(config.expires_at);
    if (!(config.grant_usd > 0) || !Number.isFinite(grantedAt) || !Number.isFinite(expiresAt)) return null;
    return rollApiCredit({ grant: config.grant_usd, grantedAt, expiresAt, renewDay: config.renew_day ?? null, assumed: false });
  } catch {
    return null;
  }
}

// The grant renews monthly: on `renew_day` at 00:00 UTC a new one of the same size
// starts, and it lapses at 00:00 UTC on the day after `renew_day` the next month (the
// Console showed 'next credit Nov 12' beside an old grant expiring 11/13). Once the
// configured grant is over, the next period is assumed, never read: the reading says
// so, and running set-api-credit.zsh again replaces the assumption with the Console's dates.
function rollApiCredit(config, now = Date.now()) {
  const day = config.renewDay;
  if (!Number.isInteger(day) || day < 1 || day > 27 || now < config.expiresAt) return config;
  const date = new Date(now);
  let start = Date.UTC(date.getUTCFullYear(), date.getUTCMonth(), day);
  if (start > now) start = Date.UTC(date.getUTCFullYear(), date.getUTCMonth() - 1, day);
  const startDate = new Date(start);
  const expiresAt = Date.UTC(startDate.getUTCFullYear(), startDate.getUTCMonth() + 1, day + 1);
  return { ...config, grantedAt: start, expiresAt, assumed: true };
}

function readApiCreditKey() {
  if (process.env.CC_STATUSLINE_API_CREDIT_KEY) return process.env.CC_STATUSLINE_API_CREDIT_KEY;
  const out = execFileSync('security', ['find-generic-password', '-s', API_CREDIT_KEY_SERVICE, '-w'], {
    encoding: 'utf8',
    stdio: ['ignore', 'pipe', 'ignore'],
    timeout: 3000,
  }).trim();
  if (!out) throw new Error('empty key');
  return out;
}

// What the cost report says about the span since the grant: dollars spent, and the
// moment the report's export was cut. Amounts come in fractional cents.
function apiCreditFromReport(config, body) {
  const rows = Array.isArray(body?.data) ? body.data : null;
  if (!rows) throw new Error('cost report has no data[]');
  let cents = 0;
  for (const row of rows) {
    const amount = Number(row?.cost?.amount);
    if (!Number.isFinite(amount)) throw new Error('cost report row has no numeric cost.amount');
    cents += amount;
  }
  const spent = cents / 100;
  return {
    grant: config.grant,
    spent,
    remaining: Math.max(0, config.grant - spent),
    expires_at: config.expiresAt,
    assumed: config.assumed === true,
    data_refreshed_at: body.data_refreshed_at ? Date.parse(body.data_refreshed_at) : null,
  };
}

// Keeps the last good reading on failure and records the failure beside it. Nothing
// happens until set-api-credit.zsh has written a config.
async function refreshApiCredit() {
  const config = readApiCreditConfig();
  if (!config) return;
  const previous = readApiCreditCache();
  const next = { ...(previous || {}), fetched_at: Date.now(), error: null };
  try {
    // The report spans at most 31 days from the grant: the last day of a 32-day period
    // goes uncounted, which is the credit's final hours.
    if (Date.now() - config.grantedAt > API_CREDIT_MAX_RANGE_MS + 86400000) {
      throw new Error('grant older than 32 days; run scripts/set-api-credit.zsh for the current one');
    }
    let key;
    try {
      key = readApiCreditKey();
    } catch (err) {
      throw new Error(`keychain: no key stored as "${API_CREDIT_KEY_SERVICE}"; run scripts/set-api-credit.zsh`);
    }
    const url = `${API_CREDIT_URL}?starting_at=${encodeURIComponent(new Date(config.grantedAt).toISOString())}`;
    let res;
    try {
      res = await fetch(url, {
        headers: {
          Authorization: `Bearer ${key}`,
          'anthropic-version': '2026-10-21',
          'anthropic-beta': 'analytics-usage-cost-2026-08-24',
        },
        signal: AbortSignal.timeout(15000),
      });
    } catch (err) {
      throw new Error(`network: ${err.cause?.code || err.message}`);
    }
    if (!res.ok) throw new Error(`http ${res.status}`);
    Object.assign(next, apiCreditFromReport(config, await res.json()));
  } catch (err) {
    next.error = err.message;
    logError(`api-credit: ${err.message}`);
  }
  mkdirSync(CACHE_DIR, { recursive: true });
  const tmp = `${API_CREDIT_FILE}.${process.pid}.tmp`;
  writeFileSync(tmp, JSON.stringify(next));
  renameSync(tmp, API_CREDIT_FILE);
}

// Called with each launch/tick refresh of the usage: only when a config exists, and
// at most once per API_CREDIT_REFRESH_MS, a failed attempt included.
function maybeRefreshApiCredit() {
  if (!readApiCreditConfig()) return;
  if (Date.now() - (readApiCreditCache()?.fetched_at ?? 0) < API_CREDIT_REFRESH_MS) return;
  refreshApiCredit().catch((err) => logError(`api-credit: ${err.message}`));
}

// The session's label, or null: no file, or one without a name.
function readLabel(sessionId) {
  if (!/^[\w-]+$/.test(sessionId || '')) return null;
  try {
    const { name, hex, task } = JSON.parse(readFileSync(join(LABEL_DIR, `${sessionId}.json`), 'utf8'));
    const text = (v) => (typeof v === 'string' ? v.replace(/[\x00-\x1f\x7f]/g, ' ').trim().slice(0, 40) : '');
    if (!text(name)) return null;
    return { name: text(name), task: text(task) || null, hex: /^#?[0-9a-fA-F]{6}$/.test(hex) ? hex.replace(/^#/, '').toUpperCase() : null };
  } catch {
    return null;
  }
}

// This session's dots and tags from the app's tags.json, read on every redraw
// like sounds.json. Missing file, unknown session or malformed entries: none.
// A single value per session is the format from before a session had several.
// Dots are the preset ones set by hand, then the colours of the repo's tags,
// one dot per colour; tags keep their colour, or none (hex null). A session
// with a label shows that in place of its repo's tags.
function readTag(sessionId, projectDir) {
  const isHex = (v) => typeof v === 'string' && /^#?[0-9a-fA-F]{6}$/.test(v);
  const bare = (v) => v.replace(/^#/, '').toUpperCase();
  const list = (v) => (Array.isArray(v) ? v : v == null ? [] : [v]);
  const label = readLabel(sessionId);
  try {
    const file = JSON.parse(readFileSync(TAGS_FILE, 'utf8'));
    const dir = typeof projectDir === 'string' ? projectDir.replace(/\/+$/, '') || '/' : null;
    const repo = dir && !label
      ? list(file?.repos)
          .filter((r) => typeof r?.path === 'string' && (dir === r.path || dir.startsWith(r.path + '/')))
          .sort((x, y) => y.path.length - x.path.length)[0]
      : null;
    const manualDots = new Set(list(sessionId && file?.dots?.[sessionId]).filter(isHex).map(bare));
    const names = new Set(list(sessionId && file?.sessions?.[sessionId]));
    const tags = list(file?.tags)
      .filter((t) => names.has(t?.name) && isHex(t?.hex))
      .map((t) => ({ name: t.name, hex: bare(t.hex) }));
    const dots = PRESET_DOTS.filter((hex) => manualDots.has(hex));
    for (const name of list(repo?.tags)) {
      if (typeof name !== 'string') continue;
      const hex = isHex(repo.colors?.[name]) ? bare(repo.colors[name]) : null;
      tags.push({ name, hex });
      if (hex && !dots.includes(hex)) dots.push(hex);
    }
    return dots.length || tags.length || label ? { dots, tags, label } : null;
  } catch {
    return label ? { dots: [], tags: [], label } : null;
  }
}

function logError(message) {
  try {
    mkdirSync(CACHE_DIR, { recursive: true });
    if (existsSync(ERROR_LOG) && statSync(ERROR_LOG).size > LOG_MAX_BYTES) writeFileSync(ERROR_LOG, '');
    appendFileSync(ERROR_LOG, `${new Date().toISOString()} ${message}\n`);
  } catch {}
}

// Loud failures. Everything here reads formats Anthropic can change without
// notice — the status line input, transcripts, hook events, the usage endpoint —
// and a changed format rarely throws: the JSON still parses, the field is just
// gone, and a segment quietly disappears. So each reader states what it expects,
// and a broken expectation lands in HEALTH_FILE, which puts a red ! on every
// status line and the problem in words in the app, tagged with the Claude Code
// version that brought it. A later pass clears it again.
const HEALTH_FILE = join(CACHE_DIR, 'health.json');
// A standing failure is rewritten at most this often, not on every redraw.
const HEALTH_REFRESH_MS = 60000;

function readHealth() {
  try {
    return JSON.parse(readFileSync(HEALTH_FILE, 'utf8')) || {};
  } catch {
    return {};
  }
}

function checkFormat(key, ok, problem, example = null, version = null) {
  const health = readHealth();
  const known = health[key];
  const now = Date.now();
  if (ok) {
    if (!known) return;
    delete health[key];
    logError(`format ok again: ${key}`);
  } else {
    if (known && now - known.last_seen < HEALTH_REFRESH_MS) return;
    health[key] = {
      problem,
      version: known?.version ?? version,
      first_seen: known?.first_seen ?? now,
      last_seen: now,
      count: (known?.count ?? 0) + 1,
      example: example != null ? String(example).slice(0, 300) : known?.example ?? null,
    };
    if (!known) logError(`format: ${key}: ${problem}${version ? ` (Claude Code ${version})` : ''}`);
  }
  try {
    mkdirSync(CACHE_DIR, { recursive: true });
    const tmp = `${HEALTH_FILE}.${process.pid}.tmp`;
    writeFileSync(tmp, JSON.stringify(health));
    renameSync(tmp, HEALTH_FILE);
  } catch {}
}

// The status line input's shape, independent of the session's state: these are
// there from the first redraw on, whether or not anything has been said.
function checkInput(input) {
  if (!input.session_id) return;
  const keys = Object.keys(input).join(',');
  checkFormat(
    'input/context_window',
    typeof input.context_window?.context_window_size === 'number',
    'status line input has no context_window.context_window_size',
    keys,
    input.version
  );
  checkFormat(
    'input/cost',
    typeof input.cost?.total_duration_ms === 'number',
    'status line input has no cost.total_duration_ms',
    keys,
    input.version
  );
}

// The environment for a child that makes web requests: this process was started
// without NODE_USE_ENV_PROXY, and a request should honour the proxy the session
// was given, not skip it.
function networkEnv() {
  const proxied = process.env.HTTPS_PROXY || process.env.https_proxy || process.env.HTTP_PROXY || process.env.http_proxy;
  return proxied ? { ...process.env, NODE_USE_ENV_PROXY: '1' } : process.env;
}

// Takes the refresh lock, clearing one left behind by a refresh that died.
function takeLock() {
  try {
    mkdirSync(CACHE_DIR, { recursive: true });
    try {
      if (Date.now() - statSync(LOCK_FILE).mtimeMs > LOCK_STALE_MS) unlinkSync(LOCK_FILE);
    } catch {}
    closeSync(openSync(LOCK_FILE, 'wx'));
    return true;
  } catch {
    return false;
  }
}

// Starts a detached refresh when the cache is old, or when the free 7-day
// figure has moved since the last fetch. Never waits for it.
function maybeRefreshUsage(cached, sevenPct, sevenResetsAt = null) {
  if (Date.now() < (cached?.retry_after_at ?? 0)) return;
  const age = Date.now() - (cached?.fetched_at ?? 0);
  // Only a higher figure is news: a session that has not talked to the API lately
  // reports an older, lower one, and answering each of those with a fetch made
  // sessions with different stale figures trigger one another's refreshes.
  // Only within the week the cache describes: after the weekly reset the endpoint
  // reads near zero while a session that has not called the API since still carries
  // last week's higher figure, which would otherwise fire on every redraw.
  const week = Date.parse(cached?.weekly?.resets_at);
  const sameWeek = sevenResetsAt != null && Number.isFinite(week) && Math.floor(week / 1000) === sevenResetsAt;
  const moved = sameWeek && sevenPct != null && cached?.seven_day_seen != null && sevenPct > cached.seven_day_seen;
  if (age < REFRESH_MS && !(moved && age >= MIN_REFRESH_MS)) return;
  if (!takeLock()) return;
  try {
    const args = [__filename, '--refresh-usage'];
    if (sevenPct != null) args.push(String(sevenPct));
    spawn(process.execPath, args, { detached: true, stdio: 'ignore', env: networkEnv() }).unref();
  } catch (err) {
    logError(`spawn: ${err.message}`);
    try {
      unlinkSync(LOCK_FILE);
    } catch {}
  }
}

function readOauthToken() {
  const out = execFileSync('security', ['find-generic-password', '-s', 'Claude Code-credentials', '-w'], {
    encoding: 'utf8',
    stdio: ['ignore', 'pipe', 'ignore'],
    timeout: 3000,
  });
  const token = JSON.parse(out).claudeAiOauth?.accessToken;
  if (!token) throw new Error('no claudeAiOauth.accessToken in keychain entry');
  return token;
}

// Runs in the detached child. Keeps the last good reading on failure and
// records the failure, so the statusline can mark the value stale. The token
// is never renewed here: renewal rotates the refresh token under Claude Code.
async function requestUsage() {
  let token;
  try {
    token = readOauthToken();
  } catch (err) {
    throw new Error(`keychain: ${err.message}`);
  }
  try {
    return await fetch(USAGE_URL, {
      headers: {
        Authorization: `Bearer ${token}`,
        'anthropic-beta': 'oauth-2025-04-20',
        'Content-Type': 'application/json',
      },
      signal: AbortSignal.timeout(10000),
    });
  } catch (err) {
    throw new Error(`network: ${err.cause?.code || err.message}`);
  }
}

// Money in the response is minor units plus an exponent: 6000 and 2 is $60.00.
function minorToDollars(money) {
  return typeof money?.amount_minor === 'number' ? money.amount_minor / 10 ** (money.exponent ?? 2) : null;
}

// What the Usage window shows beyond the quotas. Credit grants sit under
// obfuscated top-level keys that Anthropic renames, so they are found by shape:
// an object with a dollar limit. Finding none is a valid reading (no grants), not
// a format problem; the five-hour and weekly entries carry the field too, null
// unless the plan is dollar-metered, and are not grants.
function extraUsage(body, fableEntry) {
  const credits = Object.entries(body)
    .filter(([key, v]) => !/^(five_hour|seven_day)/.test(key) && v && typeof v === 'object' && !Array.isArray(v) && typeof v.limit_dollars === 'number')
    .map(([key, v]) => ({
      key,
      limit: v.limit_dollars,
      used: v.used_dollars ?? null,
      remaining: v.remaining_dollars ?? null,
      resets_at: v.resets_at ?? null,
    }));
  const spend = body.spend && typeof body.spend === 'object'
    ? {
        used: minorToDollars(body.spend.used),
        limit: minorToDollars(body.spend.limit),
        enabled: body.spend.enabled === true,
        disabled_reason: body.spend.disabled_reason ?? null,
        // The toggle on claude.ai, apart from whether spending can happen: on with
        // an empty balance is enabled false, user_disabled false.
        user_disabled: body.extra_usage?.user_disabled === true,
      }
    : null;
  const surfaces = Array.isArray(body.seven_day_breakdown?.rows)
    ? body.seven_day_breakdown.rows
        .filter((r) => typeof r?.percent === 'number')
        .map((r) => ({ name: r.display_name ?? r.key, percent: r.percent }))
    : null;
  // The share rows point into limits[] by index: the Fable one is its own entry's.
  let fableShare = null;
  const shares = Array.isArray(body.weekly_scoped_shares) ? body.weekly_scoped_shares : [];
  const index = fableEntry ? body.limits.indexOf(fableEntry) : -1;
  const row = shares.find((r) => r?.limit_index === index);
  if (row && typeof row.used_percent_of_weekly === 'number' && typeof row.allowance_percent_of_weekly === 'number') {
    fableShare = { used: row.used_percent_of_weekly, allowance: row.allowance_percent_of_weekly };
  }
  const dangling = shares.some((r) => !Number.isInteger(r?.limit_index) || r.limit_index < 0 || r.limit_index >= body.limits.length);
  checkFormat('usage/shares', !dangling, 'usage endpoint: weekly_scoped_shares points outside limits[]');
  return { credits, spend, surfaces, fable_share: fableShare };
}

async function refreshUsage(sevenArg) {
  const previous = readUsageCache();
  const next = {
    fetched_at: Date.now(),
    // What the endpoint itself last said, not the caller's figure, which may be stale.
    seven_day_seen: previous?.seven_day_seen ?? null,
    fable: previous?.fable ?? null,
    // The overall weekly quota: a manual reset on claude.ai only reaches a session's
    // reading when that session next redraws, so the account's own is kept too.
    weekly: previous?.weekly ?? null,
    limit_kinds: previous?.limit_kinds ?? null,
    // The rest of the account's picture, for the app's Usage window. Each is kept
    // across a failed refresh like fable, so one bad fetch does not blank them.
    credits: previous?.credits ?? null,
    spend: previous?.spend ?? null,
    surfaces: previous?.surfaces ?? null,
    fable_share: previous?.fable_share ?? null,
    error: null,
    retry_after_at: null,
  };
  let authFailed = false;
  try {
    let res = await requestUsage();
    // A token that has just expired is renewed by Claude Code on its next call, a
    // moment later. Both the failure and the recovery are logged.
    if (res.status === 401) {
      logError(`auth: http 401, retrying in ${AUTH_RETRY_MS / 1000}s with the keychain's current token`);
      await new Promise((resolve) => setTimeout(resolve, AUTH_RETRY_MS));
      // Keeps the lock from going stale while the retry runs.
      try {
        utimesSync(LOCK_FILE, new Date(), new Date());
      } catch {}
      res = await requestUsage();
      if (res.ok) logError('auth: recovered after retry');
    }
    if (res.status === 401 || res.status === 403) {
      authFailed = true;
      throw new Error(`auth: http ${res.status}, token expired or not yet renewed by Claude Code`);
    }
    if (res.status === 429) {
      // Rate limited: the endpoint is fine and the format unchanged. Ask for nothing
      // until the pause is over, in every session sharing this cache.
      const asked = Number(res.headers.get('retry-after'));
      const pause = Number.isFinite(asked) && asked > 0 ? Math.min(asked * 1000, RATE_LIMIT_MAX_PAUSE_MS) : RATE_LIMIT_PAUSE_MS;
      next.retry_after_at = Date.now() + pause;
      throw new Error(`rate: http 429, no requests for ${Math.round(pause / 60000)} min`);
    }
    if (!res.ok) throw new Error(`http ${res.status}`);
    let body;
    try {
      body = await res.json();
    } catch {
      throw new Error('parse: response is not JSON');
    }
    // For finding fields the app does not read yet: CC_STATUSLINE_DUMP_USAGE=<file> saves the raw response.
    if (process.env.CC_STATUSLINE_DUMP_USAGE) {
      try {
        writeFileSync(process.env.CC_STATUSLINE_DUMP_USAGE, JSON.stringify(body, null, 2));
      } catch {}
    }
    if (!Array.isArray(body.limits)) throw new Error('parse: no limits[] in response');
    const entry = body.limits.find(
      (l) => l?.kind === 'weekly_scoped' && l.scope?.model?.display_name === 'Fable'
    );
    if (entry && typeof entry.percent !== 'number') throw new Error('parse: Fable entry has no numeric percent');
    next.fable = entry
      ? { percent: entry.percent, resets_at: entry.resets_at ?? null, is_active: entry.is_active === true }
      : null;
    // The overall weekly entry: a weekly kind with no model scope. The kinds seen are
    // kept, so a rename shows in the cache instead of silently missing.
    const weekly = body.limits.find((l) => /weekly|seven/.test(l?.kind ?? '') && !/scoped/.test(l.kind) && !l.scope?.model);
    next.weekly = weekly && typeof weekly.percent === 'number' ? { percent: weekly.percent, resets_at: weekly.resets_at ?? null } : null;
    next.seven_day_seen = next.weekly ? Math.round(next.weekly.percent) : sevenArg != null && sevenArg !== '' ? Number(sevenArg) : next.seven_day_seen;
    logQuotaReading(next.weekly);
    next.limit_kinds = body.limits.map((l) => `${l?.kind}${l?.scope?.model?.display_name ? ':' + l.scope.model.display_name : ''}`);
    checkFormat('usage/response', true);
    Object.assign(next, extraUsage(body, entry));
  } catch (err) {
    next.error = err.message;
    logError(err.message);
    // A changed or moved endpoint, not an outage: no network, no keychain and no
    // rate limit says anything about the format.
    if (/^(parse|http)/.test(err.message)) checkFormat('usage/response', false, `usage endpoint: ${err.message}`);
    // Rejected twice is a login problem, not a format one: still loud, worded as such.
    else if (authFailed) checkFormat('usage/response', false, `usage endpoint rejected the login token: ${err.message}`);
  }
  try {
    const tmp = `${USAGE_FILE}.${process.pid}.tmp`;
    writeFileSync(tmp, JSON.stringify(next));
    renameSync(tmp, USAGE_FILE);
  } catch (err) {
    logError(`cache write: ${err.message}`);
  }
  try {
    unlinkSync(LOCK_FILE);
  } catch {}
}

// Session IDs come from Claude Code, but they name files here, so anything
// that is not a plain ID is refused.
function topicPaths(sessionId) {
  if (!/^[A-Za-z0-9-]+$/.test(sessionId || '')) return null;
  return {
    manual: join(TOPIC_DIR, `${sessionId}.manual`),
    auto: join(TOPIC_DIR, `${sessionId}.json`),
    lock: join(TOPIC_DIR, `${sessionId}.lock`),
    seen: join(TOPIC_DIR, `${sessionId}.seen`),
  };
}

function readText(file) {
  try {
    return readFileSync(file, 'utf8');
  } catch {
    return null;
  }
}

// A manual topic wins over the auto one. Returns { text, isNew }. Starts a background refresh of the
// auto topic when the transcript has moved on.
function renderTopic(sessionId, transcriptPath, tty, lastAt) {
  const paths = topicPaths(sessionId);
  if (!paths) return null;
  let topic = cleanTopic(readText(paths.manual));
  if (!topic) {
    let auto = null;
    try {
      auto = JSON.parse(readText(paths.auto));
    } catch {}
    maybeRefreshTopic(paths, auto, lastAt, sessionId, tty, transcriptPath);
    topic = cleanTopic(auto?.topic);
  }
  if (!topic) return null;
  return { text: topic, isNew: topicIsNew(paths, topic) };
}

// Remembers when this topic was first drawn; a different topic restarts the clock.
function topicIsNew(paths, topic) {
  let seen = null;
  try {
    seen = JSON.parse(readText(paths.seen));
  } catch {}
  if (seen?.topic !== topic) {
    seen = { topic, shown_at: Date.now() };
    try {
      mkdirSync(TOPIC_DIR, { recursive: true });
      writeFileSync(paths.seen, JSON.stringify(seen));
    } catch {}
  }
  return Date.now() - seen.shown_at < TOPIC_HIGHLIGHT_MS;
}

// When the session last had a prompt or a reply, from the end of its
// transcript. The file's mtime says nothing: Claude Code appends bookkeeping
// entries to a session nobody has touched in days, and the status line itself
// redraws every refreshInterval. A tool result counts, since it means Claude is
// at work; injected meta entries do not.
const LAST_MESSAGE_TAIL_BYTES = 64 * 1024;
function lastMessageAt(transcriptPath) {
  if (!transcriptPath) return null;
  try {
    for (const bytes of [LAST_MESSAGE_TAIL_BYTES, TRANSCRIPT_TAIL_BYTES]) {
      const slice = readSlice(transcriptPath, true, bytes);
      const lines = slice.text.split('\n');
      if (slice.partial) lines.shift();
      for (let i = lines.length - 1; i >= 0; i--) {
        // Loose, so a change of JSON spacing cannot hide every line from it.
        if (!/"type"\s*:\s*"(user|assistant)"/.test(lines[i])) continue;
        let entry;
        try {
          entry = JSON.parse(lines[i]);
        } catch {
          continue;
        }
        if ((entry.type === 'user' || entry.type === 'assistant') && !entry.isMeta) {
          return Date.parse(entry.timestamp) || null;
        }
      }
      if (!slice.partial) return null;
    }
  } catch {}
  return null;
}

function maybeRefreshTopic(paths, auto, lastAt, sessionId, tty, transcriptPath) {
  if (!transcriptPath || !lastAt) return;
  const generated = auto?.generated_at ?? 0;
  // Nothing was said since the last topic: no call, and no focus check either.
  if (lastAt <= generated) return;
  const iterm = process.env.TERM_PROGRAM === 'iTerm.app';
  // Until the first topic exists, every change to the transcript is worth a
  // look; later refreshes, and retries after a failure, wait out the floor.
  const floor = iterm ? TOPIC_FOCUSED_REFRESH_MS : TOPIC_REFRESH_MS;
  if (auto && !auto.awaiting_reply && Date.now() - generated < floor) return;
  if (iterm && !itermTabFocused(tty)) return;
  try {
    mkdirSync(TOPIC_DIR, { recursive: true });
    try {
      if (Date.now() - statSync(paths.lock).mtimeMs > TOPIC_LOCK_STALE_MS) unlinkSync(paths.lock);
    } catch {}
    closeSync(openSync(paths.lock, 'wx'));
  } catch {
    return;
  }
  try {
    spawn(process.execPath, [__filename, '--refresh-topic', sessionId, transcriptPath], {
      env: networkEnv(),
      detached: true,
      stdio: 'ignore',
    }).unref();
  } catch (err) {
    logError(`topic spawn: ${err.message}`);
    try {
      unlinkSync(paths.lock);
    } catch {}
  }
}

// The terminal of the Claude Code session this status line belongs to, and the
// process that holds it: the first ancestor with a terminal. Claude Code runs
// the status line without a controlling terminal, so /dev/tty is not available.
// One ps per ancestor (~5 ms each) rather than listing every process (~200 ms,
// nearly all of it system time), and none at all when the last redraw already
// found that process and it is still this one's parent — a process never
// changes terminal.
function ownTerminal(previous) {
  if (previous?.tty && previous.pid === process.ppid) return { tty: previous.tty, pid: previous.pid };
  let pid = String(process.pid);
  for (let depth = 0; depth < 10; depth++) {
    let line;
    try {
      line = execFileSync('ps', ['-o', 'ppid=,tty=', '-p', pid], {
        encoding: 'utf8',
        stdio: ['ignore', 'pipe', 'ignore'],
        timeout: 2000,
      });
    } catch {
      // Without ps (a sandbox, a timeout) the line still draws, at full width.
      return { tty: null, pid: null };
    }
    const [ppid, tty] = line.trim().split(/\s+/);
    if (tty && tty !== '??' && tty !== '?') {
      return { tty: tty.startsWith('/dev/') ? tty : `/dev/${tty}`, pid: Number(pid) };
    }
    if (!ppid || ppid === '0' || ppid === '1') return { tty: null, pid: null };
    pid = ppid;
  }
  return { tty: null, pid: null };
}

// Columns of the session's terminal, read on every redraw so a resize is
// picked up on the next one. CC_STATUSLINE_COLUMNS overrides it; null when
// neither is known, and the bars then stay full width.
function terminalColumns(tty) {
  const forced = Number(process.env.CC_STATUSLINE_COLUMNS);
  if (forced > 0) return forced;
  try {
    if (!tty) return null;
    // macOS's own stty reads another terminal with -f; GNU stty, often first on
    // PATH there, spells it -F.
    const [cmd, flag] = process.platform === 'darwin' ? ['/bin/stty', '-f'] : ['stty', '-F'];
    const cols = Number(
      execFileSync(cmd, [flag, tty, 'size'], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'], timeout: 2000 })
        .trim()
        .split(/\s+/)[1]
    );
    return cols > 0 ? cols : null;
  } catch {
    return null;
  }
}

// True only when iTerm2 is the frontmost app and its focused pane is this session.
// Asking iTerm2 costs an osascript (~160 ms) and an Apple Event; every session's
// redraw wants the same answer, so one reading is shared through FOCUS_FILE for
// FOCUS_SHARE_MS. A tab switch is noticed that much later at most, on top of the
// refreshInterval it already waits for.
const FOCUS_FILE = join(CACHE_DIR, 'focus.json');
const FOCUS_SHARE_MS = 10000;
function itermTabFocused(tty) {
  if (!tty) return false;
  try {
    const shared = JSON.parse(readFileSync(FOCUS_FILE, 'utf8'));
    if (Date.now() - shared.at < FOCUS_SHARE_MS) return shared.tty === tty;
  } catch {}
  let focused = null;
  try {
    focused =
      execFileSync(
        'osascript',
        ['-e', 'tell application "iTerm2" to if frontmost then tty of current session of current window'],
        { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'], timeout: 2000 }
      ).trim() || null;
  } catch {}
  try {
    const tmp = `${FOCUS_FILE}.${process.pid}.tmp`;
    writeFileSync(tmp, JSON.stringify({ tty: focused, at: Date.now() }));
    renameSync(tmp, FOCUS_FILE);
  } catch {}
  return focused === tty;
}

function readSlice(file, fromEnd, bytes) {
  const fd = openSync(file, 'r');
  try {
    const size = statSync(file).size;
    const length = Math.min(bytes, size);
    const buf = Buffer.alloc(length);
    readSync(fd, buf, 0, length, fromEnd ? size - length : 0);
    return { text: buf.toString('utf8'), partial: length < size };
  } finally {
    closeSync(fd);
  }
}

// The prose of a transcript: typed prompts and Claude's replies, without tool
// traffic, attachments, or injected system text.
function transcriptTurns(text, dropFirst) {
  const lines = text.split('\n');
  if (dropFirst) lines.shift();
  const turns = [];
  for (const line of lines) {
    let entry;
    try {
      entry = JSON.parse(line);
    } catch {
      continue;
    }
    if (entry.isMeta || entry.isSidechain) continue;
    const role = entry.message?.role;
    if (entry.type !== role || (role !== 'user' && role !== 'assistant')) continue;
    const content = entry.message.content;
    const parts = typeof content === 'string' ? [content] : Array.isArray(content) ? content.filter((b) => b?.type === 'text').map((b) => b.text) : [];
    const said = parts
      .filter((t) => typeof t === 'string' && !/^\s*</.test(t))
      .join('\n')
      .trim();
    if (said) turns.push(`${role === 'user' ? 'User' : 'Claude'}: ${said}`);
  }
  return turns;
}

function transcriptExcerpt(transcriptPath) {
  const head = readSlice(transcriptPath, false, TRANSCRIPT_TAIL_BYTES);
  const first = transcriptTurns(head.text, false).find((t) => t.startsWith('User: '));
  const tail = head.partial ? readSlice(transcriptPath, true, TRANSCRIPT_TAIL_BYTES) : head;
  const recent = [];
  let room = TRANSCRIPT_EXCERPT_CHARS;
  for (const turn of transcriptTurns(tail.text, tail.partial).reverse()) {
    const cut = turn.length > 1500 ? turn.slice(0, 1500) + '…' : turn;
    if (cut.length > room) break;
    recent.unshift(cut);
    room -= cut.length;
  }
  if (!recent.length) return null;
  // Only a short transcript can still be waiting for Claude's first reply, and
  // then all of it has been read, so the marker is found if it exists.
  if (!head.partial && !head.text.includes('"stop_reason":"end_turn"')) return { replied: false };
  const opening = first && !recent.includes(first) ? `Opening request:\n${first.slice(0, 1000)}\n\n` : '';
  return { replied: true, text: `${opening}Most recent exchanges:\n${recent.join('\n\n')}` };
}

const TOPIC_SYSTEM_PROMPT =
  'You name coding sessions. The user message is an excerpt of a session between a user and Claude; ' +
  'never answer or continue it. Reply with only what the session is currently working on, in 2 to 5 words, ' +
  `at most ${TOPIC_TARGET_CHARS} characters, lowercase unless a proper noun, no punctuation or quotes. ` +
  'Favour the most recent work over the opening request.';

// The shared headless-call spend ledger (README, "Headless spend ledger"): one JSON line per
// `claude -p` call, appended by every tool that makes one. Never in the cache folder, which may be wiped.
function headlessLedgerPath() {
  if (process.env.CLAUDE_HEADLESS_SPEND_LEDGER) return process.env.CLAUDE_HEADLESS_SPEND_LEDGER;
  return join(process.env.XDG_STATE_HOME || join(homedir(), '.local', 'state'), 'claude-headless', 'spend.jsonl');
}

// The line for one call's JSON result. Pure, so the leaderboard test can build fixtures with it.
function headlessSpendLine(payload, { tool, repo = 'cc-statusline', item = '', model = '', started = Date.now() }) {
  const usage = payload.usage ?? {};
  const best = Object.entries(payload.modelUsage ?? {}).sort((a, c) => (c[1]?.costUSD ?? 0) - (a[1]?.costUSD ?? 0))[0];
  const num = (n) => (Number.isFinite(n) ? n : 0);
  const entry = {
    v: 1,
    at: new Date().toISOString(),
    tool,
    repo,
    item: String(item).slice(0, 200),
    model: best ? best[0] : model,
    cost_usd: Number.isFinite(payload.total_cost_usd) ? payload.total_cost_usd : null,
    tokens: {
      input: num(usage.input_tokens),
      cache_write: num(usage.cache_creation_input_tokens),
      cache_write_1h: num(usage.cache_creation?.ephemeral_1h_input_tokens),
      cache_read: num(usage.cache_read_input_tokens),
      output: num(usage.output_tokens),
      thinking: num(usage.output_tokens_details?.thinking_tokens),
    },
    ms: Math.round(num(payload.duration_ms) || Date.now() - started),
    ok: !payload.is_error,
    session_id: payload.session_id ?? null,
  };
  // The whole line stays under 1 KB so one O_APPEND write lands whole; the item is cut first.
  let line = JSON.stringify(entry) + '\n';
  while (Buffer.byteLength(line) > 1024 && entry.item.length > 0) {
    entry.item = entry.item.slice(0, Math.max(0, entry.item.length - 50));
    line = JSON.stringify(entry) + '\n';
  }
  return line;
}

let ledgerWarned = false;
// A write never breaks the caller: any failure is one stderr line per process.
function recordHeadlessSpend(payload, opts) {
  try {
    const file = headlessLedgerPath();
    try {
      mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
      const fd = openSync(file, 'a', 0o600);
      try {
        writeSync(fd, headlessSpendLine(payload, opts));
      } finally {
        closeSync(fd);
      }
    } catch (err) {
      throw new Error(`${err.message} (${file})`);
    }
  } catch (err) {
    if (!ledgerWarned) {
      ledgerWarned = true;
      process.stderr.write(`spend ledger: ${err.message}\n`);
    }
  }
}

function runHaiku(excerpt, sessionId = '') {
  // Settings sources are skipped so the child runs none of the user's hooks or
  // status line, and it keeps no transcript of its own. Claude Code's default
  // system prompt is ~6k tokens and Haiku thinks by default; both are replaced
  // or turned off, which makes a call about 1-3k input and 10 output tokens.
  const env = { ...networkEnv(), MAX_THINKING_TOKENS: '0' };
  for (const key of Object.keys(env)) {
    if (key === 'CLAUDECODE' || key.startsWith('CLAUDE_CODE_')) delete env[key];
  }
  const started = Date.now();
  let stdout;
  try {
    stdout = execFileSync(
      'claude',
      [
        '-p',
        '--model',
        'haiku',
        '--output-format',
        'json',
        '--system-prompt',
        TOPIC_SYSTEM_PROMPT,
        '--no-session-persistence',
        '--setting-sources',
        '',
        '--tools',
        '',
        '--strict-mcp-config',
      ],
      { input: excerpt, encoding: 'utf8', env, cwd: tmpdir(), stdio: ['pipe', 'pipe', 'ignore'], timeout: 60000 }
    );
  } catch (err) {
    // A call that exited non-zero may still have printed its result, and cost money.
    stdout = typeof err.stdout === 'string' ? err.stdout : '';
    let failed;
    try {
      failed = JSON.parse(stdout);
    } catch {}
    if (failed && typeof failed === 'object') recordHeadlessSpend(failed, { tool: 'cc-statusline-topic', item: sessionId, model: 'haiku', started });
    throw err;
  }
  let payload;
  try {
    payload = JSON.parse(stdout);
  } catch {
    throw new Error('claude printed no JSON');
  }
  // Recorded before the error check: a call that answered with an error still cost money.
  recordHeadlessSpend(payload, { tool: 'cc-statusline-topic', item: sessionId, model: 'haiku', started });
  if (payload.is_error) throw new Error(String(payload.result || 'claude reported an error').split('\n')[0]);
  return typeof payload.result === 'string' ? payload.result : '';
}

function pruneTopics() {
  try {
    for (const name of readdirSync(TOPIC_DIR)) {
      const file = join(TOPIC_DIR, name);
      if (Date.now() - statSync(file).mtimeMs > TOPIC_KEEP_MS) unlinkSync(file);
    }
  } catch {}
}

// Runs in the detached child. A failure keeps the previous topic but still
// stamps the attempt, so a broken setup retries on the refresh interval rather
// than on every redraw.
function refreshTopic(sessionId, transcriptPath) {
  const paths = topicPaths(sessionId);
  if (!paths) return;
  let previous = null;
  try {
    previous = JSON.parse(readText(paths.auto));
  } catch {}
  const next = { topic: previous?.topic ?? null, generated_at: Date.now(), awaiting_reply: false, error: null };
  try {
    const excerpt = transcriptExcerpt(transcriptPath);
    if (!excerpt) throw new Error('empty transcript');
    if (!excerpt.replied) {
      // The first topic waits for Claude's first complete reply; checked again
      // on the next transcript change, without a call.
      next.awaiting_reply = true;
      throw null;
    }
    const topic = cleanTopic(runHaiku(`<excerpt>\n${excerpt.text}\n</excerpt>`, sessionId).split('\n').find((l) => l.trim()));
    if (!topic) throw new Error('empty reply');
    next.topic = topic;
  } catch (err) {
    if (err) {
      next.error = err.message.split('\n')[0];
      logError(`topic: ${next.error}`);
    }
  }
  try {
    mkdirSync(TOPIC_DIR, { recursive: true });
    const tmp = `${paths.auto}.${process.pid}.tmp`;
    writeFileSync(tmp, JSON.stringify(next));
    renameSync(tmp, paths.auto);
  } catch (err) {
    logError(`topic write: ${err.message}`);
  }
  pruneTopics();
  try {
    unlinkSync(paths.lock);
  } catch {}
}

// The arguments of this redraw, so the live view can draw the same rows at its
// own width. Written on every redraw, which is what paces the view; a failure
// here never costs the status line itself.
function spoolFile(sessionId) {
  return sessionId ? join(LIVE_DIR, `${sessionId.replace(/[^\w-]/g, '')}.json`) : null;
}

// `pid` is the Claude Code process that owns the terminal: the app reads its
// memory and CPU, and a dead pid ends the session at once. `redraw` is the CPU
// this redraw cost node, startup included; git and stty, its only children, are
// not in it. No wall time: node's clocks start after ~60 ms of process launch.
function writeSpool(args, terminal, lastAt, gitStampNow) {
  const file = spoolFile(args.input?.session_id);
  if (!file) return;
  const cpu = process.cpuUsage();
  const redraw = { cpu_ms: Math.round((cpu.user + cpu.system) / 1000) };
  try {
    mkdirSync(LIVE_DIR, { recursive: true });
    const tmp = `${file}.${process.pid}.tmp`;
    const entry = {
      updated_at: Date.now(),
      last_message_at: lastAt,
      git_stamp: gitStampNow,
      tty: terminal.tty,
      pid: terminal.pid,
      redraw,
      args,
    };
    writeFileSync(tmp, JSON.stringify(entry));
    renameSync(tmp, file);
  } catch (err) {
    logError(`spool: ${err.message}`);
  }
}

// Sets `user.<name>` on the iTerm2 tab showing `tty`, for its rich tab lines.
// The escape goes down the pane's own terminal, which `tmux -CC` hands to iTerm
// unread, so it needs no API cookie and no process. Sent on every redraw: a tab
// reattached after an iTerm restart is new and starts with no variables.
// `tmux`: the terminal is known to be a tmux pane, whatever this process's own
// environment says.
function setTabVariables(tty, vars, tmux = Boolean(process.env.TMUX_PANE)) {
  if (!tty || process.env.CC_STATUSLINE_TABS === '0') return;
  if (!tmux && process.env.TERM_PROGRAM !== 'iTerm.app') return;
  const out = Object.entries(vars)
    .map(([name, value]) => `\x1b]1337;SetUserVar=${name}=${Buffer.from(value).toString('base64')}\x07`)
    .join('');
  try {
    const fd = openSync(tty, constants.O_WRONLY | constants.O_NOCTTY | constants.O_NONBLOCK);
    try {
      writeSync(fd, out);
    } finally {
      closeSync(fd);
    }
  } catch (err) {
    logError(`tab variables: ${err.code || err.message}`);
  }
}

// `cc-statusline.js session-end`, from the SessionEnd hook with the event on
// stdin: how the session ended goes into its spool. A session whose process is
// gone without one crashed, from when this first ran; ENDS_SINCE says when.
const ENDS_SINCE = join(CACHE_DIR, 'session-ends-since');

function recordSessionEnd(event) {
  const file = spoolFile(event.session_id);
  if (!file) return;
  try {
    if (!existsSync(ENDS_SINCE)) writeFileSync(ENDS_SINCE, String(Date.now()));
    const entry = JSON.parse(readFileSync(file, 'utf8'));
    entry.ended = { reason: event.reason || null, at: Date.now() };
    // A tab that outlives the session must not keep its last figures.
    setTabVariables(entry.tty, { ccWhere: '', ccWhereHtml: '', ccState: '', ccStateHtml: '' });
    const tmp = `${file}.${process.pid}.tmp`;
    writeFileSync(tmp, JSON.stringify(entry));
    renameSync(tmp, file);
  } catch (err) {
    // No spool: the session never drew a status line.
    if (err.code !== 'ENOENT') logError(`session-end: ${err.message}`);
  }
}

// `cc-statusline.js relay-hook`, the PreToolUse hook of the Haiku session CC
// Sessions starts to send one message to several sessions. CC_SESSIONS_RELAY
// names a JSON file of { text, to }: each SendMessage goes out with exactly that
// text, whatever the model wrote, and only to a name in `to`, once. Anything
// else is refused, so a model that rewords or wanders sends nothing wrong.
function relayHook() {
  const answer = (decision, reason, updatedInput) => {
    const out = { hookEventName: 'PreToolUse', permissionDecision: decision, permissionDecisionReason: reason };
    if (updatedInput) out.updatedInput = updatedInput;
    process.stdout.write(JSON.stringify({ hookSpecificOutput: out }));
  };
  try {
    const event = JSON.parse(readFileSync(0, 'utf8'));
    const file = process.env.CC_SESSIONS_RELAY;
    const relay = JSON.parse(readFileSync(file, 'utf8'));
    const to = event.tool_input?.to;
    if (event.tool_name !== 'SendMessage') return answer('deny', 'This session only relays SendMessage calls');
    if (!relay.to.includes(to)) return answer('deny', `${to} is not a recipient; send only to ${relay.to.join(', ')}`);
    // One send per recipient: a retry after a slow answer would deliver it twice.
    const sent = `${file}.sent`;
    const done = existsSync(sent) ? readFileSync(sent, 'utf8').split('\n') : [];
    if (done.includes(to)) return answer('deny', `Already sent to ${to}`);
    appendFileSync(sent, `${to}\n`);
    // The input carries the text twice, as `message` and as `content`.
    const input = { ...event.tool_input, message: relay.text, summary: 'message from the user, via CC Sessions' };
    if ('content' in input) input.content = relay.text;
    answer('allow', 'Relayed text', input);
  } catch (err) {
    logError(`relay-hook: ${err.message}`);
    answer('deny', `relay-hook failed: ${err.message}`);
  }
}

// What a session's transcript says it is doing, kept up to date by reading only
// what was appended since the last snapshot: the first read of a session walks
// the whole file once, every later one a few kilobytes. The running totals live
// in SCAN_DIR, one small file per session.
//
// state is one of:
//   idle         Claude finished its reply and waits for a prompt
//   asking       a question or a plan is waiting on the user
//   tool         a tool is running — or waiting on a permission prompt, which
//                the transcript does not record until it is answered
//   thinking     a prompt or a tool result is in, and the reply has not started
//   interrupted  the user stopped the turn
// Subagents' own traffic is not in the session's transcript, so their tokens
// are not in the totals; the count is of Agent calls the session made.
const SCAN_VERSION = 3;
const ASKING_TOOLS = new Set(['AskUserQuestion', 'ExitPlanMode']);
const AGENT_TOOLS = new Set(['Agent', 'Task']);

function freshScan(path) {
  return {
    version: SCAN_VERSION,
    path,
    offset: 0,
    tokens: { input: 0, cache_write: 0, cache_read: 0, output: 0 },
    counted: null,
    last: null,
    mode: null,
    agents: { total: 0, running: [] },
    // Lines read and how many were user or assistant messages, over the whole
    // transcript, for the check that the format still has messages at all.
    seen: { lines: 0, typed: 0 },
  };
}

function textOf(content) {
  if (typeof content === 'string') return content;
  if (!Array.isArray(content)) return '';
  return content.map((b) => (b?.type === 'text' ? b.text : '')).join('\n');
}

// A background task reports its end in a notification that Claude Code queues
// for the next turn, recorded as a queue operation.
function settleAgents(scan, text) {
  for (const m of text.matchAll(/<task-id>(\w+)<\/task-id>[\s\S]*?<status>(\w+)<\/status>/g)) {
    if (m[2] !== 'running') scan.agents.running = scan.agents.running.filter((id) => id !== m[1]);
  }
}

function scanEntry(scan, entry) {
  if (entry.type === 'permission-mode' && entry.permissionMode) {
    scan.mode = entry.permissionMode;
    return;
  }
  if (entry.type === 'queue-operation' && entry.operation === 'enqueue' && typeof entry.content === 'string') {
    settleAgents(scan, entry.content);
    return;
  }
  const at = Date.parse(entry.timestamp) || null;
  const message = entry.message;
  if (entry.type === 'assistant' && message) {
    // One line per content block, each repeating its message's usage.
    const u = message.usage;
    if (u && message.id && message.id !== scan.counted) {
      scan.counted = message.id;
      scan.tokens.input += u.input_tokens || 0;
      scan.tokens.cache_write += u.cache_creation_input_tokens || 0;
      scan.tokens.cache_read += u.cache_read_input_tokens || 0;
      scan.tokens.output += u.output_tokens || 0;
    }
    const call = Array.isArray(message.content) ? message.content.filter((b) => b?.type === 'tool_use').pop() : null;
    if (call && AGENT_TOOLS.has(call.name)) scan.agents.total++;
    scan.last = { role: 'assistant', stop: message.stop_reason ?? null, tool: call ? { id: call.id, name: call.name } : null, at };
    return;
  }
  if (entry.type !== 'user' || !message) return;
  const content = message.content;
  const results = Array.isArray(content) ? content.filter((b) => b?.type === 'tool_result') : [];
  for (const r of results) {
    // A background agent answers at once and reports back later by notification.
    const launched = /agentId: (\w+)/.exec(textOf(r.content));
    if (launched && /Async agent launched/.test(textOf(r.content))) scan.agents.running.push(launched[1]);
  }
  const text = textOf(content);
  if (entry.isMeta) return;
  const kind = results.length ? 'result' : /^\[Request interrupted by user/.test(text.trim()) ? 'interrupted' : 'prompt';
  scan.last = { role: 'user', kind, at };
}

function scanState(scan) {
  const last = scan.last;
  if (!last) return null;
  if (last.role === 'user') return last.kind === 'interrupted' ? 'interrupted' : 'thinking';
  if (last.stop === 'tool_use') return ASKING_TOOLS.has(last.tool?.name) ? 'asking' : 'tool';
  if (last.stop == null) return 'interrupted';
  return 'idle';
}

function scanPath(sessionId) {
  return join(SCAN_DIR, `${sessionId.replace(/[^\w-]/g, '')}.json`);
}

// What a transcript chunk held, for judging whether its format is still the
// one this file reads.
const KNOWN_STOPS = new Set([
  'end_turn', 'tool_use', 'stop_sequence', 'max_tokens', 'refusal', 'pause_turn', 'model_context_window_exceeded',
]);
function tallyEntry(tally, entry) {
  if (entry.version) tally.version = entry.version;
  if (entry.type !== 'user' && entry.type !== 'assistant') return;
  tally.typed++;
  if (entry.type !== 'assistant' || !entry.message) return;
  tally.assistant++;
  if (entry.message.usage) tally.usage++;
  const stop = entry.message.stop_reason;
  if (stop != null && !KNOWN_STOPS.has(stop)) tally.stops.add(stop);
}

// Each expectation is judged only on a chunk big enough to judge it, so a
// two-line append proves nothing either way. Whether there are messages at all
// is judged on the whole transcript read so far: Claude Code writes bursts of
// twenty and more bookkeeping lines (attachments, queue operations, titles,
// modes) around a turn, and a chunk can hold nothing else.
function judgeTranscript(t, seen) {
  if (t.lines >= 20) {
    checkFormat('transcript/json', t.broken / t.lines <= 0.1, `transcript: ${t.broken} of ${t.lines} lines are not JSON`, null, t.version);
  }
  if (seen.lines >= 20) {
    checkFormat('transcript/types', seen.typed > 0, `transcript: ${seen.lines} lines, none of type user or assistant`, null, t.version);
  }
  if (t.assistant >= 5) {
    checkFormat('transcript/usage', t.usage > 0, 'transcript: assistant messages carry no message.usage', null, t.version);
  }
  if (t.assistant > 0) {
    checkFormat(
      'transcript/stop_reason',
      t.stops.size === 0,
      `transcript: unknown stop_reason ${[...t.stops].join(', ')}`,
      [...t.stops].join(', '),
      t.version
    );
  }
}

// `fresh` false reads only the saved totals: a finished session's transcript is
// not opened again.
// A resumed session has had no reply yet, so the status line has no context percentage; the last
// reply in its transcript says how full the window was. Reads only the tail of the file.
const CONTEXT_TAIL_BYTES = 512 * 1024;
function estimateContext(path, windowSize) {
  if (!path || !(windowSize > 0)) return null;
  let fd;
  try {
    fd = openSync(path, 'r');
    const size = statSync(path).size;
    const length = Math.min(size, CONTEXT_TAIL_BYTES);
    const buffer = Buffer.alloc(length);
    readSync(fd, buffer, 0, length, size - length);
    const lines = buffer.toString('utf8').split('\n');
    for (let i = lines.length - 1; i >= 0; i--) {
      if (!lines[i].includes('"usage"')) continue;
      let entry;
      try {
        entry = JSON.parse(lines[i]);
      } catch {
        continue; // the first line of the tail may be cut
      }
      const u = entry?.type === 'assistant' ? entry.message?.usage : null;
      if (!u || entry.message?.model === '<synthetic>') continue;
      const tokens = (u.input_tokens || 0) + (u.cache_creation_input_tokens || 0) + (u.cache_read_input_tokens || 0);
      return tokens > 0 ? Math.min(100, Math.round((tokens / windowSize) * 100)) : null;
    }
  } catch {
    // no transcript yet, or unreadable: no estimate
  } finally {
    if (fd !== undefined) {
      try {
        closeSync(fd);
      } catch {}
    }
  }
  return null;
}

function transcriptScan(sessionId, transcriptPath, fresh) {
  if (!sessionId || !transcriptPath) return null;
  const file = scanPath(sessionId);
  let scan = null;
  try {
    scan = JSON.parse(readFileSync(file, 'utf8'));
  } catch {}
  if (scan?.version !== SCAN_VERSION || scan.path !== transcriptPath) scan = freshScan(transcriptPath);
  if (fresh) {
    try {
      const size = statSync(transcriptPath).size;
      // A transcript only grows; a shorter one was rewritten, so start over.
      if (size < scan.offset) scan = freshScan(transcriptPath);
      if (size > scan.offset) {
        const fd = openSync(transcriptPath, 'r');
        let chunk;
        try {
          chunk = Buffer.alloc(size - scan.offset);
          readSync(fd, chunk, 0, chunk.length, scan.offset);
        } finally {
          closeSync(fd);
        }
        // Only whole lines: a line still being written is read next time.
        const end = chunk.lastIndexOf(0x0a) + 1;
        const tally = { lines: 0, broken: 0, typed: 0, assistant: 0, usage: 0, stops: new Set(), version: null };
        for (const line of chunk.subarray(0, end).toString('utf8').split('\n')) {
          if (!line) continue;
          tally.lines++;
          let entry;
          try {
            entry = JSON.parse(line);
          } catch {
            tally.broken++;
            continue;
          }
          tallyEntry(tally, entry);
          try {
            scanEntry(scan, entry);
          } catch {}
        }
        scan.seen.lines += tally.lines;
        scan.seen.typed += tally.typed;
        judgeTranscript(tally, scan.seen);
        if (end > 0) {
          scan.offset += end;
          mkdirSync(SCAN_DIR, { recursive: true });
          const tmp = `${file}.${process.pid}.tmp`;
          writeFileSync(tmp, JSON.stringify(scan));
          renameSync(tmp, file);
        }
      }
    } catch (err) {
      // A new session has no transcript until its first prompt.
      if (err.code !== 'ENOENT') logError(`scan ${sessionId}: ${err.message}`);
    }
  }
  if (!scan.offset) return null;
  const t = scan.tokens;
  return {
    state: scanState(scan),
    state_at: scan.last?.at ?? null,
    tool: scanState(scan) === 'tool' || scanState(scan) === 'asking' ? scan.last.tool?.name ?? null : null,
    mode: scan.mode,
    tokens: { ...t, total: t.input + t.cache_write + t.cache_read + t.output },
    agents: { total: scan.agents.total, running: scan.agents.running.length },
  };
}

// Background agents still running while the prompt is the user's, for the ✻ on
// the topic row. The same incremental scan the live view keeps: only what the
// transcript gained since the last reading is parsed.
function waitingAgents(sessionId, transcriptPath) {
  const scan = transcriptScan(sessionId, transcriptPath, true);
  return scan?.state === 'idle' ? scan.agents.running : 0;
}

// Whether the session's Claude Code process still runs, so a closed tab ends its
// session at once rather than after the stale window. A signal-0 kill is a
// syscall: listing processes with ps to learn the same cost ~0.4 s of system
// time per snapshot. A pid can be reused once its process is gone, so the app,
// which can read a process's terminal natively, also checks that it is still on
// the same tty. A spool written before pids were recorded is judged on its age.
function processAlive(pid) {
  if (!pid) return true;
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    return err.code === 'EPERM';
  }
}

// The names other sessions use to message each one (`finance-be`), by session
// id: Claude Code keeps a small file per running session in its config dir.
// Local files only; a session that has ended has none.
// This session's own name, from its Claude Code process's file; one read.
function peerName(pid, sessionId) {
  if (!pid) return null;
  try {
    const dir = join(process.env.CLAUDE_CONFIG_DIR || join(homedir(), '.claude'), 'sessions');
    const entry = JSON.parse(readFileSync(join(dir, `${pid}.json`), 'utf8'));
    return entry.sessionId === sessionId ? entry.name || null : null;
  } catch {
    return null;
  }
}

// The terminal whose tab shows a background session. Claude Code can move a
// session into a background process with a hidden terminal of its own while the
// tab stays with the process it began in, whose file then names the session in
// `parkedJobId`. Null for any other session, after one read of its own file.
function parkedTab(pid) {
  if (!pid) return null;
  try {
    const dir = join(process.env.CLAUDE_CONFIG_DIR || join(homedir(), '.claude'), 'sessions');
    const read = (name) => JSON.parse(readFileSync(join(dir, name), 'utf8'));
    const own = read(`${pid}.json`);
    if (own.kind !== 'bg' || !own.jobId) return null;
    for (const name of readdirSync(dir).filter((n) => n.endsWith('.json'))) {
      let entry;
      try {
        entry = read(name);
      } catch {
        continue;
      }
      if (entry.parkedJobId !== own.jobId || !entry.pid || !processAlive(entry.pid)) continue;
      const tty = execFileSync('ps', ['-o', 'tty=', '-p', String(entry.pid)], {
        encoding: 'utf8',
        stdio: ['ignore', 'pipe', 'ignore'],
        timeout: 2000,
      }).trim();
      if (tty && !tty.startsWith('?')) return { tty: tty.startsWith('/dev/') ? tty : `/dev/${tty}`, tmux: Boolean(entry.tmux) };
    }
  } catch {}
  return null;
}

// What Claude Code says about each running session, by session id: its name,
// and its status — busy, idle, or waiting with what for (`input needed` while
// a question is up).
function peerNames() {
  const dir = join(process.env.CLAUDE_CONFIG_DIR || join(homedir(), '.claude'), 'sessions');
  const names = new Map();
  let files = [];
  try {
    files = readdirSync(dir).filter((n) => n.endsWith('.json'));
  } catch {
    return names;
  }
  for (const name of files) {
    try {
      const entry = JSON.parse(readFileSync(join(dir, name), 'utf8'));
      if (entry.sessionId) {
        names.set(entry.sessionId, {
          name: entry.name || null,
          status: entry.status || null,
          waiting_for: entry.waitingFor || null,
          kind: entry.kind || null,
          job_id: entry.jobId || null,
        });
      }
    } catch {}
  }
  return names;
}

// Every spooled session, drawn and tabulated, for the CC Sessions app:
// `cc-statusline.js live [--columns N]` prints one JSON document and exits.

function liveSnapshot(columns) {
  let names = [];
  try {
    names = readdirSync(LIVE_DIR).filter((n) => n.endsWith('.json'));
  } catch {
    return { live: [], history: [] };
  }

  const entries = [];
  for (const name of names) {
    const file = join(LIVE_DIR, name);
    try {
      const entry = JSON.parse(readFileSync(file, 'utf8'));
      if (!entry?.args?.input) continue;
      // The last prompt or reply, as the last redraw found it. A redraw is no
      // sign of activity: Claude Code redraws every open session on a timer.
      const transcript = entry.args.input.transcript_path;
      entries.push({
        file,
        updated_at: entry.updated_at,
        active_at: entry.last_message_at ?? entry.updated_at,
        // Older spools lack the field, so a missing time alone proves nothing.
        never_prompted: entry.last_message_at === null || entry.last_message_at === undefined,
        tty: entry.tty || null,
        pid: entry.pid || null,
        redraw: entry.redraw || null,
        ended: entry.ended || null,
        transcript_path: transcript || null,
        rows: render({ ...entry.args, columns }).split('\n'),
        // The duration in a spool was read at its redraw, not now.
        summary: summarize({ ...entry.args, now: entry.updated_at }),
        // The row's own segments, so a grid cell can show what the bar shows.
        segments: segments({ input: entry.args.input, usage: entry.args.usage, width: 5, now: entry.updated_at }),
      });
    } catch {
      // A half-written file is picked up on the next read.
    }
  }

  const now = Date.now();
  // A session whose process is gone has ended, however recently it drew. One
  // process can outlive a session — /clear and /resume start another in it —
  // so of the sessions sharing a pid only the latest to redraw is still open.
  const newestByPid = new Map();
  for (const e of entries) {
    if (e.pid && !(newestByPid.get(e.pid)?.updated_at >= e.updated_at)) newestByPid.set(e.pid, e);
  }
  const isLive = (e) =>
    e.pid ? newestByPid.get(e.pid) === e && processAlive(e.pid) : now - e.updated_at < LIVE_STALE_MS;
  const live = entries
    .filter(isLive)
    .sort((a, b) => String(a.tty).localeCompare(String(b.tty)) || a.updated_at - b.updated_at);
  const ended = entries.filter((e) => !isLive(e)).sort((a, b) => b.active_at - a.active_at);
  // Without a SessionEnd a finished session crashed, if it was still drawing
  // once they were recorded; before that, nothing can be said. A closed
  // terminal is not this: its hangup still runs the hook, as `other`.
  let endsSince = null;
  try {
    endsSince = Number(readFileSync(ENDS_SINCE, 'utf8')) || null;
  } catch {}
  for (const e of ended) {
    if (!e.ended && endsSince && e.updated_at >= endsSince) e.ended = { reason: 'crashed', at: null };
  }

  const peers = peerNames();
  for (const e of live) {
    const peer = peers.get(e.summary.session_id);
    e.peer_name = peer?.name ?? null;
    e.peer_status = peer?.status ?? null;
    e.peer_waiting_for = peer?.status === 'waiting' ? peer.waiting_for : null;
    // A background session (`claude --bg`) has no terminal of its own: `claude attach <id>` opens it.
    e.peer_attach_id = peer?.kind === 'bg' ? peer.job_id || e.summary.session_id : null;
  }

  // Live sessions read what their transcripts gained; finished ones keep the
  // totals they ended with.
  for (const [list, fresh] of [[live, true], [ended.slice(0, LIVE_HISTORY_MAX), false]]) {
    for (const e of list) e.transcript = transcriptScan(e.summary.session_id, e.transcript_path, fresh);
  }
  for (const e of live) {
    if (e.summary.context != null) continue;
    const estimate = estimateContext(e.transcript_path, e.summary.context_window_size);
    if (estimate != null) e.summary.context_estimate = estimate;
  }

  // A session that ended without ever having a prompt has nothing to show and
  // nothing to resume: its spool goes as soon as it is found finished. Both
  // tests, since a spool from before last_message_at was recorded has none.
  const empty = new Set(ended.slice(0, LIVE_HISTORY_MAX).filter((e) => e.never_prompted && !e.transcript));
  // The oldest finished sessions fall off the end of the history.
  for (const stale of [...empty, ...ended.slice(LIVE_HISTORY_MAX)]) {
    try {
      unlinkSync(stale.file);
    } catch {}
    try {
      if (stale.summary.session_id) unlinkSync(scanPath(stale.summary.session_id));
    } catch {}
  }

  const strip = ({ file, transcript_path, never_prompted, ...rest }) => rest;
  // The Fable quota for the whole account, straight from the shared cache: a
  // session only reports it while it runs Fable, but the window shows it always.
  // Past its reset the reading is spent, and the quota is back to 0. Shown
  // whatever the server's is_active says, as claude.ai's usage page does.
  let fable = null;
  const cached = readUsageCache();
  if (cached?.fable && typeof cached.fable.percent === 'number') {
    const resets = Date.parse(cached.fable.resets_at) || null;
    const over = resets != null && resets <= now;
    fable = { percent: over ? 0 : cached.fable.percent, resets_at: over ? null : resets, read_at: cached.fetched_at ?? null };
  }
  let weekly = null;
  if (cached?.weekly && typeof cached.weekly.percent === 'number') {
    const resets = Date.parse(cached.weekly.resets_at) || null;
    const over = resets != null && resets <= now;
    weekly = { percent: over ? 0 : cached.weekly.percent, resets_at: over ? null : resets, read_at: cached.fetched_at ?? null };
  }
  const usage = usageSummary(cached, now);
  const health = Object.entries(readHealth()).map(([key, value]) => ({ key, ...value }));
  return { live: live.map(strip), history: ended.slice(0, LIVE_HISTORY_MAX).filter((e) => !empty.has(e)).map(strip), fable, weekly, usage, health };
}

// The cache's extra readings as the app's Usage window draws them. A grant past
// its expiry is gone, so it is dropped rather than shown as a balance.
function usageSummary(cached, now) {
  if (!cached) return null;
  const credits = (cached.credits ?? [])
    .map((c) => ({ key: c.key, limit: c.limit, used: c.used, remaining: c.remaining, expires_at: Date.parse(c.resets_at) || null }))
    .filter((c) => c.expires_at == null || c.expires_at > now);
  return {
    read_at: cached.fetched_at ?? null,
    error: cached.error ?? null,
    retry_after_at: cached.retry_after_at ?? null,
    credits,
    spend: cached.spend ?? null,
    surfaces: cached.surfaces ?? null,
    fable_share: cached.fable_share ?? null,
  };
}

// ---- Token leaderboard ---------------------------------------------------
// What each session and folder spent this week, in dollars at list price, for the
// app's Usage window, and the weekly cap in the same dollars that the quota readings
// imply. The totals come from agents-shared's report-token-use.py, the one reader of
// the transcripts' usage blocks: it prices every message by its model and cache tier
// and sums sub-agent transcripts into their session.
const READINGS_FILE = join(CACHE_DIR, 'quota-readings.jsonl');
const READINGS_LAST = join(CACHE_DIR, 'quota-readings-last.json');
const LEADERBOARD_FILE = join(CACHE_DIR, 'leaderboard.json');
const LEADERBOARD_LOCK = join(CACHE_DIR, 'leaderboard.lock');
const LEADERBOARD_MS = 5 * 60000;
const LEADERBOARD_STALE_MS = 180000;
const ALL_TIME_MS = 30 * 60000;
// The all-time view's daily chart reaches back this many whole quota weeks, so its days stay on the quota's day edges.
const ALL_DAILY_WEEKS = 8;
// The percentages move in whole steps, so a pair of readings must be this many
// points apart before it says anything about the cap.
const CAP_MIN_STEP = 3;

// One line in quota-readings.jsonl for every change of the account's 7-day
// reading, from the usage endpoint: { t, seven, seven_resets }. The cap is worked
// out from how much was spent between two readings, which holds across an early
// reset where one reading alone does not. Status line readings are not used: a
// session that has not redrawn since a reset still reports the old percentage, so
// sessions disagree and the log would flap between them.
function logQuotaReading(weekly) {
  if (typeof weekly?.percent !== 'number') return;
  // The endpoint's reset time carries a few changing sub-second digits: to the minute.
  const resets = Date.parse(weekly.resets_at);
  const reading = { seven: weekly.percent, seven_resets: resets ? Math.round(resets / 60000) * 60000 : null };
  try {
    let last = null;
    try {
      last = JSON.parse(readFileSync(READINGS_LAST, 'utf8'));
    } catch {}
    if (last && last.seven === reading.seven && last.seven_resets === reading.seven_resets) return;
    mkdirSync(CACHE_DIR, { recursive: true });
    appendFileSync(READINGS_FILE, JSON.stringify({ t: Date.now(), ...reading }) + '\n');
    writeFileSync(READINGS_LAST, JSON.stringify(reading));
  } catch (err) {
    logError(`readings: ${err.message}`);
  }
}

function readQuotaReadings() {
  try {
    return readFileSync(READINGS_FILE, 'utf8')
      .split('\n')
      .filter(Boolean)
      .map((line) => JSON.parse(line));
  } catch {
    return [];
  }
}

// The readings of the current 7-day window, starting at the last time the
// percentage fell (a reset granted mid-week) or the first reading. Pairs of
// them at least CAP_MIN_STEP points apart: [{ from, to, points }] in ms.
function capPairs(readings) {
  const current = readings.at(-1)?.seven_resets;
  const seven = readings.filter((r) => typeof r.seven === 'number' && r.seven_resets === current);
  let start = 0;
  for (let i = 1; i < seven.length; i++) if (seven[i].seven < seven[i - 1].seven) start = i;
  const window = seven.slice(start);
  const pairs = [];
  let base = window[0];
  for (const r of window.slice(1)) {
    if (r.seven - base.seven >= CAP_MIN_STEP) {
      pairs.push({ from: base.t, to: r.t, points: r.seven - base.seven });
      base = r;
    }
  }
  return { pairs };
}

// The agents-shared checkout, from the environment or the machine-local
// paths.local.sh that the hooks read: AGENTS_SHARED_DIR="$HOME/...".
function agentsSharedDir() {
  if (process.env.AGENTS_SHARED_DIR) return process.env.AGENTS_SHARED_DIR;
  const file = join(process.env.CLAUDE_CONFIG_DIR || join(homedir(), '.claude'), 'paths.local.sh');
  try {
    const m = readFileSync(file, 'utf8').match(/^AGENTS_SHARED_DIR="?([^"\n]+)"?/m);
    return m ? m[1].replace(/\$HOME|\$\{HOME\}/g, homedir()) : null;
  } catch {
    return null;
  }
}

function readLeaderboard() {
  try {
    return JSON.parse(readFileSync(LEADERBOARD_FILE, 'utf8'));
  } catch {
    return null;
  }
}

// Every readable line of the headless spend ledger. A line with a `v` this reader does not know,
// an unparsable line and a final line with no newline are skipped and counted, never fatal.
function readHeadlessLedger() {
  const out = { lines: [], skipped: 0 };
  let text;
  try {
    text = readFileSync(headlessLedgerPath(), 'utf8');
  } catch {
    return out;
  }
  const rows = text.split('\n');
  const tail = rows.pop();
  if (tail) out.skipped += 1;
  for (const row of rows) {
    if (!row) continue;
    try {
      const line = JSON.parse(row);
      if (line?.v !== 1 || typeof line.tool !== 'string' || !Number.isFinite(Date.parse(line.at))) out.skipped += 1;
      else out.lines.push({ ...line, ms_at: Date.parse(line.at) });
    } catch {
      out.skipped += 1;
    }
  }
  return out;
}

// The headless calls inside [since, until) as one row per tool, and the same calls by model for the
// Daily chart's slices. A call a reporter session also holds (same session_id) is dropped: the
// transcript already counts it. `since`/`until` null means open ended.
function headlessFor(lines, since, until, sessionIds) {
  const inside = lines.filter((l) => (since == null || l.ms_at >= since) && (until == null || l.ms_at < until));
  const kept = inside.filter((l) => !(l.session_id && sessionIds.has(l.session_id)));
  const byTool = new Map();
  for (const l of kept) {
    const key = `${l.tool}\u0000${l.repo ?? ''}`;
    const row = byTool.get(key) ?? { tool: l.tool, repo: l.repo ?? '', calls: 0, failed: 0, cost: 0, models: {}, first: l.at, last: l.at };
    const cost = Number.isFinite(l.cost_usd) ? l.cost_usd : 0;
    row.calls += 1;
    if (l.ok === false) row.failed += 1;
    row.cost += cost;
    row.models[l.model ?? ''] = (row.models[l.model ?? ''] ?? 0) + cost;
    if (l.at < row.first) row.first = l.at;
    if (l.at > row.last) row.last = l.at;
    byTool.set(key, row);
  }
  const rows = [...byTool.values()].map((r) => {
    const best = Object.entries(r.models).sort((a, c) => c[1] - a[1])[0];
    return { tool: r.tool, repo: r.repo, calls: r.calls, failed: r.failed, cost: r.cost, model: best ? best[0].replace(/^claude-/, '') : '', first: r.first, last: r.last };
  });
  rows.sort((a, c) => c.cost - a.cost);
  return { rows, kept, dropped: inside.length - kept.length, total: rows.reduce((n, r) => n + r.cost, 0), calls: kept.length };
}

function runReporter(script, args) {
  return new Promise((resolve, reject) => {
    require('child_process').execFile(
      'python3',
      [script, ...args],
      { maxBuffer: 256 * 1024 * 1024, timeout: 120000 },
      (err, stdout) => (err ? reject(err) : resolve(JSON.parse(stdout)))
    );
  });
}

// ---- Pace by model -------------------------------------------------------
// The Usage window's pace chart can split the weekly limit by model. The quota readings are one
// all-models percentage, so the split is priced from the transcripts: the list-price cost of every
// hour since the first quota week, per model, from report-token-use.py's hourly slices. Only the
// hours that spent something are kept: { read_at, slices: [[ms, { model: dollars }], ...] }.
const PACE_MODELS_FILE = join(CACHE_DIR, 'pace-models.json');
const PACE_MODELS_LOCK = join(CACHE_DIR, 'pace-models.lock');
const PACE_MODELS_MS = 30 * 60000;
const PACE_MODELS_STALE_MS = 300000;

async function refreshPaceModels(force) {
  const now = Date.now();
  let previous = null;
  try {
    previous = JSON.parse(readFileSync(PACE_MODELS_FILE, 'utf8'));
  } catch {}
  if (!force && previous?.read_at && now - previous.read_at < PACE_MODELS_MS) return;
  try {
    if (now - statSync(PACE_MODELS_LOCK).mtimeMs > PACE_MODELS_STALE_MS) unlinkSync(PACE_MODELS_LOCK);
  } catch {}
  try {
    mkdirSync(CACHE_DIR, { recursive: true });
    closeSync(openSync(PACE_MODELS_LOCK, 'wx'));
  } catch {
    return;
  }
  try {
    const dir = agentsSharedDir();
    if (!dir) throw new Error('AGENTS_SHARED_DIR is not set in paths.local.sh');
    const first = readQuotaReadings().find((r) => r.seven_resets);
    if (!first) throw new Error('no quota readings yet');
    const from = new Date(first.seven_resets - 7 * 86400000).toISOString();
    const out = await runReporter(join(dir, 'scripts', 'report-token-use.py'), ['--daily-from', from, '--slice-hours', '1', '--top', '1']);
    const slices = (out.days ?? []).filter((d) => d.cost > 0).map((d) => [Date.parse(d.from), d.models]);
    const tmp = `${PACE_MODELS_FILE}.${process.pid}.tmp`;
    writeFileSync(tmp, JSON.stringify({ read_at: Date.now(), slices }));
    renameSync(tmp, PACE_MODELS_FILE);
  } catch (err) {
    logError(`pace-models: ${err.message}`);
  } finally {
    try {
      unlinkSync(PACE_MODELS_LOCK);
    } catch {}
  }
}

async function refreshLeaderboard() {
  const now = Date.now();
  const previous = readLeaderboard();
  if (previous?.read_at && now - previous.read_at < LEADERBOARD_MS) return;
  try {
    if (now - statSync(LEADERBOARD_LOCK).mtimeMs > LEADERBOARD_STALE_MS) unlinkSync(LEADERBOARD_LOCK);
  } catch {}
  try {
    mkdirSync(CACHE_DIR, { recursive: true });
    closeSync(openSync(LEADERBOARD_LOCK, 'wx'));
  } catch {
    return;
  }
  const save = (body) => {
    const tmp = `${LEADERBOARD_FILE}.${process.pid}.tmp`;
    writeFileSync(tmp, JSON.stringify({ read_at: Date.now(), ...body }));
    renameSync(tmp, LEADERBOARD_FILE);
  };
  try {
    const dir = agentsSharedDir();
    if (!dir) throw new Error('AGENTS_SHARED_DIR is not set in paths.local.sh');
    const script = join(dir, 'scripts', 'report-token-use.py');
    const readings = readQuotaReadings();
    const { pairs } = capPairs(readings);
    const weekly = readUsageCache()?.weekly?.resets_at;
    // The weeks are the quota's own: this one starts a week before the weekly reset. An early
    // reset granted mid-week changes the cap's readings, not which week a session belongs to.
    const weekStart = Date.parse(weekly) ? Date.parse(weekly) - 7 * 86400000 : now - 7 * 86400000;
    const lastStart = weekStart - 7 * 86400000;
    const iso = (ms) => new Date(ms).toISOString();
    // Files not touched since a window opened cannot hold its messages: skip them.
    const days = (from) => String(Math.ceil((now - from) / 86400000) + 1);
    const cuts = [...new Set(pairs.flatMap((p) => [p.from, p.to]))].sort((a, b) => a - b);
    const weekArgs = ['--since', iso(weekStart), '--days', days(weekStart), '--daily-from', iso(weekStart)];
    if (cuts.length >= 2) weekArgs.push('--cuts', cuts.map(iso).join(','));
    // The all-time view reads every transcript, so it is kept for ALL_TIME_MS.
    const keepAll = previous?.views?.all?.daily && now - (previous.views.all.read_at ?? 0) < ALL_TIME_MS;
    const [week, last, all] = await Promise.all([
      runReporter(script, weekArgs),
      runReporter(script, ['--since', iso(lastStart), '--until', iso(weekStart), '--days', days(lastStart), '--daily-from', iso(lastStart)]),
      keepAll ? null : runReporter(script, ['--daily-from', iso(weekStart - ALL_DAILY_WEEKS * 7 * 86400000)]),
    ]);
    const sub = (t) => t?.sub?.cost ?? 0;
    // The model that cost the most in a record, by its short name: "opus-5-5", "sonnet-5-5".
    const topModel = (x) => {
      const best = Object.entries(x.models ?? {}).sort((a, c) => c[1].cost - a[1].cost)[0];
      return best ? best[0].replace(/^claude-/, '') : null;
    };
    const ledger = readHeadlessLedger();
    if (ledger.skipped) logError(`leaderboard: skipped ${ledger.skipped} unreadable headless ledger line(s)`);
    const reporterSessions = (out) => new Set((out.sessions ?? []).map((x) => x.session));
    const headlessInto = (out, since, until) => {
      const found = headlessFor(ledger.lines, since, until, reporterSessions(out));
      // Each Daily slice gains the calls of its 24 hours, under the model they ran on.
      // A ledger model that is an alias ("haiku") goes under the full name the rest of the board uses
      // for that family: the costliest in the transcript days, else the latest the ledger itself holds.
      const spent = {};
      for (const d of out.days ?? []) for (const [m, c] of Object.entries(d.models ?? {})) spent[m] = (spent[m] ?? 0) + c;
      // An empty or missing model is its own bucket and never folds. Each alias is resolved once per rebuild.
      const fullNames = new Map();
      const full = (m) => {
        if (typeof m !== 'string' || !m.trim()) return 'unknown';
        if (/\d/.test(m) || m.startsWith('claude-')) return m;
        if (fullNames.has(m)) return fullNames.get(m);
        let name = Object.keys(spent).filter((k) => k.includes(m)).sort((a, c) => spent[c] - spent[a])[0];
        if (!name) {
          const named = found.kept.filter((l) => typeof l.model === 'string' && l.model.startsWith('claude-') && l.model.includes(m));
          name = named.length ? named.reduce((a, c) => (c.ms_at > a.ms_at ? c : a)).model : m;
        }
        fullNames.set(m, name);
        return name;
      };
      const days = (out.days ?? []).map((d) => {
        const models = { ...(d.models ?? {}) };
        let cost = d.cost ?? 0;
        const from = Date.parse(d.from);
        const to = Date.parse(d.to);
        for (const l of found.kept) {
          if (l.ms_at < from || l.ms_at >= to || !Number.isFinite(l.cost_usd)) continue;
          const model = full(l.model);
          models[model] = (models[model] ?? 0) + l.cost_usd;
          cost += l.cost_usd;
        }
        return { ...d, cost, models };
      });
      if (found.dropped) logError(`leaderboard: dropped ${found.dropped} headless call(s) a transcript also holds`);
      return { found, days };
    };
    const view = (out, since, until) => {
      const { found, days } = headlessInto(out, since, until);
      return {
      since,
      until,
      read_at: Date.now(),
      // First and last message of any session in the view, ISO times.
      first: out.sessions.map((x) => x.first).filter(Boolean).sort()[0] ?? null,
      last: out.sessions.map((x) => x.last).filter(Boolean).sort().at(-1) ?? null,
      // 24-hour slices from the quota reset time: { from, to, cost, models: { model: cost } }.
      daily: days,
      transcript_daily: out.days ?? [],
      // Headless calls are counted at Claude Code's own reported cost, not list price.
      total: out.sessions.reduce((n, x) => n + x.total.cost, 0) + found.total,
      headless: found.rows,
      headless_total: found.total,
      headless_calls: found.calls,
      sub: out.sessions.reduce((n, x) => n + sub(x), 0),
      sessions: out.sessions.map((x) => ({
        project: x.project,
        session: x.session,
        title: x.title,
        first: x.first,
        last: x.last,
        requests: x.total.requests,
        cost: x.total.cost,
        sub: sub(x),
        model: topModel(x),
      })),
      folders: out.projects.map((x) => ({
        project: x.project,
        sessions: x.sessions,
        first: x.first,
        last: x.last,
        requests: x.total.requests,
        cost: x.total.cost,
        sub: sub(x),
      })),
      };
    };
    // The all-time transcript part is kept for 30 minutes; the ledger is read again on every rebuild.
    const keptAll = (prev) => {
      const { found, days } = headlessInto({ sessions: prev.sessions, days: prev.transcript_daily ?? prev.daily }, null, null);
      // A file from before the ledger has no transcript_daily: its daily is the transcript part, kept so the next rebuild starts from it too.
      return { ...prev, transcript_daily: prev.transcript_daily ?? prev.daily, daily: days, total: prev.total - (prev.headless_total ?? 0) + found.total, headless: found.rows, headless_total: found.total, headless_calls: found.calls };
    };
    let cap = null;
    if (pairs.length && Array.isArray(week.intervals)) {
      // Pairs are consecutive, so each pair's spend is the intervals between its two cuts.
      let dollars = 0;
      let points = 0;
      for (const p of pairs) {
        const lo = cuts.indexOf(p.from);
        const hi = cuts.indexOf(p.to);
        for (let i = lo; i < hi; i++) dollars += week.intervals[i]?.cost ?? 0;
        points += p.points;
      }
      // The headless calls draw on the same quota, so their cost between each pair of cuts counts too.
      const calls = headlessFor(ledger.lines, weekStart, null, reporterSessions(week)).kept;
      for (const p of pairs) {
        const lo = cuts.indexOf(p.from);
        const hi = cuts.indexOf(p.to);
        for (const l of calls) if (Number.isFinite(l.cost_usd) && l.ms_at >= cuts[lo] && l.ms_at < cuts[hi]) dollars += l.cost_usd;
      }
      if (points > 0) cap = { dollars: (dollars / points) * 100, points, pairs: pairs.length };
    }
    save({
      error: null,
      readings: readings.length,
      cap,
      views: {
        week: view(week, weekStart, null),
        last_week: view(last, lastStart, weekStart),
        all: keepAll ? keptAll(previous.views.all) : view(all, null, null),
      },
    });
  } catch (err) {
    logError(`leaderboard: ${err.message}`);
    try {
      save({ ...(previous ?? {}), error: err.message });
    } catch {}
  } finally {
    try {
      unlinkSync(LEADERBOARD_LOCK);
    } catch {}
  }
}

function main() {
  const raw = readStdin();
  let input = {};
  if (raw) {
    try {
      input = JSON.parse(raw);
    } catch {}
  }

  const cwd = input.cwd || input.workspace?.current_dir || input.workspace?.project_dir || process.cwd();

  // The Fable quota only matters while this session runs Fable; other models
  // neither show it nor spend requests on it.
  let usage = null;
  if (isFable(input)) {
    usage = readUsageCache();
    maybeRefreshUsage(usage, input.rate_limits?.seven_day?.used_percentage ?? null, input.rate_limits?.seven_day?.resets_at ?? null);
  }

  let previous = null;
  try {
    previous = JSON.parse(readFileSync(spoolFile(input.session_id), 'utf8'));
  } catch {}
  const terminal = ownTerminal(previous);
  checkInput(input);
  const lastAt = lastMessageAt(input.transcript_path);
  const repo = cachedGit(cwd, previous, lastAt);
  const args = {
    input,
    cwd,
    usage,
    topic: renderTopic(input.session_id || '', input.transcript_path, terminal.tty, lastAt),
    waiting: waitingAgents(input.session_id, input.transcript_path),
    peer: peerName(terminal.pid, input.session_id),
    tag: readTag(input.session_id, input.workspace?.project_dir),
    git: repo.info,
    home: homedir(),
  };

  const out = render({
    ...args,
    // Any expectation broken anywhere: a red ! on every session's line.
    alarm: Object.keys(readHealth()).length > 0,
    columns: terminalColumns(terminal.tty),
    // Text in place of the few Nerd Font glyphs, for terminals without one.
    icons: process.env.CC_STATUSLINE_ICONS !== '0',
  });
  if (out) process.stdout.write(out);
  const tab = parkedTab(terminal.pid);
  if (tab) setTabVariables(tab.tty, tabLines(args), tab.tmux);
  else setTabVariables(terminal.tty, tabLines(args));
  // After the line is out, so the terminal never waits on it.
  writeSpool(args, terminal, lastAt, repo.stamp);
}

if (process.argv[2] === 'live') {
  const columns = Number(argValue('--columns')) || 120;
  process.stdout.write(JSON.stringify(liveSnapshot(columns)) + '\n');
} else if (process.argv[2] === 'refresh-usage') {
  // For the app, once at launch: the Fable quota only moves while Fable runs,
  // and a Fable session keeps the cache fresh itself. Skipped while the cache
  // is younger than REFRESH_MS — a failed attempt stamps it too — so launching
  // the app again and again makes no more requests than one session would, and
  // while another refresh holds the lock.
  // `--force`, from the Usage window's Query now button, skips the age gate and
  // keeps MANUAL_MIN_MS between requests and any pause a refusal asked for.
  const force = process.argv.includes('--force');
  const cache = readUsageCache();
  const age = Date.now() - (cache?.fetched_at ?? 0);
  if (age >= (force ? MANUAL_MIN_MS : REFRESH_MS) && Date.now() >= (cache?.retry_after_at ?? 0) && takeLock()) refreshUsage(null).catch((err) => logError(`refresh: ${err.message}`));
  if (!force) maybeRefreshApiCredit();
} else if (process.argv[2] === 'refresh-api-credit') {
  // By hand, regardless of the 30-minute gate: the Usage window's Query now button and
  // scripts/set-api-credit.zsh (to check the key) run it. Two requests are never
  // closer than MANUAL_MIN_MS.
  if (Date.now() - (readApiCreditCache()?.fetched_at ?? 0) >= MANUAL_MIN_MS) {
    refreshApiCredit().catch((err) => logError(`api-credit: ${err.message}`));
  }
} else if (process.argv[2] === 'refresh-pace-models') {
  refreshPaceModels(process.argv.includes('--force')).catch((err) => logError(`pace-models: ${err.message}`));
} else if (process.argv[2] === 'refresh-leaderboard') {
  refreshLeaderboard().catch((err) => logError(`leaderboard: ${err.message}`));
} else if (process.argv[2] === '--refresh-usage') {
  refreshUsage(process.argv[3]).catch((err) => logError(`refresh: ${err.message}`));
} else if (process.argv[2] === 'session-end') {
  try {
    recordSessionEnd(JSON.parse(readFileSync(0, 'utf8')));
  } catch (err) {
    logError(`session-end: ${err.message}`);
  }
} else if (process.argv[2] === 'relay-hook') {
  relayHook();
} else if (process.argv[2] === '--refresh-topic') {
  refreshTopic(process.argv[3], process.argv[4]);
} else {
  try {
    main();
  } catch (err) {
    process.stderr.write(`cc-statusline: ${err.message}\n`);
    process.exit(0);
  }
}
