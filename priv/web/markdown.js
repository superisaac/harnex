(function (global) {
  'use strict';

  function escapeHtml(value) {
    return String(value)
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;')
      .replace(/'/g, '&#39;');
  }

  function safeUrl(value) {
    const url = String(value).trim();
    if (!url || url.indexOf('//') === 0) return '';
    if (/^(https?:\/\/|mailto:|#)/i.test(url)) return url;
    if (/^[a-z][a-z0-9+.-]*:/i.test(url)) return '';
    return url;
  }

  function renderInline(raw) {
    let text = escapeHtml(raw == null ? '' : raw);
    const stash = [];
    const hold = html => `\u0000${stash.push(html) - 1}\u0000`;

    text = text.replace(/\\\n/g, '\u0000BR\u0000').replace(/ {2,}\n/g, '\u0000BR\u0000');

    text = text.replace(/`([^`\n]+)`/g, (_match, code) => hold(`<code>${code.trim()}</code>`));

    text = text.replace(/!\[([^\]]*)\]\(([^)\s]+)\)/g, (match, alt, url) => {
      if (!safeUrl(url)) return match;
      return hold(`<img src="${url}" alt="${alt}" loading="lazy">`);
    });

    text = text.replace(/\[([^\]]+)\]\(([^)\s]+)\)/g, (match, label, url) => {
      if (!safeUrl(url)) return match;
      return hold(`<a href="${url}" target="_blank" rel="noopener noreferrer">${label}</a>`);
    });

    text = text.replace(/\*\*([^*]+?)\*\*/g, '<strong>$1</strong>');
    text = text.replace(/__([^_]+?)__/g, '<strong>$1</strong>');
    text = text.replace(/~~([^~]+?)~~/g, '<del>$1</del>');
    text = text.replace(/(^|[^*])\*([^*\n]+?)\*/g, '$1<em>$2</em>');
    text = text.replace(/(^|[^_])_([^_\n]+?)_/g, '$1<em>$2</em>');
    text = text.replace(/\n/g, ' ');

    for (let pass = 0; pass < 6; pass += 1) {
      const next = text.replace(/\u0000(\d+)\u0000/g, (_match, index) => stash[Number(index)] || '');
      if (next === text) break;
      text = next;
    }

    return text.replace(/\u0000BR\u0000/g, '<br>');
  }

  function renderCodeBlock(code, language) {
    const label = language ? escapeHtml(language) : '';
    const pre = `<pre class="md-code"><code>${escapeHtml(code)}</code></pre>`;

    if (!label) return pre;

    return (
      '<div class="md-code-block">' +
      `<div class="md-code-head">${label}</div>` +
      pre +
      '</div>'
    );
  }

  function splitTableRow(line) {
    let row = line.trim();
    if (row.charAt(0) === '|') row = row.slice(1);
    if (row.charAt(row.length - 1) === '|') row = row.slice(0, -1);
    return row.split('|').map(cell => cell.trim());
  }

  function isTableStart(lines, index) {
    if (index + 1 >= lines.length || lines[index].indexOf('|') === -1) return false;

    const header = splitTableRow(lines[index]);
    const separator = splitTableRow(lines[index + 1]);

    return (
      header.length === separator.length &&
      separator.every(cell => /^:?-{3,}:?$/.test(cell))
    );
  }

  function renderTable(lines, index) {
    const header = splitTableRow(lines[index]);
    const separator = splitTableRow(lines[index + 1]);
    const alignments = separator.map(cell => {
      const left = cell.charAt(0) === ':';
      const right = cell.charAt(cell.length - 1) === ':';
      if (left && right) return 'center';
      if (right) return 'right';
      return '';
    });

    const cell = (tag, value, column) => {
      const align = alignments[column] ? ` style="text-align:${alignments[column]}"` : '';
      return `<${tag}${align}>${renderInline(value)}</${tag}>`;
    };

    let i = index + 2;
    const rows = [];

    while (i < lines.length && lines[i].trim() !== '' && lines[i].indexOf('|') !== -1) {
      rows.push(splitTableRow(lines[i]));
      i += 1;
    }

    const head = header.map((value, column) => cell('th', value, column)).join('');
    const body = rows
      .map(row => {
        const cells = header
          .map((_, column) => cell('td', row[column] || '', column))
          .join('');
        return `<tr>${cells}</tr>`;
      })
      .join('');

    return {
      html:
        `<table><thead><tr>${head}</tr></thead>` +
        (body ? `<tbody>${body}</tbody>` : '') +
        '</table>',
      next: i
    };
  }

  function indentOf(line) {
    const match = line.match(/^\s*/);
    return match ? match[0].length : 0;
  }

  function parseList(lines, start) {
    const first = lines[start].match(/^(\s*)([-*+]|\d+\.)\s+(.*)$/);
    const baseIndent = first[1].length;
    const ordered = /^\d+\.$/.test(first[2]);
    const items = [];
    let i = start;

    while (i < lines.length) {
      const match = lines[i].match(/^(\s*)([-*+]|\d+\.)\s+(.*)$/);
      if (!match) break;

      const indent = match[1].length;
      const itemOrdered = /^\d+\.$/.test(match[2]);
      if (itemOrdered !== ordered || indent < baseIndent) break;

      if (indent > baseIndent) {
        const nested = parseList(lines, i);
        if (items.length > 0) items[items.length - 1].nested.push(nested.html);
        i = nested.next;
        continue;
      }

      let content = match[3];
      i += 1;

      while (
        i < lines.length &&
        lines[i].trim() !== '' &&
        !/^\s*([-*+]|\d+\.)\s+/.test(lines[i]) &&
        indentOf(lines[i]) > baseIndent
      ) {
        content += ' ' + lines[i].trim();
        i += 1;
      }

      items.push({content, nested: []});
    }

    const tag = ordered ? 'ol' : 'ul';
    const html = items
      .map(item => `<li>${renderInline(item.content)}${item.nested.join('')}</li>`)
      .join('');

    return {html: `<${tag}>${html}</${tag}>`, next: i};
  }

  function isBlockStart(lines, index) {
    const line = lines[index];

    return (
      /^\s{0,3}(#{1,6}\s+|```+|~~~+|>)/.test(line) ||
      /^\s*([-*+]|\d+\.)\s+/.test(line) ||
      /^\s{0,3}(?:(?:-\s*){3,}|(?:\*\s*){3,}|(?:_\s*){3,})$/.test(line) ||
      isTableStart(lines, index)
    );
  }

  function renderMarkdown(source) {
    if (source === null || source === undefined) return '';

    const text = String(source).replace(/\r\n?/g, '\n').replace(/\u0000/g, '');
    const lines = text.split('\n');
    const html = [];
    let i = 0;

    while (i < lines.length) {
      const line = lines[i];

      if (line.trim() === '') {
        i += 1;
        continue;
      }

      const fence = line.match(/^\s*(```+|~~~+)\s*([A-Za-z0-9_+.#-]*)\s*$/);
      if (fence) {
        const marker = fence[1];
        const language = fence[2];
        const closing = new RegExp('^\\s*' + marker.charAt(0) + '{' + marker.length + ',}\\s*$');
        const code = [];
        i += 1;

        while (i < lines.length && !closing.test(lines[i])) {
          code.push(lines[i]);
          i += 1;
        }

        if (i < lines.length) i += 1;
        html.push(renderCodeBlock(code.join('\n'), language));
        continue;
      }

      const heading = line.match(/^\s{0,3}(#{1,6})\s+(.*)$/);
      if (heading) {
        const level = heading[1].length;
        const content = heading[2].trim().replace(/\s+#+\s*$/, '');
        html.push(`<h${level}>${renderInline(content)}</h${level}>`);
        i += 1;
        continue;
      }

      if (/^\s{0,3}(?:(?:-\s*){3,}|(?:\*\s*){3,}|(?:_\s*){3,})$/.test(line)) {
        html.push('<hr>');
        i += 1;
        continue;
      }

      if (/^\s{0,3}>/.test(line)) {
        const quote = [];

        while (i < lines.length && /^\s{0,3}>/.test(lines[i])) {
          quote.push(lines[i].replace(/^\s{0,3}>\s?/, ''));
          i += 1;
        }

        html.push(`<blockquote>${renderMarkdown(quote.join('\n'))}</blockquote>`);
        continue;
      }

      if (isTableStart(lines, i)) {
        const table = renderTable(lines, i);
        html.push(table.html);
        i = table.next;
        continue;
      }

      if (/^\s*([-*+]|\d+\.)\s+/.test(line)) {
        const list = parseList(lines, i);
        html.push(list.html);
        i = list.next;
        continue;
      }

      const paragraph = [];

      while (
        i < lines.length &&
        lines[i].trim() !== '' &&
        (paragraph.length === 0 || !isBlockStart(lines, i))
      ) {
        paragraph.push(lines[i]);
        i += 1;
      }

      html.push(`<p>${renderInline(paragraph.join('\n'))}</p>`);
    }

    return html.join('\n');
  }

  const api = {render: renderMarkdown, escape: escapeHtml};

  if (typeof module !== 'undefined' && module.exports) module.exports = api;
  else global.HarnexMarkdown = api;
})(typeof globalThis !== 'undefined' ? globalThis : this);
