// 报价单工作台 商品图自截驱动（Node + puppeteer-core + 系统 Edge）
// 由 si-shots.ps1 在灌好演示数据后调用：
//   node shots.js <baseUrl> <outDir>（管理员密码从环境变量 SI_DEMO_PW 读）
// 真实表单登录后逐页截：02 仪表盘 / 03 账单列表 / 04 报价单列表 / 05 客户列表 / 06 新建账单
// 视口 1360x860 @2x → 2720x1720，与店内既有商品图规格一致。
const fs = require('fs');
const path = require('path');
const puppeteer = require('puppeteer-core');

const [base, outDir] = process.argv.slice(2);
const password = <redacted>
if (!base || !outDir || !password) {
    console.error('usage: node shots.js <baseUrl> <outDir> with SI_DEMO_PW env');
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
    page.setDefaultTimeout(90000);

    const shot = async (name) => {
        const file = path.join(outDir, name);
        await page.screenshot({ path: file });
        console.log('shot:', name);
    };
    const goto = async (url) => {
        await page.goto(url, { waitUntil: 'domcontentloaded', timeout: 90000 });
        await sleep(2000);
    };
    const waitText = async (text, timeout = 60000) => {
        await page.waitForFunction(
            (t) => document.body && document.body.innerText.includes(t),
            { timeout },
            text
        );
    };

    // 真实表单登录（平台登录页的 CSRF 由页面 JS 双提交，浏览器里正常工作）
    await goto(base + '/login');
    await page.waitForSelector('input[name="_username"]', { timeout: 60000 });
    await page.type('input[name="_username"]', 'admin@test.local');
    await page.type('input[name="_password"]', password);
    await Promise.all([
        page.waitForNavigation({ waitUntil: 'domcontentloaded', timeout: 90000 }).catch(() => {}),
        page.click('button[type="submit"]'),
    ]);
    await sleep(3000);
    console.log('after login url =', page.url());

    // 02 仪表盘
    await goto(base + '/dashboard');
    await waitText('仪表盘');
    await sleep(2500);
    await shot('02-仪表盘.png');

    // 03 账单列表
    await goto(base + '/invoices/');
    await waitText('账单');
    await sleep(3000);
    await shot('03-账单列表.png');

    // 04 报价单列表
    await goto(base + '/quotes/');
    await waitText('报价单');
    await sleep(3000);
    await shot('04-报价单列表.png');

    // 05 客户列表
    await goto(base + '/clients/');
    await waitText('客户');
    await sleep(3000);
    await shot('05-客户列表.png');

    // 06 新建账单
    await goto(base + '/invoices/create');
    await sleep(3500);
    await shot('06-新建账单.png');

    await browser.close();
    console.log('shots done');
})().catch((e) => {
    console.error('SHOTS FAILED:', e.message);
    process.exit(1);
});
