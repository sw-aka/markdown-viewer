// What only matters on paper (printing and PDF export). The app prints a page of
// its own, never the preview, so all of this may change the page for good.
// The layout itself is in the "@media print" part of app.css.

/** Pictures far down the page would otherwise not load before printing. */
export function loadAllPictures(root) {
  for (const img of root.querySelectorAll('img[loading]')) img.setAttribute('loading', 'eager');
  // A wide gap would make everything else on paper smaller.
  for (const img of root.querySelectorAll('img[hspace]')) if (!(parseInt(img.getAttribute('hspace'), 10) <= 100)) img.removeAttribute('hspace');
}

/** Resolves when every picture has arrived or failed, map tiles included. */
export function picturesSettled(root) {
  return Promise.all([...root.querySelectorAll('img')].filter((img) => !img.complete).map((img) => (
    new Promise((resolve) => {
      img.addEventListener('load', resolve, { once: true });
      img.addEventListener('error', resolve, { once: true });
    }))));
}

/** Whether `work` is done within that many milliseconds. Its errors are passed on. */
export async function doneWithin(work, milliseconds) {
  let timer;
  const limit = new Promise((resolve) => { timer = setTimeout(resolve, milliseconds, false); });
  try {
    return await Promise.race([work.then(() => true), limit]);
  } finally {
    clearTimeout(timer);
  }
}

// WebKit makes a document that is too wide smaller, but only down to this.
const SMALLEST_FIT = 0.625;

/**
 * Prints the page at another scale. `width` is that of the paper divided by the
 * scale: the page keeps it, in its own pixels, and so its lines and tables.
 * `zoom` alone could not make it smaller: with it no text gets below 9 pixels.
 * So the root is wider than the paper, and WebKit makes it fit.
 */
export function scalePage(root, width, scale) {
  if (scale === 1) return;
  root.style.zoom = String(scale / Math.min(1, Math.max(SMALLEST_FIT, scale)));
  root.style.width = `${width}px`;
}

// Smaller text than this is hard to read on paper.
const SMALLEST_TABLE = 0.5;

/**
 * Shrinks each table that is wider than the page. Without this WebKit shrinks
 * the whole document, or cuts the table off. What is still too wide at the
 * smallest size may break inside words. Only a table with dozens of columns
 * gets smaller than that, so that no column is lost.
 */
export function fitTables(root, isEmbedded = () => false) {
  const sizes = new Map([...root.querySelectorAll('table')].filter((table) => !isEmbedded(table)).map((table) => [table, 1]));
  // How much too wide each table is. Read for all of them before any changes:
  // every change makes WebKit lay out the page again.
  const tooWide = () => [...sizes.keys()].map((table) => [table, table.parentElement.clientWidth / table.offsetWidth]).filter(([, fit]) => fit > 0 && fit < 1);
  // Borders keep their width, so the first size can still be too wide.
  const shrink = (smallest) => {
    for (let i = 0; i < 5; i++) {
      for (const [table, fit] of tooWide()) {
        const size = Math.max(smallest, Math.floor(sizes.get(table) * fit * 100) / 100);
        sizes.set(table, size);
        table.classList.add('mdv-table-fit');
        table.style.setProperty('--mdv-table-size', String(size));
      }
    }
  };
  shrink(SMALLEST_TABLE);
  for (const [table] of tooWide()) table.classList.add('mdv-table-breaks');
  shrink(0.05);
}

/** What links into the document can name, before anything is drawn into it. */
export function linkTargets(root) {
  const targets = new Map();
  for (const name of ['id', 'name']) {
    for (const el of root.querySelectorAll(`[${name}]`)) {
      const value = el.getAttribute(name);
      if (!targets.has(value)) targets.set(value, el);
    }
  }
  return targets;
}

/**
 * A PDF keeps the links. WebKit finds the target of one only by an id in plain
 * ASCII, and takes any other for an address, which would tell every reader where
 * the author's files are. So targets get new ids, and links without one end here.
 */
export function preparePaperLinks(root, targets = linkTargets(root)) {
  const target = (fragment) => {
    let id = fragment;
    try { id = decodeURIComponent(fragment); } catch { /* Not encoded: use it as it is. */ }
    // In any case, like fragmentTarget in main.js.
    const name = [id, id.toLowerCase(), `user-content-${id}`, `user-content-${id.toLowerCase()}`].find((key) => targets.has(key));
    return targets.get(name);
  };
  for (const link of root.querySelectorAll('a, area')) {
    // Links in diagrams are SVG elements, with either kind of address.
    for (const name of ['href', 'xlink:href']) {
      const href = link.getAttribute(name);
      if (href == null || /^(?:https?|mailto|tel):/i.test(href)) continue;
      const el = href.startsWith('#') ? target(href.slice(1)) : undefined;
      if (el) {
        if (!/^mdv-p\d+$/.test(el.id)) {
          el.id = `mdv-p${targets.size}`;
          // Known by this name too when the links are looked at again.
          targets.set(el.id, el);
        }
        link.setAttribute(name, `#${el.id}`);
      } else {
        link.removeAttribute(name);
        link.classList.add('mdv-paper-link');
      }
    }
  }
}

/**
 * WebKit writes only links of HTML elements into a PDF. A diagram's links are
 * SVG elements, so each gets an empty HTML link over it. Its place is relative
 * to the diagram, whose size may still change with the page.
 */
export function coverDiagramLinks(root) {
  const covers = [];
  for (const diagram of root.querySelectorAll('.mdv-mermaid-diagram')) {
    const frame = diagram.getBoundingClientRect();
    for (const link of diagram.querySelectorAll('svg a')) {
      // preparePaperLinks has left only what the page may open.
      const href = link.getAttribute('href') ?? link.getAttribute('xlink:href');
      const box = link.getBoundingClientRect();
      // Labels can have HTML links, which need none.
      if (!href || link.namespaceURI !== 'http://www.w3.org/2000/svg' || !(box.width && box.height)) continue;
      const cover = root.ownerDocument.createElement('a');
      cover.className = 'mdv-link-cover';
      cover.setAttribute('href', href);
      cover.style.left = `${(box.left - frame.left) / frame.width * 100}%`;
      cover.style.top = `${(box.top - frame.top) / frame.height * 100}%`;
      cover.style.width = `${box.width / frame.width * 100}%`;
      cover.style.height = `${box.height / frame.height * 100}%`;
      covers.push([diagram, cover]);
    }
  }
  // Only now, because each change makes WebKit lay out the page again.
  for (const [diagram, cover] of covers) diagram.append(cover);
}

/** Nobody can open <details> on paper. Of those with the same name only one can be open. */
export function openDetails(root) {
  for (const el of root.querySelectorAll('details')) {
    el.removeAttribute('name');
    el.open = true;
  }
}

/**
 * Renders into `root` and gets it ready for paper. Answers whether everything,
 * pictures too, was there within `limit` milliseconds, rendering included.
 * `scale` sets the size of the finished page: diagrams measure their text.
 */
export async function settleForPaper(root, render, limit, isEmbedded, scale = () => {}) {
  const start = performance.now();
  const rendered = render();
  loadAllPictures(root);
  const targets = linkTargets(root);
  openDetails(root);
  // Before any waiting: the app may give up on that and print the page as it is.
  preparePaperLinks(root, targets);
  const isDone = await doneWithin(rendered.then(() => picturesSettled(root)), Math.max(0, limit - (performance.now() - start)));
  scale();
  fitTables(root, isEmbedded);
  // Diagrams bring links of their own.
  preparePaperLinks(root, targets);
  coverDiagramLinks(root);
  return isDone;
}
