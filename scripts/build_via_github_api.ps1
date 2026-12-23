# 通过 GitHub REST API（api.github.com）把工程推上去并触发 macOS runner 编 IPA。
#
# 为什么不用 git：这台机器上 github.com 超时（只通 api.github.com），
# git push 到不了；Git Data API 走 api.github.com，不需要 git，也不需要 22/443 到 github.com。
#
# 用法：
#   .\scripts\build_via_github_api.ps1 -Repo 你的账号/luna-motion -Token ghp_xxx
#   .\scripts\build_via_github_api.ps1 -Repo 你的账号/luna-motion -Token ghp_xxx -DryRun   # 只校验打包，不联网
#
# 令牌最小权限（fine-grained，只勾这一个仓库）：
#   Contents: Read and write / Actions: Read and write / Workflows: Read and write
#   有效期 1 天，用完 revoke。

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Repo,
    [Parameter(Mandatory = $true)][string]$Token,
    [string]$Branch = "main",
    [int]$TimeoutMinutes = 25,
    [switch]$DryRun
)

$ErrorActionPreference = "Stop"
$api = "https://api.github.com"

$projectRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
if (-not (Test-Path -LiteralPath (Join-Path $projectRoot "project.yml"))) {
    Write-Host "没找到 project.yml，脚本位置不对。" -ForegroundColor Red
    exit 1
}

$slug = ($Repo -replace '^https?://github\.com/', '') -replace '\.git$', '' -replace '/+$', ''
if ($slug -notmatch '^([^/]+)/([^/]+)$') {
    Write-Host "仓库写法要 owner/repo 或 https://github.com/owner/repo" -ForegroundColor Red
    exit 1
}
$owner = $Matches[1]
$name = $Matches[2]

$headers = @{
    "Authorization"        = "Bearer $Token"
    "Accept"               = "application/vnd.github+json"
    "X-GitHub-Api-Version" = "2022-11-28"
    "User-Agent"           = "lunamotion-build"
}

# ---------- 1. 收集文件 ----------

$skipDirs = @('.git', 'build', 'DerivedData', '.build', 'Payload', '__pycache__')
$skipFiles = @('*.ipa', '*.zip', '*.xcarchive', '.DS_Store', '*.pyc')

$rootFull = (Resolve-Path -LiteralPath $projectRoot).Path
$files = Get-ChildItem -LiteralPath $rootFull -Recurse -File | Where-Object {
    $rel = $_.FullName.Substring($rootFull.Length).TrimStart('\', '/')
    $segments = $rel -split '[\\/]'
    for ($i = 0; $i -lt ($segments.Count - 1); $i++) {
        if ($skipDirs -contains $segments[$i]) { return $false }
    }
    foreach ($pattern in $skipFiles) {
        if ($_.Name -like $pattern) { return $false }
    }
    return $true
}

$entries = @()
foreach ($file in $files) {
    $rel = $file.FullName.Substring($rootFull.Length).TrimStart('\', '/') -replace '\\', '/'
    $text = Get-Content -LiteralPath $file.FullName -Raw -Encoding utf8
    if ($null -eq $text) { $text = "" }
    $entries += [ordered]@{
        path    = $rel
        mode    = "100644"
        type    = "blob"
        content = $text
    }
}

Write-Host ("==> 待上传 {0} 个文件，合计 {1:N1} KB" -f $entries.Count, (($files | Measure-Object -Property Length -Sum).Sum / 1KB)) -ForegroundColor Cyan
$entries | ForEach-Object { "    " + $_.path }

$treeJson = ConvertTo-Json -InputObject @{ tree = $entries } -Depth 6 -Compress
$treeBytes = [Text.Encoding]::UTF8.GetBytes($treeJson)
Write-Host ("    tree JSON {0:N1} KB" -f ($treeBytes.Length / 1KB))

if ($DryRun) {
    $dryDir = Join-Path $projectRoot "build"
    New-Item -ItemType Directory -Force -Path $dryDir | Out-Null
    $dryPath = Join-Path $dryDir "tree-dryrun.json"
    [IO.File]::WriteAllBytes($dryPath, $treeBytes)
    Write-Host "DryRun 完成，payload 写在 $dryPath" -ForegroundColor Green
    exit 0
}

function Invoke-GitHub {
    param(
        [string]$Method = "GET",
        [string]$Path,
        $Body = $null
    )
    $params = @{
        Method  = $Method
        Uri     = "$api$Path"
        Headers = $headers
        TimeoutSec = 60
    }
    if ($null -ne $Body) {
        $json = ConvertTo-Json -InputObject $Body -Depth 8 -Compress
        $params.Body = [Text.Encoding]::UTF8.GetBytes($json)
        $params.ContentType = "application/json; charset=utf-8"
    }
    Invoke-RestMethod @params
}

# ---------- 2. 仓库与分支状态 ----------

try {
    $repoInfo = Invoke-GitHub -Path "/repos/$owner/$name"
} catch {
    Write-Host "访问仓库失败：检查仓库是否已建、令牌权限是否勾了该仓库。" -ForegroundColor Red
    Write-Host $_.Exception.Message -ForegroundColor DarkGray
    exit 1
}

# 没显式指定分支就跟着仓库的默认分支走，避免 main / master 对不上导致 workflow 找不到
if (-not $PSBoundParameters.ContainsKey('Branch') -and $repoInfo.default_branch) {
    $Branch = $repoInfo.default_branch
}
Write-Host "==> 目标分支：$Branch"

$parentSha = $null
$baseTree = $null
try {
    $ref = Invoke-GitHub -Path "/repos/$owner/$name/git/ref/heads/$Branch"
    $parentSha = $ref.object.sha
    $parentCommit = Invoke-GitHub -Path "/repos/$owner/$name/git/commits/$parentSha"
    $baseTree = $parentCommit.tree.sha
    Write-Host "    分支已存在，基于 $($parentSha.Substring(0,7)) 增量提交"
} catch {
    Write-Host "    分支还不存在，按新建处理"
}

# ---------- 3. 建 tree / commit / ref ----------

$treeBody = [ordered]@{ tree = $entries }
if ($baseTree) { $treeBody.base_tree = $baseTree }
$tree = Invoke-GitHub -Method Post -Path "/repos/$owner/$name/git/trees" -Body $treeBody
Write-Host "    tree: $($tree.sha.Substring(0,7))"

$commitBody = [ordered]@{
    message = "LunaMotion：iPhone 体感控制 Luna Ultra 原型"
    tree    = $tree.sha
}
if ($parentSha) { $commitBody.parents = @($parentSha) }
$commit = Invoke-GitHub -Method Post -Path "/repos/$owner/$name/git/commits" -Body $commitBody
Write-Host "    commit: $($commit.sha.Substring(0,7))"

if ($parentSha) {
    $null = Invoke-GitHub -Method Patch -Path "/repos/$owner/$name/git/refs/heads/$Branch" -Body ([ordered]@{ sha = $commit.sha; force = $false })
} else {
    $null = Invoke-GitHub -Method Post -Path "/repos/$owner/$name/git/refs" -Body ([ordered]@{ ref = "refs/heads/$Branch"; sha = $commit.sha })
}
Write-Host "    分支已更新"

# ---------- 4. 触发 workflow ----------

Write-Host "==> 触发 build-ipa"
try {
    $null = Invoke-GitHub -Method Post -Path "/repos/$owner/$name/actions/workflows/build-ipa.yml/dispatches" -Body ([ordered]@{ ref = $Branch })
    Write-Host "    已触发"
} catch {
    Write-Host "    触发失败（推送可能已带起一次运行），继续等" -ForegroundColor Yellow
}

# ---------- 5. 等待 ----------

$started = Get-Date
$deadline = $started.AddMinutes($TimeoutMinutes)
$runId = $null

Write-Host "==> 等待编译（最长 $TimeoutMinutes 分钟）"
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 15
    try {
        $runs = Invoke-GitHub -Path "/repos/$owner/$name/actions/runs?branch=$Branch&per_page=10"
    } catch {
        Write-Host "    查询失败，重试" -ForegroundColor DarkGray
        continue
    }

    $run = $runs.workflow_runs |
        Where-Object { $_.name -eq "build-ipa" -and ([datetime]$_.created_at) -ge $started.AddMinutes(-2) } |
        Sort-Object created_at -Descending |
        Select-Object -First 1

    if (-not $run) {
        Write-Host "    还没有运行记录" -ForegroundColor DarkGray
        continue
    }

    Write-Host ("    {0} / {1}  ({2})" -f $run.status, $run.conclusion, $run.html_url) -ForegroundColor DarkGray
    if ($run.status -eq "completed") {
        $runId = $run.id
        if ($run.conclusion -ne "success") {
            Write-Host "编译失败，日志：$($run.html_url)" -ForegroundColor Red
            Write-Host "注意：日志页在 github.com 上，本机可能打不开，可以开代理或用手机看。" -ForegroundColor Yellow
            exit 1
        }
        break
    }
}

if (-not $runId) {
    Write-Host "超时。去 Actions 页面看：https://github.com/$owner/$name/actions" -ForegroundColor Yellow
    exit 1
}

# ---------- 6. 下载产物 ----------

Write-Host "==> 下载 ipa"
$artifacts = Invoke-GitHub -Path "/repos/$owner/$name/actions/runs/$runId/artifacts"
$artifact = $artifacts.artifacts | Where-Object { $_.name -eq "LunaMotion-unsigned-ipa" } | Select-Object -First 1
if (-not $artifact) {
    Write-Host "这次运行没有产出产物，看日志。" -ForegroundColor Red
    exit 1
}

$outDir = Join-Path $projectRoot "build"
New-Item -ItemType Directory -Force -Path $outDir | Out-Null
$zipPath = Join-Path $outDir "artifact.zip"

$downloaded = $false
try {
    Invoke-WebRequest -Uri $artifact.archive_download_url -Headers $headers -OutFile $zipPath -MaximumRedirection 10 -TimeoutSec 180
    $downloaded = $true
} catch {
    Write-Host "    直连下载失败，试两步跳转（签名 URL 匿名下载）" -ForegroundColor Yellow
    try {
        $location = $null
        try {
            $null = Invoke-WebRequest -Uri $artifact.archive_download_url -Headers $headers -MaximumRedirection 0 -TimeoutSec 60
        } catch {
            $location = $_.Exception.Response.Headers.Location
        }
        if (-not $location) { throw "拿不到跳转地址" }
        Invoke-WebRequest -Uri $location -OutFile $zipPath -TimeoutSec 180
        $downloaded = $true
    } catch {
        Write-Host "下载被网络拦住了：$($_.Exception.Message)" -ForegroundColor Red
        Write-Host "产物在 Actions 页面手动下：$($run.html_url)" -ForegroundColor Yellow
        exit 1
    }
}

if ($downloaded) {
    Expand-Archive -LiteralPath $zipPath -DestinationPath $outDir -Force
    Remove-Item -LiteralPath $zipPath -Force
    $ipa = Get-ChildItem -LiteralPath $outDir -Filter *.ipa -Recurse | Select-Object -First 1
    if ($ipa) {
        Write-Host ""
        Write-Host "完成：$($ipa.FullName)" -ForegroundColor Green
        Write-Host "未签名包，用 Sideloadly / AltStore 填自己的 Apple ID 重签安装。" -ForegroundColor Green
    } else {
        Write-Host "解开了但没有 .ipa，看 $outDir" -ForegroundColor Red
        exit 1
    }
}
