# 用 GitHub 的 macOS runner 编出未签名 IPA，全程在 Windows 上完成。
#
# 用法（在 LunaMotion 目录下）：
#   .\scripts\build_via_github.ps1 -Repo https://github.com/你的账号/luna-motion -Token ghp_xxx
#
# 令牌最小权限（推荐 fine-grained token，只勾这一个仓库）：
#   Contents: Read and write
#   Actions:  Read and write
#   Workflows: Read and write
#   有效期设 1 天，用完立刻 revoke。
#
# 脚本做四件事：推送代码 → 触发 build-ipa → 轮询结果 → 把 ipa 拉到本地。

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Repo,

    [Parameter(Mandatory = $true)]
    [string]$Token,

    [string]$Branch = "main",
    [int]$TimeoutMinutes = 25
)

$ErrorActionPreference = "Stop"

# ---------- 0. 环境检查 ----------

if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    Write-Host "没有 git。先装一个再回来：" -ForegroundColor Yellow
    Write-Host "  winget install --id Git.Git -e" -ForegroundColor Yellow
    Write-Host "  装完重开一个终端（PATH 才会生效）" -ForegroundColor Yellow
    exit 1
}

$projectRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
if (-not (Test-Path -LiteralPath (Join-Path $projectRoot "project.yml"))) {
    Write-Host "没在 LunaMotion 目录里找到 project.yml，脚本位置不对。" -ForegroundColor Red
    exit 1
}

# 从 URL 或 owner/repo 两种写法里取出 owner 和 repo
$slug = ($Repo -replace '^https?://github\.com/', '') -replace '\.git$', '' -replace '/+$', ''
if ($slug -notmatch '^([^/]+)/([^/]+)$') {
    Write-Host "仓库地址看不懂：$Repo（要 https://github.com/owner/repo 或 owner/repo）" -ForegroundColor Red
    exit 1
}
$owner = $Matches[1]
$repoName = $Matches[2]

$headers = @{
    "Authorization"        = "Bearer $Token"
    "Accept"               = "application/vnd.github+json"
    "X-GitHub-Api-Version" = "2022-11-28"
    "User-Agent"           = "lunamotion-build"
}

Write-Host "==> 目标仓库：$owner/$repoName （分支 $Branch）" -ForegroundColor Cyan

try {
    $null = Invoke-RestMethod -Uri "https://api.github.com/repos/$owner/$repoName" -Headers $headers
} catch {
    Write-Host "访问仓库失败，检查：仓库是否已创建、令牌是否有该仓库权限。" -ForegroundColor Red
    Write-Host $_.Exception.Message -ForegroundColor DarkGray
    exit 1
}

# ---------- 1. 推送 ----------

Push-Location $projectRoot
try {
    if (-not (Test-Path -LiteralPath (Join-Path $projectRoot ".git"))) {
        Write-Host "==> 初始化本地仓库"
        git init -b $Branch | Out-Null
        git config user.email "local@lunamotion.invalid"
        git config user.name "LunaMotion Local"
    }

    if (-not (Test-Path -LiteralPath (Join-Path $projectRoot ".gitignore"))) {
        @("build/", "*.ipa", ".build/", "DerivedData/") | Set-Content -Path (Join-Path $projectRoot ".gitignore") -Encoding utf8
    }

    Write-Host "==> 提交"
    git add -A
    $status = git status --porcelain
    if ($status) {
        git commit -m "LunaMotion：iPhone 体感控制原型" | Out-Null
    } else {
        Write-Host "    没有新改动，直接推送已有提交"
    }

    # 令牌只出现在这次 push 的 URL 里，不写进 .git/config
    $pushUrl = "https://x-access-token:$Token@github.com/$owner/$repoName.git"
    Write-Host "==> 推送（令牌不会打印、也不会落盘）"
    git push --quiet $pushUrl "HEAD:refs/heads/$Branch" 2>&1 | ForEach-Object {
        $_ -replace [regex]::Escape($Token), "***"
    }
    if ($LASTEXITCODE -ne 0) {
        Write-Host "推送被拒。如果远端已有内容，先手动 pull 或换一个空仓库。" -ForegroundColor Red
        exit 1
    }
} finally {
    Pop-Location
}

# ---------- 2. 触发 ----------

Start-Sleep -Seconds 3
Write-Host "==> 触发 build-ipa"
try {
    $body = @{ ref = $Branch } | ConvertTo-Json
    Invoke-RestMethod -Method Post `
        -Uri "https://api.github.com/repos/$owner/$repoName/actions/workflows/build-ipa.yml/dispatches" `
        -Headers $headers -Body $body -ContentType "application/json" | Out-Null
    Write-Host "    已触发"
} catch {
    Write-Host "    触发接口失败（推送本身可能已经带起一次运行），继续等结果" -ForegroundColor Yellow
}

# ---------- 3. 轮询 ----------

$deadline = (Get-Date).AddMinutes($TimeoutMinutes)
$runId = $null

Write-Host "==> 等待运行结束（最长 $TimeoutMinutes 分钟）"
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 15
    try {
        $runs = Invoke-RestMethod `
            -Uri "https://api.github.com/repos/$owner/$repoName/actions/runs?branch=$Branch&per_page=5" `
            -Headers $headers
    } catch {
        Write-Host "    查询运行状态失败，稍后重试" -ForegroundColor DarkGray
        continue
    }

    $run = $runs.workflow_runs |
        Where-Object { $_.name -eq "build-ipa" } |
        Sort-Object created_at -Descending |
        Select-Object -First 1

    if (-not $run) {
        Write-Host "    还没看到运行记录" -ForegroundColor DarkGray
        continue
    }

    Write-Host ("    状态：{0} / {1}" -f $run.status, $run.conclusion)
    if ($run.status -eq "completed") {
        $runId = $run.id
        if ($run.conclusion -ne "success") {
            Write-Host "编译失败。打开这个链接看日志：" -ForegroundColor Red
            Write-Host "  $($run.html_url)" -ForegroundColor Red
            Write-Host "把报错贴给我，我改代码。" -ForegroundColor Red
            exit 1
        }
        break
    }
}

if (-not $runId) {
    Write-Host "超时了，去 Actions 页面看进度：https://github.com/$owner/$repoName/actions" -ForegroundColor Yellow
    exit 1
}

# ---------- 4. 下载产物 ----------

Write-Host "==> 下载 IPA"
$artifacts = Invoke-RestMethod `
    -Uri "https://api.github.com/repos/$owner/$repoName/actions/runs/$runId/artifacts" `
    -Headers $headers

$artifact = $artifacts.artifacts | Where-Object { $_.name -eq "LunaMotion-unsigned-ipa" } | Select-Object -First 1
if (-not $artifact) {
    Write-Host "这次运行没产出 LunaMotion-unsigned-ipa，去看日志。" -ForegroundColor Red
    exit 1
}

$outDir = Join-Path $projectRoot "build"
New-Item -ItemType Directory -Force -Path $outDir | Out-Null
$zipPath = Join-Path $outDir "artifact.zip"

Invoke-WebRequest -Uri $artifact.archive_download_url -Headers $headers -OutFile $zipPath
Expand-Archive -LiteralPath $zipPath -DestinationPath $outDir -Force

$ipa = Get-ChildItem -Path $outDir -Filter *.ipa -Recurse | Select-Object -First 1
if (-not $ipa) {
    Write-Host "压缩包解开了但没找到 .ipa，看 $outDir" -ForegroundColor Red
    exit 1
}

Remove-Item -LiteralPath $zipPath -Force

Write-Host ""
Write-Host "完成：$($ipa.FullName)" -ForegroundColor Green
Write-Host "这台包未签名，用 Sideloadly / AltStore 填自己的 Apple ID 重签即可安装。" -ForegroundColor Green
