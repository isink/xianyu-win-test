// 网页更新监控工作台 Tauri 壳
// 逻辑：setup 时从资源目录定位 PyInstaller 打包的监控服务（monitor-svc.exe），
// 用 std::process::Command 拉起：
//   -h 127.0.0.1 -p <port> -d <app_data_dir>/datastore -C
//   环境变量 DISABLE_VERSION_CHECK=yes（关上游版本检查外联）
//           LLM_FEATURES_DISABLED=1（关未随包的 LLM 功能入口）
// port 先探 5000，被占顺延 5000..=5010，再不行取系统空闲端口；
// 健康检查（GET / 返回 200/302）通过后把主窗口导航到 http://127.0.0.1:<port>/；
// 主窗口关闭 / 应用退出时 kill 服务进程（onedir 单进程，kill 即干净停服）。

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
                v.push(dir.join("wangye-jiankong.log"));
            }
        }
        v.push(std::env::temp_dir().join("wangye-jiankong.log"));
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
                log(&format!("killing svc ({why})"));
                let _ = child.kill();
                let _ = child.wait();
            }
        }
        None => log("state NOT found in kill_svc"),
    }
}

/// 探测可用端口：优先 5000，顺延到 5010，最后让系统分配。
fn pick_port() -> u16 {
    for port in 5000..=5010u16 {
        if TcpListener::bind(("127.0.0.1", port)).is_ok() {
            return port;
        }
    }
    TcpListener::bind(("127.0.0.1", 0))
        .and_then(|l| l.local_addr())
        .map(|a| a.port())
        .unwrap_or(5000)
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

            // 数据目录：app_data_dir/datastore
            let root = app
                .path()
                .app_data_dir()
                .expect("cannot resolve app_data_dir");
            let data_dir = root.join("datastore");
            std::fs::create_dir_all(&data_dir)?;
            log(&format!("data root: {}", root.display()));

            // 定位服务 exe：resource_dir/monitor-app/monitor-svc.exe
            let resource_dir = app
                .path()
                .resource_dir()
                .expect("cannot resolve resource_dir");
            let svc_exe = resource_dir.join("monitor-app").join("monitor-svc.exe");
            log(&format!("svc exe: {} (exists: {})", svc_exe.display(), svc_exe.exists()));

            let port = pick_port();
            log(&format!("chosen port: {port}"));

            let mut cmd = Command::new(&svc_exe);
            cmd.args([
                "-h",
                "127.0.0.1",
                "-p",
                &port.to_string(),
                "-d",
                data_dir.to_string_lossy().as_ref(),
                "-C",
            ])
            .env("DISABLE_VERSION_CHECK", "yes")
            .env("LLM_FEATURES_DISABLED", "1")
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
            let mut child = cmd.spawn().expect("failed to spawn monitor-svc");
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

            // 健康检查 → 导航主窗口（冻结版 Python 服务冷启动较慢，给 120 秒）
            let nav_handle = handle.clone();
            std::thread::spawn(move || {
                for i in 0..240 {
                    if health_ok(port) {
                        log(&format!("health ok after {} tries, navigating", i + 1));
                        if let Some(win) = nav_handle.get_webview_window("main") {
                            let url = format!("http://127.0.0.1:{port}/");
                            if let Ok(u) = url.parse() {
                                let _ = win.navigate(u);
                                log(&format!("navigated to {url}"));
                            }
                        }
                        return;
                    }
                    std::thread::sleep(Duration::from_millis(500));
                }
                log("health check timed out (120s)");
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
