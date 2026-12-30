const TexParser = require('mathjax-full/js/input/tex/TexParser.js').default;
const { NodeFactory } = require('mathjax-full/js/input/tex/NodeFactory.js');

// Track the source of MathML nodes as MathJax parses them. Highlighting then
// changes only mathcolor on the original node, preserving TeX spacing and layout.
let active;
const parsers = new WeakMap();
const leftDelimiters = new WeakMap();
const parserPrototype = TexParser.prototype;
const originalParse = parserPrototype.Parse;
const originalCharacter = parserPrototype.parse;
const originalCreate = NodeFactory.prototype.create;
const stringProperty = Object.getOwnPropertyDescriptor(parserPrototype, 'string');

function span(mapping, start, end) {
  let first = Infinity;
  let last = -Infinity;
  for (let i = start; i < end && i < mapping.length; i++) {
    const position = mapping[i];
    if (!position) continue;
    first = Math.min(first, position[0]);
    last = Math.max(last, position[1]);
  }
  return first < last ? [first, last] : null;
}

parserPrototype.Parse = function () {
  if (active) {
    const parent = this.configuration.parsers[1];
    let mapping;
    if (!parent && this.string === active.source) {
      mapping = Array.from({ length: this.string.length }, (_, i) => [i, i + 1]);
    } else {
      const arguments_ = parsers.get(parent)?.current?.arguments;
      const index = arguments_?.findLastIndex(argument => argument.text === this.string) ?? -1;
      if (index >= 0) mapping = arguments_.splice(index, 1)[0].mapping;
    }
    if (mapping) parsers.set(this, { mapping });
  }
  return originalParse.call(this);
};

parserPrototype.parse = function (kind, input) {
  const data = active && parsers.get(this);
  if (!data || kind !== 'character') return originalCharacter.call(this, kind, input);
  const start = this.i - input[1].length;
  const delimiter = input[1] === '\\' && this.string.slice(start).match(/^\\(left|right|middle)(?![a-zA-Z])/);
  let leftItem;
  if (delimiter?.[1] === 'right') {
    for (let n = 1, item; (item = this.stack.Top(n)); n++) {
      if (item.kind === 'left') { leftItem = item; break; }
    }
  }
  const context = { start, mapping: data.mapping, nodes: new Set(), arguments: [], end: this.i };
  data.current = context;
  try {
    return originalCharacter.call(this, kind, input);
  } finally {
    const end = context.changed ? context.end : this.i;
    const range = span(context.mapping, start, end);
    const containsCursor = candidate => candidate && candidate[0] <= active.offset && active.offset < candidate[1];
    if (delimiter?.[1] === 'left' && this.stack.Top()?.kind === 'left') {
      leftDelimiters.set(this.stack.Top(), range);
    } else if (delimiter?.[1] === 'right') {
      const fences = [...context.nodes].filter(node => node.kind === 'mo' && node.attributes.getExplicit('fence'));
      const left = leftItem && leftDelimiters.get(leftItem);
      if (fences.length >= 2 && containsCursor(left)) active.candidates.push({ node: fences[0], range: left });
      if (fences.length >= 2 && containsCursor(range)) active.candidates.push({ node: fences[fences.length - 1], range });
    } else if (containsCursor(range)) {
      for (const node of context.nodes) active.candidates.push({ node, range });
    }
    data.current = undefined;
  }
};

// ParseArg and several other MathJax commands spin up a nested parser for the
// contents of a braced argument. Preserve its offset in the enclosing formula.
for (const method of ['GetArgument', 'GetBrackets']) {
  const original = parserPrototype[method];
  parserPrototype[method] = function (...args) {
    const data = active && parsers.get(this);
    const before = this.i;
    const result = original.apply(this, args);
    if (data?.current && typeof result === 'string' && result.length && this.i > before) {
      let start = before;
      while (/\s/.test(this.string.charAt(start)) && start < this.i) start++;
      if (this.string[start] === '{' || (method === 'GetBrackets' && this.string[start] === '[')) start++;
      if (this.string.slice(start, start + result.length) === result) {
        data.current.arguments.push({ text: result, mapping: data.mapping.slice(start, start + result.length) });
      }
    }
    return result;
  };
}

// TeX macro expansion replaces the parser input. Keep the unconsumed source
// mapped, and associate generated characters with the macro invocation.
Object.defineProperty(parserPrototype, 'string', {
  ...stringProperty,
  set(value) {
    const data = active && parsers.get(this);
    if (data) {
      const old = this.string;
      const mapping = data.mapping;
      const context = data.current;
      if (context && !context.changed) {
        context.end = this.i;
        context.changed = true;
      }
      let prefix = 0;
      let suffix = 0;
      const rest = old.slice(this.i);
      if (context && !value.startsWith(old.slice(0, this.i)) && value.endsWith(rest)) {
        suffix = rest.length;
      } else {
        while (prefix < old.length && prefix < value.length && old[prefix] === value[prefix]) prefix++;
        while (suffix < old.length - prefix && suffix < value.length - prefix &&
               old[old.length - 1 - suffix] === value[value.length - 1 - suffix]) suffix++;
      }
      const origin = context && span(mapping, context.start, this.i);
      data.mapping = mapping.slice(0, prefix).concat(
        Array(value.length - prefix - suffix).fill(origin), mapping.slice(old.length - suffix));
    }
    stringProperty.set.call(this, value);
  },
});

NodeFactory.prototype.create = function (...args) {
  const node = originalCreate.apply(this, args);
  const context = active && parsers.get(this.configuration?.parser)?.current;
  if (context && node?.attributes && node.kind !== 'mspace' && node.kind !== 'math') {
    context.nodes.add(node);
  }
  return node;
};

function install(tex) {
  tex.postFilters.add(({ data }) => {
    if (!active) return;
    const candidates = active.candidates.filter(candidate => data.inTree(candidate.node));
    if (!candidates.length) return;
    const width = Math.min(...candidates.map(({ range }) => range[1] - range[0]));
    for (const { node, range } of candidates) {
      if (range[1] - range[0] === width) node.attributes.set('mathcolor', active.color);
    }
  }, -10);
}

function convert(source, byteOffset, color, callback) {
  if (!Number.isInteger(byteOffset) || byteOffset < 0 || !/^[0-9a-f]{6}$/i.test(color ?? '')) return callback();
  const offset = Buffer.from(source).subarray(0, byteOffset).toString().length;
  active = { source, offset, color: `#${color}`, candidates: [] };
  try {
    return callback();
  } finally {
    active = undefined;
  }
}

module.exports = { install, convert };
