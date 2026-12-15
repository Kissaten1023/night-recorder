[CmdletBinding()]
param(
    [string]$ConfigPath,
    [int]$TestMinutes = 0,
    [switch]$Force
)

# 每晚录音并出片的主程序
# 正常模式: 21:00 后启动, 03:00 或连续静音后结束
# 测试模式: -TestMinutes N 立即录指定分钟数, 不占用素材目录

$ErrorActionPreference = 'Stop'
# 任务计划下的控制台默认代码页不是 UTF-8, 不设会把 ffmpeg 输出的中文设备名解成乱码
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}
$here = $PSScriptRoot
if (-not $ConfigPath) { $ConfigPath = Join-Path $here 'config.json' }
if (-not (Test-Path -LiteralPath $ConfigPath)) { throw "找不到配置文件: $ConfigPath, 请先运行 install.ps1" }
$cfg = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json

# 素材根目录由 config.json 的 rootDir 决定
$root = [string]$cfg.rootDir
if (-not $root) { throw 'config.json 未设置 rootDir, 请先运行 install.ps1' }
if (-not (Test-Path -LiteralPath $root)) { New-Item -ItemType Directory -Force -Path $root | Out-Null }

# ffmpeg/ffprobe 查找顺序: 配置路径 -> 脚本目录 tools\ffmpeg\bin -> 系统 PATH
function Resolve-Tool([string]$configured, [string]$name) {
    if ($configured -and (Test-Path -LiteralPath $configured)) { return $configured }
    $local = @(
        (Join-Path $here "tools\ffmpeg\bin\$name.exe"),
        (Join-Path $here "tools\$name.exe")
    )
    foreach ($p in $local) { if (Test-Path -LiteralPath $p) { return $p } }
    $cmd = Get-Command "$name.exe" -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

$FF = Resolve-Tool ([string]$cfg.ffmpeg) 'ffmpeg'
$FP = Resolve-Tool ([string]$cfg.ffprobe) 'ffprobe'
if (-not $FF -or -not $FP) { throw '找不到 ffmpeg 或 ffprobe: 请安装 ffmpeg, 或在 config.json 中填写完整路径' }

$logFile = Join-Path $here 'run.log'
$failFile = Join-Path $root 'failures.csv'

function Log([string]$message) {
    $line = "{0}  {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $message
    Add-Content -LiteralPath $logFile -Value $line -Encoding UTF8
    Write-Host $line
}

function Get-TimeOfDay([string]$s) {
    return [TimeSpan]::Parse($s, [System.Globalization.CultureInfo]::InvariantCulture)
}

# 调用外部程序并收集 stdout+stderr, 避免 NativeCommandError 打断脚本
function Run-Native([string]$exe, [string[]]$arguments) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $raw = & $exe @arguments 2>&1
        $lines = @()
        foreach ($item in $raw) {
            if ($item -is [System.Management.Automation.ErrorRecord]) {
                $lines += $item.Exception.Message
            } else {
                $lines += [string]$item
            }
        }
        return $lines
    } finally {
        $ErrorActionPreference = $old
    }
}

# ---------- 时间窗口 ----------
$now = Get-Date
$start = Get-TimeOfDay $cfg.startTime
$stop = Get-TimeOfDay $cfg.stopTime

if ($TestMinutes -gt 0) {
    $runDate = $now.Date
    $stopAt = (Get-Date).AddMinutes($TestMinutes)
    $silenceFrom = $now.AddYears(1)   # 测试模式不触发静音判定
    Log ("测试模式: 录制 {0} 分钟" -f $TestMinutes)
} else {
    if (-not $Force -and $now.TimeOfDay -lt $start) {
        Log ("不在启动窗口, 当前 {0:HH:mm}, 启动时间 {1:hh\:mm}" -f $now, $start)
        exit 0
    }
    $runDate = $now.Date
    $stopAt = $runDate.AddDays(1).Add($stop)
    $silenceFrom = $runDate.AddDays(1).Add((Get-TimeOfDay $cfg.silenceFrom))
}

# ---------- 单实例 ----------
$lockPath = Join-Path $here 'run.lock'
try {
    $lock = [System.IO.File]::Open($lockPath, 'OpenOrCreate', 'ReadWrite', 'None')
} catch {
    Log '已有实例在运行, 退出'
    exit 0
}

try {
    # ---------- 素材 ----------
    if ($TestMinutes -gt 0) {
        $target = Join-Path $here ('_test_' + (Get-Date -Format 'yyyyMMdd_HHmmss'))
        New-Item -ItemType Directory -Force -Path $target | Out-Null
        $targetObj = Get-Item -LiteralPath $target
        $image = Get-ChildItem -LiteralPath $root -Recurse -Filter *.jpg -File -ErrorAction SilentlyContinue |
                 Sort-Object FullName | Select-Object -First 1
    } else {
        $dirs = Get-ChildItem -LiteralPath $root -Directory |
                Where-Object { $_.Name -match '^\d{3}$' } | Sort-Object Name
        $targetObj = $null
        foreach ($d in $dirs) {
            if (-not (Get-ChildItem -LiteralPath $d.FullName -Filter *.mp4 -File -ErrorAction SilentlyContinue)) {
                $targetObj = $d; break
            }
        }
        if (-not $targetObj) {
            Log '素材已耗尽, 写入 STOP 标记'
            Set-Content -LiteralPath (Join-Path $root 'STOP') -Value 'no material left' -Encoding UTF8
            exit 0
        }
        $image = Get-ChildItem -LiteralPath $targetObj.FullName -Filter *.jpg -File |
                 Sort-Object Name | Select-Object -First 1
        if (-not $image) { Log ("素材目录缺少图片: {0}" -f $targetObj.Name); exit 1 }
        Log ("使用素材 {0}, 图片 {1}" -f $targetObj.Name, $image.Name)
    }

    $base = if ($image) { $image.BaseName } else { 'test' }
    $targetDir = $targetObj.FullName

    # ---------- 磁盘 ----------
    $freeGB = [math]::Round((Get-PSDrive -Name ((Get-Item -LiteralPath $root).PSDrive.Name)).Free / 1GB, 1)
    Log ("磁盘剩余 {0} GB" -f $freeGB)
    if ($freeGB -lt [double]$cfg.minFreeGB) { throw "磁盘空间不足: ${freeGB} GB" }

    # 本机为 Modern Standby, 电池供电时 3 分钟空闲即待机, 会中断录音
    try {
        $bat = Get-CimInstance Win32_Battery -ErrorAction Stop | Select-Object -First 1
        if ($bat -and [int]$bat.BatteryStatus -eq 1) {
            Log '警告: 当前为电池供电, 空闲待机会中断录音'
        }
    } catch { }

    # ---------- 设备选择 ----------
    function Get-AudioDevices {
        $out = Run-Native $FF @('-hide_banner', '-list_devices', 'true', '-f', 'dshow', '-i', 'dummy')
        $list = @()
        foreach ($line in $out) {
            if ($line -match '"(.+)" \(audio\)') {
                $list += [pscustomobject]@{ Name = $Matches[1]; Alt = $null }
            } elseif ($list.Count -gt 0 -and $line -match 'Alternative name "(.+)"') {
                $list[$list.Count - 1].Alt = $Matches[1]
            }
        }
        return $list
    }

    function Measure-Device([string]$devArg, [int]$seconds, [int]$chans) {
        $wav = Join-Path $env:TEMP ('probe_' + [guid]::NewGuid().ToString('N') + '.wav')
        try {
            Run-Native $FF @('-hide_banner', '-loglevel', 'error', '-y', '-f', 'dshow',
                              '-i', ('audio=' + $devArg), '-t', ([string]$seconds),
                              '-ar', ([string]$cfg.sampleRate), '-ac', ([string]$chans),
                              '-c:a', 'pcm_s16le', $wav) | Out-Null
            if (-not (Test-Path $wav)) { return $null }
            $r = Run-Native $FF @('-hide_banner', '-i', $wav, '-af', 'volumedetect', '-f', 'null', '-')
            $mean = $null; $max = $null
            foreach ($l in $r) {
                if ($l -match 'mean_volume:\s*(-?[\d\.]+) dB') { $mean = [double]$Matches[1] }
                if ($l -match 'max_volume:\s*(-?[\d\.]+) dB') { $max = [double]$Matches[1] }
            }
            if ($null -eq $max) { return $null }
            return [pscustomobject]@{ Name = $devArg; Mean = $mean; Max = $max }
        } finally {
            if (Test-Path $wav) { Remove-Item $wav -Force -ErrorAction SilentlyContinue }
        }
    }

    $present = Get-AudioDevices
    $presentNames = @($present | ForEach-Object { $_.Name })
    Log ("可见采集设备: {0}" -f ($presentNames -join ' / '))
    $device = $null
    $devArg = $null
    $channels = [int]$cfg.channels
    # USB 设备优先, 名称变化也能命中; 其余按配置与枚举顺序
    $usbFirst = @($presentNames | Where-Object { $_ -match 'USB' })
    $candidates = @($usbFirst) + @($cfg.devices) + @($presentNames | Where-Object { $cfg.devices -notcontains $_ -and $usbFirst -notcontains $_ })
    foreach ($dev in $candidates) {
        if ($presentNames -notcontains $dev) { continue }
        $obj = $present | Where-Object { $_.Name -eq $dev } | Select-Object -First 1
        $arg = if ($obj -and $obj.Alt) { $obj.Alt } else { $dev }
        $m = Measure-Device $arg ([int]$cfg.probeSeconds) $channels
        if ($null -eq $m -and $channels -ne 1) {
            # 设备不支持立体声时降为单声道
            Log ("{0} 立体声采集失败, 回退单声道" -f $dev)
            $channels = 1
            $m = Measure-Device $arg ([int]$cfg.probeSeconds) $channels
        }
        if ($null -eq $m) { Log ("探测失败: {0}" -f $dev); continue }
        Log ("探测 {0}: mean {1} dB, max {2} dB" -f $dev, $m.Mean, $m.Max)
        if ($m.Max -gt [double]$cfg.probeMinDb) { $device = $dev; $devArg = $arg; break }
        Log ("{0} 无信号, 尝试下一个" -f $dev)
    }
    if (-not $device) { throw '没有可用的麦克风' }
    Log ("使用设备: {0}" -f $device)

    # 测试模式的录音起点以设备就绪时刻为准, 避免自检耗时吃掉录音时长
    if ($TestMinutes -gt 0) { $stopAt = (Get-Date).AddMinutes($TestMinutes) }

    # ---------- 录音 ----------
    # 录音期间阻止系统自动睡眠, 否则会话中断会被判成失败
    $keepAwake = $false
    try {
        Add-Type -Namespace W -Name K32 -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint esFlags);' -ErrorAction Stop
        [void][W.K32]::SetThreadExecutionState([uint32]2147483649)   # ES_CONTINUOUS | ES_SYSTEM_REQUIRED
        $keepAwake = $true
        Log '已锁定系统唤醒状态'
    } catch {
        Log ("唤醒锁设置失败: {0}" -f $_.Exception.Message)
    }

    # 仅在本次运行期间生效的锁屏与息屏, 不修改任何系统设置
    if (-not ('IdleLock' -as [type])) {
        $cs = @'
using System;
using System.Runtime.InteropServices;
public class IdleLock {
    [StructLayout(LayoutKind.Sequential)]
    public struct LASTINPUTINFO { public uint cbSize; public uint dwTime; }
    [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref LASTINPUTINFO plii);
    [DllImport("user32.dll")] static extern bool LockWorkStation();
    [DllImport("user32.dll")] static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam, uint fuFlags, uint uTimeout, out IntPtr lpdwResult);
    [DllImport("kernel32.dll")] static extern uint GetTickCount();
    public static int IdleSeconds() {
        LASTINPUTINFO li = new LASTINPUTINFO();
        li.cbSize = (uint)Marshal.SizeOf(li);
        if (!GetLastInputInfo(ref li)) return 0;
        return (int)((GetTickCount() - li.dwTime) / 1000u);
    }
    public static void Lock() { LockWorkStation(); }
    public static void MonitorOff() {
        IntPtr r;
        SendMessageTimeout((IntPtr)0xffff, 0x0112u, (IntPtr)0xF170, (IntPtr)2, 0x0002u, 1000u, out r);
    }
}
'@
        Add-Type -TypeDefinition $cs -ErrorAction Stop
    }

    # 已在系统层关闭 Modern Standby, 关屏不会再触发待机, 因此可以直接关显示器
    $screenLocked = $false

    $recStart = Get-Date
    $segLen = [int]$cfg.segmentSeconds
    $segs = @()
    $totalSec = 0
    $silenceSec = 0
    $zeroSec = 0
    $ended = 'window'
    $slept = $false

    function Get-AudioDuration([string]$path) {
        $d = Run-Native $FP @('-v', 'error', '-show_entries', 'format=duration', '-of', 'csv=p=0', $path)
        $x = 0.0
        if ([double]::TryParse(($d | Select-Object -First 1), [ref]$x)) { return $x }
        return 0.0
    }
    function Get-AudioVolume([string]$path) {
        $r = Run-Native $FF @('-hide_banner', '-i', $path, '-af', 'volumedetect', '-f', 'null', '-')
        $mean = $null; $max = $null
        foreach ($l in $r) {
            if ($l -match 'mean_volume:\s*(-?[\d\.]+) dB') { $mean = [double]$Matches[1] }
            if ($l -match 'max_volume:\s*(-?[\d\.]+) dB') { $max = [double]$Matches[1] }
        }
        return [pscustomobject]@{ Mean = $mean; Max = $max }
    }

    # 单个 ffmpeg 进程连续录制, 在进程内部按时间切段, 段间没有空档
    $totalWin = [int][math]::Ceiling(($stopAt - (Get-Date)).TotalSeconds)
    if ($totalWin -lt 10) { throw '录音窗口剩余时间不足' }
    $segPattern = Join-Path $targetDir ($base + '_%03d.wav')
    $segLog = Join-Path $targetDir 'seg.log'
    Log ("连续录制开始, 上限 {0} 秒, 每 {1} 秒切段" -f $totalWin, $segLen)
    $segArgs = @('-hide_banner', '-loglevel', 'error', '-y', '-f', 'dshow',
                 '-i', ('audio=' + $devArg),
                 '-ar', ([string]$cfg.sampleRate), '-ac', ([string]$channels), '-c:a', 'pcm_s16le',
                 '-f', 'segment', '-segment_time', ([string]$segLen), '-reset_timestamps', '1',
                 '-t', ([string]$totalWin), $segPattern)
    $sp = Start-Process -FilePath $FF -ArgumentList $segArgs -NoNewWindow -PassThru -RedirectStandardError $segLog

    $done = @{}
    $lastCheck = Get-Date
    $prevIdle = -1
    while (-not $sp.HasExited) {
        Start-Sleep -Seconds 5
        $lockIdle = [int]$cfg.lockIdleSeconds
        if ($lockIdle -gt 0) {
            try {
                $idle = [IdleLock]::IdleSeconds()
                # 记录每次新输入的时刻, 便于事后核对夜间是否有人操作
                if ($prevIdle -ge 120 -and $idle -lt 5) { Log ("输入事件: 空闲 {0} 秒 -> {1} 秒" -f $prevIdle, $idle) }
                $prevIdle = $idle
                if ($idle -ge $lockIdle -and -not $screenLocked) {
                    [IdleLock]::Lock()
                    [IdleLock]::MonitorOff()
                    $screenLocked = $true
                    Log ("空闲 {0} 秒, 已锁屏并关闭显示器" -f $idle)
                } elseif ($idle -lt 30 -and $screenLocked) {
                    $screenLocked = $false
                    Log '检测到输入, 锁屏计时重置'
                }
            } catch { }
        }

        # 每 30 秒检查已完成的段, 用于静音与全零判定
        if (((Get-Date) - $lastCheck).TotalSeconds -ge 30) {
            $lastCheck = Get-Date
            $files = @(Get-ChildItem -LiteralPath $targetDir -Filter ($base + '_*.wav') -File | Sort-Object Name)
            if ($files.Count -ge 2) {
                for ($k = 0; $k -lt $files.Count - 1; $k++) {
                    $f = $files[$k]
                    if ($done.ContainsKey($f.Name)) { continue }
                    $done[$f.Name] = $true
                    $sd = Get-AudioDuration $f.FullName
                    if ($sd -lt 5) { continue }
                    $v = Get-AudioVolume $f.FullName
                    if ($null -ne $v.Mean -and $v.Mean -le [double]$cfg.zeroMeanDb -and $v.Max -le [double]$cfg.zeroMaxDb) { $zeroSec += $sd } else { $zeroSec = 0 }
                    # 静音判定默认用 RMS(mean), 峰值受偶发响动影响太大
                    $silenceValue = if ([string]$cfg.silenceMetric -eq 'max') { $v.Max } else { $v.Mean }
                    if ((Get-Date) -ge $silenceFrom -and $null -ne $silenceValue -and $silenceValue -lt [double]$cfg.silenceDb) { $silenceSec += $sd } else { $silenceSec = 0 }
                    Log ("分段 {0} 完成 {1}s, RMS {2} dB, max {3} dB, 连续静音 {4} 分钟" -f $f.Name, [math]::Round($sd, 0), $v.Mean, $v.Max, [math]::Round($silenceSec / 60, 1))
                    if ($zeroSec -ge [int]$cfg.zeroSeconds) { $ended = 'zero-signal'; break }
                    if ($silenceSec -ge [int]$cfg.secondsUntilSilence) { $ended = 'silence'; break }
                }
            }
            if ($ended -ne 'window') { break }
        }
        if ((Get-Date) -ge $stopAt) { break }
    }

    $wallRun = ((Get-Date) - $recStart).TotalSeconds
    if (-not $sp.HasExited) { try { $sp.Kill() } catch { }; Start-Sleep -Seconds 1 }
    if ($wallRun -gt ($totalWin + 300)) {
        $slept = $true
        Log ("墙钟 {0} 秒, 超过设定 {1} 秒, 疑似系统曾进入待机" -f [math]::Round($wallRun, 0), $totalWin)
    }
    if ($ended -eq 'window' -and ((Get-Date) -lt $stopAt.AddSeconds(-30))) { $ended = 'device-lost' }

    # 汇总实际完成的段, 丢弃不足 5 秒的残段
    $segs = @()
    $totalSec = 0
    $files = @(Get-ChildItem -LiteralPath $targetDir -Filter ($base + '_*.wav') -File | Sort-Object Name)
    foreach ($f in $files) {
        $sd = Get-AudioDuration $f.FullName
        if ($sd -lt 5) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue; continue }
        $segs += $f.FullName
        $totalSec += [int][math]::Round($sd)
    }
    if (Test-Path $segLog) { Get-Content $segLog -Tail 2 | ForEach-Object { Log ("  ffmpeg: " + $_) } }

    Log ("录音结束, 原因 {0}, 总时长 {1} 分钟, 段数 {2}" -f $ended, [math]::Round($totalSec / 60, 1), $segs.Count)

    # ---------- 判定 ----------
    $minTotal = if ($TestMinutes -gt 0) { [math]::Max(10, $TestMinutes * 60 - 5) } else { [int]$cfg.minTotalSeconds }
    $ok = $true
    $reason = ''
    if ($ended -in @('device-lost', 'zero-signal')) { $ok = $false; $reason = $ended }
    if ($totalSec -lt $minTotal) { $ok = $false; $reason = 'too-short' }
    if ($segs.Count -eq 0) { $ok = $false; $reason = 'no-audio' }

    $mp4 = Join-Path $targetDir ($base + '.mp4')
    $merged = Join-Path $targetDir ($base + '.wav')
    $list = Join-Path $targetDir 'list.txt'

    if ($ok) {
        $lines = @($segs | ForEach-Object { "file '" + ($_ -replace '\\', '/') + "'" })
        # 路径含中文, 必须用 UTF-8 无 BOM 写入
        [System.IO.File]::WriteAllLines($list, [string[]]$lines, (New-Object System.Text.UTF8Encoding($false)))
        Log '拼接音频'
        Run-Native $FF @('-hide_banner', '-loglevel', 'error', '-y', '-f', 'concat', '-safe', '0',
                         '-i', $list, '-c:a', 'pcm_s16le', $merged) | Out-Null
        if (-not (Test-Path $merged)) { $ok = $false; $reason = 'concat-failed' }
    }

    # 以音频实际时长截断, -loop 1 下 -shortest 不能精确收敛
    $audioDur = 0
    if ($ok) {
        $ad = Run-Native $FP @('-v', 'error', '-show_entries', 'format=duration', '-of', 'csv=p=0', $merged)
        $audioDur = [double]($ad | Select-Object -First 1)
        if ($audioDur -le 0) { $ok = $false; $reason = 'concat-invalid' }
        else { $audioDur = [math]::Round($audioDur, 2) }
    }

    $src = if ($image) { $image.FullName } else { $null }
    if ($ok -and -not $src) { $ok = $false; $reason = 'no-image' }

    # 背景模糊: 只处理一帧, 编码时仅叠加时钟, 避免逐帧模糊的开销
    $bgImg = $null
    if ($ok) {
        $bgImg = Join-Path $targetDir ($base + '_bg.jpg')
        $blurVf = ("scale={0}:{1}:force_original_aspect_ratio=increase,crop={0}:{1},gblur=sigma={2}") -f $cfg.videoWidth, $cfg.videoHeight, $cfg.blurSigma
        Run-Native $FF @('-hide_banner', '-loglevel', 'error', '-y', '-i', $src, '-vf', $blurVf,
                         '-frames:v', '1', '-q:v', '2', $bgImg) | Out-Null
        if (-not (Test-Path $bgImg)) { $bgImg = $null }
    }

    if ($ok) {
        Log '编码视频'
        if ($bgImg) {
            $encInput = $bgImg
            $vf = 'null'
        } else {
            $encInput = $src
            $vf = ("scale={0}:{1}:force_original_aspect_ratio=decrease,pad={0}:{1}:(ow-iw)/2:(oh-ih)/2,setsar=1") -f $cfg.videoWidth, $cfg.videoHeight
        }

        # 时钟: 以录音起点为基准, 用 pts 展开成 gmtime 时间, 跨零点自动进位
        if ([bool]$cfg.clockEnabled -and $recStart) {
            $offset = [int][math]::Round($recStart.TimeOfDay.TotalSeconds)
            $fontEsc = ([string]$cfg.clockFont) -replace ':', '\:'
            $tpl = "drawtext=fontfile='FONT':text='%{pts\:gmtime\:OFFSET\:%H\\\:%M}':fontcolor=white@0.92:fontsize=SIZE:x=(w-text_w)/2:y=(h-text_h)/2:shadowcolor=black@0.55:shadowx=6:shadowy=6"
            $clockVf = $tpl.Replace('FONT', $fontEsc).Replace('OFFSET', [string]$offset).Replace('SIZE', [string]$cfg.clockFontSize)
            $vf = if ($vf -eq 'null') { $clockVf } else { $vf + ',' + $clockVf }
        }

        $ffArgs = @(
            '-hide_banner', '-loglevel', 'error', '-y',
            '-loop', '1', '-framerate', ([string]$cfg.fps), '-i', $encInput,
            '-i', $merged,
            '-vf', $vf,
            '-c:v', 'libx264', '-preset', [string]$cfg.preset, '-crf', ([string]$cfg.crf), '-tune', 'stillimage',
            '-pix_fmt', 'yuv420p'
        )

        # 工频嗡声与高频啸叫的陷波链, 只在编码阶段应用, 不影响静音判定
        $audioFilters = @()
        if ([bool]$cfg.humFilter) {
            $baseHz = [int]$cfg.humFilterBaseHz
            $maxHz = [int]$cfg.humFilterMaxHz
            $audioFilters += 'highpass=f=120:p=2'
            $audioFilters += ('bandreject=f={0}:width_type=h:width=10' -f $baseHz)
            $audioFilters += ('bandreject=f={0}:width_type=h:width=10' -f ($baseHz * 2))
            for ($h = $baseHz * 3; $h -le $maxHz; $h += $baseHz) {
                $audioFilters += ('bandreject=f={0}:width_type=h:width=12' -f $h)
            }
            foreach ($h in @($cfg.humFilterWideHz)) {
                $audioFilters += ('bandreject=f={0}:width_type=h:width=200' -f [int]$h)
            }
        }
        if ($audioFilters.Count -gt 0) { $ffArgs += @('-af', ($audioFilters -join ',')) }
        $ffArgs += @('-c:a', 'aac', '-b:a', [string]$cfg.audioBitrate, '-t', ([string]$audioDur), $mp4)

        $encLog = Join-Path $targetDir 'encode.log'
        $p = Start-Process -FilePath $FF -ArgumentList $ffArgs -NoNewWindow -PassThru -RedirectStandardError $encLog
        $finished = $p.WaitForExit([int]$cfg.encodeTimeoutMinutes * 60 * 1000)
        if (-not $finished) {
            try { $p.Kill() } catch {}
            $ok = $false; $reason = 'encode-timeout'
        } elseif (-not (Test-Path $mp4)) {
            # 以产物是否存在为准, 不依赖 ExitCode 的可靠性
            $ok = $false; $reason = 'encode-failed'
            if (Test-Path $encLog) { Get-Content $encLog -Tail 3 | ForEach-Object { Log ("  ffmpeg: " + $_) } }
        }
    }

    $dur = 0
    if ($ok) {
        $d = Run-Native $FP @('-v', 'error', '-show_entries', 'format=duration', '-of', 'csv=p=0', $mp4)
        $dur = [double]($d | Select-Object -First 1)
        $size = (Get-Item $mp4).Length
        if ($dur -lt [double]$cfg.minOutputSeconds -or $size -lt [int]$cfg.minOutputBytes) {
            $ok = $false; $reason = 'output-invalid'
        }
    }

    # ---------- 收尾 ----------
    if ($ok) {
        $size = (Get-Item $mp4).Length
        $json = [ordered]@{
            index         = $base
            image         = if ($image) { $image.Name } else { '' }
            device        = $device
            channels      = $channels
            endedAt       = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
            endReason     = $ended
            durationSec   = [int]$totalSec
            segments      = $segs.Count
            outputSeconds = [math]::Round($dur, 1)
            outputBytes   = $size
        }
        $json | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $targetDir ($base + '.json')) -Encoding UTF8
        foreach ($s in $segs) { Remove-Item -LiteralPath $s -Force -ErrorAction SilentlyContinue }
        Remove-Item -LiteralPath $merged -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $list -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $encLog -Force -ErrorAction SilentlyContinue
        if ($bgImg) { Remove-Item -LiteralPath $bgImg -Force -ErrorAction SilentlyContinue }
        Log ("成功: {0}, {1} 秒, {2} MB" -f $mp4, [math]::Round($dur, 1), [math]::Round($size / 1MB, 1))

        # 出片后关机, 仅在无人使用时执行; 测试模式不触发
        if ($TestMinutes -eq 0 -and [bool]$cfg.shutdownAfterSuccess) {
            $idleNow = 0
            try { $idleNow = [IdleLock]::IdleSeconds() } catch { }
            if ($idleNow -ge [int]$cfg.shutdownIfIdleSeconds) {
                $delay = [int]$cfg.shutdownDelaySeconds
                Log ("空闲 {0} 秒, {1} 秒后自动关机, 可用 shutdown /a 取消" -f $idleNow, $delay)
                & shutdown.exe /s /t ([string]$delay) /f /c "nightly recording finished" 2>&1 | Out-Null
            } else {
                Log ("当前有输入, 空闲 {0} 秒, 跳过自动关机" -f $idleNow)
            }
        }
    } else {
        Log ("失败: {0}" -f $reason)
        if (-not (Test-Path $failFile)) { Set-Content -LiteralPath $failFile -Value 'time,folder,endReason,reason' -Encoding UTF8 }
        Add-Content -LiteralPath $failFile -Value ("{0},{1},{2},{3}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $targetObj.Name, $ended, $reason) -Encoding UTF8

        if ($TestMinutes -gt 0) {
            Log '测试目录保留, 便于查看'
        } else {
            # 只统计 72 小时内的真实失败, 排除测试与从未启用的夜晚
            $recent = @()
            if (Test-Path $failFile) {
                $nowT = Get-Date
                $recent = @(Get-Content -LiteralPath $failFile -Encoding UTF8 | Select-Object -Skip 1 | ForEach-Object {
                        $p = $_ -split ','
                        if ($p.Count -lt 4) { return }
                        if ($p[1] -like '_test_*') { return }
                        $ts = [datetime]::MinValue
                        if (-not [datetime]::TryParse($p[0], [ref]$ts)) { return }
                        if (($nowT - $ts).TotalHours -le 72) { $_ }
                    })
            }
            if ($slept) {
                Log '检测到系统待机导致中断, 保留目录待人工检查'
            } elseif ($recent.Count -ge [int]$cfg.consecutiveFailureLimit -and $totalSec -lt $minTotal) {
                Log '连续失败达上限, 保留目录待人工检查'
            } else {
                Log ("移入回收站: {0}" -f $targetDir)
                $shell = New-Object -ComObject Shell.Application
                $item = $shell.Namespace(0).ParseName($targetDir)
                if ($item) { $item.InvokeVerb('delete') } else { Remove-Item -LiteralPath $targetDir -Recurse -Force }
            }
        }
    }
} catch {
    Log ("异常: {0}" -f $_.Exception.Message)
    exit 1
} finally {
    if ($keepAwake) { try { [void][W.K32]::SetThreadExecutionState([uint32]2147483648) } catch {} }
    if ($lock) { $lock.Close(); $lock.Dispose() }
    Remove-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue
}
