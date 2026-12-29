# DTVPlayer — DCDTV330 macOS 客户端

Objective-C + Cocoa 客户端，配合 [`dcdtv330-mac`](../dcdtv330-mac) 用户态驱动，实现：

- 搜索 / 识别 USB 电视棒（cold/warm，自动加载固件）
- 电视台搜台（显示各频点锁定与信号强度 / SNR）
- 保存频道列表（`~/Library/Application Support/DTVPlayer/channels.json`）
- 频道切换与播放
- **FFmpeg 软解码** 视频（RGB 绘制）+ 音频（AudioQueue）

## 依赖

- **macOS 11.0+**（`LSMinimumSystemVersion` / `-mmacosx-version-min=11.0`）
- Xcode Command Line Tools
- [dcdtv330-mac](../dcdtv330-mac)（`make` 生成 `libdcdtv330.a`，同样按 11.0 部署）
- FFmpeg 开发库（Homebrew）：

```bash
brew install ffmpeg pkg-config
```

> 注意：若本机 Homebrew 的 FFmpeg dylib 自身是按更高系统版本编的（链接时会有 `built for newer version` 警告），在 **真正的 macOS 11 机器**上运行还需换用为 11.0 构建的 FFmpeg，或改为静态链接较低版本的 FFmpeg。App/驱动本体的最低系统版本已是 11.0。

## 用 Xcode 打开

```bash
open /Users/chenjian/Documents/Projects/dcdtv330/DTVPlayer/DTVPlayer.xcodeproj
```

在 Xcode 中选择 scheme **DTVPlayer**，按 `⌘R` 运行。  
首次编译会自动先 `make` 旁路工程 `../dcdtv330-mac` 生成 `libdcdtv330.a`。

需已安装 FFmpeg 头文件/库（Homebrew：`brew install ffmpeg`）。工程已配置 `/usr/local` 与 `/opt/homebrew` 搜索路径。

## 命令行构建与运行

```bash
cd /Users/chenjian/Documents/Projects/dcdtv330/dcdtv330-mac && make
cd /Users/chenjian/Documents/Projects/dcdtv330/DTVPlayer && make
open build/DTVPlayer.app
# 或
make run
```

## 使用

1. 插入 DCDTV330  
2. 点击 **搜索电视棒**（cold 时会加载固件并重枚举）  
3. 点击 **搜索电视台**，左侧列表会显示频道、频率、信号%、SNR  
4. 搜台结束后自动保存；也可点 **保存频道**  
5. 选中频道 → **播放**；**上一台 / 下一台** 切换；双击列表项也可播放  

## 目录

```
Sources/          Objective-C 源码
Resources/        频点表 + FX2 固件
Info.plist
Makefile
```

## 说明

- 频点表见 `Resources/Frequencies.json`，可按当地广播修改  
- 解码为 FFmpeg 软件解码，非 VideoToolbox  
- 部分地区标清可能为 AVS 等编码，需 FFmpeg 带对应解码器  
