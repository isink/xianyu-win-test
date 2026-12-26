# ExpenseOwl Windows 真机冒烟测试（GitHub Actions windows-latest）
#
# 目的：在真 Windows 上验证自编译 expenseowl-win64.exe 能启动，并走完核心 HTTP 流程：
#   取 setup_token → 建管理员 → 建普通用户+个人账本 → 临时密码登录并改密
#   → 记一笔中文支出 → 查汇总断言金额 → 导出 CSV 断言内容
# API 路由与字段均按 ExpenseOwl v5.2.1 源码与 2026-12-25 本机实测口径编写
# （见 products/workbench-expenseowl/制作记录.md §9）。
#
# 每一步都有明确断言并写日志；失败时日志里会停在出问题那一步，
# 服务端日志一并打包进 artifacts，方便定位。
# 本脚本只使用仓库内的被测 exe，不接触任何账号、密钥、交付包。

[CmdletBinding()]
param(
    [string]$ExePath       = (Join-Path $PSScriptRoot '..\files\expenseowl-win64.exe'),
    # 自编译 exe 的预期 SHA256（与制作记录 §10 一致）。重新编译 exe 后必须同步更新这里，
    # 否则冒烟会在第 0 步因哈希不符失败——这是故意的，防止推错文件上仓。
    [string]$ExpectedSha256 = '405f3449644c56a27fa0d13b103a08d9e477f503370c155126e093d24c21d736',
    [string]$ArtifactDir   = (Join-Path $PSScriptRoot '..\artifacts\expenseowl'),
    [int]$Port             = 8080
)

$ErrorActionPreference = 'Stop'
$Base = "http://127.0.0.1:$Port"

# 测试专用账号（仅存在于 runner 一次性临时目录，跑完即销毁，不是任何真实账号）
$AdminUser = 'smokeadmin'
$AdminPass = 'SmokeTest#2026Admin'
$PlainUser = 'smokeuser'
$PlainPass = 'SmokeTest#2026User'

$WorkDir   = Join-Path ([System.IO.Path]::GetTempPath()) ("expenseowl-smoke-" + [guid]::NewGuid().ToString('N'))
$ConfigDir = Join-Path $WorkDir 'config'
$DataDir   = Join-Path $WorkDir 'data'
$ServerOut = Join-Path $WorkDir 'server-out.log'
$ServerErr = Join-Path $WorkDir 'server-err.log'
New-Item -ItemType Directory -Force -Path $ConfigDir, $DataDir, $ArtifactDir | Out-Null
$ResultLog = Join-Path $ArtifactDir 'smoke-results.log'

$script:StepNo = 0
$script:Proc   = $null

function Log([string]$Msg) {
    $line = "[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $Msg
    Write-Host $line
    Add-Content -Path $ResultLog -Value $line -Encoding UTF8
}

function Step([string]$Name, [scriptblock]$Body, [switch]$Soft) {
    $script:StepNo++
    Log ("=== STEP {0}: {1} ===" -f $script:StepNo, $Name)
    try {
        & $Body
        Log ("--- STEP {0} OK ---" -f $script:StepNo)
    } catch {
        Log ("!!! STEP {0} FAILED: {1}" -f $script:StepNo, $_.Exception.Message)
        if ($Soft) { Log '（软失败，已记录，继续后续步骤）'; return }
        throw
    }
}

function Assert([bool]$Cond, [string]$Msg) {
    if (-not $Cond) { throw "断言失败: $Msg" }
}

# 会话管理：手工维护 Cookie 罐（解析每次响应的 Set-Cookie，自己拼 Cookie 头发送）。
# 原因：PowerShell 的 WebRequestSession 容器对带 Secure 属性的 cookie 在 http 下不回送，
# 第 2 轮冒烟实测 setup 后调 /api/admin/users 返回 401。手工拼头不受该限制。
# 流程是串行的（管理员只在建用户前用，之后全程是普通用户会话），单罐即可。
$script:Cookies = @{}

function Update-Cookies($Headers) {
    $setCookies = $null
    try { $setCookies = $Headers['Set-Cookie'] } catch { }
    if (-not $setCookies) { return }
    foreach ($sc in @($setCookies)) {
        $pair = ($sc -split ';')[0]
        $idx = $pair.IndexOf('=')
        if ($idx -gt 0) {
            $name = $pair.Substring(0, $idx).Trim()
            $val  = $pair.Substring($idx + 1).Trim()
            if ($val) { $script:Cookies[$name] = $val } else { $script:Cookies.Remove($name) }
        }
    }
}

function Get-CookieHeader {
    if ($script:Cookies.Count -eq 0) { return '' }
    return (($script:Cookies.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join '; ')
}

# 统一 JSON API 调用：请求体按 UTF-8 字节发送，保证中文名目/分类不乱码。
# -Session 参数仅为兼容既有调用点而保留，会话统一走上面的手工 Cookie 罐。
function Invoke-Api {
    param(
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$Path,
        [object]$Body,
        [object]$Session,
        [int]$TimeoutSec = 30
    )
    $params = @{
        Method             = $Method
        Uri                = "$Base$Path"
        TimeoutSec         = $TimeoutSec
        ErrorAction        = 'Stop'
        SkipHttpErrorCheck = $true
    }
    $cookie = Get-CookieHeader
    if ($cookie) { $params.Headers = @{ Cookie = $cookie } }
    if ($null -ne $Body) {
        $json = $Body | ConvertTo-Json -Compress -Depth 5
        $params.Body        = [System.Text.Encoding]::UTF8.GetBytes($json)
        $params.ContentType = 'application/json; charset=utf-8'
    }
    $resp = Invoke-WebRequest @params
    Update-Cookies $resp.Headers
    if ($resp.StatusCode -ge 400) {
        throw "HTTP $($resp.StatusCode) on $Method $Path : $($resp.Content)"
    }
    if ($resp.Content) { return ($resp.Content | ConvertFrom-Json) }
    return $null
}

try {
    Step '校验被测 exe 存在且 SHA256 与制作记录一致' {
        Assert (Test-Path $ExePath) "找不到被测 exe: $ExePath"
        $hash = (Get-FileHash -Path $ExePath -Algorithm SHA256).Hash.ToLower()
        Log "exe SHA256 = $hash"
        Assert ($hash -eq $ExpectedSha256.ToLower()) "exe 哈希与预期不符（预期 $ExpectedSha256）。若刚重新编译过 exe，请同步更新脚本里的 ExpectedSha256。"
    }

    Step '启动 expenseowl-win64.exe 并等 /api/health 就绪（超时 60s）' {
        $args = @('-config', $ConfigDir, '-data', $DataDir, '-listen', "127.0.0.1:$Port")
        $script:Proc = Start-Process -FilePath $ExePath -ArgumentList $args `
            -RedirectStandardOutput $ServerOut -RedirectStandardError $ServerErr `
            -PassThru -WindowStyle Hidden
        Log "进程 PID = $($script:Proc.Id)，参数: $($args -join ' ')"
        $deadline = (Get-Date).AddSeconds(60)
        $ready = $false
        while ((Get-Date) -lt $deadline) {
            if ($script:Proc.HasExited) { throw "服务进程提前退出，退出码 $($script:Proc.ExitCode)，看 server-err.log" }
            try {
                $h = Invoke-RestMethod -Uri "$Base/api/health" -TimeoutSec 3 -ErrorAction Stop
                $ready = $true; break
            } catch { Start-Sleep -Milliseconds 700 }
        }
        Assert $ready '60 秒内 /api/health 未就绪'
        Log 'health 就绪'
    }

    $script:SetupToken = $null
    Step '从服务日志提取一次性 setup_token' {
        # Go slog 默认写 stderr，token 形如 "setup_token":"xxxx"（JSON）或 setup_token=xxxx；stdout 也一并搜
        $deadline = (Get-Date).AddSeconds(20)
        while ((Get-Date) -lt $deadline -and -not $script:SetupToken) {
            foreach ($f in @($ServerErr, $ServerOut)) {
                if (Test-Path $f) {
                    $m = Select-String -Path $f -Pattern 'setup_token"?\s*[:=]\s*"?([A-Za-z0-9_\-\.]+)' | Select-Object -First 1
                    if ($m) { $script:SetupToken = $m.Matches[0].Groups[1].Value; break }
                }
            }
            if (-not $script:SetupToken) { Start-Sleep -Milliseconds 500 }
        }
        Assert ($null -ne $script:SetupToken -and $script:SetupToken.Length -gt 0) '日志里没找到 setup_token（看 server-err.log）'
        Log 'setup_token 已提取（值不写进结果日志）'
    }

    $script:AdminSession = $null
    Step '建管理员 POST /api/auth/setup 并登录确认会话' {
        $resp = Invoke-Api -Method Post -Path '/api/auth/setup' -Body @{
            token = $script:SetupToken; username = $AdminUser; password = $AdminPass
        }
        Assert ($resp.username -eq $AdminUser) "setup 返回用户名不符: $($resp.username)"
        Log "管理员已建: $($resp.username)，admin=$($resp.admin)；setup 后 Cookie 罐: $(($script:Cookies.Keys) -join ',')"
        # 不假设 setup 自动登录：显式走一次登录，再用 /api/auth/me 断言会话真的有效
        $null = Invoke-Api -Method Post -Path '/api/auth/login' -Body @{
            username = $AdminUser; password = $AdminPass
        }
        $me = Invoke-Api -Method Get -Path '/api/auth/me'
        Assert ($me.username -eq $AdminUser) "管理员 /api/auth/me 用户名不符: $($me.username)"
        Log '管理员会话有效，/api/auth/me 通过'
    }

    $script:TempPw = $null; $script:SpaceId = $null
    Step '管理员建普通用户+个人账本 POST /api/admin/users' {
        $resp = Invoke-Api -Method Post -Path '/api/admin/users' -Session $script:AdminSession -Body @{
            username = $PlainUser; spaceMode = 'personal'; spaceName = '冒烟测试账本'
        }
        $script:TempPw  = $resp.temporaryPassword
        $script:SpaceId = $resp.user.id   # 个人账本 ID 与用户 ID 相同（源码口径）
        Assert (-not [string]::IsNullOrEmpty($script:TempPw)) '响应里没有 temporaryPassword'
        Assert (-not [string]::IsNullOrEmpty([string]$script:SpaceId)) '响应里没有 user.id'
        Log "普通用户已建，账本 ID = $($script:SpaceId)（临时密码不写进结果日志）"
    }

    $script:UserSession = $null
    Step '普通用户临时密码登录并改密（login → next=password → login/password）' {
        $script:UserSession = New-Object Microsoft.PowerShell.Commands.WebRequestSession
        $r1 = Invoke-Api -Method Post -Path '/api/auth/login' -Session $script:UserSession -Body @{
            username = $PlainUser; password = $script:TempPw
        }
        Assert ($r1.next -eq 'password') "首次登录 next 应为 password，实际: $($r1.next)"
        $r2 = Invoke-Api -Method Post -Path '/api/auth/login/password' -Session $script:UserSession -Body @{
            password = $PlainPass
        }
        Log "改密完成，next = $($r2.next)"
        $me = Invoke-Api -Method Get -Path '/api/auth/me' -Session $script:UserSession
        Assert ($me.username -eq $PlainUser) "/api/auth/me 用户名不符: $($me.username)"
        Log '会话有效，/api/auth/me 通过'
    }

    Step '账本默认货币设为 CNY PATCH /api/spaces/{id}/config' {
        $null = Invoke-Api -Method Patch -Path "/api/spaces/$($script:SpaceId)/config" -Session $script:UserSession -Body @{
            defaultCurrency = 'CNY'
        }
        Log 'defaultCurrency = CNY'
    } -Soft

    $txName = '打车去客户公司'; $txAmount = 36.5
    Step '记一笔中文支出 POST /api/spaces/{id}/transactions' {
        $tx = Invoke-Api -Method Post -Path "/api/spaces/$($script:SpaceId)/transactions" -Session $script:UserSession -Body @{
            type     = 'expense'
            amount   = $txAmount
            currency = 'CNY'
            name     = $txName
            category = '交通'
            notes    = 'GitHub Actions Windows 真机冒烟测试'
            date     = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        }
        Assert (-not [string]::IsNullOrEmpty([string]$tx.id)) '新建交易没有返回 id'
        Assert ([math]::Abs([double]$tx.amount - $txAmount) -lt 0.001) "交易金额不符: $($tx.amount)"
        Assert ($tx.name -eq $txName) "交易中文名目落库不符: $($tx.name)"
        Log "交易已建 id=$($tx.id)，名目/分类中文落库正常"
    }

    Step '查汇总断言总支出 GET /api/spaces/{id}/transactions' {
        $list = Invoke-Api -Method Get -Path "/api/spaces/$($script:SpaceId)/transactions" -Session $script:UserSession
        Log ("汇总: totalExpense={0} netBalance={1}" -f $list.totalExpense, $list.netBalance)
        Assert ([math]::Abs([double]$list.totalExpense - $txAmount) -lt 0.001) "totalExpense 应为 $txAmount，实际 $($list.totalExpense)"
    }

    Step '导出 CSV 并断言内容 GET /api/spaces/{id}/export/csv' {
        $csvPath = Join-Path $ArtifactDir 'transactions.csv'
        Invoke-WebRequest -Uri "$Base/api/spaces/$($script:SpaceId)/export/csv" -Headers @{ Cookie = (Get-CookieHeader) } `
            -OutFile $csvPath -TimeoutSec 30 -ErrorAction Stop
        $csv = Get-Content -Path $csvPath -Raw -Encoding UTF8
        Assert ($csv -match [regex]::Escape($txName)) 'CSV 里找不到中文名目'
        Assert ($csv -match '36\.5') 'CSV 里找不到金额 36.5'
        Log 'CSV 导出内容断言通过'
    }

    Log '=== 全部冒烟步骤通过 ✅ ==='
    $exitCode = 0
} catch {
    Log ("=== 冒烟失败 ❌ 卡在第 {0} 步附近: {1}" -f $script:StepNo, $_.Exception.Message)
    $exitCode = 1
} finally {
    if ($script:Proc -and -not $script:Proc.HasExited) {
        Stop-Process -Id $script:Proc.Id -Force -ErrorAction SilentlyContinue
        Log '服务进程已停止'
    }
    foreach ($f in @($ServerOut, $ServerErr)) {
        if (Test-Path $f) { Copy-Item $f -Destination $ArtifactDir -Force }
    }
    Log "工件目录: $ArtifactDir"
}
exit $exitCode
