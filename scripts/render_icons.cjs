// macOS で SVG 原稿を更新するときだけ実行。通常のビルドには Node や Playwright は不要。
const { chromium } = require('playwright');
const { execFileSync } = require('node:child_process');
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');

const root = path.join(__dirname, '..');
const icons = path.join(root, 'Support/Icons');
const web = path.join(root, 'website/assets');

async function render(page, name, target, w, h, dpi = 72) {
  const source = fs.readFileSync(path.join(icons, name + '.svg'), 'utf8');
  const png = await page.evaluate(async ({source, w, h}) => {
    const draw = (width, height) => {
      const canvas = document.createElement('canvas');
      canvas.width = width;
      canvas.height = height;
      return canvas.getContext('2d');
    };
    // 小さな目としっぽの境目を残すため、高解像度から縮小する。
    const k = w < 128 ? 8 : 2;
    const high = draw(w * k, h * k);
    const img = new Image();
    const svg = source.replace('<svg ', '<svg width="' + w*k + '" height="' + h*k + '" ');
    img.src = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(svg);
    await img.decode();
    high.drawImage(img, 0, 0);
    const out = draw(w, h);
    out.imageSmoothingQuality = 'high';
    out.drawImage(high.canvas, 0, 0, w, h);
    return out.canvas.toDataURL().split(',')[1];
  }, {source, w, h});
  fs.writeFileSync(target, Buffer.from(png, 'base64'));
  execFileSync('/usr/bin/sips', ['-s', 'dpiWidth', dpi, '-s', 'dpiHeight', dpi, target].map(String));
}

// LP の SVG を共通原稿にし、各時刻の絵を 2x の縦長 PNG に焼き付ける。
// 録音中の左右の列はライト用・ダーク用。赤い目を OS の単色化から守る。
async function renderMenu(page, name) {
  const source = fs.readFileSync(path.join(web, name + '.svg'), 'utf8');
  const recording = name === 'MenuRecordingTemplate';
  const result = await page.evaluate(async ({source, recording}) => {
    const svg = new DOMParser().parseFromString(source, 'image/svg+xml').documentElement;
    const count = Number(svg.dataset.frames);
    const seconds = Number(svg.dataset.duration);
    if (!count || !seconds) throw Error('SVG の再生時間・コマ数がありません');
    const canvas = (width, height) => {
      const c = document.createElement('canvas');
      c.width = width;
      c.height = height;
      const ctx = c.getContext('2d');
      ctx.imageSmoothingQuality = 'high';
      return ctx;
    };
    const sheet = canvas(recording ? 80 : 40, count * 36);
    const encode = ctx => ctx.canvas.toDataURL().split(',')[1];
    const large = canvas(400, 360);
    const frame = canvas(sheet.canvas.width, 36);
    const initial = [...svg.querySelectorAll('.an')].map(el => [el, parseFloat(el.style.animationDelay)]);
    svg.setAttribute('width', 400);
    svg.setAttribute('height', 360);
    const body = svg.querySelector('rect[mask]');
    const delays = [];
    let last, still, small;
    for (let i = 0; i < count; i++) {
      for (const [el, start] of initial) {
        el.style.animationPlayState = 'paused';
        el.style.animationDelay = start - i * seconds / count + 's';
      }
      frame.clearRect(0, 0, frame.canvas.width, 36);
      for (const x of recording ? [0, 40] : [0]) {
        body.setAttribute('fill', x ? '#ffffff' : '#16151a');
        const img = new Image();
        img.src = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(new XMLSerializer().serializeToString(svg));
        await img.decode();
        large.clearRect(0, 0, 400, 360);
        large.drawImage(img, 0, 0);
        frame.drawImage(large.canvas, x, 0, 40, 36);
        if (i === 0 && x === 0) {
          const snapshot = (w, h) => {
            const ctx = canvas(w, h);
            ctx.drawImage(large.canvas, 0, 0, w, h);
            return encode(ctx);
          };
          still = snapshot(100, 90);
          small = [snapshot(20, 18), snapshot(40, 36)];
        }
      }
      const key = encode(frame);
      if (key !== last) {
        sheet.drawImage(frame.canvas, 0, delays.length * 36);
        delays.push(0);
        last = key;
      }
      delays[delays.length - 1]++;
    }
    if (delays.length < 2) throw Error('動きがありません');
    const cropped = canvas(sheet.canvas.width, delays.length * 36);
    cropped.drawImage(sheet.canvas, 0, 0);
    return {still, small, strip:encode(cropped), times:delays.map(n => Number((n * seconds / count).toFixed(8)))};
  }, {source, recording});
  const save = (file, png) => fs.writeFileSync(file, Buffer.from(png, 'base64'));
  save(path.join(web, name + '.png'), result.still);
  save(path.join(icons, name.replace('Template','Frames') + '.png'), result.strip);
  for (const [i, png] of result.small.entries()) {
    const file = path.join(icons, name + (i ? '@2x' : '') + '.png');
    save(file, png);
    const dpi = String(72 * (i + 1));
    execFileSync('/usr/bin/sips', ['-s','dpiWidth',dpi,'-s','dpiHeight',dpi,file]);
  }
  console.log(name, result.times.length);
  return result.times;
}

async function main() {
  const browser = await chromium.launch({channel:'chrome', args:['--disable-background-networking']});
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'minutes-icons-'));
  try {
    const page = await browser.newPage();
    const durations = {};
    for (const file of fs.readdirSync(web).filter(f => /^Menu\w+Template\.svg$/.test(f)).sort()) {
      const name = path.basename(file, '.svg');
      durations[name] = await renderMenu(page, name);
    }
    fs.writeFileSync(path.join(icons,'MenuFrames.json'), JSON.stringify(durations, null, 2) + '\n');
    if (process.argv.includes('--menu-only')) return;
    const set = path.join(dir, 'AppIcon.iconset');
    fs.mkdirSync(set);
    for (const scale of [1, 2]) {
      const suffix = scale === 1 ? '.png' : '@2x.png';
      for (const n of [16, 32, 128, 256, 512]) {
        const target = path.join(set, 'icon_' + n + 'x' + n + suffix);
        await render(page, 'AppIcon', target, n * scale, n * scale, 72 * scale);
      }
    }
    execFileSync('/usr/bin/iconutil', ['-c','icns',set,'-o',path.join(icons,'AppIcon.icns')]);
    fs.copyFileSync(path.join(set,'icon_256x256.png'), path.join(web,'gijineko.png'));
  } finally {
    await browser.close();
    fs.rmSync(dir, {recursive:true, force:true});
  }
}
main().catch(err => {console.error(err); process.exitCode = 1;});
