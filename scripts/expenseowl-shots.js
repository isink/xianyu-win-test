// ExpenseOwl 商品图自截驱动（Node + puppeteer-core + 系统 Edge）
// 由 expenseowl-screenshots.ps1 在灌完中文种子数据后调用：
//   node expenseowl-shots.js <baseUrl> <username> <password> <outDir>
// 逐页截 5 张：01 登录页 / 02 支出列表 / 03 记一笔表单 / 04 总览汇总 / 05 导出页(设置)
// 视口 1360x860 @2x → 2720x1720，与店内既有商品图规格一致。
const fs = require('fs');
const path = require('path');
const puppeteer = require('puppeteer-core');

const [base, username, password, outDir] = process.argv.slice(2);
if (!base || !username || !password || !outDir) {
  console.error('usage: node expenseowl-shots.js <baseUrl> <username> <password> <outDir>');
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
  // 中文区域双保险：Intl 日期/货币格式跟随浏览器区域，覆盖 CDP locale 到 zh-CN
  try {
    const cdp = await page.createCDPSession();
    await cdp.send('Emulation.setLocaleOverride', { locale: 'zh-CN' });
  } catch (e) {
    console.warn('setLocaleOverride 失败（继续，--lang 兜底）:', e.message);
  }
  await page.setViewport({ width: 1360, height: 860, deviceScaleFactor: 2 });
  page.setDefaultTimeout(45000);

  const shot = async (name) => {
    const file = path.join(outDir, name);
    await page.screenshot({ path: file });
    console.log('shot:', name);
  };
  const waitText = (text) =>
    page.waitForFunction((t) => document.body && document.body.innerText.includes(t), { timeout: 30000 }, text);
  const waitAnyText = (texts) =>
    page.waitForFunction((ts) => document.body && ts.some((t) => document.body.innerText.includes(t)), { timeout: 30000 }, texts);
  const goHash = async (hash) => {
    await page.evaluate((h) => { location.hash = h; }, hash);
    await sleep(600);
  };

  try {
    // 1) 登录页（未登录状态）
    await page.goto(base + '/', { waitUntil: 'networkidle2' });
    await page.waitForSelector('#login-form');
    await sleep(1200);
    await shot('01-登录页.png');

    // 2) 用种子账号登录
    await page.type('[data-name="login-user"]', username);
    await page.type('[data-name="login-pw"]', password);
    await page.click('[data-login-submit]');
    await page.waitForSelector('#nav', { visible: true });
    await sleep(1800);

    // 3) 支出列表页
    await goHash('#/transactions');
    await waitText('超市买菜做饭');
    await sleep(900);
    await shot('02-支出列表.png');

    // 4) 记一笔表单（打开 Add 弹窗，填好一笔待提交的菜钱）
    await page.click('button[data-action="tx-add"]');
    await page.waitForSelector('#tx-form');
    await sleep(600);
    await page.type('[data-name="tx-name"]', '周末买菜做饭');
    await page.type('[data-name="tx-amount"]', '86.40');
    await page.type('[data-name="tx-notes"]', '鸡蛋、牛奶、青菜、水果');
    await sleep(500);
    await shot('03-记一笔表单.png');
    await page.click('[data-modal-close]');
    await page.waitForFunction(() => !document.querySelector('#tx-form'), { timeout: 15000 });
    await sleep(600);

    // 5) 总览汇总页
    await goHash('#/overview');
    await waitText('支出构成');
    await sleep(1200);
    await shot('04-总览汇总.png');

    // 6) 导出页（设置页的 Import & Export 面板）
    await goHash('#/settings');
    await waitText('导入与导出');
    await page.evaluate(() => {
      const els = [...document.querySelectorAll('h2,h3,legend,div,span')];
      const el = els.find((e) => e.children.length === 0 && e.textContent.trim() === '导入与导出');
      if (el) el.scrollIntoView({ block: 'center' });
    });
    await sleep(800);
    await shot('05-导出页.png');

    console.log('=== 5 张截图完成 ===');
  } catch (err) {
    console.error('截图失败:', err.message);
    try { await page.screenshot({ path: path.join(outDir, 'error-state.png') }); } catch {}
    process.exitCode = 1;
  } finally {
    await browser.close();
  }
})();
