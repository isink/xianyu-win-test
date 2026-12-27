# 数据表格工作台 Tauri 壳 Windows 云机冒烟（GitHub Actions windows-latest）
#
# 前置：同一 job 已完成 `npx tauri build`，NSIS 安装包位于
# gr-shell/src-tauri/target/release/bundle/nsis/*-setup.exe。
# 壳行为（gr-shell/src-tauri/src/lib.rs）：窗口加载中页 → 探活本地服务 →
# 导航到 http://127.0.0.1:<port>/signin（免密登录后跳回工作区首页）；
# 服务 = 资源目录 grist-app 里的随包 node.exe
# 跑 _build/stubs/app/server/server.js；数据目录 %APPDATA%\com.biaoge.workbench\data；
# 关窗 taskkill /T /F 杀掉 node 进程树。
# 流程：静默安装 → 首启 → 主窗口出现 → node 服务监听 → 落地页 200 →
# 数据目录落盘（home.sqlite3）→ 主窗口截图 → 关窗 → 断言 node 服务全退。

[CmdletBinding()]
param(
    [string]$BundleDir   = (Join-Path $PSScriptRoot '..\gr-shell\src-tauri\target\release\bundle\nsis'),
    [string]$ArtifactDir = (Join-Path $PSScriptRoot '..\artifacts\gr-tauri')
)

$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Force -Path $ArtifactDir | Out-Null
$ResultLog = Join-Path $ArtifactDir 'gr-results.log'
$ShotPath  = Join-Path $ArtifactDir 'main-window.png'

$script:StepNo = 0
function Log([string]$Msg) {
    $line = "[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $Msg
    Write-Host $line
    Add-Content -Path $ResultLog -Value $line -Encoding UTF8
}
function Step([string]$Name, [scriptblock]$Body) {
    $script:StepNo++
    Log ("=== STEP {0}: {1} ===" -f $script:StepNo, $Name)
    & $Body
    Log ("--- STEP {0} OK ---" -f $script:StepNo)
}
function Assert([bool]$Cond, [string]$Msg) {
    if (-not $Cond) { throw "断言失败: $Msg" }
}

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class WinCapGR {
    [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr hwnd, IntPtr hdc, uint flags);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hwnd, out RECT rect);
    [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr hwnd, int nCmdShow);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
}
'@
Add-Type -AssemblyName System.Drawing

function Save-WindowScreenshot([IntPtr]$Hwnd, [string]$OutPath) {
    $rect = New-Object WinCapGR+RECT
    Assert ([WinCapGR]::GetWindowRect($Hwnd, [ref]$rect)) 'GetWindowRect 失败'
    $w = $rect.Right - $rect.Left; $h = $rect.Bottom - $rect.Top
    Log "窗口尺寸: ${w}x${h}"
    Assert ($w -gt 100 -and $h -gt 100) "窗口尺寸异常: ${w}x${h}"
    $bmp = New-Object System.Drawing.Bitmap($w, $h)
    $gfx = [System.Drawing.Graphics]::FromImage($bmp)
    $hdc = $gfx.GetHdc()
    $ok  = [WinCapGR]::PrintWindow($Hwnd, $hdc, 2)
    $gfx.ReleaseHdc($hdc); $gfx.Dispose()
    Log "PrintWindow 返回: $ok"
    $colors = New-Object 'System.Collections.Generic.HashSet[int]'
    for ($x = 0; $x -lt $w; $x += [math]::Max(1, [int]($w / 40))) {
        for ($y = 0; $y -lt $h; $y += [math]::Max(1, [int]($h / 40))) {
            [void]$colors.Add($bmp.GetPixel($x, $y).ToArgb())
        }
    }
    Log "截图采样不同颜色数: $($colors.Count)"
    if ($colors.Count -lt 8) {
        Log 'PrintWindow 疑似空白，改用整屏 CopyFromScreen 兜底'
        Add-Type -AssemblyName System.Windows.Forms
        $bmp.Dispose()
        $bmp = New-Object System.Drawing.Bitmap($rect.Right, $rect.Bottom)
        $gfx = [System.Drawing.Graphics]::FromImage($bmp)
        $gfx.CopyFromScreen(0, 0, 0, 0, $bmp.Size)
        $gfx.Dispose()
        $crop = $bmp.Clone((New-Object System.Drawing.Rectangle($rect.Left, $rect.Top, $w, $h)), $bmp.PixelFormat)
        $bmp.Dispose(); $bmp = $crop
    }
    $bmp.Save($OutPath, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
    Assert (Test-Path $OutPath) '截图未生成'
    Log "截图已存: $OutPath"
}

function Get-ServiceNodeProcs {
    Get-Process -Name 'node' -ErrorAction SilentlyContinue |
        Where-Object { $_.Path -and $_.Path -match 'grist-app' }
}

function Test-SigninChain([int]$Port, [string]$Jar) {
    $code = & curl.exe --noproxy '*' -s -L --max-redirs 5 --max-time 20 -c $Jar -b $Jar -o NUL -w '%{http_code}' "http://127.0.0.1:$Port/signin" 2>$null
    return ($LASTEXITCODE -eq 0 -and $code -eq '200')
}

function Wait-ServicePort([int]$TimeoutSec) {
    # 教训（run 8–13）：node 进程组里还有个随机高位端口的「插件服务」，
    # 只按监听顺序取第一个端口会误中它（它不服务主界面、/o/docs/ 会自重定向）。
    # 必须逐个候选端口实测 /signin 链，通的才是主服务。壳优先用 8484..8493。
    $jar = Join-Path $env:TEMP ('gr-port-probe-{0}.cookies' -f [guid]::NewGuid().ToString('N'))
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        $ports = @()
        foreach ($svc in (Get-ServiceNodeProcs)) {
            $conns = Get-NetTCPConnection -OwningProcess $svc.Id -State Listen -ErrorAction SilentlyContinue
            foreach ($c in $conns) { if ($ports -notcontains $c.LocalPort) { $ports += $c.LocalPort } }
        }
        $ordered = @($ports | Where-Object { $_ -ge 8484 -and $_ -le 8493 }) +
                   @($ports | Where-Object { $_ -lt 8484 -or $_ -gt 8493 })
        foreach ($p in $ordered) {
            if (Test-SigninChain $p $jar) { Log "主服务端口确认: $p（/signin 链 200）"; return $p }
        }
        Start-Sleep -Seconds 3
    }
    return 0
}

function Wait-MainWindow([string]$ExePath, [int]$TimeoutSec) {
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 2
        $proc = Get-Process -ErrorAction SilentlyContinue |
                Where-Object { $_.Path -eq $ExePath -and $_.MainWindowHandle -ne 0 } | Select-Object -First 1
        if ($proc) { return $proc.MainWindowHandle }
    }
    return [IntPtr]::Zero
}

function Wait-Http200([string]$Url, [int]$TimeoutSec) {
    # 用 curl.exe 跟随重定向：非单机模式下 / 会先 302 到 /signin 再跳回首页，
    # Invoke-WebRequest 在 pwsh 里对 302 直接抛错不跟随（run 8 实测）。
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $bodyFile = Join-Path $env:TEMP ('gr-http-{0}.html' -f [guid]::NewGuid().ToString('N'))
    $jarFile = Join-Path $env:TEMP ('gr-http-{0}.cookies' -f [guid]::NewGuid().ToString('N'))
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 3
        # 必须带 cookie jar：/ → /signin 建会话 → 跳回首页，无 jar 会重定向成环（curl exit 47）
        $code = & curl.exe --noproxy '*' -s -L --max-redirs 5 --max-time 15 -c $jarFile -b $jarFile -o $bodyFile -w '%{http_code}' $Url 2>$null
        if ($LASTEXITCODE -eq 0 -and $code -eq '200') {
            return [pscustomobject]@{ StatusCode = 200; Content = (Get-Content $bodyFile -Raw) }
        }
        Log "等待 $Url : curl http=$code exit=$LASTEXITCODE"
    }
    return $null
}

try {
    $script:Installer = $null
    Step '定位 NSIS 安装包' {
        $found = Get-ChildItem -Path $BundleDir -Filter '*-setup.exe' -File -ErrorAction SilentlyContinue |
                 Sort-Object LastWriteTime -Descending | Select-Object -First 1
        Assert ($null -ne $found) "bundle 目录没有 *-setup.exe: $BundleDir"
        $script:Installer = $found.FullName
        Log "安装包: $($script:Installer)（$($found.Length) 字节）"
        Copy-Item $script:Installer (Join-Path $ArtifactDir $found.Name) -Force
    }

    $script:MainExe = $null
    $script:DataRoot = Join-Path $env:APPDATA 'com.biaoge.workbench'
    $script:DataDir  = Join-Path $script:DataRoot 'data'
    Step '静默安装（NSIS /S）并定位主程序' {
        if (Test-Path $script:DataRoot) { Remove-Item $script:DataRoot -Recurse -Force }
        $p = Start-Process -FilePath $script:Installer -ArgumentList '/S' -PassThru -Wait
        Log "安装器退出码: $($p.ExitCode)"
        $deadline = (Get-Date).AddSeconds(180)
        while ((Get-Date) -lt $deadline -and -not $script:MainExe) {
            $hits = Get-ChildItem -Path $env:LOCALAPPDATA, $env:ProgramFiles -Recurse -Filter 'biaoge-gongzuotai.exe' -File -ErrorAction SilentlyContinue |
                    Where-Object { $_.FullName -ne $script:Installer }
            $first = $hits | Select-Object -First 1
            if ($first) { $script:MainExe = $first.FullName }
            if (-not $script:MainExe) { Start-Sleep -Seconds 4 }
        }
        Assert (-not [string]::IsNullOrEmpty($script:MainExe)) '安装后没找到 biaoge-gongzuotai.exe'
        Log "主程序: $($script:MainExe)"
        $installDir = Split-Path $script:MainExe
        $appRes = Join-Path $installDir 'grist-app'
        Assert (Test-Path (Join-Path $appRes 'node.exe')) '安装目录 grist-app 里没有 node.exe'
        Assert (Test-Path (Join-Path $appRes '_build\stubs\app\server\server.js')) '安装目录 grist-app 里没有服务入口 server.js'
        Log '安装目录应用树完整（node.exe + server.js 在位）'
        $wv = (Get-ItemProperty 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}' -ErrorAction SilentlyContinue).pv
        Log "WebView2 Runtime 版本（HKLM）: $wv"
    }

    $script:Hwnd = [IntPtr]::Zero
    $script:Port = 0
    Step '首启：主窗口 + node 服务监听 + 落地页 200 + 数据落盘' {
        Start-Process -FilePath $script:MainExe
        $script:Hwnd = Wait-MainWindow $script:MainExe 120
        Assert ($script:Hwnd -ne [IntPtr]::Zero) '120 秒内主窗口未出现'
        [void][WinCapGR]::ShowWindowAsync($script:Hwnd, 3)
        Log "主窗口句柄: $($script:Hwnd)"
        $script:Port = Wait-ServicePort 300
        Assert ($script:Port -gt 0) 'node 服务未在 300 秒内监听端口'
        Log "服务端口: $($script:Port)"
        $base = "http://127.0.0.1:$($script:Port)"
        $script:Base = $base
        # 买家真实路径 = 壳导航的 /signin 免密登录链（带 cookie jar 跟随跳回工作区首页）。
        # 注意：匿名直取 /o/docs/ 在该版本会自重定向成环，必须先过 /signin 建会话。
        $jar = Join-Path $ArtifactDir 'smoke-cookies.txt'
        $landingFile = Join-Path $ArtifactDir 'landing-page.html'
        $deadline = (Get-Date).AddSeconds(180)
        $ok = $false
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 3
            $code = & curl.exe --noproxy '*' -s -L --max-redirs 5 --max-time 15 -c $jar -b $jar -o $landingFile -w '%{http_code}' "$base/signin" 2>$null
            if ($LASTEXITCODE -eq 0 -and $code -eq '200') { $ok = $true; break }
            Log "等待 $base/signin : curl http=$code exit=$LASTEXITCODE"
        }
        if (-not $ok) {
            try {
                Log '诊断：带 jar 的 /signin 重定向链如下'
                $chain = & curl.exe --noproxy '*' -s -L --max-redirs 10 --max-time 20 -c $jar -b $jar -o NUL -D - "$base/signin" 2>&1 | Out-String
                ($chain -split "`n") | ForEach-Object { if ($_ -match 'HTTP/|ocation') { Log "chain: $($_.Trim())" } }
            } catch { Log "诊断失败: $($_.Exception.Message)" }
        }
        $script:ChainOk = $ok
        if ($ok) {
            $pageContent = Get-Content $landingFile -Raw
            Assert ($pageContent -notmatch '(?i)getgrist|support\.getgrist') '落地页 HTML 里仍有原厂支持域名'
            Log '免密登录链 200 且落地页无原厂支持域名'
        } else {
            Log '免密登录链未通（结论断言延后到诊断步之后）'
        }
        Assert (Test-Path (Join-Path $script:DataDir 'home.sqlite3')) '数据目录里没有 home.sqlite3（TYPEORM_DATABASE 未落到数据目录）'
        Log '数据目录落盘确认：home.sqlite3 在位'
    }

    Step '等 WebView 导航完成并截图主窗口' {
        Start-Sleep -Seconds 60
        Add-Type -AssemblyName UIAutomationClient
        $el = [System.Windows.Automation.AutomationElement]::FromHandle($script:Hwnd)
        Assert ($null -ne $el) 'UIA 取不到主窗口'
        Log "窗口标题: '$($el.Current.Name)'"
        Save-WindowScreenshot -Hwnd $script:Hwnd -OutPath $ShotPath
    }

    Step '诊断：壳日志回收 + 同数据目录直起服务对照（仅记录，不决定成败）' {
        foreach ($cand in @((Join-Path $env:TEMP 'biaoge-gongzuotai.log'),
                            (Join-Path (Split-Path $script:MainExe) 'biaoge-gongzuotai.log'))) {
            if (Test-Path $cand) {
                Copy-Item $cand (Join-Path $ArtifactDir 'shell.log') -Force
                Log "已回收壳日志: $cand"
                break
            }
        }
        if ($script:ChainOk) { Log '壳链路已通，跳过直起对照'; return }
        # 杀掉壳的服务，用同一安装树 + 同一数据目录直起（对照 shots job 的起法）
        Get-ServiceNodeProcs | ForEach-Object { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue }
        Start-Sleep -Seconds 3
        $installDir = Split-Path $script:MainExe
        $appRes = Join-Path $installDir 'grist-app'
        $env:PORT = '8484'
        $env:GRIST_HOST = '127.0.0.1'
        $env:GRIST_DATA_DIR = $script:DataDir
        $env:TYPEORM_DATABASE = (Join-Path $script:DataDir 'home.sqlite3')
        $env:GRIST_IN_SERVICE = 'true'
        $env:GRIST_SERVE_SAME_ORIGIN = 'true'
        $env:GRIST_SANDBOX_FLAVOR = 'pyodide'
        $env:GRIST_PYODIDE_SKIP_DENO = '1'
        $env:GRIST_TELEMETRY_LEVEL = 'off'
        $env:GRIST_PAGE_TITLE_SUFFIX = ' - 数据表格工作台'
        $env:GRIST_HIDE_UI_ELEMENTS = 'supportGrist,billing,createSite,multiSite,multiAccounts,importFromAirtable,sendToDrive'
        $env:GRIST_HELP_CENTER = 'http://127.0.0.1:8484'
        $env:GRIST_CONTACT_SUPPORT_URL = 'http://127.0.0.1:8484'
        $env:GRIST_WEBINARS_URL = 'http://127.0.0.1:8484'
        $env:GRIST_HELP_US_IMPROVE_SURVEY_URL = 'http://127.0.0.1:8484'
        $env:GRIST_SUPPORT_EMAIL = 'support@localhost'
        $env:NODE_PATH = '_build;_build\ext;_build\stubs;ext\node_modules'
        $proc = Start-Process -FilePath (Join-Path $appRes 'node.exe') -ArgumentList '_build\stubs\app\server\server.js' `
            -WorkingDirectory $appRes -RedirectStandardOutput (Join-Path $ArtifactDir 'direct-server-out.log') `
            -RedirectStandardError (Join-Path $ArtifactDir 'direct-server-err.log') -PassThru
        Log "直起服务 PID: $($proc.Id)（数据目录沿用 $($script:DataDir)）"
        $jar2 = Join-Path $ArtifactDir 'direct-cookies.txt'
        $deadline = (Get-Date).AddSeconds(180)
        $ok2 = $false
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 3
            $code = & curl.exe --noproxy '*' -s -L --max-redirs 5 --max-time 15 -c $jar2 -b $jar2 -o NUL -w '%{http_code}' 'http://127.0.0.1:8484/signin' 2>$null
            if ($LASTEXITCODE -eq 0 -and $code -eq '200') { $ok2 = $true; break }
        }
        Log "直起对照 /signin 链结果: ok=$ok2"
        if (-not $proc.HasExited) { taskkill /PID $proc.Id /T /F 2>&1 | Out-Null }
    }

    Step '结论断言：壳免密登录链必须通' {
        Assert $script:ChainOk '免密登录链（/signin → 工作区首页）未在 180 秒内返回 200（诊断见上一步）'
    }

    Step '关主窗口后 node 服务应全部退出（超时 30s）' {
        [void][WinCapGR]::PostMessage($script:Hwnd, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero)  # WM_CLOSE
        $deadline = (Get-Date).AddSeconds(30)
        $gone = $false
        while ((Get-Date) -lt $deadline -and -not $gone) {
            Start-Sleep -Seconds 2
            if (-not (Get-ServiceNodeProcs)) { $gone = $true }
        }
        Assert ($gone) '关窗 30 秒后 grist-app 的 node 服务仍在运行（壳退出未带走服务）'
        Log 'node 服务已随关窗退出'
    }

    Log '=== GR 壳冒烟通过 ✅（装得上、首启免登录服务起、数据落盘、关窗停服） ==='
    $exitCode = 0
} catch {
    Log ("=== GR 壳冒烟失败 ❌ 卡在第 {0} 步附近: {1}" -f $script:StepNo, $_.Exception.Message)
    $exitCode = 1
} finally {
    if ($script:MainExe) {
        $installDir = Split-Path $script:MainExe
        Get-Process -ErrorAction SilentlyContinue |
            Where-Object { $_.Path -and ($_.Path.StartsWith($installDir) -or $_.Path.StartsWith($script:DataRoot)) } |
            Stop-Process -Force -ErrorAction SilentlyContinue
    }
    Log '已清理进程'
}
exit $exitCode
