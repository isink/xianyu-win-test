# 数据表格工作台 商品图截图（GitHub Actions windows-latest，独立 job）
#
# 输入：build job 上传的应用树工件（grist-app，含随包 node.exe）。
# 流程：按壳的同一套环境变量直接起服务（数据目录为临时目录）→ 出货树
# pyodide 公式引擎测试 → 经官方 MinimalLogin 免密登录（/signin）走 REST
# 全链实测：个人组织/工作区 → 建文档 → 建表（含公式列）→ 录数据 →
# 读回断言公式计算结果 → 落地页/文档页 HTML 断言（中文 + 标题后缀 +
# 无原厂域名）→ CDP 探针截首页与文档页（等客户端真正启动完成）。
# 注意：不用 GRIST_SINGLE_USER——该模式下网页首页接口永远 user not known，
# 与壳的定版一致走 /signin 免密会话。

[CmdletBinding()]
param(
    [string]$AppDir      = (Join-Path $PSScriptRoot '..\artifacts-in\grist-app'),
    [string]$ArtifactDir = (Join-Path $PSScriptRoot '..\artifacts\gr-screenshots'),
    [string]$EngineTest  = (Join-Path $PSScriptRoot 'gr-engine-test.js'),
    [string]$Probe       = (Join-Path $PSScriptRoot 'gr-cdp-probe.js'),
    [int]$Port           = 8484
)

$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Force -Path $ArtifactDir | Out-Null
$ResultLog = Join-Path $ArtifactDir 'gr-shots-results.log'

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
function Wait-Http200([string]$Url, [int]$TimeoutSec) {
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 3
        try {
            $r = Invoke-WebRequest -Uri $Url -TimeoutSec 15 -ErrorAction Stop
            if ($r.StatusCode -eq 200) { return $r }
        } catch { Log "等待 $Url : $($_.Exception.Message)" }
    }
    return $null
}

$script:ServerProc = $null
$script:DataDir = Join-Path $env:TEMP 'gr-shots-data'
$script:Session = $null
$script:DocId = $null
try {
    Step '准备数据目录' {
        Assert (Test-Path (Join-Path $AppDir 'node.exe')) '应用树里没有 node.exe'
        Assert (Test-Path (Join-Path $AppDir '_build\stubs\app\server\server.js')) '应用树里没有 server.js'
        if (Test-Path $script:DataDir) { Remove-Item $script:DataDir -Recurse -Force }
        New-Item -ItemType Directory -Force -Path $script:DataDir | Out-Null
        Log "数据目录: $($script:DataDir)（空目录，文档经 API 创建）"
    }

    Step '按壳环境启动服务（后台）' {
        $env:PORT = "$Port"
        $env:GRIST_HOST = '127.0.0.1'
        $env:GRIST_DATA_DIR = $script:DataDir
        $env:TYPEORM_DATABASE = (Join-Path $script:DataDir 'home.sqlite3')
        $env:GRIST_IN_SERVICE = 'true'
        $env:GRIST_SERVE_SAME_ORIGIN = 'true'
        $env:GRIST_SANDBOX_FLAVOR = 'pyodide'
        $env:GRIST_PYODIDE_SKIP_DENO = '1'
        $env:GRIST_TELEMETRY_LEVEL = 'off'
        $env:GRIST_PAGE_TITLE_SUFFIX = ' - 数据表格工作台'
        $env:GRIST_HIDE_UI_ELEMENTS = 'supportGrist,billing,createSite,multiSite,multiAccounts,importFromAirtable,sendToDrive'
        $env:GRIST_HELP_CENTER = "http://127.0.0.1:$Port"
        $env:GRIST_CONTACT_SUPPORT_URL = "http://127.0.0.1:$Port"
        $env:GRIST_WEBINARS_URL = "http://127.0.0.1:$Port"
        $env:GRIST_HELP_US_IMPROVE_SURVEY_URL = "http://127.0.0.1:$Port"
        $env:GRIST_SUPPORT_EMAIL = 'support@localhost'
        $env:NODE_PATH = '_build;_build\ext;_build\stubs;ext\node_modules'
        $nodeExe = Join-Path $AppDir 'node.exe'
        $entry = '_build\stubs\app\server\server.js'
        $outLog = Join-Path $ArtifactDir 'server-stdout.log'
        $errLog = Join-Path $ArtifactDir 'server-stderr.log'
        $script:ServerProc = Start-Process -FilePath $nodeExe -ArgumentList $entry `
            -WorkingDirectory $AppDir -RedirectStandardOutput $outLog -RedirectStandardError $errLog -PassThru
        Log "服务进程 PID: $($script:ServerProc.Id)"
        $page = Wait-Http200 "http://127.0.0.1:$Port/" 240
        Assert ($null -ne $page) '服务未在 240 秒内就绪（看 server 日志）'
        Log '服务就绪，落地页 200'
    }

    Step '出货树 pyodide 公式引擎测试' {
        $nodeExe = Join-Path $AppDir 'node.exe'
        $out = & $nodeExe $EngineTest $AppDir 2>&1 | Out-String
        Log "引擎测试输出: $out"
        Assert ($LASTEXITCODE -eq 0) "引擎测试失败，退出码 $LASTEXITCODE"
        Assert ($out -match 'ENGINE_TESTS_OK') '引擎测试未报告 OK'
        Assert ($out -match 'packages loaded: 19') 'pyodide 包未全部加载（期望 19）'
        Log '公式引擎在出货树内可用（19 包 + 自带函数测试全过）'
    }

    Step 'REST 全链实测：免密登录 → 建文档 → 建表/公式 → 录数据 → 公式结果断言' {
        $base = "http://127.0.0.1:$Port"
        $script:Session = New-Object Microsoft.PowerShell.Commands.WebRequestSession
        # /signin：MinimalLogin 自动建会话并跳回个人工作区首页
        $r = Invoke-WebRequest -Uri "$base/signin" -WebSession $script:Session -TimeoutSec 30
        Assert ($r.StatusCode -eq 200) "/signin 链返回 $($r.StatusCode)"
        $orgs = Invoke-RestMethod -Uri "$base/api/orgs" -WebSession $script:Session -TimeoutSec 30
        Assert ($orgs.Count -ge 1) '登录后 /api/orgs 为空（免密会话未生效）'
        $orgId = $orgs[0].id
        Log "个人组织 id: $orgId（$($orgs[0].name)）"
        $wss = Invoke-RestMethod -Uri "$base/api/orgs/$orgId/workspaces" -WebSession $script:Session -TimeoutSec 30
        Assert ($wss.Count -ge 1) '组织下没有工作区'
        $wsId = $wss[0].id
        $headers = @{ 'X-Requested-With' = 'XMLHttpRequest' }
        $docId = Invoke-RestMethod -Uri "$base/api/workspaces/$wsId/docs" -Method Post -WebSession $script:Session `
            -Headers $headers -ContentType 'application/json' -Body '{"name":"演示文档"}' -TimeoutSec 30
        Assert (-not [string]::IsNullOrEmpty($docId)) '建文档未返回 docId'
        $script:DocId = $docId
        Log "文档已建: $docId"
        $apply = @'
[["AddTable","Orders",[{"id":"Product","label":"品名","type":"Text"},{"id":"Quantity","label":"数量","type":"Numeric"},{"id":"Price","label":"单价","type":"Numeric"},{"id":"Amount","label":"金额","type":"Numeric","isFormula":true,"formula":"$Quantity * $Price"}]],["BulkAddRecord","Orders",[null,null],{"Product":["苹果","香蕉"],"Quantity":[3,5],"Price":[2.5,4]}]]
'@
        $null = Invoke-RestMethod -Uri "$base/api/docs/$docId/apply" -Method Post -WebSession $script:Session `
            -Headers $headers -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($apply)) -TimeoutSec 60
        $data = Invoke-RestMethod -Uri "$base/api/docs/$docId/tables/Orders/data" -WebSession $script:Session -TimeoutSec 30
        $amounts = @($data.Amount)
        Log "公式列 Amount 读回: $($amounts -join ', ')"
        Assert ($amounts.Count -eq 2 -and [double]$amounts[0] -eq 7.5 -and [double]$amounts[1] -eq 20) '公式计算结果不对（期望 7.5 与 20）'
        Log 'REST 全链通过：建表、录数据、公式 =数量*单价 计算正确'
    }

    Step '页面断言：落地页/文档页中文与零原厂域名' {
        $base = "http://127.0.0.1:$Port"
        $landing = Invoke-WebRequest -Uri "$base/" -TimeoutSec 30
        $landing.Content | Out-File -FilePath (Join-Path $ArtifactDir 'landing-page.html') -Encoding UTF8
        Assert ($landing.Content -notmatch '(?i)getgrist') '落地页 HTML 含 getgrist'
        $doc = Invoke-WebRequest -Uri "$base/doc/$($script:DocId)" -WebSession $script:Session -TimeoutSec 30
        Assert ($doc.StatusCode -eq 200) "文档页返回 $($doc.StatusCode)"
        $doc.Content | Out-File -FilePath (Join-Path $ArtifactDir 'doc-page.html') -Encoding UTF8
        Assert ($doc.Content -match '数据表格工作台') '文档页 HTML 不含产品名（标题后缀未生效）'
        Assert ($doc.Content -notmatch '(?i)getgrist') '文档页 HTML 含 getgrist'
        Log '页面断言通过'
    }

    Step 'CDP 探针截图：首页（经 /signin 落地）+ 文档页' {
        $edge = @('C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe',
                  'C:\Program Files\Microsoft\Edge\Application\msedge.exe') |
                Where-Object { Test-Path $_ } | Select-Object -First 1
        Assert ($null -ne $edge) '找不到 msedge.exe'
        Assert (Test-Path $Probe) "探针脚本不存在: $Probe"
        $nodeExe = Join-Path $AppDir 'node.exe'
        $base = "http://127.0.0.1:$Port"
        $shots = @(
            @{ Name = 'home.png'; Url = "$base/signin"; Pre = '' },
            @{ Name = 'doc.png';  Url = "$base/doc/$($script:DocId)"; Pre = "$base/signin" }
        )
        foreach ($s in $shots) {
            $out = Join-Path $ArtifactDir $s.Name
            $probeLog = & $nodeExe $Probe $edge $s.Url $out 150 $s.Pre 2>&1 | Out-String
            $probeLog -split "`n" | ForEach-Object { if ($_.Trim()) { Log "probe: $($_.Trim())" } }
            Assert (Test-Path $out) "截图未生成: $($s.Name)"
            $len = (Get-Item $out).Length
            Log "截图 $($s.Name): $len 字节"
            Assert ($probeLog -match 'PROBE_BOOTED') "页面未在 150 秒内完成客户端启动: $($s.Name)（看 probe 日志）"
            Assert ($len -gt 20000) "截图 $($s.Name) 太小（$len 字节），疑似空白页"
        }
        Log '截图完成（客户端启动断言通过，视觉核验在下载工件后人工进行）'
    }

    Log '=== GR 截图 job 通过 ✅ ==='
    $exitCode = 0
} catch {
    Log ("=== GR 截图 job 失败 ❌ 卡在第 {0} 步附近: {1}" -f $script:StepNo, $_.Exception.Message)
    $exitCode = 1
} finally {
    if ($script:ServerProc -and -not $script:ServerProc.HasExited) {
        taskkill /PID $script:ServerProc.Id /T /F 2>&1 | Out-Null
        Log '服务进程树已杀'
    }
    Get-Process -Name 'node' -ErrorAction SilentlyContinue |
        Where-Object { $_.Path -and $_.Path -eq (Join-Path $AppDir 'node.exe') } |
        Stop-Process -Force -ErrorAction SilentlyContinue
    Log '已清理进程'
}
exit $exitCode
