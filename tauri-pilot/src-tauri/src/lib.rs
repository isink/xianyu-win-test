// ExpenseOwl Tauri 壳（试点）
// 逻辑：setup 时把 ExpenseOwl 单二进制作为 sidecar 拉起，
//   -config/-data 指向 Tauri app_data_dir 下的 config/ 与 data/；
//   -listen 127.0.0.1:<port>，port 先探 8080，被占则顺延，仍不行取系统空闲端口；
// 健康检查 /api/health 通过后把主窗口导航到 http://127.0.0.1:<port>/；
// 主窗口关闭时 kill sidecar（sidecar 为单进程，无子进程，kill 本进程即干净停服）。

use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::Mutex;
use std::time::Duration;

use tauri::{Manager, WindowEvent};
use tauri_plugin_shell::process::{CommandChild, CommandEvent};
use tauri_plugin_shell::ShellExt;

struct SidecarState(Mutex<Option<CommandChild>>);

fn log(msg: &str) {
    println!("[pilot] {msg}");
    use std::io::Write as _;
    let _ = std::io::stdout().flush();
    // 同步落文件：Windows release 是 GUI 子系统、没有控制台，
    // 云机冒烟靠文件定位壳内问题。写两个位置：exe 同目录（路径确定，
    // 冒烟脚本可直接 tail）与 %TEMP%（兜底）。
    static LOG_PATHS: std::sync::OnceLock<Vec<std::path::PathBuf>> = std::sync::OnceLock::new();
    let paths = LOG_PATHS.get_or_init(|| {
        let mut v = Vec::new();
        if let Ok(exe) = std::env::current_exe() {
            if let Some(dir) = exe.parent() {
                v.push(dir.join("expenseowl-pilot.log"));
            }
        }
        v.push(std::env::temp_dir().join("expenseowl-pilot.log"));
        v
    });
    for path in paths {
        if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(path) {
            let _ = writeln!(f, "[pilot] {msg}");
        }
    }
}

fn kill_sidecar(app: &tauri::AppHandle, why: &str) {
    log(&format!("kill_sidecar called ({why})"));
    match app.try_state::<SidecarState>() {
        Some(state) => {
            let taken = state.0.lock().unwrap().take();
            log(&format!("state found, child present: {}", taken.is_some()));
            if let Some(child) = taken {
                log(&format!("killing sidecar ({why})"));
                let _ = child.kill();
            }
        }
        None => log("state NOT found in kill_sidecar"),
    }
}

/// 探测可用端口：优先 8080，顺延到 8090，最后让系统分配。
fn pick_port() -> u16 {
    for port in 8080..=8090u16 {
        if TcpListener::bind(("127.0.0.1", port)).is_ok() {
            return port;
        }
    }
    TcpListener::bind(("127.0.0.1", 0))
        .and_then(|l| l.local_addr())
        .map(|a| a.port())
        .unwrap_or(8080)
}

/// 裸 TCP 发一次 HTTP GET，判断 /api/health 是否 200。
fn health_ok(port: u16) -> bool {
    let addr = ("127.0.0.1", port);
    let mut stream = match TcpStream::connect_timeout(
        &std::net::SocketAddr::from((std::net::Ipv4Addr::LOCALHOST, port)),
        Duration::from_millis(800),
    ) {
        Ok(s) => s,
        Err(_) => return false,
    };
    let _ = addr;
    let _ = stream.set_read_timeout(Some(Duration::from_millis(800)));
    let _ = stream.set_write_timeout(Some(Duration::from_millis(800)));
    if stream
        .write_all(b"GET /api/health HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n")
        .is_err()
    {
        return false;
    }
    let mut buf = [0u8; 128];
    match stream.read(&mut buf) {
        Ok(n) if n > 0 => {
            let head = String::from_utf8_lossy(&buf[..n]);
            head.contains(" 200")
        }
        _ => false,
    }
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    log("run() entered");
    let app = tauri::Builder::default()
        .plugin(tauri_plugin_shell::init())
        .manage(SidecarState(Mutex::new(None)))
        .setup(|app| {
            let handle = app.handle().clone();

            // 数据目录：app_data_dir/config 与 app_data_dir/data
            let root = app
                .path()
                .app_data_dir()
                .expect("cannot resolve app_data_dir");
            let config_dir = root.join("config");
            let data_dir = root.join("data");
            std::fs::create_dir_all(&config_dir)?;
            std::fs::create_dir_all(&data_dir)?;
            log(&format!("data root: {}", root.display()));

            let port = pick_port();
            log(&format!("chosen port: {port}"));

            let listen = format!("127.0.0.1:{port}");
            let sidecar = app
                .shell()
                .sidecar("expenseowl-svc")
                .expect("sidecar 'expenseowl' not configured")
                .args([
                    "-config",
                    config_dir.to_string_lossy().as_ref(),
                    "-data",
                    data_dir.to_string_lossy().as_ref(),
                    "-listen",
                    listen.as_str(),
                ]);
            let (mut rx, child) = sidecar.spawn().expect("failed to spawn sidecar");
            log("sidecar spawned");

            // 保存 child 以便关窗时 kill
            if let Some(state) = handle.try_state::<SidecarState>() {
                *state.0.lock().unwrap() = Some(child);
                log("sidecar child stored in state");
            } else {
                log("WARNING: SidecarState not found at setup");
            }

            // 转发 sidecar 输出到壳日志（首启 setup_token 会出现在这里）
            tauri::async_runtime::spawn(async move {
                while let Some(event) = rx.recv().await {
                    match event {
                        CommandEvent::Stdout(line) => {
                            log(&format!("[svc] {}", String::from_utf8_lossy(&line).trim_end()));
                        }
                        CommandEvent::Stderr(line) => {
                            log(&format!("[svc!] {}", String::from_utf8_lossy(&line).trim_end()));
                        }
                        CommandEvent::Terminated(payload) => {
                            log(&format!("[svc] terminated: {:?}", payload.code));
                            break;
                        }
                        _ => {}
                    }
                }
            });

            // 健康检查 → 导航主窗口
            let nav_handle = handle.clone();
            std::thread::spawn(move || {
                for i in 0..60 {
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
                log("health check timed out (30s)");
            });

            Ok(())
        })
        .on_window_event(|window, event| {
            if let WindowEvent::CloseRequested { .. } = event {
                log(&format!("CloseRequested on window '{}'", window.label()));
                if window.label() == "main" {
                    kill_sidecar(window.app_handle(), "window CloseRequested");
                }
            }
        })
        .build(tauri::generate_context!())
        .expect("error while building tauri application");
    log("build() done, entering run loop");

    app.run(|handle, event| {
        // 兜底：应用退出事件（关窗/退出菜单/系统关机）统一再 kill 一次
        match event {
            tauri::RunEvent::ExitRequested { .. } => log("RunEvent::ExitRequested seen"),
            tauri::RunEvent::Exit => {
                log("RunEvent::Exit seen");
                kill_sidecar(handle, "RunEvent::Exit");
            }
            _ => {}
        }
    });
}
