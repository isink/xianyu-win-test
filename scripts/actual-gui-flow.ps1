# Actual Budget GUI 全流程点击补验（实验性，GitHub Actions windows-latest）
#
# 前置已验（run 51798792997）：官方 v26.12.0 包下载校验 + 静默安装 + 启动 +
# 首启「Configure your server」页渲染。本脚本在同一安装流程之后继续往前走：
#   步骤1 点 Start（默认 localhost:5007）启动内置服务器
#   步骤2 进入文件层 → 新建账本文件（路过密码/加密页时选跳过类按钮）
#   步骤3 进主界面后尝试切换语言 zh-Hans（设置页找语言下拉）
#   步骤4 新建账户（中文名）
#   步骤5 记一笔中文收支
#   步骤6 预算页截图；步骤7 报表页截图
# 每步都存截图 + 把 UIA 控件名清单写进日志，卡住就如实记录卡在哪、当时界面上
# 有哪些可点控件——卡住本身就是有效结论，不硬凑。每步软失败不中断后续尝试；
# 最终以「是否进到主界面」决定退出码（进了=0，没进=1 供主线迭代）。
#
# 驱动方式：优先 UIA 按名找控件 + Invoke/Value/Selection 模式；UIA 找不到时
# 退到窗口相对坐标点击（坐标来自 2026-12-25 首启截图实测版式）+ SendKeys 键入。
# 已知限制：runner 桌面 1024x768、无真实 GPU（软件渲染）；这仍是第一道筛，
# 最终视觉验收（中文观感、商品图）留真桌面复核。

[CmdletBinding()]
param(
    [string]$InstallerUrl    = 'https://github.com/actualbudget/actual/releases/download/v26.12.0/Actual-windows-x64.exe',
    [string]$ExpectedSha256  = 'd87ecfbf23f592065759a1e87ac148fad8b42fdbb0afc3375c179acdc2fd037c',
    [string]$ArtifactDir     = (Join-Path $PSScriptRoot '..\artifacts\actual-gui')
)

$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Force -Path $ArtifactDir | Out-Null
$ResultLog = Join-Path $ArtifactDir 'gui-flow-results.log'
$Installer = Join-Path ([System.IO.Path]::GetTempPath()) 'Actual-windows-x64.exe'

$script:StepNo   = 0
$script:Reached  = 0
function Log([string]$Msg) {
    $line = "[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $Msg
    Write-Host $line
    Add-Content -Path $ResultLog -Value $line -Encoding UTF8
}
function Assert([bool]$Cond, [string]$Msg) {
    if (-not $Cond) { throw "断言失败: $Msg" }
}
# 硬步骤（安装/启动类）：失败即终止
function Step([string]$Name, [scriptblock]$Body) {
    $script:StepNo++
    Log ("=== STEP {0}: {1} ===" -f $script:StepNo, $Name)
    & $Body
    Log ("--- STEP {0} OK ---" -f $script:StepNo)
}
# 软步骤（GUI 点击类）：失败只记录，继续往后试
function TryStep([int]$FlowNo, [string]$Name, [scriptblock]$Body) {
    Log ("=== FLOW {0}: {1} ===" -f $FlowNo, $Name)
    try {
        & $Body
        $script:Reached = $FlowNo
        Log ("--- FLOW {0} REACHED ---" -f $FlowNo)
        return $true
    } catch {
        Log ("--- FLOW {0} BLOCKED: {1} ---" -f $FlowNo, $_.Exception.Message)
        return $false
    }
}

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class WinGui {
    [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr hwnd, IntPtr hdc, uint flags);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hwnd, out RECT rect);
    [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr hwnd, int nCmdShow);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint dx, uint dy, uint data, IntPtr extra);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    public static void ClickAt(int x, int y) {
        SetCursorPos(x, y);
        System.Threading.Thread.Sleep(250);
        mouse_event(0x0002, 0, 0, 0, IntPtr.Zero);
        System.Threading.Thread.Sleep(120);
        mouse_event(0x0004, 0, 0, 0, IntPtr.Zero);
    }
}
'@
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName UIAutomationClient

$script:Hwnd = [IntPtr]::Zero

function Get-WindowRect {
    $rect = New-Object WinGui+RECT
    Assert ([WinGui]::GetWindowRect($script:Hwnd, [ref]$rect)) 'GetWindowRect 失败'
    return $rect
}
function Save-Shot([string]$Name) {
    $path = Join-Path $ArtifactDir $Name
    try {
        $rect = Get-WindowRect
        $w = $rect.Right - $rect.Left; $h = $rect.Bottom - $rect.Top
        $bmp = New-Object System.Drawing.Bitmap($w, $h)
        $gfx = [System.Drawing.Graphics]::FromImage($bmp)
        $hdc = $gfx.GetHdc()
        [void][WinGui]::PrintWindow($script:Hwnd, $hdc, 2)
        $gfx.ReleaseHdc($hdc); $gfx.Dispose()
        $colors = New-Object 'System.Collections.Generic.HashSet[int]'
        for ($x = 0; $x -lt $w; $x += [math]::Max(1, [int]($w / 40))) {
            for ($y = 0; $y -lt $h; $y += [math]::Max(1, [int]($h / 40))) {
                [void]$colors.Add($bmp.GetPixel($x, $y).ToArgb())
            }
        }
        if ($colors.Count -lt 8) {
            Log "截图 $Name 疑似空白（颜色数 $($colors.Count)），改整屏裁剪兜底"
            $bmp.Dispose()
            [void][WinGui]::SetForegroundWindow($script:Hwnd)
            Start-Sleep -Seconds 1
            $full = New-Object System.Drawing.Bitmap($rect.Right, $rect.Bottom)
            $g2 = [System.Drawing.Graphics]::FromImage($full)
            $g2.CopyFromScreen(0, 0, 0, 0, $full.Size); $g2.Dispose()
            $bmp = $full.Clone((New-Object System.Drawing.Rectangle($rect.Left, $rect.Top, $w, $h)), $full.PixelFormat)
            $full.Dispose()
        }
        $bmp.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
        $bmp.Dispose()
        Log "截图已存: $Name"
    } catch {
        Log "截图 $Name 失败: $($_.Exception.Message)"
    }
}
function Get-UiTree {
    $el = [System.Windows.Automation.AutomationElement]::FromHandle($script:Hwnd)
    if ($null -eq $el) { return @() }
    $all = $el.FindAll([System.Windows.Automation.TreeScope]::Descendants,
                       [System.Windows.Automation.Condition]::TrueCondition)
    $items = @()
    foreach ($e in $all) {
        # 第 3 轮实测：个别 Chromium 元素 BoundingRectangle 给 ∞，直接转 int 会抛错，
        # 必须逐个净化（非有限/超大一律归 0）
        $rx = 0; $ry = 0; $rw = 0; $rh = 0
        try {
            $r = $e.Current.BoundingRectangle
            if ([double]::IsFinite($r.X) -and [math]::Abs($r.X) -lt 10000) { $rx = [int]$r.X }
            if ([double]::IsFinite($r.Y) -and [math]::Abs($r.Y) -lt 10000) { $ry = [int]$r.Y }
            if ([double]::IsFinite($r.Width) -and $r.Width -ge 0 -and $r.Width -lt 10000) { $rw = [int]$r.Width }
            if ([double]::IsFinite($r.Height) -and $r.Height -ge 0 -and $r.Height -lt 10000) { $rh = [int]$r.Height }
        } catch {}
        $items += [pscustomobject]@{
            Name = $e.Current.Name; Type = $e.Current.ControlType.ProgrammaticName -replace 'ControlType\.',''
            Aid  = $e.Current.AutomationId
            X = $rx; Y = $ry; W = $rw; H = $rh
            El = $e
        }
    }
    return $items
}
function Dump-Ui([string]$Tag) {
    $items = Get-UiTree
    Log "--- UIA 清单 [$Tag]：共 $($items.Count) 个后代控件 ---"
    foreach ($i in $items) {
        if (-not [string]::IsNullOrWhiteSpace($i.Name) -or $i.Type -in @('Button','Edit','ComboBox','Hyperlink','CheckBox','RadioButton','TabItem','ListItem')) {
            Log ("  [{0}] '{1}' aid='{2}' @({3},{4}) {5}x{6}" -f $i.Type, $i.Name, $i.Aid, $i.X, $i.Y, $i.W, $i.H)
        }
    }
    return $items
}
function Find-ByName($Items, [string[]]$Names) {
    foreach ($n in $Names) {
        $hit = $Items | Where-Object { $_.Name -eq $n } | Select-Object -First 1
        if ($hit) { return $hit }
    }
    foreach ($n in $Names) {
        $hit = $Items | Where-Object { $_.Name -like "*$n*" } | Select-Object -First 1
        if ($hit) { return $hit }
    }
    return $null
}
function Click-Item($Item) {
    $el = $Item.El
    try {
        $pat = $el.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
        $pat.Invoke(); Log "已 Invoke 点击 '$($Item.Name)'"; return
    } catch {}
    try {
        $pat = $el.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
        $pat.Toggle(); Log "已 Toggle 点击 '$($Item.Name)'"; return
    } catch {}
    $cx = $Item.X + [int]($Item.W / 2); $cy = $Item.Y + [int]($Item.H / 2)
    [WinGui]::ClickAt($cx, $cy)
    Log "已坐标点击 '$($Item.Name)' @($cx,$cy)"
}
function Click-Fraction([double]$Fx, [double]$Fy, [string]$What) {
    $rect = Get-WindowRect
    $cx = $rect.Left + [int](($rect.Right - $rect.Left) * $Fx)
    $cy = $rect.Top  + [int](($rect.Bottom - $rect.Top) * $Fy)
    [WinGui]::ClickAt($cx, $cy)
    Log "已相对坐标点击 $What @($cx,$cy)（窗口分数 $Fx,$Fy）"
}
function Wait-ForNames([string[]]$AnyOf, [int]$TimeoutSec, [string]$What) {
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 3
        $items = Get-UiTree
        foreach ($n in $AnyOf) {
            $hit = $items | Where-Object { $_.Name -like "*$n*" } | Select-Object -First 1
            if ($hit) { Log "等到了 [$What]：控件 '$($hit.Name)'"; return $items }
        }
    }
    Log "等待超时（${TimeoutSec}s）未见 [$What] 候选: $($AnyOf -join ' / ')"
    return $null
}

try {
    Step '下载并校验官方安装包' {
        Invoke-WebRequest -Uri $InstallerUrl -OutFile $Installer -TimeoutSec 900 -ErrorAction Stop
        $size = (Get-Item $Installer).Length
        Assert ($size -eq 135022442) "安装包大小不符: $size"
        $hash = (Get-FileHash -Path $Installer -Algorithm SHA256).Hash.ToLower()
        Assert ($hash -eq $ExpectedSha256.ToLower()) 'SHA256 不符'
        Log "下载+校验通过（$size 字节）"
    }

    $script:ActualExe = $null
    Step '静默安装并定位主程序' {
        $p = Start-Process -FilePath $Installer -ArgumentList '/S' -PassThru -Wait
        Log "安装器退出码: $($p.ExitCode)"
        $candidates = @(
            (Join-Path $env:LOCALAPPDATA 'Programs\desktop-electron\Actual.exe'),
            (Join-Path $env:LOCALAPPDATA 'Programs\Actual\Actual.exe'),
            (Join-Path $env:ProgramFiles 'Actual\Actual.exe')
        )
        $deadline = (Get-Date).AddSeconds(180)
        while ((Get-Date) -lt $deadline -and -not $script:ActualExe) {
            foreach ($c in $candidates) { if ($c -and (Test-Path $c)) { $script:ActualExe = $c; break } }
            if (-not $script:ActualExe) { Start-Sleep -Seconds 5 }
        }
        Assert (-not [string]::IsNullOrEmpty($script:ActualExe)) '没找到 Actual.exe'
        Log "主程序: $($script:ActualExe)"
    }

    Step '启动并等首启配置页' {
        Start-Process -FilePath $script:ActualExe
        $deadline = (Get-Date).AddSeconds(120)
        while ((Get-Date) -lt $deadline -and $script:Hwnd -eq [IntPtr]::Zero) {
            Start-Sleep -Seconds 2
            $proc = Get-Process -Name 'Actual' -ErrorAction SilentlyContinue |
                    Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
            if ($proc) { $script:Hwnd = $proc.MainWindowHandle }
        }
        Assert ($script:Hwnd -ne [IntPtr]::Zero) '主窗口未出现'
        [void][WinGui]::ShowWindowAsync($script:Hwnd, 3)
        [void][WinGui]::SetForegroundWindow($script:Hwnd)
        Start-Sleep -Seconds 10
        Log "主窗口句柄: $($script:Hwnd)"
    }

    [void](Dump-Ui '首启配置页')
    Save-Shot 'step0-config.png'

    # ---------- FLOW 1: 点 Start ----------
    $flow1 = TryStep 1 '点击 Start 启动内置服务器（默认 localhost:5007）' {
        $items = Get-UiTree
        $startBtn = Find-ByName $items @('Start')
        if ($startBtn) { Click-Item $startBtn } else {
            Log 'UIA 没找到 Start 按钮，用首启截图实测坐标（分数 0.667,0.608）'
            Click-Fraction 0.667 0.608 'Start 按钮（坐标兜底）'
        }
        $found = Wait-ForNames @('Create new file','Create a file','Create file','Get started','Welcome','Open file','Budget','password','Password') 150 '服务器启动后的下一层界面'
        $listen = Get-NetTCPConnection -LocalPort 5007 -State Listen -ErrorAction SilentlyContinue
        Log "5007 端口监听: $($null -ne $listen)"
        if (-not $found -and -not $listen) {
            Log 'Start 路径 150s 无进展，改点 "Don''t use a server" 备选路径并记录'
            $items2 = Get-UiTree
            $noSrv = $items2 | Where-Object { $_.Name -like '*use a server*' } | Select-Object -First 1
            if ($noSrv) { Click-Item $noSrv; Start-Sleep -Seconds 10 }
            $found2 = Wait-ForNames @('Create new file','Create a file','Create file','Get started','Welcome','Open file','Budget') 90 '不用服务器路径的下一层界面'
            Assert ($null -ne $found2) 'Start 与不用服务器两条路径都未进入下一层界面'
            Log '注：最终走的是「Don''t use a server」路径，不是 Start 路径'
        }
    }
    Save-Shot 'step1-after-start.png'
    [void](Dump-Ui 'Start 之后')

    # ---------- FLOW 2: 新建账本文件 ----------
    $flow2 = TryStep 2 '新建账本文件（先过服务器密码页，再建文件）' {
        # 第 1 轮实测：Start 后先到「Welcome to Actual!」服务器密码页（Password +
        # Confirm password + OK，无跳过）——必须先设一个测试密码才能进文件层。
        $items = Get-UiTree
        $pwEdit  = $items | Where-Object { $_.Type -eq 'Edit' -and $_.Name -eq 'Password' } | Select-Object -First 1
        $pwEdit2 = $items | Where-Object { $_.Type -eq 'Edit' -and $_.Name -eq 'Confirm password' } | Select-Object -First 1
        if ($pwEdit -and $pwEdit2) {
            Log '检测到服务器密码页，给两个密码框填同一测试密码'
            foreach ($e in @($pwEdit, $pwEdit2)) {
                try {
                    $vp = $e.El.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
                    $vp.SetValue('Test1234!')
                } catch {
                    [WinGui]::ClickAt($e.X + 40, $e.Y + [int]($e.H/2))
                    [System.Windows.Forms.SendKeys]::SendWait('Test1234!')
                }
            }
            Start-Sleep -Seconds 1
            $items = Get-UiTree
            $okBtn = Find-ByName $items @('OK')
            Assert ($null -ne $okBtn) '密码页没找到 OK 按钮'
            Click-Item $okBtn
            # 第 2 轮实测：设完密码不直接进文件层，而是先到「Sign in to this
            # Actual instance」登录页（一个 Password 框 + Sign in 按钮），要用
            # 刚设的密码再登录一次。用状态循环处理：见登录页就登录，见文件层就停。
            $deadline = (Get-Date).AddSeconds(150)
            $inFileLayer = $false
            while ((Get-Date) -lt $deadline -and -not $inFileLayer) {
                Start-Sleep -Seconds 3
                $items = Get-UiTree
                $fileHit = $items | Where-Object { $_.Name -like '*Create new file*' -or $_.Name -like '*Create a file*' -or $_.Name -like '*Get started*' -or $_.Name -like '*Upload file*' -or $_.Name -eq 'Budget' -or $_.Name -eq 'Add account' -or $_.Name -eq 'My Finances' } | Select-Object -First 1
                if ($fileHit) { $inFileLayer = $true; Log "已进入文件层/主界面（标志控件 '$($fileHit.Name)'）"; break }
                # 第 3 轮实测：v26.12 登录后的文件层是「Welcome to Actual」页，
                # 建文件入口叫「Start budgeting」（不是 Create new file），点它才建默认账本进主界面
                $startBudgeting = $items | Where-Object { $_.Type -eq 'Button' -and $_.Name -eq 'Start budgeting' } | Select-Object -First 1
                if ($startBudgeting) {
                    Log '检测到 Welcome 页「Start budgeting」入口，点击建默认账本'
                    Click-Item $startBudgeting
                    Start-Sleep -Seconds 8
                    continue
                }
                $signInBtn = $items | Where-Object { $_.Type -eq 'Button' -and $_.Name -eq 'Sign in' } | Select-Object -First 1
                $signInPw  = $items | Where-Object { $_.Type -eq 'Edit' -and $_.Name -eq 'Password' } | Select-Object -First 1
                if ($signInBtn -and $signInPw) {
                    Log '检测到实例登录页，填密码并点 Sign in'
                    try {
                        $vp = $signInPw.El.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
                        $vp.SetValue('Test1234!')
                    } catch {
                        [WinGui]::ClickAt($signInPw.X + 40, $signInPw.Y + [int]($signInPw.H/2))
                        [System.Windows.Forms.SendKeys]::SendWait('Test1234!')
                    }
                    Start-Sleep -Seconds 1
                    Click-Item $signInBtn
                    Start-Sleep -Seconds 5
                }
            }
            Assert $inFileLayer '设密码+登录后 150s 内仍未进入文件层'
            Log '服务器密码已设并完成实例登录，进入文件层'
        }
        $items = Get-UiTree
        $create = Find-ByName $items @('Create new file','Create a new file','Create a new budget','Create file','New file','Get started')
        if ($create) { Click-Item $create; Start-Sleep -Seconds 6 }
        else { Log '未见新建文件入口，可能已直接进主界面或停在文件列表，继续按现状处理' }
        # 已在主界面（侧栏有 Budget/Add account）时绝不能再跑下面的填表循环：
        # 主界面第一个文本框可能是预算金额格，误填会污染数据（第 3 轮教训预防）
        $inMainUi = $items | Where-Object { $_.Name -eq 'Add account' -or $_.Name -eq 'My Finances' } | Select-Object -First 1
        if ($inMainUi) { Log '已在主界面，跳过建文件填表循环' }
        # 可能出现命名/密码表单：给第一个文本框填账本名，再点继续类按钮；密码类页面优先跳过
        for ($round = 0; $round -lt 3 -and -not $inMainUi; $round++) {
            $items = Get-UiTree
            $skip = Find-ByName $items @('Skip','No password','Continue without','Don''t set','Not now')
            if ($skip) { Log "第 $round 轮见跳过类按钮 '$($skip.Name)'，点击"; Click-Item $skip; Start-Sleep -Seconds 5; continue }
            $edit = $items | Where-Object { $_.Type -eq 'Edit' -and $_.Name -notlike '*assword*' } | Select-Object -First 1
            if ($edit) {
                try {
                    $vp = $edit.El.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
                    $vp.SetValue('我的账本')
                    Log '已给第一个文本框填入账本名「我的账本」'
                } catch {
                    [WinGui]::ClickAt($edit.X + 40, $edit.Y + [int]($edit.H/2))
                    [System.Windows.Forms.SendKeys]::SendWait('我的账本')
                    Log 'ValuePattern 不可用，改点击+SendKeys 填账本名'
                }
            }
            $next = Find-ByName $items @('Create','Continue','Next','Done','OK','Get started','Start')
            if ($next) { Click-Item $next; Start-Sleep -Seconds 6 } else { break }
        }
        $found = Wait-ForNames @('Budget','Add account','Accounts','Reports','Spending','我的账本') 60 '主界面标志控件'
        Assert ($null -ne $found) '未检测到主界面标志（Budget/Add account/账本名），可能仍停在文件层'
    }
    Save-Shot 'step2-file.png'
    [void](Dump-Ui '文件层之后')

    # ---------- FLOW 3: 切换语言 zh-Hans ----------
    $flow3 = TryStep 3 '设置页切换语言为简体中文' {
        $items = Get-UiTree
        $settings = Find-ByName $items @('Settings')
        Assert ($null -ne $settings) '主界面没找到 Settings 入口'
        Click-Item $settings
        Start-Sleep -Seconds 5
        [void](Dump-Ui '设置页')
        $items = Get-UiTree
        $lang = $items | Where-Object { $_.Name -like '*Language*' -or $_.Aid -like '*language*' } | Select-Object -First 1
        if (-not $lang) {
            # 设置页可能是长页分节排版，语言项在下方：滚动两屏再找一次
            [void][WinGui]::SetForegroundWindow($script:Hwnd)
            [System.Windows.Forms.SendKeys]::SendWait('{PGDN}')
            Start-Sleep -Seconds 2
            [System.Windows.Forms.SendKeys]::SendWait('{PGDN}')
            Start-Sleep -Seconds 2
            [void](Dump-Ui '设置页滚动后')
            $items = Get-UiTree
            $lang = $items | Where-Object { $_.Name -like '*Language*' -or $_.Aid -like '*language*' } | Select-Object -First 1
        }
        Assert ($null -ne $lang) '设置页（含滚动后）没找到语言控件'
        Log "语言控件: [$($lang.Type)] '$($lang.Name)' @($($lang.X),$($lang.Y))"
        if ($lang.Type -eq 'ComboBox') {
            $el = $lang.El
            try {
                $ec = $el.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
                $ec.Expand(); Start-Sleep -Seconds 2
            } catch { [WinGui]::ClickAt($lang.X + [int]($lang.W/2), $lang.Y + [int]($lang.H/2)); Start-Sleep -Seconds 2 }
            $items = Get-UiTree
            $zh = $items | Where-Object { $_.Name -like '*简体*' -or $_.Name -like '*Chinese*' -or $_.Name -like '*zh*' } | Select-Object -First 1
            Assert ($null -ne $zh) '语言下拉展开后没找到中文选项'
            Click-Item $zh
            Start-Sleep -Seconds 5
            Log "已选择语言选项 '$($zh.Name)'"
        } else {
            throw "语言控件类型为 $($lang.Type)，本轮驱动未覆盖"
        }
    }
    Save-Shot 'step3-language.png'
    [void](Dump-Ui '语言切换后')

    # ---------- FLOW 4: 新建账户 ----------
    $flow4 = TryStep 4 '新建账户（中文名）' {
        $items = Get-UiTree
        $addAcct = Find-ByName $items @('Add account','Create account','New account','添加账户')
        if (-not $addAcct) {
            $acctNav = Find-ByName $items @('Accounts','All accounts','全部账户')
            if ($acctNav) { Click-Item $acctNav; Start-Sleep -Seconds 4; $items = Get-UiTree
                            $addAcct = Find-ByName $items @('Add account','Create account','New account','添加账户') }
        }
        Assert ($null -ne $addAcct) '没找到新建账户入口'
        Click-Item $addAcct
        Start-Sleep -Seconds 4
        [void](Dump-Ui '新建账户入口后')
        # 账户弹窗可能先让选类型（Checking/Savings/…卡片），先点 Checking 再填表
        $items = Get-UiTree
        $typePick = Find-ByName $items @('Checking','Cash','Savings')
        $hasEdit  = $items | Where-Object { $_.Type -eq 'Edit' } | Select-Object -First 1
        if ($typePick -and -not $hasEdit) {
            Log "先选账户类型 '$($typePick.Name)'"
            Click-Item $typePick
            Start-Sleep -Seconds 3
            [void](Dump-Ui '选类型后')
        }
        $items = Get-UiTree
        $edit = $items | Where-Object { $_.Type -eq 'Edit' } | Select-Object -First 1
        Assert ($null -ne $edit) '账户表单没找到名称输入框'
        try {
            $vp = $edit.El.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
            $vp.SetValue('日常账户')
        } catch {
            [WinGui]::ClickAt($edit.X + 40, $edit.Y + [int]($edit.H/2))
            [System.Windows.Forms.SendKeys]::SendWait('日常账户')
        }
        Log '已填账户名「日常账户」'
        Start-Sleep -Seconds 1
        $items = Get-UiTree
        $create = Find-ByName $items @('Create','Add','Save','Done','OK','创建','添加','保存')
        Assert ($null -ne $create) '账户表单没找到提交按钮'
        Click-Item $create
        Start-Sleep -Seconds 5
        $items = Get-UiTree
        $proof = $items | Where-Object { $_.Name -like '*日常账户*' } | Select-Object -First 1
        Assert ($null -ne $proof) '提交后界面上没出现「日常账户」，建账户未确认'
        Log '界面已出现「日常账户」，建账户确认'
    }
    Save-Shot 'step4-account.png'

    # ---------- FLOW 5: 记一笔中文收支 ----------
    $flow5 = TryStep 5 '记一笔中文支出（午餐 25）' {
        # 先点进刚建的账户页（交易按钮在账户页顶部）
        $items = Get-UiTree
        $acctLink = $items | Where-Object { $_.Name -like '*日常账户*' } | Select-Object -First 1
        if ($acctLink) { Click-Item $acctLink; Start-Sleep -Seconds 4; Log '已点进「日常账户」页' }
        $items = Get-UiTree
        $addTx = Find-ByName $items @('Add transaction','New transaction','添加交易','新建交易')
        Assert ($null -ne $addTx) '没找到 Add transaction 入口（可能需先点进账户页）'
        Click-Item $addTx
        Start-Sleep -Seconds 3
        [void][WinGui]::SetForegroundWindow($script:Hwnd)
        # 交易行编辑器：Tab 顺序因版式而异，用键入+Tab 的尽力路径，靠截图与后续 UIA 文本核对
        [System.Windows.Forms.SendKeys]::SendWait('午餐')
        [System.Windows.Forms.SendKeys]::SendWait('{TAB}')
        [System.Windows.Forms.SendKeys]::SendWait('{TAB}')
        [System.Windows.Forms.SendKeys]::SendWait('25')
        [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
        Start-Sleep -Seconds 4
        Log '已按 Tab 路径键入 午餐 / 25 并回车（是否落位看截图与 UIA 核对）'
        $items = Get-UiTree
        $proof = $items | Where-Object { $_.Name -like '*午餐*' } | Select-Object -First 1
        Assert ($null -ne $proof) 'UIA 文本里没核对到「午餐」，这笔账未确认落位'
        Log 'UIA 已核对到「午餐」，记账确认'
    }
    Save-Shot 'step5-transaction.png'

    # ---------- FLOW 6/7: 预算页与报表页 ----------
    $flow6 = TryStep 6 '打开预算页' {
        $items = Get-UiTree
        $budget = $items | Where-Object { $_.Name -eq 'Budget' -or $_.Name -eq '预算' } | Select-Object -First 1
        Assert ($null -ne $budget) '导航里没找到 Budget/预算'
        Click-Item $budget
        Start-Sleep -Seconds 5
    }
    Save-Shot 'step6-budget.png'

    $flow7 = TryStep 7 '打开报表页' {
        $items = Get-UiTree
        $reports = $items | Where-Object { $_.Name -eq 'Reports' -or $_.Name -eq 'Report' -or $_.Name -eq '报表' } | Select-Object -First 1
        Assert ($null -ne $reports) '导航里没找到 Reports/报表'
        Click-Item $reports
        Start-Sleep -Seconds 5
    }
    Save-Shot 'step7-reports.png'

    Log ("=== GUI 流程补验汇总：到达 FLOW {0} / 7（1=Start 2=建文件/主界面 3=语言 4=账户 5=记账 6=预算 7=报表） ===" -f $script:Reached)
    if ($script:Reached -ge 2) { $exitCode = 0 } else { $exitCode = 1 }
} catch {
    Log ("=== 补验在硬步骤失败 ❌ 第 {0} 步附近: {1}" -f $script:StepNo, $_.Exception.Message)
    $exitCode = 1
} finally {
    Get-Process -Name 'Actual' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Log '已清理 Actual 进程（runner 随后销毁）'
}
exit $exitCode
