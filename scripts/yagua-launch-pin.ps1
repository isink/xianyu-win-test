# Yagua 电商图片工作台（中文版）钉版修复验证（GitHub Actions windows-latest）
#
# 背景：旧 bat 用 `py -3`，在装了 Python 3.15 的机器上会抓到 3.15，
# requirements-lite 钉的 Pillow 12.1.1 无 3.15 轮子、源码编译失败（run 51802991066 实证）。
# 新 bat 改为优先 py -3.13 → py -3.12 → 默认 py/python 须恰好 3.12/3.13 才用，
# 都没有则中文报错提示装 3.13 并退出。本脚本验证修复后的交付 zip 本体。
#
# 两个场景（-Scenario）：
#   regular  常规买家路径：不做任何版本引导（不设 PY_PYTHON3），bat 自己选版。
#            注：本 runner 的 py -3 默认本就是 3.15（py -0p 星号在 3.15），
#            所以常规场景同时也是对默认高版本的考验。
#   hostile  钉版证据：强制 PY_PYTHON3=3.15，让 `py -3` 明确解析到 3.15.3，
#            再跑 bat；断言建出的 .venv 仍是 3.13（不是 3.15）且 GUI 起来。
#
# 硬断言 = .venv Python 版本 ∈ {3.12, 3.13}（hostile 下还须 ≠3.15）
#          + GUI 主窗口出现且标题为「Yagua - 图像处理」
#          + 截图非空白 + 压缩冒烟输出变小。
# 已知限制：runner 为 Windows Server 2025、桌面 1024x768、无真实 GPU；
# 这是第一道筛，最终视觉验收仍需真桌面复核。

[CmdletBinding()]
param(
    [string]$ZipPath     = (Join-Path $PSScriptRoot '..\files\yagua-delivery.zip'),
    [string]$ArtifactDir = (Join-Path $PSScriptRoot '..\artifacts\yagua-pin'),
    [ValidateSet('regular','hostile')]
    [string]$Scenario    = 'regular'
)

$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Force -Path $ArtifactDir | Out-Null
$ResultLog = Join-Path $ArtifactDir 'yagua-results.log'
$ShotPath  = Join-Path $ArtifactDir 'yagua-main-window.png'
$WorkRoot  = Join-Path ([System.IO.Path]::GetTempPath()) "yagua-pin-$Scenario"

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
public static class WinCapYP {
    [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr hwnd, IntPtr hdc, uint flags);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hwnd, out RECT rect);
    [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr hwnd, int nCmdShow);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hwnd);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
}
'@
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms

function Save-WindowScreenshot([IntPtr]$Hwnd, [string]$OutPath) {
    [void][WinCapYP]::SetForegroundWindow($Hwnd)
    Start-Sleep -Seconds 2
    $rect = New-Object WinCapYP+RECT
    Assert ([WinCapYP]::GetWindowRect($Hwnd, [ref]$rect)) 'GetWindowRect 失败'
    $w = $rect.Right - $rect.Left; $h = $rect.Bottom - $rect.Top
    Log "窗口尺寸: ${w}x${h}（位置 $($rect.Left),$($rect.Top)）"
    Assert ($w -gt 300 -and $h -gt 200) "窗口尺寸异常: ${w}x${h}"

    $bmp = New-Object System.Drawing.Bitmap($w, $h)
    $gfx = [System.Drawing.Graphics]::FromImage($bmp)
    $hdc = $gfx.GetHdc()
    $ok  = [WinCapYP]::PrintWindow($Hwnd, $hdc, 0)
    $gfx.ReleaseHdc($hdc); $gfx.Dispose()
    Log "PrintWindow(0) 返回: $ok"

    $colors = New-Object 'System.Collections.Generic.HashSet[int]'
    for ($x = 0; $x -lt $w; $x += [math]::Max(1, [int]($w / 40))) {
        for ($y = 0; $y -lt $h; $y += [math]::Max(1, [int]($h / 40))) {
            [void]$colors.Add($bmp.GetPixel($x, $y).ToArgb())
        }
    }
    Log "截图采样不同颜色数: $($colors.Count)"
    if ($colors.Count -lt 8) {
        Log 'PrintWindow 截图疑似空白（Tk 窗口常见），改用整屏 CopyFromScreen 裁剪兜底'
        $bmp.Dispose()
        [void][WinCapYP]::SetForegroundWindow($Hwnd)
        Start-Sleep -Seconds 1
        $full = New-Object System.Drawing.Bitmap($rect.Right, $rect.Bottom)
        $gfx2 = [System.Drawing.Graphics]::FromImage($full)
        $gfx2.CopyFromScreen(0, 0, 0, 0, $full.Size)
        $gfx2.Dispose()
        $bmp = $full.Clone((New-Object System.Drawing.Rectangle($rect.Left, $rect.Top, $w, $h)), $full.PixelFormat)
        $full.Dispose()
        $colors2 = New-Object 'System.Collections.Generic.HashSet[int]'
        for ($x = 0; $x -lt $w; $x += [math]::Max(1, [int]($w / 40))) {
            for ($y = 0; $y -lt $h; $y += [math]::Max(1, [int]($h / 40))) {
                [void]$colors2.Add($bmp.GetPixel($x, $y).ToArgb())
            }
        }
        Log "兜底截图采样不同颜色数: $($colors2.Count)"
        Assert ($colors2.Count -ge 8) '兜底截图仍疑似空白，界面可能没渲染出来'
    }
    $bmp.Save($OutPath, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
    Assert (Test-Path $OutPath) '截图文件未生成'
    Log "截图已存: $OutPath"
}

$script:AppDir = $null
$script:Hwnd   = [IntPtr]::Zero

try {
    Log "场景: $Scenario"

    Step '解压交付 zip 并定位启动脚本' {
        Assert (Test-Path $ZipPath) "交付 zip 不在仓库路径: $ZipPath"
        Log "zip 大小: $((Get-Item $ZipPath).Length) 字节"
        if (Test-Path $WorkRoot) { Remove-Item $WorkRoot -Recurse -Force }
        New-Item -ItemType Directory -Force -Path $WorkRoot | Out-Null
        Expand-Archive -Path $ZipPath -DestinationPath $WorkRoot -Force
        $bat = Get-ChildItem -Path $WorkRoot -Recurse -Filter '启动-Windows.bat' -File | Select-Object -First 1
        Assert ($null -ne $bat) 'zip 里没找到 启动-Windows.bat'
        $script:AppDir = $bat.Directory.FullName
        Log "应用目录: $($script:AppDir)"
        Assert (Test-Path (Join-Path $script:AppDir 'main.py')) '应用目录里没有 main.py'
        Assert (Test-Path (Join-Path $script:AppDir 'requirements-lite.txt')) '应用目录里没有 requirements-lite.txt'
        $batText = Get-Content $bat.FullName -Raw -Encoding UTF8
        Assert ($batText -match 'py -3\.13') 'bat 里没有 py -3.13 钉版逻辑，被测对象不是修复后的包'
        Log 'bat 含 py -3.13 钉版逻辑，确认是修复后交付包'
    }

    Step '记录 Python 环境并按场景布置默认版本' {
        $pyList = (& py -0p 2>&1 | Out-String).Trim()
        Log "py -0p:`n$pyList"
        $py3ver = (& py -3 --version 2>&1 | Out-String).Trim()
        Log "未引导时 py -3 --version: $py3ver"
        if ($Scenario -eq 'hostile') {
            $env:PY_PYTHON3 = '3.15'
            $forced = (& py -3 --version 2>&1 | Out-String).Trim()
            Log "hostile：已设 PY_PYTHON3=3.15，py -3 --version: $forced"
            Assert ($forced -match 'Python 3\.15\.') "hostile 场景没能把 py -3 逼到 3.15（实际: $forced），本场景证据无效"
        } else {
            Remove-Item Env:PY_PYTHON3 -ErrorAction SilentlyContinue
            Log 'regular：未设 PY_PYTHON3，bat 须自行选版（runner 默认 py -3 即 3.15）'
        }
    }

    Step '按买家路径启动 bat，等 GUI 主窗口出现（超时 900s，含首启装依赖）' {
        $batLog = Join-Path $WorkRoot 'bat-output.log'
        $bat = Join-Path $script:AppDir '启动-Windows.bat'
        $cmdLine = 'call "{0}" > "{1}" 2>&1' -f $bat, $batLog
        Start-Process -FilePath 'cmd.exe' -ArgumentList '/c', $cmdLine -WorkingDirectory $script:AppDir -WindowStyle Minimized
        Log 'bat 已启动，开始轮询 GUI 窗口（进程名 python 且 MainWindowHandle 非 0）'
        $script:DeadTicks = 0
        $deadline = (Get-Date).AddSeconds(900)
        $tick = 0
        while ((Get-Date) -lt $deadline -and $script:Hwnd -eq [IntPtr]::Zero) {
            Start-Sleep -Seconds 10
            $tick++
            $proc = Get-Process -Name 'python' -ErrorAction SilentlyContinue |
                    Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
            if ($proc) {
                $script:Hwnd = $proc.MainWindowHandle
                Log "GUI 窗口出现：进程 $($proc.Id)，标题 '$($proc.MainWindowTitle)'"
                break
            }
            if ($tick % 6 -eq 0) {
                $venvReady = Test-Path (Join-Path $script:AppDir '.venv\Scripts\python.exe')
                $tail = ''
                if (Test-Path $batLog) { $tail = (Get-Content $batLog -Tail 3 -ErrorAction SilentlyContinue) -join ' | ' }
                Log "等待中 $([int]($tick*10))s：.venv 已建=$venvReady；bat 日志尾: $tail"
            }
            # 失败快退：bat 已停在 pause（脚本已死）且 .venv 没建起来，连续 3 个轮询周期就提前结束
            if (Test-Path $batLog) {
                $lastLine = (Get-Content $batLog -Tail 1 -ErrorAction SilentlyContinue)
                $venvPyExists = Test-Path (Join-Path $script:AppDir '.venv\Scripts\python.exe')
                if ($lastLine -match 'Press any key' -and -not $venvPyExists) {
                    $script:DeadTicks++
                    if ($script:DeadTicks -ge 3) {
                        Log 'bat 已停在 pause 且未建 .venv，判定启动脚本失败，提前结束等待'
                        break
                    }
                } else { $script:DeadTicks = 0 }
            }
        }
        if ($script:Hwnd -eq [IntPtr]::Zero -and (Test-Path $batLog)) {
            Log '--- bat 输出全文（诊断） ---'
            Get-Content $batLog -ErrorAction SilentlyContinue | ForEach-Object { Log $_ }
        }
        Assert ($script:Hwnd -ne [IntPtr]::Zero) '900 秒内 GUI 主窗口未出现（首启装依赖或启动失败，看 bat 日志）'
        [void][WinCapYP]::ShowWindowAsync($script:Hwnd, 3)
        Start-Sleep -Seconds 8
    }

    Step '钉版证据：核 .venv 的 Python 版本与 bat 选版输出' {
        $venvPy = Join-Path $script:AppDir '.venv\Scripts\python.exe'
        Assert (Test-Path $venvPy) ".venv python 不存在: $venvPy"
        $venvVer = (& $venvPy --version 2>&1 | Out-String).Trim()
        Log ".venv Python 版本: $venvVer"
        Assert ($venvVer -match '^Python 3\.(13|12)\.') ".venv 版本不在受支持范围（应为 3.13/3.12）: $venvVer"
        if ($Scenario -eq 'hostile') {
            Assert ($venvVer -notmatch '3\.15\.') "hostile 场景下 .venv 仍被 3.15 建出，钉版未生效: $venvVer"
            Log 'hostile 证据成立：py -3 默认 3.15 时，bat 仍选受支持版本建 venv'
        }
        $batLog = Join-Path $WorkRoot 'bat-output.log'
        if (Test-Path $batLog) {
            $pick = Get-Content $batLog -ErrorAction SilentlyContinue | Where-Object { $_ -match '已找到合适的 Python' } | Select-Object -First 1
            Log "bat 选版输出行: $pick"
        }
    }

    Step 'UIA 记录窗口信息并断言标题' {
        Add-Type -AssemblyName UIAutomationClient
        $el = [System.Windows.Automation.AutomationElement]::FromHandle($script:Hwnd)
        Assert ($null -ne $el) 'UIA 取不到窗口元素'
        Log "窗口标题: '$($el.Current.Name)'，类名: $($el.Current.ClassName)"
        Assert ($el.Current.Name -eq 'Yagua - 图像处理') "窗口标题不是「Yagua - 图像处理」: '$($el.Current.Name)'"
        $all = $el.FindAll([System.Windows.Automation.TreeScope]::Descendants,
                           [System.Windows.Automation.Condition]::TrueCondition)
        Log "UIA 后代控件数: $($all.Count)（Tk 界面通常很少，仅供参考）"
    }

    Step '截主窗口图' {
        Save-WindowScreenshot -Hwnd $script:Hwnd -OutPath $ShotPath
    }

    Step '最小功能冒烟：venv python 直调压缩模块处理一张测试图' {
        $venvPy = Join-Path $script:AppDir '.venv\Scripts\python.exe'
        $smokeDir = Join-Path $WorkRoot 'smoke'
        $outDir   = Join-Path $smokeDir 'out'
        New-Item -ItemType Directory -Force -Path $outDir | Out-Null
        $smokePy  = Join-Path $smokeDir 'smoke.py'
        $smokeCode = @'
# -*- coding: utf-8 -*-
import json, sys
from pathlib import Path
from PIL import Image, ImageDraw

work = Path(sys.argv[1])
src = work / "test-input.jpg"
img = Image.new("RGB", (1200, 900), (58, 110, 165))
d = ImageDraw.Draw(img)
for i in range(6):
    d.rectangle([40 + i * 30, 40 + i * 30, 500 + i * 60, 380 + i * 40],
                outline=(240, 200, 60), width=6)
img.save(src, quality=92)
in_size = src.stat().st_size

from app.modules.compress import batch_comprimir
out_dir = work / "out"
out_dir.mkdir(exist_ok=True)
batch_comprimir([str(src)], str(out_dir), calidad=60)
outs = sorted(p for p in out_dir.iterdir() if p.is_file())
print(json.dumps({
    "input_bytes": in_size,
    "outputs": [{"name": p.name, "bytes": p.stat().st_size} for p in outs],
}, ensure_ascii=False))
'@
        Set-Content -Path $smokePy -Value $smokeCode -Encoding UTF8
        $env:PYTHONPATH = $script:AppDir
        $smokeLog = Join-Path $smokeDir 'smoke-output.log'
        $p = Start-Process -FilePath $venvPy -ArgumentList ('"{0}" "{1}"' -f $smokePy, $smokeDir) `
                 -WorkingDirectory $script:AppDir -NoNewWindow -Wait -PassThru `
                 -RedirectStandardOutput $smokeLog -RedirectStandardError "$smokeLog.err"
        $outText = (Get-Content $smokeLog -Raw -ErrorAction SilentlyContinue)
        $errText = (Get-Content "$smokeLog.err" -Raw -ErrorAction SilentlyContinue)
        Log "冒烟退出码: $($p.ExitCode)"
        Log "冒烟 stdout: $outText"
        if ($errText) { Log "冒烟 stderr: $errText" }
        Assert ($p.ExitCode -eq 0) "冒烟脚本退出码非 0: $($p.ExitCode)"
        $jsonLine = ($outText -split "`n" | Where-Object { $_ -match '^\{' } | Select-Object -Last 1)
        Assert (-not [string]::IsNullOrEmpty($jsonLine)) '冒烟没有输出结果 JSON'
        $res = $jsonLine | ConvertFrom-Json
        Assert ($res.outputs.Count -ge 1) '压缩没有生成输出文件'
        Log "输入 $($res.input_bytes) 字节 → 输出 $($res.outputs[0].name) $($res.outputs[0].bytes) 字节"
        Assert ($res.outputs[0].bytes -lt $res.input_bytes) '压缩输出没有变小'
    }

    Log "=== Yagua 钉版验证通过 ✅（场景 $Scenario：bat 自选受支持版本 + GUI 起来 + 截图 + 压缩冒烟） ==="
    $exitCode = 0
} catch {
    Log ("=== Yagua 钉版验证失败 ❌（场景 {0}）卡在第 {1} 步附近: {2}" -f $Scenario, $script:StepNo, $_.Exception.Message)
    $exitCode = 1
} finally {
    Get-Process -Name 'python' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Get-Process -Name 'cmd' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Log '已清理 python/cmd 进程（runner 随后销毁）'
}
exit $exitCode
