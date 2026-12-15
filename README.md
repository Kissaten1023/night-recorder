# night-recorder

每晚定时录音，用一张图片作背景，叠一个与真实时间同步的时钟，导出 mp4 存回该素材自己的文件夹。

Windows 专用，PowerShell 5.1 + ffmpeg，无其他依赖。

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

install.ps1 会依次询问素材根目录、查找或下载 ffmpeg、生成 config.json、注册计划任务 `RecordNightly`（每天 21:00，另有登录时补启动）。

常用参数：

| 参数 | 作用 |
|---|---|
| `-RootDir D:\Videos\rec` | 直接指定素材根目录，跳过询问 |
| `-DownloadFfmpeg` | 不询问，直接下载 ffmpeg |
| `-SkipTask` | 只生成配置，不注册计划任务 |
| `-Force` | 覆盖已有的 config.json 与任务 |

## 素材目录约定

```
<rootDir>\
├─ 001\001.jpg     一个文件夹一份素材, 图片名建议与文件夹同名
├─ 002\002.jpg
├─ 003\
├─ run.log         运行日志（程序目录内）
└─ failures.csv    失败记录
```

运行时会按名称排序，取第一个**还没有 mp4** 的文件夹作为当天素材。出片后成片与元数据写回同一文件夹：

```
001\
├─ 001.jpg    素材
├─ 001.mp4    成片
└─ 001.json   时长、结束原因、设备、段数
```

成功一次就换下一份素材；失败的素材会被移入回收站（连续两次失败则保留，等你检查）。

## 主要参数

都在 config.json 里，改完下次运行生效。

| 键 | 默认值 | 说明 |
|---|---|---|
| `rootDir` | 无 | 素材根目录，install.ps1 会写入 |
| `startTime` / `stopTime` | 21:00 / 03:00 | 录制窗口 |
| `devices` | `[]` | 麦克风优先顺序，留空则自动探测全部 |
| `segmentSeconds` | 300 | 分段长度 |
| `silenceDb` | -46 | 静音阈值（RMS），低于它计入静音 |
| `silenceMetric` | mean | 判定用 RMS 还是峰值 |
| `secondsUntilSilence` | 1800 | 连续静音多久提前结束 |
| `blurSigma` | 25 | 背景模糊强度，0 为不模糊 |
| `clockEnabled` | true | 是否叠时钟 |
| `crf` / `fps` | 28 / 5 | 编码质量与帧率 |
| `humFilter` | true | 编码时是否加陷波链去除工频嗡声与高频啸叫 |
| `humFilterBaseHz` | 50 | 工频基频，谐波按它的整数倍生成 |
| `humFilterMaxHz` | 10000 | 陷波覆盖到的最高谐波频率 |
| `humFilterWideHz` | `[6600, 7000, 8000]` | 额外加宽陷波的频点，宽度 200 Hz |
| `shutdownAfterSuccess` | true | 出片后是否关机 |
| `shutdownIfIdleSeconds` | 300 | 空闲多久才允许关机 |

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

## 许可证

脚本部分可自由使用与修改。ffmpeg 为第三方项目，遵循其自身 GPL 许可，不随本仓库分发。
