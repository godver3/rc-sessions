'use strict';
// A small terminal screen emulator: enough of VT100/xterm to rebuild what Claude Code's TUI shows
// (cursor movement, erasing, scrolling), so its menus can be read as text. Colours and modes are
// ignored. Wide characters (emoji, CJK) take one cell here, so some lines can be off by a column.

class Screen {
  constructor(rows = 24, cols = 80) {
    this.rows = rows;
    this.cols = cols;
    this.grid = Array.from({ length: rows }, () => new Array(cols).fill(' '));
    this.x = 0;
    this.y = 0;
    this.pendingWrap = false;
    this.state = 'text'; // text | esc | csi | osc | charset
    this.params = '';
    this.top = 0;
    this.bottom = rows - 1;
  }

  feed(str) {
    for (const ch of str) this.put(ch);
  }

  put(ch) {
    switch (this.state) {
      case 'esc':
        if (ch === '[') { this.state = 'csi'; this.params = ''; }
        else if (ch === ']') { this.state = 'osc'; }
        else if (ch === '(' || ch === ')') { this.state = 'charset'; }
        else {
          if (ch === 'M') this.reverseIndex();
          else if (ch === 'D') this.lineFeed();
          else if (ch === 'E') { this.x = 0; this.lineFeed(); }
          else if (ch === '7') this.saved = [this.x, this.y];
          else if (ch === '8' && this.saved) [this.x, this.y] = this.saved;
          else if (ch === 'c') this.reset();
          this.state = 'text';
        }
        return;
      case 'charset':
        this.state = 'text';
        return;
      case 'osc':
        if (ch === '\x07') this.state = 'text';
        else if (ch === '\x1b') this.state = 'esc'; // ST is ESC \
        return;
      case 'csi':
        if (/[0-9;?<>=! ]/.test(ch)) { this.params += ch; return; }
        this.csi(ch, this.params);
        this.state = 'text';
        return;
    }
    if (ch === '\x1b') { this.state = 'esc'; return; }
    if (ch === '\r') { this.x = 0; this.pendingWrap = false; return; }
    if (ch === '\n' || ch === '\x0b' || ch === '\x0c') { this.lineFeed(); this.pendingWrap = false; return; }
    if (ch === '\b') { if (this.x > 0) this.x--; this.pendingWrap = false; return; }
    if (ch === '\t') { this.x = Math.min(this.cols - 1, (Math.floor(this.x / 8) + 1) * 8); return; }
    if (ch < ' ' || ch === '\x7f') return;
    if (this.pendingWrap) { this.x = 0; this.lineFeed(); this.pendingWrap = false; }
    this.grid[this.y][this.x] = ch;
    if (this.x === this.cols - 1) this.pendingWrap = true;
    else this.x++;
  }

  csi(final, raw) {
    const priv = raw.startsWith('?') || raw.startsWith('>') || raw.startsWith('<') || raw.startsWith('=');
    const nums = raw.replace(/^[?<>=]/, '').split(';').map(n => (n === '' ? NaN : Number(n)));
    const n = (i, d = 1) => (Number.isFinite(nums[i]) && nums[i] > 0 ? nums[i] : d);
    this.pendingWrap = false;
    if (priv && final !== 'J' && final !== 'K') return; // modes, queries
    switch (final) {
      case 'A': this.y = Math.max(0, this.y - n(0)); break;
      case 'B': case 'e': this.y = Math.min(this.rows - 1, this.y + n(0)); break;
      case 'C': case 'a': this.x = Math.min(this.cols - 1, this.x + n(0)); break;
      case 'D': this.x = Math.max(0, this.x - n(0)); break;
      case 'E': this.x = 0; this.y = Math.min(this.rows - 1, this.y + n(0)); break;
      case 'F': this.x = 0; this.y = Math.max(0, this.y - n(0)); break;
      case 'G': case '`': this.x = Math.min(this.cols - 1, n(0) - 1); break;
      case 'd': this.y = Math.min(this.rows - 1, n(0) - 1); break;
      case 'H': case 'f': this.y = Math.min(this.rows - 1, n(0) - 1); this.x = Math.min(this.cols - 1, n(1) - 1); break;
      case 'J': {
        const mode = Number.isFinite(nums[0]) ? nums[0] : 0;
        if (mode === 0) { this.eraseLine(this.y, this.x, this.cols); for (let r = this.y + 1; r < this.rows; r++) this.eraseLine(r, 0, this.cols); }
        else if (mode === 1) { for (let r = 0; r < this.y; r++) this.eraseLine(r, 0, this.cols); this.eraseLine(this.y, 0, this.x + 1); }
        else for (let r = 0; r < this.rows; r++) this.eraseLine(r, 0, this.cols);
        break;
      }
      case 'K': {
        const mode = Number.isFinite(nums[0]) ? nums[0] : 0;
        if (mode === 0) this.eraseLine(this.y, this.x, this.cols);
        else if (mode === 1) this.eraseLine(this.y, 0, this.x + 1);
        else this.eraseLine(this.y, 0, this.cols);
        break;
      }
      case 'X': this.eraseLine(this.y, this.x, Math.min(this.cols, this.x + n(0))); break;
      case 'P': { const row = this.grid[this.y]; row.splice(this.x, n(0)); while (row.length < this.cols) row.push(' '); break; }
      case '@': { const row = this.grid[this.y]; row.splice(this.x, 0, ...new Array(n(0)).fill(' ')); row.length = this.cols; break; }
      case 'L': for (let i = 0; i < n(0); i++) { this.grid.splice(this.bottom, 1); this.grid.splice(this.y, 0, new Array(this.cols).fill(' ')); } break;
      case 'M': for (let i = 0; i < n(0); i++) { this.grid.splice(this.y, 1); this.grid.splice(this.bottom, 0, new Array(this.cols).fill(' ')); } break;
      case 'S': for (let i = 0; i < n(0); i++) this.scrollUp(); break;
      case 'T': for (let i = 0; i < n(0); i++) this.reverseScroll(); break;
      case 'r': this.top = n(0) - 1; this.bottom = Math.min(this.rows - 1, n(1, this.rows) - 1); this.x = 0; this.y = 0; break;
      case 's': this.saved = [this.x, this.y]; break;
      case 'u': if (this.saved) [this.x, this.y] = this.saved; break;
      default: break; // m (colours), h/l, etc.
    }
  }

  eraseLine(r, from, to) { const row = this.grid[r]; for (let c = from; c < to && c < this.cols; c++) row[c] = ' '; }

  lineFeed() {
    if (this.y === this.bottom) this.scrollUp();
    else if (this.y < this.rows - 1) this.y++;
  }

  scrollUp() {
    this.grid.splice(this.top, 1);
    this.grid.splice(this.bottom, 0, new Array(this.cols).fill(' '));
  }

  reverseIndex() {
    if (this.y === this.top) this.reverseScroll();
    else if (this.y > 0) this.y--;
  }

  reverseScroll() {
    this.grid.splice(this.bottom, 1);
    this.grid.splice(this.top, 0, new Array(this.cols).fill(' '));
  }

  reset() {
    this.grid = Array.from({ length: this.rows }, () => new Array(this.cols).fill(' '));
    this.x = 0; this.y = 0; this.top = 0; this.bottom = this.rows - 1;
  }

  lines() { return this.grid.map(r => r.join('').replace(/\s+$/, '')); }
  text() { return this.lines().join('\n').replace(/\n+$/, ''); }
}

// Reads the selection menu at the bottom of a Claude Code screen, if there is one: numbered
// options ("❯ 1. Yes"), each with optional description lines, the text above them, and which
// option the cursor is on. Returns null when the screen isn't showing a menu.
function parseMenu(rawLines) {
  // Some menus have a side panel (e.g. question previews). Find its left edge (the leftmost
  // box corner past the first 20 columns) and the rows it spans, and cut those rows at the edge.
  let edge = Infinity, first = -1, last = -1;
  rawLines.forEach((l, r) => {
    const m = /[┌└╭╰]/.exec(l.slice(20));
    if (m) { edge = Math.min(edge, 20 + m.index); if (first < 0) first = r; last = r; }
  });
  const lines = rawLines.map((l, r) => {
    const inPanel = edge < Infinity && r >= first && r <= last + 2;
    return (inPanel ? l.slice(0, edge) : l).replace(/\s+$/, '');
  });

  // Claude Code draws dialogs under a ▔▔▔ border; anything above the last one is the transcript
  // (e.g. a numbered list in Claude's reply), not the menu.
  let top = 0;
  for (let i = lines.length - 1; i >= 0; i--) if (/^\s*▔{20,}\s*$/.test(lines[i])) { top = i + 1; break; }

  // Find the last run of numbered options.
  const itemRe = /^\s*(?:│\s*)?(❯|›|>)?\s*(\d{1,2})[.)]\s+(.*?)\s*(?:│\s*)?$/;
  let end = -1;
  for (let i = lines.length - 1; i >= top; i--) if (itemRe.test(lines[i])) { end = i; break; }
  if (end < 0) return null;

  // Walk up from the last option to the first option of the same list (numbers counting down to 1).
  const items = [];
  let i = end, expect = null, start = end;
  for (; i >= 0; i--) {
    const m = itemRe.exec(lines[i]);
    if (m) {
      const num = Number(m[2]);
      if (expect !== null && num !== expect) break;
      items.unshift({ line: i, n: num, cursor: !!m[1], text: m[3] });
      start = i;
      if (num === 1) break;
      expect = num - 1;
    } else if (lines[i].trim() === '' || /^[\s─━╌┄═]+$/.test(lines[i])) {
      if (items.length && i < items[0].line - 6) break;
    }
  }
  if (!items.length || items[0].n !== 1 || items[0].line < top) return null;
  // A live menu has a cursor (❯) on one of its rows, or on a Submit/Next row just below them.
  // Without one it's a numbered list in Claude's reply. (Claude Code also marks your own messages
  // with ❯, so only a cursor on a Submit/Next row counts outside the options.)
  const submitCursorRe = /^\s*(?:│\s*)?(❯|›)\s+(Submit|Next)\b/;
  const after = lines.slice(end + 1, end + 8);
  if (!items.some(it => it.cursor) && !after.some(l => submitCursorRe.test(l))) return null;

  // Descriptions: non-empty lines between an option and the next one.
  const options = items.map((it, k) => {
    const next = k + 1 < items.length ? items[k + 1].line : Math.min(lines.length, it.line + 4);
    const desc = lines.slice(it.line + 1, next).map(l => l.replace(/[│]/g, '').trim())
      .filter(l => l && !/^[─━╌┄═\s]+$/.test(l) && !/to select|to navigate|Esc to|to cancel|Tab to/.test(l)
        // A multi-select list ends with its own Submit / Next row, which isn't a description.
        && !/^(Submit|Next)$/.test(l)
        && !/lines hidden|press n to add notes|^Notes:/.test(l) && !/^[┌┐└┘├┤│─✂\s]+$/.test(l));
    let label = it.text.replace(/\s{2,}.*/, '').trim();
    const box = /^\[( |✔|x|X|✓)\]\s*/.exec(label);
    const checked = box ? box[1] !== ' ' : null;
    if (box) label = label.slice(box[0].length);
    // In multi-select lists the label is followed by a repeated description on the same line.
    const inlineDesc = it.text.replace(/^\[.\]\s*/, '').slice(label.length).trim();
    return { n: it.n, label, description: [inlineDesc, ...desc].filter(Boolean).join(' ').trim() || null, cursor: it.cursor, checked };
  });

  // Question: the nearest text block above the options, skipping rules and tab bars.
  const above = [];
  for (let j = start - 1; j >= top && above.length < 8; j--) {
    const l = lines[j].replace(/[│┌┐└┘├┤]/g, '').trim();
    if (!l) { if (above.length) break; continue; }
    if (/^[─━╌┄═▔\s]+$/.test(l)) { if (above.length) break; continue; }
    above.unshift(l);
  }
  const hint = lines.slice(end + 1).map(l => l.trim()).find(l => /Enter to|Esc to|to navigate|to select|Tab to/.test(l)) || null;
  const tabs = lines.slice(0, start).reverse().map(l => l.trim()).find(l => /^←.*→$/.test(l)) || null;
  return {
    title: above.join(' ').replace(/\s+/g, ' ').trim() || null,
    options,
    multi: options.some(o => o.checked !== null),
    hint,
    tabs,
  };
}

// A settings dialog under a ▔▔▔ border, like "Teach auto mode about your environment?": rows of
// "label   value" changed with ←/→, then action rows such as Continue, with a "←/→ to change" hint.
// Returns { title, description, rows: [{ label, value, cursor }], hint } (rows in screen order,
// value null for an action row), or null.
function parseForm(rawLines) {
  const lines = rawLines.map(l => l.replace(/\s+$/, ''));
  let top = -1;
  for (let i = lines.length - 1; i >= 0; i--) if (/^\s*▔{20,}\s*$/.test(lines[i])) { top = i + 1; break; }
  if (top < 0) return null;
  const region = lines.slice(top);
  const hintAt = region.findIndex(l => /to change/.test(l) && /Enter|Esc/.test(l));
  if (hintAt < 0) return null;
  const body = region.slice(0, hintAt);
  const rowRe = /^\s*(❯|›)?\s*(\S.*?)(?:\s{2,}(\S.*))?$/;
  // Title and description: the text before the first blank line after the title, then up to the
  // first row-looking block (a run of lines indented with a value column or a cursor).
  const blocks = [];
  let cur = [];
  for (const l of body) {
    if (!l.trim()) { if (cur.length) blocks.push(cur); cur = []; } else cur.push(l);
  }
  if (cur.length) blocks.push(cur);
  if (blocks.length < 2) return null;
  const isRowBlock = b => b.some(l => /^\s*(❯|›)\s/.test(l) || /\S\s{3,}\S/.test(l.trim()));
  const firstRows = blocks.findIndex((b, k) => k > 0 && isRowBlock(b));
  if (firstRows < 0) return null;
  const text = b => b.map(l => l.trim()).join(' ').replace(/\s+/g, ' ');
  const rows = [];
  for (const b of blocks.slice(firstRows)) {
    for (const l of b) {
      const m = rowRe.exec(l);
      if (!m) continue;
      rows.push({ label: m[2].trim(), value: m[3] ? m[3].trim() : null, cursor: !!m[1] });
    }
  }
  if (!rows.length || !rows.some(r => r.cursor)) return null;
  return {
    title: text(blocks[0]),
    description: blocks.slice(1, firstRows).map(text).join('\n\n') || null,
    rows,
    hint: region[hintAt].trim(),
  };
}

module.exports = { Screen, parseMenu, parseForm };
