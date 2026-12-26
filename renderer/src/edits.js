// What tells a half-typed diagram or formula from a finished one.

/** How MathJax shows TeX it cannot read, and a command it does not know, such
 * as `\fra` on the way to `\frac`. */
export const TEX_ERROR = '[data-mjx-error], [data-mml-node="mtext"][fill="red"] > use[data-c="5C"]:first-child';

/** Whether `b` looks like `a` after some typing, and not like another diagram. */
export function isEditOf(a, b) {
  const shorter = Math.min(a.length, b.length);
  if (!shorter) return false;
  let start = 0;
  while (start < shorter && a[start] === b[start]) start++;
  let end = 0;
  while (end < shorter - start && a[a.length - 1 - end] === b[b.length - 1 - end]) end++;
  return start + end >= shorter / 2;
}
