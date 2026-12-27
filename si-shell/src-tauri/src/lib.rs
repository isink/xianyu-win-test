// 报价单工作台 Tauri 壳
// 逻辑：setup 时从资源目录定位随包的 PHP 运行时与应用本体
// （si-app/php/php.exe + si-app/public/index.php），用 std::process::Command 拉起：
//   php.exe -n -d zend_extension=php_opcache.dll -d extension=...（扩展集见下方，只给文件名）
//           -S 127.0.0.1:<port> -t public router.php
//   工作目录 = si-app 目录（路径一律相对/ASCII-only，原因见 run() 内的注释）
//   环境变量 SOLIDINVOICE_ENV=prod、SOLIDINVOICE_DEBUG=0、SOLIDINVOICE_LOCALE=zh_CN
//           SOLIDINVOICE_CONFIG_DIR=<app_data_dir>（数据库与安装配置只落本机自有目录）
//           SOLIDINVOICE_ENABLE_TELEMETRY=0、SOLIDINVOICE_AFFILIATE_PROGRAM_ENABLED=0
// 端口先探 8765，被占顺延 8765..=8775，再不行取系统空闲端口。
// 健康检查（GET / 返回 200/301/302/303 均算就绪，未安装时是跳安装向导的 302）
// 通过后把主窗口导航到 http://127.0.0.1:<port>/；主窗口关闭 / 应用退出时 kill 服务进程。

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
                v.push(dir.join("baojia-gongzuotai.log"));
            }
        }
        v.push(std::env::temp_dir().join("baojia-gongzuotai.log"));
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

/// 探测可用端口：优先 8765，顺延到 8775，最后让系统分配。
fn pick_port() -> u16 {
    for port in 8765..=8775u16 {
        if TcpListener::bind(("127.0.0.1", port)).is_ok() {
            return port;
        }
    }
    TcpListener::bind(("127.0.0.1", 0))
        .and_then(|l| l.local_addr())
        .map(|a| a.port())
        .unwrap_or(8765)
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

/// 随包 PHP 需要启用的扩展（与云机装配阶段 php -m 校验清单保持一致）。
const PHP_EXTS: [&str; 15] = [
    "php_curl.dll",
    "php_gd.dll",
    "php_intl.dll",
    "php_mbstring.dll",
    "php_openssl.dll",
    "php_pdo_sqlite.dll",
    "php_sqlite3.dll",
    "php_soap.dll",
    "php_sockets.dll",
    "php_xsl.dll",
    "php_zip.dll",
    "php_exif.dll",
    "php_fileinfo.dll",
    "php_bcmath.dll",
    "php_sodium.dll",
];

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    log("run() entered");
    let app = tauri::Builder::default()
        .manage(SvcState(Mutex::new(None)))
        .setup(|app| {
            let handle = app.handle().clone();

            // 数据目录：app_data_dir 本身就是 SOLIDINVOICE_CONFIG_DIR
            // （其下 db/ 放 SQLite 库，config.*.php 是安装 vault）。
            let root = app
                .path()
                .app_data_dir()
                .expect("cannot resolve app_data_dir");
            std::fs::create_dir_all(&root)?;
            log(&format!("config root: {}", root.display()));

            // 定位服务：resource_dir/si-app/php/php.exe + public/index.php
            let resource_dir = app
                .path()
                .resource_dir()
                .expect("cannot resolve resource_dir");
            let app_dir = resource_dir.join("si-app");
            let php_exe = app_dir.join("php").join("php.exe");
            log(&format!(
                "php exe: {} (exists: {})",
                php_exe.display(),
                php_exe.exists()
            ));

            let port = pick_port();
            log(&format!("chosen port: {port}"));

            // ⚠️ Windows + 中文安装路径（%LOCALAPPDATA%\报价单工作台\…）下，
            // 凡经 argv 传给 php.exe 的绝对路径都会被 PHP 按 ANSI 代码页转码损坏
            // （中文变 ????，扩展 DLL 与 router 全部打不开，run 52057599511 实证）。
            // 对策：argv 只出现纯 ASCII——extension 只给文件名（PHP 按 exe 所在目录
            // 推导默认 extension_dir=<php>\ext，宽字符路径内部解析无损），
            // docroot 与 router 给相对路径，靠 current_dir 解析。
            let mut cmd = Command::new(&php_exe);
            cmd.arg("-n")
                .arg("-d")
                .arg("extension_dir=php\\ext")
                .arg("-d")
                .arg("zend_extension=php_opcache.dll")
                .arg("-d")
                .arg("opcache.enable_cli=1");
            for ext in PHP_EXTS {
                cmd.arg("-d").arg(format!("extension={ext}"));
            }
            cmd.arg("-S")
                .arg(format!("127.0.0.1:{port}"))
                .arg("-t")
                .arg("public")
                .arg("router.php")
                .current_dir(&app_dir)
                .env("SOLIDINVOICE_ENV", "prod")
                .env("SOLIDINVOICE_DEBUG", "0")
                .env("SOLIDINVOICE_LOCALE", "zh_CN")
                .env("SOLIDINVOICE_CONFIG_DIR", root.to_string_lossy().as_ref())
                .env("SOLIDINVOICE_ENABLE_TELEMETRY", "0")
                .env("SOLIDINVOICE_AFFILIATE_PROGRAM_ENABLED", "0")
                .stdout(Stdio::piped())
                .stderr(Stdio::piped());
            let mut child = cmd.spawn().expect("failed to spawn php service");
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

            // 健康检查 → 导航主窗口（PHP 首启含缓存预热，给 150 秒）
            let nav_handle = handle.clone();
            std::thread::spawn(move || {
                for i in 0..300 {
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
                log("health check timed out (150s)");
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
