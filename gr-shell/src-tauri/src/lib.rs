// 数据表格工作台 Tauri 壳
// 逻辑：setup 时从资源目录定位随包的 Node 运行时与应用树
// （grist-app/node.exe + grist-app/_build/stubs/app/server/server.js），用
// std::process::Command 拉起：
//   node.exe _build/stubs/app/server/server.js
//   工作目录 = grist-app 目录；NODE_PATH 与入口脚本全用相对路径（避开中文安装
//   路径下 argv/env 的 ANSI 转码问题，同 kr 品教训）。
//   环境变量 PORT=<port>（先探 8484，被占顺延 8484..=8493，再不行取系统空闲端口）
//           GRIST_HOST=127.0.0.1（只监听本机）
//           GRIST_DATA_DIR=<app_data_dir>/data（文档与主库只落本机自有目录）
//           不设 GRIST_SINGLE_USER（实测教训：该模式下官方把用户中间件置空，
//             网页首页 /api/orgs 永远「user not known」、界面停在访问被拒绝页，
//             只有按文件名直开文档可用，买家建不了文档。改走官方 MinimalLogin
//             免密登录：壳导航先过 /signin 自动以默认用户建会话再跳回首页，
//             买家全程无感、无密码，工作区/建文档/公式全功能可用）
//           GRIST_IN_SERVICE=true（关键：新版 Grist 首启有 /boot 装机门，
//             不设此项买家打开就是输 boot key 的设置页；设后跳过装机门）
//           TYPEORM_DATABASE=<app_data_dir>/data/home.sqlite3（主库落数据目录，
//             不落安装目录，重装不丢设置）
//           GRIST_SANDBOX_FLAVOR=pyodide + GRIST_PYODIDE_SKIP_DENO=1
//             （公式引擎跑在随包 Node 的 WASM Python 里，买家机免装 Python/Deno）
//           GRIST_TELEMETRY_LEVEL=off（关遥测）
//           GRIST_PAGE_TITLE_SUFFIX=" - 数据表格工作台"
//           GRIST_HIDE_UI_ELEMENTS=<赞助/计费/多站点等单机版无用入口>
// 健康检查（GET / 返回 200/301/302/303 均算就绪）通过后把主窗口导航到
// http://127.0.0.1:<port>/signin（MinimalLogin 在此自动建会话并 302 跳回
// 个人工作区首页）；主窗口关闭 / 应用退出时用 taskkill /T 杀掉整个
// 服务进程树（主服务还会派生公式引擎子进程，只杀主进程会留孤儿）。

use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::process::{Child, Command, Stdio};
use std::sync::Mutex;
use std::time::Duration;

use tauri::{Manager, WindowEvent};

struct SvcState(Mutex<Option<Child>>);

fn log(msg: &str) {
    println!("[shell] {msg}");
    use std::io::Write as _;
    let _ = std::io::stdout().flush();
    static LOG_PATHS: std::sync::OnceLock<Vec<std::path::PathBuf>> = std::sync::OnceLock::new();
    let paths = LOG_PATHS.get_or_init(|| {
        let mut v = Vec::new();
        if let Ok(exe) = std::env::current_exe() {
            if let Some(dir) = exe.parent() {
                v.push(dir.join("biaoge-gongzuotai.log"));
            }
        }
        v.push(std::env::temp_dir().join("biaoge-gongzuotai.log"));
        v
    });
    for path in paths {
        if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(path) {
            let _ = writeln!(f, "[shell] {msg}");
        }
    }
}

fn kill_svc(app: &tauri::AppHandle, why: &str) {
    log(&format!("kill_svc called ({why})"));
    match app.try_state::<SvcState>() {
        Some(state) => {
            let taken = state.0.lock().unwrap().take();
            log(&format!("state found, child present: {}", taken.is_some()));
            if let Some(mut child) = taken {
                let pid = child.id();
                log(&format!("killing svc tree pid={pid} ({why})"));
                // 杀整个进程树：主服务会派生公式引擎（pyodide）子进程。
                let _ = Command::new("taskkill")
                    .args(["/PID", &pid.to_string(), "/T", "/F"])
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .status();
                let _ = child.kill();
                let _ = child.wait();
            }
        }
        None => log("state NOT found in kill_svc"),
    }
}

/// 探测可用端口：优先 8484，顺延到 8493，最后让系统分配。
fn pick_port() -> u16 {
    for port in 8484..=8493u16 {
        if TcpListener::bind(("127.0.0.1", port)).is_ok() {
            return port;
        }
    }
    TcpListener::bind(("127.0.0.1", 0))
        .and_then(|l| l.local_addr())
        .map(|a| a.port())
        .unwrap_or(8484)
}

/// 裸 TCP 发一次 HTTP GET，判断服务是否已响应（200/301/302/303 均算就绪）。
fn health_ok(port: u16) -> bool {
    let mut stream = match TcpStream::connect_timeout(
        &std::net::SocketAddr::from((std::net::Ipv4Addr::LOCALHOST, port)),
        Duration::from_millis(800),
    ) {
        Ok(s) => s,
        Err(_) => return false,
    };
    let _ = stream.set_read_timeout(Some(Duration::from_millis(800)));
    let _ = stream.set_write_timeout(Some(Duration::from_millis(800)));
    if stream
        .write_all(b"GET / HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n")
        .is_err()
    {
        return false;
    }
    let mut buf = [0u8; 128];
    match stream.read(&mut buf) {
        Ok(n) if n > 0 => {
            let head = String::from_utf8_lossy(&buf[..n]);
            head.contains(" 200") || head.contains(" 301") || head.contains(" 302") || head.contains(" 303")
        }
        _ => false,
    }
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    log("run() entered");
    let app = tauri::Builder::default()
        .manage(SvcState(Mutex::new(None)))
        .setup(|app| {
            let handle = app.handle().clone();

            // 数据目录：app_data_dir/data
            let root = app
                .path()
                .app_data_dir()
                .expect("cannot resolve app_data_dir");
            let data_dir = root.join("data");
            std::fs::create_dir_all(&data_dir)?;
            log(&format!("data root: {}", root.display()));

            // 定位服务：resource_dir/grist-app/node.exe + _build/stubs/app/server/server.js
            let resource_dir = app
                .path()
                .resource_dir()
                .expect("cannot resolve resource_dir");
            let app_dir = resource_dir.join("grist-app");
            let node_exe = app_dir.join("node.exe");
            log(&format!(
                "node exe: {} (exists: {})",
                node_exe.display(),
                node_exe.exists()
            ));

            let port = pick_port();
            log(&format!("chosen port: {port}"));
            // 品牌清扫：上游默认把帮助中心/联系支持/网络研讨会/改进问卷地址与支持邮箱
            // 指向官方域名，全部改指本机服务自身（页面配置 JSON 零原厂域名露出）
            let local_origin = format!("http://127.0.0.1:{port}");

            let mut cmd = Command::new(&node_exe);
            cmd.arg("_build/stubs/app/server/server.js")
                .current_dir(&app_dir)
                .env("NODE_PATH", "_build;_build\\ext;_build\\stubs;ext\\node_modules")
                .env("PORT", port.to_string())
                .env("GRIST_HOST", "127.0.0.1")
                .env("GRIST_DATA_DIR", data_dir.to_string_lossy().as_ref())
                .env("GRIST_IN_SERVICE", "true")
                .env("TYPEORM_DATABASE", data_dir.join("home.sqlite3").to_string_lossy().as_ref())
                .env("GRIST_SERVE_SAME_ORIGIN", "true")
                .env("GRIST_SANDBOX_FLAVOR", "pyodide")
                .env("GRIST_PYODIDE_SKIP_DENO", "1")
                .env("GRIST_TELEMETRY_LEVEL", "off")
                .env("GRIST_HELP_CENTER", local_origin.as_str())
                .env("GRIST_CONTACT_SUPPORT_URL", local_origin.as_str())
                .env("GRIST_WEBINARS_URL", local_origin.as_str())
                .env("GRIST_HELP_US_IMPROVE_SURVEY_URL", local_origin.as_str())
                .env("GRIST_SUPPORT_EMAIL", "support@localhost")
                .env("GRIST_PAGE_TITLE_SUFFIX", " - 数据表格工作台")
                .env(
                    "GRIST_HIDE_UI_ELEMENTS",
                    "supportGrist,billing,createSite,multiSite,multiAccounts,importFromAirtable,sendToDrive",
                )
                .stdout(Stdio::piped())
                .stderr(Stdio::piped());
            let mut child = cmd.spawn().expect("failed to spawn node service");
            log("svc spawned");

            // 转发服务输出到壳日志
            if let Some(out) = child.stdout.take() {
                std::thread::spawn(move || {
                    for line in BufReader::new(out).lines() {
                        match line {
                            Ok(l) => log(&format!("[svc] {}", l.trim_end())),
                            Err(_) => break,
                        }
                    }
                });
            }
            if let Some(err) = child.stderr.take() {
                std::thread::spawn(move || {
                    for line in BufReader::new(err).lines() {
                        match line {
                            Ok(l) => log(&format!("[svc!] {}", l.trim_end())),
                            Err(_) => break,
                        }
                    }
                });
            }

            if let Some(state) = handle.try_state::<SvcState>() {
                *state.0.lock().unwrap() = Some(child);
                log("svc child stored in state");
            } else {
                log("WARNING: SvcState not found at setup");
            }

            // 健康检查 → 导航主窗口（Node 服务首启含建库迁移，给 180 秒）
            let nav_handle = handle.clone();
            std::thread::spawn(move || {
                for i in 0..360 {
                    if health_ok(port) {
                        log(&format!("health ok after {} tries, navigating", i + 1));
                        if let Some(win) = nav_handle.get_webview_window("main") {
                            let url = format!("http://127.0.0.1:{port}/signin");
                            if let Ok(u) = url.parse() {
                                let _ = win.navigate(u);
                                log(&format!("navigated to {url}"));
                            }
                        }
                        return;
                    }
                    std::thread::sleep(Duration::from_millis(500));
                }
                log("health check timed out (180s)");
            });

            Ok(())
        })
        .on_window_event(|window, event| {
            if let WindowEvent::CloseRequested { .. } = event {
                log(&format!("CloseRequested on window '{}'", window.label()));
                if window.label() == "main" {
                    kill_svc(window.app_handle(), "window CloseRequested");
                }
            }
        })
        .build(tauri::generate_context!())
        .expect("error while building tauri application");
    log("build() done, entering run loop");

    app.run(|handle, event| {
        match event {
            tauri::RunEvent::ExitRequested { .. } => log("RunEvent::ExitRequested seen"),
            tauri::RunEvent::Exit => {
                log("RunEvent::Exit seen");
                kill_svc(handle, "RunEvent::Exit");
            }
            _ => {}
        }
    });
}
