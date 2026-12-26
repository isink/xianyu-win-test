# 报销台账工作台 Tauri 壳 Windows 真机冒烟（GitHub Actions windows-latest）
#
# 前置：同一 job 已完成 `npx tauri build`，NSIS 安装包位于
# tauri-pilot/src-tauri/target/release/bundle/nsis/*-setup.exe。
# 流程：静默安装 → 启动壳 → 断言 sidecar 进程在跑 → 断言数据目录落在
# %APPDATA%\com.baoxiao.workbench（config/data）→ 从 sidecar 监听端口取
# /api/health 与首页 HTML → 等主窗口 → UIA + PrintWindow 截图（应为登录/首启页）。
#
# 限制同 actual-install：1024x768、软件渲染；这只是第一道筛，最终视觉验收留真桌面。

[CmdletBinding()]
param(
    [string]$BundleDir   = (Join-Path $PSScriptRoot '..\tauri-pilot\src-tauri\target\release\bundle\nsis'),
    [string]$ArtifactDir = (Join-Path $PSScriptRoot '..\artifacts\tauri')
)

$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Force -Path $ArtifactDir | Out-Null
$ResultLog = Join-Path $ArtifactDir 'tauri-results.log'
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
public static class WinCapT {
    [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr hwnd, IntPtr hdc, uint flags);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hwnd, out RECT rect);
    [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr hwnd, int nCmdShow);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
}
'@
Add-Type -AssemblyName System.Drawing

function Save-WindowScreenshot([IntPtr]$Hwnd, [string]$OutPath) {
    $rect = New-Object WinCapT+RECT
    Assert ([WinCapT]::GetWindowRect($Hwnd, [ref]$rect)) 'GetWindowRect 失败'
    $w = $rect.Right - $rect.Left; $h = $rect.Bottom - $rect.Top
    Log "窗口尺寸: ${w}x${h}"
    Assert ($w -gt 100 -and $h -gt 100) "窗口尺寸异常: ${w}x${h}"
    $bmp = New-Object System.Drawing.Bitmap($w, $h)
    $gfx = [System.Drawing.Graphics]::FromImage($bmp)
    $hdc = $gfx.GetHdc()
    $ok  = [WinCapT]::PrintWindow($Hwnd, $hdc, 2)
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
    Step '静默安装（NSIS /S）并定位主程序' {
        $p = Start-Process -FilePath $script:Installer -ArgumentList '/S' -PassThru -Wait
        Log "安装器退出码: $($p.ExitCode)"
        $candidates = @(
            (Join-Path $env:LOCALAPPDATA '报销台账工作台\baoxiao-taizhang.exe'),
            (Join-Path $env:ProgramFiles '报销台账工作台\baoxiao-taizhang.exe')
        )
        $deadline = (Get-Date).AddSeconds(120)
        while ((Get-Date) -lt $deadline -and -not $script:MainExe) {
            foreach ($c in $candidates) { if (Test-Path $c) { $script:MainExe = $c; break } }
            if (-not $script:MainExe) {
                $hits = Get-ChildItem -Path $env:LOCALAPPDATA, $env:ProgramFiles -Recurse -Filter 'baoxiao-taizhang.exe' -File -ErrorAction SilentlyContinue |
                        Where-Object { $_.FullName -ne $script:Installer }
                $first = $hits | Select-Object -First 1
                if ($first) { $script:MainExe = $first.FullName }
            }
            if (-not $script:MainExe) { Start-Sleep -Seconds 4 }
        }
        Assert (-not [string]::IsNullOrEmpty($script:MainExe)) '安装后没找到 baoxiao-taizhang.exe'
        Log "主程序: $($script:MainExe)"
        $script:SidecarPath = Join-Path (Split-Path $script:MainExe) 'ledger-svc.exe'
        Log "sidecar 同目录文件存在: $(Test-Path $script:SidecarPath)（$($script:SidecarPath)）"
        Assert (Test-Path $script:SidecarPath) '安装目录里没有 sidecar ledger-svc.exe'
        $wv = (Get-ItemProperty 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}' -ErrorAction SilentlyContinue).pv
        Log "WebView2 Runtime 版本（HKLM）: $wv"
    }

    $script:Hwnd = [IntPtr]::Zero
    Step '启动壳并等主窗口（超时 90s）' {
        $shellOut = Join-Path $ArtifactDir 'shell-stdout.log'
        $shellErr = Join-Path $ArtifactDir 'shell-stderr.log'
        Start-Process -FilePath $script:MainExe -RedirectStandardOutput $shellOut -RedirectStandardError $shellErr
        $deadline = (Get-Date).AddSeconds(90)
        $tick = 0
        while ((Get-Date) -lt $deadline -and $script:Hwnd -eq [IntPtr]::Zero) {
            Start-Sleep -Seconds 2
            $proc = Get-Process -ErrorAction SilentlyContinue |
                    Where-Object { $_.Path -eq $script:MainExe -and $_.MainWindowHandle -ne 0 } | Select-Object -First 1
            if ($proc) { $script:Hwnd = $proc.MainWindowHandle }
            $tick++
            if ($tick % 5 -eq 0) {
                # 按完整路径区分壳与 sidecar（进程名只差大小写，Get-Process -Name 分不开）
                $procs = Get-Process -ErrorAction SilentlyContinue |
                         Where-Object { $_.Path -and $_.Path.StartsWith((Split-Path $script:MainExe)) }
                foreach ($p in $procs) {
                    Log ("诊断进程: pid={0} file={1} hwnd={2} title='{3}'" -f $p.Id, (Split-Path $p.Path -Leaf), $p.MainWindowHandle, $p.MainWindowTitle)
                }
                if (-not $procs) { Log '诊断进程: 安装目录下无任何进程在跑' }
                $wvCount = @(Get-Process -Name 'msedgewebview2' -ErrorAction SilentlyContinue).Count
                Log "诊断: msedgewebview2 进程数=$wvCount；app_data_dir 存在=$(Test-Path (Join-Path $env:APPDATA 'com.baoxiao.workbench'))"
                $plog = Join-Path (Split-Path $script:MainExe) 'baoxiao-workbench.log'
                if (Test-Path $plog) {
                    Log '诊断: 壳内 pilot.log 最新 5 行:'
                    Get-Content $plog -Tail 5 | ForEach-Object { Log "  $_" }
                } else {
                    Log '诊断: 安装目录下还没有 pilot.log'
                }
            }
        }
        Assert ($script:Hwnd -ne [IntPtr]::Zero) '90 秒内主窗口未出现'
        [void][WinCapT]::ShowWindowAsync($script:Hwnd, 3)
        Log "主窗口句柄: $($script:Hwnd)"
    }

    $script:Port = 0
    Step '断言 sidecar 在跑 + 数据目录 + 健康检查（超时 60s）' {
        $deadline = (Get-Date).AddSeconds(60)
        $dataRoot = Join-Path $env:APPDATA 'com.baoxiao.workbench'
        $okAll = $false
        while ((Get-Date) -lt $deadline -and -not $okAll) {
            Start-Sleep -Seconds 2
            $svc = Get-Process -ErrorAction SilentlyContinue |
                   Where-Object { $_.Path -eq $script:SidecarPath } | Select-Object -First 1
            if (-not $svc) { Log '等待 sidecar 进程…'; continue }
            $conns = Get-NetTCPConnection -OwningProcess $svc.Id -State Listen -ErrorAction SilentlyContinue
            if (-not $conns) { Log '等待 sidecar 监听端口…'; continue }
            $script:Port = ($conns | Select-Object -First 1).LocalPort
            try {
                $health = Invoke-WebRequest -Uri "http://127.0.0.1:$($script:Port)/api/health" -TimeoutSec 5 -ErrorAction Stop
                if ($health.StatusCode -eq 200) { $okAll = $true }
            } catch { Log "健康检查未通: $($_.Exception.Message)" }
        }
        Assert ($okAll) 'sidecar 未在 60 秒内通过健康检查'
        Log "sidecar 端口: $($script:Port)"
        Log "数据根目录: $dataRoot（存在: $(Test-Path $dataRoot)）"
        Assert (Test-Path (Join-Path $dataRoot 'config')) 'app_data_dir 下没有 config 目录'
        Assert (Test-Path (Join-Path $dataRoot 'data')) 'app_data_dir 下没有 data 目录'
        Get-ChildItem -Path $dataRoot -Recurse -ErrorAction SilentlyContinue |
            ForEach-Object { Log "  落盘: $($_.FullName)" }
    }

    Step '取首页 HTML 存证（应为登录/首启页）' {
        $page = Invoke-WebRequest -Uri "http://127.0.0.1:$($script:Port)/" -TimeoutSec 10 -ErrorAction Stop
        $page.Content | Out-File -FilePath $PagePath -Encoding UTF8
        Log "首页长度: $($page.Content.Length)；含 ExpenseOwl 字样: $($page.Content -match 'ExpenseOwl|expenseowl')；含报销台账工作台: $($page.Content -match '报销台账工作台')"
        Assert (-not ($page.Content -match 'ExpenseOwl|expenseowl')) '首页仍含 ExpenseOwl 字样（改名未生效）'
        Assert ($page.Content -match '报销台账工作台') '首页未见新品牌名报销台账工作台' 
        Assert ($page.Content.Length -gt 200) '首页内容过短，疑似没渲染'
    }

    Step '等 WebView 导航完成并截图' {
        Start-Sleep -Seconds 8
        Add-Type -AssemblyName UIAutomationClient
        $el = [System.Windows.Automation.AutomationElement]::FromHandle($script:Hwnd)
        Assert ($null -ne $el) 'UIA 取不到主窗口'
        Log "窗口标题: '$($el.Current.Name)'"
        $all = $el.FindAll([System.Windows.Automation.TreeScope]::Descendants,
                           [System.Windows.Automation.Condition]::TrueCondition)
        Log "UIA 后代控件数: $($all.Count)"
        Save-WindowScreenshot -Hwnd $script:Hwnd -OutPath $ShotPath
    }

    Step '关主窗口后 sidecar 应退出（超时 20s）' {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class WinClose {
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);
}
'@
        [void][WinClose]::PostMessage($script:Hwnd, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero)  # WM_CLOSE
        $deadline = (Get-Date).AddSeconds(20)
        $gone = $false
        while ((Get-Date) -lt $deadline -and -not $gone) {
            Start-Sleep -Seconds 2
            $svcLeft = Get-Process -ErrorAction SilentlyContinue |
                       Where-Object { $_.Path -eq $script:SidecarPath }
            if (-not $svcLeft) { $gone = $true }
        }
        Assert ($gone) '关窗 20 秒后 sidecar 仍在运行（壳退出未带走服务）'
        Log 'sidecar 已随关窗退出'
    }

    Log '=== Tauri 壳冒烟通过 ✅（装得上、起得来、sidecar 在跑、界面渲染、关窗停服） ==='
    $exitCode = 0
} catch {
    Log ("=== Tauri 壳冒烟失败 ❌ 卡在第 {0} 步附近: {1}" -f $script:StepNo, $_.Exception.Message)
    $exitCode = 1
} finally {
    $pilotLog = Join-Path $env:TEMP 'baoxiao-workbench.log'
    if ($script:MainExe) {
        $byExe = Join-Path (Split-Path $script:MainExe) 'baoxiao-workbench.log'
        if (Test-Path $byExe) { $pilotLog = $byExe }
    }
    if (-not (Test-Path $pilotLog)) {
        $alt = Join-Path $env:LOCALAPPDATA 'Temp\baoxiao-workbench.log'
        if (Test-Path $alt) { $pilotLog = $alt }
    }
    if (Test-Path $pilotLog) {
        Copy-Item $pilotLog (Join-Path $ArtifactDir 'pilot.log') -Force
        Log '--- 壳内 pilot.log ---'
        Get-Content $pilotLog -ErrorAction SilentlyContinue | ForEach-Object { Log $_ }
        Log '--- pilot.log 结束 ---'
    } else {
        Log "未找到壳内 pilot.log（$pilotLog），壳可能未跑到 setup"
    }
    if ($script:MainExe) {
        $installDir = Split-Path $script:MainExe
        Get-Process -ErrorAction SilentlyContinue |
            Where-Object { $_.Path -and $_.Path.StartsWith($installDir) } |
            Stop-Process -Force -ErrorAction SilentlyContinue
    }
    Log '已清理进程'
}
exit $exitCode
