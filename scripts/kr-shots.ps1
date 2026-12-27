# 客户管理工作台 商品图自截（GitHub Actions windows-latest）
#
# 前置：同一 workflow 的 build job 已把应用目录（含 php 运行时）下载到
# artifacts-in\kr-app\（无 .env、无数据库——本脚本按出厂口径现场预装）。
# 流程：写出厂 .env → key:generate → migrate --seed → 建 public\storage
# junction → touch installed → 起 php -S → HTTP 登录灌演示数据 →
# puppeteer + Edge 无头登录逐页截 5 张。
# 演示数据全部虚构/本地，仅本截图环境使用，不随交付包出货。

[CmdletBinding()]
param(
    [string]$AppDir      = (Join-Path $PSScriptRoot '..\artifacts-in\kr-app'),
    [string]$ShotsJs     = (Join-Path $PSScriptRoot '..\kr-build\shots.js'),
    [string]$ArtifactDir = (Join-Path $PSScriptRoot '..\artifacts\kr-screenshots'),
    [int]$Port           = 8891
)

$ErrorActionPreference = 'Stop'
$Base = "http://127.0.0.1:$Port"
New-Item -ItemType Directory -Force -Path $ArtifactDir | Out-Null
$ResultLog = Join-Path $ArtifactDir 'kr-shots-results.log'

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
function Get-CsrfToken([string]$Html) {
    $m = [regex]::Match($Html, 'name="_token"\s+value="([^"]*)"')
    if (-not $m.Success) { $m = [regex]::Match($Html, 'value="([^"]*)"\s+name="_token"') }
    Assert ($m.Success) '页面里找不到 _token'
    return $m.Groups[1].Value
}

$PhpExe = Join-Path $AppDir 'php\php.exe'
$SvcLog = Join-Path $ArtifactDir 'service.log'
$script:SvcProc = $null
$script:Pw = 'admin123'

function Get-PhpArgs {
    $exts = 'php_curl.dll','php_fileinfo.dll','php_gd.dll','php_intl.dll','php_mbstring.dll','php_openssl.dll','php_pdo_sqlite.dll','php_sqlite3.dll','php_sodium.dll','php_xsl.dll','php_zip.dll','php_exif.dll','php_soap.dll','php_sockets.dll'
    $a = @('-n', '-d', 'extension_dir=php\ext', '-d', 'zend_extension=php_opcache.dll', '-d', 'opcache.enable_cli=1')
    foreach ($e in $exts) { $a += @('-d', "extension=$e") }
    return $a
}

function Run-Artisan([string[]]$ArtisanArgs) {
    $args = Get-PhpArgs
    $args += $ArtisanArgs
    Push-Location $AppDir
    try { $out = & $PhpExe @args 2>&1 | Out-String } finally { Pop-Location }
    $out | Out-Host
    Assert ($LASTEXITCODE -eq 0) "artisan $($ArtisanArgs -join ' ') 失败，退出码 $LASTEXITCODE"
}

try {
    Step '校验应用文件' {
        Assert (Test-Path $PhpExe) "找不到随包 php.exe: $PhpExe"
        Assert (Test-Path (Join-Path $AppDir 'artisan')) '缺 artisan'
        Assert (Test-Path (Join-Path $AppDir 'router.php')) '缺 router.php'
        Assert (Test-Path (Join-Path $AppDir 'public\index.php')) '缺 public\index.php'
        Log "应用目录: $AppDir"
    }

    Step '写出厂 .env 并预装（key / 迁移种子 / junction / installed）' {
        $dbPath = (Join-Path $AppDir 'database\database.sqlite') -replace '\\', '/'
        $envText = @"
APP_NAME='客户管理工作台'
APP_ENV=production
APP_KEY=
APP_DEBUG=false
APP_TIMEZONE=Asia/Shanghai
APP_URL=http://127.0.0.1
APP_LOCALE=zh_CN
APP_FALLBACK_LOCALE=zh_CN
APP_CURRENCY=CNY
LOG_CHANNEL=single
LOG_LEVEL=warning
DB_CONNECTION=sqlite
DB_DATABASE=$dbPath
BROADCAST_DRIVER=log
CACHE_DRIVER=file
FILESYSTEM_DISK=local
QUEUE_CONNECTION=sync
SESSION_DRIVER=file
SESSION_LIFETIME=120
MAIL_MAILER=log
MAIL_FROM_ADDRESS=no-reply@localhost
MAIL_FROM_NAME="`$`{APP_NAME`}"
MAIL_DOMAIN=localhost
"@
        [IO.File]::WriteAllText((Join-Path $AppDir '.env'), $envText, (New-Object System.Text.UTF8Encoding($false)))
        Run-Artisan @('artisan', 'key:generate', '--force')
        Run-Artisan @('artisan', 'migrate', '--force', '--seed')
        $link = Join-Path $AppDir 'public\storage'
        $target = Join-Path $AppDir 'storage\app\public'
        New-Item -ItemType Directory -Force -Path $target | Out-Null
        if (-not (Test-Path $link)) {
            $o = & cmd /C mklink /J "$link" "$target" 2>&1 | Out-String
            Log "mklink: $o"
        }
        Assert (Test-Path $link) 'public\storage 链接未建好'
        New-Item -ItemType File -Force -Path (Join-Path $AppDir 'storage\installed') | Out-Null
        Log '预装完成'
    }

    Step '启动服务' {
        $args = Get-PhpArgs
        $args += @('-S', "127.0.0.1:$Port", '-t', 'public', 'router.php')
        $script:SvcProc = Start-Process -FilePath $PhpExe -ArgumentList $args -WorkingDirectory $AppDir -PassThru -WindowStyle Hidden `
            -RedirectStandardOutput $SvcLog -RedirectStandardError (Join-Path $ArtifactDir 'service-err.log')
        $deadline = (Get-Date).AddSeconds(240)
        $up = $false
        while ((Get-Date) -lt $deadline -and -not $up) {
            Start-Sleep -Seconds 3
            try {
                $resp = Invoke-WebRequest -Uri "$Base/admin/login" -TimeoutSec 10 -ErrorAction Stop
                if ($resp.StatusCode -eq 200) { $up = $true }
            } catch { }
        }
        Assert ($up) '服务未在 240 秒内响应'
        Log "服务已响应: $Base"
    }

    Step 'HTTP 登录 + 灌演示数据（2 联系人 / 2 组织 / 3 线索）' {
        $login = Invoke-WebRequest -Uri "$Base/admin/login" -SessionVariable sess -TimeoutSec 60
        Assert ($login.StatusCode -eq 200) '登录页不可达'
        $script:Sess = $sess
        $tok = Get-CsrfToken $login.Content
        $null = Invoke-WebRequest -Uri "$Base/admin/login" -Method Post -WebSession $sess -TimeoutSec 60 -Body @{
            _token = $tok; email = 'admin@example.com'; password = $script:Pw
        }
        $dash = Invoke-WebRequest -Uri "$Base/admin/dashboard" -WebSession $sess -TimeoutSec 60
        Assert ($dash.StatusCode -eq 200) '登录后仪表盘不可达'
        $tok = Get-CsrfToken $dash.Content
        $script:Token = $tok
        function Post-Form([string]$Url, [hashtable]$Body) {
            $r = Invoke-WebRequest -Uri $Url -Method Post -WebSession $script:Sess -TimeoutSec 60 -SkipHttpErrorCheck -Body $Body
            Log "POST $Url -> $($r.StatusCode)"
        }
        Post-Form "$Base/admin/contacts/persons/create" @{
            _token = $tok; entity_type = 'persons'; name = '张伟'
            'emails[0][value]' = 'zhangwei@demo.local'; 'emails[0][label]' = 'work'
            'contact_numbers[0][value]' = '13800138000'; 'contact_numbers[0][label]' = 'work'
            job_title = '采购经理'
        }
        Post-Form "$Base/admin/contacts/persons/create" @{
            _token = $tok; entity_type = 'persons'; name = '李娜'
            'emails[0][value]' = 'lina@demo.local'; 'emails[0][label]' = 'work'
            'contact_numbers[0][value]' = '13900139000'; 'contact_numbers[0][label]' = 'work'
            job_title = '运营总监'
        }
        Post-Form "$Base/admin/contacts/organizations/create" @{
            _token = $tok; entity_type = 'organizations'; name = '星辉商贸有限公司'
            'address[address]' = '中山路 100 号'; 'address[country]' = 'CN'
            'address[state]' = '广东'; 'address[city]' = '深圳'; 'address[postcode]' = '518000'
        }
        Post-Form "$Base/admin/contacts/organizations/create" @{
            _token = $tok; entity_type = 'organizations'; name = '明州科技有限公司'
            'address[address]' = '滨江大道 88 号'; 'address[country]' = 'CN'
            'address[state]' = '浙江'; 'address[city]' = '杭州'; 'address[postcode]' = '310000'
        }
        Post-Form "$Base/admin/leads/create" @{
            _token = $tok; entity_type = 'leads'; title = '办公用品年度采购'; lead_value = '58000'
            lead_source_id = '2'; lead_type_id = '1'; lead_pipeline_id = '1'; lead_pipeline_stage_id = '2'
            'person[id]' = '1'; 'person[name]' = '张伟'
            'person[emails][0][value]' = 'zhangwei@demo.local'; 'person[emails][0][label]' = 'work'
        }
        Post-Form "$Base/admin/leads/create" @{
            _token = $tok; entity_type = 'leads'; title = '门店收银系统升级'; lead_value = '126000'
            lead_source_id = '4'; lead_type_id = '2'; lead_pipeline_id = '1'; lead_pipeline_stage_id = '3'
            'person[id]' = '2'; 'person[name]' = '李娜'
            'person[emails][0][value]' = 'lina@demo.local'; 'person[emails][0][label]' = 'work'
        }
        Post-Form "$Base/admin/leads/create" @{
            _token = $tok; entity_type = 'leads'; title = '仓储货架批量采购'; lead_value = '34000'
            lead_source_id = '1'; lead_type_id = '1'; lead_pipeline_id = '1'; lead_pipeline_stage_id = '1'
            'person[id]' = '1'; 'person[name]' = '张伟'
            'person[emails][0][value]' = 'zhangwei@demo.local'; 'person[emails][0][label]' = 'work'
        }
        Log '演示数据灌入完成'
        # 网格端点先验一遍（列表页截图靠它取数，500 会让页面空白）
        foreach ($ep in 'contacts/persons', 'contacts/organizations', 'leads') {
            $g = Invoke-WebRequest -Uri "$Base/admin/$ep`?pagination[page]=1&pagination[per_page]=10" -WebSession $sess -TimeoutSec 60 -Headers @{ 'X-Requested-With' = 'XMLHttpRequest' } -SkipHttpErrorCheck
            Assert ($g.StatusCode -eq 200) "网格端点 $ep 返回 $($g.StatusCode)"
            Log "网格端点 $ep -> 200"
        }
    }

    Step '装 puppeteer-core 并逐页截图（5 张）' {
        $driverDir = Join-Path ([System.IO.Path]::GetTempPath()) ("kr-shots-" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Force -Path $driverDir | Out-Null
        Copy-Item $ShotsJs (Join-Path $driverDir 'shots.js') -Force
        Push-Location $driverDir
        try {
            & npm install --no-fund --no-audit --loglevel=error puppeteer-core@23.11.1 | Out-Host
            Assert ($LASTEXITCODE -eq 0) "npm install puppeteer-core 失败，退出码 $LASTEXITCODE"
            & node (Join-Path $driverDir 'shots.js') $Base $ArtifactDir $script:Pw | Out-Host
            Assert ($LASTEXITCODE -eq 0) "shots.js 失败，退出码 $LASTEXITCODE"
        } finally {
            Pop-Location
        }
        Get-ChildItem $ArtifactDir -Filter '*.png' | ForEach-Object { Log "截图: $($_.Name) $($_.Length) B" }
    }

    Log '=== KR 商品图自截通过 ✅ ==='
    $exitCode = 0
} catch {
    Log ("=== KR 商品图自截失败 ❌ 卡在第 {0} 步附近: {1}" -f $script:StepNo, $_.Exception.Message)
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
