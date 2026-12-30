(function () {
  var media = matchMedia("(prefers-color-scheme: light)");
  /* A page drawn for one theme says so with <html data-theme-fixed="light">: its colours then
     never mix with the other theme's tokens. */
  var fixed = document.documentElement.getAttribute("data-theme-fixed");
  function theme() {
    document.documentElement.dataset.theme = fixed || (media.matches ? "light" : "dark");
  }
  theme();
  media.addEventListener("change", theme);
})();
document.addEventListener("DOMContentLoaded", function () {
  [].forEach.call(document.querySelectorAll('a[href]:not([href^="#"])'), function (a) {
    a.target = "_blank";
    a.rel = "noopener noreferrer";
  });
  // Every code block in the text gets a Copy button: pages often carry text meant to be pasted
  // elsewhere. The clipboard API needs a secure context; a selection copy stands in without one.
  [].forEach.call(document.querySelectorAll("main pre"), function (pre) {
    if (pre.closest(".ws-no-copy")) return;
    var wrap = document.createElement("div"), button = document.createElement("button");
    wrap.className = "ws-copy-wrap";
    button.type = "button";
    button.className = "ws-copy";
    button.textContent = "Copy";
    pre.parentNode.insertBefore(wrap, pre);
    wrap.appendChild(button);
    wrap.appendChild(pre);
    function done(label) {
      button.textContent = label;
      setTimeout(function () { button.textContent = "Copy"; }, 1500);
    }
    function fallback(text) {
      var area = document.createElement("textarea"), ok = false;
      area.value = text;
      area.setAttribute("readonly", "");
      area.className = "ws-copy-buffer";
      document.body.appendChild(area);
      area.select();
      try { ok = document.execCommand("copy"); } catch (e) { ok = false; }
      document.body.removeChild(area);
      done(ok ? "Copied" : "Copy failed");
    }
    button.addEventListener("click", function () {
      var text = pre.textContent.replace(/\n$/, "");
      if (navigator.clipboard && window.isSecureContext) {
        navigator.clipboard.writeText(text).then(function () { done("Copied"); }, function () { fallback(text); });
      } else {
        fallback(text);
      }
    });
  });
  var links = [].slice.call(document.querySelectorAll(".ws-toc a"));
  if (!links.length) return;
  var sections = links.map(function (a) {
    return document.getElementById(a.getAttribute("href").slice(1));
  });
  function mark() {
    var at = window.innerHeight * 0.3, current = 0, k;
    for (k = 0; k < sections.length; k++) {
      if (sections[k] && sections[k].getBoundingClientRect().top <= at) current = k;
    }
    if (window.innerHeight + window.scrollY >= document.documentElement.scrollHeight - 2) current = sections.length - 1;
    links.forEach(function (a, n) {
      a.setAttribute("aria-current", n === current ? "true" : "false");
    });
  }
  addEventListener("scroll", mark, { passive: true });
  addEventListener("resize", mark);
  mark();
});

/* A wrapping table (.ws-table--wrap) with many columns would otherwise squeeze each one until a price
   breaks from its shop. Every column gets a floor: about the width of its longest line, up to 20ch,
   so short values stay on one line and sentences wrap at a readable width. The table scrolls sideways
   when the floors add up to more than the page. */
document.addEventListener("DOMContentLoaded", function () {
  var CAP = 20;
  [].forEach.call(document.querySelectorAll("table.ws-table--wrap"), function (table) {
    var floors = [];
    function eachCell(run) {
      [].forEach.call(table.rows, function (row) {
        var column = 0;
        [].forEach.call(row.cells, function (cell) {
          if (cell.colSpan === 1) run(cell, column);
          column += cell.colSpan;
        });
      });
    }
    if (table.rows.length && table.rows[0].cells.length < 4) return;
    eachCell(function (cell, column) {
      var longest = cell.innerText.split("\n").reduce(function (max, line) {
        return Math.max(max, line.trim().length);
      }, 0);
      floors[column] = Math.max(floors[column] || 0, Math.min(Math.ceil(longest * 0.85), CAP));
    });
    eachCell(function (cell, column) { cell.style.minWidth = floors[column] + "ch"; });
  });
});

/* The contents column can be put away, giving the text its width; the choice is remembered. A tool
   for the person at the screen: an automated browser gets no button, and print hides the column. */
document.addEventListener("DOMContentLoaded", function () {
  var toc = document.querySelector("body.ws-doc > nav.ws-toc");
  if (!toc || navigator.webdriver) return;
  var KEY = "ws-toc-hidden";
  var button = document.createElement("button");
  button.type = "button";
  button.className = "ws-toc-toggle";
  function show(hidden) {
    document.body.classList.toggle("ws-toc-hidden", hidden);
    button.textContent = hidden ? "»" : "«";
    button.title = hidden ? "Show contents" : "Hide contents";
    button.setAttribute("aria-label", button.title);
    button.setAttribute("aria-expanded", String(!hidden));
  }
  button.addEventListener("click", function (event) {
    var hidden = !document.body.classList.contains("ws-toc-hidden");
    try { localStorage.setItem(KEY, hidden ? "1" : ""); } catch (e) {}
    show(hidden);
    if (event.detail > 0) button.blur();
  });
  var saved = "";
  try { saved = localStorage.getItem(KEY) || ""; } catch (e) {}
  toc.insertBefore(button, toc.firstChild);
  show(saved === "1");
});

/* A link to a place on this page that a filter is hiding clears the filters first, so the jump
   lands: pressed chips are released and a table's filter box is emptied. */
document.addEventListener("click", function (event) {
  var link = event.target.closest && event.target.closest('a[href^="#"]');
  if (!link || event.defaultPrevented) return;
  var target = document.getElementById(link.getAttribute("href").slice(1));
  if (!target || !target.hidden) return;
  [].forEach.call(document.querySelectorAll(".ws-filters .ws-chip--active"), function (chip) { chip.click(); });
  [].forEach.call(document.querySelectorAll('.ws-filter input[type="search"]'), function (input) {
    if (!input.value) return;
    input.value = "";
    input.dispatchEvent(new Event("input"));
  });
});

/* Tables in <main> with a header and three or more body rows sort by clicking a header; eight or more
   rows also get a filter box. Opt out with class ws-static. Rows are only reordered or hidden, so links
   and listeners inside cells survive. */
document.addEventListener("DOMContentLoaded", function () {
  var EMPTY = /^(|—|–|-|n\/a|not checked|none)$/i;
  function parseNumber(text) {
    var m = text.match(/\d[\d.,]*/), s, dot, comma, sep, parts;
    if (!m) return null;
    s = m[0].replace(/[.,]+$/, "");
    dot = s.lastIndexOf("."); comma = s.lastIndexOf(",");
    if (dot >= 0 && comma >= 0) {
      sep = dot > comma ? "." : ",";
      s = sep === "." ? s.replace(/,/g, "") : s.replace(/\./g, "").replace(",", ".");
    } else if (dot >= 0 || comma >= 0) {
      sep = dot >= 0 ? "." : ",";
      parts = s.split(sep);
      if (parts.length > 2 || parts[1].length === 3) s = parts.join("");
      else s = parts.join(".");
    }
    var n = parseFloat(s);
    return isNaN(n) ? null : n;
  }
  [].forEach.call(document.querySelectorAll("main table"), function (table) {
    if (table.classList.contains("ws-static") || !table.tHead || table.tBodies.length !== 1) return;
    var body = table.tBodies[0], rows = [].slice.call(body.rows);
    if (rows.length < 3) return;
    var headRow = table.tHead.rows[table.tHead.rows.length - 1];
    var state = { col: -1, dir: 0 };
    var cells = rows.map(function (row) {
      return [].map.call(row.cells, function (td) {
        var t = td.textContent.replace(/\s+/g, " ").trim();
        return { text: t, empty: EMPTY.test(t), num: parseNumber(t) };
      });
    });
    var info = rows.map(function (row, i) { return { row: row, cells: cells[i], index: i }; });
    function numericColumn(c) {
      var filled = 0, nums = 0;
      info.forEach(function (r) {
        var cell = r.cells[c];
        if (!cell || cell.empty) return;
        filled++;
        if (cell.num !== null) nums++;
      });
      return filled > 0 && nums > filled / 2;
    }
    function apply() {
      var c = state.col, numeric = c >= 0 && state.dir && numericColumn(c), sign = state.dir === -1 ? -1 : 1;
      var sorted = info.slice().sort(function (a, b) {
        if (!state.dir) return a.index - b.index;
        var x = a.cells[c] || { empty: true }, y = b.cells[c] || { empty: true }, r;
        if (numeric) {
          x = x.empty || x.num === null ? { empty: true } : x;
          y = y.empty || y.num === null ? { empty: true } : y;
        }
        if (x.empty || y.empty) return x.empty && y.empty ? a.index - b.index : (x.empty ? 1 : -1);
        r = numeric ? x.num - y.num : x.text.localeCompare(y.text, "tr");
        return r ? r * sign : a.index - b.index;
      });
      sorted.forEach(function (r) { body.appendChild(r.row); });
      [].forEach.call(headRow.cells, function (th, n) {
        var on = n === c && state.dir;
        if (th.querySelector(".ws-sort")) {
          th.setAttribute("aria-sort", on ? (state.dir === 1 ? "ascending" : "descending") : "none");
          th.querySelector(".ws-sort-mark").textContent = on ? (state.dir === 1 ? "▲" : "▼") : "";
        }
      });
    }
    [].forEach.call(headRow.cells, function (th, n) {
      if (th.colSpan > 1) return;
      var button = document.createElement("button"), mark = document.createElement("span");
      button.type = "button";
      button.className = "ws-sort";
      mark.className = "ws-sort-mark";
      mark.setAttribute("aria-hidden", "true");
      while (th.firstChild) button.appendChild(th.firstChild);
      button.appendChild(mark);
      th.appendChild(button);
      th.setAttribute("aria-sort", "none");
      button.addEventListener("click", function () {
        if (state.col !== n) { state.col = n; state.dir = 1; }
        else if (state.dir === 1) state.dir = -1;
        else state.dir = 0;
        apply();
      });
    });
    if (rows.length >= 8) {
      var bar = document.createElement("div"), input = document.createElement("input"), count = document.createElement("span");
      bar.className = "ws-filter";
      input.type = "search";
      input.placeholder = "Filter rows";
      input.setAttribute("aria-label", "Filter rows");
      count.className = "ws-filter-count";
      count.setAttribute("aria-live", "polite");
      bar.appendChild(input);
      bar.appendChild(count);
      table.parentNode.insertBefore(bar, table);
      var haystack = rows.map(function (row) { return row.textContent.replace(/\s+/g, " ").toLocaleLowerCase("tr"); });
      input.addEventListener("input", function () {
        var q = input.value.trim().toLocaleLowerCase("tr"), shown = 0;
        info.forEach(function (r) {
          var hit = !q || haystack[r.index].indexOf(q) >= 0;
          r.row.hidden = !hit;
          if (hit) shown++;
        });
        count.textContent = q ? shown + " of " + rows.length + " rows" : "";
      });
    }
  });
});

/* Task lists on a page that asks for it (<html data-ws-tasks="tick">) are ticked by the reader. A
   tick is kept in this browser's localStorage under the page's path and the line's own text, so a
   rebuilt page keeps the tick of every line whose wording did not change. A box the page's source
   already ticked stays ticked and read-only. The contents column, or the place above the first task
   list on a page without one, shows how many are done. */
document.addEventListener("DOMContentLoaded", function () {
  if (document.documentElement.getAttribute("data-ws-tasks") !== "tick") return;
  var boxes = [].slice.call(document.querySelectorAll('main li > input[type="checkbox"]'));
  if (!boxes.length) return;
  var KEY = "ws-tasks:" + location.pathname, saved = {};
  try { saved = JSON.parse(localStorage.getItem(KEY) || "{}") || {}; } catch (e) { saved = {}; }
  function lineOf(box) {
    var text = "";
    [].forEach.call(box.parentNode.childNodes, function (node) {
      if (node.nodeType === 3) text += node.textContent;
      else if (node.nodeType === 1 && !/^(UL|OL|INPUT)$/.test(node.tagName)) text += node.textContent;
    });
    return text.replace(/\s+/g, " ").trim();
  }
  var count = document.createElement("p"), toc = document.querySelector(".ws-toc");
  count.className = "ws-task-count";
  count.setAttribute("aria-live", "polite");
  if (toc) toc.appendChild(count);
  else {
    var list = boxes[0].parentNode.parentNode;
    list.parentNode.insertBefore(count, list);
  }
  function show() {
    var done = boxes.filter(function (box) { return box.checked; }).length;
    count.textContent = done + " of " + boxes.length + " done";
  }
  boxes.forEach(function (box) {
    var line = lineOf(box);
    box.setAttribute("aria-label", line.slice(0, 80));
    if (box.checked) return;
    box.disabled = false;
    box.checked = saved[line] === true;
    box.addEventListener("change", function () {
      if (box.checked) saved[line] = true;
      else delete saved[line];
      try { localStorage.setItem(KEY, JSON.stringify(saved)); } catch (e) {}
      show();
    });
  });
  show();
});
(function () {
  var KEY = "ws-font";
  var CHOICES = [
    ["default", "Page default", null],
    ["new-york", "New York", 'ui-serif, "New York", Charter, Georgia, serif'],
    ["charter", "Charter", 'Charter, "Iowan Old Style", Georgia, serif'],
    ["georgia", "Georgia", "Georgia, serif"],
    ["sf-pro", "SF Pro", "-apple-system, BlinkMacSystemFont, system-ui, sans-serif"],
    ["avenir", "Avenir Next", '"Avenir Next", Avenir, system-ui, sans-serif'],
    ["rounded", "SF Rounded", 'ui-rounded, "SF Pro Rounded", system-ui, sans-serif'],
    ["mono", "SF Mono", 'ui-monospace, "SF Mono", Menlo, monospace']
  ];
  var root = document.documentElement;
  function sizeOf(name) {
    var value = getComputedStyle(root).getPropertyValue(name).trim();
    return value.split(/\s+/)[0];
  }
  var size = { "--font-p": sizeOf("--font-p"), "--font-h": sizeOf("--font-h") };
  function find(id) {
    for (var i = 0; i < CHOICES.length; i++) if (CHOICES[i][0] === id) return CHOICES[i];
    return CHOICES[0];
  }
  function apply(id) {
    var stack = find(id)[2];
    ["--font-p", "--font-h"].forEach(function (name) {
      if (stack && size[name]) root.style.setProperty(name, size[name] + " " + stack);
      else root.style.removeProperty(name);
    });
  }
  function stored() {
    try { return localStorage.getItem(KEY) || "default"; } catch (e) { return "default"; }
  }
  function remember(id) {
    try { localStorage.setItem(KEY, id); } catch (e) {}
  }
  apply(stored());
  function build() {
    // A deck, and an app page (which keeps its own controls at the top), get no menu.
    if (document.body.classList.contains("ws-deck") || document.body.classList.contains("ws-app")) return;
    // A screen-only control (README, "Screen-only controls"): an automated browser (a PDF render, a
    // screenshot, a page check) gets no menu, and print hides it.
    if (navigator.webdriver) return;
    if (!document.getElementById("ws-screen-only")) {
      var style = document.createElement("style");
      style.id = "ws-screen-only";
      style.textContent = "@media print{[data-ws-screen-only]{display:none!important}}";
      document.head.appendChild(style);
    }
    var box = document.createElement("details");
    box.className = "ws-settings";
    box.setAttribute("data-ws-screen-only", "");
    var summary = document.createElement("summary");
    summary.textContent = "Settings";
    // A mouse click leaves no focus behind (keyboard activation, detail 0, keeps it).
    summary.addEventListener("click", function (event) {
      if (event.detail > 0) setTimeout(function () { summary.blur(); }, 0);
    });
    var label = document.createElement("label");
    label.textContent = "Font ";
    var select = document.createElement("select");
    CHOICES.forEach(function (choice) {
      var option = document.createElement("option");
      option.value = choice[0];
      option.textContent = choice[1];
      select.appendChild(option);
    });
    select.value = find(stored())[0];
    select.addEventListener("change", function () {
      apply(select.value);
      remember(select.value);
      select.blur();
    });
    label.appendChild(select);
    box.appendChild(summary);
    box.appendChild(label);
    var toc = document.querySelector(".ws-toc");
    (toc || document.body).appendChild(box);
    // The menu opened and closed without a pick keeps focus; leaving the tab lets go of it, so the
    // browser has nothing to put focus back on when the tab is shown again.
    document.addEventListener("visibilitychange", function () {
      if (document.hidden && box.contains(document.activeElement)) document.activeElement.blur();
    });
  }
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", build);
  else build();
})();
(function () {
  var host = location.hostname;
  var local = location.protocol === "file:" || host === "localhost" || host === "127.0.0.1" || host === "[::1]";
  // A page may take this file twice: inside page.js and again by name.
  if (!local || window.wsViewWidth) return;
  window.wsViewWidth = true;

  var FRAME = "ws-view-width"; // the phone frame's window name, and the type of the message it sends back

  // The "Mobile view" switch in the Settings box; null on a page without that box.
  function addSwitch(on, change) {
    var box = document.querySelector(".ws-settings");
    if (!box) return null;
    var label = document.createElement("label");
    var input = document.createElement("input");
    input.type = "checkbox";
    input.setAttribute("role", "switch");
    input.checked = on;
    input.addEventListener("change", function () {
      change(input.checked);
      input.blur();
    });
    label.appendChild(document.createTextNode("Mobile view "));
    label.appendChild(input);
    box.appendChild(label);
    return input;
  }

  function ready(run) {
    if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", run);
    else run();
  }

  if (window.self !== window.top) {
    if (window.name !== FRAME) return;
    var outer = window.parent;
    // Inside the frame the switch is on, and turning it off asks the window around to drop the frame.
    // A message, since a page opened from disk may not be let to reach its parent.
    ready(function () {
      addSwitch(true, function (on) {
        if (!on) outer.postMessage({ type: FRAME, narrow: false }, "*");
      });
    });
    // The window takes the frame's address with replaceState, so its history gains no entries of its
    // own, and hears a popstate, so a single-page app behind the frame routes to it as well.
    var mirror = function () {
      try {
        if (outer.location.href !== location.href) {
          outer.history.replaceState(outer.history.state, "", location.href);
          outer.dispatchEvent(new PopStateEvent("popstate", { state: outer.history.state }));
        }
        if (outer.document.title !== document.title) outer.document.title = document.title;
      } catch (e) {}
    };
    ["pushState", "replaceState"].forEach(function (name) {
      var original = history[name];
      history[name] = function () {
        var result = original.apply(this, arguments);
        mirror();
        return result;
      };
    });
    window.addEventListener("popstate", mirror);
    new MutationObserver(mirror).observe(document.head, { subtree: true, childList: true, characterData: true });
    mirror();
    return;
  }

  // A tool for the person at the screen, never part of the page itself: an automated browser (a PDF
  // render, a screenshot, a page check) gets no button, and print hides it. Every web-shared control
  // that floats over a page follows the same two rules; see README, "Screen-only controls".
  if (navigator.webdriver) return;
  screenOnlyInPrint();

  var KEY = "ws-view-width";
  var NARROW = 390;
  var frame = null;
  var toggle = null;

  var button = document.createElement("button");
  button.type = "button";
  button.className = "ws-view-width";
  button.setAttribute("data-ws-screen-only", "");
  button.style.cssText =
    "position:fixed;right:0.5rem;bottom:0.5rem;z-index:2147483647;margin:0;padding:0.25rem 0.5rem;" +
    "font:12px/1.4 ui-monospace,Menlo,monospace;letter-spacing:normal;text-transform:none;" +
    "color:var(--cfg,#222);background:var(--clight,#eee);border:1px solid var(--cmed,#999);" +
    "border-radius:6px;cursor:pointer;opacity:0.85";

  function show(narrow) {
    if (narrow && !frame) {
      frame = document.createElement("div");
      frame.setAttribute("data-ws-screen-only", "");
      frame.style.cssText =
        "position:fixed;inset:0;z-index:2147483646;display:flex;justify-content:center;" +
        "background:var(--cbg,#fff)";
      var view = document.createElement("iframe");
      view.name = FRAME;
      view.title = "This page at " + NARROW + " px";
      view.src = location.href;
      view.style.cssText =
        "width:" + NARROW + "px;height:100%;border:0;border-inline:1px solid var(--cmed,#999)";
      frame.appendChild(view);
      document.body.appendChild(frame);
      document.documentElement.style.overflow = "hidden";
    } else if (!narrow && frame) {
      frame.remove();
      frame = null;
      document.documentElement.style.overflow = "";
    }
    // With a Settings box the corner button shows only over the phone frame, which covers that box;
    // the frame's own box holds the switch too.
    if (toggle) {
      toggle.checked = narrow;
      button.hidden = !narrow;
    }
    // The label says what a click will do, and the tooltip says it in full.
    button.textContent = narrow ? "switch to full width" : "switch to phone width";
    button.title = narrow
      ? "Show this page at the window's width again"
      : "Show this page in a " + NARROW + " px frame, the width of a phone";
  }

  function pick(narrow) {
    try {
      sessionStorage.setItem(KEY, narrow ? "narrow" : "wide");
    } catch (e) {}
    show(narrow);
  }

  button.addEventListener("click", function () { pick(!frame); });

  function start() {
    var classes = document.body.classList;
    if (classes.contains("ws-deck") || classes.contains("ws-app")) return;
    toggle = addSwitch(false, pick);
    window.addEventListener("message", function (event) {
      var view = frame && frame.firstChild;
      if (view && event.source === view.contentWindow && event.data && event.data.type === FRAME) pick(false);
    });
    document.body.appendChild(button);
    var saved = null;
    try {
      saved = sessionStorage.getItem(KEY);
    } catch (e) {}
    show(saved === "narrow");
  }
  if (document.body) start();
  else document.addEventListener("DOMContentLoaded", start);

  // The print rule ships with the script, because a site may import this file without web-shared's
  // stylesheets. One <style> per page, whichever control adds it first.
  function screenOnlyInPrint() {
    if (document.getElementById("ws-screen-only")) return;
    var style = document.createElement("style");
    style.id = "ws-screen-only";
    style.textContent = "@media print{[data-ws-screen-only]{display:none!important}}";
    (document.head || document.documentElement).appendChild(style);
  }
})();
(function () {
  if (window.wsViewer) return;
  window.wsViewer = true;

  var GALLERY = ".ws-gallery, [data-ws-viewer]";
  var IMAGE_HREF = /\.(png|jpe?g|gif|webp|avif|svg)([?#]|$)/i;
  // The pictures of a scope whose link points at an image file: the gallery a bare linked picture
  // belongs to.
  function linkedPictures(scope) {
    return Array.prototype.slice.call(scope.querySelectorAll("a[href] img")).filter(function (img) {
      return IMAGE_HREF.test(img.closest("a[href]").getAttribute("href"));
    });
  }
  // A pointer that moves this far sideways, and further sideways than up or down, is a swipe.
  var SWIPE_PX = 40;

  var style = document.createElement("style");
  style.setAttribute("data-ws", "viewer");
  style.textContent = [
    ":is(.ws-gallery, [data-ws-viewer]) img { cursor: zoom-in; }",
    // The dialog fills the page's box (inset, not 100vw, so a scrollbar gutter the page reserves
    // never pushes it off the right edge); the page shows through its backdrop, nearly hidden.
    "dialog.ws-viewer { box-sizing: border-box; inset: 0; width: auto; height: auto; max-width: none;",
    "  max-height: none; margin: 0; padding: 3.5rem 3.5rem 1rem; border: 0; overflow: hidden;",
    "  background: transparent; color: var(--cfg); touch-action: pinch-zoom; }",
    "dialog.ws-viewer::backdrop { background: color-mix(in oklab, var(--cbg) 97%, transparent); }",
    ".ws-viewer figure { display: flex; flex-direction: column; align-items: center;",
    "  justify-content: center; gap: 0.5rem; height: 100%; margin: 0; }",
    // Never larger than the file, so a small figure is not blown up into a blur.
    ".ws-viewer figure > img { display: block; width: auto; height: auto; max-width: 100%;",
    "  max-height: calc(100dvh - 9rem); margin: 0; object-fit: contain; border-radius: 4px; }",
    ".ws-viewer figcaption { width: auto; max-width: 60ch; margin: 0; text-align: center;",
    "  color: var(--cdark); }",
    ".ws-viewer-count { margin-left: 0.5rem; font-variant-numeric: tabular-nums; white-space: nowrap; }",
    ".ws-viewer button { position: fixed; display: grid; place-items: center; width: 2.6rem;",
    "  height: 2.6rem; margin: 0; padding: 0; border-radius: 50%; }",
    // Each button's mark is a drawn icon whose centre is the button's: a text glyph sits where its
    // font puts it on the line, which is off the middle.
    ".ws-viewer button svg { display: block; width: 1rem; height: 1rem; fill: none; stroke: currentColor;",
    "  stroke-width: 2; stroke-linecap: round; stroke-linejoin: round; }",
    ".ws-viewer button:focus-visible { outline: 2px solid var(--clink); outline-offset: 2px; }",
    ".ws-viewer-close { top: 0.5rem; right: 0.5rem; }",
    ".ws-viewer-prev, .ws-viewer-next { top: calc(50% - 1.3rem); }",
    ".ws-viewer-prev { left: 0.5rem; }",
    ".ws-viewer-next { right: 0.5rem; }",
    ".ws-viewer[data-single] :is(.ws-viewer-prev, .ws-viewer-next) { display: none; }",
    // On a phone the picture takes the width and the step buttons move under it.
    "@media (max-width: 30rem) {",
    "  dialog.ws-viewer { padding: 3.5rem 0.5rem 3.5rem; }",
    "  .ws-viewer figure > img { max-height: calc(100dvh - 11rem); }",
    "  .ws-viewer-prev, .ws-viewer-next { top: auto; bottom: 0.5rem; }",
    "}",
  ].join("\n");
  document.head.appendChild(style);

  var dialog, figure, big, caption, count;
  var items = [];
  var at = 0;
  var opener = null;
  var start = null;
  var swiped = false;

  function source(pic) {
    var link = pic.closest("a[href]");
    return link ? link.href : pic.currentSrc || pic.src;
  }

  function text(pic) {
    var fig = pic.closest("figure");
    var cap = fig && fig.querySelector("figcaption");
    return (cap && cap.textContent.trim()) || pic.title || pic.alt || "";
  }

  // The buttons' marks, as paths in a 16 by 16 box centred on (8, 8).
  var ICONS = {
    close: "M3.5 3.5 12.5 12.5M12.5 3.5 3.5 12.5",
    prev: "M10 3 5 8 10 13",
    next: "M6 3 11 8 6 13",
  };

  function button(cls, label, icon, act) {
    var b = document.createElement("button");
    b.type = "button";
    b.className = cls;
    b.setAttribute("aria-label", label);
    b.innerHTML = '<svg viewBox="0 0 16 16" aria-hidden="true"><path d="' + ICONS[icon] + '"/></svg>';
    b.addEventListener("click", function (e) {
      e.stopPropagation();
      act();
    });
    return b;
  }

  function build() {
    if (dialog) return;
    dialog = document.createElement("dialog");
    dialog.className = "ws-viewer";
    dialog.setAttribute("aria-label", "Picture");
    figure = document.createElement("figure");
    big = document.createElement("img");
    big.draggable = false;
    var cap = document.createElement("figcaption");
    caption = document.createElement("span");
    count = document.createElement("span");
    count.className = "ws-viewer-count";
    cap.append(caption, count);
    figure.append(big, cap);
    var close = button("ws-viewer-close", "Close", "close", function () {
      dialog.close();
    });
    close.autofocus = true;
    dialog.append(
      figure,
      button("ws-viewer-prev", "Previous picture", "prev", function () {
        show(at - 1);
      }),
      button("ws-viewer-next", "Next picture", "next", function () {
        show(at + 1);
      }),
      close,
    );

    // A click beside the picture and its caption closes the viewer; the click that ends a swipe does not.
    dialog.addEventListener("click", function (e) {
      if (!swiped && (e.target === dialog || e.target === figure)) dialog.close();
    });
    dialog.addEventListener("keydown", function (e) {
      if (e.key === "ArrowLeft") {
        e.preventDefault();
        show(at - 1);
      } else if (e.key === "ArrowRight") {
        e.preventDefault();
        show(at + 1);
      }
    });
    // A swipe on a touch screen is read from touch events: once a finger moves, the browser takes the
    // gesture and cancels the pointer, so a pointerup never comes, while touchend still does. A mouse
    // or pen drag is read from pointer events. One finger only: a second makes it a pinch. While the
    // page is pinch-zoomed, a one-finger drag moves around the picture and steps nothing.
    function swipe(x, y) {
      var dx = x - start.x;
      var dy = y - start.y;
      start = null;
      var zoomed = window.visualViewport && window.visualViewport.scale > 1.01;
      if (!zoomed && items.length > 1 && Math.abs(dx) > SWIPE_PX && Math.abs(dx) > Math.abs(dy)) {
        swiped = true;
        show(at + (dx < 0 ? 1 : -1));
      }
    }
    dialog.addEventListener(
      "touchstart",
      function (e) {
        var t = e.touches[0];
        start = e.touches.length === 1 ? { x: t.clientX, y: t.clientY } : null;
        swiped = false;
      },
      { passive: true },
    );
    dialog.addEventListener("touchend", function (e) {
      if (start && e.touches.length === 0) swipe(e.changedTouches[0].clientX, e.changedTouches[0].clientY);
    });
    dialog.addEventListener("touchcancel", function () {
      start = null;
    });
    dialog.addEventListener("pointerdown", function (e) {
      if (e.pointerType === "touch") return;
      start = { x: e.clientX, y: e.clientY };
      swiped = false;
    });
    dialog.addEventListener("pointerup", function (e) {
      if (e.pointerType !== "touch" && start) swipe(e.clientX, e.clientY);
    });
    dialog.addEventListener("close", function () {
      document.documentElement.style.overflow = "";
      big.removeAttribute("src");
      if (opener && opener.isConnected) opener.focus();
    });
    document.body.appendChild(dialog);
  }

  function show(i) {
    at = (i + items.length) % items.length;
    var pic = items[at];
    // A link can point at a file that is not there (a page bundled for publishing carries its
    // pictures inline, while the links around them still name the files): then the picture shows
    // from its own src instead of as a broken image.
    big.onerror = function () {
      var own = pic.currentSrc || pic.src;
      if (own && big.src !== own) big.src = own;
    };
    big.src = source(pic);
    big.alt = pic.alt || "";
    caption.textContent = text(pic);
    count.textContent = items.length > 1 ? at + 1 + " / " + items.length : "";
    // The neighbours load now, so a step shows its picture at once.
    [at - 1, at + 1].forEach(function (j) {
      new Image().src = source(items[(j + items.length) % items.length]);
    });
  }

  function open(gallery, pic, list) {
    build();
    items = list || Array.prototype.slice.call(gallery.querySelectorAll("img"));
    opener = pic.closest("a[href]") || pic;
    dialog.toggleAttribute("data-single", items.length < 2);
    show(items.indexOf(pic));
    document.documentElement.style.overflow = "hidden";
    dialog.showModal();
  }

  document.addEventListener("click", function (e) {
    if (e.defaultPrevented || e.button !== 0 || e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return;
    var t = e.target;
    if (!(t instanceof Element) || (dialog && dialog.contains(t))) return;
    var gallery = t.closest(GALLERY);
    var link = t.closest("a[href]");
    var pic = t.closest("img") || (link && link.querySelector("img"));
    if (!pic) return;
    if (gallery) {
      if (!gallery.contains(pic)) return;
      e.preventDefault();
      open(gallery, pic);
      return;
    }
    if (!link || !IMAGE_HREF.test(link.getAttribute("href"))) return;
    var scope = pic.closest("section, article, main") || document.body;
    e.preventDefault();
    open(scope, pic, linkedPictures(scope));
  });
})();
(function () {
  if (window.wsSkilltree) return;
  window.wsSkilltree = true;

  var made = 0;
  // The strip at the top of the window that a bar stuck there may cover: a place under it is not on screen.
  var COVERED_PX = 56;

  var MAX_ZOOM = 5;
  // A pointer that has moved less than this is a click, not a drag.
  var DRAG_PX = 4;
  // The time view: its tilt at rest in degrees (0 looks from the side, 90 from above), and the months' names.
  var TILT = 30;
  var MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];

  function mount(box) {
    var svg = box.querySelector("svg"), wheel = svg && svg.querySelector(".ws-skilltree__wheel");
    if (!wheel || box.hasAttribute("data-live")) return;
    var base = svg.viewBox.baseVal;
    var X = base.x, Y = base.y, W = base.width, H = base.height, cx = X + W / 2, cy = Y + H / 2;
    var turn = 0, zoom = 1, vx = cx, vy = cy, drag = null, suppress = false;
    // The small copy's wheel, and its links by the href of the link each was copied from.
    var mini = null, twins = {};
    // The time view, when the box holds a history.
    var time = null;
    var labels = [].slice.call(wheel.querySelectorAll(".ws-skilltree__item text[data-angle]"));
    var areas = [].slice.call(wheel.querySelectorAll("text.ws-skilltree__area[data-angle]"));

    function seen(element) {
      return ((+element.getAttribute("data-angle") + turn) % 360 + 360) % 360;
    }
    function draw() {
      wheel.setAttribute("transform", "rotate(" + turn.toFixed(2) + " " + cx + " " + cy + ")");
      if (mini) mini.setAttribute("transform", wheel.getAttribute("transform"));
      labels.forEach(function (text) {
        var flip = seen(text) > 180;
        if (text.wsFlip === flip) return;
        text.wsFlip = flip;
        text.setAttribute("transform", "rotate(" + (+text.getAttribute("data-angle") + (flip ? 90 : -90)).toFixed(1) +
          " " + text.getAttribute("x") + " " + text.getAttribute("y") + ")");
        text.setAttribute("text-anchor", flip ? "end" : "start");
      });
      areas.forEach(function (text) {
        var at = seen(text), low = at > 90 && at < 270, path = text.querySelector("textPath");
        if (!path || text.wsLow === low) return;
        text.wsLow = low;
        path.setAttribute("href", "#" + text.getAttribute(low ? "data-low" : "data-high"));
      });
      var w = W / zoom, h = H / zoom;
      vx = Math.min(X + W - w / 2, Math.max(X + w / 2, vx));
      vy = Math.min(Y + H - h / 2, Math.max(Y + h / 2, vy));
      svg.setAttribute("viewBox", [vx - w / 2, vy - h / 2, w, h].map(function (n) { return n.toFixed(2); }).join(" "));
      if (time) time.schedule();
    }
    // Mark, or unmark, every link in the picture and its small copy that leads where this one does.
    function pick(link) {
      var href = link.getAttribute("href"), on = !link.hasAttribute("data-picked");
      [].forEach.call(wheel.querySelectorAll("a"), function (a) {
        if (a.getAttribute("href") === href) a.toggleAttribute("data-picked", on);
      });
      (twins[href] || []).forEach(function (a) { a.toggleAttribute("data-picked", on); });
    }
    // Where the pointer is, in the picture's own units.
    function point(event) {
      var matrix = svg.getScreenCTM();
      return matrix ? new DOMPoint(event.clientX, event.clientY).matrixTransform(matrix.inverse()) : null;
    }
    function bearing(p) {
      return Math.atan2(p.x - cx, cy - p.y) * 180 / Math.PI;
    }
    function zoomAbout(p, next) {
      next = Math.min(MAX_ZOOM, Math.max(1, next));
      vx = p.x - (p.x - vx) * zoom / next;
      vy = p.y - (p.y - vy) * zoom / next;
      zoom = next;
      draw();
    }
    function minimap(label) {
      var copy = wheel.cloneNode(true), far = 0, groups = [];
      var map = document.createElement("a"), view = document.createElementNS("http://www.w3.org/2000/svg", "svg");
      if (!box.id) box.id = "ws-skilltree-" + (++made);
      [].forEach.call(copy.querySelectorAll("text, title, .ws-skilltree__next"), function (el) { el.remove(); });
      [].forEach.call(copy.querySelectorAll("[id]"), function (el) { el.removeAttribute("id"); });
      [].forEach.call(copy.querySelectorAll(".ws-skilltree__node"), function (dot) {
        far = Math.max(far, Math.hypot(dot.getAttribute("cx") - cx, dot.getAttribute("cy") - cy));
      });
      far = far || W / 2 - 46;
      [].forEach.call(copy.querySelectorAll(".ws-skilltree__arc"), function (arc) {
        var radius = /A\s*([\d.]+)/.exec(arc.getAttribute("d") || "");
        if (radius) arc.setAttribute("transform", "translate(" + cx + " " + cy + ") scale(" +
          ((far + 16) / radius[1]).toFixed(4) + ") translate(" + -cx + " " + -cy + ")");
      });
      // The copy's links are not links: the whole copy is one, back to the picture.
      [].forEach.call(copy.querySelectorAll("a[href]"), function (a) {
        var href = a.getAttribute("href");
        a.removeAttribute("href");
        (twins[href] = twins[href] || []).push(a);
        if (groups.indexOf(a.parentNode) < 0) groups.push(a.parentNode);
      });
      map.className = "ws-skilltree-map";
      map.href = "#" + box.id;
      map.title = label;
      map.setAttribute("aria-label", label);
      map.hidden = true;
      view.setAttribute("viewBox", [cx - far - 30, cy - far - 30, 2 * far + 60, 2 * far + 60].join(" "));
      view.setAttribute("aria-hidden", "true");
      view.appendChild(copy);
      map.appendChild(view);
      document.body.appendChild(map);
      mini = copy;
      var seen = new IntersectionObserver(function (entries) {
        entries.forEach(function (entry) {
          (twins["#" + entry.target.id] || []).forEach(function (a) { a.toggleAttribute("data-current", entry.isIntersecting); });
        });
        groups.forEach(function (group) { group.toggleAttribute("data-current", !!group.querySelector(":scope > a[data-current]")); });
      }, { rootMargin: -COVERED_PX + "px 0px 0px 0px" });
      Object.keys(twins).forEach(function (href) {
        var place = href.charAt(0) === "#" && document.getElementById(href.slice(1));
        if (place) seen.observe(place);
      });
      new IntersectionObserver(function (entries) {
        map.hidden = entries[entries.length - 1].isIntersecting;
      }).observe(box);
      // What a filter hides in the picture is hidden in the copy.
      new MutationObserver(function (changes) {
        changes.forEach(function (change) {
          var link = change.target.closest("a");
          (link && twins[link.getAttribute("href")] || []).forEach(function (a) {
            var twin = a.querySelector(".ws-skilltree__item");
            if (twin) twin.toggleAttribute("hidden", change.target.hasAttribute("hidden"));
          });
        });
      }).observe(wheel, { attributes: true, attributeFilter: ["hidden"], subtree: true });
    }
    function reset() {
      turn = 0;
      zoom = 1;
      vx = cx;
      vy = cy;
      if (time) time.rest();
      draw();
    }
    function timeView(data) {
      var N = Math.max(1, data.months | 0), year0 = +data.start.slice(0, 4), month0 = +data.start.slice(5, 7) - 1;
      var unit = data.unit || "commits";
      var tilt = TILT, tz = 1, tpx = 0, tpy = 0, slice = -1, from = 0, hover = null, on = false, kind = "tubes", queued = false, tdrag = null;
      // Marks on tubes that have no link of their own, by name.
      var own = {};
      var tubes = [], branches = [], most = 1, all = 0, first = N, spots = [];

      function make(tag, name, text) {
        var el = document.createElement(tag);
        if (name) el.className = name;
        if (text) el.textContent = text;
        return el;
      }
      function monthName(m) {
        var k = month0 + m;
        return MONTHS[k % 12] + " " + (year0 + Math.floor(k / 12));
      }
      function count(n) {
        return n.toLocaleString("en-US");
      }
      function tube(name, angle, radius, cells, item, link, branch) {
        var total = 0, peak = 0, peakAt = -1, by = {};
        cells.forEach(function (c) {
          total += c[1];
          by[c[0]] = c[1];
          if (c[1] > peak) { peak = c[1]; peakAt = c[0]; }
        });
        most = Math.max(most, peak);
        all += total;
        if (cells.length) first = Math.min(first, cells[0][0]);
        tubes.push({ name: name, angle: angle, radius: radius, cells: cells, by: by, total: total, peak: peak, peakAt: peakAt,
                     item: item, link: link, branch: branch });
      }
      [].forEach.call(wheel.children, function (g) {
        var arc = g.querySelector(":scope > .ws-skilltree__arc");
        if (!arc) return;
        var title = g.querySelector("text.ws-skilltree__area");
        var branch = { g: g, arc: arc, name: title ? title.textContent.trim() : "", angle: title ? +title.getAttribute("data-angle") : 0,
                       link: title && title.closest("a"), low: Infinity, high: -Infinity };
        branches.push(branch);
        [].forEach.call(g.querySelectorAll(".ws-skilltree__item"), function (item) {
          var text = item.querySelector("text[data-angle]");
          if (!text) return;
          var angle = +text.getAttribute("data-angle"), name = text.textContent.trim();
          branch.low = Math.min(branch.low, angle);
          branch.high = Math.max(branch.high, angle);
          tube(name, angle, Math.hypot(text.getAttribute("x") - cx, text.getAttribute("y") - cy), (data.items || {})[name] || [],
               item, item.closest("a"), branch);
          // For the stack: the spoke as the picture draws it, a curve from the hub and then its nodes.
          var t = tubes[tubes.length - 1], curve = item.querySelector(".ws-skilltree__link");
          var numbers = curve ? (curve.getAttribute("d").match(/-?[\d.]+/g) || []).map(Number) : [];
          t.curve = numbers.length === 8 ? numbers : null;
          t.nodes = [].map.call(item.querySelectorAll(".ws-skilltree__node"), function (dot) {
            return { x: +dot.getAttribute("cx"), y: +dot.getAttribute("cy"), on: dot.hasAttribute("data-on") };
          });
          var far = t.nodes[t.nodes.length - 1];
          t.reach = far ? Math.hypot(far.x - cx, far.y - cy) : t.radius;
        });
        var hub = g.querySelector(".ws-skilltree__hub");
        branch.hub = hub ? { x: +hub.getAttribute("cx"), y: +hub.getAttribute("cy") } : { x: cx, y: cy };
        branch.by = {};
        if (branch.low > branch.high) branch.low = branch.high = branch.angle;
      });
      tubes.forEach(function (t) {
        if (t.branch) t.cells.forEach(function (c) { t.branch.by[c[0]] = (t.branch.by[c[0]] || 0) + c[1]; });
      });
      var widest = tubes.reduce(function (r, t) { return Math.max(r, t.radius); }, 0) || W * 0.28;
      if (data.other && data.other.length) {
        tube(data.otherLabel || "Everything else", 0, 0, data.other, null, null, null);
        tubes[tubes.length - 1].nodes = [{ x: cx, y: cy, on: true }];
        tubes[tubes.length - 1].reach = 0;
      }
      // The ring the years are drawn on, the rim the branches' arcs run along, how tall the whole
      // of time stands, and the radius of a slab at the largest count.
      var ring = widest + 16, rim = ring + 16, tall = H * 0.6, wide = W * 0.045;

      var views = make("div", "ws-skilltree__views"), discButton = make("button", "ws-chip", "Disc"), stackButton = make("button", "ws-chip", "Stack"), timeButton = make("button", "ws-chip", "Tubes");
      var canvas = make("canvas", "ws-skilltree__time"), ctx = canvas.getContext("2d");
      var bar = make("div", "ws-skilltree__timebar"), label = make("label", "", "Month "), slider = make("input");
      var shown = make("output", "", "Every month"), allButton = make("button", "ws-chip", "Every month"), readout = make("p", "ws-skilltree__readout");
      // How much of time stands in the cage: all of it, or its last years.
      var spans = make("div", "ws-skilltree__spans"), spanButtons = [];
      spans.setAttribute("role", "group");
      spans.setAttribute("aria-label", "Span");
      [[N, "All years"], [60, "5 years"], [24, "2 years"], [12, "1 year"]].forEach(function (pair) {
        if (pair[0] > N || (pair[0] === N && pair[1] !== "All years")) return;
        var button = make("button", "ws-chip", pair[1]);
        button.type = "button";
        button.addEventListener("click", function () { span(pair[0]); });
        spanButtons.push([pair[0], button]);
        spans.appendChild(button);
      });
      views.setAttribute("role", "group");
      views.setAttribute("aria-label", "View");
      discButton.type = stackButton.type = timeButton.type = allButton.type = "button";
      canvas.tabIndex = 0;
      canvas.setAttribute("role", "img");
      canvas.setAttribute("aria-label", "Each thing as a tube through time, one slab a month, as wide as that month's " + unit);
      canvas.style.aspectRatio = W + " / " + H;
      slider.type = "range";
      slider.min = 0;
      slider.max = N - 1;
      slider.step = 1;
      slider.value = N - 1;
      label.appendChild(slider);
      bar.appendChild(spans);
      bar.appendChild(label);
      bar.appendChild(shown);
      bar.appendChild(allButton);
      readout.setAttribute("aria-live", "polite");
      views.appendChild(discButton);
      views.appendChild(stackButton);
      views.appendChild(timeButton);
      box.insertBefore(views, svg);
      box.appendChild(canvas);
      box.appendChild(bar);
      box.appendChild(readout);

      function marked(t) {
        if (!t.link) return !!own[t.name];
        return t.link.hasAttribute("data-picked") || (t.branch && t.branch.picked);
      }
      function place(angle, radius, z) {
        var a = (angle + turn) * Math.PI / 180, e = tilt * Math.PI / 180;
        var y = -radius * Math.cos(a);
        return { x: cx + radius * Math.sin(a), y: cy + y * Math.sin(e) - (z - tall / 2) * Math.cos(e), depth: y };
      }
      function summary(t) {
        if (!t.cells.length) return t.name + ": no " + unit + " on record";
        var text = t.name + (t.branch && t.branch.name ? " · " + t.branch.name : "") + " · " + monthName(t.cells[0][0]) +
          " to " + monthName(t.cells[t.cells.length - 1][0]) + " · " + count(t.total) + " " + unit + " · busiest " +
          monthName(t.peakAt) + " (" + count(t.peak) + ")";
        return slice < 0 ? text : text + " · " + count(t.by[slice] || 0) + " in " + monthName(slice);
      }
      function tell(live) {
        var text, focus = live.filter(marked);
        if (hover) text = summary(hover);
        else if (slice >= 0) {
          var active = live.filter(function (t) { return t.by[slice]; }).sort(function (a, b) { return b.by[slice] - a.by[slice]; });
          var sum = active.reduce(function (n, t) { return n + t.by[slice]; }, 0);
          text = monthName(slice) + ": " + (active.length ? count(sum) + " " + unit + " in " + active.length + (active.length === 1 ? " thing: " : " things: ") +
            active.slice(0, 8).map(function (t) { return t.name + " " + count(t.by[slice]); }).join(", ") +
            (active.length > 8 ? " and " + (active.length - 8) + " more" : "") : "nothing on record");
        } else if (focus.length === 1) text = summary(focus[0]);
        else if (focus.length) text = focus.length + " marked: " + count(focus.reduce(function (n, t) { return n + t.total; }, 0)) + " " + unit +
          " · " + focus.slice().sort(function (a, b) { return b.total - a.total; }).slice(0, 6).map(function (t) { return t.name + " " + count(t.total); }).join(", ") +
          (focus.length > 6 ? " and " + (focus.length - 6) + " more" : "");
        else text = "All time: " + count(all) + " " + unit + (first < N ? ", " + monthName(first) + " to " + monthName(N - 1) : "") +
          ". Point at a thing to read it, click it to mark it, or move the slider to light one month.";
        if (readout.textContent !== text) readout.textContent = text;
      }
      function paint() {
        queued = false;
        if (!on) return;
        var rect = canvas.getBoundingClientRect(), ratio = window.devicePixelRatio || 1;
        var pw = Math.max(1, Math.round(rect.width * ratio)), ph = Math.max(1, Math.round(rect.width * H / W * ratio));
        if (canvas.width !== pw || canvas.height !== ph) {
          canvas.width = pw;
          canvas.height = ph;
        }
        var k = pw / W, px = 1 / (k * tz), style = getComputedStyle(box), fg = style.color;
        var faint = style.getPropertyValue("--cmed").trim() || fg, family = style.fontFamily;
        var e = tilt * Math.PI / 180, squash = Math.sin(e), rise = Math.cos(e), slab = tall / (N - from);
        var live = tubes.filter(function (t) { return !t.item || !t.item.hasAttribute("hidden"); });
        branches.forEach(function (b) {
          b.colour = getComputedStyle(b.arc).stroke;
          b.picked = !!b.g.querySelector(":scope > a[data-picked] > .ws-skilltree__hub, :scope > a[data-picked] > .ws-skilltree__area");
        });
        var focused = live.some(marked);
        spots = [];
        ctx.setTransform(1, 0, 0, 1, 0, 0);
        ctx.clearRect(0, 0, pw, ph);
        ctx.setTransform(k * tz, 0, 0, k * tz, k * (W / 2 + tpx - tz * (X + W / 2)), k * (H / 2 + tpy - tz * (Y + H / 2)));
        ctx.lineCap = "round";
        ctx.textBaseline = "middle";

        function oval(z, radius) {
          ctx.beginPath();
          ctx.ellipse(cx, cy - (z - tall / 2) * rise, radius, Math.max(radius * squash, px / 2), 0, 0, 2 * Math.PI);
        }
        // One ring a year, each January, with the year beside it; the floor and the top close the cage.
        ctx.font = "11px " + family;
        ctx.lineWidth = px;
        ctx.strokeStyle = faint;
        ctx.fillStyle = fg;
        ctx.textAlign = "right";
        var taken = [];
        for (var m = from; m <= N; m++) {
          var january = (month0 + m) % 12 === 0;
          if (!january && m !== from && m !== N) continue;
          ctx.globalAlpha = m === from || m === N ? 0.9 : 0.45;
          oval((m - from) * slab, ring);
          ctx.stroke();
          if (january && m < N && rise > 0.2) {
            var year = String(year0 + Math.floor((month0 + m) / 12)), yy = cy - ((m - from) * slab - tall / 2) * rise;
            ctx.globalAlpha = 0.8;
            ctx.fillText(year, cx - ring - 8, yy);
            taken.push({ x0: cx - ring - 12 - ctx.measureText(year).width, y0: yy - 7, x1: cx - ring - 4, y1: yy + 7 });
          }
        }
        live.forEach(function (t) {
          var foot = place(t.angle, t.radius, 0);
          t.nx = foot.x;
          t.ntop = foot.y - tall * rise;
          if (kind === "stack") foot = place(t.angle, t.reach, 0);
          t.sx = foot.x;
          t.depth = foot.depth;
          t.bottom = foot.y;
          t.top = foot.y - tall * rise;
          t.colour = t.branch ? t.branch.colour : fg;
          t.dim = focused && !marked(t);
        });
        var order = live.slice().sort(function (a, b) { return a.depth - b.depth; });
        function slabAt(t, cell, alpha) {
          if (cell[0] < from) return;
          var r = Math.max(px * 0.75, cell[1] / most * wide), low = t.bottom - (cell[0] - from) * slab * rise, high = low - slab * rise;
          ctx.fillStyle = t.colour;
          ctx.globalAlpha = alpha * 0.6;
          ctx.fillRect(t.sx - r, high, 2 * r, Math.max(low - high, px));
          ctx.beginPath();
          ctx.ellipse(t.sx, low, r, r * squash, 0, 0, Math.PI);
          ctx.fill();
          ctx.globalAlpha = alpha;
          ctx.beginPath();
          ctx.ellipse(t.sx, high, r, Math.max(r * squash, px / 2), 0, 0, 2 * Math.PI);
          ctx.fill();
        }
        // A point of the picture, on the layer of month m.
        var turned = turn * Math.PI / 180, cosT = Math.cos(turned), sinT = Math.sin(turned);
        function lay(x, y, m) {
          var dx = x - cx, dy = y - cy;
          return [cx + dx * cosT - dy * sinT, cy + (dx * sinT + dy * cosT) * squash - ((m - from + 0.5) * slab - tall / 2) * rise];
        }
        function spoke(t, m) {
          var b = t.branch, start = b ? lay(b.hub.x, b.hub.y, m) : lay(cx, cy, m), end;
          ctx.moveTo(start[0], start[1]);
          if (t.curve) {
            var c1 = lay(t.curve[2], t.curve[3], m), c2 = lay(t.curve[4], t.curve[5], m), c3 = lay(t.curve[6], t.curve[7], m);
            ctx.bezierCurveTo(c1[0], c1[1], c2[0], c2[1], c3[0], c3[1]);
          }
          if (t.nodes.length) {
            end = lay(t.nodes[t.nodes.length - 1].x, t.nodes[t.nodes.length - 1].y, m);
            ctx.lineTo(end[0], end[1]);
          }
        }
        // One layer of the stack: the whole picture faintly, then what was active that month in its
        // colour, each lit node as large as the month's count on the one linear scale.
        function layer(m, strength) {
          var centre = lay(cx, cy, m);
          ctx.lineWidth = px;
          // The faint picture is plainer the fewer layers share the view.
          ctx.globalAlpha = (0.09 + 0.26 * Math.max(0, 1 - (N - from - 12) / 48)) * strength;
          ctx.strokeStyle = faint;
          ctx.beginPath();
          branches.forEach(function (b) {
            var hub = lay(b.hub.x, b.hub.y, m);
            ctx.moveTo(centre[0], centre[1]);
            ctx.lineTo(hub[0], hub[1]);
          });
          live.forEach(function (t) { spoke(t, m); });
          ctx.stroke();
          branches.forEach(function (b) {
            if (!b.by[m]) return;
            var hub = lay(b.hub.x, b.hub.y, m);
            ctx.globalAlpha = 0.8 * strength;
            ctx.strokeStyle = ctx.fillStyle = b.colour;
            ctx.beginPath();
            ctx.moveTo(centre[0], centre[1]);
            ctx.lineTo(hub[0], hub[1]);
            ctx.stroke();
            ctx.beginPath();
            ctx.ellipse(hub[0], hub[1], 4, Math.max(4 * squash, px), 0, 0, 2 * Math.PI);
            ctx.fill();
          });
          order.forEach(function (t) {
            var n = t.by[m];
            if (!n) return;
            var alpha = (t.dim ? 0.12 : 1) * strength, r = Math.max(1.6, n / most * wide * 0.5);
            ctx.strokeStyle = ctx.fillStyle = t.colour;
            ctx.globalAlpha = alpha * 0.8;
            ctx.lineWidth = Math.max(px, 1);
            ctx.beginPath();
            spoke(t, m);
            ctx.stroke();
            ctx.globalAlpha = alpha;
            t.nodes.forEach(function (dot) {
              if (!dot.on) return;
              var at = lay(dot.x, dot.y, m);
              ctx.beginPath();
              ctx.ellipse(at[0], at[1], r, Math.max(r * squash, px), 0, 0, 2 * Math.PI);
              ctx.fill();
            });
          });
        }
        if (kind === "stack") {
          for (var month = from; month < N; month++) layer(month, slice >= 0 && month !== slice ? 0.3 : 1);
        }
        if (kind !== "stack") order.forEach(function (t) {
          var alpha = t.dim ? 0.1 : 1;
          if (t.cells.length && t.cells[t.cells.length - 1][0] >= from) {
            // A hairline over the thing's whole life, so a quiet stretch still reads as one tube.
            ctx.globalAlpha = alpha * 0.35;
            ctx.strokeStyle = t.colour;
            ctx.lineWidth = px;
            ctx.beginPath();
            ctx.moveTo(t.sx, t.bottom - (Math.max(from, t.cells[0][0]) - from) * slab * rise);
            ctx.lineTo(t.sx, t.bottom - (t.cells[t.cells.length - 1][0] + 1 - from) * slab * rise);
            ctx.stroke();
          }
          t.cells.forEach(function (cell) { slabAt(t, cell, slice >= 0 && cell[0] !== slice ? alpha * 0.18 : alpha); });
        });
        if (slice >= 0) {
          // The picked month: a plane through the cage, and its slabs again on top of everything.
          ctx.globalAlpha = 0.07;
          ctx.fillStyle = fg;
          oval((slice - from + 0.5) * slab, ring);
          ctx.fill();
          ctx.globalAlpha = 0.9;
          ctx.strokeStyle = fg;
          ctx.lineWidth = 1.5 * px;
          ctx.stroke();
          if (kind === "stack") layer(slice, 1);
          else order.forEach(function (t) {
            if (t.by[slice]) slabAt(t, [slice, t.by[slice]], t.dim ? 0.25 : 1);
          });
        }
        // The top: each branch's arc and name, a dot where each tube ends, and the names that fit.
        // A name is drawn over a rim of the page's colour, so it reads on top of a slab.
        var ground = style.getPropertyValue("--cbg").trim() || "transparent";
        function write(text, x, y, colour) {
          ctx.globalAlpha = 1;
          ctx.textAlign = "left";
          ctx.lineJoin = "round";
          ctx.lineWidth = 3;
          ctx.strokeStyle = ground;
          ctx.strokeText(text, x, y);
          ctx.fillStyle = colour;
          ctx.fillText(text, x, y);
        }
        function fits(x, y, width, height) {
          var box = { x0: x, y0: y - height / 2, x1: x + width, y1: y + height / 2 };
          if (taken.some(function (o) { return box.x0 < o.x1 && box.x1 > o.x0 && box.y0 < o.y1 && box.y1 > o.y0; })) return null;
          taken.push(box);
          return box;
        }
        branches.forEach(function (b) {
          ctx.globalAlpha = 1;
          ctx.strokeStyle = b.colour;
          ctx.lineWidth = b.picked ? 6 : 3;
          ctx.beginPath();
          for (var a = b.low - 2; a <= b.high + 2.01; a += Math.min(3, Math.max(0.5, b.high - b.low + 4))) {
            var p = place(a, rim, tall);
            if (a === b.low - 2) ctx.moveTo(p.x, p.y); else ctx.lineTo(p.x, p.y);
          }
          ctx.stroke();
          if (!b.name) return;
          ctx.font = "700 12px " + family;
          var at = place((b.low + b.high) / 2, rim + 14, tall), width = ctx.measureText(b.name).width;
          var side = at.x > cx + 1 ? 0 : at.x < cx - 1 ? -width : -width / 2;
          var held = fits(at.x + side - 3, at.y + (at.depth < 0 ? -9 : 9), width + 6, 16);
          if (!held) return;
          write(b.name, at.x + side, at.y + (at.depth < 0 ? -9 : 9), b.colour);
          if (b.link) spots.push({ box: held, link: b.link });
        });
        order.forEach(function (t) {
          ctx.globalAlpha = t.dim ? 0.25 : 1;
          ctx.fillStyle = ctx.strokeStyle = t.colour;
          ctx.lineWidth = px;
          ctx.beginPath();
          ctx.arc(t.nx, t.ntop, 2.5, 0, 2 * Math.PI);
          if (t.cells.length) ctx.fill(); else ctx.stroke();
        });
        var rank = function (t) {
          return (t === hover ? 4e9 : 0) + (marked(t) ? 2e9 : 0) + (slice >= 0 ? (t.by[slice] || 0) * 1e3 : 0) + t.total;
        };
        live.slice().sort(function (a, b) { return rank(b) - rank(a); }).forEach(function (t) {
          var chosen = t === hover || marked(t);
          if (!chosen && (focused || (slice >= 0 ? !t.by[slice] : !t.total))) return;
          var text = slice >= 0 && t.by[slice] ? t.name + " " + count(t.by[slice]) : t.name;
          ctx.font = (chosen ? "700 " : "") + "12px " + family;
          var width = ctx.measureText(text).width, left = t.nx >= cx, x = left ? t.nx + 7 : t.nx - 7 - width;
          var held = fits(x - 2, t.ntop - 9, width + 4, 14);
          if (!held && t === hover) held = { x0: x - 2, y0: t.ntop - 16, x1: x + width + 2, y1: t.ntop - 2 };
          if (!held) return;
          if (t === hover) {
            // The pointed-at name is always drawn, on a patch of the page's colour, over whatever is there.
            ctx.globalAlpha = 1;
            ctx.fillStyle = ground;
            ctx.fillRect(held.x0, held.y0, held.x1 - held.x0, held.y1 - held.y0);
          }
          write(text, x, t.ntop - 9, fg);
          spots.push({ box: held, tube: t });
        });
        ctx.globalAlpha = 1;
        canvas.setAttribute("data-tilt", tilt.toFixed(1));
        canvas.setAttribute("data-slice", slice);
        canvas.setAttribute("data-from", from);
        tell(live);
      }
      function schedule() {
        if (!on || queued) return;
        queued = true;
        requestAnimationFrame(paint);
      }
      // Where the pointer is: in the canvas's own units (lx, ly) and in the picture's (x, y).
      function spot(event) {
        var r = canvas.getBoundingClientRect(), lx = (event.clientX - r.left) / r.width * W, ly = (event.clientY - r.top) / r.height * H;
        return { lx: lx, ly: ly, x: (lx - W / 2 - tpx) / tz + X + W / 2, y: (ly - H / 2 - tpy) / tz + Y + H / 2 };
      }
      // What is under the pointer: a name, else the nearest tube it is on.
      function under(p) {
        for (var i = spots.length - 1; i >= 0; i--) {
          var b = spots[i].box;
          if (p.x >= b.x0 && p.x <= b.x1 && p.y >= b.y0 && p.y <= b.y1) return spots[i];
        }
        var best = null, reach = Math.max(6, 6 / tz);
        tubes.forEach(function (t) {
          if (t.sx === undefined || (t.item && t.item.hasAttribute("hidden"))) return;
          var rise = Math.cos(tilt * Math.PI / 180), slab = tall / (N - from);
          var low = t.cells.length ? t.bottom - Math.max(0, t.cells[0][0] - from) * slab * rise : t.top;
          var off = Math.abs(p.x - t.sx);
          if (off > reach || p.y < t.top - 6 || p.y > low + 6) return;
          if (!best || off < best.off - 0.5 || (Math.abs(off - best.off) <= 0.5 && t.depth > best.tube.depth)) best = { tube: t, off: off };
        });
        return best;
      }
      function hold() {
        var most = (tz - 1) / 2;
        tpx = Math.min(most * W, Math.max(-most * W, tpx));
        tpy = Math.min(most * H, Math.max(-most * H, tpy));
      }
      function zoomTime(p, next) {
        next = Math.min(MAX_ZOOM, Math.max(1, next));
        tpx = p.lx - W / 2 - (p.x - X - W / 2) * next;
        tpy = p.ly - H / 2 - (p.y - Y - H / 2) * next;
        tz = next;
        hold();
        schedule();
      }
      function show(view) {
        on = view !== "disc";
        if (on) kind = view;
        box.setAttribute("data-view", view);
        [[discButton, "disc"], [stackButton, "stack"], [timeButton, "tubes"]].forEach(function (pair) {
          pair[0].classList.toggle("ws-chip--active", pair[1] === view);
          pair[0].setAttribute("aria-pressed", String(pair[1] === view));
        });
        canvas.setAttribute("aria-label", kind === "stack" ?
          "The picture stacked once a month through time, lit where a thing had " + unit + " that month" :
          "Each thing as a tube through time, one slab a month, as wide as that month's " + unit);
        schedule();
      }
      discButton.addEventListener("click", function () { show("disc"); });
      stackButton.addEventListener("click", function () { show("stack"); });
      timeButton.addEventListener("click", function () { show("tubes"); });
      slider.addEventListener("input", function () {
        slice = +slider.value;
        shown.textContent = monthName(slice);
        schedule();
      });
      allButton.addEventListener("click", function () {
        slice = -1;
        shown.textContent = "Every month";
        schedule();
      });
      function span(months) {
        from = N - months;
        slider.min = from;
        if (slice >= 0 && slice < from) {
          slice = -1;
          shown.textContent = "Every month";
        }
        if (slice < 0) slider.value = N - 1;
        spanButtons.forEach(function (pair) {
          pair[1].classList.toggle("ws-chip--active", pair[0] === months);
          pair[1].setAttribute("aria-pressed", String(pair[0] === months));
        });
        schedule();
      }
      span(N);
      canvas.addEventListener("pointerdown", function (event) {
        if (event.button !== 0 || event.pointerType === "touch") return;
        var p = spot(event);
        tdrag = { id: event.pointerId, x: event.clientX, y: event.clientY, moved: false, move: event.shiftKey,
                  turn: turn, tilt: tilt, px: tpx, py: tpy, scale: W / canvas.getBoundingClientRect().width, at: p };
      });
      canvas.addEventListener("pointermove", function (event) {
        if (!tdrag) {
          var hit = under(spot(event)), next = hit && hit.tube || null;
          canvas.style.cursor = hit ? "pointer" : "";
          if (next !== hover) {
            hover = next;
            schedule();
          }
          return;
        }
        if (event.pointerId !== tdrag.id) return;
        var dx = event.clientX - tdrag.x, dy = event.clientY - tdrag.y;
        if (!tdrag.moved) {
          if (Math.abs(dx) + Math.abs(dy) < DRAG_PX) return;
          tdrag.moved = true;
          canvas.setPointerCapture(tdrag.id);
          box.setAttribute("data-dragging", "");
        }
        if (tdrag.move) {
          tpx = tdrag.px + dx * tdrag.scale;
          tpy = tdrag.py + dy * tdrag.scale;
          hold();
        } else {
          turn = tdrag.turn + dx * 0.4;
          tilt = Math.min(90, Math.max(0, tdrag.tilt + dy * 0.3));
        }
        draw();
      });
      function letGo(event) {
        if (!tdrag || event.pointerId !== tdrag.id) return;
        var was = tdrag;
        tdrag = null;
        if (was.moved) {
          box.removeAttribute("data-dragging");
          return;
        }
        if (event.type !== "pointerup") return;
        // A press that did not move is a click: it marks what it is on.
        var hit = under(was.at);
        if (!hit) return;
        var link = hit.link || hit.tube.link;
        if (link) pick(link);
        else own[hit.tube.name] = !own[hit.tube.name];
        schedule();
      }
      canvas.addEventListener("pointerup", letGo);
      canvas.addEventListener("pointercancel", letGo);
      canvas.addEventListener("pointerleave", function () {
        if (!hover || tdrag) return;
        hover = null;
        schedule();
      });
      canvas.addEventListener("dblclick", function (event) {
        if (under(spot(event))) return;
        event.preventDefault();
        reset();
      });
      canvas.addEventListener("wheel", function (event) {
        var unit = event.deltaMode === 1 ? 16 : event.deltaMode === 2 ? 400 : 1;
        if (event.ctrlKey || event.metaKey) {
          event.preventDefault();
          zoomTime(spot(event), tz * Math.exp(-Math.max(-25, Math.min(25, event.deltaY * unit)) * 0.01));
        } else if (tz > 1) {
          var scale = W / canvas.getBoundingClientRect().width, beforeX = tpx, beforeY = tpy;
          tpx -= event.deltaX * unit * scale;
          tpy -= event.deltaY * unit * scale;
          hold();
          schedule();
          if (tpx !== beforeX || tpy !== beforeY) event.preventDefault();
        }
      }, { passive: false });
      canvas.addEventListener("keydown", function (event) {
        if (event.ctrlKey || event.metaKey || event.altKey) return;
        var key = event.key, middle = { lx: W / 2, ly: H / 2, x: (-tpx) / tz + X + W / 2, y: (-tpy) / tz + Y + H / 2 };
        if (key === "ArrowLeft" || key === "ArrowRight") turn += key === "ArrowLeft" ? -5 : 5;
        else if (key === "ArrowUp" || key === "ArrowDown") tilt = Math.min(90, Math.max(0, tilt + (key === "ArrowUp" ? -5 : 5)));
        else if (key === "+" || key === "=") return event.preventDefault(), zoomTime(middle, tz * 1.25);
        else if (key === "-") return event.preventDefault(), zoomTime(middle, tz / 1.25);
        else if (key === "0" || (key === "Escape" && (tz !== 1 || turn !== 0 || tilt !== TILT))) return event.preventDefault(), reset();
        else return;
        event.preventDefault();
        draw();
      });
      // A mark made in the picture, a filter and a change of theme all show here too.
      new MutationObserver(schedule).observe(wheel, { attributes: true, attributeFilter: ["hidden", "data-picked"], subtree: true });
      new MutationObserver(schedule).observe(document.documentElement, { attributes: true, attributeFilter: ["data-theme"] });
      if (window.ResizeObserver) new ResizeObserver(schedule).observe(canvas);
      box.wsTubeAt = function (name) {
        var t = tubes.filter(function (o) { return o.name === name; })[0], r = canvas.getBoundingClientRect();
        if (!t || t.sx === undefined) return null;
        return { x: r.left + ((t.sx - X - W / 2) * tz + W / 2 + tpx) / W * r.width, y: r.top + ((t.top - Y - H / 2) * tz + H / 2 + tpy) / H * r.height };
      };
      show("disc");
      return {
        schedule: schedule,
        rest: function () {
          tilt = TILT;
          tz = 1;
          tpx = tpy = 0;
        }
      };
    }

    svg.addEventListener("pointerdown", function (event) {
      if (event.button !== 0 || event.pointerType === "touch") return;
      var p = point(event);
      if (!p) return;
      drag = { id: event.pointerId, x: event.clientX, y: event.clientY, moved: false, move: event.shiftKey,
               bearing: bearing(p), turn: turn, px: p.x, py: p.y };
    });
    svg.addEventListener("pointermove", function (event) {
      if (!drag || event.pointerId !== drag.id) return;
      if (!drag.moved) {
        if (Math.abs(event.clientX - drag.x) + Math.abs(event.clientY - drag.y) < DRAG_PX) return;
        drag.moved = true;
        svg.setPointerCapture(drag.id);
        box.setAttribute("data-dragging", "");
      }
      var p = point(event);
      if (!p) return;
      if (drag.move) {
        // Keep the grabbed spot under the pointer.
        vx += drag.px - p.x;
        vy += drag.py - p.y;
      } else {
        turn = drag.turn + bearing(p) - drag.bearing;
      }
      draw();
    });
    function release(event) {
      if (!drag || event.pointerId !== drag.id) return;
      if (drag.moved) {
        box.removeAttribute("data-dragging");
        // The click that ends a drag opens nothing.
        suppress = true;
        setTimeout(function () { suppress = false; }, 0);
      }
      drag = null;
    }
    svg.addEventListener("pointerup", release);
    svg.addEventListener("pointercancel", release);
    svg.addEventListener("click", function (event) {
      if (suppress) {
        event.preventDefault();
        event.stopPropagation();
        suppress = false;
        return;
      }
      var link = event.target.closest("a");
      if (!link || !wheel.contains(link)) return;
      pick(link);
    }, true);
    // A drag that starts on a link turns the wheel like any other; the browser's own drag of the link never starts.
    svg.addEventListener("dragstart", function (event) { event.preventDefault(); });
    svg.addEventListener("dblclick", function (event) {
      if (event.target.closest("a")) return;
      event.preventDefault();
      reset();
    });
    svg.addEventListener("wheel", function (event) {
      var unit = event.deltaMode === 1 ? 16 : event.deltaMode === 2 ? 400 : 1;
      if (event.ctrlKey || event.metaKey) {
        var p = point(event);
        if (!p) return;
        event.preventDefault();
        // A pinch sends small steps; a mouse wheel's notch is capped to about a quarter each.
        zoomAbout(p, zoom * Math.exp(-Math.max(-25, Math.min(25, event.deltaY * unit)) * 0.01));
      } else if (zoom > 1) {
        var matrix = svg.getScreenCTM(), scale = matrix ? 1 / matrix.a : 1, beforeX = vx, beforeY = vy;
        vx += event.deltaX * unit * scale;
        vy += event.deltaY * unit * scale;
        draw();
        // At the picture's edge the scroll goes on to the page.
        if (vx !== beforeX || vy !== beforeY) event.preventDefault();
      }
    }, { passive: false });
    svg.addEventListener("keydown", function (event) {
      if (event.ctrlKey || event.metaKey || event.altKey) return;
      var key = event.key;
      if (key === "ArrowLeft" || key === "ArrowRight") {
        turn += key === "ArrowLeft" ? -5 : 5;
        draw();
      } else if (key === "+" || key === "=") zoomAbout({ x: vx, y: vy }, zoom * 1.25);
      else if (key === "-") zoomAbout({ x: vx, y: vy }, zoom / 1.25);
      else if (key === "0" || (key === "Escape" && (zoom !== 1 || turn !== 0))) reset();
      else return;
      event.preventDefault();
    });
    if (!svg.hasAttribute("tabindex")) svg.setAttribute("tabindex", "0");
    box.setAttribute("data-live", "");
    if (box.hasAttribute("data-minimap") && window.IntersectionObserver) minimap(box.getAttribute("data-minimap") || "Back to the picture");
    var history = box.querySelector("script.ws-skilltree__history");
    if (history) {
      try { time = timeView(JSON.parse(history.textContent)); } catch (error) { console.error("skilltree: the history is not readable", error); }
    }
    draw();
  }

  function mountAll() {
    [].forEach.call(document.querySelectorAll(".ws-skilltree"), mount);
  }
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", mountAll);
  else mountAll();
})();
(function () {
  if (window.wsHighlight) return;
  window.wsHighlight = true;

  function words(list) { return "\\b(?:" + list.split(" ").join("|") + ")\\b"; }
  var NUMBER = "\\b0[xX][\\da-fA-F_]+\\b|\\b\\d[\\d_]*(?:\\.\\d+)?(?:[eE][+-]?\\d+)?\\b";
  var DQ = '"(?:[^"\\\\]|\\\\.)*(?:"|$)';
  var SQ = "'(?:[^'\\\\]|\\\\.)*(?:'|$)";

  /* A rule is [class, source] or, for text that can run over several lines, [class, source, close]:
     the match opens the token and it lasts through the first match of close. Sources hold no
     capturing group. The class letters: k keyword, s string, c comment, n number, f function name,
     t type or class name, l literal (true, null), m meta (decorator, variable, parameter),
     p property or key, g markup tag. */
  var JS_KEYWORDS = words("break case catch class const continue debugger default delete do else enum export " +
    "extends finally for from function if implements import in instanceof interface let new package " +
    "private protected public readonly return static super switch this throw try typeof var void while " +
    "with yield async await as satisfies namespace declare abstract keyof infer");
  var JS = [
    ["c", "//.*"],
    ["c", "/\\*", "\\*/"],
    ["s", "`", "`"],
    ["s", DQ],
    ["s", SQ],
    ["k", JS_KEYWORDS],
    ["k", "\\btype(?=\\s+[A-Za-z_$])"],
    ["l", words("true false null undefined NaN Infinity")],
    ["t", words("string number boolean unknown any never object bigint symbol")],
    ["n", NUMBER],
    ["f", "[A-Za-z_$][\\w$]*(?=\\()"],
    ["t", "\\b[A-Z][\\w$]*\\b"]
  ];
  var JSX = [["g", "(?<![\\w)\\]])</?(?=[A-Za-z])[\\w.]*"]];
  var PY = [
    ["c", "#.*"],
    ["s", "[rRbBfFuU]{0,2}\"\"\"", "\"\"\""],
    ["s", "[rRbBfFuU]{0,2}'''", "'''"],
    ["s", "[rRbBfFuU]{0,2}" + DQ],
    ["s", "[rRbBfFuU]{0,2}" + SQ],
    ["m", "@[A-Za-z_][\\w.]*"],
    ["k", words("and as assert async await break class continue def del elif else except finally for from " +
      "global if import in is lambda nonlocal not or pass raise return try while with yield match case")],
    ["l", words("True False None")],
    ["t", words("int str float bool bytes list dict set tuple object")],
    ["n", NUMBER],
    ["f", "[A-Za-z_]\\w*(?=\\()"],
    ["t", "\\b[A-Z][A-Za-z0-9_]*\\b"]
  ];
  var SQL = [
    ["c", "--.*"],
    ["c", "/\\*", "\\*/"],
    ["s", "'(?:[^']|'')*(?:'|$)"],
    ["p", '"[^"]*(?:"|$)'],
    ["m", "\\$\\d+|:[A-Za-z_]\\w*|%\\(\\w+\\)s"],
    ["k", words("select from where and or not in is as on join left right inner outer full cross using group by " +
      "order having limit offset union all distinct insert into values update set delete create alter drop " +
      "table index view schema column add constraint primary key foreign references unique default check " +
      "with recursive case when then else end exists between like ilike asc desc returning begin commit " +
      "rollback grant revoke trigger function replace if cascade over partition filter")],
    ["l", words("null true false")],
    ["t", words("int integer bigint smallint text varchar char numeric decimal real boolean bool timestamp " +
      "timestamptz date time uuid json jsonb serial bigserial bytea")],
    ["n", NUMBER],
    ["f", "[A-Za-z_]\\w*(?=\\()"]
  ];
  var JSON_RULES = [
    ["p", DQ + "(?=\\s*:)"],
    ["s", DQ],
    ["l", words("true false null")],
    ["n", "-?" + NUMBER]
  ];
  var BASH = [
    ["c", "(?<!\\S)#.*"],
    ["s", DQ],
    ["s", "'[^']*(?:'|$)"],
    ["m", "\\$\\{[^}]*\\}|\\$[A-Za-z_]\\w*|\\$[0-9@#?!*$-]"],
    ["k", words("if then else elif fi for while until do done case esac in function select return exit export " +
      "local readonly set unset source alias")],
    ["p", "(?<=\\s)--?[A-Za-z][\\w-]*"],
    ["n", NUMBER]
  ];
  var YAML = [
    ["c", "(?<!\\S)#.*"],
    ["p", "(?:\"[^\"]*\"|'[^']*'|[A-Za-z_][\\w.-]*)(?=\\s*:(?:\\s|$))"],
    ["s", DQ],
    ["s", SQ],
    ["m", "[&*][\\w-]+"],
    ["l", words("true false null yes no") + "|~"],
    ["n", NUMBER]
  ];

  var LANGUAGES = {
    python: { rules: PY }, py: "python",
    typescript: { rules: JS }, ts: "typescript",
    tsx: { rules: JS.concat(JSX) },
    javascript: { rules: JS }, js: "javascript", mjs: "javascript", cjs: "javascript",
    jsx: { rules: JS.concat(JSX) },
    sql: { rules: SQL, flags: "gi" },
    json: { rules: JSON_RULES },
    bash: { rules: BASH }, sh: "bash", shell: "bash", zsh: "bash",
    yaml: { rules: YAML }, yml: "yaml"
  };
  function language(name) {
    var entry = LANGUAGES[String(name || "").toLowerCase()];
    if (typeof entry === "string") entry = LANGUAGES[entry];
    if (!entry) return null;
    if (!entry.matcher) {
      entry.matcher = new RegExp(entry.rules.map(function (rule) { return "(" + rule[1] + ")"; }).join("|"),
        entry.flags || "g");
    }
    return entry;
  }

  function escape(text) {
    return text.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
  }
  function span(cls, text) { return text ? '<span class="ws-hl-' + cls + '">' + escape(text) + "</span>" : ""; }

  /* One line of code as HTML. `open` is the multi-line token the previous line left open
     ({cls, close: RegExp}) or null; returns {html, open} for the next line. */
  function line(entry, text, open) {
    var out = "", position = 0;
    function close(cls, closer, from) {
      closer.lastIndex = from;
      var end = closer.exec(text);
      if (!end) { out += span(cls, text.slice(position)); position = text.length; return { cls: cls, close: closer }; }
      out += span(cls, text.slice(position, end.index + end[0].length));
      position = end.index + end[0].length;
      return null;
    }
    if (open) open = close(open.cls, open.close, 0);
    var matcher = entry.matcher, rules = entry.rules;
    while (!open && position < text.length) {
      matcher.lastIndex = position;
      var found = matcher.exec(text);
      if (!found) break;
      if (found[0] === "") { matcher.lastIndex++; continue; }
      var which = 0;
      while (found[which + 1] === undefined) which++;
      out += escape(text.slice(position, found.index));
      position = found.index;
      var rule = rules[which];
      if (rule[2]) {
        var closer = new RegExp(rule[2], "g");
        var after = found.index + found[0].length;
        closer.lastIndex = after;
        var end = closer.exec(text);
        var stop = end ? end.index + end[0].length : text.length;
        out += span(rule[0], text.slice(found.index, stop));
        position = stop;
        if (!end) open = { cls: rule[0], close: closer };
      } else {
        out += span(rule[0], found[0]);
        position = found.index + found[0].length;
      }
    }
    out += escape(text.slice(position));
    return { html: out, open: open };
  }

  function plainBlock(code, entry) {
    var lines = code.textContent.split("\n"), open = null, out = [];
    lines.forEach(function (text) {
      var done = line(entry, text, open);
      open = done.open;
      out.push(done.html);
    });
    code.innerHTML = out.join("\n");
  }

  var EXTENSIONS = {
    py: "python", pyi: "python", ts: "typescript", mts: "typescript", cts: "typescript", tsx: "tsx",
    js: "javascript", mjs: "javascript", cjs: "javascript", jsx: "jsx", sql: "sql", json: "json",
    sh: "bash", bash: "bash", zsh: "bash", yaml: "yaml", yml: "yaml"
  };
  function languageOfPath(path) {
    var match = /\.([A-Za-z0-9]+)$/.exec((path || "").trim().split(/\s/)[0]);
    return match ? EXTENSIONS[match[1].toLowerCase()] || null : null;
  }

  var FILE_HEADER = /^(?:diff |index |--- |\+\+\+ |new file mode|deleted file mode|old mode|new mode|similarity index|rename from|rename to|Binary files )/;
  var HUNK = /^@@+ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/;

  function diffBlock(code, fallback) {
    var lines = code.textContent.split("\n");
    var endsWithBreak = lines.length > 1 && lines[lines.length - 1] === "";
    if (endsWithBreak) lines.pop();
    var entry = fallback ? language(fallback) : null;
    var oldLeft = 0, newLeft = 0, inHunk = false;
    var oldOpen = null, newOpen = null;
    var out = [];
    lines.forEach(function (text, number) {
      var kind, body = null;
      var lineEnd = number < lines.length - 1 || endsWithBreak ? "\n" : "";
      var hunk = HUNK.exec(text);
      if (hunk) {
        kind = "hunk";
        oldLeft = hunk[2] === undefined ? 1 : +hunk[2];
        newLeft = hunk[4] === undefined ? 1 : +hunk[4];
        inHunk = true;
        oldOpen = newOpen = null;
      } else if (inHunk && (oldLeft > 0 || newLeft > 0) && !/^\\/.test(text)) {
        var mark = text.charAt(0);
        if (mark === "+") { kind = "add"; newLeft--; }
        else if (mark === "-") { kind = "del"; oldLeft--; }
        else { kind = "ctx"; oldLeft--; newLeft--; }
        body = text.slice(1);
      } else if (FILE_HEADER.test(text)) {
        kind = "file";
        inHunk = false;
        var path = /^(?:\+\+\+ b\/|\+\+\+ |--- a\/|--- )(.*)$/.exec(text);
        var named = path && path[1] !== "/dev/null" ? languageOfPath(path[1]) :
          (/^diff --git a\/\S+ b\/(\S+)/.exec(text) ? languageOfPath(/^diff --git a\/\S+ b\/(\S+)/.exec(text)[1]) : null);
        if (named && (!fallback || /^\+\+\+ |^--- |^diff /.test(text))) entry = language(named) || entry;
      } else if (/^\\/.test(text)) {
        kind = "note";
      } else if (inHunk) {
        // a line outside the counts a hunk header gave: a hand-edited diff; read it by its first character
        var first = text.charAt(0);
        kind = first === "+" ? "add" : first === "-" ? "del" : first === " " || text === "" ? "ctx" : "note";
        if (kind !== "note") body = text.slice(1);
      } else {
        kind = "note";
      }
      var html;
      if (body !== null) {
        var marker = text.charAt(0);
        var inner = escape(body);
        if (entry) {
          if (kind === "add") { var added = line(entry, body, newOpen); newOpen = added.open; inner = added.html; }
          else if (kind === "del") { var removed = line(entry, body, oldOpen); oldOpen = removed.open; inner = removed.html; }
          else {
            var oldSide = line(entry, body, oldOpen), newSide = line(entry, body, newOpen);
            oldOpen = oldSide.open; newOpen = newSide.open; inner = newSide.html;
          }
        }
        html = '<span class="ws-dl ws-dl--' + kind + '"><span class="ws-dm">' + escape(marker) + "</span>" + inner + lineEnd + "</span>";
      } else {
        html = '<span class="ws-dl ws-dl--' + kind + '">' + escape(text) + lineEnd + "</span>";
      }
      out.push(html);
    });
    code.innerHTML = out.join("");
    code.classList.add("ws-hl-diff");
  }

  function highlight(code) {
    if (code.hasAttribute("data-ws-highlighted")) return;
    var names = [].filter.call(code.classList, function (name) { return /^language-/.test(name); })
      .map(function (name) { return name.slice(9); });
    if (!names.length) return;
    var text = code.textContent;
    if (names.indexOf("diff") >= 0) {
      var other = names.filter(function (name) { return name !== "diff" && language(name); })[0];
      diffBlock(code, other || null);
    } else {
      var entry = names.map(language).filter(Boolean)[0];
      if (!entry) return;
      plainBlock(code, entry);
    }
    code.setAttribute("data-ws-highlighted", "");
    if (code.textContent !== text) {
      code.textContent = text; // never leave a block whose text differs from what was written
      code.removeAttribute("data-ws-highlighted");
    }
  }

  function ink(n) { return "color-mix(in oklab, var(--ws-tone-" + n + ") 52%, var(--cfg))"; }
  var CSS = [
    "pre > code.ws-hl-diff { display: block; }",
    ".ws-dl { display: block; }",
    // A band reaches the block's edges: the block pads 0.8em, a band takes it back and puts it inside.
    ".ws-hl-diff .ws-dl { margin: 0 -0.8em; padding: 0 0.8em; }",
    // A long line wraps under its code, not under its + or -.
    ".ws-dl--add, .ws-dl--del, .ws-dl--ctx { padding-left: calc(0.8em + 1ch); text-indent: -1ch; }",
    ".ws-dl--add { background: color-mix(in oklab, var(--ws-good) 24%, var(--clight)); }",
    ".ws-dl--del { background: color-mix(in oklab, var(--ws-bad) 24%, var(--clight)); }",
    ".ws-dl--ctx { color: var(--cdark); }",
    ".ws-dl--hunk { color: color-mix(in oklab, var(--cdark) 60%, var(--cfg)); background: color-mix(in oklab, var(--clink) 14%, var(--clight)); }",
    ".ws-dl--file { color: var(--cfg); font-weight: 700; background: color-mix(in oklab, var(--cfg) 12%, var(--clight)); }",
    ".ws-dl--note { color: var(--cdark); font-style: italic; }",
    // The tone colours are measured on the page; a band tints what sits under them, so each is pulled
    // toward the text colour until it reads on the tinted band as well.
    ".ws-dl--add .ws-dm { color: color-mix(in oklab, var(--ws-good) 55%, var(--cfg)); font-weight: 700; }",
    ".ws-dl--del .ws-dm { color: color-mix(in oklab, var(--ws-bad) 55%, var(--cfg)); font-weight: 700; }",
    ".ws-hl-k { color: " + ink("5") + "; }",
    ".ws-hl-s { color: " + ink("4") + "; }",
    ".ws-hl-c { color: color-mix(in oklab, var(--cdark) 70%, var(--cfg)); font-style: italic; }",
    ".ws-hl-n, .ws-hl-f, .ws-hl-p { color: " + ink("3") + "; }",
    ".ws-hl-t { color: " + ink("7") + "; }",
    ".ws-hl-l, .ws-hl-m { color: " + ink("6") + "; }",
    ".ws-hl-g { color: " + ink("1") + "; }"
  ].join("\n");

  function start() {
    var blocks = [].slice.call(document.querySelectorAll('pre > code[class*="language-"]'));
    if (!blocks.length) return;
    var style = document.createElement("style");
    style.setAttribute("data-ws", "highlight");
    style.textContent = CSS;
    document.head.appendChild(style);
    blocks.forEach(highlight);
  }
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", start);
  else start();
})();
