# Actual Budget 官方 Windows 安装包真机首道筛（GitHub Actions windows-latest）
#
# 流程：从官方 GitHub Release 下载 v26.12.0 安装包 → 校验 SHA256 →
# NSIS 静默安装（/S）→ 启动主程序 → 等主窗口出现并最大化 →
# UIA 读取主窗口信息 + PrintWindow 截主界面图存 artifacts。
# 断言口径只有三条：装得上、起得来、主界面渲染出来。
#
# 已知限制（先说清，别把这道筛当最终视觉验收）：
# - windows-latest 的桌面分辨率固定 1024x768，基本改不动；
#   Actual 主界面按这个小尺寸渲染，截图里布局挤是环境所限，不是软件问题。
# - runner 是 Windows Server 2025、无真实 GPU，Electron 走软件渲染；
#   动画/视频类表现不作数。
# - 安装若弹 UAC 交互会卡住；runner 用户本身是管理员，NSIS /S 静默安装通常可绕过。
# 最终视觉验收（中文界面观感、商品图）仍要在真桌面（dusk 的 Mac/PC）上复核一次。
#
# 下载地址与 SHA256 来自 2026-12-25 本机实测（见
# products/workbench-actual/制作记录.md §5）：官方 Release v26.12.0，
# Actual-windows-x64.exe，135,022,442 字节。

[CmdletBinding()]
param(
    [string]$InstallerUrl    = 'https://github.com/actualbudget/actual/releases/download/v26.12.0/Actual-windows-x64.exe',
    [string]$ExpectedSha256  = 'd87ecfbf23f592065759a1e87ac148fad8b42fdbb0afc3375c179acdc2fd037c',
    [string]$ArtifactDir     = (Join-Path $PSScriptRoot '..\artifacts\actual')
)

$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Force -Path $ArtifactDir | Out-Null
$ResultLog = Join-Path $ArtifactDir 'install-results.log'
$ShotPath  = Join-Path $ArtifactDir 'main-window.png'
$Installer = Join-Path ([System.IO.Path]::GetTempPath()) 'Actual-windows-x64.exe'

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

# Win32 互操作：PrintWindow 截窗口（PW_RENDERFULLCONTENT=2，对 Electron/Chromium 内容有效）、
# 取窗口矩形、最大化窗口
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class WinCap {
    [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr hwnd, IntPtr hdc, uint flags);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hwnd, out RECT rect);
    [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr hwnd, int nCmdShow);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
}
'@
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms

function Save-WindowScreenshot([IntPtr]$Hwnd, [string]$OutPath) {
    $rect = New-Object WinCap+RECT
    Assert ([WinCap]::GetWindowRect($Hwnd, [ref]$rect)) 'GetWindowRect 失败'
    $w = $rect.Right - $rect.Left; $h = $rect.Bottom - $rect.Top
    Log "窗口尺寸: ${w}x${h}（runner 桌面上限 1024x768）"
    Assert ($w -gt 100 -and $h -gt 100) "窗口尺寸异常: ${w}x${h}"

    $bmp = New-Object System.Drawing.Bitmap($w, $h)
    $gfx = [System.Drawing.Graphics]::FromImage($bmp)
    $hdc = $gfx.GetHdc()
    $ok  = [WinCap]::PrintWindow($Hwnd, $hdc, 2)
    $gfx.ReleaseHdc($hdc); $gfx.Dispose()
    Log "PrintWindow 返回: $ok"

    # 空白检测：网格采样像素，若几乎全是同一颜色，视为没渲染出来，改走整屏截图兜底
    $colors = New-Object 'System.Collections.Generic.HashSet[int]'
    for ($x = 0; $x -lt $w; $x += [math]::Max(1, [int]($w / 40))) {
        for ($y = 0; $y -lt $h; $y += [math]::Max(1, [int]($h / 40))) {
            [void]$colors.Add($bmp.GetPixel($x, $y).ToArgb())
        }
    }
    Log "截图采样不同颜色数: $($colors.Count)"
    if ($colors.Count -lt 8) {
        Log 'PrintWindow 截图疑似空白，改用整屏 CopyFromScreen 兜底'
        $bmp.Dispose()
        $bmp = New-Object System.Drawing.Bitmap($rect.Right, $rect.Bottom)
        $gfx = [System.Drawing.Graphics]::FromImage($bmp)
        $gfx.CopyFromScreen(0, 0, 0, 0, $bmp.Size)
        $gfx.Dispose()
        # 裁到窗口区域
        $crop = $bmp.Clone((New-Object System.Drawing.Rectangle($rect.Left, $rect.Top, $w, $h)), $bmp.PixelFormat)
        $bmp.Dispose(); $bmp = $crop
    }
    $bmp.Save($OutPath, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
    Assert (Test-Path $OutPath) '截图文件未生成'
    Log "截图已存: $OutPath"
}

try {
    Step '下载官方安装包' {
        Log "URL: $InstallerUrl"
        Invoke-WebRequest -Uri $InstallerUrl -OutFile $Installer -TimeoutSec 900 -ErrorAction Stop
        $size = (Get-Item $Installer).Length
        Log "已下载: $size 字节"
        Assert ($size -eq 135022442) "安装包大小与官方公布不符: $size"
    }

    Step '校验 SHA256' {
        $hash = (Get-FileHash -Path $Installer -Algorithm SHA256).Hash.ToLower()
        Log "SHA256 = $hash"
        Assert ($hash -eq $ExpectedSha256.ToLower()) 'SHA256 与官方实测值不符，停止安装'
    }

    $script:ActualExe = $null
    Step '静默安装（NSIS /S）并定位主程序' {
        $p = Start-Process -FilePath $Installer -ArgumentList '/S' -PassThru -Wait
        Log "安装器退出码: $($p.ExitCode)"
        # NSIS 有时主进程先返回、实际文件稍后落盘，轮询等主程序出现（超时 180s）
        $candidates = @(
            # 2026-12-25 首跑实测：v26.12.0 实际装到 Programs\desktop-electron\Actual.exe
            (Join-Path $env:LOCALAPPDATA 'Programs\desktop-electron\Actual.exe'),
            (Join-Path $env:LOCALAPPDATA 'Programs\Actual\Actual.exe'),
            (Join-Path $env:ProgramFiles 'Actual\Actual.exe')
        )
        if (${env:ProgramFiles(x86)}) {
            $candidates += (Join-Path ${env:ProgramFiles(x86)} 'Actual\Actual.exe')
        }
        $deadline = (Get-Date).AddSeconds(180)
        while ((Get-Date) -lt $deadline -and -not $script:ActualExe) {
            foreach ($c in $candidates) { if ($c -and (Test-Path $c)) { $script:ActualExe = $c; break } }
            if (-not $script:ActualExe) {
                # 注册表卸载项兜底找安装目录
                $keys = @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*',
                          'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*')
                $hit = Get-ItemProperty $keys -ErrorAction SilentlyContinue |
                       Where-Object { $_.DisplayName -like 'Actual*' } | Select-Object -First 1
                if ($hit -and $hit.InstallLocation) {
                    $exe = Join-Path $hit.InstallLocation 'Actual.exe'
                    if (Test-Path $exe) { $script:ActualExe = $exe }
                }
            }
            if (-not $script:ActualExe) { Start-Sleep -Seconds 5 }
        }
        if (-not $script:ActualExe) {
            # 诊断 + 全盘兜底搜索：把 Programs 目录清单和所有 Actual*.exe 命中写进日志
            foreach ($root in @((Join-Path $env:LOCALAPPDATA 'Programs'), $env:ProgramFiles)) {
                if (Test-Path $root) {
                    $names = (Get-ChildItem $root -Directory -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name) -join ', '
                    Log "目录清单 $root : $names"
                }
            }
            $hits = Get-ChildItem -Path $env:LOCALAPPDATA, $env:ProgramFiles -Recurse -Filter 'Actual*.exe' -File -ErrorAction SilentlyContinue |
                    Where-Object { $_.FullName -ne $Installer }
            foreach ($h in $hits) { Log "搜索命中: $($h.FullName)" }
            $first = $hits | Select-Object -First 1
            if ($first) { $script:ActualExe = $first.FullName }
        }
        Assert (-not [string]::IsNullOrEmpty($script:ActualExe)) '安装后没找到 Actual.exe（候选路径、注册表、全盘搜索都没有）'
        Log "主程序: $($script:ActualExe)"
    }

    $script:Hwnd = [IntPtr]::Zero
    Step '启动主程序并等主窗口出现（超时 120s）' {
        Start-Process -FilePath $script:ActualExe
        $deadline = (Get-Date).AddSeconds(120)
        while ((Get-Date) -lt $deadline -and $script:Hwnd -eq [IntPtr]::Zero) {
            Start-Sleep -Seconds 2
            $proc = Get-Process -Name 'Actual' -ErrorAction SilentlyContinue |
                    Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
            if ($proc) { $script:Hwnd = $proc.MainWindowHandle }
        }
        Assert ($script:Hwnd -ne [IntPtr]::Zero) '120 秒内主窗口未出现'
        [void][WinCap]::ShowWindowAsync($script:Hwnd, 3)  # SW_MAXIMIZE，1024x768 下尽量铺满
        Start-Sleep -Seconds 10  # 等首屏渲染（全新安装首屏是建账本欢迎页，属正常主界面）
        Log "主窗口句柄: $($script:Hwnd)"
    }

    Step 'UIA 读取主窗口信息（断言 UI 树渲染）' {
        Add-Type -AssemblyName UIAutomationClient
        $el = [System.Windows.Automation.AutomationElement]::FromHandle($script:Hwnd)
        Assert ($null -ne $el) 'UIA 取不到主窗口元素'
        Log "窗口标题: '$($el.Current.Name)'，类名: $($el.Current.ClassName)"
        $all = $el.FindAll([System.Windows.Automation.TreeScope]::Descendants,
                           [System.Windows.Automation.Condition]::TrueCondition)
        Log "UIA 后代控件数: $($all.Count)"
        Assert ($all.Count -gt 5) 'UIA 后代控件太少，主界面疑似没渲染出来'
    }

    Step 'PrintWindow 截主界面图' {
        Save-WindowScreenshot -Hwnd $script:Hwnd -OutPath $ShotPath
    }

    Log '=== 安装首道筛通过 ✅（装得上、起得来、主界面渲染出来） ==='
    $exitCode = 0
} catch {
    Log ("=== 首道筛失败 ❌ 卡在第 {0} 步附近: {1}" -f $script:StepNo, $_.Exception.Message)
    $exitCode = 1
} finally {
    Get-Process -Name 'Actual' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Log '已清理 Actual 进程（runner 随后销毁，此步仅为日志完整）'
}
exit $exitCode
