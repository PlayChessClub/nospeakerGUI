// badapple.swift — "Bad Apple!!" on a MacBook trackpad's haptic motor, no speakers.
//
// The private MultitouchSupport motor calls are used the same way as in
// nospeaker by Cody Collier (github.com/os6/nospeaker, MIT). The tune is the
// main melody of Bad Apple!! (ZUN / Alstroemeria Records), as note+duration pairs.
//
//   swiftc -O badapple.swift -o badapple
//   ./badapple                  the whole song (3:16)
//   ./badapple --chorus         start at the chorus
//   ./badapple --transpose 12   an octave up
//   ./badapple --help

import Foundation
import Darwin

// MARK: - the motor

let mt = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW)
func sym<T>(_ name: String, _: T.Type) -> T? {
    guard let mt, let p = dlsym(mt, name) else { return nil }
    return unsafeBitCast(p, to: T.self)
}

typealias CreateList = @convention(c) () -> Unmanaged<CFArray>?
typealias GetID = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt64>) -> Int32
typealias IsBuiltIn = @convention(c) (UnsafeMutableRawPointer) -> Bool
typealias ActuatorCreate = @convention(c) (UInt64) -> Unmanaged<CFTypeRef>?
typealias ActuatorOpen = @convention(c) (CFTypeRef) -> Int32
typealias ActuatorClose = @convention(c) (CFTypeRef) -> Int32
typealias ActuationCreate = @convention(c) (CFDictionary, Int32) -> UnsafeMutableRawPointer?
typealias ActuationPlay = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer, UInt32, Float, Float) -> Int32

let createList = sym("MTDeviceCreateList", CreateList.self)
let getID = sym("MTDeviceGetDeviceID", GetID.self)
let isBuiltIn = sym("MTDeviceIsBuiltIn", IsBuiltIn.self)
let actuatorCreate = sym("MTActuatorCreateFromDeviceID", ActuatorCreate.self)
let actuatorOpen = sym("MTActuatorOpen", ActuatorOpen.self)
let actuatorClose = sym("MTActuatorClose", ActuatorClose.self)
let actuationCreate = sym("MTActuationCreateFromDictionary", ActuationCreate.self)
let actuationPlay = sym("MTActuationActuate", ActuationPlay.self)

var motor: CFTypeRef?
var motorPointer: UnsafeMutableRawPointer?
var actuations = 0

func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(("\n  " + message + "\n\n").data(using: .utf8)!)
    exit(code)
}

var preferExternal = false

func openMotor() -> CFTypeRef {
    guard let createList, let getID, let actuatorCreate, let actuatorOpen,
          actuationCreate != nil, actuationPlay != nil else {
        fail("This macOS doesn't expose the trackpad functions this needs (macOS 12–27 expected).")
    }
    guard let list = createList()?.takeRetainedValue(), CFArrayGetCount(list) > 0 else {
        fail("No trackpad found. This needs Force Touch: a MacBook from 2015 on, or a Magic Trackpad 2 or newer.")
    }
    var ids: [(id: UInt64, builtIn: Bool)] = []
    for i in 0..<CFArrayGetCount(list) {
        guard let raw = CFArrayGetValueAtIndex(list, i) else { continue }
        let dev = UnsafeMutableRawPointer(mutating: raw)
        var id: UInt64 = 0
        if getID(dev, &id) == 0 { ids.append((id, isBuiltIn?(dev) ?? false)) }
    }
    if preferExternal { ids = ids.filter { !$0.builtIn } }
    for d in ids.sorted(by: { $0.builtIn && !$1.builtIn }) {
        if let ref = actuatorCreate(d.id)?.takeRetainedValue(), actuatorOpen(ref) == 0 { return ref }
    }
    fail("Found a trackpad, but it has no haptic motor (Force Touch), so it can't make sound.")
}

var volume: Float = 1.0

func play(_ tones: [(hz: Double, amp: Double)], ms: Double, level: Float) {
    guard let motorPointer, !tones.isEmpty else { return }
    let sum = max(tones.reduce(0) { $0 + $1.amp }, 0.0001)
    let shape: [String: Any] = [
        "BaseWaveform": ["Type": "Gaussian", "Amplitude": 0.0, "DurationMS": ms],
        "Tones": tones.map { t in ["Type": "Sine", "Amplitude": t.amp / sum, "DurationMS": ms, "DelayMS": 0.0, "FrequencykHz": t.hz / 1000] as [String: Any] },
    ]
    guard let act = actuationCreate!(shape as CFDictionary, 0) else { return }
    _ = actuationPlay!(act, motorPointer, 0, min(1, max(0, level * volume)), 0)
    Unmanaged<AnyObject>.fromOpaque(act).release()
    actuations += 1
}

// MARK: - clock and song position

var timebase = mach_timebase_info_data_t()
mach_timebase_info(&timebase)
let ticksPerSecond = 1e9 * Double(timebase.denom) / Double(timebase.numer)
let bootTime = mach_absolute_time()
func now() -> Double { Double(mach_absolute_time() - bootTime) / ticksPerSecond }

var stopRequested = false
var quitRequested = false
var looping = false

struct Note { var midi: Int; var seconds: Double }

func noteName(_ m: Int) -> String {
    let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
    return names[((m % 12) + 12) % 12] + String(m / 12 - 1)
}
func hz(_ m: Int) -> Double { 440 * pow(2, Double(m - 69) / 12) }

var mel: [Note] = []
var starts: [Double] = []
var songLength = 0.0
var lowPitch = 48
var highPitch = 84

func parseTune(_ payload: String, transpose: Int) {
    for tok in payload.split(separator: ";") where !tok.isEmpty {
        let parts = tok.split(separator: ":")
        guard parts.count == 2, let m = Int(parts[0]), let ms = Double(parts[1]) else { continue }
        mel.append(Note(midi: m < 0 ? -1 : m + transpose, seconds: ms / 1000))
    }
    var acc = 0.0
    for n in mel { starts.append(acc); acc += n.seconds }
    songLength = acc
    let pitches = mel.map { $0.midi }.filter { $0 >= 0 }
    let sorted = pitches.sorted()
    if !sorted.isEmpty {
        lowPitch = sorted[max(0, sorted.count * 2 / 100)]
        highPitch = sorted[min(sorted.count - 1, sorted.count * 99 / 100)]
    }
}

struct Section { var note: Int; var name: String }
var sections: [Section] = []

func sectionName(at pos: Double) -> String {
    var name = sections.first?.name ?? ""
    for s in sections where s.note < mel.count && starts[s.note] <= pos { name = s.name }
    return name
}

// MARK: - transport

var speed = 1.0
var songAnchor = 0.0
var pausedAt: Double?
var pausedTotal = 0.0

func songPosition() -> Double {
    let base = (pausedAt ?? now()) - songAnchor - pausedTotal
    return max(0, base * speed)
}
func rebase(to pos: Double) {
    songAnchor = (pausedAt ?? now()) - pausedTotal - pos / speed
}
func isPaused() -> Bool { pausedAt != nil }
func togglePause() {
    if pausedAt == nil { pausedAt = now() }
    else if let t = pausedAt { pausedTotal += now() - t; pausedAt = nil }
}
func jump(by delta: Double) {
    rebase(to: min(max(0, songLength - 0.2), max(0, songPosition() + delta)))
}

// MARK: - the terminal

var savedTermios = termios()
var screenTaken = false
var useTUI = false
let outFD: Int32 = STDOUT_FILENO

func writeOut(_ s: String) {
    let bytes = Array(s.utf8)
    bytes.withUnsafeBytes { buf in
        var off = 0
        while off < bytes.count {
            let n = write(outFD, buf.baseAddress! + off, bytes.count - off)
            if n <= 0 { break }
            off += n
        }
    }
}

func termSize() -> (w: Int, h: Int) {
    var ws = winsize()
    if ioctl(outFD, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0 { return (Int(ws.ws_col), Int(ws.ws_row)) }
    let env = ProcessInfo.processInfo.environment
    let c = Int(env["COLUMNS"] ?? "") ?? 80
    let r = Int(env["LINES"] ?? "") ?? 24
    return (c, r)
}

func takeScreen() {
    tcgetattr(STDIN_FILENO, &savedTermios)
    var t = savedTermios
    t.c_lflag &= ~tcflag_t(ICANON | ECHO)
    withUnsafeMutableBytes(of: &t.c_cc) { raw in
        raw[16] = 0
        raw[17] = 0
    }
    tcsetattr(STDIN_FILENO, TCSANOW, &t)
    screenTaken = true
    writeOut("\u{1B}[?1049h\u{1B}[?25l\u{1B}[2J")
}

func leaveScreen() {
    guard screenTaken else { return }
    screenTaken = false
    writeOut("\u{1B}[0m\u{1B}[?25h\u{1B}[?1049l")
    tcsetattr(STDIN_FILENO, TCSANOW, &savedTermios)
}

func paint(_ lines: [String]) {
    var s = "\u{1B}[H"
    for (i, line) in lines.enumerated() { s += "\u{1B}[\(i + 1);1H" + line + "\u{1B}[K" }
    writeOut(s)
}

func ink(_ color: UInt8, _ text: String) -> String {
    "\u{1B}[38;5;\(color)m" + text + "\u{1B}[0m"
}
func bold(_ text: String) -> String { "\u{1B}[1m" + text + "\u{1B}[0m" }
func mmss(_ t: Double) -> String { String(format: "%d:%02d", Int(max(0, t)) / 60, Int(max(0, t)) % 60) }
func pad(_ s: String, _ n: Int) -> String {
    s.count >= n ? String(s.prefix(n)) : s + String(repeating: " ", count: n - s.count)
}
func padLeft(_ s: String, _ n: Int) -> String {
    s.count >= n ? String(s.prefix(n)) : String(repeating: " ", count: n - s.count) + s
}

// MARK: - drawing

func indexAt(_ t: Double) -> Int {
    var lo = 0, hi = mel.count - 1
    while lo < hi {
        let mid = (lo + hi + 1) / 2
        if starts[mid] <= t { lo = mid } else { hi = mid - 1 }
    }
    return max(0, min(mel.count - 1, lo))
}

func currentNote(at pos: Double) -> Note? {
    guard !mel.isEmpty else { return nil }
    let i = indexAt(pos)
    let n = mel[i]
    return n.midi >= 0 && pos < starts[i] + n.seconds ? n : nil
}

func frameLines() -> [String] {
    let size = termSize()
    let w = max(64, size.w - 1)
    let h = max(18, size.h)
    let pos = songPosition()
    var lines: [String] = []

    lines.append("  " + bold(ink(213, "♪ ♫  BAD APPLE !!")) + ink(241, "   ·   trackpad edition   ·   no speakers"))
    lines.append(ink(237, "  " + String(repeating: "─", count: max(20, w - 4))))

    let note = currentNote(at: pos)
    var nowLine = "   "
    if let n = note {
        let inside = max(0, pos - starts[indexAt(pos)])
        let frac = min(1, inside / max(0.01, n.seconds))
        let cells = 10
        let filled = Int((frac * Double(cells)).rounded())
        let bar = String(repeating: "▮", count: max(0, filled)) + String(repeating: "▯", count: max(0, cells - filled))
        nowLine += ink(252, pad(noteName(n.midi), 3)) + " " + ink(245, padLeft("\(Int(hz(n.midi).rounded())) Hz", 7))
        nowLine += "   " + ink(45, bar)
    } else {
        nowLine += ink(241, "—") + "        " + ink(240, "rest")
    }
    nowLine += "   " + ink(252, mmss(pos)) + ink(240, " / " + mmss(songLength))
    nowLine += "   " + ink(109, sectionName(at: pos))
    nowLine += "   " + (isPaused() ? ink(203, "❚❚ paused") : ink(114, "▶ playing"))
    if speed != 1.0 { nowLine += ink(245, "  \(String(format: "%.2f", speed))×") }
    lines.append(nowLine)
    lines.append(ink(237, "  " + String(repeating: "─", count: max(20, w - 4))))

    // piano roll
    let rows = max(6, min(18, h - 12))
    let cols = max(24, w - 9)
    let span = 8.0
    let head = 0.34
    let t0 = pos - span * head
    let pitchSpan = Double(highPitch - lowPitch + 1)

    var level = [UInt8](repeating: 0, count: rows * cols)
    var color = [UInt8](repeating: 0, count: rows * cols)
    var i = mel.isEmpty ? 0 : indexAt(t0)
    while i < mel.count && starts[i] < t0 + span {
        let n = mel[i]
        if n.midi >= 0 {
            let s = starts[i] - t0
            var c0 = Int(s / span * Double(cols))
            var c1 = Int((s + n.seconds) / span * Double(cols))
            if c1 <= c0 { c1 = c0 + 1 }
            c0 = max(0, c0)
            c1 = min(cols, c1)
            let r = Int((Double(highPitch - n.midi) / pitchSpan) * Double(rows))
            let rr = min(rows - 1, max(0, r))
            let tint = UInt8(min(213, 45 + (n.midi - lowPitch) * 3))
            if c0 < c1 {
                for c in c0..<c1 {
                    level[rr * cols + c] = 255
                    color[rr * cols + c] = tint
                }
            }
        }
        i += 1
    }

    let playhead = Int(head * Double(cols))
    var activeRow = -1
    if let n = note {
        activeRow = min(rows - 1, max(0, Int((Double(highPitch - n.midi) / pitchSpan) * Double(rows))))
    }
    for r in 0..<rows {
        let topPitch = highPitch - Int(Double(r) / Double(rows) * pitchSpan)
        let marker = r == activeRow ? ink(213, "▸") : " "
        let label = r == activeRow ? ink(252, padLeft(noteName(topPitch), 3)) : ink(240, padLeft(noteName(topPitch), 3))
        var line = "  " + marker + label + ink(240, " ┤")
        var run = ""
        var runColor: UInt8 = 0
        for c in 0..<cols {
            let k = r * cols + c
            if level[k] > 0 {
                if color[k] != runColor, !run.isEmpty {
                    line += ink(runColor, run); run = ""
                }
                runColor = color[k]
                run += "█"
            } else if c == playhead {
                if !run.isEmpty { line += ink(runColor, run); run = "" }
                line += ink(238, "│")
            } else {
                if !run.isEmpty { line += ink(runColor, run); run = "" }
                line += " "
            }
        }
        if !run.isEmpty { line += ink(runColor, run) }
        lines.append(line)
    }

    lines.append(ink(238, "     └" + String(repeating: "─", count: cols)))
    var axis = [Character](repeating: " ", count: cols)
    let leftLabel = String(format: "%.0fs", -span * head)
    let midLabel = "▲ now"
    let rightLabel = String(format: "+%.0fs", span * (1 - head))
    for (i, ch) in leftLabel.enumerated() where i < cols { axis[i] = ch }
    let midStart = min(cols - midLabel.count, max(0, playhead - midLabel.count / 2))
    for (i, ch) in midLabel.enumerated() where midStart + i < cols { axis[midStart + i] = ch }
    let rightStart = max(0, cols - rightLabel.count)
    for (i, ch) in rightLabel.enumerated() where rightStart + i < cols { axis[rightStart + i] = ch }
    lines.append(ink(240, "      " + String(axis)))

    let pct = songLength > 0 ? min(1, pos / songLength) : 0
    let cells = 10
    let filled = Int((pct * Double(cells)).rounded())
    let overall = String(repeating: "▮", count: max(0, filled)) + String(repeating: "▯", count: max(0, cells - filled))
    lines.append("   " + ink(245, "song") + "  " + ink(45, overall) + "  " + ink(240, padLeft("\(Int(pct * 100))%", 4)))

    lines.append("   " + ink(240, "space pause · ← → seek 5s · s speed · r restart · q quit"))
    return lines
}

var lastPlainDraw = -1.0
func renderPlain() {
    let t = now()
    if t - lastPlainDraw < 0.5 { return }
    lastPlainDraw = t
    let pos = songPosition()
    let n = currentNote(at: pos)
    let label = n.map { noteName($0.midi) + " " + String(Int(hz($0.midi).rounded())) + "Hz" } ?? "rest"
    print("\r   ♪ " + pad(label, 12) + mmss(pos) + " / " + mmss(songLength) + "   ", terminator: "")
    fflush(stdout)
}

// MARK: - keys

func startKeys() {
    guard useTUI else { return }
    let forward = Thread {
        var b = [UInt8](repeating: 0, count: 1)
        while !quitRequested {
            let n = read(STDIN_FILENO, &b, 1)
            if n <= 0 { usleep(10_000); continue }
            switch b[0] {
            case 0x20:
                togglePause()
            case 0x71, 0x51, 0x03:
                quitRequested = true
            case 0x73, 0x53:
                let p = songPosition()
                speed = speed >= 1.75 ? 0.5 : speed + 0.25
                rebase(to: p)
            case 0x72, 0x52:
                rebase(to: 0)
            case 0x1B:
                var b2 = [UInt8](repeating: 0, count: 1)
                var b3 = [UInt8](repeating: 0, count: 1)
                if read(STDIN_FILENO, &b2, 1) > 0 && b2[0] == 0x5B && read(STDIN_FILENO, &b3, 1) > 0 {
                    if b3[0] == 0x44 { jump(by: -5) }
                    if b3[0] == 0x43 { jump(by: 5) }
                }
            default:
                break
            }
        }
    }
    forward.stackSize = 1 << 19
    forward.start()
}

// MARK: - the engine

var lastFrame = -1.0

func runSong() {
    var idx = 0
    var slotNote = -1
    var slot = -1
    while !quitRequested && !stopRequested {
        let pos = songPosition()
        if pos >= songLength {
            if looping {
                rebase(to: 0)
                idx = 0
                slotNote = -1
                continue
            }
            break
        }
        while idx + 1 < starts.count && starts[idx + 1] <= pos { idx += 1 }
        while idx > 0 && starts[idx] > pos { idx -= 1 }

        let n = mel[idx]
        if n.midi >= 0 && pos >= starts[idx] {
            let age = pos - starts[idx]
            if age < n.seconds {
                let target = hz(n.midi)
                var f = target
                if idx > 0, mel[idx - 1].midi >= 0, age < 0.04 {
                    let from = hz(mel[idx - 1].midi)
                    f = from * pow(target / from, age / 0.04)
                }
                if n.seconds > 0.26 && age > 0.18 {
                    let depth = 0.16 * min(1, (age - 0.18) / 0.22)
                    f *= pow(2, depth * sin(2 * Double.pi * 5.5 * age) / 12)
                }
                let seg = max(1, (0.045 * f).rounded()) / f
                let s = Int(age / seg)
                if idx != slotNote || s != slot {
                    var level = 0.92
                    if s == 0 { level = 0.999 }
                    if age + seg > n.seconds { level = 0.7 }
                    play([(f, 1)], ms: seg * 1000, level: Float(level))
                    slot = s
                    slotNote = idx
                }
            }
        }

        let t = now()
        let interval = isPaused() ? 0.25 : 0.066
        if t - lastFrame > interval {
            lastFrame = t
            if useTUI { paint(frameLines()) } else { renderPlain() }
        }
        usleep(useTUI ? 3000 : 6000)
    }
    if useTUI { paint(frameLines()) } else { print("") }
}

// MARK: - the tune data


let notePayload = [
    "60:217.39;62:217.39;63:217.39;65:217.39;67:326.09;-1:108.7;72:217.39;70:217.39;67:434.78;60:434.78;67:217.39;65:217.39;63:217.39;62:217.39;60:217.39;62:217.39;63:217.39;65:217.39;67:434.78;65:217.39;63:217.39;62:217.39;60:217.39;62:217.39;63:217.39;62:217.39;60:217.39;59:217.39;62:217.39;60:217.39;62:217.39;63:217.39;65:217.39;67:326.09;-1:108.7;72:217.39;70:217.39;67:434.78;60:434.78;67:217.39;65:217.39;63:217.39;62:217.39;60:217.39;62:217.39;63:217.39;65:217.39;67:434.78;65:217.39;63:217.39;62:217.39;-1:217.39;63:434.78;65:217.39;-1:217.39;67:434.78;72:217.39;74:217.39;75:217.39;77:217.39;79:434.78;84:217.39;82:217.39;79:434.78;72:434.78;79:217.39;77:217.39;75:217.39;74:217.39;72:217.39;74:217.39;75:217.39;77:217.39;79:434.78;77:217.39;75:217.39;74:217.39;72:217.39;74:217.39;75:217.39;74:217.39;72:217.39;71:217.39;74:217.39;72:217.39;74:217.39;75:217.39;77:217.39;79:434.78;84:217.39;82:217.39;79:434.78;72:434.78;79:217.39;77:217.39;75:217.39;74:217.39;72:217.39;74:217.39;75:217.39;77:217.39;79:434.78;77:217.39;75:217.39;74:217.39;-1:217.39;75:434.78;77:434.78;79:434.78;82:217.39;84:217.39;79:217.39;77:217.39;79:434.78;77:217.39;79:217.39;82:217.39;84:217.39;79:217.39;77:217.39;79:434.78;77:217.39;79:217.39;77:217.39;75:217.39;74:217.39;70:217.39;72:434.78;70:217.39;72:217.39;74:217.39;75:217.39;77:217.39;79:217.39;72:434.78;79:217.39;82:217.39;82:217.39;84:217.39;79:217.39;",
    "77:217.39;79:434.78;77:217.39;79:217.39;82:217.39;84:217.39;79:217.39;77:217.39;79:434.78;77:217.39;79:217.39;77:217.39;75:217.39;74:217.39;70:217.39;72:434.78;70:217.39;72:217.39;74:217.39;75:217.39;77:217.39;79:217.39;72:434.78;79:217.39;82:217.39;82:217.39;84:217.39;79:217.39;77:217.39;79:434.78;77:217.39;79:217.39;82:217.39;84:217.39;79:217.39;77:217.39;79:434.78;77:217.39;79:217.39;77:217.39;75:217.39;74:217.39;70:217.39;72:434.78;70:217.39;72:217.39;74:217.39;75:217.39;77:217.39;79:217.39;72:434.78;79:217.39;82:217.39;82:217.39;84:217.39;79:217.39;77:217.39;79:434.78;77:217.39;79:217.39;82:217.39;84:217.39;79:217.39;77:217.39;79:434.78;84:217.39;86:217.39;87:217.39;86:217.39;84:217.39;82:217.39;79:434.78;77:217.39;79:217.39;77:217.39;75:217.39;74:217.39;70:217.39;72:434.78;79:217.39;82:217.39;82:217.39;84:217.39;79:217.39;77:217.39;79:434.78;77:217.39;79:217.39;82:217.39;84:217.39;79:217.39;77:217.39;79:434.78;77:217.39;79:217.39;77:217.39;75:217.39;74:217.39;70:217.39;72:434.78;70:217.39;72:217.39;74:217.39;75:217.39;77:217.39;79:217.39;72:434.78;79:217.39;82:217.39;82:217.39;84:217.39;79:217.39;77:217.39;79:434.78;77:217.39;79:217.39;82:217.39;84:217.39;79:217.39;77:217.39;79:434.78;77:217.39;79:217.39;77:217.39;75:217.39;74:217.39;70:217.39;72:434.78;70:217.39;72:217.39;74:217.39;75:217.39;77:217.39;79:217.39;72:434.78;79:217.39;82:217.39;82:217.39;84:217.39;79:217.39;",
    "77:217.39;79:434.78;77:217.39;79:217.39;82:217.39;84:217.39;79:217.39;77:217.39;79:434.78;77:217.39;79:217.39;77:217.39;75:217.39;74:217.39;70:217.39;72:434.78;70:217.39;72:217.39;74:217.39;75:217.39;77:217.39;79:217.39;72:434.78;79:217.39;82:217.39;82:217.39;84:217.39;79:217.39;77:217.39;79:434.78;77:217.39;79:217.39;82:217.39;84:217.39;79:217.39;77:217.39;79:434.78;84:217.39;86:217.39;87:217.39;86:217.39;84:217.39;82:217.39;79:434.78;77:217.39;79:217.39;77:217.39;75:217.39;74:217.39;70:217.39;72:652.17;-1:434.78;84:217.39;82:108.7;84:217.39;84:217.39;82:108.7;84:108.7;84:217.39;82:108.7;84:108.7;84:217.39;82:108.7;84:108.7;82:108.7;84:108.7;82:108.7;84:108.7;82:108.7;84:217.39;87:217.39;84:108.7;82:217.39;84:217.39;84:108.7;84:217.39;-1:108.7;60:108.7;63:108.7;65:108.7;67:434.78;66:217.39;67:217.39;66:108.7;66:217.39;65:108.7;65:217.39;63:217.39;58:163.04;-1:163.04;63:163.04;-1:163.04;60:326.09;72:108.7;84:108.7;72:108.7;82:108.7;72:108.7;79:108.7;72:108.7;78:108.7;72:108.7;77:108.7;72:108.7;75:217.39;70:108.7;72:108.7;75:108.7;75:108.7;72:108.7;70:108.7;75:108.7;75:108.7;72:108.7;70:108.7;75:217.39;77:108.7;-1:108.7;75:217.39;70:217.39;72:217.39;67:108.7;70:108.7;72:163.04;75:108.7;67:54.35;70:54.35;72:54.35;75:108.7;77:108.7;70:54.35;72:54.35;75:54.35;77:108.7;79:108.7;72:54.35;75:54.35;77:54.35;79:108.7;82:108.7;72:54.35;75:54.35;77:54.35;82:108.7;84:108.7;77:54.35;",
    "79:54.35;82:54.35;84:108.7;87:54.35;79:54.35;82:54.35;84:54.35;87:108.7;91:54.35;96:54.35;99:54.35;103:163.04;-1:326.09;60:217.39;62:217.39;63:217.39;65:217.39;67:326.09;-1:108.7;72:217.39;70:217.39;67:434.78;60:434.78;67:217.39;65:217.39;63:217.39;62:217.39;60:217.39;62:217.39;63:217.39;65:217.39;67:434.78;65:217.39;63:217.39;62:217.39;60:217.39;62:217.39;63:217.39;62:217.39;60:217.39;59:217.39;62:217.39;60:217.39;62:217.39;63:217.39;65:217.39;67:326.09;-1:108.7;72:217.39;70:217.39;67:434.78;60:434.78;67:217.39;65:217.39;63:217.39;62:217.39;60:217.39;62:217.39;63:217.39;65:217.39;67:434.78;65:217.39;63:217.39;62:217.39;-1:217.39;63:434.78;65:217.39;-1:217.39;67:434.78;72:217.39;74:217.39;75:217.39;77:217.39;79:434.78;84:217.39;82:217.39;79:434.78;72:434.78;79:217.39;77:217.39;75:217.39;74:217.39;72:217.39;74:217.39;75:217.39;77:217.39;79:434.78;77:217.39;75:217.39;74:217.39;72:217.39;74:217.39;75:217.39;74:217.39;72:217.39;71:217.39;74:217.39;72:217.39;74:217.39;75:217.39;77:217.39;79:434.78;84:217.39;82:217.39;79:434.78;72:434.78;79:217.39;77:217.39;75:217.39;74:217.39;72:217.39;74:217.39;75:217.39;77:217.39;79:434.78;77:217.39;75:217.39;74:217.39;-1:217.39;75:434.78;77:434.78;79:434.78;82:217.39;84:217.39;79:217.39;77:217.39;79:434.78;77:217.39;79:217.39;82:217.39;84:217.39;79:217.39;77:217.39;79:434.78;77:217.39;79:217.39;77:217.39;75:217.39;74:217.39;70:217.39;72:434.78;",
    "70:217.39;72:217.39;74:217.39;75:217.39;77:217.39;79:217.39;72:434.78;79:217.39;82:217.39;82:217.39;84:217.39;79:217.39;77:217.39;79:434.78;77:217.39;79:217.39;82:217.39;84:217.39;79:217.39;77:217.39;79:434.78;77:217.39;79:217.39;77:217.39;75:217.39;74:217.39;70:217.39;72:434.78;70:217.39;72:217.39;74:217.39;75:217.39;77:217.39;79:217.39;72:434.78;79:217.39;82:217.39;82:217.39;84:217.39;79:217.39;77:217.39;79:434.78;77:217.39;79:217.39;82:217.39;84:217.39;79:217.39;77:217.39;79:434.78;77:217.39;79:217.39;77:217.39;75:217.39;74:217.39;70:217.39;72:434.78;70:217.39;72:217.39;74:217.39;75:217.39;77:217.39;79:217.39;72:434.78;79:217.39;82:217.39;82:217.39;84:217.39;79:217.39;77:217.39;79:434.78;77:217.39;79:217.39;82:217.39;84:217.39;79:217.39;77:217.39;79:434.78;84:217.39;86:217.39;87:217.39;86:217.39;84:217.39;82:217.39;79:434.78;77:217.39;79:217.39;77:217.39;75:217.39;74:217.39;70:217.39;72:434.78;80:217.39;83:217.39;83:217.39;85:217.39;80:217.39;78:217.39;80:434.78;78:217.39;80:217.39;83:217.39;85:217.39;80:217.39;78:217.39;80:434.78;78:217.39;80:217.39;78:217.39;76:217.39;75:217.39;71:217.39;73:434.78;71:217.39;73:217.39;75:217.39;76:217.39;78:217.39;80:217.39;73:434.78;80:217.39;83:217.39;83:217.39;85:217.39;80:217.39;78:217.39;80:434.78;78:217.39;80:217.39;83:217.39;85:217.39;80:217.39;78:217.39;80:434.78;78:217.39;80:217.39;78:217.39;76:217.39;75:217.39;71:217.39;73:434.78;",
    "71:217.39;73:217.39;75:217.39;76:217.39;78:217.39;80:217.39;73:434.78;80:217.39;83:217.39;83:217.39;85:217.39;80:217.39;78:217.39;80:434.78;78:217.39;80:217.39;83:217.39;85:217.39;80:217.39;78:217.39;80:434.78;78:217.39;80:217.39;78:217.39;76:217.39;75:217.39;71:217.39;73:434.78;71:217.39;73:217.39;75:217.39;76:217.39;78:217.39;80:217.39;73:434.78;80:217.39;83:217.39;83:217.39;85:217.39;80:217.39;78:217.39;80:434.78;78:217.39;80:217.39;83:217.39;85:217.39;80:217.39;78:217.39;80:434.78;85:217.39;87:217.39;88:217.39;87:217.39;85:217.39;83:217.39;80:434.78;78:217.39;80:217.39;78:217.39;76:217.39;75:217.39;71:217.39;73:869.57;83:217.39;85:217.39;80:217.39;78:217.39;80:434.78;78:217.39;80:217.39;78:652.17;-1:108.7;83:54.35;87:54.35;90:434.78;85:217.39;87:217.39;88:217.39;87:217.39;85:217.39;83:217.39;80:434.78;78:217.39;80:217.39;78:434.78;83:434.78;100:108.7;99:108.7;97:108.7;95:108.7;92:108.7;95:108.7;90:217.39;83:217.39;85:217.39;80:217.39;78:217.39;80:434.78;78:217.39;80:217.39;83:217.39;85:217.39;80:217.39;78:217.39;80:434.78;85:217.39;87:217.39;88:217.39;87:217.39;85:217.39;83:217.39;80:434.78;78:217.39;80:217.39;78:217.39;80:217.39;78:108.7;80:108.7;88:108.7;87:108.7;-1:108.7;83:108.7;88:108.7;95:108.7;-1:108.7;95:108.7;100:108.7;102:652.17;-1:869.57;",
].joined()


// MARK: - command line

var args = Array(CommandLine.arguments.dropFirst())
if args.contains("--help") || args.contains("-h") {
    print("""
    badapple · Bad Apple!! on a trackpad's haptic motor, with a terminal UI

      badapple                     full screen: piano roll, seek, pause
      badapple --chorus            start at the chorus
      badapple --transpose 12      shift by semitones (+ brighter, - darker)
      badapple --speed 1.25        start faster
      badapple --volume 0.6        quieter (0 – 1, default 1)
      badapple --loop              repeat until you quit
      badapple --plain             plain text, no full screen
      badapple --preview           draw one frame and exit (nothing plays)
      badapple --external          play through a Magic Trackpad

    Keys: space pause · ← → seek 5 s · s speed · r restart · q quit
    Mute the Mac: this still plays. Put the laptop on a table, hands off the glass.
    """)
    exit(0)
}

var transpose = 0
var startSpeed = 1.0

func takeValue(_ flag: String) -> String? {
    guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
    let v = args[i + 1]
    args.removeSubrange(i...(i + 1))
    return v
}

if let v = takeValue("--transpose") {
    guard let n = Int(v) else { fail("--transpose needs a semitone count, like 12 or -5.", code: 64) }
    transpose = n
}
if let v = takeValue("--volume") {
    guard let level = Float(v), level >= 0, level <= 1 else { fail("--volume needs a number between 0 and 1.", code: 64) }
    volume = level
}
if let v = takeValue("--speed") {
    guard let s = Double(v), s > 0 else { fail("--speed needs a number above 0.", code: 64) }
    startSpeed = s
}

let plainMode = args.contains("--plain")
let preview = args.contains("--preview")
preferExternal = args.contains("--external")
let fromChorus = args.contains("--chorus")
looping = args.contains("--loop")
args.removeAll { $0 == "--plain" || $0 == "--preview" || $0 == "--external" || $0 == "--chorus" || $0 == "--loop" }
if let unknown = args.first(where: { $0.hasPrefix("-") }) {
    fail("\"\(unknown)\" isn't an option. Try --help.", code: 64)
}

signal(SIGINT) { _ in quitRequested = true }
signal(SIGTERM) { _ in quitRequested = true }
atexit { leaveScreen() }

motor = openMotor()
motorPointer = Unmanaged.passUnretained(motor! as AnyObject).toOpaque()

parseTune(notePayload, transpose: transpose)
guard mel.count > 16 else { fail("The tune failed to load.") }

sections = [
    Section(note: 0, name: "verse"),
    Section(note: 135, name: "chorus"),
    Section(note: 332, name: "bridge"),
    Section(note: 400, name: "variation"),
    Section(note: 574, name: "chorus"),
    Section(note: 658, name: "last chorus"),
    Section(note: 770, name: "last melody"),
]

speed = startSpeed
var startPos = 0.0
if fromChorus && starts.count > 135 { startPos = starts[135] }
rebase(to: startPos)

if preview {
    useTUI = false
    print(frameLines().joined(separator: "\n"))
    exit(0)
}

useTUI = !plainMode && isatty(STDOUT_FILENO) == 1 && isatty(STDIN_FILENO) == 1 && termSize().w >= 60
if useTUI {
    takeScreen()
} else {
    print("")
    print("   ♪ ♫  BAD APPLE !!  ·  trackpad edition  ·  no speakers")
    print("   " + String(mel.count) + " notes · " + mmss(songLength) + " · " + String(format: "%.2f", speed) + "×")
    print("")
}

pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
startKeys()
runSong()
leaveScreen()

print("   " + String(actuations) + " actuations · " + mmss(songLength) + " of music · no speaker was harmed")
usleep(100_000)
if let motor { _ = actuatorClose?(motor) }
