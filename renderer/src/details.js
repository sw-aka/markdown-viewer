// Which <details> the reader opened or closed, kept while the document changes.
//
// Only the reader's own toggles are remembered, in one record per section. An
// update never asks which element became which: it compares the sections of the
// old and the new markup, hands the records over, and sets the elements at the
// end. A record goes to
//   1. the same content at the same place in the order of the whole text,
//   2. the same content somewhere else, if there is only one (it was moved),
//   3. the only section with the same words of its own: what is inside it was
//      edited, or half of a tag above it takes over its summary for a moment,
//   4. the only similar section between the same neighbours, with the same
//      section around it (it was edited itself).
// What has two candidates gets none: those sections are as the document says.

// An update that compares more than this takes only what is the same by its
// place from the start or the end, or occurs once.
const MAX_CELLS = 1_000_000;
// An edit changes few sections. Not looking further keeps large changes quick.
const MAX_NEAR = 8;
// How many versions with a lost section are kept, for undo, cut and paste, and
// for a "```" or "<!--" that hides everything below until its end is typed.
const MAX_LOST = 8;

// 53 bits of a text (cyrb53).
function hash(text) {
  let a = 0xdeadbeef;
  let b = 0x41c6ce57;
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i);
    a = Math.imul(a ^ code, 2654435761);
    b = Math.imul(b ^ code, 1597334677);
  }
  a = Math.imul(a ^ (a >>> 16), 2246822507) ^ Math.imul(b ^ (b >>> 13), 3266489909);
  b = Math.imul(b ^ (b >>> 16), 2246822507) ^ Math.imul(a ^ (a >>> 13), 3266489909);
  return 4294967296 * (2097151 & b) + (a >>> 0);
}

/**
 * The words and pictures of `root` in their order, as numbers, and its sections.
 * The number of a section stands for everything in it, sections included.
 */
export function readSections(root) {
  const words = [];
  const sections = [];
  const open = [];
  let summary = null;
  const add = (text) => {
    const section = open.at(-1);
    words.push(hash(text));
    if (!section) return;
    section.parts.push(words.at(-1));
    if (summary) section.summary += `${text}\n`;
    else section.body += `${text}\n`;
  };
  const enter = (node) => {
    if (node.nodeType === 3) {
      if (node.data.trim()) add(node.data.trim());
    } else if (node.nodeName === 'IMG') {
      add(`${node.getAttribute('src')} ${node.getAttribute('alt')}`);
    } else if (node.nodeName === 'DETAILS') {
      open.push({
        start: words.length, depth: open.length, parent: open.at(-1) ?? null, group: node.getAttribute('name'),
        isOpen: node.hasAttribute('open'), summary: '', body: '', parts: [], outerSummary: summary, record: null,
      });
      summary = null;
      sections.push(open.at(-1));
      words.push(0);
    } else if (node.nodeName === 'SUMMARY' && node.parentNode.nodeName === 'DETAILS' && !open.at(-1).hasSummary) {
      open.at(-1).hasSummary = true;
      open.at(-1).parts.push('summary');
      summary = node;
    }
  };
  const leave = (node) => {
    if (node === summary) {
      open.at(-1).parts.push('body');
      summary = null;
    } else if (node.nodeName === 'DETAILS') {
      const section = open.pop();
      section.key = hash(`details ${section.parts.join()}`);
      words[section.start] = section.key;
      section.parent?.parts.push(section.key);
      summary = section.outerSummary;
      delete section.parts;
      delete section.outerSummary;
    }
  };
  for (let node = root.firstChild; node;) {
    enter(node);
    if (node.firstChild) {
      node = node.firstChild;
      continue;
    }
    while (node !== root) {
      leave(node);
      if (node.nextSibling) break;
      node = node.parentNode;
    }
    node = node === root ? null : node.nextSibling;
  }
  return { words, sections };
}

/** For each word its place in the other list, or -1. Only what has one possible place gets one. */
export function align(from, to) {
  const places = new Int32Array(from.length).fill(-1);
  const least = Math.min(from.length, to.length);
  let head = 0;
  while (head < least && from[head] === to[head]) head++;
  let tail = 0;
  while (tail < least && from[from.length - 1 - tail] === to[to.length - 1 - tail]) tail++;
  // Words that would fit at both ends belong to neither yet.
  if (from.length !== to.length || head < least) [head, tail] = [Math.min(head, least - tail), Math.min(tail, least - head)].map((n) => Math.max(0, n));
  else tail = 0;
  for (let i = 0; i < head; i++) places[i] = i;
  for (let i = 1; i <= tail; i++) places[from.length - i] = to.length - i;

  const rows = from.length - head - tail;
  const columns = to.length - head - tail;
  if (!rows || !columns || rows * columns > MAX_CELLS) return places;
  // The most words in order that both have, before and from each pair on.
  const width = columns + 1;
  const before = new Uint32Array((rows + 1) * width);
  const after = new Uint32Array((rows + 1) * width);
  const same = (i, j) => from[head + i] === to[head + j];
  for (let i = 1; i <= rows; i++) {
    for (let j = 1; j <= columns; j++) {
      const at = i * width + j;
      before[at] = same(i - 1, j - 1) ? before[at - width - 1] + 1 : Math.max(before[at - width], before[at - 1]);
    }
  }
  for (let i = rows - 1; i >= 0; i--) {
    for (let j = columns - 1; j >= 0; j--) {
      const at = i * width + j;
      after[at] = same(i, j) ? after[at + width + 1] + 1 : Math.max(after[at + width], after[at + 1]);
    }
  }
  const choices = new Uint32Array(columns);
  const found = new Int32Array(rows).fill(-1);
  for (let i = 0; i < rows; i++) {
    let count = 0;
    for (let j = 0; j < columns; j++) {
      if (!same(i, j) || before[i * width + j] + 1 + after[(i + 1) * width + j + 1] !== after[0]) continue;
      count++;
      choices[j]++;
      found[i] = j;
    }
    if (count !== 1) found[i] = -1;
  }
  found.forEach((j, i) => { if (j >= 0 && choices[j] === 1) places[head + i] = head + j; });
  return places;
}

// Whether the longer text is the shorter one with something typed into it, or
// at least half of it is the same.
function isEdited(a, b) {
  const [shorter, longer] = a.length < b.length ? [a, b] : [b, a];
  let start = 0;
  while (start < shorter.length && shorter[start] === longer[start]) start++;
  let end = 0;
  while (end < shorter.length - start && shorter[shorter.length - 1 - end] === longer[longer.length - 1 - end]) end++;
  return shorter.length > 0 && (start + end === shorter.length || start + end >= longer.length / 2);
}

const LIKENESS = [
  (a, b) => a.body !== '' && a.body === b.body && a.summary === b.summary,
  (a, b) => a.body !== '' && a.body === b.body,
  (a, b) => a.summary === b.summary,
  (a, b) => isEdited(a.summary + a.body, b.summary + b.body),
];

// The pairs of which neither side has another candidate.
function onlyPairs(old, candidatesOf) {
  const claims = new Map();
  const pairs = [];
  for (const section of old) {
    const candidates = candidatesOf(section);
    for (const next of candidates) claims.set(next, (claims.get(next) ?? 0) + 1);
    if (candidates.length === 1) pairs.push([section, candidates[0]]);
  }
  return pairs.filter(([, next]) => claims.get(next) === 1);
}

// Adds the pairs of which both sides are the only ones left with their `id`.
function addUnique(pairs, old, next, id) {
  const taken = new Set(pairs.values());
  const byId = new Map();
  for (const section of next) {
    if (!taken.has(section)) byId.set(id(section), [...(byId.get(id(section)) ?? []).slice(0, 1), section]);
  }
  for (const pair of onlyPairs(old.filter((section) => !pairs.has(section)), (section) => byId.get(id(section)) ?? [])) pairs.set(...pair);
}

/** The pairs [old section, new section] with the same content. */
export function matchSame(old, next, places = align(old.words, next.words)) {
  const byStart = new Map(next.sections.map((section) => [section.start, section]));
  const pairs = new Map();
  for (const section of old.sections) {
    const same = byStart.get(places[section.start]);
    if (same) pairs.set(section, same);
  }
  addUnique(pairs, old.sections, next.sections, ({ key }) => key);
  return pairs;
}

/** The pairs [old section, new section] of one update. */
export function matchSections(old, next) {
  const places = align(old.words, next.words);
  const pairs = matchSame(old, next, places);
  const hasWords = (section) => section.summary + section.body !== '';
  addUnique(pairs, old.sections.filter(hasWords), next.sections, (section) => section.summary + section.body);
  // The nearest words before and after each old one that have a place.
  const earlier = new Int32Array(places.length);
  const later = new Int32Array(places.length);
  for (let i = 0, last = -1; i < places.length; i++) {
    earlier[i] = last;
    if (places[i] >= 0) last = places[i];
  }
  for (let i = places.length - 1, last = next.words.length; i >= 0; i--) {
    later[i] = last;
    if (places[i] >= 0) last = places[i];
  }
  const taken = new Set(pairs.values());
  const levels = (sections, isDone) => {
    const byDepth = [];
    for (const section of sections) if (!isDone(section)) (byDepth[section.depth] ??= []).push(section);
    return byDepth;
  };
  const newLevels = levels(next.sections, (section) => taken.has(section));
  // From the outside in: the section around an edited one is known by then.
  levels(old.sections, (section) => pairs.has(section)).forEach((lost, depth) => {
    const added = newLevels[depth] ?? [];
    // The new sections of this depth between the same neighbours.
    const near = new Map(lost.map((section) => {
      let low = 0;
      for (let high = added.length; low < high;) {
        const middle = (low + high) >> 1;
        if (added[middle].start > earlier[section.start]) high = middle;
        else low = middle + 1;
      }
      const list = [];
      while (added[low]?.start < later[section.start] && list.length <= MAX_NEAR) list.push(added[low++]);
      const parent = section.parent && pairs.get(section.parent);
      return [section, list.length > MAX_NEAR ? [] : list.filter((other) => other.parent === parent)];
    }));
    for (const isAlike of LIKENESS) {
      const rest = lost.filter((section) => !pairs.has(section));
      for (const pair of onlyPairs(rest, (section) => near.get(section).filter((other) => !taken.has(other) && isAlike(section, other)))) {
        pairs.set(...pair);
        taken.add(pair[1]);
      }
    }
  });
  return pairs;
}

/** Keeps what the reader opened and closed. `list` gives the sections on the page. */
export function createSections(list) {
  // The newest markup. A section that the reader opened or closed has a record
  // { isOpen }; the others have none, or one without a state.
  let current = { words: [], sections: [] };
  // Older versions with a section that is gone now, newest first.
  let lost = [];
  // The state of each element that is known to be nobody's new choice.
  let known = new WeakMap();

  // Whatever differs from what was set here was done by the reader: with a
  // click, a link to a heading inside, or by opening another one of its group.
  function noteChoices(el) {
    if (el && known.get(el) === el.open) return;
    const elements = list();
    if (elements.length !== current.sections.length) return;
    elements.forEach((section, i) => {
      if (known.has(section) && known.get(section) !== section.open) current.sections[i].record = { isOpen: section.open };
      known.set(section, section.open);
    });
  }

  function handOver(next) {
    if (!lost.length && !current.sections.some(({ record }) => record)) return;
    const pairs = matchSections(current, next);
    for (const [old, section] of pairs) section.record = old.record;
    const wasLost = current.sections.some((section) => section.record?.isOpen !== undefined && !pairs.has(section));
    // A new section can be a lost one again. So can one that came as another was
    // lost: perhaps there were two candidates.
    const matched = new Set(pairs.values());
    if (wasLost) {
      for (const section of next.sections) if (!matched.has(section)) section.record = { isUnsure: true };
      lost = [current, ...lost].slice(0, MAX_LOST);
    }
    const isLive = new Set(next.sections.map((section) => section.record));
    const isLost = ({ record }) => record?.isOpen !== undefined && !isLive.has(record);
    const isFree = (section) => section.record?.isUnsure || !matched.has(section);
    lost = lost.filter((version) => {
      const keys = new Set(version.sections.filter(isLost).map((section) => section.key));
      if (next.sections.some((section) => keys.has(section.key) && isFree(section))) {
        for (const [old, section] of matchSame(version, next)) {
          if (!isLost(old) || !isFree(section)) continue;
          section.record = old.record;
          matched.add(section);
          isLive.add(old.record);
        }
      }
      return version.sections.some(isLost);
    });
  }

  return {
    /** Asked after every toggle, so that opening and closing again counts too. */
    noteChoices,
    /**
     * Compares the sections of `root`, the new markup, with those of the page.
     * Returns a function that sets the elements once they are on the page. With
     * `isOther`, it is another document.
     */
    change(root, isOther) {
      const next = readSections(root);
      if (isOther) {
        lost = [];
        known = new WeakMap();
      } else {
        noteChoices();
        handOver(next);
      }
      current = next;
      return () => {
        const elements = list();
        if (elements.length !== next.sections.length) return;
        const isChosen = ({ record }) => record?.isOpen !== undefined;
        // Of those with the same name only one can be open: the reader's.
        const shown = new Map();
        for (const wants of [(section) => isChosen(section) && section.record.isOpen, (section) => !isChosen(section) && section.isOpen]) {
          for (const section of next.sections) if (section.group && wants(section) && !shown.has(section.group)) shown.set(section.group, section);
        }
        const states = next.sections.map((section) => (isChosen(section) ? section.record.isOpen : section.isOpen)
          && (!section.group || shown.get(section.group) === section));
        for (const state of [false, true]) {
          elements.forEach((el, i) => { if (states[i] === state && el.open !== state) el.open = state; });
        }
        for (const el of elements) known.set(el, el.open);
      };
    },
  };
}
