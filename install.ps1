[CmdletBinding()]
param(
    [string]$RootDir,
    [string]$TaskName = 'RecordNightly',
    [switch]$DownloadFfmpeg,
    [switch]$SkipTask,
    [switch]$Force
)

# 首次部署: 生成 config.json, 准备 ffmpeg, 注册计划任务

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}

$here = $PSScriptRoot
$cfgPath = Join-Path $here 'config.json'
$examplePath = Join-Path $here 'config.example.json'
$recorder = Join-Path $here 'recorder.ps1'

function Ask([string]$prompt, [string]$default) {
    $v = Read-Host "$prompt [$default]"
    if ([string]::IsNullOrWhiteSpace($v)) { return $default }
    return $v.Trim().Trim('"')
}

if ((Test-Path -LiteralPath $cfgPath) -and -not $Force) {
    Write-Host "config.json 已存在: $cfgPath"
    Write-Host '如需重新生成, 加 -Force 参数'
}

# 1. 素材根目录
if (-not $RootDir -and -not ((Test-Path -LiteralPath $cfgPath) -and -not $Force)) {
    $defaultRoot = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'night-recorder'
    $RootDir = Ask '素材根目录' $defaultRoot
}
if ($RootDir) {
    $RootDir = [System.IO.Path]::GetFullPath($RootDir)
    if (-not (Test-Path -LiteralPath $RootDir)) {
        New-Item -ItemType Directory -Force -Path $RootDir | Out-Null
        Write-Host "已创建素材根目录: $RootDir"
    }
}

# 2. ffmpeg
function Find-Tool([string]$name) {
    $local = Join-Path $here "tools\ffmpeg\bin\$name.exe"
    if (Test-Path -LiteralPath $local) { return $local }
    $cmd = Get-Command "$name.exe" -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

$ffmpeg = Find-Tool 'ffmpeg'
if (-not $ffmpeg) {
    $want = if ($DownloadFfmpeg) { 'y' } else { Ask '未找到 ffmpeg, 现在下载约 200MB 的官方构建? y/n' 'y' }
    if ($want -match '^y') {
        $zip = Join-Path $env:TEMP 'ffmpeg-repo.zip'
        $url = 'https://github.com/BtbN/FFmpeg-Builds/releases/download/latest/ffmpeg-master-latest-win64-gpl.zip'
        Write-Host "下载: $url"
        & curl.exe -L -s -o $zip $url
        if (-not (Test-Path -LiteralPath $zip) -or (Get-Item $zip).Length -lt 10MB) { throw '下载失败, 请手动安装 ffmpeg 后重试' }
        $tools = Join-Path $here 'tools'
        if (Test-Path -LiteralPath $tools) { Remove-Item -LiteralPath $tools -Recurse -Force }
        New-Item -ItemType Directory -Force -Path $tools | Out-Null
        Expand-Archive -LiteralPath $zip -DestinationPath $tools -Force
        $target = Join-Path $tools 'ffmpeg\bin'
        New-Item -ItemType Directory -Force -Path $target | Out-Null
        $exe = Get-ChildItem $tools -Recurse -Filter 'ffmpeg.exe' | Select-Object -First 1
        if (-not $exe) { throw '解压后未找到 ffmpeg.exe' }
        Copy-Item (Join-Path $exe.Directory.FullName 'ffmpeg.exe') $target -Force
        Copy-Item (Join-Path $exe.Directory.FullName 'ffprobe.exe') $target -Force
        $ffmpeg = Join-Path $target 'ffmpeg.exe'
        Write-Host "已安装: $ffmpeg"
    } else {
        Write-Host '跳过下载. 请安装 ffmpeg 并加入 PATH, 或把 ffmpeg.exe/ffprobe.exe 放到 tools\ffmpeg\bin\'
    }
}

# 3. 生成 config.json
if ((-not (Test-Path -LiteralPath $cfgPath)) -or $Force) {
    $cfg = Get-Content -LiteralPath $examplePath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($RootDir) { $cfg.rootDir = $RootDir }
    if ($ffmpeg) {
        $cfg.ffmpeg = $ffmpeg
        $cfg.ffprobe = Join-Path (Split-Path $ffmpeg) 'ffprobe.exe'
    }
    $cfg | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $cfgPath -Encoding UTF8
    Write-Host "已写入: $cfgPath"
}

# 4. 计划任务
if (-not $SkipTask) {
    $existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($existing -and -not $Force) {
        Write-Host "计划任务 $TaskName 已存在, 跳过. 如需重建加 -Force"
    } else {
        $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
            -Argument ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $recorder + '"')
        $t1 = New-ScheduledTaskTrigger -Daily -At '21:00'
        $t2 = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
        $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries `
            -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 9)
        $principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" `
            -LogonType Interactive -RunLevel Limited
        Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($t1, $t2) `
            -Settings $settings -Principal $principal -Force `
            -Description '每晚定时录音并出片' | Out-Null
        Write-Host "已注册计划任务: $TaskName (每天 21:00, 登录时补启动)"
    }
}

# 5. 提醒
Write-Host ''
Write-Host '部署完成. 还需要人工确认两件事:'
Write-Host '  1. 麦克风名称: 运行一次 recorder.ps1 -TestMinutes 1, 看 run.log 里选中了哪个设备'
Write-Host '  2. 本机若是仅支持现代待机(S0)的机型, 关屏会导致整机待机, 需要先关闭 Modern Standby'
Write-Host '     参考 docs/design.md 里的注册表说明'
