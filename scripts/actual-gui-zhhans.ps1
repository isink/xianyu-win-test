# Actual Budget GUI 简体中文自建版验证（GitHub Actions windows-latest）
# 与 actual-gui-zh.ps1 的唯一差异：安装包大小断言改为参数化（自建版大小不同），其余链路逐字复用。
#
# 在已跑通的链路（下载校验→静默安装→首启配置→Start→设服务器密码→实例登录→
# Start budgeting→主界面，见 actual-gui-flow.ps1 / run 51806967491）之后续跑：
#   FLOW 3 设置页把 Display language 从 'System default' 切到简体中文
#          ——上一轮卡点：驱动按名抓到的是分节标题 Text 'Language'；本轮按
#          第 4 轮 UIA 实测定位真正的下拉：[Button] 'System default'
#          （react-aria Select，Name=当前值），Invoke 打开 listbox 后按名选中文项。
#   FLOW 4 回预算页截中文主界面（封面主图素材）
#   FLOW 5 回文件页（欢迎页）截中文版：先试左上文件菜单 Manage files，
#          不行则重启应用走状态循环（配置/登录/文件页逐态处理）
#   FLOW 6 从文件页重开账本回主界面（确认语言保持）
# 每步截图 + UIA 清单入日志；卡住如实记录，不硬凑、不造假截图。
# 已知限制：runner 桌面 1024x768、无真实 GPU；最终视觉验收留真桌面。

[CmdletBinding()]
param(
    [string]$InstallerUrl    = 'https://github.com/actualbudget/actual/releases/download/v26.12.0/Actual-windows-x64.exe',
    [string]$ExpectedSha256  = 'd87ecfbf23f592065759a1e87ac148fad8b42fdbb0afc3375c179acdc2fd037c',
    [long]$ExpectedSize      = 0,
    [string]$ArtifactDir     = (Join-Path $PSScriptRoot '..\artifacts\actual-gui-zhhans')
)

$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Force -Path $ArtifactDir | Out-Null
$ResultLog = Join-Path $ArtifactDir 'gui-zh-results.log'
$Installer = Join-Path ([System.IO.Path]::GetTempPath()) 'Actual-windows-x64.exe'

$script:StepNo   = 0
$script:Reached  = 0
$script:LanguageSwitched = $false
$script:AtFilesPage = $false
function Log([string]$Msg) {
    $line = "[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $Msg
    Write-Host $line
    Add-Content -Path $ResultLog -Value $line -Encoding UTF8
}
function Assert([bool]$Cond, [string]$Msg) {
    if (-not $Cond) { throw "断言失败: $Msg" }
}
function Step([string]$Name, [scriptblock]$Body) {
    $script:StepNo++
    Log ("=== STEP {0}: {1} ===" -f $script:StepNo, $Name)
    & $Body
    Log ("--- STEP {0} OK ---" -f $script:StepNo)
}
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
    public static void Wheel(int delta) { mouse_event(0x0800, 0, 0, (uint)delta, IntPtr.Zero); }
    [StructLayout(LayoutKind.Sequential)] public struct INPUT { public uint type; public KEYBDINPUT ki; }
    [StructLayout(LayoutKind.Sequential)] public struct KEYBDINPUT { public ushort wVk; public ushort wScan; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; }
    [DllImport("user32.dll")] public static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);
    public static void TypeUnicode(string text) {
        foreach (char c in text) {
            INPUT[] down = new INPUT[1]; down[0].type = 1; down[0].ki.wScan = c; down[0].ki.dwFlags = 0x0004;
            INPUT[] up = new INPUT[1]; up[0].type = 1; up[0].ki.wScan = c; up[0].ki.dwFlags = 0x0004 | 0x0002;
            SendInput(1, down, Marshal.SizeOf(typeof(INPUT)));
            SendInput(1, up, Marshal.SizeOf(typeof(INPUT)));
            System.Threading.Thread.Sleep(60);
        }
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
function Convert-El($e) {
    $rx = 0; $ry = 0; $rw = 0; $rh = 0
    try {
        $r = $e.Current.BoundingRectangle
        if ([double]::IsFinite($r.X) -and [math]::Abs($r.X) -lt 10000) { $rx = [int]$r.X }
        if ([double]::IsFinite($r.Y) -and [math]::Abs($r.Y) -lt 10000) { $ry = [int]$r.Y }
        if ([double]::IsFinite($r.Width) -and $r.Width -ge 0 -and $r.Width -lt 10000) { $rw = [int]$r.Width }
        if ([double]::IsFinite($r.Height) -and $r.Height -ge 0 -and $r.Height -lt 10000) { $rh = [int]$r.Height }
    } catch {}
    return [pscustomobject]@{
        Name = $e.Current.Name; Type = $e.Current.ControlType.ProgrammaticName -replace 'ControlType\.',''
        Aid  = $e.Current.AutomationId
        X = $rx; Y = $ry; W = $rw; H = $rh
        El = $e
    }
}
function Get-UiTree {
    $el = [System.Windows.Automation.AutomationElement]::FromHandle($script:Hwnd)
    if ($null -eq $el) { return @() }
    $all = $el.FindAll([System.Windows.Automation.TreeScope]::Descendants,
                       [System.Windows.Automation.Condition]::TrueCondition)
    $items = @()
    foreach ($e in $all) { $items += Convert-El $e }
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
function Scroll-IntoView($Item) {
    try {
        $pat = $Item.El.GetCurrentPattern([System.Windows.Automation.ScrollItemPattern]::Pattern)
        $pat.ScrollIntoView()
        Log "ScrollIntoView: '$($Item.Name)'"
        return $true
    } catch { Log "ScrollIntoView 不可用（'$($Item.Name)'）: $($_.Exception.Message)"; return $false }
}
function Dump-Options([string]$Tag) {
    $items = Get-UiTree
    $opts = $items | Where-Object { $_.Type -in @('ListItem','List','MenuItem') }
    Log "--- 选项类控件 [$Tag]：$($opts.Count) 个 ---"
    foreach ($o in $opts) { Log ("  [{0}] '{1}' @({2},{3}) {4}x{5}" -f $o.Type, $o.Name, $o.X, $o.Y, $o.W, $o.H) }
}
# 语言下拉定位：第 4 轮实测——真正的控件是 [Button] 'System default'（Name=当前值），
# 位于 'Display language' 标签 (481,1587) 右下方 (850,1631)。
# ⚠️ 第 5 轮教训：页面上有两个 'System default' 按钮——(850,549) 那个是主题（Theme）
# 选择器，(850,1631) 才是语言选择器。故必须以标签相对位置（策略B）为准，名字策略
# 只能兜底且必须排除标签上方的同名按钮。
function Find-LanguageSelect($Items) {
    $label = $Items | Where-Object { $_.Type -eq 'Text' -and $_.Name -eq 'Display language' } | Select-Object -First 1
    if ($label) {
        $cand = $Items | Where-Object { $_.Type -eq 'Button' -and $_.X -gt ($label.X + 200) -and $_.Y -ge ($label.Y - 20) -and $_.Y -le ($label.Y + 160) } | Sort-Object Y | Select-Object -First 1
        if ($cand) { Log "策略B（标签相对位置）命中语言下拉: '$($cand.Name)' aid='$($cand.Aid)' @($($cand.X),$($cand.Y))"; return $cand }
        $byNameBelow = $Items | Where-Object { $_.Type -eq 'Button' -and $_.Name -in @('System default','English','English (US)','English (UK)') -and $_.Y -gt $label.Y } | Sort-Object Y | Select-Object -First 1
        if ($byNameBelow) { Log "策略A2（标签下方的当前值按钮）命中语言下拉: '$($byNameBelow.Name)' aid='$($byNameBelow.Aid)'"; return $byNameBelow }
    }
    $byName = $Items | Where-Object { $_.Type -eq 'Button' -and $_.Name -in @('System default','English','English (US)','English (UK)') } | Select-Object -First 1
    if ($byName) { Log "策略A（当前值按钮名，无标签参照）命中: '$($byName.Name)'"; return $byName }
    return $null
}
function Dump-PopoverButtons([string]$Tag, $Anchor) {
    $items = Get-UiTree
    $hits = $items | Where-Object { $_.Name -ne '' -and $_.X -gt 700 -and $_.Y -ge ($Anchor.Y - 5) }
    Log "--- 下拉区域控件 [$Tag]：$($hits.Count) 个（锚点 y=$($Anchor.Y)） ---"
    foreach ($h in $hits) { Log ("  [{0}] '{1}' @({2},{3}) {4}x{5}" -f $h.Type, $h.Name, $h.X, $h.Y, $h.W, $h.H) }
}
# 只认简体中文选项：第 6 轮教训——'中文' 模糊匹配先命中了 '繁體中文'（繁体），
# 误切繁体。故这里按优先级匹配简体字样，并硬排除含 '繁'/'Traditional' 的项。
function Find-SimplifiedOption {
    $patterns = @('简体中文','简体','簡體中文','簡體','Simplified Chinese','zh-Hans')
    $items = Get-UiTree
    foreach ($p in $patterns) {
        $hit = $items | Where-Object { $_.Name -like "*$p*" -and $_.Name -notlike '*繁*' -and $_.Name -notlike '*Traditional*' -and $_.Type -in @('ListItem','MenuItem','Button','Text','Hyperlink','DataItem') } | Select-Object -First 1
        if ($hit) { Log "主窗口命中简体选项候选: [$($hit.Type)] '$($hit.Name)'"; return $hit }
    }
    # 兜底：popover 若挂在同进程的独立顶层窗口，扫桌面同进程窗口
    try {
        $proc = Get-Process -Name 'Actual' -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
        if ($proc) {
            $root = [System.Windows.Automation.AutomationElement]::RootElement
            $wins = $root.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition)
            foreach ($w in $wins) {
                if ($w.Current.ProcessId -ne $proc.Id) { continue }
                if ($w.Current.NativeWindowHandle -eq $script:Hwnd) { continue }
                $all = $w.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)
                foreach ($e in $all) {
                    foreach ($p in $patterns) {
                        if ($e.Current.Name -like "*$p*" -and $e.Current.Name -notlike '*繁*' -and $e.Current.Name -notlike '*Traditional*') {
                            $hit = Convert-El $e
                            Log "同进程弹出窗口命中简体选项候选: [$($hit.Type)] '$($hit.Name)'"
                            return $hit
                        }
                    }
                }
            }
        }
    } catch { Log "桌面兜底搜索异常: $($_.Exception.Message)" }
    return $null
}
function Click-Option($Item) {
    try {
        $pat = $Item.El.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern)
        $pat.Select(); Log "已 Select 选项 '$($Item.Name)'"; return
    } catch {}
    try {
        $pat = $Item.El.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
        $pat.Invoke(); Log "已 Invoke 选项 '$($Item.Name)'"; return
    } catch {}
    [void](Scroll-IntoView $Item)
    Start-Sleep -Seconds 1
    try {
        $r = $Item.El.Current.BoundingRectangle
        if ([double]::IsFinite($r.X) -and [math]::Abs($r.X) -lt 10000) {
            $cx = [int]($r.X + $r.Width / 2); $cy = [int]($r.Y + $r.Height / 2)
            $rect = Get-WindowRect
            if ($cx -ge $rect.Left -and $cx -le $rect.Right -and $cy -ge $rect.Top -and $cy -le $rect.Bottom) {
                [WinGui]::ClickAt($cx, $cy); Log "已坐标点击选项 '$($Item.Name)' @($cx,$cy)"; return
            }
            Log "选项坐标 ($cx,$cy) 在主窗口外，坐标点击跳过"
        }
    } catch {}
    throw "选项 '$($Item.Name)' 的 Select/Invoke/坐标三种点击都失败"
}

try {
    Step '下载并校验自建版安装包' {
        Invoke-WebRequest -Uri $InstallerUrl -OutFile $Installer -TimeoutSec 900 -ErrorAction Stop
        $size = (Get-Item $Installer).Length
        if ($ExpectedSize -gt 0) { Assert ($size -eq $ExpectedSize) "安装包大小不符: $size" }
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

    # ---------- FLOW 1: 点 Start（与既有脚本同口径，已跑通） ----------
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

    # ---------- FLOW 2: 设密码→登录→Start budgeting→主界面（已跑通口径） ----------
    $flow2 = TryStep 2 '新建账本文件（先过服务器密码页，再建文件）' {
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
            $deadline = (Get-Date).AddSeconds(150)
            $inFileLayer = $false
            while ((Get-Date) -lt $deadline -and -not $inFileLayer) {
                Start-Sleep -Seconds 3
                $items = Get-UiTree
                $fileHit = $items | Where-Object { $_.Name -like '*Create new file*' -or $_.Name -like '*Create a file*' -or $_.Name -like '*Get started*' -or $_.Name -like '*Upload file*' -or $_.Name -eq 'Budget' -or $_.Name -eq 'Add account' -or $_.Name -eq 'My Finances' } | Select-Object -First 1
                if ($fileHit) { $inFileLayer = $true; Log "已进入文件层/主界面（标志控件 '$($fileHit.Name)'）"; break }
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
        $inMainUi = $items | Where-Object { $_.Name -eq 'Add account' -or $_.Name -eq 'My Finances' } | Select-Object -First 1
        if ($inMainUi) { Log '已在主界面，跳过建文件填表循环' }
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

    # ---------- FLOW 3: 设置页切换语言为简体中文（本轮核心） ----------
    $flow3 = TryStep 3 '设置页切换语言为简体中文（react-aria 下拉）' {
        $items = Get-UiTree
        $settings = Find-ByName $items @('Settings')
        Assert ($null -ne $settings) '主界面没找到 Settings 入口'
        Click-Item $settings
        Start-Sleep -Seconds 5
        # 先关掉欢迎导览卡，避免它遮挡后续点击区域
        $items = Get-UiTree
        $tourClose = $items | Where-Object { $_.Type -eq 'Button' -and $_.Name -eq 'Close' -and $_.W -le 30 } | Select-Object -First 1
        if ($tourClose) { Click-Item $tourClose; Start-Sleep -Seconds 1; Log '已关掉欢迎导览卡' }
        [void](Dump-Ui '设置页')
        $items = Get-UiTree
        $sel = Find-LanguageSelect $items
        Assert ($null -ne $sel) '没定位到语言下拉按钮（策略B/A 都未命中，见设置页清单）'
        Log "语言下拉按钮: '$($sel.Name)' aid='$($sel.Aid)' @($($sel.X),$($sel.Y)) $($sel.W)x$($sel.H)"
        [void](Scroll-IntoView $sel)
        Start-Sleep -Seconds 2
        $items = Get-UiTree
        $sel = Find-LanguageSelect $items
        Assert ($null -ne $sel) '滚动后语言下拉按钮丢失'
        Log "滚动后语言下拉: '$($sel.Name)' aid='$($sel.Aid)' @($($sel.X),$($sel.Y)) $($sel.W)x$($sel.H)"
        # 打开下拉：滚动入视后坐标点击（第 6 轮已证明能打开，选项是 Button 型控件）。
        # 选项列表是虚拟化的：简体项可能不在首屏渲染里，需在 popover 内滚轮翻找。
        $opt = $null
        $pickedByKeyboard = $false
        $rect = Get-WindowRect
        $cx = $sel.X + [int]($sel.W / 2); $cy = $sel.Y + [int]($sel.H / 2)
        if ($cx -ge $rect.Left -and $cx -le $rect.Right -and $cy -ge $rect.Top -and $cy -le $rect.Bottom) {
            [WinGui]::ClickAt($cx, $cy); Log "已坐标点击打开语言下拉 @($cx,$cy)"
            Start-Sleep -Seconds 3
        } else {
            Log "语言按钮坐标 ($cx,$cy) 在窗口外，改 Invoke 打开"
            try {
                $pat = $sel.El.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
                $pat.Invoke(); Log '已 Invoke 打开语言下拉'
            } catch { Log "Invoke 打开下拉失败: $($_.Exception.Message)" }
            Start-Sleep -Seconds 3
        }
        Dump-PopoverButtons '刚打开' $sel
        Save-Shot 'step3b-popover.png'
        $opt = Find-SimplifiedOption
        # 方向键遍历：listbox 打开停在尾部（繁體中文在末尾），高亮逐项上移时虚拟
        # 窗口会跟随渲染；每按一次重搜全树。第 7 轮实测滚轮对此 popover 无效，弃用。
        for ($t = 0; $t -lt 14 -and -not $opt; $t++) {
            [System.Windows.Forms.SendKeys]::SendWait('{UP}')
            Start-Sleep -Milliseconds 900
            Dump-PopoverButtons "上移第 $($t+1) 次" $sel
            $opt = Find-SimplifiedOption
        }
        # 翻页键兜底：END 回到尾部后逐页上翻
        for ($t = 0; $t -lt 4 -and -not $opt; $t++) {
            [System.Windows.Forms.SendKeys]::SendWait('{PGUP}')
            Start-Sleep -Milliseconds 900
            Dump-PopoverButtons "上翻页第 $($t+1) 次" $sel
            $opt = Find-SimplifiedOption
        }
        # Unicode 首字打字定位兜底：listbox 支持 typeahead，按「简体中文」打字跳转
        if (-not $opt) {
            Log '方向键遍历未命中，改 Unicode 打字定位'
            [WinGui]::TypeUnicode('简体中文')
            Start-Sleep -Seconds 1
            Dump-PopoverButtons '打字定位后' $sel
            $opt = Find-SimplifiedOption
            if (-not $opt) {
                # typeahead 命中项未必进 UIA 树，直接回车选当前高亮，再靠切换后标志验证
                [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
                Start-Sleep -Seconds 2
                $probe = Get-UiTree
                $probeSel = Find-LanguageSelect $probe
                if ($probeSel -and $probeSel.Name -like '*简体*') {
                    Log "打字定位+回车后下拉值已变为 '$($probeSel.Name)'，视为已选中"
                    $opt = $probeSel
                    $pickedByKeyboard = $true
                }
            }
        }
        Assert ($null -ne $opt) '语言下拉里遍历多轮仍没找到简体中文选项（下拉区域清单见日志）'
        Log "简体选项: [$($opt.Type)] '$($opt.Name)' @($($opt.X),$($opt.Y))"
        if (-not $pickedByKeyboard) { Click-Option $opt }
        Start-Sleep -Seconds 6
        [void](Dump-Ui '语言切换后')
        $items = Get-UiTree
        $markers = @('预算','报告','报表','账户','设置','计划','收款人','规则','添加账户','交易')
        $foundMarkers = @()
        foreach ($m in $markers) {
            if ($items | Where-Object { $_.Name -like "*$m*" } | Select-Object -First 1) { $foundMarkers += $m }
        }
        Log "中文界面标志命中: $($foundMarkers -join '、')"
        $tradMarkers = @('預算','帳戶','設定')
        $foundTrad = @()
        foreach ($m in $tradMarkers) {
            if ($items | Where-Object { $_.Name -like "*$m*" } | Select-Object -First 1) { $foundTrad += $m }
        }
        if ($foundTrad.Count -gt 0) { Log "⚠️ 另检出繁体标志: $($foundTrad -join '、')（若简体不足即是误选繁体）" }
        Assert ($foundMarkers.Count -ge 2) "切换后简体中文标志不足（命中 $($foundMarkers.Count) 个），语言可能未生效"
        $script:LanguageSwitched = $true
        # 滚动到语言分节，让设置页截图带上已切换状态
        $items = Get-UiTree
        $langSec = $items | Where-Object { $_.Name -eq '显示语言' -or $_.Name -eq '语言' } | Select-Object -First 1
        if ($langSec) { [void](Scroll-IntoView $langSec); Start-Sleep -Seconds 1 }
    }
    Save-Shot 'step3-settings-zh.png'

    # ---------- FLOW 4: 预算主界面（中文） ----------
    $flow4 = TryStep 4 '预算主界面（中文）截图' {
        # 若 FLOW3 失败时下拉还开着，先 ESC 关掉，避免遮挡导航
        [System.Windows.Forms.SendKeys]::SendWait('{ESC}')
        Start-Sleep -Seconds 1
        $items = Get-UiTree
        $budget = $items | Where-Object { $_.Name -eq '预算' -or $_.Name -eq 'Budget' } | Select-Object -First 1
        Assert ($null -ne $budget) '导航里没找到 预算/Budget'
        Click-Item $budget
        Start-Sleep -Seconds 5
        $items = Get-UiTree
        $close = $items | Where-Object { $_.Type -eq 'Button' -and ($_.Name -eq 'Close' -or $_.Name -eq '关闭') -and $_.W -le 30 } | Select-Object -First 1
        if ($close) { Click-Item $close; Start-Sleep -Seconds 2; Log '已关掉欢迎导览卡' }
    }
    Save-Shot 'step4-budget-zh.png'
    [void](Dump-Ui '中文预算页')

    # ---------- FLOW 5: 回文件页（欢迎页）截中文版 ----------
    $flow5 = TryStep 5 '回文件页截欢迎页（中文）' {
        $viaMenu = $false
        $items = Get-UiTree
        $fileBtn = $items | Where-Object { $_.Type -eq 'Button' -and $_.X -lt 200 -and $_.Y -lt 80 -and $_.Name -ne '' } | Sort-Object Y | Select-Object -First 1
        if ($fileBtn) {
            Log "点击左上文件按钮 '$($fileBtn.Name)'"
            Click-Item $fileBtn
            Start-Sleep -Seconds 2
            [void](Dump-Ui '文件菜单展开')
            $items = Get-UiTree
            $menuHit = $items | Where-Object { $_.Name -like '*Manage files*' -or $_.Name -like '*管理文件*' -or $_.Name -like '*Close file*' -or $_.Name -like '*关闭文件*' } | Select-Object -First 1
            if ($menuHit) { Click-Item $menuHit; Start-Sleep -Seconds 4; $viaMenu = $true; Log "已走文件菜单 '$($menuHit.Name)'" }
        }
        if (-not $viaMenu) {
            Log '文件菜单路线未达，改走重启应用路线'
            Get-Process -Name 'Actual' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
            Start-Sleep -Seconds 3
            Start-Process -FilePath $script:ActualExe
            $script:Hwnd = [IntPtr]::Zero
            $deadline = (Get-Date).AddSeconds(120)
            while ((Get-Date) -lt $deadline -and $script:Hwnd -eq [IntPtr]::Zero) {
                Start-Sleep -Seconds 2
                $proc = Get-Process -Name 'Actual' -ErrorAction SilentlyContinue |
                        Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
                if ($proc) { $script:Hwnd = $proc.MainWindowHandle }
            }
            Assert ($script:Hwnd -ne [IntPtr]::Zero) '重启后主窗口未出现'
            [void][WinGui]::ShowWindowAsync($script:Hwnd, 3)
            [void][WinGui]::SetForegroundWindow($script:Hwnd)
            Start-Sleep -Seconds 8
            [void](Dump-Ui '重启后初始')
        }
        # 状态循环：逐态处理配置页/登录页，直到文件页或主界面
        $deadline = (Get-Date).AddSeconds(180)
        $atFiles = $false; $atMain = $false; $dumpedMid = $false
        $loopStart = Get-Date
        while ((Get-Date) -lt $deadline -and -not $atFiles -and -not $atMain) {
            Start-Sleep -Seconds 3
            $items = Get-UiTree
            $navMain = $items | Where-Object { $_.Name -eq '预算' -or $_.Name -eq 'Budget' } | Select-Object -First 1
            $sb = $items | Where-Object { $_.Type -eq 'Button' -and $_.Name -eq 'Start budgeting' } | Select-Object -First 1
            $cnf = $items | Where-Object { $_.Name -like '*Create new file*' -or $_.Name -like '*新建*文件*' } | Select-Object -First 1
            $entryProbe = $items | Where-Object { $_.Name -eq 'My Finances' -and $_.X -gt 300 } | Select-Object -First 1
            if (($sb -or $cnf -or $entryProbe) -and -not $navMain) { $atFiles = $true; Log '已到文件页（欢迎页）'; break }
            if ($navMain) { $atMain = $true; Log '已直接回到主界面（未经过文件页）'; break }
            $startBtn = $items | Where-Object { $_.Type -eq 'Button' -and ($_.Name -eq 'Start' -or $_.Name -eq '开始') } | Select-Object -First 1
            if ($startBtn) { Log '见配置页 Start，点击'; Click-Item $startBtn; Start-Sleep -Seconds 6; continue }
            $signInBtn = $items | Where-Object { $_.Type -eq 'Button' -and ($_.Name -eq 'Sign in' -or $_.Name -eq '登录') } | Select-Object -First 1
            $signInPw  = $items | Where-Object { $_.Type -eq 'Edit' -and ($_.Name -eq 'Password' -or $_.Name -eq '密码') } | Select-Object -First 1
            if ($signInBtn -and $signInPw) {
                Log '见登录页，填密码登录'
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
                continue
            }
            if (-not $dumpedMid -and ((Get-Date) - $loopStart).TotalSeconds -gt 45) {
                [void](Dump-Ui '状态循环中（45s 未定态）')
                $dumpedMid = $true
            }
        }
        Assert ($atFiles -or $atMain) '状态循环超时，未到文件页也没回主界面'
        $script:AtFilesPage = $atFiles
        [void](Dump-Ui '文件页或主界面定态')
    }
    if ($script:AtFilesPage) { Save-Shot 'step5-welcome-zh.png' }

    # ---------- FLOW 6: 从文件页重开账本回主界面 ----------
    $flow6 = TryStep 6 '从文件页重开账本回主界面' {
        if (-not $script:AtFilesPage) { Log '未停在文件页，跳过'; return }
        $items = Get-UiTree
        $entry = $items | Where-Object { $_.Name -eq 'My Finances' -and $_.X -gt 300 } | Select-Object -First 1
        if (-not $entry) { $entry = $items | Where-Object { $_.Name -like '*My Finances*' -and $_.X -gt 300 } | Select-Object -First 1 }
        Assert ($null -ne $entry) '文件页没找到 My Finances 条目'
        Click-Item $entry
        $found = Wait-ForNames @('预算','Budget','添加账户','Add account') 60 '重开后的主界面'
        Assert ($null -ne $found) '重开账本后未见主界面标志'
    }
    Save-Shot 'step6-main-again.png'

    Log ("=== 中文切换补验汇总：到达 FLOW {0} / 6，语言已切中文 = {1} ===" -f $script:Reached, $script:LanguageSwitched)
    if ($script:LanguageSwitched) { $exitCode = 0 } else { $exitCode = 1 }
} catch {
    Log ("=== 补验在硬步骤失败 ❌ 第 {0} 步附近: {1}" -f $script:StepNo, $_.Exception.Message)
    $exitCode = 1
} finally {
    Get-Process -Name 'Actual' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Log '已清理 Actual 进程（runner 随后销毁）'
}
exit $exitCode
