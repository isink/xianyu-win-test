# 网页更新监控工作台 商品图自截（GitHub Actions windows-latest）
#
# 前置：同一 workflow 的 build job 已把 PyInstaller onedir 服务下载到
# artifacts-in\monitor-svc\（含 monitor-svc.exe 与 _internal）。
# 流程：本地演示商品页（python http.server）→ 启动 monitor-svc（临时 datastore）
# → API 清空种子监控 → 加演示监控 → 抓快照 → 改价 → 再抓 → 变化产生 →
# puppeteer + Edge 无头逐页截 6 张中文 UI 商品图。
# 演示数据全部虚构；ALLOW_IANA_RESTRICTED_ADDRESSES 仅本截图环境为抓本地页而开，
# 正式交付的壳不带这个变量。

[CmdletBinding()]
param(
    [string]$SvcDir      = (Join-Path $PSScriptRoot '..\artifacts-in\monitor-svc'),
    [string]$ShotsJs     = (Join-Path $PSScriptRoot 'cd-shots.js'),
    [string]$ArtifactDir = (Join-Path $PSScriptRoot '..\artifacts\cd-screenshots'),
    [int]$Port           = 5055,
    [int]$PagePort       = 8899
)

$ErrorActionPreference = 'Stop'
$Base = "http://127.0.0.1:$Port"
New-Item -ItemType Directory -Force -Path $ArtifactDir | Out-Null
$ResultLog = Join-Path $ArtifactDir 'cd-shots-results.log'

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

$WorkDir  = Join-Path ([System.IO.Path]::GetTempPath()) ("cd-shots-" + [guid]::NewGuid().ToString('N'))
$DataDir  = Join-Path $WorkDir 'datastore'
$PageDir  = Join-Path $WorkDir 'demopage'
New-Item -ItemType Directory -Force -Path $DataDir, $PageDir | Out-Null
$SvcExe = Join-Path $SvcDir 'monitor-svc.exe'

$PageV1 = '<html><head><title>测试商品页</title></head><body><h1>无线耳机</h1><div class="price">¥199</div><p>库存：有货</p></body></html>'
$PageV2 = '<html><head><title>测试商品页</title></head><body><h1>无线耳机</h1><div class="price">¥169</div><p>库存：仅剩3件</p></body></html>'

$script:SvcProc = $null
$script:PageProc = $null
$script:Token = $null
$script:WatchUuid = $null

function Wait-WatchField([string]$Uuid, [scriptblock]$Pred, [int]$TimeoutSec, [string]$What) {
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        try {
            $w = Invoke-RestMethod -Uri "$Base/api/v1/watch/$Uuid" -Headers @{ 'x-api-key' = $script:Token } -TimeoutSec 10
            if (& $Pred $w) { return $w }
        } catch { Log "等待 $What 时 API 未通: $($_.Exception.Message)" }
        Start-Sleep -Seconds 3
    }
    throw "等待超时: $What"
}

try {
    Step '校验服务文件' {
        Assert (Test-Path $SvcExe) "找不到 monitor-svc.exe: $SvcExe"
        Log "服务: $SvcExe"
    }

    Step '起演示商品页服务' {
        Set-Content -Path (Join-Path $PageDir 'page.html') -Value $PageV1 -Encoding UTF8
        $script:PageProc = Start-Process -FilePath 'python' -ArgumentList '-m','http.server',"$PagePort",'--bind','127.0.0.1' -WorkingDirectory $PageDir -PassThru -WindowStyle Hidden
        Start-Sleep -Seconds 2
        $r = Invoke-WebRequest -Uri "http://127.0.0.1:$PagePort/page.html" -TimeoutSec 10
        Assert ($r.Content -match '199') '演示页 V1 未就绪'
        Log '演示页 V1 就绪'
    }

    Step '启动监控服务并等就绪（超时 120s）' {
        $env:DISABLE_VERSION_CHECK = 'yes'
        $env:LLM_FEATURES_DISABLED = '1'
        $env:ALLOW_IANA_RESTRICTED_ADDRESSES = 'true'
        $svcOut = Join-Path $WorkDir 'svc-out.log'
        $svcErr = Join-Path $WorkDir 'svc-err.log'
        $script:SvcProc = Start-Process -FilePath $SvcExe -ArgumentList '-h','127.0.0.1','-p',"$Port",'-d',$DataDir,'-C' -PassThru -WindowStyle Hidden -RedirectStandardOutput $svcOut -RedirectStandardError $svcErr
        $deadline = (Get-Date).AddSeconds(120)
        $ok = $false
        while ((Get-Date) -lt $deadline -and -not $ok) {
            Start-Sleep -Seconds 3
            try {
                $r = Invoke-WebRequest -Uri "$Base/" -TimeoutSec 6 -ErrorAction Stop
                if ($r.StatusCode -eq 200) { $ok = $true }
            } catch { }
        }
        if (-not $ok) {
            if (Test-Path $svcErr) { Get-Content $svcErr -Tail 30 | ForEach-Object { Log "svc-err: $_" } }
            if (Test-Path $svcOut) { Get-Content $svcOut -Tail 30 | ForEach-Object { Log "svc-out: $_" } }
        }
        Assert $ok '监控服务 120 秒内未就绪'
        Log '监控服务就绪'
    }

    Step '取 API token 并清种子监控' {
        $ds = Get-Content (Join-Path $DataDir 'changedetection.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        $script:Token = $ds.settings.application.api_access_token
        Assert (-not [string]::IsNullOrEmpty($script:Token)) '没取到 api_access_token'
        $list = Invoke-RestMethod -Uri "$Base/api/v1/watch" -Headers @{ 'x-api-key' = $script:Token } -TimeoutSec 10
        foreach ($prop in $list.PSObject.Properties) {
            Invoke-RestMethod -Method Delete -Uri "$Base/api/v1/watch/$($prop.Name)" -Headers @{ 'x-api-key' = $script:Token } -TimeoutSec 10 | Out-Null
            Log "已删种子监控: $($prop.Name)"
        }
    }

    Step '加演示监控并等首个快照' {
        $body = @{ url = "http://127.0.0.1:$PagePort/page.html"; tag = '演示' } | ConvertTo-Json
        $resp = Invoke-RestMethod -Method Post -Uri "$Base/api/v1/watch" -Headers @{ 'x-api-key' = $script:Token } -ContentType 'application/json' -Body $body -TimeoutSec 15
        $script:WatchUuid = $resp.uuid
        Assert (-not [string]::IsNullOrEmpty($script:WatchUuid)) '加监控没返回 uuid'
        Log "演示监控: $($script:WatchUuid)"
        Invoke-RestMethod -Uri "$Base/api/v1/watch/$($script:WatchUuid)?recheck=true" -Headers @{ 'x-api-key' = $script:Token } -TimeoutSec 10 | Out-Null
        $w = Wait-WatchField $script:WatchUuid { param($x) $x.check_count -ge 1 -and -not $x.last_error } 150 '首个快照'
        Log "首个快照完成 check_count=$($w.check_count)"
    }

    Step '改价后复检并等变化' {
        Set-Content -Path (Join-Path $PageDir 'page.html') -Value $PageV2 -Encoding UTF8
        Start-Sleep -Seconds 2
        Invoke-RestMethod -Uri "$Base/api/v1/watch/$($script:WatchUuid)?recheck=true" -Headers @{ 'x-api-key' = $script:Token } -TimeoutSec 10 | Out-Null
        $w = Wait-WatchField $script:WatchUuid { param($x) $x.last_changed -and $x.last_changed -gt 0 } 150 '变化检出'
        Log "变化已检出 last_changed=$($w.last_changed)"
    }

    Step '装 puppeteer-core 并逐页截图（6 张）' {
        $driverDir = Join-Path $WorkDir 'driver'
        New-Item -ItemType Directory -Force -Path $driverDir | Out-Null
        Copy-Item $ShotsJs (Join-Path $driverDir 'cd-shots.js') -Force
        Push-Location $driverDir
        try {
            & npm install --no-fund --no-audit --loglevel=error puppeteer-core@23.11.1 | Out-Host
            Assert ($LASTEXITCODE -eq 0) "npm install puppeteer-core 失败，退出码 $LASTEXITCODE"
            & node (Join-Path $driverDir 'cd-shots.js') $Base $script:WatchUuid $ArtifactDir | Out-Host
            Assert ($LASTEXITCODE -eq 0) "截图脚本失败，退出码 $LASTEXITCODE"
        } finally { Pop-Location }
        $shots = Get-ChildItem $ArtifactDir -Filter '*.png'
        Log "产出截图 $($shots.Count) 张"
        Assert ($shots.Count -ge 6) '截图不足 6 张'
    }

    Log '=== CD 商品图自截通过 ✅ ==='
    $exitCode = 0
} catch {
    Log ("=== CD 商品图自截失败 ❌ 卡在第 {0} 步附近: {1}" -f $script:StepNo, $_.Exception.Message)
    $exitCode = 1
} finally {
    if ($script:SvcProc) { Stop-Process -Id $script:SvcProc.Id -Force -ErrorAction SilentlyContinue }
    if ($script:PageProc) { Stop-Process -Id $script:PageProc.Id -Force -ErrorAction SilentlyContinue }
    Log '已清理进程'
}
exit $exitCode
