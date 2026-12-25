# ExpenseOwl 商品图自截（GitHub Actions windows-latest）
#
# 目的：给闲鱼上架物料补「本店实例自截图」——在真 Windows 上启动仓库内的
# expenseowl-win64.exe，灌入一批像样的中文生活数据（多分类支出、工资收入、
# 每月房租周期账单、1 张购物小票附件），再用系统 Edge 无头打开 Web UI 逐页
# 截 5 张商品图（登录/支出列表/记一笔表单/总览汇总/导出页）。
# 数据全部为虚构生活场景，不含任何真实个人信息；账号仅存在于 runner 临时目录。
# API 口径按 ExpenseOwl v5.2.1 源码与本机实测（制作记录 §9）编写。

[CmdletBinding()]
param(
    [string]$ExePath        = (Join-Path $PSScriptRoot '..\files\expenseowl-win64.exe'),
    [string]$ExpectedSha256 = 'f062e54f938621e34b3ef3205c9bcb612d1532831a5d57f9321c591890e610d6',
    [string]$ReceiptPath    = (Join-Path $PSScriptRoot '..\files\receipt.png'),
    [string]$ShotsJs        = (Join-Path $PSScriptRoot 'expenseowl-shots.js'),
    [string]$ArtifactDir    = (Join-Path $PSScriptRoot '..\artifacts\screenshots'),
    [int]$Port              = 8080
)

$ErrorActionPreference = 'Stop'
$Base = "http://127.0.0.1:$Port"

# 截图专用账号（仅 runner 临时环境）：用户名用正常拼音，账本名用正常中文，
# 截图里露出来也不带测试味。
$AdminUser = 'guanli'
$AdminPass = 'Shots#2026Admin'
$PlainUser = 'xiaoyu'
$PlainPass = 'Shots#2026User'
$SpaceName = '家庭日常账本'

$WorkDir   = Join-Path ([System.IO.Path]::GetTempPath()) ("expenseowl-shots-" + [guid]::NewGuid().ToString('N'))
$ConfigDir = Join-Path $WorkDir 'config'
$DataDir   = Join-Path $WorkDir 'data'
$ServerOut = Join-Path $WorkDir 'server-out.log'
$ServerErr = Join-Path $WorkDir 'server-err.log'
New-Item -ItemType Directory -Force -Path $ConfigDir, $DataDir, $ArtifactDir | Out-Null
$ResultLog = Join-Path $ArtifactDir 'screenshots-results.log'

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

# 会话管理：手工 Cookie 罐（同 smoke 脚本口径，绕开 WebRequestSession 丢 Secure cookie 的问题）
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

function Invoke-Api {
    param(
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$Path,
        [object]$Body,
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

$script:SpaceId = $null

function Add-Tx {
    param(
        [string]$Name, [string]$Category, [double]$Amount,
        [string]$Type = 'expense', [int]$DaysAgo = 0,
        [string]$Notes = '', [int]$Hour = 12
    )
    $now = [DateTime]::UtcNow
    $maxBack = $now.Day - 1
    $eff = [Math]::Min($DaysAgo, $maxBack)
    $date = $now.Date.AddDays(-$eff).AddHours($Hour).ToString('yyyy-MM-ddTHH:mm:ssZ')
    $tx = Invoke-Api -Method Post -Path "/api/spaces/$($script:SpaceId)/transactions" -Body @{
        type = $Type; amount = $Amount; currency = 'CNY'
        name = $Name; category = $Category; notes = $Notes; date = $date
    }
    Assert (-not [string]::IsNullOrEmpty([string]$tx.id)) "记账失败: $Name"
    Log "已记: $Name $Amount ($Category, $date)"
    return $tx
}

try {
    Step '校验被测 exe 与小票图存在，exe 哈希对版' {
        Assert (Test-Path $ExePath) "找不到被测 exe: $ExePath"
        Assert (Test-Path $ReceiptPath) "找不到小票图: $ReceiptPath"
        $hash = (Get-FileHash -Path $ExePath -Algorithm SHA256).Hash.ToLower()
        Assert ($hash -eq $ExpectedSha256.ToLower()) "exe 哈希与预期不符（预期 $ExpectedSha256）"
        Log "exe SHA256 = $hash"
    }

    Step '启动服务并等 /api/health 就绪' {
        $args = @('-config', $ConfigDir, '-data', $DataDir, '-listen', "127.0.0.1:$Port")
        $script:Proc = Start-Process -FilePath $ExePath -ArgumentList $args `
            -RedirectStandardOutput $ServerOut -RedirectStandardError $ServerErr `
            -PassThru -WindowStyle Hidden
        $deadline = (Get-Date).AddSeconds(60)
        $ready = $false
        while ((Get-Date) -lt $deadline) {
            if ($script:Proc.HasExited) { throw "服务进程提前退出，退出码 $($script:Proc.ExitCode)" }
            try {
                $null = Invoke-RestMethod -Uri "$Base/api/health" -TimeoutSec 3 -ErrorAction Stop
                $ready = $true; break
            } catch { Start-Sleep -Milliseconds 700 }
        }
        Assert $ready '60 秒内 /api/health 未就绪'
        Log 'health 就绪'
    }

    $script:SetupToken = $null
    Step '提取 setup_token 并建管理员' {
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
        Assert (-not [string]::IsNullOrEmpty($script:SetupToken)) '日志里没找到 setup_token'
        $resp = Invoke-Api -Method Post -Path '/api/auth/setup' -Body @{
            token = $script:SetupToken; username = $AdminUser; password = $AdminPass
        }
        Assert ($resp.username -eq $AdminUser) "setup 返回用户名不符: $($resp.username)"
        $null = Invoke-Api -Method Post -Path '/api/auth/login' -Body @{
            username = $AdminUser; password = $AdminPass
        }
        Log '管理员已建并登录'
    }

    $script:TempPw = $null
    Step "建普通用户 $PlainUser + 个人账本「$SpaceName」，改密并设 CNY" {
        $resp = Invoke-Api -Method Post -Path '/api/admin/users' -Body @{
            username = $PlainUser; spaceMode = 'personal'; spaceName = $SpaceName
        }
        $script:TempPw  = $resp.temporaryPassword
        $script:SpaceId = $resp.user.id
        Assert (-not [string]::IsNullOrEmpty($script:TempPw)) '响应里没有 temporaryPassword'
        Assert (-not [string]::IsNullOrEmpty([string]$script:SpaceId)) '响应里没有 user.id'
        $r1 = Invoke-Api -Method Post -Path '/api/auth/login' -Body @{
            username = $PlainUser; password = $script:TempPw
        }
        Assert ($r1.next -eq 'password') "首次登录 next 应为 password，实际: $($r1.next)"
        $null = Invoke-Api -Method Post -Path '/api/auth/login/password' -Body @{ password = $PlainPass }
        $me = Invoke-Api -Method Get -Path '/api/auth/me'
        Assert ($me.username -eq $PlainUser) "/api/auth/me 用户名不符: $($me.username)"
        $null = Invoke-Api -Method Patch -Path "/api/spaces/$($script:SpaceId)/config" -Body @{
            defaultCurrency = 'CNY'
        }
        Log "用户与账本就绪，spaceId = $($script:SpaceId)"
    }

    $script:ReceiptTxId = $null
    Step '灌中文种子数据（11 笔支出 + 2 笔收入，跨 8 个分类）' {
        $null = Add-Tx -Name '工资到账'     -Category '工资' -Amount 8500.00 -Type 'income' -DaysAgo 24 -Hour 10 -Notes '12月工资'
        $null = Add-Tx -Name '请朋友吃火锅' -Category '餐饮' -Amount 186.00 -DaysAgo 2 -Hour 19 -Notes '周末聚餐'
        $null = Add-Tx -Name '超市买菜做饭' -Category '餐饮' -Amount 64.30 -DaysAgo 0 -Hour 18 -Notes '鸡蛋、青菜、排骨'
        $null = Add-Tx -Name '打车去客户公司' -Category '交通' -Amount 36.50 -DaysAgo 1 -Hour 9 -Notes ''
        $null = Add-Tx -Name '地铁卡充值'   -Category '交通' -Amount 100.00 -DaysAgo 6 -Hour 8 -Notes ''
        $null = Add-Tx -Name '交电费'       -Category '居家' -Amount 152.40 -DaysAgo 4 -Hour 21 -Notes '12月电费'
        $rtx  = Add-Tx -Name '超市买日用品' -Category '购物' -Amount 89.60 -DaysAgo 3 -Hour 20 -Notes '洗衣液、抽纸、洗洁精'
        $script:ReceiptTxId = $rtx.id
        $null = Add-Tx -Name '交话费'       -Category '通讯' -Amount 50.00 -DaysAgo 8 -Hour 13 -Notes ''
        $null = Add-Tx -Name '电影票两张'   -Category '娱乐' -Amount 78.00 -DaysAgo 5 -Hour 20 -Notes '周末晚场'
        $null = Add-Tx -Name '药店买感冒药' -Category '医疗' -Amount 56.80 -DaysAgo 7 -Hour 17 -Notes ''
        $null = Add-Tx -Name '买咖啡豆'     -Category '餐饮' -Amount 79.00 -DaysAgo 9 -Hour 11 -Notes '手冲豆 250g'
        $null = Add-Tx -Name '报销到账'     -Category '其他收入' -Amount 320.00 -Type 'income' -DaysAgo 3 -Hour 15 -Notes '出差打车报销'
        Log '种子交易已灌入'
    }

    Step '建每月房租周期账单并生成本月一笔' {
        $first = [DateTime]::UtcNow.ToString('yyyy-MM-01')
        $rule = Invoke-Api -Method Post -Path "/api/spaces/$($script:SpaceId)/recurring" -Body @{
            name = '房租'; type = 'expense'; amount = 2000.00; currency = 'CNY'
            category = '居家'; notes = '每月房租'; startDate = $first
            interval = 'monthly'; active = $true; tags = @()
        }
        Assert (-not [string]::IsNullOrEmpty([string]$rule.id)) '周期账单没返回 id'
        $null = Invoke-Api -Method Post -Path "/api/spaces/$($script:SpaceId)/recurring/materialize"
        $list = Invoke-Api -Method Get -Path "/api/spaces/$($script:SpaceId)/transactions"
        $rent = @($list.transactions | Where-Object { $_.name -eq '房租' })
        Assert ($rent.Count -ge 1) 'materialize 后列表里没有房租'
        Log "房租已生成，当前总支出 = $($list.totalExpense)，总收入 = $($list.totalIncome)"
    }

    Step '给「超市买日用品」挂购物小票附件' {
        Add-Type -AssemblyName System.Net.Http
        $client = New-Object System.Net.Http.HttpClient
        $client.DefaultRequestHeaders.Add('Cookie', (Get-CookieHeader))
        $mp = New-Object System.Net.Http.MultipartFormDataContent
        $bytes = [System.IO.File]::ReadAllBytes($ReceiptPath)
        $content = New-Object System.Net.Http.ByteArrayContent -ArgumentList (,$bytes)
        $content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse('image/png')
        $mp.Add($content, 'file', '购物小票.png')
        $resp = $client.PostAsync("$Base/api/spaces/$($script:SpaceId)/transactions/$($script:ReceiptTxId)/attachments", $mp).Result
        Assert ($resp.IsSuccessStatusCode) "附件上传失败: HTTP $($resp.StatusCode) $($resp.Content.ReadAsStringAsync().Result)"
        Log '小票附件已挂'
    }

    Step '装 puppeteer-core 并用 Edge 逐页截图（5 张）' {
        $driverDir = Join-Path $WorkDir 'driver'
        New-Item -ItemType Directory -Force -Path $driverDir | Out-Null
        Copy-Item $ShotsJs -Destination $driverDir -Force
        Push-Location $driverDir
        try {
            & npm install --no-fund --no-audit --loglevel=error puppeteer-core@23.11.1 | Out-Host
            Assert ($LASTEXITCODE -eq 0) "npm install puppeteer-core 失败，退出码 $LASTEXITCODE"
            & node (Join-Path $driverDir 'expenseowl-shots.js') $Base $PlainUser $PlainPass $ArtifactDir | Out-Host
            Assert ($LASTEXITCODE -eq 0) "截图脚本退出码 $LASTEXITCODE（看 error-state.png 与日志）"
        } finally {
            Pop-Location
        }
        $pngs = Get-ChildItem -Path $ArtifactDir -Filter '0*.png'
        Assert ($pngs.Count -ge 5) "截图张数不足: $($pngs.Count)"
        Log ("截图产出: " + (($pngs | ForEach-Object { "$($_.Name)($([math]::Round($_.Length/1KB))KB)" }) -join ', '))
    }

    Log '=== 截图流水线全部通过 ✅ ==='
    $exitCode = 0
} catch {
    Log ("=== 截图流水线失败 ❌ 卡在第 {0} 步附近: {1}" -f $script:StepNo, $_.Exception.Message)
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
