// 网站可用性监控工作台 商品图自截驱动（Node + puppeteer-core + 系统 Edge）
// 由 uk-shots.ps1 在灌好演示数据后调用：
//   node shots.js <baseUrl> <token> <monitorId> <statusSlug> <outDir>
// 逐页截：02 监控总览 / 03 添加监控 / 04 监控详情 / 05 通知设置 / 06 服务状态页
// 视口 1360x860 @2x → 2720x1720，与店内既有商品图规格一致。
const fs = require('fs');
const path = require('path');
const puppeteer = require('puppeteer-core');

const [base, token, monitorId, slug, outDir] = process.argv.slice(2);
if (!base || !token || !monitorId || !outDir) {
    console.error('usage: node shots.js <baseUrl> <token> <monitorId> <statusSlug> <outDir>');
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
    page.setDefaultTimeout(60000);

    // 注入登录态与语言（前端从 localStorage 读 token / locale）
    await page.evaluateOnNewDocument((tok) => {
        try {
            localStorage.setItem('token', tok);
            localStorage.setItem('locale', 'zh-CN');
            localStorage.setItem('remember', '1');
        } catch (e) { /* ignore */ }
    }, token);

    const shot = async (name) => {
        const file = path.join(outDir, name);
        await page.screenshot({ path: file });
        console.log('shot:', name);
    };
    const goto = async (url) => {
        await page.goto(url, { waitUntil: 'domcontentloaded', timeout: 60000 });
        await sleep(1500);
    };
    const waitText = async (text, timeout = 45000) => {
        await page.waitForFunction(
            (t) => document.body && document.body.innerText.includes(t),
            { timeout },
            text
        );
    };

    // 02 监控总览（仪表盘）
    await goto(base + '/');
    await waitText('演示商城首页');
    await sleep(2500);
    await shot('02-监控总览.png');

    // 03 添加监控
    await goto(base + '/add');
    await sleep(2500);
    await shot('03-添加监控.png');

    // 04 监控详情（响应时间曲线 + 心跳条）
    await goto(base + '/dashboard/' + monitorId);
    await waitText('演示商城首页');
    await sleep(3000);
    await shot('04-监控详情.png');

    // 05 通知设置（渠道列表）
    await goto(base + '/settings/notifications');
    await sleep(3000);
    await shot('05-通知设置.png');

    // 06 公开状态页（无 slug 时退到监控列表）
    if (slug && slug !== '-') {
        await goto(base + '/status/' + slug);
        try { await waitText('服务状态总览', 30000); } catch (e) { console.warn('状态页文本等待超时，照常截图'); }
        await sleep(2000);
        await shot('06-服务状态页.png');
    } else {
        await goto(base + '/list');
        await sleep(2500);
        await shot('06-监控列表.png');
    }

    await browser.close();
    console.log('shots done');
})().catch((e) => {
    console.error('SHOTS FAILED:', e.message);
    process.exit(1);
});
