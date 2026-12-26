# 网页更新监控工作台 Tauri 壳 Windows 云机冒烟（GitHub Actions windows-latest）
#
# 前置：同一 job 已完成 `npx tauri build`，NSIS 安装包位于
# cd-shell/src-tauri/target/release/bundle/nsis/*-setup.exe。
# 流程：静默安装 → 断言资源目录里的监控服务 monitor-svc.exe 存在 → 启动壳 →
# 断言服务进程在跑 → 断言数据目录落在 %APPDATA%\com.jiankong.workbench →
# 取首页 HTML（应为中文监控列表、含新品牌名）→ 等主窗口 → 截图 →
# 关主窗口后断言服务进程退出。

[CmdletBinding()]
param(
    [string]$BundleDir   = (Join-Path $PSScriptRoot '..\cd-shell\src-tauri\target\release\bundle\nsis'),
    [string]$ArtifactDir = (Join-Path $PSScriptRoot '..\artifacts\cd-tauri')
)

$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Force -Path $ArtifactDir | Out-Null
$ResultLog = Join-Path $ArtifactDir 'cd-results.log'
$ShotPath  = Join-Path $ArtifactDir 'main-window.png'
$PagePath  = Join-Path $ArtifactDir 'index-page.html'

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
public static class WinCapCD {
    [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr hwnd, IntPtr hdc, uint flags);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hwnd, out RECT rect);
    [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr hwnd, int nCmdShow);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
}
'@
Add-Type -AssemblyName System.Drawing

function Save-WindowScreenshot([IntPtr]$Hwnd, [string]$OutPath) {
    $rect = New-Object WinCapCD+RECT
    Assert ([WinCapCD]::GetWindowRect($Hwnd, [ref]$rect)) 'GetWindowRect 失败'
    $w = $rect.Right - $rect.Left; $h = $rect.Bottom - $rect.Top
    Log "窗口尺寸: ${w}x${h}"
    Assert ($w -gt 100 -and $h -gt 100) "窗口尺寸异常: ${w}x${h}"
    $bmp = New-Object System.Drawing.Bitmap($w, $h)
    $gfx = [System.Drawing.Graphics]::FromImage($bmp)
    $hdc = $gfx.GetHdc()
    $ok  = [WinCapCD]::PrintWindow($Hwnd, $hdc, 2)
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
    Step '静默安装（NSIS /S）并定位主程序与服务文件' {
        $p = Start-Process -FilePath $script:Installer -ArgumentList '/S' -PassThru -Wait
        Log "安装器退出码: $($p.ExitCode)"
        $deadline = (Get-Date).AddSeconds(120)
        while ((Get-Date) -lt $deadline -and -not $script:MainExe) {
            $hits = Get-ChildItem -Path $env:LOCALAPPDATA, $env:ProgramFiles -Recurse -Filter 'wangye-jiankong.exe' -File -ErrorAction SilentlyContinue |
                    Where-Object { $_.FullName -ne $script:Installer }
            $first = $hits | Select-Object -First 1
            if ($first) { $script:MainExe = $first.FullName }
            if (-not $script:MainExe) { Start-Sleep -Seconds 4 }
        }
        Assert (-not [string]::IsNullOrEmpty($script:MainExe)) '安装后没找到 wangye-jiankong.exe'
        Log "主程序: $($script:MainExe)"
        $installDir = Split-Path $script:MainExe
        $script:SvcPath = Join-Path $installDir 'monitor-app\monitor-svc.exe'
        Log "服务文件: $($script:SvcPath)（存在: $(Test-Path $script:SvcPath)）"
        if (-not (Test-Path $script:SvcPath)) {
            Get-ChildItem -Path $installDir -Recurse -ErrorAction SilentlyContinue |
                Select-Object -First 60 | ForEach-Object { Log "  安装目录文件: $($_.FullName)" }
        }
        Assert (Test-Path $script:SvcPath) '安装目录里没有 monitor-app\monitor-svc.exe（资源打包路径不对）'
        $wv = (Get-ItemProperty 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}' -ErrorAction SilentlyContinue).pv
        Log "WebView2 Runtime 版本（HKLM）: $wv"
    }

    $script:Hwnd = [IntPtr]::Zero
    Step '启动壳并等主窗口（超时 90s）' {
        $shellOut = Join-Path $ArtifactDir 'shell-stdout.log'
        $shellErr = Join-Path $ArtifactDir 'shell-stderr.log'
        Start-Process -FilePath $script:MainExe -RedirectStandardOutput $shellOut -RedirectStandardError $shellErr
        $deadline = (Get-Date).AddSeconds(90)
        while ((Get-Date) -lt $deadline -and $script:Hwnd -eq [IntPtr]::Zero) {
            Start-Sleep -Seconds 2
            $proc = Get-Process -ErrorAction SilentlyContinue |
                    Where-Object { $_.Path -eq $script:MainExe -and $_.MainWindowHandle -ne 0 } | Select-Object -First 1
            if ($proc) { $script:Hwnd = $proc.MainWindowHandle }
        }
        Assert ($script:Hwnd -ne [IntPtr]::Zero) '90 秒内主窗口未出现'
        [void][WinCapCD]::ShowWindowAsync($script:Hwnd, 3)
        Log "主窗口句柄: $($script:Hwnd)"
    }

    $script:Port = 0
    Step '断言服务在跑 + 数据目录 + 首页内容（超时 150s）' {
        $deadline = (Get-Date).AddSeconds(150)
        $dataRoot = Join-Path $env:APPDATA 'com.jiankong.workbench'
        $okAll = $false
        while ((Get-Date) -lt $deadline -and -not $okAll) {
            Start-Sleep -Seconds 3
            $svc = Get-Process -ErrorAction SilentlyContinue |
                   Where-Object { $_.Path -eq $script:SvcPath } | Select-Object -First 1
            if (-not $svc) { Log '等待服务进程…'; continue }
            $conns = Get-NetTCPConnection -OwningProcess $svc.Id -State Listen -ErrorAction SilentlyContinue
            if (-not $conns) { Log '等待服务监听端口…'; continue }
            $script:Port = ($conns | Select-Object -First 1).LocalPort
            try {
                $page = Invoke-WebRequest -Uri "http://127.0.0.1:$($script:Port)/" -Headers @{ 'Accept-Language' = 'zh-CN' } -TimeoutSec 8 -ErrorAction Stop
                if ($page.StatusCode -eq 200) {
                    $page.Content | Out-File -FilePath $PagePath -Encoding UTF8
                    $okAll = $true
                }
            } catch { Log "首页未通: $($_.Exception.Message)" }
        }
        Assert ($okAll) '服务未在 150 秒内提供首页'
        Log "服务端口: $($script:Port)"
        Log "数据根目录: $dataRoot（存在: $(Test-Path $dataRoot)）"
        Assert (Test-Path (Join-Path $dataRoot 'datastore')) 'app_data_dir 下没有 datastore 目录'
        $content = Get-Content $PagePath -Raw -Encoding UTF8
        Log "首页长度: $($content.Length)；含网页更新监控工作台: $($content -match '网页更新监控工作台')"
        Assert ($content -match '网页更新监控工作台') '首页未见品牌名网页更新监控工作台'
        Assert ($content -match '<title>网页更新监控工作台</title>') '首页标题不是网页更新监控工作台'
    }

    Step '等 WebView 导航完成并截图' {
        Start-Sleep -Seconds 10
        Add-Type -AssemblyName UIAutomationClient
        $el = [System.Windows.Automation.AutomationElement]::FromHandle($script:Hwnd)
        Assert ($null -ne $el) 'UIA 取不到主窗口'
        Log "窗口标题: '$($el.Current.Name)'"
        Save-WindowScreenshot -Hwnd $script:Hwnd -OutPath $ShotPath
    }

    Step '关主窗口后服务应退出（超时 30s）' {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class WinCloseCD {
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);
}
'@
        [void][WinCloseCD]::PostMessage($script:Hwnd, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero)  # WM_CLOSE
        $deadline = (Get-Date).AddSeconds(30)
        $gone = $false
        while ((Get-Date) -lt $deadline -and -not $gone) {
            Start-Sleep -Seconds 2
            $svcLeft = Get-Process -ErrorAction SilentlyContinue |
                       Where-Object { $_.Path -eq $script:SvcPath }
            if (-not $svcLeft) { $gone = $true }
        }
        Assert ($gone) '关窗 30 秒后服务仍在运行（壳退出未带走服务）'
        Log '服务已随关窗退出'
    }

    Log '=== CD 壳冒烟通过 ✅（装得上、起得来、服务在跑、中文界面、关窗停服） ==='
    $exitCode = 0
} catch {
    Log ("=== CD 壳冒烟失败 ❌ 卡在第 {0} 步附近: {1}" -f $script:StepNo, $_.Exception.Message)
    $exitCode = 1
} finally {
    if ($script:MainExe) {
        $installDir = Split-Path $script:MainExe
        $shellLog = Join-Path $installDir 'wangye-jiankong.log'
        if (Test-Path $shellLog) {
            Copy-Item $shellLog (Join-Path $ArtifactDir 'shell.log') -Force
            Log '--- 壳日志 ---'
            Get-Content $shellLog -ErrorAction SilentlyContinue | ForEach-Object { Log $_ }
            Log '--- 壳日志结束 ---'
        } else {
            Log "未找到壳日志（$shellLog）"
            $tmpLog = Join-Path $env:TEMP 'wangye-jiankong.log'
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
