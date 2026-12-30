const fs = require('node:fs');
const readline = require('node:readline');
const { mathjax } = require('mathjax-full/js/mathjax.js');
const { TeX } = require('mathjax-full/js/input/tex.js');
const { SVG } = require('mathjax-full/js/output/svg.js');
const { Configuration } = require('mathjax-full/js/input/tex/Configuration.js');
const { liteAdaptor } = require('mathjax-full/js/adaptors/liteAdaptor.js');
const { RegisterHTMLHandler } = require('mathjax-full/js/handlers/html.js');
const { Resvg, initWasm } = require('@resvg/resvg-wasm');
const { deflateSync, crc32 } = require('node:zlib');
const cursor = require('./cursor.cjs');

// Register only local TeX packages. In particular, do not load remote extensions
// or allow arbitrary HTML, links, or file access from a Markdown formula.
require('mathjax-full/js/input/tex/ams/AmsConfiguration.js');
require('mathjax-full/js/input/tex/color/ColorConfiguration.js');
require('mathjax-full/js/input/tex/boldsymbol/BoldsymbolConfiguration.js');
require('mathjax-full/js/input/tex/mathtools/MathtoolsConfiguration.js');
require('mathjax-full/js/input/tex/newcommand/NewcommandConfiguration.js');
require('mathjax-full/js/input/tex/configmacros/ConfigMacrosConfiguration.js');
require('mathjax-full/js/input/tex/mhchem/MhchemConfiguration.js');

// An undefined control sequence can be represented as an error-colored token
// without invalidating the rest of the MathML tree. Structural TeX errors
// still fail the request, allowing the editor to retain its last valid image.
let diagnostics = [];
Configuration.create('rtex-recover', {
  fallback: {
    macro(parser, name) {
      const command = '\\' + name;
      diagnostics.push(`Undefined control sequence ${command}`);
      parser.Push(parser.create('token', 'mtext', { mathcolor: '#f38ba8' }, command));
    },
  },
  priority: 3,
});

const adaptor = liteAdaptor();
RegisterHTMLHandler(adaptor);
const tex = new TeX({
  packages: ['base', 'ams', 'color', 'boldsymbol', 'mathtools', 'newcommand', 'configmacros', 'mhchem', 'rtex-recover'],
  maxBuffer: 16_384,
  maxMacros: 1000,
  macros: { arctg: '\\operatorname{arctg}', arcctg: '\\operatorname{arcctg}', tg: '\\operatorname{tg}', ctg: '\\operatorname{ctg}' },
  formatError: (_jax, error) => { throw error; },
});
cursor.install(tex);
const document = mathjax.document('', { InputJax: tex, OutputJax: new SVG({ fontCache: 'none' }) });

// The Kitty protocol needs separate PNGs for visible cell rows. Encode from
// the existing raster instead of running the SVG rasterizer once per slice.
const pngSignature = Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]);
const crcTable = Uint32Array.from({ length: 256 }, (_, value) => {
  for (let bit = 0; bit < 8; bit++) value = (value >>> 1) ^ (value & 1 ? 0xedb88320 : 0);
  return value >>> 0;
});
function checksum(bytes) {
  if (crc32) return crc32(bytes);
  let crc = 0xffffffff;
  for (const byte of bytes) crc = (crc >>> 8) ^ crcTable[(crc ^ byte) & 255];
  return (crc ^ 0xffffffff) >>> 0;
}
function chunk(name, data) {
  const output = Buffer.allocUnsafe(data.length + 12);
  output.writeUInt32BE(data.length, 0);
  output.write(name, 4, 'ascii');
  data.copy(output, 8);
  output.writeUInt32BE(checksum(output.subarray(4, output.length - 4)), output.length - 4);
  return output;
}
function encodeTile(pixels, width, first, end) {
  const stride = width * 4;
  const height = end - first;
  const raw = Buffer.alloc((stride + 1) * height);
  for (let row = 0; row < height; row++) {
    const offset = row * (stride + 1) + 1;
    raw.set(pixels.subarray((first + row) * stride, (first + row + 1) * stride), offset);
    // resvg uses premultiplied RGBA while PNG uses straight alpha.
    for (let i = offset; i < offset + stride; i += 4) {
      const alpha = raw[i + 3];
      if (alpha > 0 && alpha < 255) {
        raw[i] = Math.min(255, Math.round(raw[i] * 255 / alpha));
        raw[i + 1] = Math.min(255, Math.round(raw[i + 1] * 255 / alpha));
        raw[i + 2] = Math.min(255, Math.round(raw[i + 2] * 255 / alpha));
      }
    }
  }
  const header = Buffer.alloc(13);
  header.writeUInt32BE(width, 0);
  header.writeUInt32BE(height, 4);
  header[8] = 8; // Eight bits per channel.
  header[9] = 6; // RGBA.
  return Buffer.concat([pngSignature, chunk('IHDR', header),
    chunk('IDAT', deflateSync(raw, { level: 1 })), chunk('IEND', Buffer.alloc(0))]);
}

// The selected MathML node has already been painted with the cursor color.
// Locate its vertical center in the same raster the terminal will display.
function focusRow(pixels, width, pixelHeight, rows, accent, foreground) {
  if (!/^[0-9a-f]{6}$/i.test(accent ?? '') || accent.toLowerCase() === foreground.toLowerCase()) return undefined;
  const rgb = [0, 2, 4].map(index => parseInt(accent.slice(index, index + 2), 16));
  let first = pixelHeight, last = -1;
  for (let y = 0; y < pixelHeight; y++) {
    const begin = y * width * 4;
    for (let i = begin; i < begin + width * 4; i += 4) {
      const a = pixels[i + 3];
      if (a < 80) continue;
      if (Math.abs(pixels[i] * 255 - rgb[0] * a) <= 170 &&
          Math.abs(pixels[i + 1] * 255 - rgb[1] * a) <= 170 &&
          Math.abs(pixels[i + 2] * 255 - rgb[2] * a) <= 170) {
        first = Math.min(first, y);
        last = y;
        break;
      }
    }
  }
  return last >= first ? Math.min(rows - 1, Math.floor((first + last) / 2 * rows / pixelHeight)) : undefined;
}

function render(request) {
  const { text, display, color, cellWidth, cellHeight, fontSize, scale, maxHeight, maxWidth } = request;
  if (!/^[0-9a-f]{6}$/i.test(color)) throw new Error('Invalid color');
  tex.reset();
  diagnostics = [];
  const container = cursor.convert(text, request.cursor, request.cursorColor, () =>
    document.convert(text, { display, em: fontSize, ex: fontSize / 2 }));
  const svg = adaptor.firstChild(container);
  const viewBox = adaptor.getAttribute(svg, 'viewBox').split(/\s+/).map(Number);
  const [x, y, width, height] = viewBox;
  if (!(width > 0 && height > 0)) throw new Error('Empty formula');
  const source = adaptor.innerHTML(svg);

  function rasterize(heightLimit) {
    // MathJax's viewBox uses 1000 units per em. Size in terminal cells separately
    // from raster resolution, and center the glyphs inside a cell-aligned canvas.
    const padding = 1;
    const ratio = Math.min(fontSize / 1000,
      (maxWidth * cellWidth - 2 * padding) / width,
      heightLimit > 0 ? (heightLimit * cellHeight - 2 * padding) / height : Infinity);
    const glyphWidth = width * ratio;
    const glyphHeight = height * ratio;
    const cols = Math.max(1, Math.ceil((glyphWidth + 2 * padding) / cellWidth));
    const rows = Math.max(1, Math.ceil((glyphHeight + 2 * padding) / cellHeight));
    const canvasWidth = cols * cellWidth;
    const canvasHeight = rows * cellHeight;
    const left = (canvasWidth - glyphWidth) / 2;
    const top = (canvasHeight - glyphHeight) / 2;
    function markup(zoom, firstRow = 0, count = rows) {
      const cropHeight = count * cellHeight;
      return `<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="${Math.round(canvasWidth * zoom)}" height="${Math.round(cropHeight * zoom)}" viewBox="0 ${firstRow * cellHeight} ${canvasWidth} ${cropHeight}" color="#${color}" fill="#${color}"><svg x="${left}" y="${top}" width="${glyphWidth}" height="${glyphHeight}" viewBox="${x} ${y} ${width} ${height}">${source}</svg></svg>`;
    }
    function raster(zoom, firstRow, count, callback) {
      if (canvasWidth * count * cellHeight * zoom * zoom > 32_000_000) {
        throw new Error('Formula exceeds the raster size limit');
      }
      const resvg = new Resvg(markup(zoom, firstRow, count), { shapeRendering: 2 });
      try {
        const image = resvg.render();
        try { return callback(image); }
        finally { image.free(); }
      } finally { resvg.free(); }
    }
    let firstTile = 0, renderedRows = rows, focus;
    const previewRows = request.previewRows ?? 8;
    if (Number.isInteger(request.cursor) && request.floatingPreview && rows > previewRows) {
      // A low-resolution pass locates the selected symbol. Rasterize only the
      // visible neighborhood at full resolution for the floating preview.
      focus = raster(Math.min(scale, 1.25), 0, rows, image =>
        focusRow(image.pixels, image.width, image.height, rows, request.cursorColor, color));
      if (focus === undefined) {
        focus = Math.min(rows - 1, Math.floor(request.cursor / Math.max(1, Buffer.byteLength(text)) * rows));
      }
      renderedRows = previewRows;
      firstTile = Math.max(0, Math.min(rows - renderedRows, focus - Math.floor(renderedRows / 2)));
    }
    return raster(scale, firstTile, renderedRows, image => {
      if (rows <= Math.min(8, previewRows)) {
        return { png: Buffer.from(image.asPng()).toString('base64'), width: cols, height: rows };
      }
      // Split tall images on exact terminal cell boundaries. The native image
      // API places whole PNGs, so this allows scrolling without shrinking the
      // entire equation or regenerating it for each viewport.
      const pixels = image.pixels;
      const tiles = [];
      for (let row = 0; row < renderedRows; row++) {
        const first = Math.round(row * image.height / renderedRows);
        const end = Math.round((row + 1) * image.height / renderedRows);
        tiles.push(encodeTile(pixels, image.width, first, end).toString('base64'));
      }
      if (focus === undefined && Number.isInteger(request.cursor)) {
        focus = focusRow(pixels, image.width, image.height, rows, request.cursorColor, color);
      }
      return { tiles, firstTile, width: cols, height: rows, focus };
    });
  }

  const full = rasterize(maxHeight);
  const warning = diagnostics.length ? diagnostics[0] + (diagnostics.length > 1 ? ` (+${diagnostics.length - 1} more)` : '') : undefined;
  return { full, inline: Number.isInteger(request.cursor) || full.height === 1 ? undefined : rasterize(1), warning };
}

async function main() {
  await initWasm(fs.readFileSync(require.resolve('@resvg/resvg-wasm/index_bg.wasm')));
  const lines = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
  for await (const line of lines) {
    let request;
    try {
      request = JSON.parse(line);
      const result = render(request);
      process.stdout.write(JSON.stringify({ id: request.id, ...result }) + '\n');
    } catch (error) {
      process.stdout.write(JSON.stringify({ id: request?.id, error: String(error.message || error) }) + '\n');
    }
  }
}

main().catch(error => { console.error(error); process.exitCode = 1; });
