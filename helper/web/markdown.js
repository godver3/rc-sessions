// Block-level Markdown as Claude writes it (headings, lists, tables, fenced code, quotes, rules),
// ported from the iOS app's MarkdownView. Everything is escaped; links are http(s) only.

export const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

export function inline(text) {
  // Pull out code spans first so their contents aren't formatted.
  const codes = [];
  let s = String(text ?? '').replace(/`([^`\n]+)`/g, (_, c) => { codes.push(c); return `\u0000${codes.length - 1}\u0000`; });
  s = esc(s);
  s = s.replace(/\[([^\]\n]+)\]\((https?:\/\/[^\s)]+)\)/g, (_, t, u) => `<a href="${u}" target="_blank" rel="noopener">${t}</a>`);
  s = s.replace(/(^|[\s(])(https?:\/\/[^\s<)]+[^\s<).,;:!?'"])/g, (_, p, u) => `${p}<a href="${u}" target="_blank" rel="noopener">${u}</a>`);
  s = s.replace(/\*\*([^*\n]+)\*\*/g, '<strong>$1</strong>').replace(/__([^_\n]+)__/g, '<strong>$1</strong>');
  s = s.replace(/(^|[^*\w])\*([^*\n]+)\*(?!\w)/g, '$1<em>$2</em>').replace(/(^|[^_\w])_([^_\n]+)_(?!\w)/g, '$1<em>$2</em>');
  s = s.replace(/~~([^~\n]+)~~/g, '<del>$1</del>');
  return s.replace(/\u0000(\d+)\u0000/g, (_, i) => `<code>${esc(codes[Number(i)])}</code>`);
}

const listRe = /^(\s*)([-*+]|\d{1,3}[.)])\s+(.*)$/;
const isFence = t => t.startsWith('```') || t.startsWith('~~~');
const isTableSep = l => { const t = l.trim(); return t.includes('-') && (t.includes('|') || t.startsWith(':')) && /^[|:\- ]+$/.test(t); };
const cells = l => {
  let t = l.trim();
  if (t.startsWith('|')) t = t.slice(1);
  if (t.endsWith('|') && !t.endsWith('\\|')) t = t.slice(0, -1);
  return t.split(/(?<!\\)\|/).map(c => c.replace(/\\\|/g, '|').trim());
};

export function parse(text) {
  const lines = String(text ?? '').replace(/\r\n/g, '\n').split('\n');
  const blocks = [];
  let para = [];
  const flush = () => { if (para.length) { blocks.push({ t: 'p', text: para.join('\n') }); para = []; } };
  let i = 0;
  while (i < lines.length) {
    const line = lines[i], trimmed = line.trim();
    if (!trimmed) { flush(); i++; continue; }
    if (isFence(trimmed)) {
      flush();
      const fence = trimmed.slice(0, 3);
      const indent = line.length - line.trimStart().length;
      const code = [];
      i++;
      while (i < lines.length && !lines[i].trim().startsWith(fence)) {
        const l = lines[i];
        const lead = Math.min(indent, l.length - l.trimStart().length);
        code.push(l.slice(lead)); i++;
      }
      i++;
      blocks.push({ t: 'code', text: code.join('\n'), nested: indent > 0 });
      continue;
    }
    if (trimmed.startsWith('|') && i + 1 < lines.length && isTableSep(lines[i + 1])) {
      flush();
      const header = cells(trimmed);
      const aligns = cells(lines[i + 1]).map(c => c.startsWith(':') && c.endsWith(':') ? 'center' : c.endsWith(':') ? 'right' : 'left');
      const rows = [];
      i += 2;
      while (i < lines.length && lines[i].trim().startsWith('|')) { rows.push(cells(lines[i])); i++; }
      blocks.push({ t: 'table', header, aligns, rows });
      continue;
    }
    let m = /^(#{1,6})\s+(.*)$/.exec(trimmed);
    if (m) { flush(); blocks.push({ t: 'h', level: m[1].length, text: m[2] }); i++; continue; }
    if (/^([-*_])(\s*\1){2,}$/.test(trimmed)) { flush(); blocks.push({ t: 'hr' }); i++; continue; }
    if (trimmed.startsWith('>')) {
      flush();
      const q = [];
      while (i < lines.length && lines[i].trim().startsWith('>')) { q.push(lines[i].trim().slice(1).trim()); i++; }
      blocks.push({ t: 'quote', text: q.join('\n') });
      continue;
    }
    if (listRe.test(line)) {
      flush();
      const items = [];
      while (i < lines.length) {
        const l = lines[i], t = l.trim();
        if (isFence(t)) break; // a code block inside the list; the list carries on after it
        const im = listRe.exec(l);
        if (im) {
          const depth = Math.min(Math.floor(im[1].replace(/\t/g, '    ').length / 2), 4);
          items.push({ depth, ordered: /\d/.test(im[2][0]), marker: im[2], text: im[3] });
        } else if (t && /^[ \t]/.test(l) && items.length) {
          items[items.length - 1].text += '\n' + t;
        } else break;
        i++;
      }
      blocks.push({ t: 'list', items });
      continue;
    }
    para.push(line);
    i++;
  }
  flush();
  return blocks;
}

function renderList(items) {
  // Nest by depth with real <ul>/<ol>, so numbering and bullets look native.
  let html = '';
  const stack = [];
  for (const it of items) {
    while (stack.length && stack[stack.length - 1].depth > it.depth) html += `</li></${stack.pop().tag}>`;
    const top = stack[stack.length - 1];
    if (!top || top.depth < it.depth) {
      const tag = it.ordered ? 'ol' : 'ul';
      const start = it.ordered ? parseInt(it.marker, 10) : 1;
      html += `<${tag}${it.ordered && start !== 1 ? ` start="${start}"` : ''}>`;
      stack.push({ depth: it.depth, tag });
    } else {
      html += '</li>';
    }
    let text = it.text, cls = '';
    if (/^\[ \] /.test(text)) { text = '☐ ' + text.slice(4); cls = ' class="task"'; }
    else if (/^\[[xX]\] /.test(text)) { text = '☑︎ ' + text.slice(4); cls = ' class="task"'; }
    const value = it.ordered ? ` value="${parseInt(it.marker, 10)}"` : '';
    html += `<li${cls}${value}>${inline(text).replace(/\n/g, '<br>')}`;
  }
  while (stack.length) html += `</li></${stack.pop().tag}>`;
  return html;
}

export function render(text) {
  return parse(text).map(b => {
    switch (b.t) {
      case 'p': return `<p>${inline(b.text)}</p>`;
      case 'h': return `<h${Math.min(b.level + 1, 4)}>${inline(b.text)}</h${Math.min(b.level + 1, 4)}>`;
      case 'hr': return '<hr>';
      case 'quote': return `<blockquote>${inline(b.text).replace(/\n/g, '<br>')}</blockquote>`;
      case 'code': return `<div class="codeblock${b.nested ? ' nested' : ''}"><pre>${esc(b.text)}</pre><button class="copy" data-action="copy-code" title="Copy">Copy</button></div>`;
      case 'list': return renderList(b.items);
      case 'table': {
        const n = Math.max(b.header.length, ...b.rows.map(r => r.length));
        const al = k => ` style="text-align:${b.aligns[k] || 'left'}"`;
        const head = Array.from({ length: n }, (_, k) => `<th${al(k)}>${inline(b.header[k] || '')}</th>`).join('');
        const rows = b.rows.map(r => `<tr>${Array.from({ length: n }, (_, k) => `<td${al(k)}>${inline(r[k] || '')}</td>`).join('')}</tr>`).join('');
        return `<table><thead><tr>${head}</tr></thead><tbody>${rows}</tbody></table>`;
      }
    }
    return '';
  }).join('');
}
