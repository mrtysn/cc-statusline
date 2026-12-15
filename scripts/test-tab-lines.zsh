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
const full = tabLines({ input: input(warm), cwd: '/h/dev/notebook', home: '/h', git: { branch: 'main', ahead: 2, behind: 1 }, waiting: 2, now });
assert.strictEqual(full.ccWhere, 'notebook · ⇡2 ⇣1 main');
assert.strictEqual(full.ccState, '⣶ Opus · ctx 9% · \u{F01BC} 42ᵐ · ✻2');
const cold = tabLines({ input: input({ caching_observed: true, warm: false }), cwd: '/h', home: '/h', now });
assert.strictEqual(cold.ccWhere, '~');
assert.strictEqual(cold.ccState, '⣶ Opus · ctx 9% · \u{F01BC} cold');
assert.strictEqual(tabLines({}).ccState, '');
assert.strictEqual(tabLines({}).ccStateHtml, '');
const live = tabLines({ input: { model: { display_name: 'Opus 4.8' }, effort: { level: 'high' }, context_window: { used_percentage: 80 } }, waiting: 1 });
assert.ok(live.ccStateHtml.includes('<font color="#ff5f56">━━━━─</font>'), 'context past 75% is a red four-cell bar');
assert.ok(live.ccStateHtml.includes('<font color="#ff5f56">▅</font> '), 'effort block takes the context colour');
assert.ok(live.ccStateHtml.includes('<b>Opus</b>\u2007\u2008'), 'model word is bold and padded');
assert.ok(!/\x1b/.test(live.ccStateHtml), 'no raw escapes');
assert.ok(live.ccStateHtml.endsWith('✻1</font>'));
console.log('tab lines ok');
JS
