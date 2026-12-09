import FluidAudio
import Foundation
import HexCore

/// `lsbench speaker-engines <audio> --engine E [--out DIR]`: who-spoke-when for one recording by one engine, written as
/// `<out>/<name>.<engine>.json` for scoring against a reference outside this tool.
///
/// Engines. Those cut into Notes chunks give turns (`NotesTurns`) with an embedding and no session label:
/// `fluid30[:threshold]` (`DiarizerManager` per chunk, what Notes does), `offline30` (the offline VBx pipeline per chunk),
/// `windows[:size:hop]` (Silero speech cut into overlapping windows, one WeSpeaker embedding each, no diarizer).
/// Those run over the whole recording give labels that hold for the session: `offlinefull`, `lseend:ami|dihard3|callhome`.
func runSpeakerEnginesBench(_ arguments: [String]) async throws {
    var audioPath: String?
    var engine = "fluid30"
    var outPath = "."
    var index = 0
    while index < arguments.count {
        let value = index + 1 < arguments.count ? arguments[index + 1] : ""
        switch arguments[index] {
        case "--engine": engine = value; index += 1
        case "--out": outPath = value; index += 1
        default: audioPath = arguments[index]
        }
        index += 1
    }
    guard let audioPath else { print("usage: lsbench speaker-engines <audio> --engine E [--out DIR]"); return }
    let url = URL(fileURLWithPath: (audioPath as NSString).expandingTildeInPath)
    let out = URL(fileURLWithPath: (outPath as NSString).expandingTildeInPath, isDirectory: true)
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

    let samples = try AudioConverter().resampleAudioFile(url)
    let started = Date()
    let segments = try await engineSegments(samples, engine: engine)
    let taken = Date().timeIntervalSince(started)
    let result = EngineResult(audio: url.lastPathComponent, engine: engine, duration: Double(samples.count) / 16_000, secondsTaken: taken, turns: segments)
    let name = url.deletingPathExtension().lastPathComponent
    let safe = engine.replacingOccurrences(of: ":", with: "_")
    try JSONEncoder().encode(result).write(to: out.appendingPathComponent("\(name).\(safe).json"))
    print("\(name) \(engine): \(segments.count) segments, \(Set(segments.compactMap(\.label)).count) labels, \(String(format: "%.1f", taken)) s")
}

struct EngineSegment: Codable {
    var chunk: Int
    var start: Double
    var end: Double
    var speech: [[Double]]
    var embedding: [Float]
    var overlapping: Bool
    var label: String?
}

private struct EngineResult: Codable {
    var audio: String
    var engine: String
    var duration: Double
    var secondsTaken: Double
    var turns: [EngineSegment]
}

private func modelsRoot() -> URL {
    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/LegacyScribe/Models/fluidaudio")
}

private func notesChunks(_ samples: [Float]) -> [[Float]] {
    let rate = NotesChunker.sampleRate
    var chunks: [[Float]] = []
    var chunker = NotesChunker()
    for start in stride(from: 0, to: samples.count, by: rate) {
        chunks += chunker.append(Array(samples[start ..< min(samples.count, start + rate)]))
    }
    if let rest = chunker.finish() { chunks.append(rest) }
    return chunks
}

private func engineSegments(_ samples: [Float], engine: String) async throws -> [EngineSegment] {
    let parts = engine.split(separator: ":").map(String.init)
    switch parts[0] {
    case "fluid30":
        let threshold = parts.count > 1 ? Float(parts[1]) ?? 0.7 : 0.7
        let diarizer = DiarizerManager(config: DiarizerConfig(clusteringThreshold: threshold))
        diarizer.initialize(models: try await DiarizerModels.download(to: modelsRoot().appendingPathComponent("speaker-diarization")))
        return try await chunkedTurns(samples) { chunk in
            diarizer.speakerManager.reset()
            return try autoreleasepool { try diarizer.performCompleteDiarization(chunk, sampleRate: 16_000).segments }
        }
    case "offline30":
        let manager = OfflineDiarizerManager(config: .default)
        try await manager.prepareModels()
        return try await chunkedTurns(samples) { chunk in
            guard chunk.count >= 16_000 * 3 else { return [] }
            do { return try await manager.process(audio: chunk).segments } catch { return [] }
        }
    case "offlinefull":
        let manager = OfflineDiarizerManager(config: .default)
        try await manager.prepareModels()
        return try await manager.process(audio: samples).segments.map {
            let start = Double($0.startTimeSeconds), end = Double($0.endTimeSeconds)
            return EngineSegment(chunk: 0, start: start, end: end, speech: [[start, end]], embedding: $0.embedding, overlapping: false, label: $0.speakerId)
        }
    case "lseend":
        let variant: LSEENDVariant = switch parts.count > 1 ? parts[1] : "ami" {
        case "dihard3": .dihard3
        case "callhome": .callhome
        default: .ami
        }
        let diarizer = try await LSEENDDiarizer(variant: variant, stepSize: .step100ms, timelineConfig: nil)
        let timeline = try diarizer.processComplete(samples, sourceSampleRate: 16_000, keepingEnrolledSpeakers: nil, finalizeOnCompletion: true, progressCallback: nil)
        return timeline.speakers.flatMap { index, speaker in
            speaker.finalizedSegments.map {
                EngineSegment(chunk: 0, start: Double($0.startTime), end: Double($0.endTime), speech: [[Double($0.startTime), Double($0.endTime)]], embedding: [], overlapping: false, label: "\(index)")
            }
        }.sorted { $0.start < $1.start }
    case "windows":
        return try await windowed(samples, size: parts.count > 1 ? Double(parts[1]) ?? 1.5 : 1.5, hop: parts.count > 2 ? Double(parts[2]) ?? 0.75 : 0.75)
    default:
        throw NSError(domain: "lsbench", code: 1, userInfo: [NSLocalizedDescriptionKey: "unknown engine \(engine)"])
    }
}

private func vadForNotes() async throws -> VadManager {
    let vadModels = try await ModelHub.loadModels(.vad, modelNames: Array(ModelNames.VAD.requiredModels), directory: modelsRoot())
    guard let vadModel = vadModels[ModelNames.VAD.sileroVadFile] else { throw VadError.modelLoadingFailed }
    return VadManager(vadModel: vadModel)
}

private func chunkedTurns(_ samples: [Float], diarize: ([Float]) async throws -> [TimedSpeakerSegment]) async throws -> [EngineSegment] {
    let rate = NotesChunker.sampleRate
    let vad = try await vadForNotes()
    let segmentation = VadSegmentationConfig(minSpeechDuration: 0.3, speechPadding: 0.3)
    var out: [EngineSegment] = []
    var offset = 0
    for (number, chunk) in notesChunks(samples).enumerated() {
        defer { offset += chunk.count }
        if NotesChunker.isSilent(chunk) { continue }
        let speech = try await vad.segmentSpeech(chunk, config: segmentation).map { $0.startSample(sampleRate: rate) ..< $0.endSample(sampleRate: rate) }
        guard Double(speech.reduce(0) { $0 + $1.count }) >= NotesSpeech.minimumSpeechSeconds * Double(rate) else { continue }
        let segments: [SpeakerSegment] = try await diarize(chunk).compactMap { segment in
            let lower = max(0, Int(segment.startTimeSeconds * Float(rate)))
            let upper = min(chunk.count, Int(segment.endTimeSeconds * Float(rate)))
            guard upper > lower else { return nil }
            return SpeakerSegment(localSpeaker: segment.speakerId, range: lower ..< upper, embedding: Voiceprint.normalized(segment.embedding))
        }
        let base = Double(offset) / Double(rate)
        for turn in NotesTurns.turns(from: segments, speech: speech) {
            out.append(EngineSegment(
                chunk: number,
                start: base + Double(turn.range.lowerBound) / Double(rate),
                end: base + Double(turn.range.upperBound) / Double(rate),
                speech: turn.speech.map { [base + Double($0.lowerBound) / Double(rate), base + Double($0.upperBound) / Double(rate)] },
                embedding: turn.embedding, overlapping: turn.overlapping, label: turn.localSpeaker
            ))
        }
    }
    return out
}

/// Silero speech per chunk cut into windows; each window speaks for the middle of its hop, the first and last to the edges of the
/// speech, so the windows of a stretch cover it once.
private func windowed(_ samples: [Float], size: Double, hop: Double) async throws -> [EngineSegment] {
    let rate = NotesChunker.sampleRate
    let vad = try await vadForNotes()
    let segmentation = VadSegmentationConfig(minSpeechDuration: 0.3, speechPadding: 0.3)
    let manager = DiarizerManager()
    manager.initialize(models: try await DiarizerModels.download(to: modelsRoot().appendingPathComponent("speaker-diarization")))
    let window = Int(size * Double(rate)), step = Int(hop * Double(rate))
    var out: [EngineSegment] = []
    var offset = 0
    for (number, chunk) in notesChunks(samples).enumerated() {
        defer { offset += chunk.count }
        if NotesChunker.isSilent(chunk) { continue }
        let speech = try await vad.segmentSpeech(chunk, config: segmentation).map { $0.startSample(sampleRate: rate) ..< $0.endSample(sampleRate: rate) }
        let base = Double(offset) / Double(rate)
        for range in speech where range.count >= rate / 2 {
            var starts = Array(stride(from: range.lowerBound, through: max(range.lowerBound, range.upperBound - window), by: step))
            if let last = starts.last, last + window < range.upperBound { starts.append(range.upperBound - window) }
            for (position, start) in starts.enumerated() {
                let end = min(range.upperBound, start + window)
                // Core ML output is autoreleased: without a pool this loop reached 1.5-2 GB.
                let embedding = try autoreleasepool { try manager.extractSpeakerEmbedding(from: Array(chunk[start ..< end])) }
                let centre = start + (end - start) / 2
                let from = position == 0 ? range.lowerBound : centre - step / 2
                let to = position == starts.count - 1 ? range.upperBound : centre + step / 2
                out.append(EngineSegment(
                    chunk: number, start: base + Double(start) / Double(rate), end: base + Double(end) / Double(rate),
                    speech: [[base + Double(from) / Double(rate), base + Double(to) / Double(rate)]],
                    embedding: Voiceprint.normalized(embedding), overlapping: false, label: nil
                ))
            }
        }
    }
    return out
}

// MARK: speaker-grouping

/// `lsbench speaker-grouping <audio> [--truth 45-135,end30] [--out DIR]`: today's speaker labelling (`fluid30` turns through
/// `SpeakerRegistry.assign` and `consolidated()`, the way Notes does) and the new one (`SpeakerGrouping` over windows) on the same
/// audio, both seeded with `Voiceprints/you.json`. Prints, for each, the labels found, seconds labelled "You" inside and outside
/// `--truth`, and a timeline; `--out` also writes them as `<name>.speaker-grouping.txt` and `.json`.
///
/// `--parity FILE` (repeatable): reads a `windows_2.0_1.0` result of `speaker-engines`, groups it and writes the labelled turns to
/// `<out>/<name>.swift-labels.json` for `scripts/grouping_parity.py` to score against `eval.py`. `--perf N`: times N synthetic turns.
func runSpeakerGroupingBench(_ arguments: [String]) async throws {
    var audioPath: String?
    var truthSpec = ""
    var outPath: String?
    var parityFiles: [String] = []
    var perfTurns: Int?
    var index = 0
    while index < arguments.count {
        let value = index + 1 < arguments.count ? arguments[index + 1] : ""
        switch arguments[index] {
        case "--truth": truthSpec = value; index += 1
        case "--out": outPath = value; index += 1
        case "--parity": parityFiles.append(value); index += 1
        case "--perf": perfTurns = Int(value) ?? 2_000; index += 1
        default:
            if arguments[index].hasPrefix("--") { print("unknown argument \(arguments[index])"); return }
            audioPath = arguments[index]
        }
        index += 1
    }
    if let perfTurns { groupingPerf(perfTurns); return }
    let out = outPath.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
    if let out { try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true) }
    if !parityFiles.isEmpty {
        try groupingParity(parityFiles, out: out ?? URL(fileURLWithPath: ".", isDirectory: true))
        return
    }
    guard let audioPath else {
        print("usage: lsbench speaker-grouping <audio> [--truth 45-135,end30] [--out DIR] | --parity FILE [--parity FILE...] --out DIR | --perf N")
        return
    }
    let voices = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/LegacyScribe/Voiceprints")
    guard let you = VoiceprintStore(directory: voices).load(Voiceprint.userID) else {
        print("no voiceprint at \(voices.appendingPathComponent("\(Voiceprint.userID).json").path)")
        return
    }

    let url = URL(fileURLWithPath: (audioPath as NSString).expandingTildeInPath)
    let samples = try AudioConverter().resampleAudioFile(url)
    let duration = Double(samples.count) / 16_000
    let truth = groupingTruth(truthSpec, duration: duration)
    let name = url.deletingPathExtension().lastPathComponent

    // Today: Notes' turns, then the registry the way NotesClient drives it.
    var started = Date()
    let turnsToday = try await engineSegments(samples, engine: "fluid30")
    var registry = SpeakerRegistry(voiceprints: [you])
    var assigned: [Int] = []
    for turn in turnsToday {
        let seconds = turn.speech.reduce(0) { $0 + $1[1] - $1[0] }
        assigned.append(registry.assign(turn.embedding, seconds: seconds, neighbour: assigned.last))
    }
    let shown = registry.consolidated()
    let today = zip(turnsToday, assigned).map { GroupingTurn(start: $0.start, end: $0.end, speech: $0.speech, label: shown.label($1)) }
    let todayTaken = Date().timeIntervalSince(started)

    // New: windows, then SpeakerGrouping.
    started = Date()
    let windows = try await engineSegments(samples, engine: "windows:\(SpeakerGrouping.windowSeconds):\(SpeakerGrouping.hopSeconds)")
    let windowsTaken = Date().timeIntervalSince(started)
    started = Date()
    let (turnsNew, grouping) = SpeakerGrouping.group(windows: windows.map(groupingWindow), voiceprints: [you])
    let groupingTaken = Date().timeIntervalSince(started)
    var labelNames: [Int: String] = [:]
    var unnamed = 2
    for cluster in grouping.clusters {
        if cluster.identity?.voiceprintID == you.id {
            labelNames[cluster.label] = "You"
        } else {
            labelNames[cluster.label] = "Speaker \(unnamed)"
            unnamed += 1
        }
    }
    let new = zip(turnsNew, grouping.labels).map { turn, label in
        GroupingTurn(start: turn.start, end: turn.end, speech: turn.speech.map { [$0.start, $0.end] }, label: labelNames[label] ?? "?")
    }

    var report = "\(name): \(String(format: "%.1f", duration)) s, truth \(truthSpec.isEmpty ? "(none: everything is outside)" : truthSpec)\n"
    report += "\n== Today: fluid30 turns, SpeakerRegistry.assign, consolidated() (\(String(format: "%.1f", todayTaken)) s) ==\n"
    report += groupingSection(today, truth: truth)
    report += "\n== New: windows \(SpeakerGrouping.windowSeconds)/\(SpeakerGrouping.hopSeconds) s, SpeakerGrouping (windows \(String(format: "%.1f", windowsTaken)) s, grouping \(String(format: "%.3f", groupingTaken)) s) ==\n"
    report += "Clusters, against You: " + grouping.clusters.map { cluster in
        "\(labelNames[cluster.label] ?? "?") \(String(format: "%.0f", cluster.seconds)) s \(String(format: "%.2f", Voiceprint.cosine(cluster.centroid, you.embedding)))"
    }.joined(separator: ", ") + "\n"
    report += groupingSection(new, truth: truth)
    print(report)
    if let out {
        try report.write(to: out.appendingPathComponent("\(name).speaker-grouping.txt"), atomically: true, encoding: .utf8)
        let saved = GroupingFile(audio: url.lastPathComponent, truth: truthSpec, today: today, new: new)
        try JSONEncoder().encode(saved).write(to: out.appendingPathComponent("\(name).speaker-grouping.json"))
        print("Written to \(out.path)")
    }
}

private struct GroupingTurn: Codable {
    var start: Double
    var end: Double
    var speech: [[Double]]
    var label: String
    var seconds: Double { speech.reduce(0) { $0 + $1[1] - $1[0] } }
}

private struct GroupingFile: Codable {
    var audio: String
    var truth: String
    var today: [GroupingTurn]
    var new: [GroupingTurn]
}

private func groupingWindow(_ segment: EngineSegment) -> SpeakerGrouping.Window {
    SpeakerGrouping.Window(
        chunk: segment.chunk, start: segment.start, end: segment.end,
        speech: segment.speech.map { .init(start: $0[0], end: $0[1]) },
        embedding: Voiceprint.normalized(segment.embedding)
    )
}

/// `45-135,885-915,end30`: seconds; `endN` is the last N seconds.
private func groupingTruth(_ spec: String, duration: Double) -> [ClosedRange<Double>] {
    spec.split(separator: ",").compactMap { part in
        let part = part.trimmingCharacters(in: .whitespaces)
        if part.hasPrefix("end"), let tail = Double(part.dropFirst(3)) { return max(0, duration - tail) ... duration }
        let pieces = part.split(separator: "-").compactMap { Double($0) }
        guard pieces.count == 2, pieces[1] > pieces[0], pieces[0] < duration else { return nil }
        return pieces[0] ... min(duration, pieces[1])
    }
}

private func groupingSection(_ turns: [GroupingTurn], truth: [ClosedRange<Double>]) -> String {
    var order: [String] = []
    var seconds: [String: Double] = [:]
    for turn in turns {
        if seconds[turn.label] == nil { order.append(turn.label) }
        seconds[turn.label, default: 0] += turn.seconds
    }
    var inside = 0.0, outside = 0.0
    for turn in turns where turn.label == "You" {
        for span in turn.speech {
            let within = truth.reduce(0) { $0 + max(0, min(span[1], $1.upperBound) - max(span[0], $1.lowerBound)) }
            inside += within
            outside += span[1] - span[0] - within
        }
    }
    var text = "Labels found: \(order.count) (" + order.map { "\($0) \(String(format: "%.0f", seconds[$0] ?? 0)) s" }.joined(separator: ", ") + ")\n"
    text += "Seconds labelled You: inside \(String(format: "%.1f", inside)), outside \(String(format: "%.1f", outside))\n"
    text += "Timeline (start, label, seconds of speech):\n"
    var runs: [(start: Double, label: String, seconds: Double)] = []
    for turn in turns {
        if let last = runs.last, last.label == turn.label {
            runs[runs.count - 1].seconds += turn.seconds
        } else {
            runs.append((turn.start, turn.label, turn.seconds))
        }
    }
    for run in runs {
        text += String(format: "  %3d:%04.1f  ", Int(run.start) / 60, run.start.truncatingRemainder(dividingBy: 60)) + "\(run.label)  " + String(format: "%.1f\n", run.seconds)
    }
    return text
}

/// Groups each cached windows result and writes the labelled turns for `grouping_parity.py`.
private func groupingParity(_ files: [String], out: URL) throws {
    struct Turn: Codable {
        var chunk: Int
        var start: Double
        var end: Double
        var speech: [[Double]]
        var label: Int
    }
    struct File: Codable {
        var audio: String
        var seconds: Double
        var turns: [Turn]
    }
    for path in files {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        let result = try JSONDecoder().decode(EngineResult.self, from: Data(contentsOf: url))
        let started = Date()
        let (turns, grouping) = SpeakerGrouping.group(windows: result.turns.map(groupingWindow), voiceprints: [])
        let taken = Date().timeIntervalSince(started)
        let name = url.deletingPathExtension().lastPathComponent
        let items = zip(turns, grouping.labels).map { turn, label in
            Turn(chunk: turn.chunk, start: turn.start, end: turn.end, speech: turn.speech.map { [$0.start, $0.end] }, label: label)
        }
        try JSONEncoder().encode(File(audio: result.audio, seconds: taken, turns: items)).write(to: out.appendingPathComponent("\(name).swift-labels.json"))
        print("\(name): \(result.turns.count) windows, \(turns.count) turns, \(grouping.clusters.count) clusters, \(String(format: "%.3f", taken)) s")
    }
}

/// Times `SpeakerGrouping.group` on `count` synthetic turns, at two shapes of session.
private func groupingPerf(_ count: Int) {
    func unitNoise() -> [Float] { Voiceprint.normalized((0 ..< Voiceprint.dimensions).map { _ in Float.random(in: -1 ... 1) }) }
    func measure(_ title: String, _ turns: [SpeakerGrouping.Turn]) {
        let started = Date()
        let grouping = SpeakerGrouping.group(turns, voiceprints: [])
        print("\(title): \(turns.count) turns -> \(grouping.clusters.count) clusters, \(String(format: "%.0f", Date().timeIntervalSince(started) * 1000)) ms")
    }
    func turn(_ embedding: [Float], _ index: Int, seconds: Double) -> SpeakerGrouping.Turn {
        SpeakerGrouping.Turn(chunk: index, start: Double(index), end: Double(index) + seconds, speech: [.init(start: Double(index), end: Double(index) + seconds)], embedding: embedding)
    }
    let speakers = (0 ..< 6).map { _ in unitNoise() }
    measure("6 speakers", (0 ..< count).map { index in
        let voice = speakers[index % 6], noise = unitNoise()
        return turn(Voiceprint.normalized(zip(voice, noise).map { 0.8 * $0 + 0.6 * $1 }), index, seconds: 3)
    })
    // Every turn alone, nothing to merge until the small-cluster step: the slowest shape for the scan of the matrix.
    measure("no two alike", (0 ..< count).map { turn(unitNoise(), $0, seconds: 3) })
}
