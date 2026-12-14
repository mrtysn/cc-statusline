#!/bin/zsh
# DESC: Test the headless spend ledger: the topic call's line, an unwritable ledger, the Leaderboard's headless rows (stand-in claude, no model call)
set -euo pipefail

repo=${0:A:h:h}
script=$repo/cc-statusline.js
export CC_STATUSLINE_TABS=0  # sample input must not label the tab it runs in
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
failures=0
check() { # name, ok(0/1)
  if (( $2 )); then print -- "ok    $1"; else print -- "FAIL  $1"; failures=$(( failures + 1 )); fi
}

mkdir -p $work/bin $work/cache
export CC_STATUSLINE_CACHE_DIR=$work/cache PATH=$work/bin:$PATH
export CLAUDE_HEADLESS_SPEND_LEDGER=$work/state/claude-headless/spend.jsonl

# A stand-in claude: prints a canned result in the shape of --output-format json.
print -r -- '#!/bin/zsh
cat > /dev/null
print -r -- "{\"type\":\"result\",\"is_error\":${STUB_IS_ERROR:-false},\"result\":\"${STUB_RESULT:-fixing the ledger}\",\"duration_ms\":1234,\"total_cost_usd\":0.000912,\"session_id\":\"stub-session\",\"usage\":{\"input_tokens\":1840,\"cache_creation_input_tokens\":7,\"cache_read_input_tokens\":9,\"cache_creation\":{\"ephemeral_1h_input_tokens\":5},\"output_tokens\":12,\"output_tokens_details\":{\"thinking_tokens\":0}},\"modelUsage\":{\"claude-haiku-5-5\":{\"costUSD\":0.0009},\"claude-other\":{\"costUSD\":0.00001}}}"' > $work/bin/claude
chmod +x $work/bin/claude

id=00000000-0000-0000-0000-0000000000b1
transcript=$work/transcript.jsonl
print -r -- '{"type":"user","message":{"role":"user","content":"please fix the ledger"}}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"done"}],"stop_reason":"end_turn"}}' > $transcript

# (b) a topic refresh writes the topic and one ledger line with every field.
node $script --refresh-topic $id $transcript
topic=$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).topic)' $CC_STATUSLINE_CACHE_DIR/topics/$id.json)
check "topic is written" $([[ $topic == "fixing the ledger" ]] && print 1 || print 0)
ledger=$CLAUDE_HEADLESS_SPEND_LEDGER
check "one ledger line" $(( $(wc -l < $ledger) == 1 ))
node -e '
const l = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8").trim());
const t = l.tokens;
const ok = l.v === 1 && l.tool === "cc-statusline-topic" && l.repo === "cc-statusline" && l.item === process.argv[2]
  && l.model === "claude-haiku-5-5" && l.cost_usd === 0.000912 && l.ms === 1234 && l.ok === true && l.session_id === "stub-session"
  && t.input === 1840 && t.cache_write === 7 && t.cache_write_1h === 5 && t.cache_read === 9 && t.output === 12 && t.thinking === 0
  && /^\d{4}-\d\d-\d\dT[\d:.]+Z$/.test(l.at);
process.exit(ok ? 0 : 1);' $ledger $id && ok=1 || ok=0
check "line carries every field" $ok
check "ledger file is mode 600" $(( $(/usr/bin/stat -f %Lp $ledger) == 600 ))

# An error result is recorded as ok:false and the topic call fails as before.
rm -f $CC_STATUSLINE_CACHE_DIR/topics/$id.json
STUB_IS_ERROR=true STUB_RESULT="credit balance is low" node $script --refresh-topic $id $transcript
check "error call recorded ok:false" $(( $(wc -l < $ledger) == 2 && $(tail -n 1 $ledger | grep -c '"ok":false') == 1 ))
err=$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).error)' $CC_STATUSLINE_CACHE_DIR/topics/$id.json)
check "error call still reports its error" $([[ $err == "credit balance is low" ]] && print 1 || print 0)

# (c) an unwritable ledger (a folder in its place) never costs the topic.
export CLAUDE_HEADLESS_SPEND_LEDGER=$work/ledger-is-a-folder
mkdir -p $CLAUDE_HEADLESS_SPEND_LEDGER
rm -f $CC_STATUSLINE_CACHE_DIR/topics/$id.json
node $script --refresh-topic $id $transcript 2> $work/stderr
topic=$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).topic)' $CC_STATUSLINE_CACHE_DIR/topics/$id.json)
check "topic is written with an unwritable ledger" $([[ $topic == "fixing the ledger" ]] && print 1 || print 0)
check "one warning names the ledger" $(( $(grep -c '^spend ledger: ' $work/stderr) == 1 ))

# (a) the Leaderboard: headless rows per period, totals, Daily slices and the cap include the
# ledger; a call a reporter session also holds is dropped. A stand-in report-token-use.py, no real one.
export NOW=$(node -e 'console.log(Date.now())')
mkdir -p $work/shared/scripts $work/lb
cat > $work/shared/scripts/report-token-use.py <<'PY'
import json, os, sys, datetime
now = int(os.environ["NOW"])
iso = lambda ms: datetime.datetime.fromtimestamp(ms / 1000, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
day = 86400000
a = sys.argv
sess = {"project": "dev-x", "session": "s-dup", "title": "t", "first": iso(now - 3 * day), "last": iso(now - day),
        "total": {"cost": 10, "requests": 1}, "models": {"claude-opus-5-5": {"cost": 10}}}
out = {"sessions": [sess], "projects": [{"project": "dev-x", "sessions": 1, "first": sess["first"], "last": sess["last"], "total": {"cost": 10, "requests": 1}}]}
out["days"] = [{"from": iso(now - 4 * day), "to": iso(now - 2 * day), "cost": 10, "models": {"claude-opus-5-5": 10}}]
if "--cuts" in a:
    out["intervals"] = [{"cost": 100}]
print(json.dumps(out))
PY
export AGENTS_SHARED_DIR=$work/shared CC_STATUSLINE_CACHE_DIR=$work/lb CLAUDE_HEADLESS_SPEND_LEDGER=$work/lb-ledger.jsonl
node -e '
const now = Number(process.env.NOW), day = 86400000, fs = require("fs");
const at = (ms) => new Date(ms).toISOString();
const line = (ms, tool, cost, sid, extra = {}) => JSON.stringify({ v: 1, at: at(ms), tool, repo: "r", item: "i", model: "claude-haiku-5-5", cost_usd: cost, tokens: {}, ms: 1, ok: true, session_id: sid, ...extra });
fs.writeFileSync(process.env.CLAUDE_HEADLESS_SPEND_LEDGER, [
  line(now - 3 * day, "topic", 0.5, "a1"), line(now - 3 * day - 3600000, "topic", 0.25, "a2", { ok: false }), line(now - 3 * day, "relay", 0.1, "a3"),
  line(now - 3 * day, "topic", 9, "s-dup"), line(now - 10 * day, "topic", 1, "a5"), line(now - 20 * day, "topic", 2, "a6"),
  "not json", JSON.stringify({ v: 2, at: at(now), tool: "x" }),
].join("\n") + "\n" + "{\"v\":1,");
fs.writeFileSync(process.env.CC_STATUSLINE_CACHE_DIR + "/quota-readings.jsonl", [
  { t: now - 5 * day, seven: 10, seven_resets: "r" }, { t: now - day, seven: 20, seven_resets: "r" },
].map((r) => JSON.stringify(r)).join("\n") + "\n");'
node $script refresh-leaderboard
node -e '
const lb = JSON.parse(require("fs").readFileSync(process.env.CC_STATUSLINE_CACHE_DIR + "/leaderboard.json", "utf8"));
const near = (a, b) => Math.abs(a - b) < 1e-9;
const bad = [];
const w = lb.views.week, l = lb.views.last_week, all = lb.views.all;
if (lb.error) bad.push("error " + lb.error);
if (w.headless.length !== 2 || w.headless[0].tool !== "topic" || w.headless[0].calls !== 2 || w.headless[0].failed !== 1 || !near(w.headless[0].cost, 0.75)) bad.push("week rows " + JSON.stringify(w.headless));
if (!near(w.headless_total, 0.85) || !near(w.total, 10.85)) bad.push("week total " + w.total + " headless " + w.headless_total);
if (l.headless.length !== 1 || !near(l.headless_total, 1) || !near(l.total, 11)) bad.push("last week " + JSON.stringify(l.headless) + " total " + l.total);
if (!near(all.headless_total, 3.85) || !near(all.total, 13.85)) bad.push("all total " + all.total);
if (!near(w.daily[0].models["claude-haiku-5-5"], 0.85) || !near(w.daily[0].cost, 10.85)) bad.push("daily " + JSON.stringify(w.daily[0]));
if (!lb.cap || !near(lb.cap.dollars, (100.85 / 10) * 100)) bad.push("cap " + JSON.stringify(lb.cap));
if (w.headless_calls !== 3) bad.push("calls " + w.headless_calls);
if (bad.length) { console.error(bad.join("\n")); process.exit(1); }' && ok=1 || ok=0
check "leaderboard counts headless calls, drops a transcript's own" $ok

# (d) an all-time view kept from a file written before the ledger (no transcript_daily) must not gain
# the ledger again on each rebuild, and a ledger model that is an alias lands on the full model's slice.
export CC_STATUSLINE_CACHE_DIR=$work/old CLAUDE_HEADLESS_SPEND_LEDGER=$work/old-ledger.jsonl
mkdir -p $CC_STATUSLINE_CACHE_DIR
node -e '
const now = Number(process.env.NOW), day = 86400000, fs = require("fs");
const iso = (ms) => new Date(ms).toISOString();
fs.writeFileSync(process.env.CLAUDE_HEADLESS_SPEND_LEDGER, JSON.stringify({ v: 1, at: iso(now - day), tool: "t", repo: "r", item: "i", model: "haiku", cost_usd: 1, tokens: {}, ms: 1, ok: true, session_id: "o1" }) + "\n");
const all = { since: null, until: null, read_at: now, first: iso(now - 3 * day), last: iso(now - day), total: 10, sub: 0, headless: [], headless_total: 0, headless_calls: 0,
  sessions: [], folders: [],
  daily: [{ from: iso(now - 4 * day), to: iso(now), cost: 10, models: { "claude-opus-5-5": 10, "claude-haiku-5-5": 0 } }] };
fs.writeFileSync(process.env.CC_STATUSLINE_CACHE_DIR + "/leaderboard.json", JSON.stringify({ read_at: 1, views: { all } }));'
for round in 1 2 3; do
  node $script refresh-leaderboard
  node -e '
const f = process.env.CC_STATUSLINE_CACHE_DIR + "/leaderboard.json", fs = require("fs");
const lb = JSON.parse(fs.readFileSync(f, "utf8")), a = lb.views.all, d = a.daily[0];
const bad = [];
if (lb.error) bad.push("error " + lb.error);
if (Math.abs(d.models["claude-haiku-5-5"] - 1) > 1e-9) bad.push("haiku slice " + JSON.stringify(d.models));
if ("haiku" in d.models) bad.push("alias segment " + JSON.stringify(d.models));
if (Math.abs(a.total - 11) > 1e-9 || Math.abs(d.cost - 11) > 1e-9) bad.push("total " + a.total + " slice " + d.cost);
if (bad.length) { console.error(bad.join("\n")); process.exit(1); }
lb.read_at = 1; fs.writeFileSync(f, JSON.stringify(lb));' && ok=1 || ok=0
  check "kept all-time view, old format, rebuild $round: ledger counted once, alias folded" $ok
done

# (e) a ledger line with an empty model stays its own "unknown" bucket (never folds into the costliest
# model), and 20000 alias lines with no full name anywhere rebuild fast (the lookup is memoised).
export CC_STATUSLINE_CACHE_DIR=$work/empty CLAUDE_HEADLESS_SPEND_LEDGER=$work/empty-ledger.jsonl
mkdir -p $CC_STATUSLINE_CACHE_DIR
node -e '
const now = Number(process.env.NOW), day = 86400000, fs = require("fs");
const iso = (ms) => new Date(ms).toISOString();
const line = (model, i, cost) => JSON.stringify({ v: 1, at: iso(now - 3 * day), tool: "t", repo: "r", item: "i", model, cost_usd: cost, tokens: {}, ms: 1, ok: true, session_id: "e" + i });
const rows = [line("", 0, 0.5)];
for (let i = 1; i <= 20000; i++) rows.push(line("zzz", i, 0.0001));
fs.writeFileSync(process.env.CLAUDE_HEADLESS_SPEND_LEDGER, rows.join("\n") + "\n");'
zmodload zsh/datetime
start=$EPOCHREALTIME
node $script refresh-leaderboard
elapsed=$(( EPOCHREALTIME - start ))
node -e '
const lb = JSON.parse(require("fs").readFileSync(process.env.CC_STATUSLINE_CACHE_DIR + "/leaderboard.json", "utf8"));
const m = lb.views.week.daily.map((d) => d.models).find((x) => x && x.unknown) ?? {};
const bad = [];
if (lb.error) bad.push("error " + lb.error);
if (Math.abs((m.unknown ?? 0) - 0.5) > 1e-9) bad.push("unknown bucket " + JSON.stringify(m));
if (bad.length) { console.error(bad.join("\n")); process.exit(1); }' && ok=1 || ok=0
check "empty ledger model stays its own bucket" $ok
check "20000 alias lines rebuild fast (took ${elapsed}s)" $(( elapsed < 1.0 ))

(( failures == 0 )) || { print -- "$failures failed"; exit 1; }
print -- "all passed"
