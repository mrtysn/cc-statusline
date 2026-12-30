# cc-statusline

A Claude Code status line (`cc-statusline.js`, `hooks/`, `commands/`) and CC Sessions, the macOS
app that lists every live session (`src/main.swift`). `README.md` describes both.

## Working in it

- Test, build and install the app with `project-lifecycle test`, `build`, `install`. A plain
  `swift build` fetches the shared package from GitHub instead of the local checkout and fails on
  newer APIs (`clearFocusAtLaunch`); ignore that error, or set `PROJECT_LIFECYCLE_PACKAGE`.
- Rebuild and install after every app change; the running app then reopens itself from the new
  build, so never quit, kill or open it yourself and never ask the user to. An install replaces the
  bundle under a running copy, which macOS refuses Apple events (-1743) until it is reopened. On
  its 30-second tick that copy relaunches once nothing would be cut short and the owner is not
  using it (`SelfRelaunch` in MacAppBase: no long job, sheet, dialog or menu, no click or key in the last
  minute), into the background with no focus. `~/Library/Logs/cc-sessions.log` shows
  `relaunch after a reinstall waits: <why>`, then `relaunched after a reinstall`; report which.
  A running copy built before commit 88273b2 has no self-relaunch: the log shows neither line and
  the install keeps saying `restart_needed`. That copy is restarted once, on the owner's yes, with
  `kill -TERM <pid>` and then `open-app-for-user -a "CC Sessions"`.
- Never click, press keys or bring windows forward to test the app while the user is at the machine.
  The built binary is `.build/release/CCSessions`, fresh after `project-lifecycle test`; the app bundle
  under `.build/project-lifecycle/` is only rewritten by `install` and shows the previous build.
  `CC_SESSIONS_USAGE_PNG=<path>` draws the Usage window the same way, and `CC_SESSIONS_RECOVER_PNG=<path>` the Resume
  Closed Sessions sheet over made-up sessions (`CC_SESSIONS_RECOVER_RANGE=<n>` picks its nth range), and
  `CC_SESSIONS_RESTORE_PNG=<path>` the Restore iTerm Tabs question over made-up tabs (with
  `CC_SESSIONS_RESTORE_RESULT=1`, the sheet that reports the restore). The spawn budget checks
  call agents-shared's script, so a stale agents-shared clone fails them (`reads []`): pull it.
  To see the list window, run the built binary with `CC_SESSIONS_SELFTEST=1 CC_SESSIONS_WINDOW_PNG=<path>`
  (add `CC_SESSIONS_WINDOW_BYPASS_ALL=1` for the Guards menu's state, `CC_SESSIONS_WINDOW_NOTE=<text>` for a message in
  the bar under the table, or `CC_SESSIONS_WINDOW_SEARCH=<query>` for the list under a search): it draws the fixture window
  off screen to a PNG, with no window shown. Menus are not drawn.
  `project-lifecycle snapshot` (`CC_SESSIONS_SNAPSHOT=<base>`) draws the same fixture window in the dark look the app is
  fixed to, at two sizes, through MacAppStyle's `Snapshot.run(looks: [.dark])`.
- The Agent Durations window (`src/Durations.swift`) draws agents-shared's `view.json` and edits the job's adapter file only
  through the script's `adapter` verbs: no forecast and no rule of that file belongs in Swift. `CC_SESSIONS_SELFTEST=1
  CC_SESSIONS_DURATIONS_PNG=<path>` draws it over a made-up reading (`CC_SESSIONS_DURATIONS_WIDTH=<points>` at that width, `CC_SESSIONS_DURATIONS_FORM=1` with the repo settings open). A stale agents-shared clone fails its checks: pull it.
- A table cell is built through `CentredCell`, never returned as a bare `NSTextField`: a label that
  fills a taller row draws at its top. The self-test fails a bare label (`textCellProblems`) and
  reads the leaderboard's picture for text off the row's middle (`inkProblems`).
- A long list stays quick because session cells are reused (`SessionTextCell`) and a refresh builds only the rows near the
  screen (`contentWindow`). `CC_SESSIONS_SELFTEST=1 CC_SESSIONS_BENCH=<n> .build/release/CCSessions` prints refresh, sort and
  flick-scroll times for n finished sessions; run it with 500 and 2000 after touching cell or refresh code.
- To see which fields the account's usage endpoint returns beyond those the app reads, run
  `CC_STATUSLINE_DUMP_USAGE=<file> node cc-statusline.js refresh-usage --force` once: it saves the raw
  response (one request to the user's account, like the Usage window's Query now). Its `five_hour`
  is `null` since Anthropic dropped that limit for Ultra accounts; the claude.ai "Limit resets" are not in it.
- Caption colours in the sessions table are one colour per caption; colour a part of it by adding
  to `highlights` (caption-relative ranges), as the ssh warning and the Cache tags do.
- The request for iTerm's status cookie opens as a tab of the hotkey window titled "Press Return here (tab words)"
  (`statusCookieRequestScript`). Its script is compiled and its command tried with a stand-in for `it2`, but the tab has not
  been seen opening in a real iTerm (2026-12-30): it does so when a restarted iTerm rejects the saved cookie. Never
  restart iTerm for this: wait until the owner has. Then check that the
  tab appears, that the tab in use stays selected, and that `~/Library/Logs/cc-sessions.log` says `status cookie: request: exit 0
  out=tab`; remove this line once seen. `it2 auth cookie` run in any terminal asks at once, for two minutes.
