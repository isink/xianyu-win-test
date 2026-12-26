# 报销台账工作台 Tauri 壳诊断（GitHub Actions windows-latest）
#
# 目的：定性第 5 轮异常——NSIS 静默安装退出码 0，但 120 秒内在候选路径
# 找不到主程序。本轮在定位阶段不抛错，先把证据全量落盘：
#   A. Defender 基线状态（实时保护/已有检出）
#   B. 静默安装 + 等安装子进程排空（NSIS 会自复制重拉，-Wait 只等父进程）
#   C. 定位：注册表卸载项 InstallLocation、候选目录全量清单、
#      LOCALAPPDATA/APPDATA/ProgramFiles(x86) 全域搜 baoxiao-taizhang*.exe
#   D. Defender 证据：Operational 事件日志（安装时间窗）+ MpThreat 检出
#   E. 找到主程序则继续全链：启动→窗口→sidecar/健康/数据目录→截图→
#      WM_CLOSE→断言 sidecar 退出
# 退出码：0 = 全链绿；1 = 未绿（原因看 tauri-diag-results.log）。

[CmdletBinding()]
param(
    [string]$BundleDir   = (Join-Path $PSScriptRoot '..\tauri-pilot\src-tauri\target\release\bundle\nsis'),
    [string]$ArtifactDir = (Join-Path $PSScriptRoot '..\artifacts\tauri-diag')
)

$ErrorActionPreference = 'Continue'
New-Item -ItemType Directory -Force -Path $ArtifactDir | Out-Null
$ResultLog = Join-Path $ArtifactDir 'tauri-diag-results.log'
$ShotPath  = Join-Path $ArtifactDir 'main-window.png'
$PagePath  = Join-Path $ArtifactDir 'index-page.html'

$script:StepNo = 0
$script:ChainOk = $false
$script:MainExe = $null
$script:SidecarPath = $null
$script:Hwnd = [IntPtr]::Zero
$script:Port = 0
$script:T0 = Get-Date

function Log([string]$Msg) {
    $line = "[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $Msg
    Write-Host $line
    Add-Content -Path $ResultLog -Value $line -Encoding UTF8
}
function Step([string]$Name) {
    $script:StepNo++
    Log ("=== STEP {0}: {1} ===" -f $script:StepNo, $Name)
}
function Dump-Dir([string]$Dir, [string]$Why) {
    if (-not (Test-Path $Dir)) { Log "目录不存在（$Why）: $Dir"; return }
    Log "目录清单（$Why）: $Dir"
    Get-ChildItem -Path $Dir -Recurse -File -ErrorAction SilentlyContinue |
        ForEach-Object { Log ("  {0,12}  {1}" -f $_.Length, $_.FullName) }
}

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class WinCapD {
    [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr hwnd, IntPtr hdc, uint flags);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hwnd, out RECT rect);
    [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr hwnd, int nCmdShow);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
}
'@
Add-Type -AssemblyName System.Drawing

function Save-WindowScreenshot([IntPtr]$Hwnd, [string]$OutPath) {
    $rect = New-Object WinCapD+RECT
    if (-not [WinCapD]::GetWindowRect($Hwnd, [ref]$rect)) { Log 'GetWindowRect 失败'; return $false }
    $w = $rect.Right - $rect.Left; $h = $rect.Bottom - $rect.Top
    Log "窗口尺寸: ${w}x${h}"
    if ($w -le 100 -or $h -le 100) { Log '窗口尺寸异常'; return $false }
    $bmp = New-Object System.Drawing.Bitmap($w, $h)
    $gfx = [System.Drawing.Graphics]::FromImage($bmp)
    $hdc = $gfx.GetHdc()
    $ok  = [WinCapD]::PrintWindow($Hwnd, $hdc, 2)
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
    Log "截图已存: $OutPath（存在: $(Test-Path $OutPath)）"
    return (Test-Path $OutPath)
}

function Find-MainExe([string]$Tag) {
    Log "--- 定位主程序（$Tag）---"
    $roots = @($env:LOCALAPPDATA, $env:APPDATA, $env:ProgramFiles, ${env:ProgramFiles(x86)}) |
             Where-Object { $_ -and (Test-Path $_) } | Select-Object -Unique
    $hits = @()
    foreach ($r in $roots) {
        $found = Get-ChildItem -Path $r -Recurse -Filter 'baoxiao-taizhang*.exe' -File -ErrorAction SilentlyContinue
        foreach ($f in $found) { $hits += $f }
    }
    if (-not $hits) { Log '全域搜索 baoxiao-taizhang*.exe：零命中'; return $null }
    foreach ($f in $hits) { Log ("命中: {0}（{1} 字节）" -f $f.FullName, $f.Length) }
    # 每个命中所在目录给全量清单（看 sidecar 是否同行、文件是否齐）
    $dirs = $hits | ForEach-Object { $_.DirectoryName } | Select-Object -Unique
    foreach ($d in $dirs) { Dump-Dir $d "命中目录 $d" }
    # 挑选主程序：排除安装包本体与 sidecar；优先 baoxiao-taizhang.exe
    $cands = $hits | Where-Object {
        $_.Name -ne 'ledger-svc.exe' -and $_.FullName -ne $script:Installer
    }
    $pick = $cands | Where-Object { $_.Name -ieq 'baoxiao-taizhang.exe' } | Select-Object -First 1
    if (-not $pick) { $pick = $cands | Where-Object { $_.Name -ieq 'baoxiao-taizhang.exe' } | Select-Object -First 1 }
    if (-not $pick) { $pick = $cands | Select-Object -First 1 }
    if ($pick) { Log "选定主程序: $($pick.FullName)" } else { Log '命中里没有可作主程序的文件' }
    return $pick
}

try {
    Log "诊断开始：T0=$($script:T0.ToString('yyyy-MM-dd HH:mm:ss'))；whoami=$(whoami)"
    Log "LOCALAPPDATA=$env:LOCALAPPDATA；APPDATA=$env:APPDATA；ProgramFiles=$env:ProgramFiles；ProgramFiles(x86)=${env:ProgramFiles(x86)}"

    Step 'Defender 基线'
    try {
        $st = Get-MpComputerStatus -ErrorAction Stop
        Log "Defender: AntivirusEnabled=$($st.AntivirusEnabled) RealTimeProtectionEnabled=$($st.RealTimeProtectionEnabled) IsTamperProtected=$($st.IsTamperProtected) AV签名更新时间=$($st.AntivirusSignatureLastUpdated)"
    } catch { Log "Get-MpComputerStatus 失败: $($_.Exception.Message)" }
    try {
        $th = Get-MpThreatDetection -ErrorAction Stop | Sort-Object InitialDetectionTime -Descending | Select-Object -First 5
        if ($th) { foreach ($t in $th) { Log "既有检出: $($t.InitialDetectionTime) ThreatID=$($t.ThreatID) 资源=$($t.Resources)" } }
        else { Log '既有检出: 无（近表为空）' }
    } catch { Log "Get-MpThreatDetection 失败: $($_.Exception.Message)" }

    Step '定位 NSIS 安装包'
    $found = Get-ChildItem -Path $BundleDir -Filter '*-setup.exe' -File -ErrorAction SilentlyContinue |
             Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $found) { Log "bundle 目录没有 *-setup.exe: $BundleDir"; throw '无安装包' }
    $script:Installer = $found.FullName
    Log "安装包: $($script:Installer)（$($found.Length) 字节）"
    Copy-Item $script:Installer (Join-Path $ArtifactDir $found.Name) -Force

    Step '静默安装（NSIS /S）+ 等安装进程排空'
    $p = Start-Process -FilePath $script:Installer -ArgumentList '/S' -PassThru -Wait
    Log "安装器父进程退出码: $($p.ExitCode)"
    $drainDeadline = (Get-Date).AddSeconds(90)
    $drained = $false
    while ((Get-Date) -lt $drainDeadline -and -not $drained) {
        $busy = Get-Process -ErrorAction SilentlyContinue |
                Where-Object { $_.ProcessName -match 'setup|baoxiao' -or ($_.Path -and $_.Path -eq $script:Installer) }
        if (-not $busy) { $drained = $true }
        else {
            Log ("安装相关进程仍在跑: " + (($busy | ForEach-Object { "$($_.ProcessName)#$($_.Id)" }) -join ', '))
            Start-Sleep -Seconds 3
        }
    }
    Log "安装进程排空: $drained（安装后已过 $([int]((Get-Date) - $script:T0).TotalSeconds) 秒）"

    Step '注册表卸载项（InstallLocation 权威落点）'
    $regRoots = @(
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    $script:RegInstallDir = $null
    foreach ($rr in $regRoots) {
        $entries = Get-ItemProperty $rr -ErrorAction SilentlyContinue |
                   Where-Object { $_.DisplayName -match '报销台账工作台' }
        foreach ($e in $entries) {
            Log "卸载项: DisplayName=$($e.DisplayName) Version=$($e.DisplayVersion) InstallLocation=$($e.InstallLocation) DisplayIcon=$($e.DisplayIcon) UninstallString=$($e.UninstallString)（键: $rr）"
            if ($e.InstallLocation) { $script:RegInstallDir = $e.InstallLocation }
        }
    }
    if (-not $script:RegInstallDir) { Log '注册表里没有报销台账工作台卸载项（或无 InstallLocation）' }
    else { Dump-Dir $script:RegInstallDir '注册表 InstallLocation' }

    Step '候选目录全量清单'
    $candDirs = @(
        (Join-Path $env:LOCALAPPDATA '报销台账工作台'),
        (Join-Path $env:LOCALAPPDATA 'Programs\报销台账工作台'),
        (Join-Path $env:ProgramFiles '报销台账工作台'),
        (Join-Path ${env:ProgramFiles(x86)} '报销台账工作台')
    ) | Select-Object -Unique
    foreach ($d in $candDirs) { Dump-Dir $d '候选目录' }

    Step '全域定位主程序（第 1 次）'
    $pick = Find-MainExe '安装后立即'
    if ($pick) { $script:MainExe = $pick.FullName }

    Step 'Defender 证据（安装时间窗事件 + 检出表）'
    try {
        $evts = Get-WinEvent -FilterHashtable @{
            LogName = 'Microsoft-Windows-Windows Defender/Operational'
            StartTime = $script:T0.AddMinutes(-2)
        } -ErrorAction Stop | Sort-Object TimeCreated
        if ($evts) {
            foreach ($ev in $evts) {
                $msg = ($ev.Message -replace '\s+', ' ')
                if ($msg.Length -gt 400) { $msg = $msg.Substring(0, 400) + '…' }
                Log "Defender事件: $($ev.TimeCreated.ToString('HH:mm:ss')) Id=$($ev.Id) Level=$($ev.LevelDisplayName) $msg"
            }
        } else { Log 'Defender 事件：时间窗内零条' }
    } catch { Log "Get-WinEvent Defender 失败: $($_.Exception.Message)" }
    try {
        $td = Get-MpThreatDetection -ErrorAction Stop |
              Where-Object { $_.InitialDetectionTime -ge $script:T0.AddMinutes(-2) }
        if ($td) { foreach ($t in $td) { Log "本轮新检出: $($t.InitialDetectionTime) ThreatID=$($t.ThreatID) ActionSuccess=$($t.ActionSuccess) 资源=$($t.Resources)" } }
        else { Log '本轮新检出: 无' }
        $threats = Get-MpThreat -ErrorAction SilentlyContinue
        if ($threats) { foreach ($t in $threats) { Log "MpThreat: $($t.ThreatName) IsActive=$($t.IsActive) DidThreatExecute=$($t.DidThreatExecute)" } }
    } catch { Log "Get-MpThreatDetection(本轮) 失败: $($_.Exception.Message)" }

    if (-not $script:MainExe) {
        Step '全域定位主程序（第 2 次，Defender 证据导出后复查）'
        $pick = Find-MainExe '复查'
        if ($pick) { $script:MainExe = $pick.FullName }
    }

    if (-not $script:MainExe) {
        Log '=== 定性：安装后主程序不在磁盘上（两轮全域搜索零可用命中）——结合 Defender 证据判断拦截/隔离，或安装未真正落盘 ==='
        throw '主程序未找到（证据已落盘）'
    }
    $script:SidecarPath = Join-Path (Split-Path $script:MainExe) 'ledger-svc.exe'
    Log "主程序: $($script:MainExe)；sidecar 同目录存在: $(Test-Path $script:SidecarPath)"

    Step '启动壳并等主窗口（超时 90s）'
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
            $procs = Get-Process -ErrorAction SilentlyContinue |
                     Where-Object { $_.Path -and $_.Path.StartsWith((Split-Path $script:MainExe)) }
            foreach ($pp in $procs) {
                Log ("诊断进程: pid={0} file={1} hwnd={2} title='{3}'" -f $pp.Id, (Split-Path $pp.Path -Leaf), $pp.MainWindowHandle, $pp.MainWindowTitle)
            }
            if (-not $procs) { Log '诊断进程: 安装目录下无任何进程在跑' }
            $plog = Join-Path (Split-Path $script:MainExe) 'baoxiao-workbench.log'
            if (Test-Path $plog) { Get-Content $plog -Tail 5 | ForEach-Object { Log "  pilot.log: $_" } }
            else { Log '诊断: 安装目录下还没有 pilot.log' }
        }
    }
    if ($script:Hwnd -eq [IntPtr]::Zero) { throw '90 秒内主窗口未出现' }
    [void][WinCapD]::ShowWindowAsync($script:Hwnd, 3)
    Log "主窗口句柄: $($script:Hwnd)"

    Step '断言 sidecar 在跑 + 数据目录 + 健康检查（超时 60s）'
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
    if (-not $okAll) { throw 'sidecar 未在 60 秒内通过健康检查' }
    Log "sidecar 端口: $($script:Port)；数据根: $dataRoot（存在: $(Test-Path $dataRoot)）"
    if (-not (Test-Path (Join-Path $dataRoot 'config'))) { throw 'app_data_dir 下没有 config 目录' }
    if (-not (Test-Path (Join-Path $dataRoot 'data'))) { throw 'app_data_dir 下没有 data 目录' }
    Get-ChildItem -Path $dataRoot -Recurse -ErrorAction SilentlyContinue |
        ForEach-Object { Log "  落盘: $($_.FullName)" }

    Step '取首页 HTML 存证'
    $page = Invoke-WebRequest -Uri "http://127.0.0.1:$($script:Port)/" -TimeoutSec 10 -ErrorAction Stop
    $page.Content | Out-File -FilePath $PagePath -Encoding UTF8
    Log "首页长度: $($page.Content.Length)；含 ExpenseOwl 字样: $($page.Content -match 'ExpenseOwl|expenseowl')；含报销台账工作台: $($page.Content -match '报销台账工作台')"
    Assert (-not ($page.Content -match 'ExpenseOwl|expenseowl')) '首页仍含 ExpenseOwl 字样（改名未生效）'
    Assert ($page.Content -match '报销台账工作台') '首页未见新品牌名报销台账工作台' 
    if ($page.Content.Length -le 200) { throw '首页内容过短，疑似没渲染' }

    Step '等 WebView 导航完成并截图'
    Start-Sleep -Seconds 8
    Add-Type -AssemblyName UIAutomationClient
    $el = [System.Windows.Automation.AutomationElement]::FromHandle($script:Hwnd)
    if (-not $el) { throw 'UIA 取不到主窗口' }
    Log "窗口标题: '$($el.Current.Name)'"
    $all = $el.FindAll([System.Windows.Automation.TreeScope]::Descendants,
                       [System.Windows.Automation.Condition]::TrueCondition)
    Log "UIA 后代控件数: $($all.Count)"
    if (-not (Save-WindowScreenshot -Hwnd $script:Hwnd -OutPath $ShotPath)) { throw '截图失败' }

    Step '关主窗口后 sidecar 应退出（超时 20s）'
    [void][WinCapD]::PostMessage($script:Hwnd, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero)  # WM_CLOSE
    $deadline = (Get-Date).AddSeconds(20)
    $gone = $false
    while ((Get-Date) -lt $deadline -and -not $gone) {
        Start-Sleep -Seconds 2
        $svcLeft = Get-Process -ErrorAction SilentlyContinue |
                   Where-Object { $_.Path -eq $script:SidecarPath }
        if (-not $svcLeft) { $gone = $true }
    }
    if (-not $gone) { throw '关窗 20 秒后 sidecar 仍在运行（壳退出未带走服务）' }
    Log 'sidecar 已随关窗退出'

    $script:ChainOk = $true
    Log '=== Tauri 壳全链绿 ✅（装得上、找得到、起得来、sidecar 在跑、界面渲染、关窗停服） ==='
} catch {
    Log ("=== Tauri 壳诊断未跑绿 ❌: {0}" -f $_.Exception.Message)
} finally {
    $pilotLog = $null
    if ($script:MainExe) {
        $byExe = Join-Path (Split-Path $script:MainExe) 'baoxiao-workbench.log'
        if (Test-Path $byExe) { $pilotLog = $byExe }
    }
    if (-not $pilotLog) {
        $alt = Join-Path $env:TEMP 'baoxiao-workbench.log'
        if (Test-Path $alt) { $pilotLog = $alt }
    }
    if ($pilotLog) {
        Copy-Item $pilotLog (Join-Path $ArtifactDir 'pilot.log') -Force
        Log '--- 壳内 pilot.log ---'
        Get-Content $pilotLog -ErrorAction SilentlyContinue | ForEach-Object { Log $_ }
        Log '--- pilot.log 结束 ---'
    } else {
        Log '未找到壳内 pilot.log，壳可能未跑到 setup'
    }
    if ($script:MainExe) {
        $installDir = Split-Path $script:MainExe
        Get-Process -ErrorAction SilentlyContinue |
            Where-Object { $_.Path -and $_.Path.StartsWith($installDir) } |
            Stop-Process -Force -ErrorAction SilentlyContinue
    }
    Log '已清理进程'
}
if ($script:ChainOk) { exit 0 } else { exit 1 }
