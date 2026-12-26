// 网页更新监控工作台 商品图自截驱动（Node + puppeteer-core + 系统 Edge）
// 由 cd-shots.ps1 在灌好演示数据后调用：
//   node cd-shots.js <baseUrl> <watchUuid> <outDir>
// 逐页截：02 监控列表 / 03 编辑页 / 04 编辑页通知区 / 05 变化对比 / 06 通知设置 / 07 预览页
// 视口 1360x860 @2x → 2720x1720，与店内既有商品图规格一致。
const fs = require('fs');
const path = require('path');
const puppeteer = require('puppeteer-core');

const [base, uuid, outDir] = process.argv.slice(2);
if (!base || !uuid || !outDir) {
  console.error('usage: node cd-shots.js <baseUrl> <watchUuid> <outDir>');
  process.exit(2);
}
fs.mkdirSync(outDir, { recursive: true });

const EDGE_PATHS = [
  'C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe',
  'C:\\Program Files\\Microsoft\\Edge\\Application\\msedge.exe',
  'C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe',
  'C:\\Program Files (x86)\\Google\\Chrome\\Application\\chrome.exe',
];
const exe = EDGE_PATHS.find((p) => fs.existsSync(p));
if (!exe) { console.error('找不到 Edge/Chrome'); process.exit(2); }
console.log('browser =', exe);

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

(async () => {
  const browser = await puppeteer.launch({
    executablePath: exe,
    headless: true,
    args: ['--no-sandbox', '--disable-gpu', '--hide-scrollbars', '--window-size=1360,860', '--lang=zh-CN'],
  });
  const page = await browser.newPage();
  try {
    const cdp = await page.createCDPSession();
    await cdp.send('Emulation.setLocaleOverride', { locale: 'zh-CN' });
  } catch (e) {
    console.warn('setLocaleOverride 失败（继续）:', e.message);
  }
  await page.setViewport({ width: 1360, height: 860, deviceScaleFactor: 2 });
  page.setDefaultTimeout(45000);

  const shot = async (name) => {
    const file = path.join(outDir, name);
    await page.screenshot({ path: file });
    console.log('shot:', name);
  };
  const goto = async (url) => {
    await page.goto(url, { waitUntil: 'networkidle2', timeout: 45000 });
    await sleep(1200);
  };

  // 02 监控列表
  await goto(base + '/');
  await shot('02-监控列表.png');

  // 03 编辑页（顶部）
  await goto(base + '/edit/' + uuid);
  await shot('03-编辑监控.png');

  // 04 编辑页通知区：滚动到通知网址字段附近
  await page.evaluate(() => {
    const els = Array.from(document.querySelectorAll('label, legend, h2, h3, h4, td'));
    const t = els.find((e) => (e.textContent || '').includes('通知'));
    if (t) t.scrollIntoView({ block: 'start' });
    window.scrollBy(0, -80);
  });
  await sleep(700);
  await shot('04-编辑通知区.png');

  // 05 变化对比
  await goto(base + '/diff/' + uuid);
  await shot('05-变化对比.png');

  // 06 设置页通知选项卡
  await goto(base + '/settings');
  await page.evaluate(() => {
    const links = Array.from(document.querySelectorAll('a'));
    const t = links.find((a) => (a.getAttribute('href') || '').includes('notification') || (a.textContent || '').includes('通知'));
    if (t) t.click();
  });
  await sleep(1200);
  await shot('06-通知设置.png');

  // 07 预览页
  await goto(base + '/preview/' + uuid);
  await shot('07-预览页.png');

  await browser.close();
  console.log('all shots done');
})().catch((e) => { console.error('shots failed:', e); process.exit(1); });
