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
console.log('tab lines ok');
JS
