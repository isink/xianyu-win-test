// 网站可用性监控工作台 商品图灌数据脚本（在本机/云机对刚启动的服务执行）
// 用法: node seed.js <baseUrl> <appDir> <username> <password> <demoPageUrl>
// 流程: socket 连接 -> needSetup 时建管理员 -> login 拿 JWT -> 加演示监控 ->
//       等心跳攒够 -> 建公开状态页 -> 输出 JSON {token, monitorIds, statusSlug}
// 演示数据全部虚构/本地，仅用于商品图拍摄，不随交付包出货。
const path = require('path');
const { io } = require(path.join(process.argv[3], 'node_modules', 'socket.io-client'));

const base = process.argv[2];
const username = process.argv[4];
const password = process.argv[5];
const demoUrl = process.argv[6];

const emit = (sock, ...args) =>
    new Promise((resolve, reject) => {
        let timeoutMs = 30000;
        if (typeof args[args.length - 1] === 'object' && args[args.length - 1] && args[args.length - 1].__timeoutMs) {
            timeoutMs = args.pop().__timeoutMs;
        }
        const to = setTimeout(() => reject(new Error('emit timeout: ' + args[0])), timeoutMs);
        sock.emit(...args, (res) => {
            clearTimeout(to);
            resolve(res);
        });
    });
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function monitorBase(extra) {
    return Object.assign(
        {
            type: 'http',
            name: '',
            parent: null,
            url: 'https://',
            method: 'GET',
            interval: 20,
            retryInterval: 20,
            resendInterval: 0,
            maxretries: 3,
            notificationIDList: {},
            accepted_statuscodes: ['200-299'],
            conditions: [],
            kafkaProducerBrokers: [],
            kafkaProducerSaslOptions: { mechanism: 'None' },
            rabbitmqNodes: [],
        },
        extra
    );
}

(async () => {
    const socket = io(base, { transports: ['websocket', 'polling'], timeout: 20000 });
    await new Promise((resolve, reject) => {
        socket.on('connect', resolve);
        socket.on('connect_error', reject);
        setTimeout(() => reject(new Error('connect timeout')), 30000);
    });
    console.log('socket connected');

    // 服务端在连接回调里异步注册 handler，刚启动时 emit 可能早于注册被丢弃
    // （云机首启忙于建库迁移时实测丢过）——needSetup 带重试直到应答。
    let needSetup;
    for (let i = 0; i < 24; i++) {
        try {
            needSetup = await emit(socket, 'needSetup', { __timeoutMs: 8000 });
            break;
        } catch (e) {
            console.log(`needSetup 第 ${i + 1} 次未应答，重试…`);
            await sleep(4000);
        }
    }
    if (needSetup === undefined) throw new Error('needSetup 始终无应答');
    console.log('needSetup =', needSetup);
    if (needSetup) {
        const res = await emit(socket, 'setup', username, password);
        console.log('setup ->', JSON.stringify(res));
        if (!res.ok) throw new Error('setup failed: ' + res.msg);
    }

    const loginRes = await emit(socket, 'login', { username, password, token: '' });
    if (!loginRes.ok) throw new Error('login failed: ' + JSON.stringify(loginRes));
    const token = loginRes.token;
    console.log('login ok, token len', token && token.length);

    const monitors = [
        monitorBase({ name: '演示商城首页', url: demoUrl, interval: 20 }),
        monitorBase({ name: '公司官网首页', url: 'https://example.com/', interval: 30 }),
        monitorBase({ name: '备用线路（演示下线）', url: 'http://127.0.0.1:9999/', interval: 20 }),
        monitorBase({ name: '本机网关连通性', type: 'ping', hostname: '127.0.0.1', url: undefined, interval: 20 }),
    ];
    const ids = [];
    for (const m of monitors) {
        if (m.url === undefined) delete m.url;
        const res = await emit(socket, 'add', m);
        console.log('add', m.name, '->', JSON.stringify(res));
        if (!res.ok) throw new Error('add monitor failed: ' + res.msg);
        ids.push(res.monitorID);
    }

    // 等心跳：监听 heartbeat 事件，直到每个监控至少 3 条或超时
    const beats = {};
    socket.on('heartbeat', (hb) => {
        if (hb && hb.monitorID) {
            beats[hb.monitorID] = (beats[hb.monitorID] || 0) + 1;
        }
    });
    const deadline = Date.now() + 180000;
    while (Date.now() < deadline) {
        const done = ids.every((id) => (beats[id] || 0) >= 3);
        if (done) break;
        await sleep(3000);
    }
    console.log('heartbeats:', JSON.stringify(beats));

    // 公开状态页（失败不致命，截图脚本有兜底）
    let slug = 'demo';
    try {
        const sp = await emit(socket, 'addStatusPage', '服务状态总览', slug);
        console.log('addStatusPage ->', JSON.stringify(sp));
        const page = await emit(socket, 'getStatusPage', slug);
        const config = page.config || {};
        config.title = '服务状态总览';
        config.published = true;
        config.logo = config.icon || '/icon.svg';
        const imgArg = config.icon || '/icon.svg';
        const groups = [{ name: '核心服务', monitorList: ids.map((id) => ({ id })) }];
        const saved = await emit(socket, 'saveStatusPage', slug, config, imgArg, groups);
        console.log('saveStatusPage ->', JSON.stringify(saved));
        if (!saved.ok) slug = '';
    } catch (e) {
        console.log('status page failed (non-fatal):', e.message);
        slug = '';
    }

    console.log('SEED_RESULT ' + JSON.stringify({ token, monitorIds: ids, statusSlug: slug, beats }));
    socket.close();
    process.exit(0);
})().catch((e) => {
    console.error('SEED FAILED:', e.message);
    process.exit(1);
});
