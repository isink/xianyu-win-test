# Yagua 电商图片工作台（中文版）Windows 首启验证（GitHub Actions windows-latest）
#
# 被测对象 = 交付 zip 草案本体（files/yagua-delivery.zip，90.6MB）：
# 源码便携包形态——买家先装 Python 3.12/3.13，再双击「启动-Windows.bat」，
# bat 首次运行自动建 .venv、pip 装 requirements-lite.txt 轻量依赖、最后拉起 Tk GUI。
# 本脚本按买家路径原样走：解压 → 双击等价方式启动 bat → 等 GUI 主窗口出现 →
# UIA 记录窗口信息 → 截图 → 用包内 venv 的 python 直调压缩模块做最小功能冒烟
# （生成测试图 → batch_comprimir → 断言输出文件生成且变小）。
#
# 已知限制（结论口径）：runner 为 Windows Server 2025、桌面 1024x768、无真实 GPU；
# 这是第一道筛，最终视觉验收仍需真桌面复核。Tk 对 UIA 暴露有限，UIA 只记录不做硬断言，
# 硬断言 = 主窗口出现 + 截图非空白 + 功能冒烟输出成立。

[CmdletBinding()]
param(
    [string]$ZipPath     = (Join-Path $PSScriptRoot '..\files\yagua-delivery.zip'),
    [string]$ArtifactDir = (Join-Path $PSScriptRoot '..\artifacts\yagua')
)

$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Force -Path $ArtifactDir | Out-Null
$ResultLog = Join-Path $ArtifactDir 'yagua-results.log'
$ShotPath  = Join-Path $ArtifactDir 'yagua-main-window.png'
$WorkRoot  = Join-Path ([System.IO.Path]::GetTempPath()) 'yagua-delivery-test'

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
public static class WinCapY {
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
    [void][WinCapY]::SetForegroundWindow($Hwnd)
    Start-Sleep -Seconds 2
    $rect = New-Object WinCapY+RECT
    Assert ([WinCapY]::GetWindowRect($Hwnd, [ref]$rect)) 'GetWindowRect 失败'
    $w = $rect.Right - $rect.Left; $h = $rect.Bottom - $rect.Top
    Log "窗口尺寸: ${w}x${h}（位置 $($rect.Left),$($rect.Top)）"
    Assert ($w -gt 300 -and $h -gt 200) "窗口尺寸异常: ${w}x${h}"

    $bmp = New-Object System.Drawing.Bitmap($w, $h)
    $gfx = [System.Drawing.Graphics]::FromImage($bmp)
    $hdc = $gfx.GetHdc()
    $ok  = [WinCapY]::PrintWindow($Hwnd, $hdc, 0)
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
        [void][WinCapY]::SetForegroundWindow($Hwnd)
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
    }

    Step '记录 Python 环境（bat 依赖 py 启动器或 python）' {
        $pyList = (& py -0p 2>&1 | Out-String).Trim()
        Log "py -0p:`n$pyList"
        $hasPy = $null -ne (Get-Command py -ErrorAction SilentlyContinue)
        $hasPython = $null -ne (Get-Command python -ErrorAction SilentlyContinue)
        Log "py 启动器存在: $hasPy；python 命令存在: $hasPython"
        Assert ($hasPy -or $hasPython) 'runner 上没有 Python，bat 无法运行（买家环境要求先装 Python，此处为环境缺失）'
    }

    Step '按买家路径启动 bat，等 GUI 主窗口出现（超时 900s，含首启装依赖）' {
        # 环境约束（第 1 轮实测教训）：runner 的 py -3 默认抓最新版（当时是 3.15），
        # 而交付包 requirements-lite 钉的 Pillow 12.1.1 不支持 3.15、无预编译轮子，
        # pip 源码编译必失败。用 PY_PYTHON3=3.13 让 py 启动器按产品说明的受支持
        # 版本（3.12/3.13）选——这模拟的是按说明装了 3.13 的买家，未改动产品本体。
        $env:PY_PYTHON3 = '3.13'
        Log '已设 PY_PYTHON3=3.13（模拟按说明装 3.13 的买家；bat 的 py -3 在买家机上抓最新版的风险另行记录）'
        $batLog = Join-Path $WorkRoot 'bat-output.log'
        $bat = Join-Path $script:AppDir '启动-Windows.bat'
        $cmdLine = 'call "{0}" > "{1}" 2>&1' -f $bat, $batLog
        Start-Process -FilePath 'cmd.exe' -ArgumentList '/c', $cmdLine -WorkingDirectory $script:AppDir -WindowStyle Minimized
        Log 'bat 已启动，开始轮询 GUI 窗口（进程名 python 且 MainWindowHandle 非 0）'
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
        }
        if ($script:Hwnd -eq [IntPtr]::Zero -and (Test-Path $batLog)) {
            Log '--- bat 输出全文（诊断） ---'
            Get-Content $batLog -ErrorAction SilentlyContinue | ForEach-Object { Log $_ }
        }
        Assert ($script:Hwnd -ne [IntPtr]::Zero) '900 秒内 GUI 主窗口未出现（首启装依赖或启动失败，看 bat 日志）'
        [void][WinCapY]::ShowWindowAsync($script:Hwnd, 3)
        Start-Sleep -Seconds 8
    }

    Step 'UIA 记录窗口信息（Tk 暴露有限，仅记录不硬断言）' {
        Add-Type -AssemblyName UIAutomationClient
        $el = [System.Windows.Automation.AutomationElement]::FromHandle($script:Hwnd)
        Assert ($null -ne $el) 'UIA 取不到窗口元素'
        Log "窗口标题: '$($el.Current.Name)'，类名: $($el.Current.ClassName)"
        $all = $el.FindAll([System.Windows.Automation.TreeScope]::Descendants,
                           [System.Windows.Automation.Condition]::TrueCondition)
        Log "UIA 后代控件数: $($all.Count)（Tk 界面通常很少，仅供参考）"
    }

    Step '截主窗口图' {
        Save-WindowScreenshot -Hwnd $script:Hwnd -OutPath $ShotPath
    }

    Step '最小功能冒烟：venv python 直调压缩模块处理一张测试图' {
        $venvPy = Join-Path $script:AppDir '.venv\Scripts\python.exe'
        Assert (Test-Path $venvPy) ".venv python 不存在: $venvPy"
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
        # python 把「脚本所在目录」放 sys.path 首位而非工作目录，必须用 PYTHONPATH
        # 把应用目录喂进去，否则 import app 失败（第 2 轮实测教训）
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

    Log '=== Yagua Windows 首启验证通过 ✅（bat 首启装依赖 + GUI 起来 + 截图 + 压缩冒烟） ==='
    $exitCode = 0
} catch {
    Log ("=== Yagua 首启验证失败 ❌ 卡在第 {0} 步附近: {1}" -f $script:StepNo, $_.Exception.Message)
    $exitCode = 1
} finally {
    Get-Process -Name 'python' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Get-Process -Name 'cmd' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Log '已清理 python/cmd 进程（runner 随后销毁）'
}
exit $exitCode
