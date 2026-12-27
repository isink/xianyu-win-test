# 网站可用性监控工作台 商品图自截（GitHub Actions windows-latest）
#
# 前置：同一 workflow 的 build job 已把应用目录（含 node.exe/server/node_modules/dist）
# 下载到 artifacts-in\kuma-app\。
# 流程：本地演示页（python http.server）→ 用应用目录的 node.exe 起服务（临时数据目录）
# → seed.js 建管理员+灌演示监控+等心跳+建状态页 → puppeteer + Edge 无头逐页截 5 张。
# 演示数据全部虚构/本地，仅本截图环境使用，不随交付包出货。

[CmdletBinding()]
param(
    [string]$AppDir      = (Join-Path $PSScriptRoot '..\artifacts-in\kuma-app'),
    [string]$SeedJs      = (Join-Path $PSScriptRoot '..\uk-build\seed.js'),
    [string]$ShotsJs     = (Join-Path $PSScriptRoot '..\uk-build\shots.js'),
    [string]$ArtifactDir = (Join-Path $PSScriptRoot '..\artifacts\uk-screenshots'),
    [int]$Port           = 3001,
    [int]$PagePort       = 8899
)

$ErrorActionPreference = 'Stop'
$Base = "http://127.0.0.1:$Port"
New-Item -ItemType Directory -Force -Path $ArtifactDir | Out-Null
$ResultLog = Join-Path $ArtifactDir 'uk-shots-results.log'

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

$WorkDir = Join-Path ([System.IO.Path]::GetTempPath()) ("uk-shots-" + [guid]::NewGuid().ToString('N'))
$DataDir = Join-Path $WorkDir 'data'
$PageDir = Join-Path $WorkDir 'demopage'
New-Item -ItemType Directory -Force -Path $DataDir, $PageDir | Out-Null
$NodeExe = Join-Path $AppDir 'node.exe'
$SvcLog  = Join-Path $ArtifactDir 'service.log'

$script:SvcProc  = $null
$script:PageProc = $null
$script:Seed     = $null

try {
    Step '校验应用文件' {
        Assert (Test-Path $NodeExe) "找不到 node.exe: $NodeExe"
        Assert (Test-Path (Join-Path $AppDir 'server\server.js')) '缺 server\server.js'
        Assert (Test-Path (Join-Path $AppDir 'dist\index.html')) '缺 dist\index.html'
        Log "应用目录: $AppDir"
    }

    Step '起演示页服务' {
        $html = '<html><head><meta charset="utf-8"><title>演示商城</title></head><body><h1>演示商城首页</h1><p>新品上架，全场包邮。</p></body></html>'
        Set-Content -Path (Join-Path $PageDir 'page.html') -Value $html -Encoding UTF8
        $script:PageProc = Start-Process -FilePath 'python' -ArgumentList '-m','http.server',"$PagePort",'--bind','127.0.0.1' -WorkingDirectory $PageDir -PassThru -WindowStyle Hidden
        Start-Sleep -Seconds 2
        $r = Invoke-WebRequest -Uri "http://127.0.0.1:$PagePort/page.html" -TimeoutSec 10
        Assert ($r.StatusCode -eq 200) '演示页未就绪'
        Log '演示页就绪'
    }

    Step '启动监控服务（临时数据目录）' {
        $env:PORT = "$Port"
        $env:DATA_DIR = $DataDir
        $env:UPTIME_KUMA_HOST = '127.0.0.1'
        $env:UPTIME_KUMA_DB_TYPE = 'sqlite'
        $script:SvcProc = Start-Process -FilePath $NodeExe -ArgumentList 'server/server.js' -WorkingDirectory $AppDir -PassThru -WindowStyle Hidden -RedirectStandardOutput $SvcLog -RedirectStandardError (Join-Path $ArtifactDir 'service-err.log')
        $deadline = (Get-Date).AddSeconds(240)
        $up = $false
        while ((Get-Date) -lt $deadline -and -not $up) {
            Start-Sleep -Seconds 3
            try {
                $resp = Invoke-WebRequest -Uri "$Base/" -MaximumRedirection 0 -TimeoutSec 5 -ErrorAction Stop
                $up = $true
            } catch {
                if ($_.Exception.Response -and [int]$_.Exception.Response.StatusCode -in 200,301,302,303) { $up = $true }
            }
        }
        Assert ($up) '服务未在 240 秒内响应'
        Log "服务已响应: $Base"
    }

    Step '灌演示数据（管理员+监控+状态页）' {
        $out = & node $SeedJs $Base $AppDir 'admin' 'Demo@123456' "http://127.0.0.1:$PagePort/page.html" 2>&1 | Out-String
        $out | Out-Host
        Add-Content -Path $ResultLog -Value $out -Encoding UTF8
        Assert ($LASTEXITCODE -eq 0) "seed.js 失败，退出码 $LASTEXITCODE"
        $m = [regex]::Match($out, 'SEED_RESULT (\{.*\})')
        Assert ($m.Success) 'seed 输出里没有 SEED_RESULT'
        $script:Seed = $m.Groups[1].Value | ConvertFrom-Json
        Log "token 长度: $($script:Seed.token.Length)；监控数: $($script:Seed.monitorIds.Count)；状态页 slug: $($script:Seed.statusSlug)"
    }

    Step '装 puppeteer-core 并逐页截图（5 张）' {
        $driverDir = Join-Path $WorkDir 'driver'
        New-Item -ItemType Directory -Force -Path $driverDir | Out-Null
        Copy-Item $ShotsJs (Join-Path $driverDir 'shots.js') -Force
        Push-Location $driverDir
        try {
            & npm install --no-fund --no-audit --loglevel=error puppeteer-core@23.11.1 | Out-Host
            Assert ($LASTEXITCODE -eq 0) "npm install puppeteer-core 失败，退出码 $LASTEXITCODE"
            $slugArg = $script:Seed.statusSlug
            if ([string]::IsNullOrEmpty($slugArg)) { $slugArg = '-' }
            & node (Join-Path $driverDir 'shots.js') $Base $script:Seed.token $script:Seed.monitorIds[0] $slugArg $ArtifactDir | Out-Host
            Assert ($LASTEXITCODE -eq 0) "shots.js 失败，退出码 $LASTEXITCODE"
        } finally {
            Pop-Location
        }
        Get-ChildItem $ArtifactDir -Filter '*.png' | ForEach-Object { Log "截图: $($_.Name) $($_.Length) B" }
    }

    Log '=== UK 商品图自截通过 ✅ ==='
    $exitCode = 0
} catch {
    Log ("=== UK 商品图自截失败 ❌ 卡在第 {0} 步附近: {1}" -f $script:StepNo, $_.Exception.Message)
    if (Test-Path $SvcLog) {
        Log '--- 服务日志尾部 ---'
        Get-Content $SvcLog -Tail 40 -ErrorAction SilentlyContinue | ForEach-Object { Log $_ }
    }
    $exitCode = 1
} finally {
    if ($script:SvcProc)  { Stop-Process -Id $script:SvcProc.Id -Force -ErrorAction SilentlyContinue }
    if ($script:PageProc) { Stop-Process -Id $script:PageProc.Id -Force -ErrorAction SilentlyContinue }
    Log '已清理进程'
}
exit $exitCode
