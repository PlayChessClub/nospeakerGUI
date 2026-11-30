# AGENTS.md

给在这个仓库里干活的 agent（和未来的我）看的说明。

## 这是什么

macOS 图形应用「MIDI 播放器工厂」：打开 MIDI → 选轨道 → 预览/试听 →
在触控板上演奏，并把它编译成一个可以双击运行的终端播放器。

声音来自触控板里的触觉马达（MultitouchSupport 私有框架），不经过扬声器。

## 文件

| 文件 | 作用 |
| --- | --- |
| MidiStudio.swift | 全部源码，单文件：MIDI 解析、单音化、马达驱动、SwiftUI 界面、CLI 导出 |
| player-template.swift | 被拷进 app 的播放器模板；生成播放器时替换其中的 notePayload |
| Info.plist | bundle 信息（图标、版本） |
| build.sh | 编译并组装 MIDI 播放器工厂.app |
| AppIcon.icns / screenshot.png | 图标、界面截图（README 用） |

## 构建与验证

    ./build.sh
    open "MIDI 播放器工厂.app"

改动后最少做这两件事：

1. 编译零错误：./build.sh 输出 built
2. 导出冒烟测试：

    ./MidiStudio --export-midi   some.mid /tmp/a.mid
    ./MidiStudio --export-merged some.mid /tmp/b.mid

生成文件应能被播放器读回（--export-midi 的单声部版本可再次导入验证）。

## 约定

- 不引入第三方依赖；只用 Foundation / AppKit / SwiftUI / 系统私有框架。
- 界面文案用中文，代码注释用中文或英文都行，但保持同一文件内一致。
- 数据格式固定为 midi:毫秒;midi:毫秒;-1:毫秒;，改动它要同步改 player-template.swift。
- 触控板相关的代码要能在没有 Force Touch 的机器上优雅失败（给提示，不崩）。
- 注意：SwiftUI 的 @State 宏在部分命令行工具链下不可用，本仓库统一用 ObservableObject。

## 协作规则（两个 agent 一起干活时）

1. main 是唯一真源。动手前先 git pull --rebase。
2. 各自用自己的分支，改完开 PR；不要直接改 main。
3. 同一时间只让一个 agent 碰同一个文件，冲突以 main 为准。
4. 提交信息写清楚做了什么、谁做的（例如 “dsh: 总轨导出” / “copilot: 修 README 措辞”）。
5. 大改动（换数据格式、动播放器模板）先在 PR 描述里说明影响范围。

## 已知限制

- 播放永远是单声部：一个马达一次一个音；总轨用 50 ms 网格采样最高音。
- “导出 MIDI（总轨·复调）”只保留和弦，不能由播放器播放。
- 私有接口，macOS 大版本更新可能要重新适配。
