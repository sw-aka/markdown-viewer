// Browser entry point loaded by the app's WKWebView (mdv://app/index.html).
// Swift calls window.mdv.render(markdown, options) and window.mdv.scrollToLine(line);
// the page reports back through window.webkit.messageHandlers.mdv.

import DOMPurify from 'dompurify';
import morphdom from 'morphdom';
import { renderMarkdown } from './markdown.js';
import { createSanitizer } from './sanitize.js';
import { addMermaidControls } from './enrich/mermaid-controls.js';
import { SECURE_KEYS, checkDiagram, checkFormula, checkSize, limitMathJax, needsPlainLook, renewFormulaBudget } from './limits.js';
import { isEditOf, TEX_ERROR } from './edits.js';
import { createSections } from './details.js';
import { loadVideo, videoURL } from './video.js';
import { scalePage, settleForPaper } from './paper.js';

const sanitize = createSanitizer(DOMPurify);
const article = document.getElementById('content');
const darkQuery = window.matchMedia('(prefers-color-scheme: dark)');

function post(message) {
  window.webkit?.messageHandlers?.mdv?.postMessage(message);
}

// --- Lazy loading of the large libraries ------------------------------------

const scripts = new Map();
function loadScript(src) {
  if (!scripts.has(src)) {
    scripts.set(src, new Promise((resolve, reject) => {
      const el = document.createElement('script');
      el.src = src;
      el.onload = resolve;
      el.onerror = () => {
        scripts.delete(src); // The next render tries again.
        el.remove();
        reject(new Error(`Failed to load ${src}`));
      };
      document.head.appendChild(el);
    }));
  }
  return scripts.get(src);
}

async function loadMathJax() {
  if (!window.MathJax?.tex2svgPromise) {
    window.MathJax = {
      // A formula is drawn again after each edit, with the label it already has.
      tex: { packages: { '[+]': ['ams', 'newcommand', 'noerrors', 'noundefined'] }, ignoreDuplicateLabels: true },
      svg: { fontCache: 'local' },
      startup: {
        typeset: false,
        ready() {
          // Drop the 'html' extension (\href, \class, \style, \cssId, \data),
          // which would put document-controlled links, classes and ids into the
          // page, and 'require'/'autoload' so \require{html} cannot bring it back.
          // The full build has every other extension preloaded.
          // 'action' (\mathtip, \texttip, \toggle) shows tooltips outside the
          // formula's box.
          const blocked = new Set(['html', 'require', 'autoload', 'action']);
          const tex = window.MathJax.config.tex;
          tex.packages = (Array.isArray(tex.packages) ? tex.packages : []).filter((name) => !blocked.has(name));
          window.MathJax.startup.defaultReady();
          limitMathJax(window.MathJax);
        },
      },
    };
    await loadScript('vendor/mathjax/tex-svg-full.js');
    await window.MathJax.startup.promise;
    // tex2svg output relies on MathJax's stylesheet (it hides the assistive
    // MathML copy and sizes the SVGs).
    document.head.appendChild(window.MathJax.svgStylesheet());
  }
  return window.MathJax;
}

let mermaidTheme = null;
// With `isPlain` a diagram cannot choose the hand-drawn look.
function setUpMermaid(isPlain = false) {
  window.mermaid.initialize({
    startOnLoad: false, theme: mermaidTheme, securityLevel: 'strict', suppressErrorRendering: true,
    // Only then: Mermaid's own default draws in other sizes.
    ...(isPlain ? { look: 'classic', secure: [...SECURE_KEYS, 'look'] } : { secure: SECURE_KEYS }),
  });
}
async function loadMermaid() {
  if (!scripts.has('vendor/mermaid.min.js')) limitDecoding();
  await loadScript('vendor/mermaid.min.js');
  const theme = darkQuery.matches ? 'dark' : 'default';
  if (theme !== mermaidTheme) {
    mermaidTheme = theme;
    setUpMermaid();
  }
  return window.mermaid;
}

// --- Enrichment of rendered blocks ----------------------------------------------

function errorBox(title, message, note) {
  const box = document.createElement('div');
  box.className = 'flash flash-error mdv-error';
  const strong = document.createElement('strong');
  strong.textContent = title;
  const pre = document.createElement('pre');
  pre.textContent = message;
  box.append(strong, pre);
  if (note) {
    const p = document.createElement('p');
    p.textContent = note;
    box.append(p);
  }
  return box;
}

// Map and STL viewers hold WebGL contexts / Leaflet maps; dispose them when
// their block is re-rendered or removed (WebKit caps live GL contexts).
const disposers = new Map();

function disposeViewer(el) {
  disposers.get(el)?.();
  disposers.delete(el);
}

function disposeDetachedViewers() {
  for (const el of [...disposers.keys()]) {
    if (!el.isConnected) disposeViewer(el);
  }
}

// Classes the page's scripts act on; see sanitize.js.
const HOOK_CLASSES = ['mdv-enrich', 'mdv-enrich-source', 'mdv-math', 'mdv-math-display', 'mdv-copy', 'mdv-video', 'mdv-video-load'];

// Output from Mermaid and MathJax is inserted without DOMPurify. Diagram labels
// and class names come from the document, so strip anything that would make
// the page's own scripts act on it.
function scrubEmbedded(root) {
  for (const n of root.querySelectorAll('[class]')) {
    for (const name of HOOK_CLASSES) n.classList?.remove(name);
  }
  for (const n of root.querySelectorAll('[name]')) n.removeAttribute('name');
}

// Content rendered by Mermaid, MathJax, Leaflet or three.js never contains
// blocks for the page to process.
const EMBEDDED = '.mdv-mermaid-diagram, mjx-container, .mdv-map, .mdv-stl';
const isEmbedded = (el) => el.parentElement?.closest(EMBEDDED) != null;

// True on the page the app prints. Maps and 3D models are still pictures there.
let isPaper = false;
// Its time is up: it is printed as it is, without what is still being drawn.
let isStopped = false;

// What a block needs besides its markup. None of it is kept in the page, where
// a document could set the same attributes.
//   sources   the text of a diagram, map or model once its markup is replaced
//   pictures  the text that the block's picture, or its error, was made from:
//             older than the block's own text while that cannot be drawn
//   jobs      the newest drawing job; the result of any other is dropped
const sources = new WeakMap();
const pictures = new WeakMap();
const jobs = new WeakMap();

// `data-stale` marks a picture of an older text, for app.css only.
const hookOf = (el) => ['mdv-enrich', 'mdv-math'].find((name) => el.classList.contains(name));
const kindOf = (el) => (hookOf(el) === 'mdv-math' ? `math ${el.dataset.display}` : el.dataset.kind);
const sourceOf = (el) => (hookOf(el) === 'mdv-math'
  ? el.dataset.tex ?? el.textContent
  : sources.get(el) ?? el.querySelector(':scope > .mdv-enrich-source')?.textContent ?? '');

// While someone types, an error waits for a pause of this length: most
// diagrams and formulas are broken until their last character is there.
const ERROR_DELAY = 1000;
let isTyping = false;

// Returns isCurrent(), which turns false when the block changed or went away
// while a library was loading or drawing. Nothing is shown then.
function startJob(el) {
  const job = {};
  jobs.set(el, job);
  el.dataset.rendered = 'pending';
  return () => !isStopped && el.isConnected && jobs.get(el) === job;
}

function afterPause(pause, isCurrent, action) {
  if (!pause) {
    action();
    return;
  }
  setTimeout(() => {
    if (!isCurrent()) return;
    action();
    markScrollableSoon();
  }, pause);
}

// Asked right before drawing, because loading a library or waiting for a turn
// takes time: whether the block still wants a picture and the page has a width
// for it. Without one, the block waits again; see enrich().
function isReady(el, isCurrent) {
  if (!isCurrent()) return false;
  if (hasWidth()) return true;
  jobs.delete(el);
  delete el.dataset.rendered;
  return false;
}

// The block is about to get other content: nothing of the old one stays.
function forget(el) {
  disposeViewer(el);
  for (const map of [sources, pictures, jobs]) map.delete(el);
}

// The block's text was edited. Its picture stays until the new one is drawn.
function takeSource(el, next) {
  const source = sourceOf(next);
  if (hookOf(el) === 'mdv-math') el.dataset.tex = source;
  else sources.set(el, source);
  jobs.delete(el);
  delete el.dataset.rendered;
  if (!pictures.get(el).isError) el.dataset.stale = '';
}

// Lets draw() replace what the block shows. The old picture is released only
// then, and comes back when drawing fails halfway.
function showPicture(el, source, draw) {
  const old = [...el.childNodes];
  let dispose;
  try {
    dispose = draw();
  } catch (error) {
    el.replaceChildren(...old);
    throw error;
  }
  disposeViewer(el);
  if (typeof dispose === 'function') disposers.set(el, dispose);
  pictures.set(el, { source });
  delete el.dataset.stale;
  el.dataset.rendered = 'true';
}

const ERROR_TITLES = {
  mermaid: 'Unable to render Mermaid diagram',
  geojson: 'Unable to render GeoJSON',
  topojson: 'Unable to render TopoJSON',
  stl: 'Unable to render STL',
};

function showError(el, source, error) {
  const picture = pictures.get(el);
  const isKept = picture && !picture.isError;
  const box = errorBox(ERROR_TITLES[el.dataset.kind], String(error?.message ?? error),
    isKept && 'The picture above shows an earlier version.');
  if (isKept) {
    el.querySelector(':scope > .mdv-error')?.remove();
    el.append(box);
  } else {
    el.replaceChildren(box);
    pictures.set(el, { source, isError: true });
  }
  el.dataset.rendered = 'error';
  suppressScrollReportUntil = Date.now() + 300;
}

let mermaidCounter = 0;
let mermaidQueue = Promise.resolve();

// Mermaid waits for the images of a diagram, so one that never answers would
// hold up every later diagram. After this time it counts as failed, also in
// other diagrams. An image in a label is still shown if it arrives later.
const IMAGE_WAIT = 10_000;
const lateImages = new Set();
function limitImages(id) {
  const end = Date.now() + IMAGE_WAIT;
  let timer = 0;
  const check = () => {
    for (const img of document.querySelectorAll(`[id="${id}"] img`)) {
      if (img.complete) continue;
      if (Date.now() >= end) lateImages.add(img.src);
      if (lateImages.has(img.src)) img.dispatchEvent(new window.Event('error'));
    }
    next();
  };
  // Few timers: WebKit slows them down more and more in a covered window.
  const next = () => { timer = setTimeout(check, lateImages.size ? 200 : Math.max(200, end - Date.now())); };
  next();
  return () => clearTimeout(timer);
}

// The same for the image of an image node, which is not in the page yet.
function limitDecoding() {
  const { prototype } = window.HTMLImageElement;
  const { decode } = prototype;
  prototype.decode = function () {
    const { src } = this;
    return Promise.race([decode.call(this), new Promise((_resolve, reject) => {
      setTimeout(() => {
        if (!this.complete) lateImages.add(src);
        reject(new Error(`An image did not load: ${src}`));
      }, lateImages.has(src) ? 0 : IMAGE_WAIT);
    })]);
  };
}

async function drawMermaid(el, source, isCurrent) {
  checkDiagram(source);
  const mermaid = await loadMermaid();
  if (!isReady(el, isCurrent)) return null;
  if (needsPlainLook(source)) {
    checkSize(await runMermaid(mermaid, source, true));
    if (!isReady(el, isCurrent)) return null;
  }
  return runMermaid(mermaid, source);
}

// One after the other, because the settings are for all diagrams.
let lastDiagram = Promise.resolve();
function runMermaid(mermaid, source, isPlain = false) {
  const run = lastDiagram.then(async () => {
    if (!isPlain) return renderMermaid(mermaid, source);
    setUpMermaid(true);
    try {
      return await renderMermaid(mermaid, source);
    } finally {
      setUpMermaid();
    }
  });
  lastDiagram = run.catch(() => {});
  return run;
}

async function renderMermaid(mermaid, source) {
  const id = `mdv-mermaid-${++mermaidCounter}`;
  const stop = limitImages(`d${id}`);
  try {
    // bindFunctions is not called: in strict mode it only wires up tooltips,
    // which Mermaid inserts into <body> with document-controlled markup.
    return (await mermaid.render(id, source)).svg;
  } finally {
    stop();
    // What Mermaid leaves in <body> after an error. Only this diagram's: the
    // next one is drawn in an element of the same kind.
    document.querySelectorAll(`body > [id="d${id}"], body > .mermaidTooltip`).forEach((n) => n.remove());
  }
}

const renderers = {
  async mermaid(el, source, isCurrent) {
    // One at a time, so that outdated diagrams still waiting are never drawn.
    const turn = mermaidQueue.then(() => (isCurrent() ? drawMermaid(el, source, isCurrent) : null));
    mermaidQueue = turn.catch(() => {});
    const svg = await turn;
    if (svg === null || !isReady(el, isCurrent)) return;
    const wrapper = document.createElement('div');
    wrapper.className = 'mdv-mermaid-diagram';
    wrapper.innerHTML = svg;
    scrubEmbedded(wrapper);
    showPicture(el, source, () => {
      el.replaceChildren(wrapper);
      return addMermaidControls(el, wrapper);
    });
  },
  geojson: (el, source, isCurrent) => renderers.map(el, source, isCurrent, 'geojson'),
  topojson: (el, source, isCurrent) => renderers.map(el, source, isCurrent, 'topojson'),
  async map(el, source, isCurrent, format) {
    await loadScript('vendor/map.js');
    if (isReady(el, isCurrent)) showPicture(el, source, () => window.mdvMap.renderMap(el, source, format, darkQuery.matches, isPaper));
  },
  async stl(el, source, isCurrent) {
    await loadScript('vendor/stl.js');
    if (isReady(el, isCurrent)) showPicture(el, source, () => window.mdvSTL.renderSTL(el, source, darkQuery.matches, isPaper));
  },
};

async function enrichBlock(el) {
  const source = sourceOf(el);
  sources.set(el, source);
  const isCurrent = startJob(el);
  const pause = isTyping ? ERROR_DELAY : 0;
  try {
    await renderers[el.dataset.kind](el, source, isCurrent);
  } catch (error) {
    if (isReady(el, isCurrent)) afterPause(pause, isCurrent, () => showError(el, source, error));
  }
}

async function typesetMath(el) {
  const tex = sourceOf(el);
  el.dataset.tex = tex;
  const isCurrent = startJob(el);
  const pause = isTyping ? ERROR_DELAY : 0;
  const show = (content, state) => {
    el.replaceChildren(content);
    delete el.dataset.stale;
    el.dataset.rendered = state;
  };
  try {
    checkFormula(tex);
    const MathJax = await loadMathJax();
    if (!isCurrent()) return;
    const node = await MathJax.tex2svgPromise(tex, { display: el.dataset.display === 'true' });
    if (!isCurrent()) return;
    const isBroken = node.querySelector(TEX_ERROR) !== null;
    // Defense in depth: math output never needs links, ids or classes from TeX.
    // TeX can set links, ids, classes and styles (\mmlToken, \bbox); MathJax's
    // own output needs none of them below the root <svg>, except glyph
    // references (<use xlink:href="#MJX-...">) and the ids they point to.
    const svgRoot = node.querySelector('svg');
    for (const n of node.querySelectorAll('*')) {
      if (n === svgRoot) continue;
      n.removeAttribute('href');
      n.removeAttribute('style');
      n.removeAttribute('class');
      if (n.id && !(n.tagName.toLowerCase() === 'path' && n.closest('defs'))) n.removeAttribute('id');
    }
    scrubEmbedded(node);
    // MathJax's own menu is not wanted, so a formula is not a stop for Tab.
    for (const n of [node, ...node.querySelectorAll('[tabindex]')]) n.removeAttribute('tabindex');
    if (isBroken) {
      afterPause(pause, isCurrent, () => {
        show(node, 'true');
        pictures.set(el, { source: tex, isError: true });
      });
    } else {
      show(node, 'true');
      pictures.set(el, { source: tex });
    }
  } catch {
    if (!isCurrent()) return;
    show(tex, 'error');
    pictures.delete(el);
  }
}

// Lets the page paint and handle input. Unlike a timer, this is not slowed
// down while the window is covered.
function nextTask() {
  return new Promise((resolve) => {
    const { port1, port2 } = new MessageChannel();
    port1.onmessage = () => {
      port1.close();
      resolve();
    };
    port2.postMessage(null);
  });
}

let enrichRun = 0;
const pendingBlocks = new Set();

// Charts and maps take the width of the page, so they wait while it has none
// and until it has stopped changing.
const WAITING = '.mdv-enrich:not([data-rendered])';
let widthTimer = 0;
// Paper always has its width, and nothing that comes later would be printed.
const hasWidth = () => isPaper || (!widthTimer && !isCollapsed());
window.addEventListener('resize', () => {
  clearTimeout(widthTimer);
  widthTimer = setTimeout(() => {
    widthTimer = 0;
    if (article.querySelector(WAITING)) enrich();
  }, 150);
});

async function enrich() {
  const run = ++enrichRun;
  for (const el of hasWidth() ? article.querySelectorAll(WAITING) : []) {
    if (isEmbedded(el)) continue;
    const job = enrichBlock(el).finally(() => pendingBlocks.delete(job));
    pendingBlocks.add(job);
  }
  // Formulas take about a millisecond each. A newer run stops this one and
  // continues with whatever is left.
  let pause = performance.now() + 12;
  for (const el of article.querySelectorAll('.mdv-math:not([data-rendered])')) {
    if (isEmbedded(el)) continue;
    const job = typesetMath(el).finally(() => pendingBlocks.delete(job));
    pendingBlocks.add(job);
    await job;
    if (performance.now() > pause) {
      await nextTask();
      pause = performance.now() + 12;
    }
    if (run !== enrichRun) return;
  }
  await Promise.all(pendingBlocks);
  if (run !== enrichRun) return;
  // The timer continues with what waits for the width.
  if (widthTimer && article.querySelector(WAITING)) return;
  suppressScrollReportUntil = Date.now() + 300;
  markScrollable();
  showTarget(targetLink);
  post({ type: 'rendered' });
}

// --- Updating the page --------------------------------------------------------

// New markup is parsed in a document without a window: images in it do not
// load until they are put on the page, so unchanged ones never load again.
const inert = document.implementation.createHTMLDocument('');
function parse(html) {
  const root = inert.createElement('article');
  root.innerHTML = html;
  return root;
}

const DRAWN = '.mdv-enrich, .mdv-math';
const MEDIA = 'img, picture, video, audio';
const LINE = /(<[a-z][^<>]*?) data-line="\d+"/g;
const markupOf = (node) => (node.nodeType === Node.ELEMENT_NODE ? node.outerHTML : `${node.nodeType}${node.nodeValue}`);

// The markup of the article's child nodes before diagrams and formulas were
// drawn into them.
let shown = [];

// Identifies diagrams and formulas by their source, so that they are moved
// rather than drawn again, and other elements by their id. Equal ones are
// numbered: raw HTML can repeat an id, and morphdom would leave both behind.
// Returns the diagrams and formulas.
const KEYED = `${DRAWN}, .mdv-video, [id]`;
const isVideo = (el) => el.classList.contains('mdv-video');
const nameOf = (el) => (isVideo(el) ? `video ${videoURL(el)}` : `${el.nodeName} ${el.id}`);
let blockKeys = new WeakMap();
function setBlockKeys(nodes, keyed) {
  const seen = new Map();
  const hooks = [];
  for (const node of nodes) {
    if (node.nodeType !== Node.ELEMENT_NODE) continue;
    for (const el of [...(node.matches(keyed) ? [node] : []), ...node.querySelectorAll(keyed)]) {
      if (isEmbedded(el)) continue;
      if (hookOf(el)) hooks.push(el);
      const source = hookOf(el) ? `${kindOf(el)} ${sourceOf(el)}` : nameOf(el);
      const count = seen.get(source) ?? 0;
      seen.set(source, count + 1);
      blockKeys.set(el, `${count} ${source}`);
    }
  }
  return hooks;
}

// Whether the picture (or error) in `el` can stay while `next` is drawn.
const isEdited = (el, next) => isTyping && pictures.has(el) && el.nodeName === next.nodeName && kindOf(el) === kindOf(next)
  && isEditOf(pictures.get(el).source, sourceOf(next));

// Gives an edited diagram or formula the key of its earlier version.
function matchEdited(oldHooks, newHooks) {
  const keysOf = (hooks) => new Set(hooks.map((el) => blockKeys.get(el)));
  const oldKeys = keysOf(oldHooks);
  const newKeys = keysOf(newHooks);
  let gone = oldHooks.filter((el) => pictures.has(el) && !newKeys.has(blockKeys.get(el)));
  let added = newHooks.filter((el) => !oldKeys.has(blockKeys.get(el)));
  // First the blocks that a picture was made for: a fence without its end takes
  // over the diagram below it, which is there again once the end is typed.
  const exact = new Map(gone.map((el) => [`${kindOf(el)} ${pictures.get(el).source}`, el]));
  const taken = new Set();
  added = added.filter((el) => {
    const old = exact.get(`${kindOf(el)} ${sourceOf(el)}`);
    if (!old || !isEdited(old, el)) return true;
    blockKeys.set(el, blockKeys.get(old));
    exact.delete(`${kindOf(el)} ${sourceOf(el)}`);
    taken.add(old);
    return false;
  });
  gone = gone.filter((el) => !taken.has(el));
  for (const el of added) {
    if (!gone.length) return;
    // An edit changes few blocks. Not looking further keeps large changes quick.
    const at = gone.slice(0, 8).findIndex((old) => isEdited(old, el));
    if (at < 0) continue;
    blockKeys.set(el, blockKeys.get(gone[at]));
    gone.splice(0, at + 1);
  }
}

// One edit can change blocks far apart: a new footnote also changes the end of
// the document. The equal blocks between them are matched by their markup.
function matchUnchanged(oldNodes, oldMarkup, newNodes, newMarkup) {
  const byMarkup = (nodes, markup) => {
    const seen = new Map();
    const found = new Map();
    nodes.forEach((node, i) => {
      if (node.nodeType !== Node.ELEMENT_NODE || blockKeys.has(node)) return;
      const text = markup[i].replace(LINE, '$1 data-line');
      const count = seen.get(text) ?? 0;
      seen.set(text, count + 1);
      found.set(`${count} ${text}`, node);
    });
    return found;
  };
  const old = byMarkup(oldNodes, oldMarkup);
  for (const [key, node] of byMarkup(newNodes, newMarkup)) {
    if (!old.has(key)) continue;
    blockKeys.set(node, key);
    blockKeys.set(old.get(key), key);
  }
}

// The <details> and whether the reader has opened or closed them.
const sections = createSections(() => [...article.querySelectorAll('details')].filter((el) => !isEmbedded(el)));
article.addEventListener('toggle', (event) => sections.noteChoices(event.target), true);

// Brings a parsed node into the page's document. Media elements are copied:
// that makes them choose their source for this window.
function adopt(node) {
  if (node.nodeType !== Node.ELEMENT_NODE || !(node.matches(MEDIA) || node.querySelector(MEDIA))) return document.adoptNode(node);
  const copy = document.importNode(node, true);
  const copies = copy.querySelectorAll(KEYED);
  node.querySelectorAll(KEYED).forEach((el, i) => blockKeys.set(copies[i], blockKeys.get(el)));
  return copy;
}

const morphOptions = {
  childrenOnly: false,
  getNodeKey: (node) => blockKeys.get(node),
  onBeforeNodeAdded: adopt,
  onBeforeElUpdated(fromEl, toEl) {
    // Diagrams and formulas keep what they show if their source is unchanged,
    // or edited. Both elements need the class: a document can set data
    // attributes, but not these classes.
    const hook = hookOf(fromEl);
    if (hook) {
      const isSame = hook === hookOf(toEl) && kindOf(fromEl) === kindOf(toEl) && sourceOf(fromEl) === sourceOf(toEl);
      if (isSame || (hook === hookOf(toEl) && isEdited(fromEl, toEl))) {
        if (!isSame) takeSource(fromEl, toEl);
        for (const name of ['line', 'key']) if (toEl.dataset[name]) fromEl.dataset[name] = toEl.dataset[name];
        return false;
      }
      forget(fromEl);
    }
    // A player goes on while other text changes.
    if (isVideo(fromEl) && isVideo(toEl) && videoURL(fromEl) === videoURL(toEl)) {
      fromEl.dataset.line = toEl.dataset.line;
      return false;
    }
    // render() sets it afterwards.
    if (fromEl.nodeName === 'DETAILS') toEl.open = fromEl.open;
    // Quick for the many unchanged rows of a long table or list.
    return !((fromEl.nodeName === 'TR' || fromEl.nodeName === 'LI') && !fromEl.querySelector(KEYED) && fromEl.isEqualNode(toEl));
  },
};

// Gives an unchanged block the line numbers of its new markup.
function copyLines(fromNode, toNode) {
  const lined = (node) => [...(node.matches('[data-line]') ? [node] : []), ...node.querySelectorAll('[data-line]')];
  const from = lined(fromNode).filter((el) => !isEmbedded(el));
  const to = lined(toNode);
  if (from.length !== to.length) return false;
  from.forEach((el, i) => el.setAttribute('data-line', to[i].getAttribute('data-line')));
  return true;
}

// Typing changes one or two of the document's blocks. Everything before and
// after them stays as it is; only the blocks between are compared in detail.
function update(next, keyed = KEYED) {
  let newNodes = [...next.childNodes];
  let oldNodes = [...article.childNodes];
  const markup = newNodes.map(markupOf);
  const previous = shown.length === oldNodes.length ? shown : [];
  // Set again at the end: after an error the next update compares everything.
  shown = [];

  const most = Math.min(previous.length, markup.length);
  let start = 0;
  while (start < most && previous[start] === markup[start]) start++;
  let oldEnd = oldNodes.length;
  let newEnd = newNodes.length;
  while (oldEnd > start && newEnd > start && previous.length) {
    const before = previous[oldEnd - 1];
    const after = markup[newEnd - 1];
    if (before !== after) {
      if (before.replace(LINE, '$1 data-line') !== after.replace(LINE, '$1 data-line')) break;
      if (!copyLines(oldNodes[oldEnd - 1], newNodes[newEnd - 1])) break;
    }
    oldEnd--;
    newEnd--;
  }
  const following = oldNodes[oldEnd] ?? null;
  oldNodes = oldNodes.slice(start, oldEnd);
  newNodes = newNodes.slice(start, newEnd);

  blockKeys = new WeakMap();
  if (!oldNodes.length) {
    const added = document.createDocumentFragment();
    for (const node of newNodes) added.appendChild(adopt(node));
    article.insertBefore(added, following);
    shown = markup;
    return;
  }
  matchEdited(setBlockKeys(oldNodes, keyed), setBlockKeys(newNodes, keyed));
  if (previous.length) matchUnchanged(oldNodes, previous.slice(start, oldEnd), newNodes, markup.slice(start, newEnd));
  const isPair = (node, next) => node.nodeName === next.nodeName && blockKeys.get(node) === blockKeys.get(next);
  if (oldNodes.length === newNodes.length && oldNodes.every((node, i) => isPair(node, newNodes[i]))) {
    oldNodes.forEach((node, i) => morphdom(node, newNodes[i], morphOptions));
    shown = markup;
    return;
  }
  // Blocks were added or removed: compare just the changed part, aside.
  const from = article.cloneNode(false);
  const to = inert.createElement('article');
  for (const node of oldNodes) from.appendChild(node);
  for (const node of newNodes) to.appendChild(node);
  try {
    morphdom(from, to, { ...morphOptions, childrenOnly: true });
  } finally {
    while (from.firstChild) article.insertBefore(from.firstChild, following);
  }
  shown = markup;
}

// --- Rendering -------------------------------------------------------------

let suppressScrollReportUntil = 0;
let lastOptions = {};
let lastMarkdown = '';

// `showsEnd`: the writer is at the end of the text and sees it, so the page shows
// its end as well.
function render(markdown, { showsEnd = followsEnd, ...options } = {}) {
  renewFormulaBudget();
  isTyping = lastMarkdown !== '' && options.baseURL === lastOptions.baseURL;
  lastMarkdown = markdown;
  lastOptions = options;
  lineCount = markdown.split(/\r\n?|\n/).length;
  const nonce = crypto.getRandomValues(new Uint32Array(4)).join('-');
  // How the app keeps bytes that are no text (TextFormat.swift).
  const readable = markdown.replace(/[\u{10FE80}-\u{10FEFF}]/gu, '\uFFFD');
  const { baseURL, rootURL, versions } = options;
  const html = sanitize(renderMarkdown(readable, { nonce }), { baseURL, rootURL, versions, nonce });
  // Height changes from re-rendering are not user scrolls.
  suppressScrollReportUntil = Date.now() + 300;
  lineIndex = null;
  const next = parse(html);
  const setSections = sections.change(next, !isTyping);
  try {
    update(next);
  } catch {
    // morphdom fails when an element with an id moves into the one before it.
    try {
      update(parse(html), `${DRAWN}, .mdv-video`);
    } catch (error) {
      // Better drawn again as a whole than half of it old.
      console.error(error);
      article.innerHTML = html;
    }
  }
  setSections();
  document.body.classList.toggle('mdv-empty', markdown.trim() === '');
  disposeDetachedViewers();
  followsEnd = showsEnd;
  if (followsEnd) scrollToEnd();
  showTarget(targetLink);
  return enrich();
}

// Wide code, tables and formulas scroll sideways. Without a focus stop only a
// mouse or trackpad could reach what is cut off.
function markScrollable() {
  const blocks = [...article.querySelectorAll('pre, table, .mdv-math-display')].filter((el) => !isEmbedded(el));
  const wide = blocks.map((el) => el.scrollWidth > el.clientWidth + 1);
  blocks.forEach((el, i) => {
    if (wide[i]) el.tabIndex = 0;
    else if (el.getAttribute('tabindex') === '0') el.removeAttribute('tabindex');
  });
}

let markFrame = 0;
function markScrollableSoon() {
  cancelAnimationFrame(markFrame);
  markFrame = requestAnimationFrame(markScrollable);
}
window.addEventListener('resize', markScrollableSoon);

/**
 * Renders the document for printing, on a page that shows nothing else. Answers
 * whether everything, pictures too, was ready within `limit` milliseconds.
 * `pageWidth` and `pageHeight` are the space for one page, in CSS pixels at `scale`.
 */
async function renderForPaper(markdown, { limit, pageWidth, pageHeight, scale = 1, ...options }) {
  isPaper = true;
  document.documentElement.style.setProperty('--mdv-page-height', `${pageHeight}px`);
  const isDone = await settleForPaper(article, () => render(markdown, options), limit, isEmbedded,
    () => scalePage(document.documentElement, pageWidth, scale));
  if (!isDone) {
    isStopped = true;
    // Mermaid draws in an element of its own beside the article.
    document.body.classList.add('mdv-stopped');
  }
  return isDone;
}

// Re-render diagrams when the system appearance changes.
darkQuery.addEventListener('change', () => {
  // Paper is light, and nothing may change while it prints.
  if (isPaper) return;
  // The old pictures stay until the new ones are drawn.
  for (const el of article.querySelectorAll('.mdv-enrich[data-rendered]')) delete el.dataset.rendered;
  isTyping = false;
  suppressScrollReportUntil = Date.now() + 300;
  enrich();
});

// --- Scroll sync -------------------------------------------------------------

// The blocks with a source line in document order, collected once per render.
// `highest[i]` is the highest line up to block i: footnotes come last but keep
// their earlier lines, and a binary search needs increasing numbers.
let lineIndex = null;

function lineBlocks() {
  if (!lineIndex) {
    const elements = [...article.querySelectorAll('[data-line]')].filter((el) => Number.isFinite(Number(el.dataset.line)));
    let line = -Infinity;
    lineIndex = { elements, highest: elements.map((el) => (line = Math.max(line, Number(el.dataset.line)))) };
  }
  return lineIndex;
}

const isShown = (el) => el.offsetParent !== null;

// First index in [0, count) for which test() is true, or count.
function firstIndex(count, test) {
  let low = 0;
  let high = count;
  while (low < high) {
    const middle = (low + high) >> 1;
    if (test(middle)) high = middle;
    else low = middle + 1;
  }
  return low;
}

function shownFrom(index, step) {
  const { elements } = lineBlocks();
  let i = index;
  while (elements[i] && !isShown(elements[i])) i += step;
  return elements[i];
}

const lineOf = (el) => Number(el.dataset.line);
const topOf = (el) => el.getBoundingClientRect().top + window.scrollY;

// A narrower page is hidden, or on its way there: it is not scrolled for that.
// In CSS pixels, so low enough for a large text size in the narrowest pane, and
// not innerWidth, which gets smaller when the reader zooms in with two fingers.
const isCollapsed = () => document.documentElement.clientWidth < 60;

// The reader's place: the block at the top of the page, the next one (none for
// the last block) and which part of the way between them is at the top. It
// stays there when the page changes its width, or images and diagrams their
// height, until the reader scrolls. Null at the very top.
let place = null;
// Where the page was scrolled to by scrollToPlace(), not by the reader.
let movedTo = -1;
let lineCount = 0;
// The page stays at its end, also when a diagram there gets its height, until
// the reader uses the page or the writer goes on elsewhere.
let followsEnd = false;

const roomOf = ({ before, after }) =>
  (after ? topOf(after) : article.getBoundingClientRect().bottom + window.scrollY) - topOf(before);

function setPlace(before, after, part) {
  place = before ? { before, after, part, width: article.clientWidth } : null;
  if (place) place.offset = part * roomOf(place);
}

function scrollToPlace() {
  scrollToY(place ? Math.max(0, topOf(place.before) + place.offset - 16) : 0);
}

function scrollToY(y) {
  if (Math.abs(window.scrollY - y) >= 1) {
    suppressScrollReportUntil = Date.now() + 200;
    window.scrollTo({ top: y, behavior: 'instant' });
  }
  movedTo = window.scrollY;
}

function scrollToEnd() {
  if (isCollapsed()) return;
  const { elements, highest } = lineBlocks();
  const page = document.documentElement;
  let y = page.scrollHeight - page.clientHeight;
  // The block with the last lines. Footnotes can follow it.
  let last = elements.findLast((el) => lineOf(el) === highest.at(-1));
  while (last && last.parentElement !== article) last = last.parentElement;
  if (last?.nextElementSibling) y = Math.min(y, last.getBoundingClientRect().bottom + window.scrollY + 32 - page.clientHeight);
  scrollToY(Math.max(0, y));
  readPlace();
}

/** `showsEnd` as in render(): a page that is kept at its end stays there. */
function scrollToLine(line, showsEnd = false) {
  followsEnd &&= showsEnd;
  if (followsEnd) {
    scrollToEnd();
    return;
  }
  const { elements, highest } = lineBlocks();
  const index = firstIndex(elements.length, (i) => highest[i] > line);
  const before = line > 0 ? shownFrom(index - 1, -1) : undefined;
  let after = shownFrom(index, 1);
  // Past hidden blocks this can be a footnote, which has an earlier line.
  if (after && lineOf(after) <= line) after = undefined;
  if (line > 0 && !before && !after) return;
  const from = before ? lineOf(before) : 0;
  const to = after ? lineOf(after) : lineCount;
  setPlace(before, after, Math.min(1, (line - from) / Math.max(1, to - from)));
  scrollToPlace();
}

function readPlace() {
  const { elements } = lineBlocks();
  const y = window.scrollY + 16;
  // A hidden block has no position: the next one that is shown stands for it.
  const index = firstIndex(elements.length, (i) => {
    const el = shownFrom(i, 1);
    return !el || topOf(el) > y;
  });
  const before = window.scrollY > 0 ? shownFrom(index - 1, -1) : undefined;
  const after = shownFrom(index, 1);
  setPlace(before, after, before ? Math.min(1, (y - topOf(before)) / Math.max(1, roomOf({ before, after }))) : 0);
}

function topLine() {
  if (!place) return 0;
  const { elements, highest } = lineBlocks();
  // Footnotes stand at the end, often with an earlier line. The editor does not
  // go back for them.
  const from = highest[elements.indexOf(place.before)] ?? lineOf(place.before);
  const to = Math.max(from, place.after ? lineOf(place.after) : lineCount);
  return from + place.part * (to - from);
}

function keepPlace() {
  if (followsEnd) scrollToEnd();
  if (followsEnd || !place || isCollapsed()) return;
  const { before, after } = place;
  if (!isShown(before) || (after && !isShown(after))) {
    // An edit replaced the block. The page stays where it is.
    readPlace();
    return;
  }
  // With the same width the lines wrap as before: an edit in the block, or an
  // image, does not move its start. Otherwise the same part of it is at the top.
  if (place.width === article.clientWidth) place.part = Math.min(1, place.offset / Math.max(1, roomOf(place)));
  else setPlace(before, after, place.part);
  scrollToPlace();
}

// Runs after the layout and before the page is drawn.
new ResizeObserver(keepPlace).observe(article);
// A higher window can move the end of the page without a change of the article.
// This comes before the scroll event, which would count as the reader's.
window.addEventListener('resize', keepPlace);

let scrollFrame = 0;
window.addEventListener('scroll', () => {
  if (scrollFrame || isCollapsed() || Math.abs(window.scrollY - movedTo) < 1) return;
  scrollFrame = requestAnimationFrame(() => {
    scrollFrame = 0;
    movedTo = -1;
    followsEnd = false;
    readPlace();
    if (Date.now() >= suppressScrollReportUntil) post({ type: 'scroll', line: topLine() });
  });
}, { passive: true });

// Opening a section must not move it away from the pointer.
for (const type of ['pointerdown', 'keydown']) window.addEventListener(type, () => { followsEnd = false; }, true);

// --- Links and copy buttons --------------------------------------------------

// Headings and named places of the document, as github.com finds them: their ids
// and names start with "user-content-", and any case will do if none is exact.
function fragmentTarget(id) {
  const name = id === 'footnote-label' || id.startsWith('user-content-') ? id : `user-content-${id}`;
  const places = [...article.querySelectorAll('[id], [name]')].filter((el) => !isEmbedded(el));
  const find = (value) => places.find((el) => el.id === value) ?? places.find((el) => el.getAttribute('name') === value);
  return find(name) ?? find(name.toLowerCase());
}

function scrollToFragment(fragment) {
  let id = fragment;
  try {
    id = decodeURIComponent(fragment);
  } catch {
    // A % that encodes nothing stands for itself.
  }
  const target = id && fragmentTarget(id);
  if (!target) {
    if (id === '' || id.toLowerCase() === 'top') window.scrollTo({ top: 0 });
    return;
  }
  // The target can be inside closed <details>.
  for (let el = target.closest('details'); el; el = el.parentElement.closest('details')) el.open = true;
  target.scrollIntoView({ block: 'start' });
  // As a real jump does: Tab and VoiceOver continue from here. Headings can
  // take the focus already; footnotes and other targets need a tabindex.
  if (target.tabIndex < 0 && !target.hasAttribute('tabindex')) target.tabIndex = -1;
  target.focus({ preventScroll: true });
}

// A link around a diagram or map (an <a> without its end) is not meant by a
// click on their buttons, and the button that closes a map popup is no link.
function linkAt(node) {
  const link = node.closest?.('a[href], area[href], a[*|href]') ?? null;
  const embedded = node.closest?.('.mdv-enrich');
  return (embedded && link?.contains(embedded)) || link?.matches('.leaflet-popup-close-button') ? null : link;
}

// Where a link leads: `fragment` inside the page, or the `url` that is handed to
// the app. Null for what the app does not open (`open` in MarkdownPreview.swift).
function targetOf(link) {
  // SVG links (Mermaid, MathJax \href) expose href as an SVGAnimatedString.
  const href = link.getAttribute('href') ?? link.getAttributeNS('http://www.w3.org/1999/xlink', 'href') ?? '';
  if (href.startsWith('#')) return { fragment: href.slice(1) };
  try {
    const url = new URL(href, document.baseURI);
    const isFile = url.protocol === 'mdv:' && url.hostname === 'doc';
    if (!isFile && !['http:', 'https:', 'mailto:', 'tel:'].includes(url.protocol)) return null;
    return url.href.length <= 65536 ? { url, isFile } : null;
  } catch {
    return null; // Not a valid URL.
  }
}

// The target as text. A web address is plain ASCII here, with the real name of
// a look-alike host. Its user name is left out: it could pose as the host.
function targetText({ url, isFile }) {
  if (!isFile) {
    const shown = new URL(url);
    shown.username = '';
    shown.password = '';
    // The strip cuts a long text at its end, but the end of the host counts.
    const { host } = shown;
    return host.length > 40 ? shown.href.replace(host, () => `\u2026${host.slice(-40)}`) : shown.href;
  }
  let path = url.pathname;
  try {
    path = decodeURIComponent(path);
  } catch {
    // A % that encodes nothing stands for itself.
  }
  // Characters that cannot be seen or change the direction stay encoded, and a
  // mark after each slash keeps right-to-left names in their place.
  return path.replace(/[\p{C}\p{Zl}\p{Zp}\u115F\u1160\u2800\u3164\uFFA0]/gu, encodeURIComponent).replaceAll('/', '/\u200e');
}

// Shows where the link under the pointer, or with the keyboard focus, leads.
const targetStrip = document.getElementById('mdv-target');
let targetLink = null;
function showTarget(link) {
  const target = link?.isConnected ? targetOf(link) : null;
  targetLink = target?.url ? link : null;
  targetStrip.textContent = targetLink ? targetText(target).slice(0, 1000) : '';
  // An enlarged diagram is a dialog, which covers everything outside it.
  const parent = targetLink?.closest('dialog') ?? document.body;
  if (targetStrip.parentNode !== parent) parent.append(targetStrip);
}

const hideTarget = () => showTarget(null);
document.addEventListener('pointerover', (event) => showTarget(linkAt(event.target)));
document.documentElement.addEventListener('pointerleave', hideTarget);
document.addEventListener('scroll', hideTarget, { capture: true, passive: true });
document.addEventListener('focusout', hideTarget);
document.addEventListener('focusin', () => {
  // In the next frame: moving the focus can scroll the page, which hides this.
  requestAnimationFrame(() => {
    const link = linkAt(document.activeElement);
    if (link?.matches(':focus-visible')) showTarget(link);
  });
});

document.addEventListener('click', (event) => {
  const copy = event.target.closest('.mdv-copy');
  if (copy && article.contains(copy) && !isEmbedded(copy)) {
    event.preventDefault();
    // Unclosed tags of a document could move the button away from its code.
    const code = copy.closest('.highlight, .snippet-clipboard-content')?.querySelector('pre');
    if (!code) return;
    post({ type: 'copy', text: code.innerText ?? '' });
    copy.classList.add('ClipboardButton--success');
    const status = document.getElementById('mdv-status');
    status.textContent = 'Copied!';
    setTimeout(() => {
      copy.classList.remove('ClipboardButton--success');
      status.textContent = '';
    }, 2000);
    return;
  }
  const load = event.target.closest('.mdv-video-load');
  if (load && article.contains(load) && !isEmbedded(load)) {
    event.preventDefault();
    const block = load.closest('.mdv-video');
    if (block) loadVideo(block, load, (text) => { document.getElementById('mdv-status').textContent = text; });
    return;
  }
  const link = linkAt(event.target);
  if (!link) {
    // WebKit would still follow one that is around the diagram. Looked up in the
    // path, because "Expand" has already moved its button into the dialog.
    if (event.composedPath().some((el) => el.matches?.('a[href], area[href]'))) event.preventDefault();
    return;
  }
  event.preventDefault();
  const target = targetOf(link);
  if (target?.url) post({ type: 'open', url: target.url.href });
  else if (target) scrollToFragment(target.fragment);
});

window.mdv = {
  render,
  renderForPaper,
  scrollToLine,
  keepPlace,
  rerender: () => render(lastMarkdown, lastOptions),
};

post({ type: 'ready' });
