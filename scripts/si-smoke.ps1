# 报价单工作台 Tauri 壳 Windows 云机冒烟（GitHub Actions windows-latest）
#
# 前置：同一 job 已完成 `npx tauri build`，NSIS 安装包位于
# si-shell/src-tauri/target/release/bundle/nsis/*-setup.exe。
# 流程：静默安装 → 断言资源目录里的 php\php.exe 与 public\index.php 存在 →
# 阶段A 启动壳 → 断言 php 服务在跑 → 首启应落在中文安装向导页（无原品牌名）→
# 关窗后断言服务退出 → 阶段B 用随包 php.exe 走 CLI 预装（数据落
# %APPDATA%\com.baojia.workbench）→ 阶段C 再启壳 → HTTP 登录 + 引导建公司 →
# 仪表盘中文断言 → 等主窗口截图 → 关窗后断言服务退出。

[CmdletBinding()]
param(
    [string]$BundleDir   = (Join-Path $PSScriptRoot '..\si-shell\src-tauri\target\release\bundle\nsis'),
    [string]$ArtifactDir = (Join-Path $PSScriptRoot '..\artifacts\si-tauri')
)

$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Force -Path $ArtifactDir | Out-Null
$ResultLog = Join-Path $ArtifactDir 'si-results.log'
$ShotPath  = Join-Path $ArtifactDir 'main-window.png'
$WizardPath = Join-Path $ArtifactDir 'wizard-page.html'
$DashPath   = Join-Path $ArtifactDir 'dashboard-page.html'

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
public static class WinCapSI {
    [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr hwnd, IntPtr hdc, uint flags);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hwnd, out RECT rect);
    [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr hwnd, int nCmdShow);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
}
'@
Add-Type -AssemblyName System.Drawing

function Save-WindowScreenshot([IntPtr]$Hwnd, [string]$OutPath) {
    $rect = New-Object WinCapSI+RECT
    Assert ([WinCapSI]::GetWindowRect($Hwnd, [ref]$rect)) 'GetWindowRect 失败'
    $w = $rect.Right - $rect.Left; $h = $rect.Bottom - $rect.Top
    Log "窗口尺寸: ${w}x${h}"
    Assert ($w -gt 100 -and $h -gt 100) "窗口尺寸异常: ${w}x${h}"
    $bmp = New-Object System.Drawing.Bitmap($w, $h)
    $gfx = [System.Drawing.Graphics]::FromImage($bmp)
    $hdc = $gfx.GetHdc()
    $ok  = [WinCapSI]::PrintWindow($Hwnd, $hdc, 2)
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

$script:PhpArgs = $null
function Get-PhpArgs([string]$AppDir) {
    $exts = 'php_curl.dll','php_gd.dll','php_intl.dll','php_mbstring.dll','php_openssl.dll','php_pdo_sqlite.dll','php_sqlite3.dll','php_soap.dll','php_sockets.dll','php_xsl.dll','php_zip.dll','php_exif.dll','php_fileinfo.dll','php_sodium.dll'
    $a = @('-n', '-d', 'extension_dir=php\ext', '-d', 'opcache.enable_cli=1')
    foreach ($e in $exts) { $a += @('-d', "extension=$e") }
    return $a
}

function Wait-ServicePort([string]$PhpPath, [int]$TimeoutSec) {
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 3
        $svc = Get-Process -ErrorAction SilentlyContinue |
               Where-Object { $_.Path -eq $PhpPath } | Select-Object -First 1
        if (-not $svc) { continue }
        $conns = Get-NetTCPConnection -OwningProcess $svc.Id -State Listen -ErrorAction SilentlyContinue
        if ($conns) { return ($conns | Select-Object -First 1).LocalPort }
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

function Close-ShellAndAssertServiceGone([IntPtr]$Hwnd, [string]$PhpPath) {
    [void][WinCapSI]::PostMessage($Hwnd, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero)  # WM_CLOSE
    $deadline = (Get-Date).AddSeconds(30)
    $gone = $false
    while ((Get-Date) -lt $deadline -and -not $gone) {
        Start-Sleep -Seconds 2
        $svcLeft = Get-Process -ErrorAction SilentlyContinue |
                   Where-Object { $_.Path -eq $PhpPath }
        if (-not $svcLeft) { $gone = $true }
    }
    Assert ($gone) '关窗 30 秒后 php 服务仍在运行（壳退出未带走服务）'
    Log '服务已随关窗退出'
}

function Get-FormToken([string]$Html, [string]$FormName) {
    $m = [regex]::Match($Html, ('name="' + [regex]::Escape($FormName) + '\[_token\]"[^>]*value="([^"]*)"'))
    if (-not $m.Success) { $m = [regex]::Match($Html, ('value="([^"]*)"[^>]*name="' + [regex]::Escape($FormName) + '\[_token\]"')) }
    Assert ($m.Success) "页面里找不到 $FormName 的 _token"
    return $m.Groups[1].Value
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
    $script:PhpPath = $null
    $script:AppDir  = $null
    Step '静默安装（NSIS /S）并定位主程序与服务文件' {
        $p = Start-Process -FilePath $script:Installer -ArgumentList '/S' -PassThru -Wait
        Log "安装器退出码: $($p.ExitCode)"
        $deadline = (Get-Date).AddSeconds(180)
        while ((Get-Date) -lt $deadline -and -not $script:MainExe) {
            $hits = Get-ChildItem -Path $env:LOCALAPPDATA, $env:ProgramFiles -Recurse -Filter 'baojia-gongzuotai.exe' -File -ErrorAction SilentlyContinue |
                    Where-Object { $_.FullName -ne $script:Installer }
            $first = $hits | Select-Object -First 1
            if ($first) { $script:MainExe = $first.FullName }
            if (-not $script:MainExe) { Start-Sleep -Seconds 4 }
        }
        Assert (-not [string]::IsNullOrEmpty($script:MainExe)) '安装后没找到 baojia-gongzuotai.exe'
        Log "主程序: $($script:MainExe)"
        $installDir = Split-Path $script:MainExe
        $script:AppDir  = Join-Path $installDir 'si-app'
        $script:PhpPath = Join-Path $script:AppDir 'php\php.exe'
        $indexPhp = Join-Path $script:AppDir 'public\index.php'
        $routerPhp = Join-Path $script:AppDir 'router.php'
        Log "php 运行时: $($script:PhpPath)（存在: $(Test-Path $script:PhpPath)）"
        Log "服务入口: $indexPhp（存在: $(Test-Path $indexPhp)）"
        if (-not (Test-Path $script:PhpPath) -or -not (Test-Path $indexPhp)) {
            Get-ChildItem -Path $installDir -Recurse -ErrorAction SilentlyContinue |
                Select-Object -First 60 | ForEach-Object { Log "  安装目录文件: $($_.FullName)" }
        }
        Assert (Test-Path $script:PhpPath) '安装目录里没有 si-app\php\php.exe（资源打包路径不对）'
        Assert (Test-Path $indexPhp) '安装目录里没有 si-app\public\index.php'
        Assert (Test-Path $routerPhp) '安装目录里没有 si-app\router.php'
        $wv = (Get-ItemProperty 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}' -ErrorAction SilentlyContinue).pv
        Log "WebView2 Runtime 版本（HKLM）: $wv"
    }

    $script:Hwnd = [IntPtr]::Zero
    $script:Port = 0
    Step '阶段A：首启落在中文安装向导（超时 240s 等服务与页面）' {
        $shellOut = Join-Path $ArtifactDir 'shell-stdout.log'
        $shellErr = Join-Path $ArtifactDir 'shell-stderr.log'
        Start-Process -FilePath $script:MainExe -RedirectStandardOutput $shellOut -RedirectStandardError $shellErr
        $script:Hwnd = Wait-MainWindow $script:MainExe 90
        Assert ($script:Hwnd -ne [IntPtr]::Zero) '90 秒内主窗口未出现'
        [void][WinCapSI]::ShowWindowAsync($script:Hwnd, 3)
        Log "主窗口句柄: $($script:Hwnd)"
        $script:Port = Wait-ServicePort $script:PhpPath 120
        Assert ($script:Port -gt 0) 'php 服务未在 120 秒内监听端口'
        Log "服务端口: $($script:Port)"
        $base = "http://127.0.0.1:$($script:Port)"
        $deadline = (Get-Date).AddSeconds(240)
        $page = $null
        while ((Get-Date) -lt $deadline -and -not $page) {
            Start-Sleep -Seconds 3
            try {
                $r = Invoke-WebRequest -Uri "$base/" -TimeoutSec 15 -ErrorAction Stop
                if ($r.StatusCode -eq 200) { $page = $r }
            } catch { Log "向导页未通: $($_.Exception.Message)" }
        }
        Assert ($null -ne $page) '向导页未在 240 秒内返回 200'
        $page.Content | Out-File -FilePath $WizardPath -Encoding UTF8
        Log "向导页最终地址: $($page.BaseResponse.RequestMessage.RequestUri)"
        Assert ($page.Content -notmatch 'Fatal error') '向导页是 PHP 致命错误页'
        Assert ($page.Content -match '欢迎使用|开始安装|系统要求') '向导页没有向导文案（疑似错误页）'
        Assert ($page.Content -match '报价单工作台') '向导页不含报价单工作台'
        Assert ($page.Content -notmatch 'SolidInvoice') '向导页里仍有原品牌名 SolidInvoice'
        Log '向导页中文与品牌断言通过'
    }

    Step '阶段A收尾：关窗后服务退出' {
        Close-ShellAndAssertServiceGone $script:Hwnd $script:PhpPath
        Start-Sleep -Seconds 3
    }

    $script:ConfigDir = Join-Path $env:APPDATA 'com.baojia.workbench'
    Step '阶段B：随包 php.exe 走 CLI 预装（数据落 %APPDATA%\com.baojia.workbench）' {
        $env:SOLIDINVOICE_ENV = 'prod'
        $env:SOLIDINVOICE_DEBUG = '0'
        $env:SOLIDINVOICE_LOCALE = 'zh_CN'
        $env:SOLIDINVOICE_CONFIG_DIR = $script:ConfigDir
        $env:SOLIDINVOICE_ENABLE_TELEMETRY = '0'
        $env:SOLIDINVOICE_AFFILIATE_PROGRAM_ENABLED = '0'
        $pw = 'Test1234' + [char]33
        # 预检：核对关键 vendor 文件在安装副本里可见（PS 宽字符 API 与 PHP 各测一次）
        $lf = Join-Path $script:AppDir 'vendor\monolog\monolog\src\Monolog\Formatter\LineFormatter.php'
        Log "LineFormatter PS Test-Path: $(Test-Path $lf)"
        $dbPath = Join-Path $script:ConfigDir 'db\solidinvoice.db'
        $args = Get-PhpArgs $script:AppDir
        $args += @('bin\console', 'solidinvoice:install', '--database-driver=pdo_sqlite',
                   "--database-name=$($dbPath -replace '\\', '/')",
                   '--admin-email=admin@test.local', "--admin-password=$pw", '--locale=zh_CN',
                   '--application-url=http://127.0.0.1:8765', '--disable-telemetry', '--no-interaction')
        Push-Location $script:AppDir
        try { $out = & $script:PhpPath @args 2>&1 | Out-String } finally { Pop-Location }
        $out | Out-Host
        Add-Content -Path $ResultLog -Value $out -Encoding UTF8
        Assert ($LASTEXITCODE -eq 0) "CLI 预装失败，退出码 $LASTEXITCODE"
        $db = Join-Path $script:ConfigDir 'db\solidinvoice.db'
        Log "数据库: $db（存在: $(Test-Path $db)）"
        Assert (Test-Path $db) '数据目录下没有 db\solidinvoice.db'
    }

    Step '阶段C：再启壳 + HTTP 登录 + 引导建公司 + 仪表盘断言' {
        Start-Process -FilePath $script:MainExe
        $script:Hwnd = Wait-MainWindow $script:MainExe 90
        Assert ($script:Hwnd -ne [IntPtr]::Zero) '二启 90 秒内主窗口未出现'
        [void][WinCapSI]::ShowWindowAsync($script:Hwnd, 3)
        $script:Port = Wait-ServicePort $script:PhpPath 120
        Assert ($script:Port -gt 0) '二启 php 服务未监听端口'
        $base = "http://127.0.0.1:$($script:Port)"
        Log "二启服务: $base"
        $pw = 'Test1234' + [char]33
        $headers = @{ Referer = "$base/login"; Origin = $base }
        # 等登录页可达（缓存预热可能慢）
        $deadline = (Get-Date).AddSeconds(240)
        $loginPage = $null
        while ((Get-Date) -lt $deadline -and -not $loginPage) {
            Start-Sleep -Seconds 3
            try {
                $r = Invoke-WebRequest -Uri "$base/login" -SessionVariable sess -TimeoutSec 15 -ErrorAction Stop
                if ($r.StatusCode -eq 200) { $loginPage = $r }
            } catch { Log "登录页未通: $($_.Exception.Message)" }
        }
        Assert ($null -ne $loginPage) '登录页未在 240 秒内返回 200'
        Assert ($loginPage.Content -match '登录您的账户') '登录页不是中文'
        $script:Sess = $sess
        $script:Base = $base
        $check = Invoke-WebRequest -Uri "$base/_login_check" -Method Post -WebSession $sess -Headers $headers `
            -Body @{ _username = 'admin@test.local'; _password = $pw; _csrf_token = 'csrf-token' } -TimeoutSec 30
        Log "登录后地址: $($check.BaseResponse.RequestMessage.RequestUri)"
        # 引导：建公司
        $onb = Invoke-WebRequest -Uri "$base/onboarding" -WebSession $sess -TimeoutSec 30
        $tok = Get-FormToken $onb.Content 'onboarding'
        $h2 = @{ Referer = "$base/onboarding"; Origin = $base }
        $r = Invoke-WebRequest -Uri "$base/onboarding" -Method Post -WebSession $sess -Headers $h2 -TimeoutSec 30 -SkipHttpErrorCheck -Body @{
            'onboarding[_token]' = $tok
            'onboarding[company][companyName]' = '冒烟测试公司'
            'onboarding[company][companyCurrency]' = 'CNY'
            'onboarding[navigator][next]' = ''
        }
        Log "建公司步返回状态: $($r.StatusCode)"
        $r.Content | Out-File -FilePath (Join-Path $ArtifactDir 'onboarding-step1.html') -Encoding UTF8
        $tok = Get-FormToken $r.Content 'onboarding'
        Log "客户步 token 长度: $($tok.Length)"
        $r = Invoke-WebRequest -Uri "$base/onboarding" -Method Post -WebSession $sess -Headers $h2 -TimeoutSec 30 -SkipHttpErrorCheck -Body @{
            'onboarding[_token]' = $tok
            'onboarding[client][clientName]' = '星辉商行'
            'onboarding[client][clientEmail]' = 'client@demo.local'
            'onboarding[navigator][next]' = ''
        }
        Log "客户步返回状态: $($r.StatusCode)"
        $r.Content | Out-File -FilePath (Join-Path $ArtifactDir 'onboarding-step2.html') -Encoding UTF8
        $tok = Get-FormToken $r.Content 'onboarding'
        Log "账单步 token 长度: $($tok.Length)"
        $r = Invoke-WebRequest -Uri "$base/onboarding" -Method Post -WebSession $sess -Headers $h2 -TimeoutSec 30 -SkipHttpErrorCheck -Body @{
            'onboarding[_token]' = $tok
            'onboarding[invoice][invoiceDescription]' = '网站建设服务费'
            'onboarding[invoice][invoiceAmount]' = '6800'
            'onboarding[navigator][next]' = ''
        }
        Log "账单步返回状态: $($r.StatusCode)"
        $r.Content | Out-File -FilePath (Join-Path $ArtifactDir 'onboarding-step3.html') -Encoding UTF8
        # 账单步提交后流程可能直接完成（落到账单页，无后续表单）；有 token 才需要再点完成
        if ($r.Content -match 'onboarding\[_token\]') {
            $tok = Get-FormToken $r.Content 'onboarding'
            Log "完成步 token 长度: $($tok.Length)"
            $r = Invoke-WebRequest -Uri "$base/onboarding" -Method Post -WebSession $sess -Headers $h2 -TimeoutSec 30 -SkipHttpErrorCheck -Body @{
                'onboarding[_token]' = $tok
                'onboarding[navigator][finish]' = ''
            }
            Log "完成步返回状态: $($r.StatusCode)"
            $r.Content | Out-File -FilePath (Join-Path $ArtifactDir 'onboarding-step4.html') -Encoding UTF8
        } else {
            Log '账单步后流程已直接完成（无就绪页）'
        }
        $dash = Invoke-WebRequest -Uri "$base/dashboard" -WebSession $sess -TimeoutSec 30
        Assert ($dash.StatusCode -eq 200) "仪表盘返回 $($dash.StatusCode)"
        $dash.Content | Out-File -FilePath $DashPath -Encoding UTF8
        Log "仪表盘长度: $($dash.Content.Length)"
        Assert ($dash.Content -match '仪表盘') '仪表盘不含「仪表盘」'
        Assert ($dash.Content -match '报价单工作台') '仪表盘不含报价单工作台'
        Assert ($dash.Content -notmatch 'SolidInvoice') '仪表盘里仍有原品牌名 SolidInvoice'
        Log '仪表盘中文与品牌断言通过'
    }

    Step '等 WebView 导航完成并截图' {
        Start-Sleep -Seconds 12
        Add-Type -AssemblyName UIAutomationClient
        $el = [System.Windows.Automation.AutomationElement]::FromHandle($script:Hwnd)
        Assert ($null -ne $el) 'UIA 取不到主窗口'
        Log "窗口标题: '$($el.Current.Name)'"
        Assert ($el.Current.Name -match '报价单工作台') '窗口标题不是报价单工作台'
        Save-WindowScreenshot -Hwnd $script:Hwnd -OutPath $ShotPath
    }

    Step '阶段C收尾：关主窗口后服务应退出（超时 30s）' {
        Close-ShellAndAssertServiceGone $script:Hwnd $script:PhpPath
    }

    Log '=== SI 壳冒烟通过 ✅（装得上、向导中文、CLI 预装落盘、登录走通、关窗停服） ==='
    $exitCode = 0
} catch {
    Log ("=== SI 壳冒烟失败 ❌ 卡在第 {0} 步附近: {1}" -f $script:StepNo, $_.Exception.Message)
    $exitCode = 1
} finally {
    if ($script:MainExe) {
        $installDir = Split-Path $script:MainExe
        $shellLog = Join-Path $installDir 'baojia-gongzuotai.log'
        if (Test-Path $shellLog) {
            Copy-Item $shellLog (Join-Path $ArtifactDir 'shell.log') -Force
            Log '--- 壳日志 ---'
            Get-Content $shellLog -ErrorAction SilentlyContinue | ForEach-Object { Log $_ }
            Log '--- 壳日志结束 ---'
        } else {
            Log "未找到壳日志（$shellLog）"
            $tmpLog = Join-Path $env:TEMP 'baojia-gongzuotai.log'
            if (Test-Path $tmpLog) {
                Copy-Item $tmpLog (Join-Path $ArtifactDir 'shell.log') -Force
                Get-Content $tmpLog | ForEach-Object { Log $_ }
            }
        }
        Get-Process -ErrorAction SilentlyContinue |
            Where-Object { $_.Path -and $_.Path.StartsWith($installDir) } |
            Stop-Process -Force -ErrorAction SilentlyContinue
    }
    Log '已清理进程'
}
exit $exitCode
