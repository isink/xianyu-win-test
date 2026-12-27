// 客户管理工作台 Tauri 壳
// 逻辑：
//   数据根目录 = app_data_dir（%APPDATA%\com.kehu.workbench）
//   应用副本 = <root>\app —— 首次启动（或版本不一致）时把资源里的 kr-app.zip
//   整树解压到此（单文件资源避开 NSIS 超长路径限制；含随包 PHP 8.4 运行时）；
//   版本升级时保留买家 .env / 数据库 / 上传文件 / installed 标记。
//   首启预装（同步执行，全程写日志）：
//     写出厂 .env（SQLite 指向副本内 database\database.sqlite）→ artisan key:generate
//     → artisan migrate --force --seed → 建 public\storage 的 junction
//     （mklink /J 指向 storage\app\public，免管理员/开发者模式）→ 写 storage\installed
//   服务：php.exe -n -d extension=...（只给文件名）-S 127.0.0.1:<port> -t public router.php
//     工作目录 = 应用副本（argv 只出现相对/ASCII 路径，原因同 si 壳：中文路径下
//     PHP 按 ANSI 转码 argv 绝对路径会损坏）。
//   端口先探 8776，被占顺延 8776..=8786，再不行取系统空闲端口。
//   健康检查（GET /admin/login 返回 200）通过后导航主窗口；
//   主窗口关闭 / 应用退出时 kill 服务进程。

use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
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
                v.push(dir.join("kehu-gongzuotai.log"));
            }
        }
        v.push(std::env::temp_dir().join("kehu-gongzuotai.log"));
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

/// 探测可用端口：优先 8776，顺延到 8786，最后让系统分配。
fn pick_port() -> u16 {
    for port in 8776..=8786u16 {
        if TcpListener::bind(("127.0.0.1", port)).is_ok() {
            return port;
        }
    }
    TcpListener::bind(("127.0.0.1", 0))
        .and_then(|l| l.local_addr())
        .map(|a| a.port())
        .unwrap_or(8776)
}

/// 裸 TCP 发一次 HTTP GET /admin/login，200 即就绪。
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
        .write_all(b"GET /admin/login HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n")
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

/// 随包 PHP 需要启用的扩展（只给文件名，PHP 按 exe 所在目录推导 extension_dir）。
const PHP_EXTS: [&str; 14] = [
    "php_curl.dll",
    "php_fileinfo.dll",
    "php_gd.dll",
    "php_intl.dll",
    "php_mbstring.dll",
    "php_openssl.dll",
    "php_pdo_sqlite.dll",
    "php_sqlite3.dll",
    "php_sodium.dll",
    "php_xsl.dll",
    "php_zip.dll",
    "php_exif.dll",
    "php_soap.dll",
    "php_sockets.dll",
];

fn copy_dir(src: &Path, dst: &Path) -> std::io::Result<()> {
    std::fs::create_dir_all(dst)?;
    for entry in std::fs::read_dir(src)? {
        let entry = entry?;
        let from = entry.path();
        let to = dst.join(entry.file_name());
        let ty = entry.file_type()?;
        if ty.is_dir() {
            copy_dir(&from, &to)?;
        } else if ty.is_file() {
            std::fs::copy(&from, &to)?;
        }
        // 符号链接在随包树里不需要跟随（资源树无链接）
    }
    Ok(())
}

fn php_base_args() -> Vec<String> {
    let mut a: Vec<String> = vec![
        "-n".into(),
        "-d".into(),
        "extension_dir=php\\ext".into(),
        "-d".into(),
        "zend_extension=php_opcache.dll".into(),
        "-d".into(),
        "opcache.enable_cli=1".into(),
    ];
    for ext in PHP_EXTS {
        a.push("-d".into());
        a.push(format!("extension={ext}"));
    }
    a
}

/// 在应用副本里跑一次随包 php（artisan 命令），输出进日志，返回是否成功。
fn run_php(app_dir: &Path, extra_args: &[&str], what: &str) -> bool {
    let php_exe = app_dir.join("php").join("php.exe");
    let mut cmd = Command::new(&php_exe);
    for a in php_base_args() {
        cmd.arg(a);
    }
    for a in extra_args {
        cmd.arg(a);
    }
    cmd.current_dir(app_dir)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    log(&format!("run php ({what}): {}", extra_args.join(" ")));
    let out = match cmd.output() {
        Ok(o) => o,
        Err(e) => {
            log(&format!("run php ({what}) spawn failed: {e}"));
            return false;
        }
    };
    let stdout = String::from_utf8_lossy(&out.stdout);
    let stderr = String::from_utf8_lossy(&out.stderr);
    for line in stdout.lines().chain(stderr.lines()) {
        log(&format!("[php:{what}] {}", line.trim_end()));
    }
    log(&format!("run php ({what}) exit: {}", out.status));
    out.status.success()
}

fn write_factory_env(app_dir: &Path) -> std::io::Result<()> {
    let db_path = app_dir
        .join("database")
        .join("database.sqlite")
        .to_string_lossy()
        .replace('\\', "/");
    let env = format!(
        "APP_NAME='客户管理工作台'\n\
         APP_ENV=production\n\
         APP_KEY=\n\
         APP_DEBUG=false\n\
         APP_TIMEZONE=Asia/Shanghai\n\
         APP_URL=http://127.0.0.1\n\
         APP_LOCALE=zh_CN\n\
         APP_FALLBACK_LOCALE=zh_CN\n\
         APP_CURRENCY=CNY\n\
         LOG_CHANNEL=single\n\
         LOG_LEVEL=warning\n\
         DB_CONNECTION=sqlite\n\
         DB_DATABASE={db_path}\n\
         BROADCAST_DRIVER=log\n\
         CACHE_DRIVER=file\n\
         FILESYSTEM_DISK=local\n\
         QUEUE_CONNECTION=sync\n\
         SESSION_DRIVER=file\n\
         SESSION_LIFETIME=120\n\
         MAIL_MAILER=log\n\
         MAIL_FROM_ADDRESS=no-reply@localhost\n\
         MAIL_FROM_NAME=\"${{APP_NAME}}\"\n\
         MAIL_DOMAIN=localhost\n"
    );
    std::fs::write(app_dir.join(".env"), env)
}

/// 首启预装：.env / 密钥 / 数据库 / storage 链接 / installed 标记。幂等：已装好直接跳过。
fn preinstall(app_dir: &Path) {
    let installed_marker = app_dir.join("storage").join("installed");
    if installed_marker.exists() {
        log("already installed, skip preinstall");
        return;
    }
    let env_path = app_dir.join(".env");
    let fresh_env = !env_path.exists();
    if fresh_env {
        if let Err(e) = write_factory_env(app_dir) {
            log(&format!("write .env failed: {e}"));
            return;
        }
        log("factory .env written");
    }
    if fresh_env {
        run_php(app_dir, &["artisan", "key:generate", "--force"], "key:generate");
    }
    if !run_php(
        app_dir,
        &["artisan", "migrate", "--force", "--seed"],
        "migrate --seed",
    ) {
        log("WARNING: migrate failed, installed marker NOT written");
        return;
    }
    // public/storage → storage/app/public 的 junction（免提权）
    let link = app_dir.join("public").join("storage");
    let target = app_dir.join("storage").join("app").join("public");
    let _ = std::fs::create_dir_all(&target);
    if !link.exists() {
        let out = Command::new("cmd")
            .arg("/C")
            .arg("mklink")
            .arg("/J")
            .arg(&link)
            .arg(&target)
            .output();
        match out {
            Ok(o) => log(&format!(
                "mklink /J exit: {} {}",
                o.status,
                String::from_utf8_lossy(&o.stdout).trim()
            )),
            Err(e) => log(&format!("mklink spawn failed: {e}")),
        }
    } else {
        log("public/storage already exists");
    }
    if let Err(e) = std::fs::write(&installed_marker, "") {
        log(&format!("write installed marker failed: {e}"));
    } else {
        log("preinstall done, installed marker written");
    }
}

/// 确保应用副本就位：资源里是整树打包的 kr-app.zip（单文件资源，避开
/// NSIS 对超长文件路径的 260 字符限制），首启/升级时用系统 tar.exe 解压。
/// 版本不一致时整树重解，但保留买家数据。
fn ensure_app_copy(resource_dir: &Path, app_dir: &Path, root: &Path) {
    let bundled_version = std::fs::read_to_string(resource_dir.join("kr-app-version.txt"))
        .map(|s| s.trim().to_string())
        .unwrap_or_default();
    let version_file = app_dir.join(".kr-version");
    let installed_version = std::fs::read_to_string(&version_file)
        .map(|s| s.trim().to_string())
        .unwrap_or_default();
    if app_dir.join("artisan").exists() && installed_version == bundled_version && !bundled_version.is_empty() {
        log(&format!("app copy up to date (version {installed_version})"));
        return;
    }
    log(&format!(
        "app copy refresh: installed='{installed_version}' bundled='{bundled_version}'"
    ));
    // 保留买家数据：.env、SQLite 库、storage/app（上传等）、installed 标记
    let preserve = root.join("preserve");
    let had_data = app_dir.join("storage").join("installed").exists();
    if had_data {
        let _ = std::fs::remove_dir_all(&preserve);
        let _ = std::fs::create_dir_all(&preserve);
        let keep_env = app_dir.join(".env");
        if keep_env.exists() {
            let _ = std::fs::copy(&keep_env, preserve.join(".env"));
        }
        let keep_db = app_dir.join("database").join("database.sqlite");
        if keep_db.exists() {
            let _ = std::fs::copy(&keep_db, preserve.join("database.sqlite"));
        }
        let keep_storage_app = app_dir.join("storage").join("app");
        if keep_storage_app.exists() {
            let _ = copy_dir(&keep_storage_app, &preserve.join("storage-app"));
        }
        log("buyer data preserved");
    }
    let _ = std::fs::remove_dir_all(app_dir);
    if let Err(e) = std::fs::create_dir_all(app_dir) {
        log(&format!("create app dir FAILED: {e}"));
        return;
    }
    let zip_path = resource_dir.join("kr-app.zip");
    // 先用 Rust 原生 IO 把 zip 拷到数据根目录（资源路径含中文安装目录名与
    // \\?\ 前缀，tar.exe 的 argv 会被 ANSI 转码损坏）；之后 tar 全程只用
    // 相对 ASCII 参数 + current_dir，避开一切非 ASCII 路径传递。
    let zip_local = root.join("kr-app.zip");
    match std::fs::copy(&zip_path, &zip_local) {
        Ok(n) => log(&format!("kr-app.zip copied to data root ({n} bytes)")),
        Err(e) => {
            log(&format!("copy kr-app.zip FAILED: {e}"));
            return;
        }
    }
    log(&format!("extracting kr-app.zip -> {}", app_dir.display()));
    let out = Command::new("tar.exe")
        .arg("-xf")
        .arg("kr-app.zip")
        .arg("-C")
        .arg("app")
        .current_dir(root)
        .output();
    match out {
        Ok(o) => {
            log(&format!("tar extract exit: {}", o.status));
            if !o.status.success() {
                log(&format!(
                    "tar stderr: {}",
                    String::from_utf8_lossy(&o.stderr).trim()
                ));
            }
        }
        Err(e) => log(&format!("tar spawn FAILED: {e}")),
    }
    if app_dir.join("artisan").exists() {
        log("app extract completed (artisan present)");
        let _ = std::fs::remove_file(&zip_local);
    } else {
        log("WARNING: artisan missing after extract");
    }
    if had_data {
        let saved_env = preserve.join(".env");
        if saved_env.exists() {
            let _ = std::fs::copy(&saved_env, app_dir.join(".env"));
        }
        let saved_db = preserve.join("database.sqlite");
        if saved_db.exists() {
            let _ = std::fs::copy(&saved_db, app_dir.join("database").join("database.sqlite"));
        }
        let saved_storage = preserve.join("storage-app");
        if saved_storage.exists() {
            let _ = copy_dir(&saved_storage, &app_dir.join("storage").join("app"));
        }
        let _ = std::fs::write(app_dir.join("storage").join("installed"), "");
        let _ = std::fs::remove_dir_all(&preserve);
        log("buyer data restored");
    }
    let _ = std::fs::write(&version_file, &bundled_version);
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    log("run() entered");
    let app = tauri::Builder::default()
        .manage(SvcState(Mutex::new(None)))
        .setup(|app| {
            let handle = app.handle().clone();

            let root = app
                .path()
                .app_data_dir()
                .expect("cannot resolve app_data_dir");
            std::fs::create_dir_all(&root)?;
            log(&format!("data root: {}", root.display()));

            let resource_dir = app
                .path()
                .resource_dir()
                .expect("cannot resolve resource_dir");
            let app_dir = root.join("app");

            // 1) 应用副本就位（首启整树复制）
            ensure_app_copy(&resource_dir, &app_dir, &root);
            // 2) 首启预装（写 .env / 迁移种子 / junction / installed 标记）
            preinstall(&app_dir);

            let php_exe = app_dir.join("php").join("php.exe");
            log(&format!(
                "php exe: {} (exists: {})",
                php_exe.display(),
                php_exe.exists()
            ));

            let port = pick_port();
            log(&format!("chosen port: {port}"));

            // 3) 起服务（argv 只给相对路径，靠 current_dir 解析，避开中文路径 ANSI 转码坑）
            let mut cmd = Command::new(&php_exe);
            for a in php_base_args() {
                cmd.arg(a);
            }
            cmd.arg("-S")
                .arg(format!("127.0.0.1:{port}"))
                .arg("-t")
                .arg("public")
                .arg("router.php")
                .current_dir(&app_dir)
                .stdout(Stdio::piped())
                .stderr(Stdio::piped());
            let mut child = cmd.spawn().expect("failed to spawn php service");
            log("svc spawned");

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

            // 4) 健康检查 → 导航主窗口（首启含缓存预热，给 240 秒）
            let nav_handle = handle.clone();
            std::thread::spawn(move || {
                for i in 0..480 {
                    if health_ok(port) {
                        log(&format!("health ok after {} tries, navigating", i + 1));
                        if let Some(win) = nav_handle.get_webview_window("main") {
                            let url = format!("http://127.0.0.1:{port}/admin/login");
                            if let Ok(u) = url.parse() {
                                let _ = win.navigate(u);
                                log(&format!("navigated to {url}"));
                            }
                        }
                        return;
                    }
                    std::thread::sleep(Duration::from_millis(500));
                }
                log("health check timed out (240s)");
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
