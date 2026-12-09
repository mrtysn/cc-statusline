#!/bin/zsh
# DESC: Test the headless spend ledger: the topic call's line, an unwritable ledger, the Leaderboard's headless rows (stand-in claude, no model call)
set -euo pipefail

repo=${0:A:h:h}
script=$repo/cc-statusline.js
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

(( failures == 0 )) || { print -- "$failures failed"; exit 1; }
print -- "all passed"
