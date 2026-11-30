// midi2speaker.swift — turn a MIDI file into the note payload the nospeaker-style
// trackpad player eats:  "midi:milliseconds;midi:milliseconds;..."  with -1 for a rest.
//
//   swiftc -O midi2speaker.swift -o midi2speaker
//   ./midi2speaker --list song.mid
//   ./midi2speaker --track 6 song.mid > tune.txt
//   ./midi2speaker --track 6 --format swift song.mid >> badapple.swift
//
// MIT. The payload format is the one used by the badapple player in
// ~/Downloads/nospeaker-研究, which was inspired by github.com/os6/nospeaker.

import Foundation

// MARK: - errors

struct MidiError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

func midiError(_ message: String) -> MidiError { MidiError(message: message) }

func die(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(("midi2speaker: " + message + "\n").data(using: .utf8)!)
    exit(code)
}

// MARK: - bytes

struct Reader {
    let bytes: [UInt8]
    var i = 0
    init(_ data: Data) { bytes = [UInt8](data) }

    var done: Bool { i >= bytes.count }
    func peek() -> UInt8? { i < bytes.count ? bytes[i] : nil }

    mutating func u8() -> UInt8? {
        guard i < bytes.count else { return nil }
        defer { i += 1 }
        return bytes[i]
    }

    mutating func u16() -> Int? {
        guard i + 1 < bytes.count else { return nil }
        let v = Int(bytes[i]) << 8 | Int(bytes[i + 1])
        i += 2
        return v
    }

    mutating func u32() -> Int? {
        guard i + 3 < bytes.count else { return nil }
        let v = Int(bytes[i]) << 24 | Int(bytes[i + 1]) << 16 | Int(bytes[i + 2]) << 8 | Int(bytes[i + 3])
        i += 4
        return v
    }

    mutating func chunkTag() -> String? {
        guard i + 4 <= bytes.count else { return nil }
        let s = String(bytes: bytes[i..<i + 4], encoding: .isoLatin1)
        i += 4
        return s
    }

    mutating func vlq() -> Int? {
        var value = 0
        var count = 0
        while let b = u8() {
            value = (value << 7) | Int(b & 0x7F)
            count += 1
            if b & 0x80 == 0 { return value }
            if count > 4 { return nil }
        }
        return nil
    }
}

// MARK: - MIDI model

struct RawNote {
    var start: Int
    var end: Int
    var pitch: Int
    var velocity: Int
    var channel: Int
}

struct Track {
    var index: Int
    var name: String
    var notes: [RawNote]
    var program: Int
}

struct MidiFile {
    var division: Int
    var tempos: [(tick: Int, usPerQuarter: Int)]   // sorted by tick
    var tracks: [Track]
}

func readFile(_ path: String) throws -> MidiFile {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
        throw midiError("读不了这个文件：\(path)")
    }
    var r = Reader(data)
    guard r.chunkTag() == "MThd", let headerLength = r.u32(), headerLength >= 6,
          let smfFormat = r.u16(), let trackCount = r.u16(), let division = r.u16() else {
        throw midiError("这不是 MIDI 文件：\(path)")
    }
    if smfFormat > 2 { throw midiError("不支持这种 MIDI 格式：\(smfFormat)") }
    if headerLength > 6 { r.i += headerLength - 6 }
    if division & 0x8000 != 0 { throw midiError("不支持 SMPTE 时基，导出时请选 PPQ") }

    var tempos: [(Int, Int)] = [(0, 500_000)]
    var tracks: [Track] = []
    var parsed = 0

    while parsed < trackCount, !r.done {
        guard let tag = r.chunkTag() else { break }
        guard let length = r.u32() else { break }
        let end = r.i + length
        if tag != "MTrk" { r.i = min(end, r.bytes.count); continue }
        let trackIndex = parsed
        var name = ""
        var notes: [RawNote] = []
        var program = 0
        var tick = 0
        var status: UInt8 = 0
        var open: [Int: (start: Int, velocity: Int)] = [:]   // pitch -> note on

        while r.i < end, !r.done {
            guard let delta = r.vlq() else { break }
            tick += delta
            guard let byte = r.u8() else { break }
            if byte == 0xFF {
                guard let type = r.u8(), let len = r.vlq() else { break }
                let payloadEnd = min(r.i + len, r.bytes.count)
                if type == 0x51, len == 3 {
                    let micros = Int(r.bytes[r.i]) << 16 | Int(r.bytes[r.i + 1]) << 8 | Int(r.bytes[r.i + 2])
                    tempos.append((tick, micros))
                } else if type == 0x03 {
                    name = String(bytes: r.bytes[r.i..<payloadEnd], encoding: .utf8)
                        ?? String(bytes: r.bytes[r.i..<payloadEnd], encoding: .isoLatin1) ?? ""
                }
                r.i = payloadEnd
                continue
            }
            if byte == 0xF0 || byte == 0xF7 {
                guard let len = r.vlq() else { break }
                r.i = min(r.i + len, r.bytes.count)
                continue
            }
            var firstData: UInt8?
            if byte & 0x80 != 0 { status = byte } else { firstData = byte }
            let kind = status & 0xF0
            switch kind {
            case 0x80, 0x90, 0xA0, 0xB0, 0xE0:
                guard let d1 = firstData ?? r.u8(), let d2 = r.u8() else { break }
                if kind == 0x90 && d2 > 0 {
                    open[Int(d1)] = (tick, Int(d2))
                } else if kind == 0x80 || kind == 0x90 {
                    if let on = open.removeValue(forKey: Int(d1)) {
                        notes.append(RawNote(start: on.start, end: tick, pitch: Int(d1), velocity: on.velocity, channel: Int(status & 0x0F)))
                    }
                }
            case 0xC0:
                guard let p = firstData ?? r.u8() else { break }
                program = Int(p)
            case 0xD0:
                _ = firstData ?? r.u8()
            default:
                break
            }
        }
        // notes left hanging at end of track
        for (pitch, on) in open where tick > on.start {
            notes.append(RawNote(start: on.start, end: tick, pitch: pitch, velocity: on.velocity, channel: 0))
        }
        notes.sort { $0.start == $1.start ? $0.pitch > $1.pitch : $0.start < $1.start }
        tracks.append(Track(index: trackIndex, name: name, notes: notes, program: program))
        parsed += 1
        r.i = min(end, r.bytes.count)
    }
    if tracks.isEmpty { throw midiError("这个文件里没有轨道") }
    tempos.sort { $0.0 < $1.0 }
    var merged: [(Int, Int)] = []
    for t in tempos {
        if let last = merged.last, last.0 == t.0 { merged[merged.count - 1] = t } else { merged.append(t) }
    }
    return MidiFile(division: max(1, division), tempos: merged, tracks: tracks)
}

// MARK: - time

func seconds(_ tick: Int, _ midi: MidiFile) -> Double {
    var seconds = 0.0
    var lastTick = 0
    var usPerQuarter = midi.tempos.first?.usPerQuarter ?? 500_000
    for (t, us) in midi.tempos.dropFirst() where t <= tick {
        seconds += Double(t - lastTick) / Double(midi.division) * Double(usPerQuarter) / 1_000_000
        lastTick = t
        usPerQuarter = us
    }
    seconds += Double(tick - lastTick) / Double(midi.division) * Double(usPerQuarter) / 1_000_000
    return seconds
}

// MARK: - melody extraction

struct Segment {
    var pitch: Int
    var start: Double
    var end: Double
    var seconds: Double { max(0, end - start) }
}

enum Mono: String {
    case top, bottom, first
}

func hzOf(_ pitch: Int) -> Double { 440 * pow(2, Double(pitch - 69) / 12) }

/// Sweeps the track and keeps one voice: at every moment, the highest (or lowest, or
/// earliest-started) note that is sounding. Everything else is dropped.
func monophonic(_ track: Track, policy: Mono, midi: MidiFile) -> [Segment] {
    struct Point { var t: Double; var pitch: Int; var on: Bool; var id: Int }
    var points: [Point] = []
    for (n, note) in track.notes.enumerated() where note.channel != 9 {
        let a = seconds(note.start, midi)
        let b = max(a, seconds(note.end, midi))
        points.append(Point(t: a, pitch: note.pitch, on: true, id: n))
        points.append(Point(t: b, pitch: note.pitch, on: false, id: n))
    }
    points.sort { a, b in
        if a.t != b.t { return a.t < b.t }
        if a.on != b.on { return !a.on }        // releases before attacks at the same instant
        return a.id < b.id
    }

    var active: [Int: [Int]] = [:]               // pitch -> note ids
    var order: [Int] = []                        // pitches, in the order they started (for .first)
    var segments: [Segment] = []
    var current: Segment?

    func pick() -> Int? {
        switch policy {
        case .top: return active.keys.max()
        case .bottom: return active.keys.min()
        case .first:
            return order.first
        }
    }

    var i = 0
    while i < points.count {
        let t = points[i].t
        while i < points.count && points[i].t == t {
            let p = points[i]
            if p.on {
                active[p.pitch, default: []].append(p.id)
                if !order.contains(p.pitch) { order.append(p.pitch) }
            } else {
                if var ids = active[p.pitch] {
                    ids.removeAll { $0 == p.id }
                    if ids.isEmpty { active.removeValue(forKey: p.pitch); order.removeAll { $0 == p.pitch } } else { active[p.pitch] = ids }
                }
            }
            i += 1
        }
        let top = pick()
        if let c = current, c.pitch == top { continue }
        if let c = current {
            var s = c
            s.end = t
            if s.seconds > 0 { segments.append(s) }
            current = nil
        }
        if let p = top { current = Segment(pitch: p, start: t, end: t) }
    }
    return segments
}

/// For a merged multi-instrument track: instead of following every blip of the highest
/// note, sample the sounding notes on a fixed grid and keep the top one. Long sustained
/// notes hold, so the line stays playable instead of turning into 10 ms fragments.
func sampledLine(_ notes: [RawNote], midi: MidiFile, policy: Mono, step: Double = 0.05) -> [Segment] {
    let items = notes.map { note in
        (start: seconds(note.start, midi), end: seconds(note.end, midi), pitch: note.pitch)
    }.sorted { $0.start < $1.start }
    guard !items.isEmpty else { return [] }

    var ends: [Int: Double] = [:]
    var index = 0
    var segments: [Segment] = []
    var current: Segment?
    var t = 0.0
    var limit = 0.0
    for item in items { limit = max(limit, item.end) }
    let sane = (items.last?.start ?? 0) + 300
    limit = min(limit, sane)

    while t <= limit {
        while index < items.count && items[index].start <= t {
            let item = items[index]
            ends[item.pitch] = max(ends[item.pitch] ?? 0, item.end)
            index += 1
        }
        var chosen: Int?
        for (pitch, end) in ends where end > t {
            guard let best = chosen else { chosen = pitch; continue }
            if policy == .bottom ? pitch < best : pitch > best { chosen = pitch }
        }
        if current?.pitch != chosen {
            if let c = current {
                var done = c
                done.end = t
                if done.seconds > 0 { segments.append(done) }
                current = nil
            }
            if let pitch = chosen { current = Segment(pitch: pitch, start: t, end: t) }
        }
        t += step
    }
    if var last = current {
        last.end = limit
        if last.seconds > 0 { segments.append(last) }
    }
    return segments
}

// MARK: - notes to tokens

struct Token {
    var pitch: Int      // -1 is a rest
    var ms: Double
}

func fold(_ pitch: Int, _ lowHz: Double, _ highHz: Double) -> Int {
    var p = pitch
    var guardCount = 0
    while hzOf(p) > highHz && guardCount < 12 { p -= 12; guardCount += 1 }
    guardCount = 0
    while hzOf(p) < lowHz && guardCount < 12 { p += 12; guardCount += 1 }
    return p
}

func tokens(_ segments: [Segment], restMs: Double, minMs: Double, joinMs: Double,
            transpose: Int, range: (low: Double, high: Double)?, leadRest: Bool = false) -> [Token] {
    var cleaned: [Segment] = []
    for s in segments where s.seconds * 1000 >= minMs {
        var t = s
        t.pitch += transpose
        if let r = range { t.pitch = fold(t.pitch, r.low, r.high) }
        if let last = cleaned.last, last.pitch == t.pitch, t.start - last.end <= joinMs / 1000 {
            cleaned[cleaned.count - 1].end = t.end
        } else {
            cleaned.append(t)
        }
    }
    var out: [Token] = []
    var cursor = leadRest ? 0 : (cleaned.first?.start ?? 0)
    for s in cleaned {
        let gap = (s.start - cursor) * 1000
        if gap >= restMs { out.append(Token(pitch: -1, ms: gap)) }
        out.append(Token(pitch: s.pitch, ms: s.seconds * 1000))
        cursor = s.end
    }
    return out
}

func noteName(_ pitch: Int) -> String {
    let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
    return names[((pitch % 12) + 12) % 12] + String(pitch / 12 - 1)
}

// MARK: - output

func fmt(_ v: Double) -> String {
    String(format: "%.2f", v)
}

func payload(_ tokens: [Token]) -> String {
    tokens.map { "\($0.pitch):\(fmt($0.ms))" }.joined(separator: ";")
}

func swiftPayload(_ tokens: [Token], name: String = "notePayload") -> String {
    let all = payload(tokens)
    var chunks: [String] = []
    var current = ""
    for token in all.split(separator: ";") {
        let piece = token + ";"
        if current.count + piece.count > 1400 {
            chunks.append(current)
            current = ""
        }
        current += piece
    }
    if !current.isEmpty { chunks.append(current) }
    var text = "let " + name + " = [\n"
    for chunk in chunks { text += "    \"" + chunk + "\",\n" }
    text += "].joined()\n"
    return text
}

func textDump(_ tokens: [Token]) -> String {
    var out = ""
    var t = 0.0
    for token in tokens {
        let when = String(format: "%7.2f", t)
        if token.pitch < 0 {
            out += when + "  rest        " + fmt(token.ms) + " ms\n"
        } else {
            out += when + "  " + noteName(token.pitch).padding(toLength: 4, withPad: " ", startingAt: 0)
                + String(format: "%7.1f Hz  ", hzOf(token.pitch)) + fmt(token.ms) + " ms\n"
        }
        t += token.ms / 1000
    }
    return out
}

func jsonDump(_ tokens: [Token]) -> String {
    var rows: [String] = []
    var t = 0.0
    for token in tokens {
        rows.append("{\"at\":" + fmt(t) + ",\"pitch\":" + String(token.pitch)
                    + ",\"ms\":" + fmt(token.ms) + "}")
        t += token.ms / 1000
    }
    return "[" + rows.joined(separator: ",\n ") + "]"
}


// MARK: - the trackpad motor

let mtFramework = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW)

func sym<T>(_ name: String, _: T.Type) -> T? {
    guard let mtFramework, let p = dlsym(mtFramework, name) else { return nil }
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
let getDeviceID = sym("MTDeviceGetDeviceID", GetID.self)
let isBuiltInDevice = sym("MTDeviceIsBuiltIn", IsBuiltIn.self)
let actuatorCreate = sym("MTActuatorCreateFromDeviceID", ActuatorCreate.self)
let actuatorOpen = sym("MTActuatorOpen", ActuatorOpen.self)
let actuatorClose = sym("MTActuatorClose", ActuatorClose.self)
let actuationCreate = sym("MTActuationCreateFromDictionary", ActuationCreate.self)
let actuationPlay = sym("MTActuationActuate", ActuationPlay.self)

var motorRef: CFTypeRef?
var motorPointer: UnsafeMutableRawPointer?
var actuationCount = 0

@discardableResult
func openMotor() -> Bool {
    if motorPointer != nil { return true }
    guard let createList, let getDeviceID, let actuatorCreate, let actuatorOpen,
          actuationCreate != nil, actuationPlay != nil else { return false }
    guard let list = createList()?.takeRetainedValue(), CFArrayGetCount(list) > 0 else { return false }
    var ids: [(id: UInt64, builtIn: Bool)] = []
    for i in 0..<CFArrayGetCount(list) {
        guard let raw = CFArrayGetValueAtIndex(list, i) else { continue }
        let dev = UnsafeMutableRawPointer(mutating: raw)
        var id: UInt64 = 0
        if getDeviceID(dev, &id) == 0 { ids.append((id, isBuiltInDevice?(dev) ?? false)) }
    }
    for d in ids.sorted(by: { $0.builtIn && !$1.builtIn }) {
        if let ref = actuatorCreate(d.id)?.takeRetainedValue(), actuatorOpen(ref) == 0 {
            motorRef = ref
            motorPointer = Unmanaged.passUnretained(ref as AnyObject).toOpaque()
            return true
        }
    }
    return false
}

func closeMotor() {
    if let motorRef { _ = actuatorClose?(motorRef) }
    motorRef = nil
    motorPointer = nil
}

func playTone(_ hz: Double, ms: Double, level: Float) {
    guard let motorPointer, let actuationCreate, let actuationPlay else { return }
    let shape: [String: Any] = [
        "BaseWaveform": ["Type": "Gaussian", "Amplitude": 0.0, "DurationMS": ms],
        "Tones": [["Type": "Sine", "Amplitude": 1.0, "DurationMS": ms, "DelayMS": 0.0, "FrequencykHz": hz / 1000]],
    ]
    guard let act = actuationCreate(shape as CFDictionary, 0) else { return }
    _ = actuationPlay(act, motorPointer, 0, min(1, max(0, level)), 0)
    Unmanaged<AnyObject>.fromOpaque(act).release()
    actuationCount += 1
}

// MARK: - studio state

struct TrackRow: Identifiable {
    var id: Int
    var name: String
    var notes: Int
    var low: Int
    var high: Int
    var mean: Int
}

final class Studio: ObservableObject {
    @Published var rows: [TrackRow] = []
    @Published var selection: Int = 0 {
        didSet { if oldValue != selection { rebuild() } }
    }
    @Published var fileName: String = ""
    @Published var mono: Mono = .top { didSet { rebuild() } }
    @Published var transpose: Int = 0 { didSet { rebuild() } }
    @Published var useFit = false { didSet { rebuild() } }
    @Published var fitLow: Double = 300 { didSet { rebuild() } }
    @Published var fitHigh: Double = 1200 { didSet { rebuild() } }
    @Published var restMs: Double = 12 { didSet { rebuild() } }
    @Published var minMs: Double = 25 { didSet { rebuild() } }
    @Published var joinMs: Double = 30 { didSet { rebuild() } }
    @Published var keepLead = false { didSet { rebuild() } }
    @Published var tokens: [Token] = []
    @Published var playing = false
    @Published var progress: Double = 0
    @Published var currentIndex: Int = -1
    @Published var loop = false
    @Published var message = "拖入一个 .mid 文件开始"
    @Published var motorOK = false
    @Published var showError = false
    @Published var errorText = ""
    @Published var busy = false
    @Published var showSettings = false
    @Published var volume: Double = 0.85 {
        didSet { UserDefaults.standard.set(volume, forKey: "volume") }
    }
    @Published var generated: URL?

    var midi: MidiFile?
    var pendingOpen: URL?
    var tokenStarts: [Double] = []
    private var cursor = 0
    private var work: Task<Void, Never>?
    private var taskID = UUID()

    init() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--open"), i + 1 < args.count {
            pendingOpen = URL(fileURLWithPath: args[i + 1])
        } else if let last = UserDefaults.standard.string(forKey: "lastFile") {
            pendingOpen = URL(fileURLWithPath: last)
        }
        if UserDefaults.standard.object(forKey: "volume") != nil {
            volume = min(1, max(0, UserDefaults.standard.double(forKey: "volume")))
        }
    }

    static let allTracks = -1
    var isAllTracks: Bool { selection == Studio.allTracks }

    var totalSeconds: Double { tokens.reduce(0) { $0 + $1.ms } / 1000 }
    var noteCount: Int { tokens.filter { $0.pitch >= 0 }.count }
    var trackName: String { rows.first(where: { $0.id == selection })?.name ?? "—" }

    func fail(_ text: String) {
        errorText = text
        showError = true
    }

    func timeText(_ seconds: Double) -> String {
        let minutes = Int(max(0, seconds)) / 60
        return String(format: "%d:%02d", minutes, Int(max(0, seconds)) % 60)
    }

    func load(_ url: URL) {
        stop()
        do {
            let file = try readFile(url.path)
            UserDefaults.standard.set(url.path, forKey: "lastFile")
            midi = file
            fileName = url.lastPathComponent
            rows = file.tracks.map { track in
                let pitches = track.notes.map { $0.pitch }
                return TrackRow(id: track.index,
                                name: track.name.isEmpty ? "轨道 \(track.index)" : String(track.name.prefix(48)),
                                notes: track.notes.count,
                                low: pitches.min() ?? 0,
                                high: pitches.max() ?? 0,
                                mean: pitches.isEmpty ? 0 : Int((Double(pitches.reduce(0, +)) / Double(pitches.count)).rounded()))
            }
            if let all = mergedTrack() {
                let pitches = all.notes.map { $0.pitch }
                rows.insert(TrackRow(id: Studio.allTracks,
                                     name: "总轨（全部乐器合并）",
                                     notes: all.notes.count,
                                     low: pitches.min() ?? 0,
                                     high: pitches.max() ?? 0,
                                     mean: pitches.isEmpty ? 0 : Int((Double(pitches.reduce(0, +)) / Double(pitches.count)).rounded())),
                            at: 0)
            }
            selection = pickTrack()
            message = "已载入 \(file.tracks.count) 条轨道，自动挑了一条旋律轨"
            rebuild()
        } catch {
            fail(error.localizedDescription)
        }
    }

    func pickTrack() -> Int {
        guard let midi else { return 0 }
        let usable = midi.tracks.filter { track in track.notes.filter { $0.channel != 9 }.count >= 12 }
        guard !usable.isEmpty else { return midi.tracks.first?.index ?? 0 }
        func meanPitch(_ track: Track) -> Double {
            let pitches = track.notes.filter { $0.channel != 9 }.map { $0.pitch }
            return pitches.isEmpty ? 0 : Double(pitches.reduce(0, +)) / Double(pitches.count)
        }
        return usable.max { meanPitch($0) < meanPitch($1) }?.index ?? 0
    }

    func mergedTrack() -> Track? {
        guard let midi else { return nil }
        var notes: [RawNote] = []
        for track in midi.tracks {
            for note in track.notes where note.channel != 9 { notes.append(note) }
        }
        guard !notes.isEmpty else { return nil }
        notes.sort { $0.start == $1.start ? $0.pitch > $1.pitch : $0.start < $1.start }
        return Track(index: Studio.allTracks, name: "总轨", notes: notes, program: 0)
    }

    func rebuild() {
        guard let midi else {
            tokens = []
            tokenStarts = []
            return
        }
        let track: Track?
        if isAllTracks {
            track = mergedTrack()
        } else {
            track = midi.tracks.first(where: { $0.index == selection })
        }
        guard let track else {
            tokens = []
            tokenStarts = []
            return
        }
        let segments = isAllTracks
            ? sampledLine(track.notes, midi: midi, policy: mono)
            : monophonic(track, policy: mono, midi: midi)
        let range = useFit ? (low: min(fitLow, fitHigh), high: max(fitLow, fitHigh)) : nil
        let built = makeTokens(segments, restMs: restMs, minMs: minMs, joinMs: joinMs,
                               transpose: transpose, range: range, leadRest: keepLead)
        tokens = built
        var starts: [Double] = []
        var running = 0.0
        for token in built {
            starts.append(running)
            running += token.ms / 1000
        }
        tokenStarts = starts
        if !playing {
            cursor = 0
            currentIndex = built.isEmpty ? -1 : 0
            progress = 0
        }
        if message.isEmpty { message = "就绪" }
    }

    func index(at time: Double) -> Int {
        guard !tokenStarts.isEmpty else { return 0 }
        var low = 0
        var high = tokenStarts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if tokenStarts[mid] <= time { low = mid } else { high = mid - 1 }
        }
        return low
    }

    func togglePlay() { playing ? stop() : play() }

    func play() {
        guard !tokens.isEmpty else { return }
        if !openMotor() {
            fail("找不到带触觉马达的触控板（需要 2015 年后的 MacBook，或 Magic Trackpad 2 以上）")
            return
        }
        motorOK = true
        playing = true
        let list = tokens
        let starts = tokenStarts
        let total = max(0.001, totalSeconds)
        let thisID = UUID()
        taskID = thisID
        let begin = cursor
        work = Task { [weak self] in
            var index = begin
            while true {
                if Task.isCancelled { break }
                var i = index
                index = 0
                while i < list.count {
                    if Task.isCancelled { break }
                    let token = list[i]
                    let position = starts[i]
                    await MainActor.run {
                        guard let self, self.taskID == thisID else { return }
                        self.currentIndex = i
                        self.progress = min(1, position / total)
                    }
                    if token.pitch < 0 {
                        var rest = token.ms / 1000
                        while rest > 0 && !Task.isCancelled {
                            let step = min(0.05, rest)
                            try? await Task.sleep(nanoseconds: UInt64(step * 1_000_000_000))
                            rest -= step
                        }
                    } else {
                        let frequency = hzOf(token.pitch)
                        var age = 0.0
                        while age < token.ms && !Task.isCancelled {
                            let remaining = (token.ms - age) / 1000
                            let step = min(0.045, remaining)
                            playTone(frequency, ms: step * 1000, level: Float(0.95 * volume))
                            try? await Task.sleep(nanoseconds: UInt64(max(0.001, step) * 1_000_000_000))
                            age += step * 1000
                        }
                    }
                    i += 1
                }
                if Task.isCancelled { break }
                let repeatIt = await MainActor.run { (self?.loop ?? false) && self?.taskID == thisID }
                if !repeatIt { break }
            }
            await MainActor.run {
                guard let self, self.taskID == thisID else { return }
                self.playing = false
                self.currentIndex = -1
                self.progress = 1
                self.cursor = 0
                self.message = "播放结束 · \(actuationCount) 次触控板致动"
            }
        }
    }

    func stop() {
        taskID = UUID()
        work?.cancel()
        work = nil
        playing = false
        currentIndex = -1
    }

    func seek(by delta: Double) {
        guard !tokens.isEmpty else { return }
        let target = max(0, min(totalSeconds, progress * totalSeconds + delta))
        let index = self.index(at: target)
        cursor = index
        currentIndex = index
        progress = min(1, tokenStarts[index] / max(0.001, totalSeconds))
        if playing {
            stop()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.play() }
        }
    }

    // MARK: exporting the converted line as MIDI

    private func smf(_ notes: [(start: Double, end: Double, pitch: Int)], name: String) -> Data {
        let division = 480
        let tempo = 500_000
        func tick(_ seconds: Double) -> Int { Int(seconds * Double(division) * 1_000_000.0 / Double(tempo)) }

        var events: [(tick: Int, bytes: [UInt8], on: Int)] = []
        for note in notes {
            let start = tick(note.start)
            let end = max(start + 1, tick(note.end))
            events.append((start, [0x90, UInt8(clamping: note.pitch), 90], 1))
            events.append((end, [0x80, UInt8(clamping: note.pitch), 0], 0))
        }
        events.sort { $0.tick == $1.tick ? $0.on < $1.on : $0.tick < $1.tick }

        func vlq(_ value: Int) -> [UInt8] {
            var v = max(0, value)
            var bytes = [UInt8(v & 0x7F)]
            v >>= 7
            while v > 0 {
                bytes.insert(UInt8((v & 0x7F) | 0x80), at: 0)
                v >>= 7
            }
            return bytes
        }

        var track: [UInt8] = []
        let title = Array(name.utf8)
        track += [0x00, 0xFF, 0x03, UInt8(min(127, title.count))] + title.prefix(127)
        track += [0x00, 0xFF, 0x51, 0x03,
                  UInt8((tempo >> 16) & 0xFF), UInt8((tempo >> 8) & 0xFF), UInt8(tempo & 0xFF)]
        track += [0x00, 0xFF, 0x58, 0x04, 0x04, 0x02, 0x18, 0x08]
        var previous = 0
        for event in events {
            track += vlq(event.tick - previous)
            track += event.bytes
            previous = event.tick
        }
        track += [0x00, 0xFF, 0x2F, 0x00]

        var file: [UInt8] = Array("MThd".utf8)
        file += [0x00, 0x00, 0x00, 0x06, 0x00, 0x00, 0x00, 0x01,
                 UInt8((division >> 8) & 0xFF), UInt8(division & 0xFF)]
        file += Array("MTrk".utf8)
        let length = track.count
        file += [UInt8((length >> 24) & 0xFF), UInt8((length >> 16) & 0xFF),
                 UInt8((length >> 8) & 0xFF), UInt8(length & 0xFF)]
        file += track
        return Data(file)
    }

    /// The converted one-voice line, ready to be fed back into the player.
    func midiData() -> Data {
        var list: [(start: Double, end: Double, pitch: Int)] = []
        var elapsed = 0.0
        for token in tokens {
            if token.pitch >= 0 {
                list.append((start: elapsed, end: elapsed + token.ms / 1000, pitch: token.pitch))
            }
            elapsed += token.ms / 1000
        }
        return smf(list, name: "总轨")
    }

    /// Everything from every melodic track, chords intact.
    func mergedMidiData() -> Data {
        guard let midi, let merged = mergedTrack() else { return Data() }
        let list = merged.notes.map { note in
            (start: seconds(note.start, midi), end: seconds(note.end, midi), pitch: note.pitch)
        }
        return smf(list, name: "总轨 · 复调")
    }

    func exportMIDI(to url: URL) {
        do {
            try midiData().write(to: url)
            message = "已导出 MIDI：\(url.lastPathComponent)"
        } catch {
            fail(error.localizedDescription)
        }
    }

    func exportMergedMIDI(to url: URL) {
        do {
            try mergedMidiData().write(to: url)
            message = "已导出复调总轨：\(url.lastPathComponent)"
        } catch {
            fail(error.localizedDescription)
        }
    }

    func exportText(_ text: String, to url: URL, label: String) {
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            message = "已导出\(label)：\(url.lastPathComponent)"
        } catch {
            fail(error.localizedDescription)
        }
    }

    func payloadText() -> String { payload(tokens) }
    func swiftText() -> String { swiftPayload(tokens) }

    func generate(name rawName: String, into parent: URL) {
        guard let templateURL = Bundle.main.url(forResource: "player-template", withExtension: "swift"),
              let template = try? String(contentsOf: templateURL, encoding: .utf8) else {
            fail("找不到播放器模板，请重新打包应用")
            return
        }
        guard let start = template.range(of: "let notePayload = ["),
              let end = template.range(of: "].joined()", range: start.upperBound..<template.endIndex) else {
            fail("模板里找不到 notePayload")
            return
        }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "trackpad-tune" : rawName
        let literal = swiftPayload(tokens).trimmingCharacters(in: .whitespacesAndNewlines)
        let source = template.replacingCharacters(in: start.lowerBound..<end.upperBound, with: literal)
        let titled = source.replacingOccurrences(of: "♪ ♫  BAD APPLE !!", with: "♪ ♫  " + name)
        let folder = parent.appendingPathComponent(name)
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("m2p-" + UUID().uuidString)
        busy = true
        message = "正在编译播放器…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let sourceURL = temp.appendingPathComponent("player.swift")
                try titled.write(to: sourceURL, atomically: true, encoding: .utf8)
                let binary = folder.appendingPathComponent("player")

                let compiler = Process()
                compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
                compiler.arguments = ["swiftc", "-O", "-module-cache-path", temp.appendingPathComponent("mcache").path,
                                      sourceURL.path, "-o", binary.path]
                let pipe = Pipe()
                compiler.standardError = pipe
                compiler.standardOutput = pipe
                try compiler.run()
                compiler.waitUntilExit()
                if compiler.terminationStatus != 0 {
                    let log = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    DispatchQueue.main.async {
                        self?.busy = false
                        self?.message = "编译失败"
                        self?.fail("swiftc 返回错误：\n" + String(log.suffix(800)))
                    }
                    return
                }

                let launcher = folder.appendingPathComponent(name + ".command")
                let script = "#!/bin/sh\ncd \"$(dirname \"$0\")\" || exit 1\nexec ./player \"$@\"\n"
                try script.write(to: launcher, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: launcher.path)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)

                let readme = """
                \(name)

                双击 \(name).command 打开终端，用触控板播放这段旋律。
                播放中：空格暂停 · ←/→ 跳 5 秒 · s 变速 · r 重来 · q 退出。

                也可以在终端里直接运行：
                    ./player
                    ./player --chorus --transpose 12

                声音来自触控板的触觉马达（MultitouchSupport 私有接口），不经过扬声器。
                """
                try readme.write(to: folder.appendingPathComponent("README.txt"), atomically: true, encoding: .utf8)
                try? FileManager.default.removeItem(at: temp)

                DispatchQueue.main.async {
                    self?.busy = false
                    self?.message = "已生成 \(folder.lastPathComponent)"
                    self?.generated = folder
                }
            } catch {
                DispatchQueue.main.async {
                    self?.busy = false
                    self?.message = "生成失败"
                    self?.fail(error.localizedDescription)
                }
            }
        }
    }
}

func makeTokens(_ segments: [Segment], restMs: Double, minMs: Double, joinMs: Double,
                transpose: Int, range: (low: Double, high: Double)?, leadRest: Bool) -> [Token] {
    tokens(segments, restMs: restMs, minMs: minMs, joinMs: joinMs,
           transpose: transpose, range: range, leadRest: leadRest)
}
// MARK: - views

import SwiftUI
import AppKit
import UniformTypeIdentifiers

func pitchColor(_ pitch: Int) -> Color {
    let t = Double(max(0, min(60, pitch - 40))) / 60
    return Color(hue: 0.60 - 0.55 * t, saturation: 0.60, brightness: 1.0)
}

struct ContentView: View {
    @ObservedObject var studio: Studio

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 230, ideal: 290, max: 360)
        } detail: {
            detail
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 1120, minHeight: 740)
        .toolbar { toolbarItems }
        .overlay { busyOverlay }
        .onAppear {
            if let url = studio.pendingOpen {
                studio.pendingOpen = nil
                studio.load(url)
            }
        }
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: nil) { providers in
            guard let provider = providers.first else { return false }
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                guard let data = item as? Data,
                      let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                DispatchQueue.main.async { studio.load(url) }
            }
            return true
        }
        .alert("出了点问题", isPresented: $studio.showError) {
            Button("好") { studio.showError = false }
        } message: {
            Text(studio.errorText)
        }
        .alert("播放器已生成", isPresented: Binding(
            get: { studio.generated != nil },
            set: { if !$0 { studio.generated = nil } }
        )) {
            Button("在 Finder 中显示") {
                if let url = studio.generated { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                studio.generated = nil
            }
            Button("好", role: .cancel) { studio.generated = nil }
        } message: {
            Text(studio.generated?.path ?? "")
        }
    }

    var sidebar: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("轨道").font(.system(size: 13, weight: .semibold))
                Spacer()
                if !studio.rows.isEmpty {
                    Text("\(studio.rows.count)")
                        .font(.system(size: 11)).monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 8)

            Divider()

            if studio.rows.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "pianokeys")
                        .font(.system(size: 26)).foregroundStyle(.tertiary)
                    Text("打开 MIDI 后\n这里会列出所有轨道")
                        .font(.system(size: 11)).multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(studio.rows) { row in
                            trackRow(row)
                        }
                    }
                    .padding(8)
                }
            }
        }
        .background(.ultraThinMaterial)
    }

    func trackRow(_ row: TrackRow) -> some View {
        let selected = row.id == studio.selection
        let isDrum = row.name.lowercased().contains("drum") || row.name.contains("鼓")
        let isAll = row.id == Studio.allTracks
        return HStack(spacing: 9) {
            Group {
                if isAll {
                    Image(systemName: "square.stack.3d.up.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                } else {
                    Text(String(format: "%02d", row.id))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(width: 18, alignment: .leading)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(row.name)
                        .font(.system(size: 12, weight: selected ? .semibold : .regular))
                        .lineLimit(1)
                    if isDrum {
                        Text("鼓")
                            .font(.system(size: 8, weight: .bold))
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(Capsule().fill(Color.secondary.opacity(0.18)))
                            .foregroundStyle(.secondary)
                    }
                }
                Text(row.notes == 0 ? "空轨道"
                     : "\(row.notes) 音 · \(noteName(row.low))–\(noteName(row.high))")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(selected ? Color.accentColor.opacity(0.18) : Color.clear)
        )
        .contentShape(Rectangle())
        .onTapGesture { studio.selection = row.id }
    }

    @ViewBuilder var detail: some View {
        VStack(spacing: 0) {
            header
            if studio.fileName.isEmpty {
                emptyState
            } else if studio.tokens.isEmpty {
                trackEmptyState
            } else {
                preview.padding(.horizontal, 18).padding(.bottom, 14)
                transport.padding(.horizontal, 18).padding(.bottom, 14)
            }
            Divider()
            bottomBar
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    var header: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(studio.fileName.isEmpty ? "没有打开文件" : studio.fileName)
                    .font(.system(size: 18, weight: .semibold))
                Text(studio.tokens.isEmpty ? "把 .mid 拖进窗口，或者点右上角的打开"
                     : "\(studio.trackName) · \(studio.noteCount) 个音 · \(studio.timeText(studio.totalSeconds))")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 12)
    }

    var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "arrow.down.doc")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.tertiary)
            Text("拖一个 .mid 到这里").font(.system(size: 14, weight: .medium))
            Text("自动挑一条旋律轨，也可以自己在左边换")
                .font(.system(size: 11)).foregroundStyle(.secondary)
            Button("打开 MIDI…") { openFile() }
                .controlSize(.large)
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [7, 5]))
                .foregroundStyle(.quaternary)
                .padding(18)
        )
    }

    var trackEmptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "waveform.slash")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.tertiary)
            Text("这条轨道没有能演奏的音高").font(.system(size: 13, weight: .medium))
            Text("鼓组和纯节奏轨没有音高，换一条旋律轨试试")
                .font(.system(size: 11)).foregroundStyle(.secondary)
            Button("自动挑一条旋律轨") { studio.selection = studio.pickTrack() }
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(white: 0.075)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.07), lineWidth: 1))
        .padding(.horizontal, 18)
        .padding(.bottom, 14)
    }

    var preview: some View {
        Canvas { context, size in
            let leftInset: CGFloat = 38
            let bottomInset: CGFloat = 20
            let plot = CGRect(x: leftInset, y: 10, width: size.width - leftInset - 10,
                              height: size.height - bottomInset - 10)
            let total = max(0.001, studio.totalSeconds)
            let list = studio.tokens
            let pitches = list.filter { $0.pitch >= 0 }.map { $0.pitch }
            let low = Double(pitches.min() ?? 48)
            let high = Double(pitches.max() ?? 84)
            let span = max(1, high - low)

            func y(for pitch: Int) -> CGFloat {
                plot.minY + plot.height * (1 - CGFloat((Double(pitch) - low) / span))
            }

            var tick = 0.0
            while tick <= total {
                let x = plot.minX + plot.width * CGFloat(tick / total)
                var line = Path()
                line.move(to: CGPoint(x: x, y: plot.minY))
                line.addLine(to: CGPoint(x: x, y: plot.maxY))
                context.stroke(line, with: .color(.white.opacity(0.06)), lineWidth: 1)
                if tick > 0 {
                    context.draw(Text(studio.timeText(tick)).font(.system(size: 9)).foregroundStyle(.white.opacity(0.35)),
                                 at: CGPoint(x: x, y: plot.maxY + 9), anchor: .center)
                }
                tick += 30
            }

            var octave = Int(low / 12) * 12
            while Double(octave) <= high {
                if Double(octave) >= low {
                    let yy = y(for: octave)
                    var line = Path()
                    line.move(to: CGPoint(x: plot.minX, y: yy))
                    line.addLine(to: CGPoint(x: plot.maxX, y: yy))
                    context.stroke(line, with: .color(.white.opacity(0.05)), lineWidth: 1)
                    context.draw(Text(noteName(octave)).font(.system(size: 9)).foregroundStyle(.white.opacity(0.35)),
                                 at: CGPoint(x: plot.minX - 6, y: yy), anchor: .trailing)
                }
                octave += 12
            }

            var t = 0.0
            for token in list {
                defer { t += token.ms / 1000 }
                guard token.pitch >= 0 else { continue }
                let x = plot.minX + plot.width * CGFloat(t / total)
                let w = max(1.2, plot.width * CGFloat(token.ms / 1000 / total))
                let yy = y(for: token.pitch)
                let rect = CGRect(x: x, y: yy - 2.5, width: max(2.5, w), height: 5)
                context.fill(Path(roundedRect: rect, cornerRadius: 2.5), with: .color(pitchColor(token.pitch)))
            }

            let px = plot.minX + plot.width * CGFloat(studio.progress)
            var head = Path()
            head.move(to: CGPoint(x: px, y: plot.minY - 4))
            head.addLine(to: CGPoint(x: px, y: plot.maxY + 4))
            context.stroke(head, with: .color(.orange), lineWidth: 1.5)

            if studio.currentIndex >= 0 && studio.currentIndex < list.count {
                let token = list[studio.currentIndex]
                if token.pitch >= 0 {
                    let yy = y(for: token.pitch)
                    context.fill(Path(ellipseIn: CGRect(x: px - 3.5, y: yy - 3.5, width: 7, height: 7)),
                                 with: .color(.white))
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(white: 0.075)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.07), lineWidth: 1))
        .frame(maxHeight: .infinity)
    }

    var transport: some View {
        HStack(spacing: 14) {
            Button { studio.seek(by: -5) } label: {
                Image(systemName: "gobackward.5")
            }
            .buttonStyle(.borderless)
            .help("后退 5 秒")

            Button { studio.togglePlay() } label: {
                Image(systemName: studio.playing ? "stop.fill" : "play.fill")
                    .font(.system(size: 15, weight: .bold))
                    .frame(width: 34, height: 34)
            }
            .buttonStyle(.borderedProminent)
            .clipShape(Circle())
            .keyboardShortcut(.space, modifiers: [])
            .help(studio.playing ? "停止" : "在触控板上演奏")

            Button { studio.seek(by: 5) } label: {
                Image(systemName: "goforward.5")
            }
            .buttonStyle(.borderless)
            .help("前进 5 秒")

            Text(studio.timeText(studio.progress * studio.totalSeconds))
                .font(.system(size: 12, design: .monospaced))
                .frame(width: 44, alignment: .trailing)

            ProgressView(value: studio.progress)
                .progressViewStyle(.linear)

            Text(studio.timeText(studio.totalSeconds))
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.secondary)

            Group {
                if studio.currentIndex >= 0 && studio.currentIndex < studio.tokens.count {
                    let token = studio.tokens[studio.currentIndex]
                    Text(token.pitch < 0 ? "休止" : noteName(token.pitch))
                } else {
                    Text("—")
                }
            }
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.secondary)
            .frame(width: 34, alignment: .leading)

            HStack(spacing: 5) {
                Image(systemName: studio.volume < 0.05 ? "speaker.slash"
                      : (studio.volume < 0.45 ? "speaker.wave.1" : (studio.volume < 0.8 ? "speaker.wave.2" : "speaker.wave.3")))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .frame(width: 13)
                Slider(value: $studio.volume, in: 0...1)
                    .frame(width: 76)
                    .controlSize(.mini)
                Text("\(Int((studio.volume * 100).rounded()))%")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(width: 30, alignment: .trailing)
            }
            .help("音量（触控板的驱动强度）")

            Toggle(isOn: $studio.loop) {
                Image(systemName: "repeat")
            }
            .toggleStyle(.button)
            .help("循环")
        }
        .padding(.vertical, 4)
    }

    var bottomBar: some View {
        HStack(spacing: 12) {
            Text(studio.message)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
            Menu {
                Button("导出 MIDI（单声部）…") { exportMIDI() }
                Button("导出 MIDI（总轨·复调）…") { exportMergedMIDI() }
                Button("导出 payload…") { exportPayload() }
                Button("导出 Swift…") { exportSwift() }
                Divider()
                Button("复制 payload") { copy(studio.payloadText(), note: "payload 已复制") }
                Button("复制 Swift 代码") { copy(studio.swiftText(), note: "Swift 代码已复制") }
            } label: {
                Label("导出", systemImage: "square.and.arrow.up")
            }
            .menuStyle(.borderlessButton)
            .frame(width: 76)
            .disabled(studio.tokens.isEmpty)

            Button {
                generateApp()
            } label: {
                Label("生成播放器…", systemImage: "hammer.fill")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(studio.tokens.isEmpty || studio.busy)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    var busyOverlay: some View {
        Group {
            if studio.busy {
                ZStack {
                    Color.black.opacity(0.25)
                    VStack(spacing: 12) {
                        ProgressView().controlSize(.large)
                        Text("正在把音符编译成播放器…").font(.system(size: 12))
                    }
                    .padding(28)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
                .ignoresSafeArea()
            }
        }
    }

    @ToolbarContentBuilder var toolbarItems: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button { openFile() } label: { Label("打开 MIDI", systemImage: "folder") }
                .help("打开一个 .mid 文件")
        }
        ToolbarItem(placement: .primaryAction) {
            Button { studio.showSettings.toggle() } label: { Label("转换设置", systemImage: "slider.horizontal.3") }
                .popover(isPresented: $studio.showSettings, arrowEdge: .bottom) { settings }
        }
    }

    var settings: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("转换设置").font(.system(size: 12, weight: .semibold))

            Picker("复调时保留", selection: $studio.mono) {
                Text("最高音").tag(Mono.top)
                Text("最低音").tag(Mono.bottom)
                Text("先出现的").tag(Mono.first)
            }
            .pickerStyle(.segmented)

            HStack {
                Text("移调").font(.system(size: 11))
                Stepper(value: $studio.transpose, in: -24...24) {
                    Text("\(studio.transpose > 0 ? "+" : "")\(studio.transpose) 半音")
                        .font(.system(size: 11)).monospacedDigit()
                }
            }

            Divider()

            Toggle("折叠进触控板最响的频段", isOn: $studio.useFit).font(.system(size: 11))
            HStack(spacing: 6) {
                TextField("", value: $studio.fitLow, format: .number)
                    .textFieldStyle(.roundedBorder).frame(width: 64).disabled(!studio.useFit)
                Text("–").foregroundStyle(.secondary)
                TextField("", value: $studio.fitHigh, format: .number)
                    .textFieldStyle(.roundedBorder).frame(width: 64).disabled(!studio.useFit)
                Text("Hz").foregroundStyle(.secondary)
            }

            Divider()

            HStack {
                Text("休止阈值").font(.system(size: 11))
                Spacer()
                Stepper("\(Int(studio.restMs)) ms", value: $studio.restMs, in: 5...200, step: 5)
                    .font(.system(size: 11)).monospacedDigit()
            }
            HStack {
                Text("最短音").font(.system(size: 11))
                Spacer()
                Stepper("\(Int(studio.minMs)) ms", value: $studio.minMs, in: 5...300, step: 5)
                    .font(.system(size: 11)).monospacedDigit()
            }
            HStack {
                Text("同音粘连").font(.system(size: 11))
                Spacer()
                Stepper("\(Int(studio.joinMs)) ms", value: $studio.joinMs, in: 0...200, step: 10)
                    .font(.system(size: 11)).monospacedDigit()
            }
            Toggle("保留开头静音", isOn: $studio.keepLead).font(.system(size: 11))
        }
        .padding(16)
        .frame(width: 300)
    }

    var baseName: String {
        let base = (studio.fileName as NSString).deletingPathExtension
        return base.isEmpty ? "trackpad-tune" : base
    }

    func exportMIDI() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = baseName + (studio.isAllTracks ? " 总轨" : " " + studio.trackName) + ".mid"
        panel.allowedContentTypes = [UTType(filenameExtension: "mid") ?? .data]
        if panel.runModal() == .OK, let url = panel.url { studio.exportMIDI(to: url) }
    }

    func exportMergedMIDI() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = baseName + " 总轨.mid"
        panel.allowedContentTypes = [UTType(filenameExtension: "mid") ?? .data]
        if panel.runModal() == .OK, let url = panel.url { studio.exportMergedMIDI(to: url) }
    }

    func exportPayload() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = baseName + ".payload.txt"
        panel.allowedContentTypes = [.plainText]
        if panel.runModal() == .OK, let url = panel.url {
            studio.exportText(studio.payloadText(), to: url, label: "payload")
        }
    }

    func exportSwift() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = baseName + ".payload.swift"
        panel.allowedContentTypes = [UTType(filenameExtension: "swift") ?? .sourceCode]
        if panel.runModal() == .OK, let url = panel.url {
            studio.exportText(studio.swiftText(), to: url, label: "Swift")
        }
    }

    func generateApp() {
        let panel = NSSavePanel()
        panel.title = "生成播放器"
        panel.message = "会在这个位置新建一个文件夹，里面是可以双击运行的播放器"
        panel.prompt = "生成"
        panel.canCreateDirectories = true
        panel.isExtensionHidden = true
        panel.nameFieldStringValue = baseName + " 播放器"
        if panel.runModal() == .OK, let url = panel.url {
            studio.generate(name: url.lastPathComponent, into: url.deletingLastPathComponent())
        }
    }

    func copy(_ text: String, note: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        studio.message = note
    }

    func openFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "mid") ?? .data,
                                     UTType(filenameExtension: "midi") ?? .data]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            studio.load(url)
        }
    }
}

@main
struct MidiStudioApp: App {
    @StateObject var studio = Studio()

    init() {
        let arguments = CommandLine.arguments
        func workerFor(_ path: String) -> Studio {
            let worker = Studio()
            worker.load(URL(fileURLWithPath: path))
            worker.selection = Studio.allTracks
            worker.rebuild()
            return worker
        }
        if let flag = arguments.firstIndex(of: "--export-merged"), flag + 2 < arguments.count {
            let worker = workerFor(arguments[flag + 1])
            do {
                try worker.mergedMidiData().write(to: URL(fileURLWithPath: arguments[flag + 2]))
                print("wrote \(arguments[flag + 2]) · merged polyphonic")
                exit(0)
            } catch {
                FileHandle.standardError.write(("export failed\n").data(using: .utf8)!)
                exit(1)
            }
        }
        if let flag = arguments.firstIndex(of: "--export-midi"), flag + 2 < arguments.count {
            let worker = workerFor(arguments[flag + 1])
            do {
                try worker.midiData().write(to: URL(fileURLWithPath: arguments[flag + 2]))
                print("wrote \(arguments[flag + 2]) · \(worker.tokens.count) tokens")
                exit(0)
            } catch {
                FileHandle.standardError.write(("export failed\n").data(using: .utf8)!)
                exit(1)
            }
        }
    }

    var body: some Scene {
        WindowGroup("MIDI → 触控板播放器") {
            ContentView(studio: studio)
        }
        .defaultSize(width: 1160, height: 760)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}
