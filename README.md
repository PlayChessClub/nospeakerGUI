# nospeakerGUI · MIDI 播放器工厂

把 MIDI 变成可以在 MacBook 触控板上演奏的播放器：图形界面、钢琴卷帘预览、
试听、导出，一键编译出可以双击运行的终端播放器。

声音不是从扬声器出来的，是触控板里那颗模拟「咔哒」的触觉马达——玻璃面板每秒震动上千次，
人耳就听见了。灵感来自 os6/nospeaker（MIT，Cody Collier）。

![界面](screenshot.png)

## 它能做什么

- 打开 .mid，自动挑一条旋律轨，也可以手动选；最上面还有「总轨」，把所有乐器并成一条
- 钢琴卷帘预览 + 时间/八度坐标 + 播放头 + 当前音
- 在触控板上试听，可调音量（马达驱动强度）、循环、±5 秒跳转
- 导出：单声部 MIDI、复调总轨 MIDI、payload 文本、Swift 代码块
- 一键生成独立播放器：player + 双击的 .command + 说明，界面是终端里的钢琴卷帘

## 构建

    ./build.sh
    open "MIDI 播放器工厂.app"

构建脚本会用 player-template.swift 生成 app 内的播放器模板。
命令行导出：

    ./MidiStudio --export-midi   in.mid out.mid
    ./MidiStudio --export-merged in.mid out.mid

## 设置项

| 设置 | 作用 |
| --- | --- |
| 复调时保留 | 多个音同时响时留哪个：最高音 / 最低音 / 先出现的 |
| 移调 | 整体升降，±24 半音 |
| 折叠进最响频段 | 按八度折进指定 Hz 区间（触控板约 300–1200 Hz 最干净） |
| 休止阈值 / 最短音 / 同音粘连 | 控制音符切分与合并 |
| 保留开头静音 | 原曲前奏的空白也保留 |

## 限制

- 播放永远单声部：一个马达一次只能发一个音（总轨用 50 ms 网格采样最高音）。
- 走 macOS 私有框架 MultitouchSupport，系统大版本更新可能需要重新适配。
- 生成的播放器需要 Force Touch 触控板（2015 年后的 MacBook 或 Magic Trackpad 2 以上）。

## 许可

本项目 MIT。player-template.swift 的马达调用方式来自 os6/nospeaker（MIT，Cody Collier）；
MIDI 解析与单音化是本仓库自己的实现。
