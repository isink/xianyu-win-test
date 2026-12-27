# 报价单工作台 商品图自截（GitHub Actions windows-latest）
#
# 前置：同一 workflow 的 build job 已把应用目录（含 php 运行时与 public/build）
# 下载到 artifacts-in\si-app\。
# 流程：用随包 php.exe 起服务（临时数据目录）→ CLI 预装管理员 → HTTP 登录走
# 引导（建演示公司+客户+首张账单）→ dummy-data 灌演示数据 →
# puppeteer + Edge 无头登录逐页截 5 张。
# 演示数据全部虚构/本地，仅本截图环境使用，不随交付包出货。

[CmdletBinding()]
param(
    [string]$AppDir      = (Join-Path $PSScriptRoot '..\artifacts-in\si-app'),
    [string]$ShotsJs     = (Join-Path $PSScriptRoot '..\si-build\shots.js'),
    [string]$ArtifactDir = (Join-Path $PSScriptRoot '..\artifacts\si-screenshots'),
    [int]$Port           = 8890
)

$ErrorActionPreference = 'Stop'
$Base = "http://127.0.0.1:$Port"
New-Item -ItemType Directory -Force -Path $ArtifactDir | Out-Null
$ResultLog = Join-Path $ArtifactDir 'si-shots-results.log'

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
function Get-FormToken([string]$Html, [string]$FormName) {
    $m = [regex]::Match($Html, ('name="' + [regex]::Escape($FormName) + '\[_token\]"[^>]*value="([^"]*)"'))
    if (-not $m.Success) { $m = [regex]::Match($Html, ('value="([^"]*)"[^>]*name="' + [regex]::Escape($FormName) + '\[_token\]"')) }
    Assert ($m.Success) "页面里找不到 $FormName 的 _token"
    return $m.Groups[1].Value
}

$WorkDir = Join-Path ([System.IO.Path]::GetTempPath()) ("si-shots-" + [guid]::NewGuid().ToString('N'))
$ConfigDir = Join-Path $WorkDir 'config'
New-Item -ItemType Directory -Force -Path $ConfigDir | Out-Null
$PhpExe = Join-Path $AppDir 'php\php.exe'
$SvcLog = Join-Path $ArtifactDir 'service.log'
$script:SvcProc = $null
$script:Pw = 'Test1234' + [char]33

function Get-PhpArgs {
    $exts = 'php_curl.dll','php_gd.dll','php_intl.dll','php_mbstring.dll','php_openssl.dll','php_pdo_sqlite.dll','php_sqlite3.dll','php_soap.dll','php_sockets.dll','php_xsl.dll','php_zip.dll','php_exif.dll','php_fileinfo.dll','php_sodium.dll'
    $a = @('-n', '-d', 'extension_dir=php\ext', '-d', 'opcache.enable_cli=1')
    foreach ($e in $exts) { $a += @('-d', "extension=$e") }
    return $a
}

try {
    Step '校验应用文件' {
        Assert (Test-Path $PhpExe) "找不到随包 php.exe: $PhpExe"
        Assert (Test-Path (Join-Path $AppDir 'public\index.php')) '缺 public\index.php'
        Assert (Test-Path (Join-Path $AppDir 'bin\console')) '缺 bin\console'
        Assert (Test-Path (Join-Path $AppDir 'router.php')) '缺 router.php'
        Log "应用目录: $AppDir"
    }

    Step '设置环境并启动服务（临时数据目录）' {
        $env:SOLIDINVOICE_ENV = 'prod'
        $env:SOLIDINVOICE_DEBUG = '0'
        $env:SOLIDINVOICE_LOCALE = 'zh_CN'
        $env:SOLIDINVOICE_CONFIG_DIR = $ConfigDir
        $env:SOLIDINVOICE_ENABLE_TELEMETRY = '0'
        $env:SOLIDINVOICE_AFFILIATE_PROGRAM_ENABLED = '0'
        $args = Get-PhpArgs
        $args += @('-S', "127.0.0.1:$Port", '-t', 'public', 'router.php')
        $script:SvcProc = Start-Process -FilePath $PhpExe -ArgumentList $args -WorkingDirectory $AppDir -PassThru -WindowStyle Hidden `
            -RedirectStandardOutput $SvcLog -RedirectStandardError (Join-Path $ArtifactDir 'service-err.log')
        $deadline = (Get-Date).AddSeconds(240)
        $up = $false
        while ((Get-Date) -lt $deadline -and -not $up) {
            Start-Sleep -Seconds 3
            try {
                $resp = Invoke-WebRequest -Uri "$Base/" -MaximumRedirection 0 -TimeoutSec 10 -ErrorAction Stop
                $up = $true
            } catch {
                if ($_.Exception.Response) { $up = $true }
            }
        }
        Assert ($up) '服务未在 240 秒内响应'
        Log "服务已响应: $Base"
    }

    Step 'CLI 预装管理员' {
        $args = Get-PhpArgs
        $dbPath = Join-Path $ConfigDir 'db\solidinvoice.db'
        $args += @('bin\console', 'solidinvoice:install', '--database-driver=pdo_sqlite',
                   "--database-name=$($dbPath -replace '\\', '/')",
                   '--admin-email=admin@test.local', "--admin-password=$($script:Pw)", '--locale=zh_CN',
                   "--application-url=$Base", '--disable-telemetry', '--no-interaction')
        Push-Location $AppDir
        try { $out = & $PhpExe @args 2>&1 | Out-String } finally { Pop-Location }
        $out | Out-Host
        Assert ($LASTEXITCODE -eq 0) "CLI 预装失败，退出码 $LASTEXITCODE"
        Assert (Test-Path (Join-Path $ConfigDir 'db\solidinvoice.db')) '数据库未生成'
        Log '预装完成'
    }

    Step 'HTTP 登录 + 引导建演示公司/客户/首张账单' {
        $headers = @{ Referer = "$Base/login"; Origin = $Base }
        $login = Invoke-WebRequest -Uri "$Base/login" -SessionVariable sess -TimeoutSec 60
        Assert ($login.StatusCode -eq 200) '登录页不可达'
        $script:Sess = $sess
        $null = Invoke-WebRequest -Uri "$Base/_login_check" -Method Post -WebSession $sess -Headers $headers -TimeoutSec 60 `
            -Body @{ _username = 'admin@test.local'; _password = $script:Pw; _csrf_token = 'csrf-token' }
        $h2 = @{ Referer = "$Base/onboarding"; Origin = $Base }
        $onb = Invoke-WebRequest -Uri "$Base/onboarding" -WebSession $sess -TimeoutSec 60
        $tok = Get-FormToken $onb.Content 'onboarding'
        $r = Invoke-WebRequest -Uri "$Base/onboarding" -Method Post -WebSession $sess -Headers $h2 -TimeoutSec 60 -Body @{
            'onboarding[_token]' = $tok
            'onboarding[company][companyName]' = '演示商贸有限公司'
            'onboarding[company][companyCurrency]' = 'CNY'
            'onboarding[navigator][next]' = ''
        }
        $tok = Get-FormToken $r.Content 'onboarding'
        $r = Invoke-WebRequest -Uri "$Base/onboarding" -Method Post -WebSession $sess -Headers $h2 -TimeoutSec 60 -Body @{
            'onboarding[_token]' = $tok
            'onboarding[client][clientName]' = '星辉商行'
            'onboarding[client][clientEmail]' = 'client@demo.local'
            'onboarding[navigator][next]' = ''
        }
        $tok = Get-FormToken $r.Content 'onboarding'
        $r = Invoke-WebRequest -Uri "$Base/onboarding" -Method Post -WebSession $sess -Headers $h2 -TimeoutSec 60 -Body @{
            'onboarding[_token]' = $tok
            'onboarding[invoice][invoiceDescription]' = '网站建设服务费'
            'onboarding[invoice][invoiceAmount]' = '6800'
            'onboarding[navigator][next]' = ''
        }
        if ($r.Content -match 'onboarding\[_token\]') {
            $tok = Get-FormToken $r.Content 'onboarding'
            $r = Invoke-WebRequest -Uri "$Base/onboarding" -Method Post -WebSession $sess -Headers $h2 -TimeoutSec 60 -Body @{
                'onboarding[_token]' = $tok
                'onboarding[navigator][finish]' = ''
            }
        }
        $dash = Invoke-WebRequest -Uri "$Base/dashboard" -WebSession $sess -TimeoutSec 60
        Assert ($dash.StatusCode -eq 200) "仪表盘返回 $($dash.StatusCode)"
        Assert ($dash.Content -match '演示商贸有限公司') '仪表盘未显示演示公司'
        Log '引导完成，仪表盘就绪'
    }

    Step '灌演示数据（dummy-data）' {
        $args = Get-PhpArgs
        $args += @('bin\console', 'solidinvoice:dummy-data:load', '--no-interaction')
        Push-Location $AppDir
        try { $out = & $PhpExe @args 2>&1 | Out-String } finally { Pop-Location }
        $out | Out-Host
        Assert ($LASTEXITCODE -eq 0) "dummy-data 失败，退出码 $LASTEXITCODE"
        Log '演示数据已灌入'
    }

    Step '装 puppeteer-core 并逐页截图（5 张）' {
        $driverDir = Join-Path $WorkDir 'driver'
        New-Item -ItemType Directory -Force -Path $driverDir | Out-Null
        Copy-Item $ShotsJs (Join-Path $driverDir 'shots.js') -Force
        Push-Location $driverDir
        try {
            & npm install --no-fund --no-audit --loglevel=error puppeteer-core@23.11.1 | Out-Host
            Assert ($LASTEXITCODE -eq 0) "npm install puppeteer-core 失败，退出码 $LASTEXITCODE"
            $env:SI_DEMO_PW = $script:Pw
            & node (Join-Path $driverDir 'shots.js') $Base $ArtifactDir | Out-Host
            Assert ($LASTEXITCODE -eq 0) "shots.js 失败，退出码 $LASTEXITCODE"
        } finally {
            Pop-Location
            Remove-Item Env:SI_DEMO_PW -ErrorAction SilentlyContinue
        }
        Get-ChildItem $ArtifactDir -Filter '*.png' | ForEach-Object { Log "截图: $($_.Name) $($_.Length) B" }
    }

    Log '=== SI 商品图自截通过 ✅ ==='
    $exitCode = 0
} catch {
    Log ("=== SI 商品图自截失败 ❌ 卡在第 {0} 步附近: {1}" -f $script:StepNo, $_.Exception.Message)
    if (Test-Path $SvcLog) {
        Log '--- 服务日志尾部 ---'
        Get-Content $SvcLog -Tail 40 -ErrorAction SilentlyContinue | ForEach-Object { Log $_ }
    }
    $exitCode = 1
} finally {
    if ($script:SvcProc) { Stop-Process -Id $script:SvcProc.Id -Force -ErrorAction SilentlyContinue }
    Log '已清理进程'
}
exit $exitCode
