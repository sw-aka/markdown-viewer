// HTML sanitizing modelled on GitHub's allowlist. HTML from the document may
// use only what DOCUMENT_TAGS and DOCUMENT_ATTRS list. Markup the renderer made
// carries the render's nonce and may also use RENDERER_TAGS and RENDERER_ATTRS.
// Relative URLs are rewritten against the open document's folder so local
// images and links resolve.

const words = (text) => text.trim().split(/\s+/);

// A tag that is not listed is dropped and its content stays, like on GitHub.
// Recorded answers of GitHub (test/spec-github.json) show these tags kept, and
// abbr, bdo, big, button, center, cite, dfn, figcaption, figure, font, input,
// small, svg, time and unknown tags dropped. h3 to h6, tfoot and rp have no
// recorded answer: they are in both published copies of GitHub's list
// (html-pipeline 2.14.3 and hast-util-sanitize). caption and wbr are only in
// html-pipeline, whose other extra tags GitHub drops, so they are left out.
export const DOCUMENT_TAGS = new Set(words(`
  a b blockquote br code dd del details div dl dt em h1 h2 h3 h4 h5 h6 hr i img
  ins kbd li mark ol p picture pre q rp rt ruby s samp section source span strike
  strong sub summary sup table tbody td tfoot th thead tr tt ul var video`));

// Recorded: align, dir, href, id, name, open, title, width; src and alt of
// images; src and controls of videos; media and srcset of <source>. target,
// style and class are recorded as dropped. The rest is from html-pipeline, without
// attributes that show nothing.
const ANY_TAG = words(`
  align aria-describedby aria-hidden aria-label aria-labelledby border
  cellpadding cellspacing clear color colspan dir headers height hspace id lang
  name noshade nowrap open role rowspan scope size span start summary title type valign value
  vspace width`);
const ATTRS_OF_TAG = {
  a: ['href', 'data-footnote-ref', 'data-footnote-backref'],
  img: ['src', 'alt'],
  section: ['data-footnotes'],
  source: ['srcset', 'media'],
  video: ['src', 'controls'],
};
const DOCUMENT_ATTRS = new Set(ANY_TAG);
const TAG_ATTRS = new Map(Object.entries(ATTRS_OF_TAG).map(([tag, names]) => [tag, new Set(names)]));

export const isDocumentAttr = (tag, name) => DOCUMENT_ATTRS.has(name) || (TAG_ATTRS.get(tag)?.has(name) ?? false);

const RENDERER_TAGS = words('input button svg path markdown-accessiblity-table');
const RENDERER_ATTRS = words(`
  class tabindex hidden checked disabled data-display data-kind data-key
  viewBox version d fill-rule clip-rule`);

// Schemes GitHub keeps in links. irc, tel, ftp and javascript are recorded as
// refused, although html-pipeline lists irc.
export const LINK_SCHEMES = new Set(['http', 'https', 'mailto', 'xmpp', 'github-mac', 'github-windows']);
// GitHub reads everything before the first ':' as the scheme. The URL parser
// drops control characters and spaces, so "x1\t:" is a scheme too.
export const schemeOf = (url) => /^([^/#:]*):/.exec(url.replace(/[\u0000-\u0020]/g, ''))?.[1].toLowerCase();

// GitHub removes embedded images, we show them.
const DATA_IMAGE = /^data:image\/(?:png|gif|jpe?g|webp);/i;
const isSafeMedia = (url) => [undefined, 'http', 'https'].includes(schemeOf(url));

function isSafeURL(tag, attr, url) {
  if (attr === 'href') return tag === 'a' && (schemeOf(url) === undefined || LINK_SCHEMES.has(schemeOf(url)));
  return isSafeMedia(url) || (tag === 'img' && DATA_IMAGE.test(url));
}

const ABSOLUTE_URL = /^(?:[a-z][a-z0-9+.-]*:|\/\/|#)/i;

// A path from "/" starts at the folder of the repository, if the file is in one.
export function resolveRelative(url, baseURL, rootURL) {
  // "//host/path" has no scheme. The page's own is the app's, a web page's is https.
  const plain = url?.replace(/^[\0- ]+|[\t\n\r]/g, '');
  if (plain?.startsWith('//')) return `https:${plain}`;
  if (!baseURL || !url || ABSOLUTE_URL.test(url)) return url;
  try {
    if (rootURL && plain.startsWith('/')) return new URL(`.${plain}`, rootURL).href;
    return new URL(url, baseURL).href;
  } catch {
    return url;
  }
}

// GitHub shows the image itself for the address of its page.
const IMAGE_PAGE = /^(https:\/\/github\.com\/[^/?#]+\/[^/?#]+)\/blob\//i;
const mediaURL = (url) => url.replace(IMAGE_PAGE, '$1/raw/');

// Reads srcset like the HTML standard: an address may contain commas ("w_100,h_50"),
// and ends at a space, or at commas followed by one.
function srcsetEntries(srcset) {
  const entries = [];
  const next = /[\t\n\f\r ,]*([^\t\n\f\r ]+)/y;
  for (let match; (match = next.exec(srcset));) {
    const url = match[1].replace(/,+$/, '');
    let size = '';
    if (url === match[1]) {
      const rest = /(?:\([^)]*(?:\)|$)|[^,(])*/y;
      rest.lastIndex = next.lastIndex;
      size = rest.exec(srcset)[0].trim();
      next.lastIndex = rest.lastIndex;
    }
    if (url) entries.push([url, size]);
  }
  return entries;
}

export function createSanitizer(DOMPurify) {
  let baseURL = null;
  let rootURL = null;
  let nonce = null;
  let versions = {};
  const resolve = (url) => resolveRelative(url, baseURL, rootURL);
  // A picture that has changed on the disk gets a new address: WebKit would
  // show the old one again otherwise.
  const newest = (url) => {
    const [, file, query, rest] = /^([^?#]*)(\?[^#]*)?(.*)$/s.exec(url);
    if (!Object.hasOwn(versions, file)) return url;
    return `${file}${query ? `${query}&` : '?'}v=${versions[file]}${rest}`;
  };
  let trusted = new WeakSet();

  // The document cannot put elements into the renderer's code blocks (their
  // text is escaped) or icons, so what is inside them is trusted as well.
  const isTrusted = (node) => {
    if (nonce && node.getAttribute?.('data-mdv-nonce') === nonce) return true;
    const parent = node.parentNode;
    return trusted.has(parent) && /^(?:code|span|svg)$/i.test(parent.nodeName);
  };

  DOMPurify.addHook('uponSanitizeElement', (node, data) => {
    if (node.nodeType !== 1) return;
    if (isTrusted(node)) trusted.add(node);
    const own = trusted.has(node);
    for (const tag of RENDERER_TAGS) data.allowedTags[tag] = own;
    // Raw <svg> and <math> can draw outside their box: nothing of them stays.
    // filterRawHtml has already kept their text.
    if ((data.tagName === 'svg' || data.tagName === 'math') && !own) node.remove();
  });

  DOMPurify.addHook('uponSanitizeAttribute', (node, data) => {
    if (trusted.has(node) || data.attrName === 'data-line') return;
    if (!isDocumentAttr(node.nodeName.toLowerCase(), data.attrName)) data.keepAttr = false;
  });

  DOMPurify.addHook('afterSanitizeAttributes', (node) => {
    const tag = node.nodeName.toLowerCase();
    for (const attr of ['src', 'href']) {
      const url = node.getAttribute?.(attr);
      if (url == null) continue;
      // The document may not name the app's own mdv: addresses. Only relative
      // paths lead there.
      if (isSafeURL(tag, attr, url)) node.setAttribute(attr, attr === 'src' ? newest(mediaURL(resolve(url))) : resolve(url));
      else node.removeAttribute(attr);
    }
    // markdown.js prefixes these already. Checked again here because an
    // unprefixed one could shadow the page's own names.
    for (const attr of ['id', 'name']) {
      const value = node.getAttribute?.(attr);
      if (value != null && value !== 'footnote-label' && !value.startsWith('user-content-')) {
        node.setAttribute(attr, `user-content-${value}`);
      }
    }
    // Scroll sync calculates with these numbers and sends them to the app.
    if (node.hasAttribute?.('data-line') && !/^\d{1,9}$/.test(node.getAttribute('data-line'))) {
      node.removeAttribute('data-line');
    }
    if (node.hasAttribute?.('srcset')) {
      // DOMPurify checks srcset as one string; check each candidate's URL.
      const srcset = srcsetEntries(node.getAttribute('srcset'))
        .filter(([url]) => isSafeMedia(url))
        .map(([url, size]) => `${newest(mediaURL(resolve(url)))} ${size}`.trim())
        .join(', ');
      if (srcset) node.setAttribute('srcset', srcset);
      else node.removeAttribute('srcset');
    }

    // Task list checkboxes are read-only in rendered files.
    if (node.tagName === 'INPUT') node.setAttribute('disabled', '');
  });

  const config = {
    ALLOWED_TAGS: [...DOCUMENT_TAGS, ...RENDERER_TAGS],
    ALLOWED_ATTR: [...ANY_TAG, ...Object.values(ATTRS_OF_TAG).flat(), ...RENDERER_ATTRS, 'data-line'],
    ALLOW_DATA_ATTR: false,
    ALLOW_ARIA_ATTR: false,
    ALLOWED_URI_REGEXP: /^(?:(?:https?|mailto|xmpp|github-mac|github-windows):|[^a-z]|[a-z+.-]+(?:[^a-z+.\-:]|$))/i,
  };

  return (html, options = {}) => {
    baseURL = options.baseURL ?? null;
    rootURL = options.rootURL ?? null;
    versions = options.versions ?? {};
    nonce = options.nonce || null;
    trusted = new WeakSet();
    return DOMPurify.sanitize(html, config);
  };
}
