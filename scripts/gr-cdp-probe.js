// 数据表格工作台 CDP 探针（云机截图 job 用）：启动 Edge headless（远程调试），
// 导航到目标页，轮询客户端启动状态（加载标识消失 = 启动完成），收集控制台与
// 失败请求，最后用 CDP 截图。用法:
//   node gr-cdp-probe.js <edgeExe> <url> <outPng> <waitSec>
// 退出码 0 = 已启动并截图；1 = 超时未启动（仍会截图当前状态供诊断）。
const { spawn } = require("child_process");
const fs = require("fs");
const os = require("os");
const path = require("path");

const [edgeExe, url, outPng, waitSecArg, preUrl] = process.argv.slice(2);
const WAIT_SEC = parseInt(waitSecArg || "150", 10);
const PORT = 9223 + Math.floor(Math.random() * 200);

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function fetchJson(u) {
  const res = await fetch(u);
  if (!res.ok) { throw new Error("fetch " + u + " -> " + res.status); }
  return res.json();
}

(async () => {
  const profile = fs.mkdtempSync(path.join(os.tmpdir(), "edge-gr-probe-"));
  const edge = spawn(edgeExe, [
    "--headless=new", "--disable-gpu", "--no-sandbox", "--hide-scrollbars",
    `--remote-debugging-port=${PORT}`, `--user-data-dir=${profile}`,
    "--window-size=1440,900", "about:blank",
  ], { stdio: "ignore" });
  let ws;
  try {
    // 等调试端点就绪并找到页面 target
    let target = null;
    for (let i = 0; i < 30 && !target; i++) {
      await sleep(1000);
      try {
        const list = await fetchJson(`http://127.0.0.1:${PORT}/json/list`);
        target = list.find((t) => t.type === "page");
      } catch { /* 端点未就绪 */ }
    }
    if (!target) { throw new Error("找不到 Edge 页面 target"); }

    ws = new WebSocket(target.webSocketDebuggerUrl);
    await new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; });
    let seq = 0;
    const pending = new Map();
    const events = [];
    ws.onmessage = (ev) => {
      const msg = JSON.parse(ev.data);
      if (msg.id && pending.has(msg.id)) {
        const { resolve, reject } = pending.get(msg.id);
        pending.delete(msg.id);
        if (msg.error) { reject(new Error(JSON.stringify(msg.error))); } else { resolve(msg.result); }
      } else if (msg.method) {
        events.push(msg);
        if (msg.method === "Runtime.consoleAPICalled") {
          const args = (msg.params.args || []).map((a) => a.value ?? a.description ?? "").join(" ");
          console.log("[console]", msg.params.type, String(args).slice(0, 300));
        } else if (msg.method === "Runtime.exceptionThrown") {
          console.log("[exception]", JSON.stringify(msg.params.exceptionDetails).slice(0, 500));
        } else if (msg.method === "Network.requestWillBeSent") {
          // 只记录，失败在 loadingFinished/failed 里看
        } else if (msg.method === "Network.loadingFailed") {
          console.log("[netfail]", msg.params.errorText, String(msg.params.type));
        }
      }
    };
    const send = (method, params = {}) => new Promise((resolve, reject) => {
      const id = ++seq;
      pending.set(id, { resolve, reject });
      ws.send(JSON.stringify({ id, method, params }));
    });

    await send("Page.enable");
    await send("Runtime.enable");
    await send("Network.enable");
    const waitBoot = async (label) => {
      const dl = Date.now() + WAIT_SEC * 1000;
      let st = null;
      while (Date.now() < dl) {
        await sleep(5000);
        try {
          const r = await send("Runtime.evaluate", {
            expression: `JSON.stringify({
              title: document.title,
              logoGone: !document.querySelector('#grist-logo-wrapper'),
              text: (document.body && document.body.innerText || '').slice(0, 160).replace(/\\s+/g, ' ')
            })`,
            returnByValue: true,
          });
          st = JSON.parse(r.result.value);
          console.log(`[state ${label}]`, JSON.stringify(st));
          if (st.logoGone && st.text && st.text.length > 0) { return st; }
        } catch (e) {
          console.log("[eval err]", String(e).slice(0, 200));
        }
      }
      return st;
    };
    if (preUrl) {
      // 先过一趟免密登录（建会话并跳回首页），同一浏览器配置里再进目标页
      console.log("=== PRE-NAV", preUrl);
      await send("Page.navigate", { url: preUrl });
      await waitBoot("pre");
    }
    await send("Page.navigate", { url });

    const lastState = await waitBoot("main");
    const booted = !!(lastState && lastState.logoGone && lastState.text && lastState.text.length > 0);
    console.log(booted ? "PROBE_BOOTED" : "PROBE_TIMEOUT", "lastState:", JSON.stringify(lastState));

    // 关掉新手导览浮窗，让截图露出表格本体：浮窗渲染比首屏稍晚，轮询找关闭钮；
    // 找不到就按浮窗卡片（带「下一个/Next」按钮的卡片）右上角坐标点关闭。
    try {
      let dismissed = "not-found";
      for (let i = 0; i < 6 && dismissed === "not-found"; i++) {
        const r = await send("Runtime.evaluate", {
          expression: `(() => {
            const el = document.querySelector('[data-test-id="close"], [data-testid="close"]');
            if (el) { el.click(); return 'clicked-selector'; }
            const btns = [...document.querySelectorAll('button, a, div')];
            const nextBtn = btns.find(b => /^(下一个|Next)$/.test((b.textContent || '').trim()));
            if (nextBtn) {
              let card = nextBtn;
              for (let k = 0; k < 6 && card; k++) {
                card = card.parentElement;
                if (card && card.querySelectorAll('p, div').length > 2) {
                  const rect = card.getBoundingClientRect();
                  if (rect.width > 200 && rect.height > 80) {
                    return JSON.stringify({ card: [rect.right - 22, rect.top + 22] });
                  }
                }
              }
            }
            return 'not-found';
          })()`,
          returnByValue: true,
        });
        const val = r.result && r.result.value;
        if (val === "clicked-selector") {
          dismissed = val;
        } else if (val && val.startsWith("{")) {
          const pt = JSON.parse(val).card;
          await send("Input.dispatchMouseEvent", { type: "mousePressed", x: pt[0], y: pt[1], button: "left", clickCount: 1 });
          await send("Input.dispatchMouseEvent", { type: "mouseReleased", x: pt[0], y: pt[1], button: "left", clickCount: 1 });
          dismissed = "clicked-coords";
        }
        if (dismissed === "not-found") { await sleep(2000); }
      }
      console.log("[tour dismiss]", dismissed);
      await sleep(1500);
    } catch (e) {
      console.log("[tour dismiss err]", String(e).slice(0, 200));
    }

    const shot = await send("Page.captureScreenshot", { format: "png" });
    fs.writeFileSync(outPng, Buffer.from(shot.data, "base64"));
    console.log("screenshot bytes:", fs.statSync(outPng).size);
    process.exit(booted ? 0 : 1);
  } finally {
    try { if (ws) { ws.close(); } } catch { /* ignore */ }
    try { edge.kill(); } catch { /* ignore */ }
  }
})().catch((e) => { console.error("PROBE ERROR", e); process.exit(2); });
