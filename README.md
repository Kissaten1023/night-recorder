# night-recorder

每晚定时录音，用一张图片作背景，叠一个与真实时间同步的时钟，导出 mp4 存回该素材自己的文件夹。

## 工作流程

| 时刻 | 动作 |
|---|---|
| 21:00 | 计划任务启动，自动选麦克风，开始录制 |
| 每 5 分钟 | ffmpeg 进程内部切一段 WAV，段间零空档 |
| 空闲 5 分钟 | 锁屏并关闭显示器，录音继续 |
| 00:00 起 | 连续 30 分钟低于阈值则提前结束 |
| 03:00 或提前结束 | 拼接音频，模糊背景图，叠时钟，编码 mp4 |
| 出片后 | 若无人使用，60 秒后自动关机 |

## 环境要求

1. Windows 10 或 11
2. ffmpeg 与 ffprobe（install.ps1 可自动下载）
3. 一个可用的录音设备（USB 麦克风最佳）
4. 使用时机器保持开机、插电、盖子打开

### 重要前提: 现代待机机型

很多轻薄本只支持 Modern Standby（S0），这类机器**关闭显示器会让整机进入待机**，录音会被挂起。

判断方法：

```powershell
powercfg /a
```

输出里出现「待机 (S0 低电量待机)」且没有 S3，就是这类机器。

解决办法是关闭 Modern Standby（需要管理员，改完重启）：

```
Windows Registry Editor Version 5.00

[HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Control\Power]
"PlatformAoAcOverride"=dword:00000000
```

撤销就把该值删掉再重启。关闭后系统不再有「睡眠」，只有休眠。

## 安装

```powershell
git clone <本仓库>
cd night-recorder
powershell -ExecutionPolicy Bypass -File install.ps1
```

install.ps1 会依次询问素材根目录、查找或下载 ffmpeg、生成 config.json、注册计划任务 `RecordNightly`

常用参数：

| 参数 | 作用 |
|---|---|
| `-RootDir D:\Videos\rec` | 直接指定素材根目录，跳过询问 |
| `-DownloadFfmpeg` | 不询问，直接下载 ffmpeg |
| `-SkipTask` | 只生成配置，不注册计划任务 |
| `-Force` | 覆盖已有的 config.json 与任务 |

## 手动测试

不占用素材目录，录一分钟即出片：

```powershell
powershell -ExecutionPolicy Bypass -File recorder.ps1 -TestMinutes 1
```

产物在程序目录的 `_test_<时间>\` 下。

## 常见问题

| 现象 | 原因与处理 |
|---|---|
| 录音只有几分钟 | 机器待机了。先按上面「现代待机机型」处理，再看 run.log 里的墙钟时间 |
| 关屏后录音中断 | 同上，S0 机型关屏即待机 |
| 每次都录满，静音规则不触发 | 房间底噪高于 `silenceDb`，用 run.log 里各段 RMS 值重新定阈值 |
| 片尾时钟比真实时间慢几分钟 | 老版本每段重启 ffmpeg 会丢 4 秒。当前版本单进程连续录制，不会出现 |
| 出片后没关机 | 编码完成时空闲不足 `shutdownIfIdleSeconds`，说明当时有人在用 |
| 找不到 ffmpeg | 把 ffmpeg.exe 与 ffprobe.exe 放进 `tools\ffmpeg\bin\`，或在 config.json 写绝对路径 |