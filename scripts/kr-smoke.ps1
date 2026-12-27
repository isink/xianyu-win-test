# 客户管理工作台 Tauri 壳 Windows 云机冒烟（GitHub Actions windows-latest）
#
# 前置：同一 job 已完成 `npx tauri build`，NSIS 安装包位于
# kr-shell/src-tauri/target/release/bundle/nsis/*-setup.exe。
# 流程：静默安装 → 启动壳（首启整树复制到 %APPDATA%\com.kehu.workbench\app +
# 预装：写 .env / 迁移种子 / 建 junction / installed 标记）→ 服务监听 →
# 登录页中文与零品牌断言 → storage 探针（junction 生效）→ 关窗停服 →
# 二启 + HTTP 登录（出厂管理员）→ 仪表盘断言 → 建联系人/组织/线索（HTTP 表单）
# → 数据库探针核对 → PDF 中文字体断言（探针建中文报价单 → 导出报价单/仪表盘 PDF
# → 断言嵌入 NotoSansSC 子集、体积正常）→ 主窗口截图 → 关窗停服。

[CmdletBinding()]
param(
    [string]$BundleDir   = (Join-Path $PSScriptRoot '..\kr-shell\src-tauri\target\release\bundle\nsis'),
    [string]$ArtifactDir = (Join-Path $PSScriptRoot '..\artifacts\kr-tauri'),
    [string]$ProbePhp    = (Join-Path $PSScriptRoot 'kr-probe.php'),
    [string]$PdfProbePhp = (Join-Path $PSScriptRoot 'kr-pdf-probe.php')
)

$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Force -Path $ArtifactDir | Out-Null
$ResultLog = Join-Path $ArtifactDir 'kr-results.log'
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
public static class WinCapKR {
    [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr hwnd, IntPtr hdc, uint flags);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hwnd, out RECT rect);
    [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr hwnd, int nCmdShow);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
}
'@
Add-Type -AssemblyName System.Drawing

function Save-WindowScreenshot([IntPtr]$Hwnd, [string]$OutPath) {
    $rect = New-Object WinCapKR+RECT
    Assert ([WinCapKR]::GetWindowRect($Hwnd, [ref]$rect)) 'GetWindowRect 失败'
    $w = $rect.Right - $rect.Left; $h = $rect.Bottom - $rect.Top
    Log "窗口尺寸: ${w}x${h}"
    Assert ($w -gt 100 -and $h -gt 100) "窗口尺寸异常: ${w}x${h}"
    $bmp = New-Object System.Drawing.Bitmap($w, $h)
    $gfx = [System.Drawing.Graphics]::FromImage($bmp)
    $hdc = $gfx.GetHdc()
    $ok  = [WinCapKR]::PrintWindow($Hwnd, $hdc, 2)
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

function Get-PhpArgs {
    $exts = 'php_curl.dll','php_fileinfo.dll','php_gd.dll','php_intl.dll','php_mbstring.dll','php_openssl.dll','php_pdo_sqlite.dll','php_sqlite3.dll','php_sodium.dll','php_xsl.dll','php_zip.dll','php_exif.dll','php_soap.dll','php_sockets.dll'
    $a = @('-n', '-d', 'extension_dir=php\ext', '-d', 'zend_extension=php_opcache.dll', '-d', 'opcache.enable_cli=1')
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

function Wait-Http200([string]$Url, [int]$TimeoutSec) {
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 3
        try {
            $r = Invoke-WebRequest -Uri $Url -TimeoutSec 15 -ErrorAction Stop
            if ($r.StatusCode -eq 200) { return $r }
        } catch { Log "等待 $Url : $($_.Exception.Message)" }
    }
    return $null
}

function Close-ShellAndAssertServiceGone([IntPtr]$Hwnd, [string]$PhpPath) {
    [void][WinCapKR]::PostMessage($Hwnd, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero)  # WM_CLOSE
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

function Get-CsrfToken([string]$Html) {
    $m = [regex]::Match($Html, 'name="_token"\s+value="([^"]*)"')
    if (-not $m.Success) { $m = [regex]::Match($Html, 'value="([^"]*)"\s+name="_token"') }
    Assert ($m.Success) '页面里找不到 _token'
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
    $script:DataRoot = Join-Path $env:APPDATA 'com.kehu.workbench'
    $script:AppCopy  = Join-Path $script:DataRoot 'app'
    $script:PhpPath  = Join-Path $script:AppCopy 'php\php.exe'
    Step '静默安装（NSIS /S）并定位主程序' {
        if (Test-Path $script:DataRoot) { Remove-Item $script:DataRoot -Recurse -Force }
        $p = Start-Process -FilePath $script:Installer -ArgumentList '/S' -PassThru -Wait
        Log "安装器退出码: $($p.ExitCode)"
        $deadline = (Get-Date).AddSeconds(180)
        while ((Get-Date) -lt $deadline -and -not $script:MainExe) {
            $hits = Get-ChildItem -Path $env:LOCALAPPDATA, $env:ProgramFiles -Recurse -Filter 'kehu-gongzuotai.exe' -File -ErrorAction SilentlyContinue |
                    Where-Object { $_.FullName -ne $script:Installer }
            $first = $hits | Select-Object -First 1
            if ($first) { $script:MainExe = $first.FullName }
            if (-not $script:MainExe) { Start-Sleep -Seconds 4 }
        }
        Assert (-not [string]::IsNullOrEmpty($script:MainExe)) '安装后没找到 kehu-gongzuotai.exe'
        Log "主程序: $($script:MainExe)"
        $wv = (Get-ItemProperty 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}' -ErrorAction SilentlyContinue).pv
        Log "WebView2 Runtime 版本（HKLM）: $wv"
    }

    $script:Hwnd = [IntPtr]::Zero
    $script:Port = 0
    Step '阶段A：首启（整树复制+预装，超时 420s 等服务与登录页）' {
        $shellOut = Join-Path $ArtifactDir 'shell-stdout.log'
        $shellErr = Join-Path $ArtifactDir 'shell-stderr.log'
        Start-Process -FilePath $script:MainExe -RedirectStandardOutput $shellOut -RedirectStandardError $shellErr
        $script:Hwnd = Wait-MainWindow $script:MainExe 120
        Assert ($script:Hwnd -ne [IntPtr]::Zero) '120 秒内主窗口未出现'
        [void][WinCapKR]::ShowWindowAsync($script:Hwnd, 3)
        Log "主窗口句柄: $($script:Hwnd)"
        $script:Port = Wait-ServicePort $script:PhpPath 420
        Assert ($script:Port -gt 0) 'php 服务未在 420 秒内监听端口（复制/预装未完成或失败，看壳日志）'
        Log "服务端口: $($script:Port)"
        Assert (Test-Path (Join-Path $script:AppCopy 'storage\installed')) 'storage\installed 标记不存在（预装未完成）'
        Assert (Test-Path (Join-Path $script:AppCopy 'database\database.sqlite')) '应用副本里没有 database\database.sqlite'
        Assert (Test-Path (Join-Path $script:AppCopy '.env')) '应用副本里没有 .env'
        $base = "http://127.0.0.1:$($script:Port)"
        $script:Base = $base
        $page = Wait-Http200 "$base/admin/login" 240
        Assert ($null -ne $page) '登录页未在 240 秒内返回 200'
        $page.Content | Out-File -FilePath (Join-Path $ArtifactDir 'login-page.html') -Encoding UTF8
        Assert ($page.Content -notmatch 'Fatal error') '登录页是 PHP 致命错误页'
        Assert ($page.Content -match '客户管理工作台') '登录页不含客户管理工作台'
        Assert ($page.Content -match '登录') '登录页没有登录文案'
        Assert ($page.Content -notmatch '(?i)krayin|webkul') '登录页里仍有原品牌名'
        Log '登录页中文与零品牌断言通过'
    }

    Step 'storage 探针：junction 生效（public 磁盘文件可经 /storage 访问）' {
        $probeName = 'kr-probe.txt'
        $probeFile = Join-Path $script:AppCopy "storage\app\public\$probeName"
        'junction-probe' | Out-File -FilePath $probeFile -Encoding ASCII
        $r = Invoke-WebRequest -Uri "$($script:Base)/storage/$probeName" -TimeoutSec 30
        Assert ($r.StatusCode -eq 200) "探针文件返回 $($r.StatusCode)"
        Assert ($r.Content -match 'junction-probe') '探针内容不符'
        Log 'junction 探针通过'
    }

    Step '阶段A收尾：关窗后服务退出' {
        Close-ShellAndAssertServiceGone $script:Hwnd $script:PhpPath
        Start-Sleep -Seconds 3
    }

    Step '阶段B：二启 + HTTP 登录（出厂管理员）+ 仪表盘断言' {
        Start-Process -FilePath $script:MainExe
        $script:Hwnd = Wait-MainWindow $script:MainExe 90
        Assert ($script:Hwnd -ne [IntPtr]::Zero) '二启 90 秒内主窗口未出现'
        [void][WinCapKR]::ShowWindowAsync($script:Hwnd, 3)
        $script:Port = Wait-ServicePort $script:PhpPath 180
        Assert ($script:Port -gt 0) '二启 php 服务未监听端口'
        $base = "http://127.0.0.1:$($script:Port)"
        $script:Base = $base
        Log "二启服务: $base"
        $loginPage = Wait-Http200 "$base/admin/login" 240
        Assert ($null -ne $loginPage) '二启登录页未返回 200'
        # 用独立会话走真实表单登录（_token 必须取自同一会话的登录页，跨会话会 419）
        $firstPage = Invoke-WebRequest -Uri "$base/admin/login" -SessionVariable sess -TimeoutSec 30
        $script:Sess = $sess
        $tok = Get-CsrfToken $firstPage.Content
        $resp = Invoke-WebRequest -Uri "$base/admin/login" -Method Post -WebSession $sess -TimeoutSec 30 -SkipHttpErrorCheck -Body @{
            _token = $tok; email = 'admin@example.com'; password = 'admin123'
        }
        Log "登录 POST 状态: $($resp.StatusCode)"
        $dash = Invoke-WebRequest -Uri "$base/admin/dashboard" -WebSession $sess -TimeoutSec 30
        Assert ($dash.StatusCode -eq 200) "仪表盘返回 $($dash.StatusCode)（登录可能未成功）"
        $dash.Content | Out-File -FilePath (Join-Path $ArtifactDir 'dashboard-page.html') -Encoding UTF8
        Assert ($dash.Content -match '仪表盘') '仪表盘不含「仪表盘」'
        Assert ($dash.Content -match '客户管理工作台') '仪表盘不含客户管理工作台'
        Assert ($dash.Content -notmatch '(?i)krayin|webkul') '仪表盘里仍有原品牌名'
        Log '登录与仪表盘断言通过'
        $script:Token = Get-CsrfToken $dash.Content
    }

    Step 'CRM 主线：建联系人 / 组织 / 线索（HTTP 表单）+ 探针核对' {
        $base = $script:Base; $sess = $script:Sess; $tok = $script:Token
        $r = Invoke-WebRequest -Uri "$base/admin/contacts/persons/create" -Method Post -WebSession $sess -TimeoutSec 30 -SkipHttpErrorCheck -Body @{
            _token = $tok; entity_type = 'persons'; name = '张伟'
            'emails[0][value]' = 'zhangwei@demo.local'; 'emails[0][label]' = 'work'
            'contact_numbers[0][value]' = '13800138000'; 'contact_numbers[0][label]' = 'work'
            job_title = '采购经理'
        }
        Log "建联系人状态: $($r.StatusCode)"
        $r = Invoke-WebRequest -Uri "$base/admin/contacts/organizations/create" -Method Post -WebSession $sess -TimeoutSec 30 -SkipHttpErrorCheck -Body @{
            _token = $tok; entity_type = 'organizations'; name = '星辉商贸有限公司'
            'address[address]' = '中山路 100 号'; 'address[country]' = 'CN'
            'address[state]' = '广东'; 'address[city]' = '深圳'; 'address[postcode]' = '518000'
        }
        Log "建组织状态: $($r.StatusCode)"
        $r = Invoke-WebRequest -Uri "$base/admin/leads/create" -Method Post -WebSession $sess -TimeoutSec 30 -SkipHttpErrorCheck -Body @{
            _token = $tok; entity_type = 'leads'; title = '办公用品年度采购'; lead_value = '58000'
            lead_source_id = '2'; lead_type_id = '1'; lead_pipeline_id = '1'; lead_pipeline_stage_id = '1'
            'person[id]' = '1'; 'person[name]' = '张伟'
            'person[emails][0][value]' = 'zhangwei@demo.local'; 'person[emails][0][label]' = 'work'
        }
        Log "建线索状态: $($r.StatusCode)"
        $dbPath = Join-Path $script:AppCopy 'database\database.sqlite'
        $args = Get-PhpArgs
        $args += @($ProbePhp, ($dbPath -replace '\\', '/'))
        # extension_dir 是相对路径，必须在应用副本目录内跑 php（同壳的运行方式）
        Push-Location $script:AppCopy
        try { $out = & $script:PhpPath @args 2>&1 | Out-String } finally { Pop-Location }
        Log "探针输出: $out"
        Assert ($LASTEXITCODE -eq 0) "探针失败，退出码 $LASTEXITCODE"
        $probe = $out | ConvertFrom-Json
        Assert ($probe.persons -ge 1) '联系人未入库'
        Assert ($probe.organizations -ge 1) '组织未入库'
        Assert ($probe.leads -ge 1) '线索未入库'
        Assert ($probe.person_name -eq '张伟') "联系人姓名不符: $($probe.person_name)"
        Assert ($probe.lead_title -eq '办公用品年度采购') "线索标题不符: $($probe.lead_title)"
        Log 'CRM 主线入库核对通过'
        # 数据网格端点断言（列表页靠它取数；曾因 SQLite 排序列歧义/MySQL 函数 500，逐个验）
        foreach ($ep in 'contacts/persons', 'contacts/organizations', 'leads', 'products', 'quotes', 'settings/users') {
            $g = Invoke-WebRequest -Uri "$base/admin/$ep`?pagination[page]=1&pagination[per_page]=10" -WebSession $sess -TimeoutSec 30 -Headers @{ 'X-Requested-With' = 'XMLHttpRequest' } -SkipHttpErrorCheck
            Assert ($g.StatusCode -eq 200) "网格端点 $ep 返回 $($g.StatusCode)"
            Log "网格端点 $ep -> 200"
        }
        Log '数据网格端点断言通过'
    }

    Step 'PDF 中文断言：报价单/仪表盘 PDF 嵌入 Noto Sans SC 子集（防 §4.4 缺陷回归）' {
        $base = $script:Base; $sess = $script:Sess
        # 探针在应用副本里建一张中文报价单（模型层；HTTP 表单建单过于复杂，本地冒烟已验证此法）
        $args = Get-PhpArgs
        $args += @($PdfProbePhp, ($script:AppCopy -replace '\\', '/'))
        Push-Location $script:AppCopy
        try { $out = & $script:PhpPath @args 2>&1 | Out-String } finally { Pop-Location }
        Log "PDF 探针输出: $out"
        Assert ($LASTEXITCODE -eq 0) "PDF 探针失败，退出码 $LASTEXITCODE"
        $qid = ($out | ConvertFrom-Json).quote_id
        Assert ($qid -ge 1) "报价单 id 异常: $qid"
        Invoke-WebRequest -Uri "$base/admin/quotes/print/$qid" -WebSession $sess -TimeoutSec 60 -OutFile (Join-Path $ArtifactDir 'quote.pdf')
        Invoke-WebRequest -Uri "$base/admin/dashboard/export-pdf" -WebSession $sess -TimeoutSec 60 -OutFile (Join-Path $ArtifactDir 'dashboard.pdf')
        foreach ($name in 'quote.pdf', 'dashboard.pdf') {
            $p = Join-Path $ArtifactDir $name
            $bytes = [IO.File]::ReadAllBytes($p)
            Assert ($bytes.Length -gt 15000) "$name 太小（$($bytes.Length) 字节），疑似不是有效 PDF（可能 500 页）"
            Assert ($bytes.Length -lt 5MB) "$name 太大（$($bytes.Length) 字节），字体子集化可能失效（全量嵌入约 13MB）"
            $head = [Text.Encoding]::ASCII.GetString($bytes, 0, 5)
            Assert ($head -eq '%PDF-') "$name 不是 PDF（头部: $head）"
            $raw = [Text.Encoding]::ASCII.GetString($bytes)
            Assert ($raw.Contains('NotoSansSC')) "$name 未嵌入 NotoSansSC 字体（中文会变问号）"
            Log "$name 断言通过（$($bytes.Length) 字节，含 NotoSansSC）"
        }
        Log 'PDF 中文字体断言通过'
    }

    Step '等 WebView 导航完成并截图' {
        Start-Sleep -Seconds 12
        Add-Type -AssemblyName UIAutomationClient
        $el = [System.Windows.Automation.AutomationElement]::FromHandle($script:Hwnd)
        Assert ($null -ne $el) 'UIA 取不到主窗口'
        Log "窗口标题: '$($el.Current.Name)'"
        Assert ($el.Current.Name -match '客户管理工作台') '窗口标题不是客户管理工作台'
        Save-WindowScreenshot -Hwnd $script:Hwnd -OutPath $ShotPath
    }

    Step '阶段B收尾：关主窗口后服务应退出（超时 30s）' {
        Close-ShellAndAssertServiceGone $script:Hwnd $script:PhpPath
    }

    Log '=== KR 壳冒烟通过 ✅（装得上、首启预装落盘、junction 生效、登录走通、CRM 主线入库、关窗停服） ==='
    $exitCode = 0
} catch {
    Log ("=== KR 壳冒烟失败 ❌ 卡在第 {0} 步附近: {1}" -f $script:StepNo, $_.Exception.Message)
    $exitCode = 1
} finally {
    $shellLog = Join-Path (Split-Path $script:MainExe -Parent) 'kehu-gongzuotai.log' -ErrorAction SilentlyContinue
    if ($script:MainExe -and $shellLog -and (Test-Path $shellLog)) {
        Copy-Item $shellLog (Join-Path $ArtifactDir 'shell.log') -Force
        Log '--- 壳日志（尾 80 行） ---'
        Get-Content $shellLog -Tail 80 -ErrorAction SilentlyContinue | ForEach-Object { Log $_ }
        Log '--- 壳日志结束 ---'
    } else {
        $tmpLog = Join-Path $env:TEMP 'kehu-gongzuotai.log'
        if (Test-Path $tmpLog) {
            Copy-Item $tmpLog (Join-Path $ArtifactDir 'shell.log') -Force
            Log '--- 壳日志（TEMP，尾 80 行） ---'
            Get-Content $tmpLog -Tail 80 | ForEach-Object { Log $_ }
            Log '--- 壳日志结束 ---'
        } else { Log '未找到壳日志' }
    }
    if ($script:MainExe) {
        $installDir = Split-Path $script:MainExe
        Get-Process -ErrorAction SilentlyContinue |
            Where-Object { $_.Path -and ($_.Path.StartsWith($installDir) -or $_.Path.StartsWith($script:DataRoot)) } |
            Stop-Process -Force -ErrorAction SilentlyContinue
    }
    Log '已清理进程'
}
exit $exitCode
