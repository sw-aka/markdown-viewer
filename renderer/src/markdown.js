// Markdown -> HTML conversion that mirrors GitHub's rendering of .md files.
// Pure module (no DOM access).
// Sanitizing and post-render enrichment (Mermaid, math, maps, STL) live in
// sanitize.js and main.js.

import MarkdownIt from 'markdown-it';
import knownEmoji from 'markdown-it-emoji/lib/data/full.mjs';
import hljs from 'highlight.js';
import { load as loadYaml, FAILSAFE_SCHEMA, nullYaml11Tag, boolYaml11Tag, realMapTag } from 'js-yaml';
import { isVideoLink } from './video.js';
import { octicons, customEmoji } from './octicons.js';
import { DOCUMENT_TAGS, LINK_SCHEMES, isDocumentAttr, schemeOf } from './sanitize.js';

// Marks markup the renderer generated (copy buttons, math, diagrams, icons)
// with the per-render nonce, so sanitize.js can tell it from user HTML.
const trust = (env) => (env?.nonce ? ` data-mdv-nonce="${env.nonce}"` : '');
const icon = (name, env) => octicons[name].replace('<svg ', `<svg${trust(env)} `);

const ENRICHED_LANGS = new Set(['mermaid', 'geojson', 'topojson', 'stl']);

export function escapeHtml(text) {
  return String(text)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

// GitHub's heading slugs: letters, marks, digits, connector punctuation and
// zero-width joiners stay. Not trimmed: "# Title <!-- toc -->" is "title-".
export function slugify(text) {
  return text
    .toLowerCase()
    .replace(/[^\p{Alphabetic}\p{M}\p{Nd}\p{Pc}\p{Join_Control}\- ]/gu, '')
    .replace(/ /g, '-');
}

// Small, stable string hash used as a cache key for enriched blocks. Two
// numbers, because with one of 32 bits an edit such as "ab" to "bA" could keep
// the key, and with it the old diagram.
export function hash(text) {
  let a = 0x811c9dc5;
  let b = 0x41c6ce57;
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i);
    a = Math.imul(a ^ code, 0x9e3779b1);
    b = Math.imul(b ^ code, 0x5f356495);
    a ^= a >>> 15;
    b ^= b >>> 13;
  }
  return (a >>> 0).toString(36) + (b >>> 0).toString(36);
}

// --- Raw HTML: GitHub's allowlist, and id/name get a prefix --------------------

// Tokenizes tags the way the HTML parser does (attributes may be separated by
// whitespace or '/'), so nothing a browser would read as an attribute can slip
// past. Every '<' in the result starts a complete, allowed tag whose attribute
// values have no '<', '>' or '"': the rules that run later find tags with
// /<[^>]*>/, and nothing left open can take in the markup that follows.

// GFM's tag filter: these are shown as text, so they cannot swallow what follows.
const FILTERED_TAG = /^<\/?(?:title|textarea|style|xmp|iframe|noembed|noframes|script|plaintext)(?=[\s/>]|$)/i;

// Elements GitHub gives dir="auto", so right-to-left text aligns correctly.
const AUTO_DIR_TAGS = /^(?:p|ul|ol|h[1-6])$/;

// The browser opens unclosed formatting tags again in every paragraph that
// follows, so a hundred of them make a hundred elements a paragraph. It does so
// only three times for equal tags. Past a few unclosed ones, further tags lose
// their attributes, which makes them equal. An unclosed <a> ends at the next.
const FORMATTING = new Set(['b', 'code', 'em', 'i', 's', 'strike', 'strong', 'tt']);
const TABLE_TAG = /^(?:table|caption|t[dh])$/;
const MOST_UNCLOSED = 10;

class Unclosed {
  // For each name, which of the open tags have attributes.
  open = new Map();
  count = 0;
  // Those that an end tag may not reach, because a table cell began in between.
  lost = 0;
  hasTable = false;

  // `outside`: how many were open before a table cell.
  constructor(outside = 0) {
    this.outside = outside;
  }

  isFull() {
    return this.count + this.lost + (this.hasTable ? this.outside : 0) >= MOST_UNCLOSED;
  }

  start(tag, hasAttributes) {
    if (!this.open.has(tag)) this.open.set(tag, []);
    this.open.get(tag).push(hasAttributes);
    if (hasAttributes) this.count++;
  }

  end(tag) {
    if (this.open.get(tag)?.pop()) this.count--;
  }

  table() {
    this.hasTable = true;
    this.lost += this.count;
    this.count = 0;
    this.open.clear();
  }
}

// With `firstLine` (block HTML), tags that start a line get a data-line.
// Sets `found.openComment` if the text ends inside a comment.
export function filterRawHtml(html, firstLine, found = {}, unclosed = new Unclosed()) {
  let out = '';
  let i = 0;
  let line = firstLine;
  let counted = 0;
  // Whether the line has only spaces so far. The text is read once: searching
  // each tag's line from its start takes quadratic time on one long line.
  let blank = true;
  const lineAttr = (lt) => {
    if (firstLine === undefined) return '';
    for (; counted < lt; counted++) {
      if (html[counted] === '\n') {
        line++;
        blank = true;
      } else if (blank && html[counted].trim()) blank = false;
    }
    return blank ? ` data-line="${line}"` : '';
  };
  const isSpace = (c) => c === ' ' || c === '\t' || c === '\n' || c === '\r' || c === '\f';
  const isLetter = (c) => /[a-zA-Z]/.test(c ?? '');
  // Like indexOf for positions that only grow, without searching the same
  // text again for every tag.
  const finder = (needle) => {
    let at = -2;
    return (from) => {
      if (at !== -1 && at < from) at = html.indexOf(needle, from);
      return at;
    };
  };
  const commentEnd = finder('-->');
  const commentBangEnd = finder('--!>');
  // Each unclosed tag is read to the end of the text. Past this many
  // characters the rest is shown as text.
  let unclosedBudget = 10000 + 16 * html.length;

  // Parses a tag's name and attributes from just after '<' or '</'.
  // Returns null when the tag never closes.
  const lastTagEnd = html.lastIndexOf('>');
  const parseTag = (from) => {
    if (from > lastTagEnd) return null;
    let j = from;
    let tag = '';
    while (j < html.length && !isSpace(html[j]) && html[j] !== '/' && html[j] !== '>') tag += html[j++];
    const attrs = [];
    let selfClose = false;
    while (j < html.length) {
      const c = html[j];
      if (isSpace(c)) { j++; continue; }
      if (c === '/') { selfClose = html[j + 1] === '>'; j++; continue; }
      if (c === '>') return { tag, attrs, selfClose, end: j + 1 };
      let name = html[j++];
      while (j < html.length && !isSpace(html[j]) && !'/>='.includes(html[j])) name += html[j++];
      let k = j;
      while (k < html.length && isSpace(html[k])) k++;
      let value;
      if (html[k] === '=') {
        k++;
        while (k < html.length && isSpace(html[k])) k++;
        const q = html[k];
        if (q === '"' || q === "'") {
          const endQ = html.indexOf(q, k + 1);
          if (endQ < 0) return null;
          value = html.slice(k + 1, endQ);
          j = endQ + 1;
        } else {
          let v = '';
          while (k < html.length && !isSpace(html[k]) && html[k] !== '>') v += html[k++];
          value = v;
          j = k;
        }
      }
      attrs.push([name, value]);
    }
    return null;
  };

  while (i < html.length) {
    const lt = html.indexOf('<', i);
    if (lt < 0) {
      out += html.slice(i);
      break;
    }
    out += html.slice(i, lt);
    if (unclosedBudget < 0) {
      out += html.slice(lt).replace(/</g, '&lt;');
      break;
    }
    const next = html[lt + 1];

    // Comments are dropped, up to where the HTML parser ends them.
    if (html.startsWith('<!--', lt)) {
      if (html.startsWith('>', lt + 4)) i = lt + 5;
      else if (html.startsWith('->', lt + 4)) i = lt + 6;
      else {
        // The parser also ends a comment at '--!>'.
        const a = commentEnd(lt + 4);
        const b = commentBangEnd(lt + 4);
        if (a < 0 && b < 0) {
          i = html.length;
          found.openComment = true;
        } else if (b < 0 || (a >= 0 && a < b)) i = a + 3;
        else i = b + 4;
      }
      continue;
    }
    // So are declarations, processing instructions and end tags without a name.
    const closing = next === '/';
    if (next === '!' || next === '?' || (closing && !isLetter(html[lt + 2]))) {
      const close = html.indexOf('>', lt);
      i = close < 0 ? html.length : close + 1;
      continue;
    }

    if ((!closing && !isLetter(next)) || FILTERED_TAG.test(html.slice(lt, lt + 12))) {
      out += '&lt;';
      i = lt + 1;
      continue;
    }
    // The parser reads (and ignores) attributes of end tags as well.
    const parsed = parseTag(lt + (closing ? 2 : 1));
    if (!parsed) {
      unclosedBudget -= html.length - lt;
      // Not a complete tag: show it as text rather than guess.
      out += '&lt;';
      i = lt + 1;
      continue;
    }
    i = parsed.end;
    // Drop just the tags GitHub does not allow: their content stays, and an
    // unclosed one (<svg>, <noscript>) cannot swallow the rest of the document.
    const lowerTag = parsed.tag.toLowerCase();
    if (!DOCUMENT_TAGS.has(lowerTag)) continue;
    if (TABLE_TAG.test(lowerTag)) unclosed.table();
    if (closing) {
      unclosed.end(lowerTag);
      out += `</${parsed.tag}>`;
      continue;
    }
    const kept = [];
    for (const [name, rawValue] of parsed.attrs) {
      const lower = name.toLowerCase();
      if (!isDocumentAttr(lowerTag, lower)) continue;
      let value = rawValue ?? '';
      if (rawValue === undefined && lower !== 'id' && lower !== 'name') {
        kept.push(name);
        continue;
      }
      if ((lower === 'id' || lower === 'name') && !value.startsWith('user-content-')) {
        value = `user-content-${value}`;
      }
      kept.push(`${name}="${value.replace(/"/g, '&quot;').replace(/</g, '&lt;').replace(/>/g, '&gt;')}"`);
    }
    if (firstLine !== undefined && AUTO_DIR_TAGS.test(lowerTag) && !parsed.attrs.some(([name]) => name.toLowerCase() === 'dir')) {
      kept.push('dir="auto"');
    }
    let attributes = `${kept.length ? ' ' + kept.join(' ') : ''}${lineAttr(lt)}`;
    if (FORMATTING.has(lowerTag)) {
      if (unclosed.isFull()) attributes = '';
      unclosed.start(lowerTag, attributes !== '');
    }
    out += `<${parsed.tag}${attributes}${parsed.selfClose ? ' /' : ''}>`;
  }
  return out;
}

// --- Inline text ------------------------------------------------------------

// GitHub applies math, emoji and task lists to the text of the rendered
// document, after Markdown escapes and emphasis. These helpers do the same on
// the inline tokens.

function eachInline(state, visit) {
  for (let i = 0; i < state.tokens.length; i++) {
    if (state.tokens[i].type === 'inline') visit(state.tokens[i], i);
  }
}

function textToken(state, content) {
  const token = new state.Token('text', '', 0);
  token.content = content;
  return token;
}

// Marks paragraphs and blockquotes that are not inside a list, a footnote or an
// open raw HTML element (<details>, <div>): only there does GitHub render alerts
// and multi-line $$ blocks. An image or video of a raw HTML block that is not
// inside any element gets a paragraph of its own, like on GitHub.
const VOID_TAGS = new Set(['area', 'base', 'br', 'col', 'embed', 'hr', 'img', 'input', 'link', 'meta', 'param', 'source', 'track', 'wbr']);

// The tags of raw HTML, without comments. A ">" inside quotes does not end a tag.
function* rawTags(html) {
  // Where a tag ends that has got to each place, or -1. Found once from the end:
  // searching for every tag takes quadratic time when a quote stays open.
  const ends = new Int32Array(html.length + 1).fill(-1);
  const next = { '"': -1, "'": -1 };
  for (let i = html.length - 1; i >= 0; i--) {
    const char = html[i];
    if (char === '>') ends[i] = i + 1;
    else if (char === '"' || char === "'") {
      ends[i] = next[char] < 0 ? -1 : ends[next[char] + 1];
      next[char] = i;
    } else ends[i] = ends[i + 1];
  }
  const start = /<!--|<(\/?)([a-zA-Z][^\s/>]*)/g;
  for (let match; (match = start.exec(html));) {
    if (!match[2]) {
      const end = html.indexOf('-->', start.lastIndex);
      if (end < 0) return;
      start.lastIndex = end + 3;
    } else if (ends[start.lastIndex] > 0) {
      start.lastIndex = ends[start.lastIndex];
      yield { index: match.index, end: start.lastIndex, closing: match[1], tag: match[2].toLowerCase() };
    }
  }
}

function outermostPlugin(md) {
  md.core.ruler.after('block', 'github_outermost', (state) => {
    const open = [];
    // How often each name is in `open`: searching the list for every end tag
    // takes quadratic time.
    const counts = new Map();
    let nested = 0;
    let inParagraph = false;
    for (const token of state.tokens) {
      if (token.type === 'html_block') {
        const html = token.content;
        let out = '';
        let last = 0;
        let video = -1;
        const wrap = (start, end) => {
          out += `${html.slice(last, start)}<p>${html.slice(start, end)}</p>`;
          last = end;
        };
        for (const { index, end, closing, tag } of rawTags(html)) {
          const alone = token.level === 0 && open.length === 0 && !inParagraph;
          if (tag === 'p') inParagraph = !closing;
          else if (tag === 'img' && !closing && alone) wrap(index, end);
          if (tag === 'p' || VOID_TAGS.has(tag)) continue;
          if (!closing) {
            if (tag === 'video' && alone) video = index;
            open.push(tag);
            counts.set(tag, (counts.get(tag) ?? 0) + 1);
          } else if (counts.get(tag)) {
            let closed;
            do {
              closed = open.pop();
              counts.set(closed, counts.get(closed) - 1);
            } while (closed !== tag);
            if (tag === 'video' && video >= 0 && open.length === 0) wrap(video, end);
            if (open.length === 0) video = -1;
          }
        }
        token.content = out + html.slice(last);
        continue;
      }
      inParagraph = false;
      if (/^(?:bullet_list|ordered_list|footnote)_(?:open|close)$/.test(token.type)) {
        nested += token.nesting;
      } else if (token.type === 'paragraph_open' || token.type === 'blockquote_open') {
        token.meta = { outermost: nested === 0 && open.length === 0 };
      }
    }
  });
}

// --- Math: $inline$, $`inline`$, $$display$$ and ```math --------------------

// A formula follows the start of the text, a space or "(", has no space just
// inside its dollars, and no letter, digit or "_" after them ("$5 and $10").
// Before another "$" or a backslash GitHub accepts a space inside the closing dollar.
const MATH = /(?<![^\s(])(?:\$\$(?!\s)((?:(?!\$\$)[\s\S])+?)(?<!\s)\$\$|\$(?![\s$])((?:\\\$|[^$])+?)(?:(?<![\s\\])\$|(?<=\s)\$(?=[$\\])))(?!\w)/g;
const NO_MATH_TAGS = /^<(\/?)(?:a|b|em)(?=[\s/>])/i;

function mathPlugin(md) {
  const mathToken = (state, content, display) => {
    const token = new state.Token('math_inline', 'span', 0);
    token.content = content;
    token.meta = { display };
    return token;
  };

  // A paragraph that is nothing but $$...$$. GitHub reads its text back from the
  // parsed paragraph, so emphasis is harmless but links, code and HTML are not.
  const blockText = (children) => {
    let text = '';
    for (const [i, token] of children.entries()) {
      if (token.type === 'text') {
        text += token.content;
        if (token.content.endsWith('\\') && children[i + 1]?.type === 'softbreak') text += '\\';
      } else if (token.type === 'softbreak') text += '\n';
      else if (token.type === 'em_open' || token.type === 'em_close') text += '_';
      else if (token.type === 'strong_open' || token.type === 'strong_close') text += '**';
      else return null;
    }
    return /^(?:\$\$(?:(?!\$\$)[\s\S])+\$\$\s*)+$/.test(text) ? text : null;
  };

  const splitRun = (state, text) => {
    const out = [];
    const pushText = (part) => part.split('\n').forEach((line, i) => {
      if (i) out.push(new state.Token('softbreak', 'br', 0));
      if (line) out.push(textToken(state, line));
    });
    let last = 0;
    for (const match of text.matchAll(MATH)) {
      pushText(text.slice(last, match.index));
      out.push(mathToken(state, match[1] ?? match[2].trim(), match[1] !== undefined));
      last = match.index + match[0].length;
    }
    pushText(text.slice(last));
    return out;
  };

  // $`...`$: the dollars sit in the text on both sides of a code span.
  const backtickMath = (state, children) => {
    let links = 0;
    for (let i = 1; i < children.length - 1; i++) {
      if (/^link_(?:open|close)$/.test(children[i - 1].type)) links += children[i - 1].nesting;
      const [before, code, after] = [children[i - 1], children[i], children[i + 1]];
      if (links || code.type !== 'code_inline' || before.type !== 'text' || after.type !== 'text') continue;
      if (!/(?:^|\W)\$$/.test(before.content) || !after.content.startsWith('$')) continue;
      before.content = before.content.slice(0, -1);
      after.content = after.content.slice(1);
      children[i] = mathToken(state, code.content.trim(), false);
    }
  };

  const inlineMath = (state, children, inFootnote) => {
    let links = 0;
    let styled = 0;
    let run = '';
    let raw = [];
    const out = [];
    const flush = () => {
      // Not push(...list): too many arguments are an error.
      for (const token of run.includes('$') ? splitRun(state, run) : raw) out.push(token);
      run = '';
      raw = [];
    };
    for (const token of children) {
      if ((token.type === 'text' || token.type === 'softbreak') && !links && !styled && !inFootnote) {
        run += token.type === 'text' ? token.content : '\n';
        raw.push(token);
        continue;
      }
      flush();
      if (token.type === 'link_open' || token.type === 'link_close') links += token.nesting;
      else if (token.type === 'em_open' || token.type === 'em_close') styled += token.nesting;
      else if (token.type === 'html_inline') {
        const tag = token.content.match(NO_MATH_TAGS);
        if (tag) styled = Math.max(0, styled + (tag[1] ? -1 : 1));
      }
      out.push(token);
    }
    flush();
    return out;
  };

  md.core.ruler.push('github_math', (state) => {
    const { tokens } = state;
    const out = [];
    let inFootnotes = false;
    for (let i = 0; i < tokens.length; i++) {
      const token = tokens[i];
      out.push(token);
      if (token.type === 'footnote_block_open') inFootnotes = true;
      if (token.type !== 'inline' || !token.children.some((t) => t.type === 'text' && t.content.includes('$'))) continue;
      const paragraph = tokens[i - 1];
      const block = paragraph.meta?.outermost ? blockText(token.children) : null;
      if (block !== null) {
        out.length -= 2; // The formulas take the place of the paragraph's three tokens.
        let line = paragraph.map[0];
        let counted = 0;
        for (const match of block.matchAll(/\$\$((?:(?!\$\$)[\s\S])+)\$\$/g)) {
          const math = new state.Token('math_block', 'div', 0);
          math.block = true;
          math.content = match[1].trim();
          for (; counted < match.index; counted++) if (block[counted] === '\n') line++;
          math.map = [line, line + match[0].split('\n').length];
          out.push(math);
        }
        i++;
        continue;
      }
      backtickMath(state, token.children);
      token.children = inlineMath(state, token.children, inFootnotes);
    }
    state.tokens = out;
  });

  md.renderer.rules.math_inline = (tokens, idx, _options, env) =>
    `<span${trust(env)} class="mdv-math" data-display="${tokens[idx].meta.display}">${escapeHtml(tokens[idx].content)}</span>`;
  md.renderer.rules.math_block = (tokens, idx, _options, env) =>
    `<div${trust(env)} class="mdv-math mdv-math-display" data-display="true" data-line="${tokens[idx].map[0]}">${escapeHtml(tokens[idx].content)}</div>\n`;
}

// --- Emoji shortcodes ---------------------------------------------------------

// GitHub wants a space or a non-ASCII character before a shortcode and no word
// character or colon after it (":+1:" and ":-1:" excepted).
const EMOJI = /(?<![\x21-\x7e]):([a-z0-9_+-]+):/g;

const emojiNames = {
  ...knownEmoji,
  u5272: '🈹', u5408: '🈴', u55b6: '🈺', u6307: '🈯', u6708: '🈷️', u6709: '🈶', u7121: '🈚', u7533: '🈸', u7981: '🈲', u7a7a: '🈳',
};

// Splits text into strings and [name, character] pairs.
function splitEmoji(text) {
  const parts = [];
  let last = 0;
  for (const match of text.matchAll(EMOJI)) {
    const [shortcode, name] = match;
    const end = match.index + shortcode.length;
    if (/[\w:]/.test(text[end] ?? ' ') && !/^[+-]/.test(name)) continue;
    if (!customEmoji.has(name) && !Object.hasOwn(emojiNames, name)) continue;
    if (match.index > last) parts.push(text.slice(last, match.index));
    parts.push([name, emojiNames[name]]);
    last = end;
  }
  if (last < text.length) parts.push(text.slice(last));
  return parts;
}

const emojiHtml = (name, character, env) => character
  ?? `<img${trust(env)} class="emoji" title=":${name}:" alt=":${name}:" src="https://github.githubassets.com/images/icons/emoji/${name}.png" height="20" width="20" align="absmiddle">`;

function emojiPlugin(md) {
  md.core.ruler.push('github_emoji', (state) => eachInline(state, (inline) => {
    let autolink = false;
    inline.children = inline.children.flatMap((token) => {
      if (token.type === 'link_open' || token.type === 'link_close') autolink = token.nesting === 1 && token.info === 'auto';
      if (token.type !== 'text' || autolink || !token.content.includes(':')) return token;
      return splitEmoji(token.content).map((part) => {
        if (typeof part === 'string') return textToken(state, part);
        const emoji = new state.Token('emoji', '', 0);
        [emoji.markup, emoji.content] = part;
        return emoji;
      });
    });
  }));
  md.renderer.rules.emoji = (tokens, idx, _options, env) => emojiHtml(tokens[idx].markup, tokens[idx].content, env);
}

// Shortcodes in the text of raw HTML blocks, after filterRawHtml. Runs after the
// heading slugs are taken, which use the names.
function rawHtmlEmojiPlugin(md) {
  const PIECE = /<(\/?)([^\s/>]+)[^>]*>|[^<]+/g;
  md.core.ruler.push('github_raw_html_emoji', (state) => {
    for (const token of state.tokens) {
      if (token.type !== 'html_block' || !token.content.includes(':')) continue;
      let code = 0;
      token.content = token.content.replace(PIECE, (piece, closing, tag) => {
        if (/^(?:pre|code|tt)$/i.test(tag)) code = Math.max(0, code + (closing ? -1 : 1));
        if (piece[0] === '<' || code) return piece;
        return splitEmoji(piece).map((part) => (typeof part === 'string' ? part : emojiHtml(...part, state.env))).join('');
      });
    }
  });
}

// --- Task lists -------------------------------------------------------------

function taskListsPlugin(md) {
  md.core.ruler.push('github_task_lists', (state) => {
    const lists = [];
    state.tokens.forEach((token, i) => {
      if (/^(?:bullet|ordered)_list_open$/.test(token.type)) lists.push(token);
      else if (/^(?:bullet|ordered)_list_close$/.test(token.type)) lists.pop();
      if (token.type !== 'list_item_open' || state.tokens[i + 1].type !== 'paragraph_open') return;
      const { children } = state.tokens[i + 2];
      const match = children[0]?.type === 'text' && children[0].content.match(/^\[([ \txX])\](?=\s)/);
      if (!match) return;
      children[0].content = children[0].content.slice(3);
      const checkbox = new state.Token('html_inline', '', 0);
      const done = /x/i.test(match[1]);
      checkbox.content = `<input${trust(state.env)} class="task-list-item-checkbox"${done ? ' checked=""' : ''} disabled="" type="checkbox" aria-label="${done ? 'Completed' : 'Incomplete'} task">`;
      children.unshift(checkbox);
      for (const [target, name] of [[token, 'task-list-item'], [lists.at(-1), 'contains-task-list']]) {
        target.attrSet('class', name);
        if (state.env.nonce) target.attrSet('data-mdv-nonce', state.env.nonce);
      }
    });
  });
}

// --- Alerts: > [!NOTE] etc. (outermost blockquotes only, like GitHub) ------

function alertsPlugin(md) {
  md.core.ruler.push('github_alerts', (state) => {
    const { tokens } = state;
    for (let i = 0; i < tokens.length; i++) {
      const open = tokens[i];
      if (open.type !== 'blockquote_open' || open.level !== 0 || !open.meta?.outermost) continue;
      if (tokens[i + 1].type !== 'paragraph_open') continue;
      const { children } = tokens[i + 2];
      const match = children[0]?.type === 'text' && children[0].content.match(/^\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\]\s*$/i);
      if (!match) continue;
      // The marker stands alone on its line: a line break or nothing follows.
      let rest = 1;
      if (children[rest]?.type === 'html_inline' && /^<br\b/i.test(children[rest].content)) rest++;
      else if (children[rest] && children[rest].type !== 'softbreak' && children[rest].type !== 'hardbreak') continue;
      while (children[rest]?.type === 'softbreak' || children[rest]?.type === 'hardbreak') rest++;
      let close = i;
      while (tokens[close].type !== 'blockquote_close' || tokens[close].level !== 0) close++;
      const empty = rest >= children.length;
      // An alert without content stays a quote. Comments do not count.
      if (empty && tokens.slice(i + 4, close).every((t) => t.type === 'html_block' && !t.content.trim())) continue;
      if (empty) {
        tokens.splice(i + 1, 3);
        close -= 3;
      } else {
        children.splice(0, rest);
        // The text starts on the line after the marker.
        tokens[i + 1].map = [tokens[i + 1].map[0] + 1, tokens[i + 1].map[1]];
      }
      open.type = 'alert_open';
      open.meta = { type: match[1].toLowerCase() };
      tokens[close].type = 'alert_close';
    }
  });
  md.renderer.rules.alert_open = (tokens, idx, _options, env) => {
    const { type } = tokens[idx].meta;
    const title = type[0].toUpperCase() + type.slice(1);
    const line = tokens[idx].map ? ` data-line="${tokens[idx].map[0]}"` : '';
    return `<div${trust(env)} class="markdown-alert markdown-alert-${type}" dir="auto"${line}><p${trust(env)} class="markdown-alert-title" dir="auto">${icon(`alert_${type}`, env)}${title}</p>\n`;
  };
  md.renderer.rules.alert_close = () => '</div>\n';
}

// --- Headings with GitHub anchors -----------------------------------------

function headingsPlugin(md) {
  // Same numbering as github-slugger: "a", "a-1", "a-2", skipping taken slugs.
  const uniqueSlug = (seen, text) => {
    const base = slugify(text);
    let slug = base;
    while (seen.has(slug)) {
      seen.set(base, seen.get(base) + 1);
      slug = `${base}-${seen.get(base)}`;
    }
    seen.set(slug, 0);
    return slug;
  };
  const inlineText = (token) => {
    if (token.type === 'text' || token.type === 'code_inline') return token.content;
    if (token.type === 'emoji') return token.markup;
    if (token.type === 'math_inline') return token.content;
    return '';
  };
  // The anchor sits inside the heading, the markup github-markdown-css styles
  // (hover shows the link icon in the left margin).
  const anchor = (slug, env) =>
    `<a${trust(env)} id="user-content-${escapeHtml(slug)}" class="anchor" aria-hidden="true" tabindex="-1" href="#${escapeHtml(slug)}">${icon('link', env)}</a>`;
  // Raw HTML headings, after filterRawHtml.
  const RAW_HEADING = /(<h([1-6])(?:\s[^>]*)?>)((?:(?!<\/?h[1-6])[\s\S])*)(?=<\/h\2>)/gi;

  md.core.ruler.push('github_heading_ids', (state) => {
    const seen = new Map();
    state.tokens.forEach((token, i) => {
      if (token.type === 'heading_open') {
        const text = state.tokens[i + 1].children.map(inlineText).join('');
        token.meta = { slug: uniqueSlug(seen, text), text };
      } else if (token.type === 'html_block') {
        token.content = token.content.replace(RAW_HEADING, (_all, open, _level, body) => {
          const text = md.utils.unescapeAll(body.replace(/<[^>]*>/g, ''));
          return `${open}${anchor(uniqueSlug(seen, text), state.env)}${body}`;
        });
      }
    });
  });
  md.renderer.rules.heading_open = (tokens, idx, _options, env) => {
    const token = tokens[idx];
    return `<${token.tag}${trust(env)} tabindex="-1" dir="auto" data-line="${token.map[0]}">${anchor(token.meta.slug, env)}`;
  };
  md.renderer.rules.heading_close = (tokens, idx) => `</${tokens[idx].tag}>\n`;
}

// --- Code blocks ----------------------------------------------------------

// Several of highlight.js's patterns take quadratic time or worse on one long
// word, or on thousands of words without any punctuation.
const SLOW_CODE = /(?:^|\s)\S{2000}|(?:^|[^\w\s])[\w\s]{2000}/;

// Names that GitHub knows and highlight.js does not, or takes for something else:
// its "shell" is a console session.
const LANGUAGES = new Map(Object.entries({
  shell: 'bash', 'shell-session': 'shell', 'sh-session': 'shell', vue: 'xml', svelte: 'xml', dotenv: 'ini',
}));

// GitHub reads "python:app/main.py", "rust,no_run" and "main.py" too.
function languageOf(info) {
  const name = info.split(/[:,]/)[0];
  return [name, name.slice(name.lastIndexOf('.') + 1)]
    .map((lang) => LANGUAGES.get(lang) ?? lang).find((lang) => lang && hljs.getLanguage(lang));
}

function highlight(code, info) {
  const lang = languageOf(info);
  if (lang && !SLOW_CODE.test(code)) {
    try {
      return hljs.highlight(code, { language: lang, ignoreIllegals: true }).value;
    } catch {
      // fall through to plain text
    }
  }
  return escapeHtml(code);
}

const copyButton = (env) =>
  `<div${trust(env)} class="zeroclipboard-container"><button${trust(env)} class="mdv-copy ClipboardButton btn btn-invisible js-clipboard-copy m-2 p-0 d-flex flex-justify-center flex-items-center" type="button" aria-label="Copy" title="Copy">${icon('copy', env)}${icon('check', env)}</button></div>`;

function codeBlock(code, lang, firstLine, env) {
  const line = firstLine === undefined ? '' : ` data-line="${firstLine}"`;
  const cls = escapeHtml(lang.replace(/[^\w+#-]/g, ''));
  return `<div${trust(env)} class="highlight highlight-source-${cls} notranslate position-relative overflow-auto" dir="auto"${line}><pre><code${trust(env)} class="hljs language-${cls}">${highlight(code, lang)}</code></pre>${copyButton(env)}</div>\n`;
}

function codePlugin(md) {
  md.renderer.rules.fence = (tokens, idx, _options, env) => {
    const token = tokens[idx];
    const info = token.info ? md.utils.unescapeAll(token.info).trim() : '';
    const lang = info.split(/\s+/)[0].toLowerCase();
    const line = token.map ? ` data-line="${token.map[0]}"` : '';
    const code = token.content;

    if (lang === 'math' && code.trim()) {
      return `<div${trust(env)} class="mdv-math mdv-math-display" data-display="true"${line}>${escapeHtml(code.trim())}</div>\n`;
    }
    if (ENRICHED_LANGS.has(lang)) {
      return `<div${trust(env)} class="mdv-enrich mdv-${lang}" data-kind="${lang}" data-key="${hash(lang + '\n' + code)}"${line}><pre${trust(env)} class="mdv-enrich-source" hidden>${escapeHtml(code)}</pre></div>\n`;
    }
    if (lang) return codeBlock(code, lang, token.map?.[0], env);
    return `<div${trust(env)} class="snippet-clipboard-content notranslate position-relative overflow-auto"${line}><pre${trust(env)} class="notranslate"><code>${escapeHtml(code)}</code></pre>${copyButton(env)}</div>\n`;
  };
  md.renderer.rules.code_block = (tokens, idx, _options, env) => {
    const token = tokens[idx];
    const line = token.map ? ` data-line="${token.map[0]}"` : '';
    return `<div${trust(env)} class="snippet-clipboard-content notranslate position-relative overflow-auto"${line}><pre${trust(env)} class="notranslate"><code>${escapeHtml(token.content)}</code></pre>${copyButton(env)}</div>\n`;
  };
}

// --- Videos hosted on GitHub ---------------------------------------------------

function videosPlugin(md) {
  md.core.ruler.push('github_videos', (state) => {
    const { tokens } = state;
    for (let i = 1; i < tokens.length; i++) {
      const [open, inline] = [tokens[i - 1], tokens[i]];
      if (inline.type !== 'inline' || open.type !== 'paragraph_open' || open.hidden) continue;
      const [link, text, close, ...more] = inline.children;
      if (link?.type !== 'link_open' || !/^(?:linkify|autolink)$/.test(link.markup) || text?.type !== 'text'
        || close?.type !== 'link_close' || more.length || !isVideoLink(text.content) || link.attrGet('href') !== text.content) continue;
      open.type = 'video_open';
      tokens[i + 1].type = 'video_close';
    }
  });
  md.renderer.rules.video_open = (tokens, idx, _options, env) => {
    const line = tokens[idx].map ? ` data-line="${tokens[idx].map[0]}"` : '';
    return `<div${trust(env)} class="mdv-video"${line}><button${trust(env)} class="mdv-video-load" type="button">${icon('play', env)}Load video</button>`;
  };
  md.renderer.rules.video_close = () => '</div>\n';
}

// --- Footnotes in GitHub's markup ------------------------------------------

// Labels ignore case, the first definition of a label wins, and footnotes are
// numbered in the order they are referenced.
function footnotesPlugin(md) {
  const DEFINITION = /^\[\^([^\s\]]+)\]:[ \t]*/;
  const key = (label) => label.toLowerCase();

  const definition = (state, startLine, endLine, silent) => {
    if (state.sCount[startLine] - state.blkIndent >= 4) return false;
    const start = state.bMarks[startLine] + state.tShift[startLine];
    const max = state.eMarks[startLine];
    const match = state.src.slice(start, max).match(DEFINITION);
    if (!match) return false;
    if (silent) return true;

    state.env.footnotes ??= { defined: new Map(), list: [] };
    const { defined } = state.env.footnotes;
    const note = { label: match[1], count: 0, id: -1 };
    const duplicate = defined.has(key(note.label));
    if (!duplicate) defined.set(key(note.label), note);

    const open = state.push('footnote_open', '', 1);
    open.meta = { note, duplicate };
    const saved = [state.bMarks[startLine], state.tShift[startLine], state.sCount[startLine], state.parentType];
    // The text after the label is the first line of the content, whose other
    // lines are indented by four.
    state.bMarks[startLine] = start + match[0].length;
    state.tShift[startLine] = 0;
    state.blkIndent += 4;
    state.sCount[startLine] = state.blkIndent;
    state.parentType = 'footnote';
    if (start + match[0].length < max || startLine + 1 < endLine) state.md.block.tokenize(state, startLine, endLine, true);
    state.line = Math.max(state.line, startLine + 1);
    state.blkIndent -= 4;
    [state.bMarks[startLine], state.tShift[startLine], state.sCount[startLine], state.parentType] = saved;
    state.push('footnote_close', '', -1);
    return true;
  };

  // Like cmark, "[^a[^b]" refers to b: the last bracket counts.
  const REFERENCE = /\[\^([^\s[\]]+)\]/y;
  const reference = (state, silent) => {
    if (state.src.charCodeAt(state.pos + 1) !== 0x5e /* ^ */ || state.src.charCodeAt(state.pos) !== 0x5b /* [ */) return false;
    REFERENCE.lastIndex = state.pos;
    const match = REFERENCE.exec(state.src);
    const note = match && REFERENCE.lastIndex <= state.posMax && state.env.footnotes?.defined.get(key(match[1]));
    if (!note) return false;
    if (!silent) {
      if (note.id < 0) note.id = state.env.footnotes.list.push(note) - 1;
      state.push('footnote_ref', '', 0).meta = { note, use: ++note.count };
    }
    state.pos += match[0].length;
    return true;
  };

  // Moves the referenced definitions to the end, each with its back links.
  const collect = (state) => {
    const { footnotes } = state.env;
    if (!footnotes) return;
    const contents = new Map();
    const stack = [state.tokens.slice(0, 0)];
    for (const token of state.tokens) {
      if (token.type === 'footnote_open') {
        stack.push([]);
        if (!token.meta.duplicate) contents.set(token.meta.note, stack.at(-1));
      } else if (token.type === 'footnote_close') stack.pop();
      else stack.at(-1).push(token);
    }
    [state.tokens] = stack;
    if (!footnotes.list.length) return;
    const add = (type, nesting, meta) => {
      const token = new state.Token(type, '', nesting);
      token.meta = meta;
      state.tokens.push(token);
    };
    add('footnote_block_open', 1);
    for (const note of footnotes.list) {
      add('footnote_open', 1, { note });
      for (const token of contents.get(note)) state.tokens.push(token);
      // Back links go into the last paragraph if the footnote ends with one.
      const last = state.tokens.at(-1).type === 'paragraph_close' ? state.tokens.pop() : null;
      for (let use = 1; use <= note.count; use++) add('footnote_anchor', 0, { note, use });
      if (last) state.tokens.push(last);
      add('footnote_close', -1);
    }
    add('footnote_block_close', -1);
  };

  md.block.ruler.before('reference', 'footnote_def', definition, { alt: ['paragraph', 'reference', 'blockquote'] });
  md.inline.ruler.after('image', 'footnote_ref', reference);
  md.core.ruler.after('inline', 'footnote_tail', collect);

  // The id holds the plain label and the link its encoded form: the page decodes
  // a link before it looks for the id.
  const id = ({ note, use = 1 }) => escapeHtml(note.label) + (use > 1 ? `-${use}` : '');
  const slug = ({ note, use = 1 }) => encodeURIComponent(note.label).replace(/'/g, '%27') + (use > 1 ? `-${use}` : '');
  const r = md.renderer.rules;
  r.footnote_ref = (tokens, idx, _options, env) => {
    const { meta } = tokens[idx];
    return `<sup><a${trust(env)} href="#user-content-fn-${slug({ note: meta.note })}" id="user-content-fnref-${id(meta)}" data-footnote-ref="" aria-describedby="footnote-label">${meta.note.id + 1}</a></sup>`;
  };
  r.footnote_block_open = (_tokens, _idx, _options, env) =>
    `<section${trust(env)} data-footnotes="" class="footnotes"><h2${trust(env)} id="footnote-label" class="sr-only" dir="auto">Footnotes</h2>\n<ol dir="auto">\n`;
  r.footnote_block_close = () => '</ol>\n</section>\n';
  r.footnote_open = (tokens, idx) => `<li id="user-content-fn-${id(tokens[idx].meta)}">\n`;
  r.footnote_close = () => '</li>\n';
  r.footnote_anchor = (tokens, idx, _options, env) => {
    const { meta } = tokens[idx];
    const again = meta.use > 1 ? `-${meta.use}` : '';
    return ` <a${trust(env)} href="#user-content-fnref-${slug(meta)}" data-footnote-backref="" aria-label="Back to reference ${meta.note.id + 1}${again}" class="data-footnote-backref">↩${again && `<sup>${meta.use}</sup>`}</a>`;
  };
}

// --- Source line mapping, table alignment, raw HTML filtering ---------------

function sourceMapPlugin(md) {
  md.core.ruler.push('mdv_source_lines', (state) => {
    for (const token of state.tokens) {
      if (token.map && token.nesting === 1 && token.type !== 'heading_open') {
        token.attrSet('data-line', String(token.map[0]));
      }
      if (AUTO_DIR_TAGS.test(token.tag) && token.nesting === 1) token.attrSet('dir', 'auto');
      if (token.type === 'th_open' || token.type === 'td_open') {
        const style = token.attrGet('style');
        if (style) {
          const align = style.match(/text-align:\s*(left|right|center)/);
          token.attrs = token.attrs.filter(([name]) => name !== 'style');
          if (align) token.attrSet('align', align[1]);
        }
      }
    }
  });
}

// A comment that a raw HTML block leaves open goes on up to the next raw "-->",
// past any Markdown in between, like on GitHub. The filter sees one block at a
// time, so what the comment hides is removed here. Footnotes are shown at the
// end of the page and have comments of their own.
function hideOpenComments(tokens, md, env) {
  const shown = [];
  // The lists and quotes that start inside the comment and are still open.
  let started = [];
  let open = false;
  for (let i = 0; i < tokens.length; i++) {
    const token = tokens[i];
    if (token.type === 'footnote_open') {
      const first = i + 1;
      for (let depth = 1; depth > 0;) depth += { footnote_open: 1, footnote_close: -1 }[tokens[++i].type] ?? 0;
      shown.push(token);
      for (const inner of hideOpenComments(tokens.slice(first, i), md, env)) shown.push(inner);
      shown.push(tokens[i]);
      continue;
    }
    const isHtml = token.type === 'html_block';
    const inlineEnd = open && token.type === 'inline' ? rawCommentEnd(token.content, md, env) : -1;
    if (inlineEnd >= 0 || (open && isHtml && /--!?>/.test(token.content))) {
      token.content = isHtml ? `<!-- ${token.content}` : token.content.slice(inlineEnd);
      for (const outer of started) shown.push(outer);
      started = [];
    } else if (open) {
      if (token.nesting > 0) started.push(token);
      else if (token.nesting < 0 && !started.pop()) shown.push(token);
      continue;
    }
    shown.push(token);
    open = isHtml && token.content.includes('<!--') && leavesCommentOpen(token.content);
  }
  return shown;
}

// Where the first "-->" in the raw HTML of a paragraph or heading ends, or -1.
function rawCommentEnd(text, md, env) {
  if (!/--!?>/.test(text)) return -1;
  const tokens = [];
  // With an env of its own, so that footnotes are not counted twice.
  md.inline.parse(text, md, { references: env.references }, tokens);
  let at = 0;
  for (const { type, content } of tokens) {
    if (type !== 'html_inline') continue;
    at = text.indexOf(content, at);
    if (at < 0) return -1;
    const end = /--!?>/.exec(content);
    if (end) return at + end.index + end[0].length;
    at += content.length;
  }
  return -1;
}

function leavesCommentOpen(html) {
  const found = {};
  filterRawHtml(html, undefined, found);
  return found.openComment === true;
}

// On GitHub a raw link without its end stops with the paragraph.
function closeLink(children, Token) {
  let isOpen = false;
  for (const { type, content } of children ?? []) {
    if (type === 'link_open' || type === 'link_close') isOpen = false;
    else if (type === 'html_inline' && /^<\/?a[\s/>]/i.test(content)) isOpen = content[1] !== '/';
  }
  if (!isOpen) return;
  const end = new Token('html_inline', '', 0);
  end.content = '</a>';
  children.push(end);
}

// Filters user-written HTML, before other plugins insert their own HTML tokens.
function rawHtmlPlugin(md) {
  md.core.ruler.after('block', 'github_open_comments', (state) => {
    state.tokens = hideOpenComments(state.tokens, state.md, state.env);
  });
  md.core.ruler.after('inline', 'mdv_raw_html', (state) => {
    const page = new Unclosed();
    // What a table cell opens ends with it, unless it has tags of a table.
    let cell = null;
    for (const token of state.tokens) {
      if (token.type === 'td_open' || token.type === 'th_open') cell = new Unclosed(page.count + page.lost);
      else if (token.type === 'td_close' || token.type === 'th_close') {
        if (cell.hasTable) page.lost += cell.lost + cell.count;
        cell = null;
      }
      if (token.type === 'html_block') token.content = filterRawHtml(token.content, token.map[0], {}, page);
      for (const child of token.children ?? []) {
        if (child.type === 'html_inline') child.content = filterRawHtml(child.content, undefined, {}, cell ?? page);
      }
      closeLink(token.children, state.Token);
    }
  });
}

function tablesPlugin(md) {
  // On GitHub a row that is only "|" ends the table.
  md.block.ruler.before('paragraph', 'github_table_end', (state, line, _endLine, silent) =>
    silent && state.parentType === 'table' && state.src.slice(state.bMarks[line], state.eMarks[line]).trim() === '|',
  { alt: ['blockquote'] });
  const open = md.renderer.rules.table_open || ((t, i, o, e, self) => self.renderToken(t, i, o));
  const close = md.renderer.rules.table_close || ((t, i, o, e, self) => self.renderToken(t, i, o));
  md.renderer.rules.table_open = (...args) => `<markdown-accessiblity-table${trust(args[3])}>${open(...args)}`;
  md.renderer.rules.table_close = (...args) => `${close(...args)}</markdown-accessiblity-table>`;
}

// --- Autolinks: http(s)://, www. and e-mail addresses ------------------------

// Port of cmark-gfm's autolink extension, which GitHub uses. Its rules differ
// from linkify-it's in domains, brackets, punctuation and non-ASCII text.

// Length of the domain at the start of `text`, or 0.
function domainLength(text, needsDot) {
  let dots = 0;
  let underscores = 0;
  let previous = 0;
  let i = 0;
  for (const char of text) {
    if (char === '_') underscores++;
    else if (char === '.') {
      previous = underscores;
      underscores = 0;
      dots++;
    } else if (char !== '-' && /[\s\p{P}$+<=>^`|~]/u.test(char)) break;
    i += char.length;
  }
  // No underscore in the last two parts of the domain.
  if ((previous || underscores) && dots <= 10) return 0;
  return needsDot && !dots ? 0 : i;
}

// Removes trailing punctuation, unbalanced ')' and entities from a link.
function trimLink(link) {
  let end = link.length;
  let extra = (link.match(/\)/g)?.length ?? 0) - (link.match(/\(/g)?.length ?? 0);
  while (end > 0) {
    const char = link[end - 1];
    if (char === ')') {
      if (extra <= 0) break;
      extra--;
      end--;
    } else if (/[?!.,:*_~'"]/.test(char)) end--;
    else if (char === ';') {
      let entity = end - 2;
      while (entity > 0 && /[a-z]/i.test(link[entity])) entity--;
      end = entity < end - 2 && link[entity] === '&' ? entity : end - 1;
    }
    else break;
  }
  return link.slice(0, end);
}

// GitHub shows the text of a link with any other scheme (ftp:, tel:,
// javascript:) without a link, and such an image without its source.
function linkSchemesPlugin(md) {
  const isSafe = md.validateLink; // refuses data: except for images
  md.validateLink = () => true;
  md.core.ruler.after('inline', 'github_link_schemes', (state) => eachInline(state, (inline) => {
    const refused = [];
    inline.children = inline.children.filter((token) => {
      if (token.type === 'link_open') {
        const scheme = schemeOf(token.attrGet('href'));
        refused.push(scheme !== undefined && !LINK_SCHEMES.has(scheme));
        return !refused.at(-1);
      }
      if (token.type === 'link_close') return !refused.pop();
      // Embedded data: images stay visible, which GitHub does not do.
      if (token.type === 'image') {
        const src = token.attrGet('src');
        const allowed = [undefined, 'http', 'https', 'data'].includes(schemeOf(src)) && isSafe(src);
        if (!allowed) token.attrs = token.attrs.filter(([name]) => name !== 'src');
      }
      return true;
    });
  }));
}

// A short "[a]" repeats the whole address and title of its definition, so 100 KB
// of text could stand for hundreds of megabytes. Past the same limit as in cmark
// the references stay text. A reference inside brackets is looked up twice, so
// the limit is doubled.
function referenceLimitPlugin(md) {
  md.core.ruler.after('block', 'cmark_reference_limit', (state) => {
    let left = 2 * Math.max(100_000, state.src.length);
    const { references } = state.env;
    for (const [label, reference] of Object.entries(references ?? {})) {
      const size = reference.href.length + reference.title.length;
      Object.defineProperty(references, label, {
        get: () => {
          if (size > left) return undefined;
          left -= size;
          return reference;
        },
      });
    }
  });
}

function autolinkPlugin(md) {
  const linkTokens = (state, href, text) => {
    const open = new state.Token('link_open', 'a', 1);
    open.attrs = [['href', md.normalizeLink(href)]];
    open.markup = 'linkify';
    open.info = 'auto';
    const close = new state.Token('link_close', 'a', -1);
    close.markup = 'linkify';
    close.info = 'auto';
    return [open, textToken(state, text), close];
  };
  const pushLink = (state, href, text) => {
    if (state.pending) state.pushPending();
    state.tokens.push(...linkTokens(state, href, text));
  };

  // The stock text rule, which also stops before "www.".
  const TEXT_END = /[\n!#$%&*+\-:<=>@[\\\]^_`{}~]|www\./g;
  md.inline.ruler.at('text', (state, silent) => {
    const { src, pos, posMax } = state;
    TEXT_END.lastIndex = pos;
    const end = Math.min(TEXT_END.exec(src)?.index ?? posMax, posMax);
    if (end === pos) return false;
    if (!silent) state.pending += src.slice(pos, end);
    state.pos = end;
    return true;
  });

  md.inline.ruler.after('text', 'github_www', (state, silent) => {
    const { src, pos, posMax } = state;
    if (silent || state.linkLevel || state.openBrackets || !src.startsWith('www.', pos)) return false;
    if (pos > 0 && !/[\s*_~(]/.test(src[pos - 1])) return false;
    const rest = src.slice(pos, posMax);
    if (!domainLength(rest, true)) return false;
    const link = trimLink(rest.match(/^[^\s<]*/)[0]);
    pushLink(state, `http://${link}`, link);
    state.pos += link.length;
    return true;
  });

  md.inline.ruler.at('linkify', (state, silent) => {
    const { src, pos, posMax } = state;
    if (silent || state.linkLevel || state.openBrackets || !src.startsWith('://', pos)) return false;
    const scheme = state.pending.slice(-6).match(/[a-z]+$/i)?.[0] ?? '';
    if (!/^https?$/i.test(scheme)) return false;
    const rest = src.slice(pos + 3, posMax);
    if (!/^[^\p{P}$+<=>^`|~]/u.test(rest) || !domainLength(rest, false)) return false;
    const link = trimLink(`://${rest.match(/^[^\s<]*/)[0]}`);
    state.pending = state.pending.slice(0, -scheme.length);
    pushLink(state, scheme + link, scheme + link);
    state.pos += link.length;
    return true;
  });

  // Inside brackets nothing is linked. Runs last: links, images and footnotes
  // have taken their brackets by then.
  md.inline.ruler.push('github_brackets', (state, silent) => {
    if (silent) return false;
    if (state.src[state.pos] === '[') state.openBrackets = (state.openBrackets ?? 0) + 1;
    else if (state.src[state.pos] === ']') state.openBrackets = Math.max(0, (state.openBrackets ?? 0) - 1);
    return false;
  });

  // E-mail addresses are found in the finished text.
  const splitEmails = (state, text) => {
    const out = [];
    let start = 0;
    let from = 0;
    for (let at = text.indexOf('@'); at >= 0; at = text.indexOf('@', at + 1)) {
      let first = at;
      while (first > from && /[a-zA-Z0-9.+_-]/.test(text[first - 1])) first--;
      if (first === at) {
        from = at + 1;
        continue;
      }
      first -= text.slice(Math.max(from, first - 8), first).match(/(?<![a-zA-Z0-9])(?:mailto|xmpp):$/)?.[0].length ?? 0;
      const user = text.slice(first, at);
      from = at + 1;
      const host = text.slice(at + 1).match(user.startsWith('xmpp:') ? /^(?:[\w/-]|\.(?=[a-zA-Z0-9]))+/ : /^(?:[\w-]|\.(?=[a-zA-Z0-9]))+/)?.[0];
      if (!host?.includes('.') || !/[a-zA-Z]$/.test(host) || text[at + 1 + host.length] === '@') continue;
      const link = `${user}@${host}`;
      if (at - user.length > start) out.push(textToken(state, text.slice(start, at - user.length)));
      out.push(...linkTokens(state, /^(?:mailto|xmpp):/.test(user) ? link : `mailto:${link}`, link));
      start = from = at + 1 + host.length;
    }
    if (start < text.length) out.push(textToken(state, text.slice(start)));
    return out;
  };
  md.core.ruler.push('github_emails', (state) => eachInline(state, (inline) => {
    if (!inline.content.includes('@') && !inline.content.includes('&')) return;
    let links = 0;
    inline.children = inline.children.flatMap((token) => {
      if (token.type === 'link_open' || token.type === 'link_close') links += token.nesting;
      return token.type === 'text' && !links && token.content.includes('@') ? splitEmails(state, token.content) : token;
    });
  }));
}

// ~a~ and ~~a~~ both strike through; the two lengths never pair up.
function strikethroughPlugin(md) {
  md.inline.ruler.at('strikethrough', (state, silent) => {
    if (silent || state.src[state.pos] !== '~') return false;
    const scanned = state.scanDelims(state.pos, true);
    state.push('text', '', 0).content = '~'.repeat(scanned.length);
    if (scanned.length <= 2) {
      state.delimiters.push({
        marker: 0x7e,
        length: scanned.length,
        token: state.tokens.length - 1,
        end: -1,
        open: scanned.can_open,
        close: scanned.can_close,
      });
    }
    state.pos += scanned.length;
    return true;
  });
  const convert = (state, delimiters) => {
    for (const { marker, end, length, token } of delimiters) {
      if (marker !== 0x7e || end < 0 || delimiters[end].length !== length) continue;
      for (const [index, nesting] of [[token, 1], [delimiters[end].token, -1]]) {
        Object.assign(state.tokens[index], { type: nesting > 0 ? 'del_open' : 'del_close', tag: 'del', nesting, content: '' });
      }
    }
  };
  md.inline.ruler2.at('strikethrough', (state) => {
    convert(state, state.delimiters);
    for (const meta of state.tokens_meta) if (meta?.delimiters) convert(state, meta.delimiters);
  });
}

// GitHub never nests <strong> in <strong>.
function strongPlugin(md) {
  md.core.ruler.after('inline', 'github_strong', (state) => eachInline(state, (inline) => {
    let depth = 0;
    inline.children = inline.children.filter((token) => {
      if (token.type === 'strong_open') return depth++ === 0;
      if (token.type === 'strong_close') return --depth === 0;
      return true;
    });
  }));
}

// --- Front matter: GitHub shows YAML front matter as a table ----------------

// Dates and numbers are shown as written.
// Like Ruby's YAML, which GitHub uses: "yes" and "on" are true, "y" is text.
const boolTag = { ...boolYaml11Tag, resolve: (text, ...rest) => boolYaml11Tag.resolve(/^[yn]$/i.test(text) ? '-' : text, ...rest) };
const yamlSchema = FAILSAFE_SCHEMA.withTags([nullYaml11Tag, boolTag, realMapTag]);

// Aliases let a few lines of YAML stand for millions of values, or for a value
// that contains itself. The document is then shown without a table.
const YAML_BUDGET = 2_000_000;
function spend(budget, characters) {
  budget.left -= characters + 20;
  if (budget.left < 0) throw new Error('Front matter is too large');
}

function renderYamlKey(key, budget) {
  // A list as a key could contain itself or stand for millions of values.
  if (typeof key === 'object' && key !== null) throw new Error('Unsupported key');
  spend(budget, String(key).length);
  return escapeHtml(key);
}

// The outer mapping has one row per key; mappings inside it one column per key.
function renderYamlValue(value, budget) {
  spend(budget, typeof value === 'string' ? value.length : 0);
  if (value === null || value === undefined) return '';
  const cells = (values) => `<tr>${values.map((v) => `<td><div dir="auto">${renderYamlValue(v, budget)}</div></td>`).join('')}</tr>`;
  if (Array.isArray(value)) return `<table><tbody>${cells(value)}</tbody></table>`;
  if (value instanceof Map) {
    const head = [...value.keys()].map((k) => `<th>${renderYamlKey(k, budget)}</th>`).join('');
    return `<table><thead><tr>${head}</tr></thead><tbody>${cells([...value.values()])}</tbody></table>`;
  }
  return escapeHtml(value);
}

export function extractFrontMatter(source, env) {
  const match = source.match(/^(---[ \t]*\r?\n[\s\S]*?\r?\n---)[ \t]*(?:\r?\n|$)/);
  if (!match) return { body: source, html: '' };
  // Keep line numbers stable for scroll sync by blanking the block.
  const body = '\n'.repeat(match[0].split('\n').length - 1) + source.slice(match[0].length);
  let data;
  try {
    data = loadYaml(match[1].replace(/^.*\n/, '').replace(/---$/, ''), { schema: yamlSchema, json: true });
  } catch (error) {
    const at = error.mark ? ` at line ${error.mark.line + 2} column ${error.mark.column + 1}` : '';
    const message = `Error in user YAML: ${error.reason ?? error.message}${at}`;
    return { body, html: `<div${trust(env)} class="flash flash-error mb-3" data-line="0">${escapeHtml(message)}</div>\n${codeBlock(match[1], 'yaml', 0, env)}` };
  }
  if (!(data instanceof Map)) return { body: source, html: '' };
  try {
    const budget = { left: YAML_BUDGET };
    const rows = [...data].map(([k, v]) => `<tr><th>${renderYamlKey(k, budget)}</th><td>${renderYamlValue(v, budget)}</td></tr>`).join('');
    return { body, html: `<markdown-accessiblity-table${trust(env)} data-line="0"><table><tbody>${rows}</tbody></table></markdown-accessiblity-table>\n` };
  } catch {
    return { body: source, html: '' };
  }
}

// --- Public API -------------------------------------------------------------

export function createMarkdown() {
  const md = new MarkdownIt({ html: true, linkify: true, typographer: false, breaks: false });
  // GitHub percent-encodes links but leaves domains and shown URLs as written.
  md.normalizeLink = (url) => md.utils.lib.mdurl.encode(url, ";/?:@&=+$,-_.!~*'()#%", false);
  md.normalizeLinkText = (url) => url;
  md.disable(['smartquotes', 'replacements']);
  md.core.ruler.disable('linkify');
  // Order matters: plugins that push core rules run in this order, after the
  // inline text has been joined.
  md.use(outermostPlugin)
    .use(footnotesPlugin)
    .use(rawHtmlPlugin)
    .use(strikethroughPlugin)
    .use(strongPlugin)
    .use(autolinkPlugin)
    .use(linkSchemesPlugin)
    .use(referenceLimitPlugin)
    .use(mathPlugin)
    .use(emojiPlugin)
    .use(taskListsPlugin)
    .use(alertsPlugin)
    .use(headingsPlugin)
    .use(rawHtmlEmojiPlugin)
    .use(codePlugin)
    .use(tablesPlugin)
    .use(videosPlugin)
    .use(sourceMapPlugin);
  return md;
}

let shared;
export function renderMarkdown(source, { nonce } = {}) {
  shared ??= createMarkdown();
  const env = { nonce };
  // GitHub ignores a leading byte order mark.
  const text = source.replace(/^\uFEFF/, '').replace(/\r\n?/g, '\n');
  const { body, html: frontMatter } = extractFrontMatter(text, env);
  return frontMatter + shared.render(body, env);
}
