// Turns a web page into a short text with numbered elements, and finds those elements again.
// Runs in an isolated world: the page's own scripts can neither see nor change what is here.
(() => {
  const MAX_BYTES = 9000, MAX_TEXT = 2800, MAX_ELEMENTS = 150, LABEL = 90;
  const SKIP = new Set(["SCRIPT", "STYLE", "NOSCRIPT", "SVG", "META", "TEMPLATE", "LINK", "HEAD", "CANVAS", "VIDEO", "AUDIO", "OBJECT", "EMBED"]);
  const NATIVE = new Set(["BUTTON", "INPUT", "TEXTAREA", "SELECT", "SUMMARY"]);
  const ROLES = new Set(["button", "link", "tab", "menuitem", "checkbox", "combobox", "textbox", "option", "radio", "switch", "searchbox", "menuitemcheckbox", "menuitemradio"]);
  const BLOCK = /^(block|flex|grid|list-item|table|table-row|table-cell|flow-root)$/;
  const SECRET = /password|one-time-code|cc-(number|csc|exp)/;
  const encoder = new TextEncoder();
  const bytes = s => encoder.encode(s).length;
  let stamped = [];

  /** One line without invisible characters, which could hide text from a person or fake the layout of the snapshot. */
  const clean = (s, max = LABEL) => {
    s = (s || "").slice(0, max * 8).replace(/[\u0000-\u001f\u007f-\u009f\u00ad\u200b-\u200f\u2028-\u202e\u2060-\u206f\ufeff\u{e0000}-\u{e007f}]+/gu, " ").replace(/\s+/g, " ").trim();
    return s.length > max ? s.slice(0, max - 1).replace(/[\ud800-\udbff]$/, "") + "…" : s;
  };
  const quote = (s, max) => JSON.stringify(clean(s, max));
  const tag = e => e.tagName.toUpperCase();
  const role = e => (e.getAttribute("role") || "").trim().split(/\s+/)[0].toLowerCase();
  const type = e => (tag(e) === "INPUT" ? e.type : "");
  const secret = e => type(e) === "password" || SECRET.test((e.getAttribute("autocomplete") || "").toLowerCase());

  /** The document inside a frame, or null when it belongs to another site. */
  const inside = e => {
    if (tag(e) !== "IFRAME" && tag(e) !== "FRAME") return null;
    try { return e.contentDocument; } catch { return null; }
  };
  /** Children as they are drawn: through open shadow roots, slots and frames of the same site. */
  const children = n => {
    if (n.nodeType !== 1) return n.childNodes;
    if (n.shadowRoot) return n.shadowRoot.childNodes;
    if (tag(n) === "SLOT") { const a = n.assignedNodes(); if (a.length) return a; }
    const d = inside(n);
    return d ? (d.body ? [d.body] : []) : n.childNodes;
  };
  const parent = n => {
    if (n.assignedSlot) return n.assignedSlot;
    const p = n.parentNode;
    if (!p) return null;
    if (p.nodeType === 11) return p.host || null;
    if (p.nodeType === 9) { try { return p.defaultView?.frameElement || null; } catch { return null; } }
    return p;
  };
  const within = (n, box) => { for (; n; n = parent(n)) if (n === box) return true; return false; };
  /** Where the element's frame sits in the window. */
  const offset = e => {
    let x = 0, y = 0;
    try {
      for (let f = e.ownerDocument.defaultView?.frameElement; f; f = f.ownerDocument.defaultView?.frameElement) {
        const r = f.getBoundingClientRect(); x += r.left + f.clientLeft; y += r.top + f.clientTop;
      }
    } catch { }
    return [x, y];
  };
  const hit = (x, y) => {
    let d = document, e = null;
    for (; ;) {
      const h = d.elementFromPoint(x, y);
      if (!h || h === e) return e;
      e = h;
      const inner = inside(e);
      if (e.shadowRoot) d = e.shadowRoot;
      else if (inner) { const r = e.getBoundingClientRect(); x -= r.left + e.clientLeft; y -= r.top + e.clientTop; d = inner; }
      else return e;
    }
  };
  const focused = () => {
    let e = document.activeElement;
    for (; e;) { const n = e.shadowRoot ? e.shadowRoot.activeElement : inside(e)?.activeElement; if (!n) break; e = n; }
    return e;
  };

  const textOf = (n, max = LABEL) => {
    let s = "", steps = 0;
    const walk = n => {
      if (s.length > max * 2 || ++steps > 400) return;
      if (n.nodeType === 3) { s += n.data; return; }
      if (n.nodeType !== 1 || SKIP.has(tag(n)) || n.getAttribute("aria-hidden") === "true") return;
      if (tag(n) === "IMG") { s += " " + (n.alt || "") + " "; return; }
      if (tag(n) !== "SLOT" && !n.checkVisibility({ visibilityProperty: true }) && getComputedStyle(n).display !== "contents") return;
      const gap = tag(n) !== "SPAN" && tag(n) !== "B" && tag(n) !== "EM" && tag(n) !== "STRONG" && tag(n) !== "MARK";
      if (gap) s += " ";
      for (const c of children(n)) walk(c);
      if (gap) s += " ";
    };
    walk(n);
    return clean(s, max);
  };
  /** Names made by a framework, such as ":r3:", say nothing. */
  const word = s => (/\p{L}{3}/u.test(s || "") && !/\d{3}/.test(s) ? clean(s, 40) : "");
  const labelOf = (e, guess = true) => {
    const by = (e.getAttribute("aria-labelledby") || "").split(/\s+/).filter(Boolean).map(i => e.getRootNode().getElementById?.(i)).filter(Boolean);
    const field = tag(e) === "INPUT" || tag(e) === "TEXTAREA" || tag(e) === "SELECT";
    const steps = [
      () => clean(e.getAttribute("aria-label")),
      () => clean(by.map(n => textOf(n)).join(" ")),
      () => (field && e.labels?.length ? clean([...e.labels].map(n => textOf(n)).join(" ")) : ""),
      () => (["submit", "button", "reset", "image"].includes(type(e)) ? clean(e.value || e.alt) : ""),
      () => (field || e.isContentEditable ? "" : textOf(e)),
      () => clean(e.getAttribute("title")),
      () => clean(e.querySelector?.("svg title")?.textContent),
    ];
    if (guess) steps.push(
      () => word(e.getAttribute("name")) || word(e.getAttribute("data-testid")) || word(e.id),
      () => (tag(e) === "A" ? word((e.pathname || "").split("/").filter(Boolean).pop()) : ""));
    for (const s of steps) { const l = s(); if (l) return l; }
    return "";
  };
  const line = (e, id, label, covered) => {
    const t = tag(e), r = role(e), k = type(e);
    let s = `[${id}] ` + (t === "INPUT" ? `input[${k}]` : t === "TEXTAREA" || t === "SELECT" || t === "BUTTON" || t === "SUMMARY" ? t.toLowerCase() : r && ROLES.has(r) ? r : t === "A" ? "a" : e.isContentEditable ? "textbox" : t.toLowerCase());
    if (r && r !== "button" && r !== "link" && NATIVE.has(t) && ROLES.has(r)) s += `(${r})`;
    if (label) s += " " + JSON.stringify(label);
    const typed = t === "TEXTAREA" || t === "INPUT" && !["submit", "button", "reset", "image", "checkbox", "radio", "file"].includes(k);
    if (typed || e.isContentEditable) {
      const hint = clean(e.getAttribute("placeholder") || e.getAttribute("aria-placeholder"), 60);
      if (hint && hint !== label) s += ` placeholder=${JSON.stringify(hint)}`;
      if (secret(e)) s += " (protected, only the user may fill it in)";
      else s += ` value=${quote(typed ? e.value : textOf(e), 80)}`;
    }
    if (t === "SELECT") {
      const o = [...e.options], names = o.slice(0, 12).map(x => clean(x.text, 30));
      s += ` value=${quote(e.selectedOptions[0]?.text, 40)} options=${JSON.stringify(names).slice(0, -1)}${o.length > 12 ? `,… ${o.length - 12} more` : ""}]`;
    }
    const on = k === "checkbox" || k === "radio" ? e.checked : ["aria-checked", "aria-selected", "aria-pressed"].some(a => e.getAttribute(a) === "true");
    if (on) s += " (on)";
    if (e.getAttribute("aria-expanded") === "true") s += " (open)";
    if (e.disabled || e.getAttribute("aria-disabled") === "true") s += " (disabled)";
    return covered ? s + " (covered)" : s;
  };

  const scrolls = e => {
    if (e.scrollHeight <= e.clientHeight + 4 || e.clientHeight < 80) return false;
    return e === e.ownerDocument.scrollingElement || /auto|scroll|overlay/.test(getComputedStyle(e).overflowY);
  };
  /** What a scroll moves: whatever lies in the middle of the window, else the page, else the largest scrolling area. */
  const scroller = by => {
    const room = e => scrolls(e) && (!by || (by > 0 ? e.scrollTop + e.clientHeight < e.scrollHeight - 2 : e.scrollTop > 2));
    for (let n = hit(innerWidth / 2, innerHeight / 2); n; n = parent(n)) if (n.nodeType === 1 && n.clientWidth > innerWidth * 0.25 && room(n)) return n;
    const page = document.scrollingElement;
    if (!page || room(page)) return page;
    let best = null, area = 0;
    for (const e of document.querySelectorAll("main, section, div, ul")) {
      const a = e.clientWidth * e.clientHeight;
      if (a > area && room(e)) { best = e; area = a; }
    }
    return best || page;
  };

  const snapshot = () => {
    const start = performance.now();
    for (const e of stamped) e?.removeAttribute("data-axon-id");
    stamped = [];
    const W = innerWidth, H = innerHeight, found = [], text = [];
    let textBytes = 0, moreText = false, row = "", rowKind = "", plain = "";
    const flush = () => {
      const t = clean(row, 400);
      // A line of nothing but links is in the list of elements already.
      if (t.length > 1 && /[\p{L}\p{N}]{2}/u.test(plain)) {
        const l = (rowKind || "") + t, n = bytes(l) + 1;
        if (textBytes + n > MAX_TEXT) moreText = true; else if (text[text.length - 1] !== l) { text.push(l); textBytes += n; }
      }
      row = plain = "";
    };
    // Off-screen parts are only searched for elements, so a page of any size stays fast.
    const walk = (n, x, y, kind, owner, away) => {
      if (n.nodeType === 3) {
        const link = owner?.strong;
        if (away || moreText || link && (tag(link.e) !== "A" || !plain && !row && getComputedStyle(link.e).display !== "inline") || !/\S/.test(n.data)) { if (row) row += " "; return; }
        const p = n.parentElement;
        if (p && !p.checkVisibility({ visibilityProperty: true, opacityProperty: true })) return;
        const r = document.createRange(); r.selectNodeContents(n);
        const b = r.getBoundingClientRect();
        if (b.width * b.height > 1 && b.bottom + y > 0 && b.top + y < H && b.right + x > 0 && b.left + x < W) {
          const lines = p && /^(pre|break)/.test(getComputedStyle(p).whiteSpaceCollapse) ? n.data.split("\n") : [n.data];
          lines.forEach((l, i) => { if (i) flush(); rowKind = kind; row += l; if (!link) plain += l; });
        }
        return;
      }
      if (n.nodeType !== 1) return;
      const t = tag(n);
      if (SKIP.has(t)) return;
      const slot = t === "SLOT";
      let shown = true, block = false;
      if (!slot) {
        if (!n.checkVisibility()) {
          if (getComputedStyle(n).display !== "contents") {
            return;
          }
          shown = false;
        }
      }
      const r = role(n), editable = n.isContentEditable && !n.parentElement?.isContentEditable;
      const strong = NATIVE.has(t) && type(n) !== "hidden" || t === "A" && n.hasAttribute("href") || ROLES.has(r) || editable;
      const weak = !strong && n.hasAttribute("tabindex") && n.tabIndex >= 0;
      let item = owner;
      if (shown && (strong || weak)) {
        let target = n, b = n.getBoundingClientRect();
        const box = type(n) === "checkbox" || type(n) === "radio";
        const seen = e => e.checkVisibility({ visibilityProperty: true });
        // Styled checkboxes hide the real one and show its label.
        if (box && (b.width * b.height < 4 || !seen(n) || getComputedStyle(n).opacity === "0") && n.labels?.length) { target = n.labels[0]; b = target.getBoundingClientRect(); }
        if (b.width * b.height > 0 && seen(target)) {
          item = { e: n, target, weak, owner, top: b.top + y, bottom: b.bottom + y, left: b.left + x, right: b.right + x, inner: 0 };
          item.strong = weak ? owner?.strong : item;
          for (let o = owner; o; o = o.owner) o.inner++;
          found.push(item);
        }
      }
      if (t === "SELECT" || t === "TEXTAREA") return;
      if (t === "IFRAME" || t === "FRAME") {
        const b = n.getBoundingClientRect();
        if (b.width * b.height < 100) return;
        const d = inside(n);
        if (!d) {
          if (b.width > 60 && b.height > 40 && b.bottom + y > 0 && b.top + y < H) { flush(); rowKind = ""; plain = row = `(a frame from another site is here${n.title ? ": " + clean(n.title, 60) : ""}; use get_ui_tree to read it)`; flush(); }
          return;
        }
        flush();
        x += b.left + n.clientLeft; y += b.top + n.clientTop;
      } else if (!slot && !owner?.strong) {
        block = !/^(SPAN|A|B|I|EM|STRONG|MARK|CODE|SMALL|SUP|SUB|TIME|FONT)$/.test(t) || BLOCK.test(getComputedStyle(n).display);
        if (block) {
          flush();
          // The text of a block outside the window need not be measured piece by piece.
          const b = n.getBoundingClientRect();
          if (b.height > 0 && away !== "named") away = b.bottom + y <= 0 || b.top + y >= H;
        }
        if (/^H[1-6]$/.test(t) || r === "heading") kind = "# ";
      }
      // Text inside a weak element, such as a focusable card, is still text of the page.
      for (const c of children(n)) walk(c, x, y, kind, item, t === "LABEL" && n.control ? "named" : away); // a label is part of its field
      if (block) flush();
    };
    if (document.body) walk(document.body, 0, 0, "", null, false);
    flush();

    const near = i => (i.bottom <= 0 ? 1e6 - i.bottom : i.top >= H ? 1 + i.top - H : i.right <= 0 || i.left >= W ? 1 : 0);
    let items = found.filter(i => !(i.weak && (i.inner || (i.right - i.left) * (i.bottom - i.top) > W * H * 0.5)));
    const total = items.length;
    items = items.map((i, n) => ({ ...i, n, d: near(i) })).sort((a, b) => a.d - b.d || a.n - b.n).slice(0, MAX_ELEMENTS * 2);

    const page = scroller(0) || document.documentElement;
    const own = page === document.scrollingElement, height = page.scrollHeight, view = page.clientHeight || H;
    const part = height > view ? Math.round((100 * page.scrollTop) / (height - view)) : 0;
    const head = [
      `URL: ${clean(location.href, 300)}`, `TITLE: ${clean(document.title, 120)}`,
      `SCROLL: ${Math.min(100, Math.max(0, part))}% (${Math.min(Math.ceil(height / view), Math.floor((page.scrollTop + 1) / view) + 1)}/${Math.ceil(height / view)} screens, viewport ${W}x${H}, total height ${height}px${own ? "" : ", scrolling area inside the page"})`,
    ].join("\n");

    const MARK = "[truncated — scroll down for more]";
    let left = MAX_BYTES - bytes(head) - textBytes - bytes(MARK) - 400;
    const chosen = [], links = new Map();
    let below = moreText, seen = 0, covered = 0, over = null;
    for (const i of items) {
      if (chosen.length >= MAX_ELEMENTS) { below ||= i.top > 0; continue; }
      i.label = labelOf(i.e);
      // A card often links to one place from its picture, its title and its whole area.
      const o = i.owner?.strong?.e;
      if (o && !NATIVE.has(tag(i.e)) && !i.e.isContentEditable && labelOf(o) === i.label) continue;
      if (tag(i.e) === "A") {
        // Links hidden from screen readers repeat one that is not.
        if ((i.e.getAttribute("aria-hidden") === "true" || i.e.tabIndex < 0) && !labelOf(i.e, false)) continue;
        const key = i.e.href, l = textOf(i.e) || clean(i.e.getAttribute("aria-label"));
        const twin = links.get(key);
        if (twin && (!l || twin === i.label)) continue;
        if (l) links.set(key, i.label);
      }
      if (i.d === 0) {
        const px = Math.min(W - 1, Math.max(0, (Math.max(0, i.left) + Math.min(W, i.right)) / 2)), py = Math.min(H - 1, Math.max(0, (Math.max(0, i.top) + Math.min(H, i.bottom)) / 2));
        const h = hit(px, py);
        seen++;
        i.covered = !!h && !within(h, i.target) && !within(i.target, h) && !within(h, i.e);
        if (i.covered) { covered++; over ||= h; }
      }
      const cost = bytes(line(i.e, 100, i.label, i.covered)) + 1;
      if (cost > left) { below ||= i.top > 0; left = Math.min(left, 0); continue; }
      left -= cost;
      chosen.push(i);
    }
    if (total > items.length) below = true;
    chosen.sort((a, b) => a.n - b.n);
    const lines = chosen.map((i, n) => line(i.e, n + 1, i.label, i.covered));
    stamped = [null, ...chosen.map(i => i.e)];
    chosen.forEach((i, n) => i.e.setAttribute("data-axon-id", n + 1));
    let note = "";
    if (covered > 5 && covered > seen * 0.6) {
      while (parent(over)?.nodeType === 1 && !textOf(over) && parent(over) !== document.body) over = parent(over);
      note = `\nOVERLAY: something lies over most of the page${textOf(over) ? ": " + quote(textOf(over), 80) : ""}. Close it or answer it first.`;
    }
    const out = [head + note, text.length ? "\nTEXT:\n" + text.join("\n") : "", "\nELEMENTS:\n" + (lines.join("\n") || "(none)"), below ? MARK : ""].filter(Boolean).join("\n");
    return {
      text: out, ms: Math.round((performance.now() - start) * 10) / 10, bytes: bytes(out), truncated: below, found: total,
      elements: chosen.map((i, n) => ({ id: n + 1, role: role(i.e) || tag(i.e).toLowerCase(), label: i.label, shadow: i.e.getRootNode() instanceof ShadowRoot })),
    };
  };

  const find = id => {
    const e = stamped[id];
    // Frameworks replace elements when they draw again. The mark is checked too, because a page can move it to another one.
    return id > 0 && e?.isConnected && e.getAttribute("data-axon-id") === String(id) ? e : null;
  };
  const name = e => `${tag(e).toLowerCase()} ${JSON.stringify(labelOf(e))}`;
  const editable = e => !!e && (e.isContentEditable || tag(e) === "TEXTAREA" || tag(e) === "INPUT" && !["submit", "button", "reset", "image", "checkbox", "radio", "file", "range", "color", "hidden"].includes(type(e)));
  const frame = () => new Promise(r => { const t = setTimeout(r, 60); requestAnimationFrame(() => requestAnimationFrame(() => { clearTimeout(t); r(); })); });

  /** Scrolls the element to the middle and finds a point where a press reaches it. */
  const aim = async id => {
    const e = find(id);
    if (!e) return { error: `Element ${id} is no longer on the page.` };
    if (secret(e)) return { error: `Element ${id} is a protected field. Only the user may fill it in.` };
    if (e.disabled) return { error: `Element ${id} is disabled.` };
    const box = type(e) === "checkbox" || type(e) === "radio";
    let to = e, r = e.getBoundingClientRect();
    if (box && (r.width * r.height < 4 || getComputedStyle(e).opacity === "0") && e.labels?.length) to = e.labels[0];
    let ox, oy, full;
    // Pages that load more while they scroll push the element away again.
    for (let i = 0; i < 4; i++) {
      to.scrollIntoView({ block: "center", inline: "center", behavior: "instant" });
      await frame();
      if (!to.isConnected) return { error: `Element ${id} is no longer on the page.` };
      [ox, oy] = offset(to); full = to.getBoundingClientRect();
      if (full.bottom + oy > 0 && full.top + oy < innerHeight) break;
    }
    let over = null;
    // A link that wraps has one box for each line, and the middle of all of them can lie outside the link.
    for (const b of [...to.getClientRects()].slice(0, 3).concat(full)) {
      const l = Math.max(0, b.left + ox), t = Math.max(0, b.top + oy), w = Math.min(innerWidth, b.right + ox) - l, h = Math.min(innerHeight, b.bottom + oy) - t;
      if (w <= 0 || h <= 0) continue;
      for (const [fx, fy] of [[0.5, 0.5], [0.25, 0.5], [0.75, 0.5], [0.5, 0.2], [0.5, 0.8], [0.1, 0.5], [0.9, 0.5]]) {
        const x = l + w * fx, y = t + h * fy, at = hit(x, y);
        if (at && (within(at, to) || within(to, at) || [...(e.labels || [])].some(n => within(at, n)))) return { x, y, name: name(e), select: tag(e) === "SELECT" };
        over ||= at;
      }
    }
    return { error: over ? `Element ${id} is covered by ${tag(over).toLowerCase()} ${quote(textOf(over), 60)}. Close or use that first.` : `Element ${id} has no visible area.` };
  };

  const setValue = (e, v) => {
    const set = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(e), "value")?.set;
    if (set) set.call(e, v); else e.value = v;
    for (const n of ["input", "change"]) e.dispatchEvent(new Event(n, { bubbles: true, composed: true }));
  };
  /** Fields that take no typed text get their value directly. Answers null for the others. */
  const assign = (id, text) => {
    const e = find(id);
    if (!e) return { error: `Element ${id} is no longer on the page.` };
    if (secret(e)) return { error: `Element ${id} is a protected field. Only the user may fill it in.` };
    if (tag(e) === "SELECT") {
      const want = clean(text, 200).toLowerCase(), all = [...e.options].filter(o => !o.disabled), n = o => clean(o.text, 200).toLowerCase();
      const o = all.find(o => n(o) === want) || all.find(o => o.value.toLowerCase() === want) || all.find(o => want && n(o).startsWith(want)) || all.find(o => want && n(o).includes(want));
      if (!o) return { error: `Element ${id} has no option ${quote(text)}.` };
      o.selected = true;
      for (const k of ["input", "change"]) e.dispatchEvent(new Event(k, { bubbles: true, composed: true }));
      return { value: clean(o.text), name: name(e) };
    }
    if (["date", "time", "month", "week", "datetime-local", "color", "range"].includes(type(e))) {
      setValue(e, text);
      return e.value === "" && text ? { error: `Element ${id} is an input[${type(e)}] and does not take ${quote(text)}. Dates look like 2030-01-31, times like 14:30.` } : { value: e.value, name: name(e) };
    }
    return null;
  };
  /** Selects what a field holds, so that typing replaces it. Some pages answer a click by moving the focus to another field. */
  const ready = id => {
    let e = focused();
    const own = find(id);
    if (!editable(e) || own && editable(own) && e !== own && !within(e, own) && own.ownerDocument === e.ownerDocument && own.isConnected && e.dataset.axonId) { own?.focus(); e = focused(); }
    if (!editable(e)) return { error: `Element ${id} does not take text. Click it instead.` };
    if (secret(e)) return { error: "The page moved to a protected field. Only the user may fill it in." };
    const had = tag(e) === "INPUT" || tag(e) === "TEXTAREA" ? e.value : textOf(e);
    if (e.select) e.select(); else { const s = e.ownerDocument.defaultView.getSelection(); s.selectAllChildren(e); }
    return { name: name(e), had: !!had };
  };
  const holds = () => {
    const e = focused();
    return editable(e) && !secret(e) ? { value: clean(tag(e) === "INPUT" || tag(e) === "TEXTAREA" ? e.value : textOf(e, 200), 200) } : {};
  };
  const scroll = by => {
    const e = scroller(by), was = e?.scrollTop ?? 0;
    e?.scrollBy({ top: by * (e === document.scrollingElement ? innerHeight : e.clientHeight), behavior: "instant" });
    return { moved: !!e && Math.abs(e.scrollTop - was) > 1 };
  };
  globalThis.axon = { snapshot, aim, assign, ready, holds, scroll };
})();
