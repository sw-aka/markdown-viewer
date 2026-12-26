// A few characters of Mermaid or TeX can ask for millions of boxes or columns,
// or draw a shape kilometres wide. Nothing can stop a script on the page while
// it works on that, so these documents are refused before they are drawn.

const MOST_SPACES = 300;
const MOST_ROWS = 1000;
export const MOST_PIXELS = 50_000;

// Mermaid's own list, and a count of colours that its loops go through.
export const SECURE_KEYS = ['secure', 'securityLevel', 'startOnLoad', 'maxTextSize', 'suppressErrorRendering', 'maxEdges', 'THEME_COLOR_LIMIT'];

// What Mermaid takes away before it reads a diagram: settings and comments.
const withoutSettings = (source) => source.replace(/\r\n?/g, '\n')
  .replace(/^-{3}[^\S\n]*\n(.*?)\n-{3}[^\S\n]*\n+/s, '')
  .replace(/%{2}{\s*(?:\w+\s*:|\w+)\s*(?:\w+|(?:(?!}%{2}).|\n)*)?\s*(?:}%{2})?/gi, '')
  .replace(/^[^\S\n]*%%(?!{)[^\n]+\n?/gm, '');

// Throws if a diagram would take minutes or all memory.
export function checkDiagram(source) {
  const text = withoutSettings(source);
  if (/^\s*block/.test(text)) {
    let spaces = 0;
    for (const [, count] of text.replace(/"[^"\n]*"/g, '""').matchAll(/(?<![a-z_-])space(?![\w-])(?:\s*:\s*(\d+))?/gi)) spaces += Number(count ?? 1);
    if (spaces > MOST_SPACES) throw new Error(`This diagram has more than ${MOST_SPACES} spaces.`);
  }
  if (/^\s*packet/.test(text)) {
    // A name of the setting could be written with escapes.
    const setting = /\\[ux]/i.test(source) ? [1] : [...source.matchAll(/bitsPerRow\W*(\d+)/g)].map(([, bits]) => Number(bits));
    const perRow = Math.max(1, Math.min(32, ...setting));
    let last = 0;
    for (const [, plus, start, end] of text.matchAll(/^[ \t]*(\+?)(\d+)(?:\s*-\s*(\d+))?\s*:/gm)) {
      last = plus ? last + Number(start) : Math.max(last, Number(start), Number(end ?? 0));
    }
    if (last / perRow > MOST_ROWS) throw new Error(`This diagram has more than ${MOST_ROWS} rows.`);
  }
}

// The hand-drawn look fills shapes line by line, however large they are. Drawn
// plainly first, a diagram tells its size.
const HAND_DRAWN = /handDrawn|\\[ux]/i;
export const needsPlainLook = (source) => HAND_DRAWN.test(source);

export function checkSize(svg) {
  const box = /<svg[^>]* viewBox="([^"]*)"/.exec(svg)?.[1].trim().split(/[\s,]+/).map(Number) ?? [];
  if (box[2] > MOST_PIXELS || box[3] > MOST_PIXELS) throw new Error('This diagram is too large for the hand-drawn look.');
}

const MOST_TEX = 50_000;
const MOST_PARTS = 20_000;
// Ordinary formulas are free, however many there are.
const FREE_PARTS = 2000;
const MOST_PARTS_TOGETHER = 100_000;
const MOST_COLUMNS = 200;

export function checkFormula(tex) {
  if (tex.length > MOST_TEX) throw new Error(`Formulas can have up to ${MOST_TEX} characters.`);
}

// A short macro can stand for a very long formula, and only MathJax knows the
// columns that a macro asks for. So both are limited inside MathJax.
let partsTogether = 0;

/** Each render has a budget for the very long formulas that it draws. */
export const renewFormulaBudget = () => { partsTogether = 0; };

export function limitMathJax(MathJax) {
  const { TexParser, TexError, MapHandler } = MathJax._.input.tex;
  let parts = 0;
  const options = MathJax.startup.document.inputJax.find((jax) => jax.parseOptions).parseOptions;
  const clear = options.clear;
  options.clear = function (...args) {
    parts = 0;
    return clear.apply(this, args);
  };
  const push = TexParser.default.prototype.Push;
  TexParser.default.prototype.Push = function (...args) {
    if (++parts > MOST_PARTS) throw new TexError.default('TooLarge', 'The formula is too large');
    if (parts > FREE_PARTS && ++partsTogether > MOST_PARTS_TOGETHER) throw new TexError.default('TooLarge', 'The formulas are too large together');
    return push.apply(this, args);
  };
  for (const [name, macro] of MapHandler.MapHandler.getMap('AMSmath-environment').map) {
    if (!name.includes('alig') || !name.includes('at')) continue;
    const make = macro._func;
    macro._func = function (parser, ...args) {
      // "\begin{alignat}{3}": reads the count.
      parser.GetArgument = function (...of) {
        const text = TexParser.default.prototype.GetArgument.apply(this, of);
        if (/^\d+$/.test(text) && Number(text) > MOST_COLUMNS) throw new TexError.default('TooLarge', 'Too many columns');
        return text;
      };
      try {
        return make.call(this, parser, ...args);
      } finally {
        delete parser.GetArgument;
      }
    };
  }
}
