#!/bin/zsh
# Checks the two rich tab lines and that a redraw writes them to its terminal
# only where a tab can read them. Makes no request and writes to no real tab.
set -euo pipefail
repo=${0:A:h:h}
node - "$repo" <<'JS'
const assert = require('assert');
const { tabLines } = require(process.argv[2] + '/lib/render.js');
const now = 1_800_000_000_000;
const input = (cache) => ({
  model: { display_name: 'Opus 4.8 (1M context)' },
  context_window: { used_percentage: 9.4 },
  prompt_cache: cache,
});
const warm = { caching_observed: true, warm: true, expires_at: (now + 41.5 * 60000) / 1000 };
const full = tabLines({ input: input(warm), cwd: '/h/dev/notebook', home: '/h', git: { branch: 'main', ahead: 2, behind: 1 }, peer: 'notebook-76e', waiting: 2, now });
assert.strictEqual(full.ccWhere, 'notebook · notebook-76e', 'folder and session name, no branch');
assert.strictEqual(tabLines({ cwd: '/h/dev/web', home: '/h', peer: 'Sorting the sidebar' }).ccWhere, 'web', 'a title is not repeated as a name');
assert.strictEqual(full.ccState, '⣶ Opus · ctx 9% · \u{F01BC} 42ᵐ · ✻2');
const cold = tabLines({ input: input({ caching_observed: true, warm: false }), cwd: '/h', home: '/h', now });
assert.strictEqual(cold.ccWhere, '~');
assert.strictEqual(cold.ccState, '⣶ Opus · ctx 9% · \u{F01BC} cold');
assert.strictEqual(tabLines({}).ccState, '');
assert.strictEqual(tabLines({}).ccStateHtml, '');
const live = tabLines({ input: { model: { display_name: 'Opus 4.8' }, effort: { level: 'high' }, context_window: { used_percentage: 80 } }, waiting: 1 });
assert.ok(live.ccStateHtml.includes('<font color="#ff5f56">𝟶.𝟾𝟶</font>'), 'context past 75% is red, as 0.80 in monospace digits');
assert.ok(live.ccStateHtml.startsWith('<font color="#ff5f56">▅</font> Opus\u2006\u2008\u2008\u200a <font color="#ff5f56">𝟶.𝟾𝟶'), 'order: effort, model word, context');
assert.ok(!/\x1b/.test(live.ccStateHtml), 'no raw escapes');
assert.ok(/✻1<\/font>[\u2000-\u200a]*$/.test(live.ccStateHtml), 'agent count ends the text, then only padding');
const widthOf = (s) => s.replace(/<[^>]*>/g, '');
const a = tabLines({ input: { model: { display_name: 'Opus' }, prompt_cache: { caching_observed: true, warm: true, expires_at: Date.now() / 1000 + 3000 } } });
const b = tabLines({ input: { model: { display_name: 'Opus' }, prompt_cache: { caching_observed: true, warm: false } } });
assert.ok(/[\u2000-\u200a]{3}$/.test(widthOf(a.ccStateHtml)) && /[\u2000-\u200a]{3}$/.test(widthOf(b.ccStateHtml)), 'cache column is padded to a fixed width');
const { render } = require(process.argv[2] + '/lib/render.js');
const label = { name: 'Doors & <Co>', task: 'ABC-1', hex: 'B096EC' };
const on = tabLines({ cwd: '/h/dev/web', home: '/h', peer: 'web-76e', tag: { label } });
assert.strictEqual(on.ccWhere, 'Doors & <Co> ABC-1 · web-76e', 'what it works on takes the folder\'s place');
assert.strictEqual(on.ccWhereHtml, '<font color="#B096EC">Doors &amp; &lt;Co&gt; ABC-1</font> · web-76e');
assert.strictEqual(tabLines({ cwd: '/h/dev/web', home: '/h', peer: 'A title', tag: { label: { name: 'Doors' } } }).ccWhereHtml, 'Doors · web', 'no session name: the folder stays');
assert.strictEqual(full.ccWhereHtml, 'notebook · notebook-76e');
const row = render({ cwd: '/h', peer: 'web-76e', tag: { dots: [], tags: [], label } }).split('\n')[1].replace(/\x1b\[[0-9;]*m/g, '');
assert.ok(/● Doors & <Co> ABC-1 .*web-76e/.test(row), row);
console.log('tab lines ok');
JS

# What a session works on comes from its label file, in place of its repo's tags.
labels=$(mktemp -d)
trap 'rm -rf -- "$labels"' EXIT
mkdir -p "$labels/session-labels" "$labels/home/Library/Application Support/Agent Bar Hopping"
print '{"repos":[{"path":"/w","tags":["mine"],"colors":{}}]}' > "$labels/home/Library/Application Support/Agent Bar Hopping/tags.json"
print '{"name":"Doors","hex":"#b096ec","task":"ABC-1"}' > "$labels/session-labels/s-on.json"
print '{"task":"ABC-1"}' > "$labels/session-labels/s-bad.json"
drawn() {
  print -r -- "{\"session_id\":\"$1\",\"cwd\":\"/w\",\"workspace\":{\"project_dir\":\"/w\"}}" |
    HOME="$labels/home" CLAUDE_CONFIG_DIR="$labels" CC_STATUSLINE_CACHE_DIR="$labels/cache" CC_STATUSLINE_TABS=0 CC_STATUSLINE_COLUMNS=200 node "$repo/cc-statusline.js"
}
[[ $(drawn s-on) == *Doors\ ABC-1* && $(drawn s-on) != *mine* ]] || { print -u2 "a labelled session does not show its label alone"; exit 1 }
[[ $(drawn s-bad) == *mine* && $(drawn s-bad) != *ABC-1* ]] || { print -u2 "a label without a name is not passed over"; exit 1 }
print 'session label ok'

# A redraw of a background session writes to the tab that shows it, not to its own hidden terminal. Two real
# terminals (`script`) stand in for them, and a made-up config folder and home for Claude Code's.
python3 - "$repo" <<'PY'
import json, os, pty, select, signal, subprocess, sys, tempfile, time
repo = sys.argv[1]
with tempfile.TemporaryDirectory() as home:
    sessions = f"{home}/.claude/sessions"
    os.makedirs(sessions)
    os.makedirs(f"{home}/work")
    payload = json.dumps({"session_id": "s-bg", "cwd": f"{home}/work", "model": {"display_name": "Opus"}})
    open(f"{home}/in.json", "w").write(payload)
    tab_pid, tab = pty.fork()
    if tab_pid == 0:
        os.execvp("sleep", ["sleep", "60"])

    def redraw(own):
        # The hidden terminal: a process that owns it, as Claude Code does, and draws once.
        env = {**os.environ, "HOME": home, "CLAUDE_CONFIG_DIR": f"{home}/.claude", "TMUX_PANE": "%1"}
        env.pop("CC_STATUSLINE_TABS", None)
        pid, hidden = pty.fork()
        if pid == 0:
            # The status line runs in a session of its own, with no terminal, as Claude Code starts it.
            os.chdir(f"{home}/work")
            json.dump(own, open(f"{sessions}/{os.getpid()}.json", "w"))
            subprocess.run(["node", f"{repo}/cc-statusline.js"], stdin=open(f"{home}/in.json"), env=env, start_new_session=True,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            os._exit(0)
        seen = {tab: b"", hidden: b""}
        end = time.time() + 20
        done = False
        while time.time() < end:
            for fd in select.select(list(seen), [], [], 0.2)[0]:
                try:
                    seen[fd] += os.read(fd, 65536)
                except OSError:
                    pass
            if done:
                break
            done = os.waitpid(pid, os.WNOHANG)[0] == pid
        os.close(hidden)
        return b"SetUserVar=ccWhere" in seen[tab], b"SetUserVar=ccWhere" in seen[hidden]

    try:
        json.dump({"pid": tab_pid, "sessionId": "s-old", "parkedJobId": "job", "tmux": "x:@1.%1"}, open(f"{sessions}/{tab_pid}.json", "w"))
        got = redraw({"sessionId": "s-bg", "kind": "bg", "jobId": "job", "name": "work-1"})
        assert got == (True, False), f"a background session draws on its tab only: {got}"
        got = redraw({"sessionId": "s-bg", "kind": "interactive", "name": "work-1"})
        assert got == (False, True), f"any other session draws on its own terminal: {got}"
    finally:
        os.kill(tab_pid, signal.SIGKILL)
        os.waitpid(tab_pid, 0)
print("background tab ok")
PY
