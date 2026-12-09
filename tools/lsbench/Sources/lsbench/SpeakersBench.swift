import FluidAudio
import Foundation
import HexCore

/// `lsbench speakers <audio> [--chunk 30] [--truth 45-135,885-915,end30] [--out <dir>] [--voiceprint <file>]
/// [--rebuild]`: replays Notes' speaker labelling over a recording and sweeps the registry's cutoffs.
///
/// Pass 1 (cached): cut the audio into chunks the way Notes does (`NotesChunker`, quietest point between 20 and
/// 30 s; `--chunk N` other than 30 cuts even N-second pieces), then per chunk Silero VAD, FluidAudio's diarizer
/// (`NotesSpeakerSplitter.segments`) and `NotesTurns.turns`; each turn's embedding (the mean of its diarizer
/// segments, unit length) and speech ranges are written to `<out>/cache/<name>-chunk<N>.turns.json`. The
/// models are loaded only when the cache is missing.
///
/// Pass 2: the turns go in order through a copy of `SpeakerRegistry.assign` with four knobs, seeded with the
/// user's voiceprint (`Voiceprint` "you"), and the result is read before and after `consolidated()`.
/// `--truth` lists where the user really spoke (seconds; `endN` = the last N seconds); speech seconds labelled
/// "You" are split into inside and outside those windows.
func runSpeakersBench(_ arguments: [String]) async throws {
    var audioPath: String?
    var chunkSeconds = 30
    var truthSpec = ""
    var outPath = "~/Library/Application Support/LegacyScribe/bench/diarize/cutoffs"
    var voiceprintPath = "~/Library/Application Support/LegacyScribe/Voiceprints/you.json"
    var rebuild = false
    var index = 0
    while index < arguments.count {
        let value = index + 1 < arguments.count ? arguments[index + 1] : ""
        switch arguments[index] {
        case "--chunk": chunkSeconds = Int(value) ?? 30; index += 1
        case "--truth": truthSpec = value; index += 1
        case "--out": outPath = value; index += 1
        case "--voiceprint": voiceprintPath = value; index += 1
        case "--rebuild": rebuild = true
        default:
            if arguments[index].hasPrefix("--") { print("unknown argument \(arguments[index])"); return }
            audioPath = arguments[index]
        }
        index += 1
    }
    guard let audioPath else {
        print("usage: lsbench speakers <audio> [--chunk 30] [--truth 45-135,885-915,end30] [--out DIR] [--voiceprint FILE] [--rebuild]")
        return
    }
    let audioURL = URL(fileURLWithPath: (audioPath as NSString).expandingTildeInPath)
    let outDirectory = URL(fileURLWithPath: (outPath as NSString).expandingTildeInPath, isDirectory: true)
    let cacheDirectory = outDirectory.appendingPathComponent("cache", isDirectory: true)
    try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
    let name = audioURL.deletingPathExtension().lastPathComponent
    let cacheURL = cacheDirectory.appendingPathComponent("\(name)-chunk\(chunkSeconds).turns.json")

    // The user's voiceprint.
    let voiceprintURL = URL(fileURLWithPath: (voiceprintPath as NSString).expandingTildeInPath)
    guard let voiceprint = VoiceprintStore(directory: voiceprintURL.deletingLastPathComponent()).load(voiceprintURL.deletingPathExtension().lastPathComponent) else {
        print("voiceprint \(voiceprintURL.path) doesn't load")
        return
    }

    let cache: SpeakersTurnCache
    if !rebuild, let data = try? Data(contentsOf: cacheURL), let loaded = try? JSONDecoder().decode(SpeakersTurnCache.self, from: data) {
        cache = loaded
        print("Turns from cache \(cacheURL.path): \(cache.turns.count) turns")
    } else {
        cache = try await buildSpeakerTurns(audioURL, chunkSeconds: chunkSeconds)
        try JSONEncoder().encode(cache).write(to: cacheURL)
        print("Turns cached to \(cacheURL.path): \(cache.turns.count) turns")
    }

    let truth = parseTruth(truthSpec, duration: cache.duration)
    let table = sweepSpeakers(cache: cache, voiceprint: voiceprint, truth: truth)
    let report = table.markdown(name: name, cache: cache, truth: truth, truthSpec: truthSpec)
    print(report)
    try report.write(to: outDirectory.appendingPathComponent("\(name)-chunk\(chunkSeconds).md"), atomically: true, encoding: .utf8)
    try table.csv().write(to: outDirectory.appendingPathComponent("\(name)-chunk\(chunkSeconds).csv"), atomically: true, encoding: .utf8)
    print("Written to \(outDirectory.path)")
}

// MARK: Pass 1: chunks, VAD, diarizer, turns

struct SpeakersCachedTurn: Codable {
    var chunk: Int
    var start: Double
    var end: Double
    /// Silero speech inside the turn, seconds from the start of the recording.
    var speech: [[Double]]
    var embedding: [Float]
    var overlapping: Bool
    var speechSeconds: Double { speech.reduce(0) { $0 + ($1[1] - $1[0]) } }
}

struct SpeakersTurnCache: Codable {
    var audio: String
    var duration: Double
    var chunkSeconds: Int
    var chunks: Int
    var turns: [SpeakersCachedTurn]
}

private func buildSpeakerTurns(_ url: URL, chunkSeconds: Int) async throws -> SpeakersTurnCache {
    let rate = NotesChunker.sampleRate
    let samples = try AudioConverter().resampleAudioFile(url)
    print("Audio \(url.lastPathComponent): \(String(format: "%.1f", Double(samples.count) / Double(rate))) s")

    // Chunks as Notes cuts them: fed in one-second pieces like the live capture.
    var chunks: [[Float]] = []
    if chunkSeconds == NotesChunker.maxSeconds {
        var chunker = NotesChunker()
        for start in stride(from: 0, to: samples.count, by: rate) {
            chunks += chunker.append(Array(samples[start ..< min(samples.count, start + rate)]))
        }
        if let rest = chunker.finish() { chunks.append(rest) }
    } else {
        for start in stride(from: 0, to: samples.count, by: chunkSeconds * rate) {
            chunks.append(Array(samples[start ..< min(samples.count, start + chunkSeconds * rate)]))
        }
    }

    let modelsRoot = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/LegacyScribe/Models/fluidaudio")
    let diarizer = DiarizerManager()
    diarizer.initialize(models: try await DiarizerModels.download(to: modelsRoot.appendingPathComponent("speaker-diarization")))
    let vadModels = try await ModelHub.loadModels(.vad, modelNames: Array(ModelNames.VAD.requiredModels), directory: modelsRoot)
    guard let vadModel = vadModels[ModelNames.VAD.sileroVadFile] else { throw VadError.modelLoadingFailed }
    let vad = VadManager(vadModel: vadModel)
    // The notes settings (NotesVoiceDetector).
    let segmentation = VadSegmentationConfig(minSpeechDuration: 0.3, speechPadding: 0.3)

    var turns: [SpeakersCachedTurn] = []
    var offset = 0
    for (number, chunk) in chunks.enumerated() {
        defer { offset += chunk.count }
        if NotesChunker.isSilent(chunk) { continue }
        let speech = try await vad.segmentSpeech(chunk, config: segmentation).map {
            $0.startSample(sampleRate: rate) ..< $0.endSample(sampleRate: rate)
        }
        guard Double(speech.reduce(0) { $0 + $1.count }) >= NotesSpeech.minimumSpeechSeconds * Double(rate) else { continue }

        // NotesSpeakerSplitter.segments, minus the actor.
        diarizer.speakerManager.reset()
        let result = try diarizer.performCompleteDiarization(chunk, sampleRate: rate)
        let segments: [SpeakerSegment] = result.segments.compactMap { segment in
            let lower = max(0, Int(segment.startTimeSeconds * Float(rate)))
            let upper = min(chunk.count, Int(segment.endTimeSeconds * Float(rate)))
            guard upper > lower else { return nil }
            return SpeakerSegment(localSpeaker: segment.speakerId, range: lower ..< upper, embedding: Voiceprint.normalized(segment.embedding))
        }
        let chunkTurns = NotesTurns.turns(from: segments, speech: speech)
        let base = Double(offset) / Double(rate)
        for turn in chunkTurns {
            turns.append(SpeakersCachedTurn(
                chunk: number,
                start: base + Double(turn.range.lowerBound) / Double(rate),
                end: base + Double(turn.range.upperBound) / Double(rate),
                speech: turn.speech.map { [base + Double($0.lowerBound) / Double(rate), base + Double($0.upperBound) / Double(rate)] },
                embedding: turn.embedding,
                overlapping: turn.overlapping
            ))
        }
        if number % 10 == 0 { print("  chunk \(number + 1)/\(chunks.count): \(chunkTurns.count) turns") }
    }
    return SpeakersTurnCache(audio: url.lastPathComponent, duration: Double(samples.count) / Double(rate), chunkSeconds: chunkSeconds, chunks: chunks.count, turns: turns)
}

// MARK: Truth

private func parseTruth(_ spec: String, duration: Double) -> [ClosedRange<Double>] {
    spec.split(separator: ",").compactMap { part in
        let part = part.trimmingCharacters(in: .whitespaces)
        if part.hasPrefix("end"), let tail = Double(part.dropFirst(3)) { return max(0, duration - tail) ... duration }
        let pieces = part.split(separator: "-").compactMap { Double($0) }
        guard pieces.count == 2, pieces[1] > pieces[0] else { return nil }
        return pieces[0] ... min(duration, pieces[1])
    }
}

// MARK: Pass 2: the sweep

struct SpeakerParams: Hashable {
    var youCut: Float
    var margin: Float
    var youMinSeconds: Double
    var sameSpeaker: Float
    /// Today: a short turn matching no one follows the turn before it, even when that was "You".
    var neighbourMayBeYou: Bool

    var isToday: Bool { youCut == 0.4 && margin == 0 && youMinSeconds == 0 && sameSpeaker == 0.5 && neighbourMayBeYou }
}

struct SpeakerOutcome {
    var youIn = 0.0, youOut = 0.0
    var count = 0
    /// Speakers with at least 20 s of speech.
    var big = 0
    /// Seconds of user speech inside the windows that went to someone else (what a fix may cost).
    var lostIn = 0.0
}

struct SpeakerRow {
    var params: SpeakerParams
    var before: SpeakerOutcome
    var after: SpeakerOutcome
    /// `consolidated()` with the stray-to-user cutoff raised to the "You" cutoff.
    var afterStrict: SpeakerOutcome
}

/// A copy of `SpeakerRegistry.assign` with the four knobs. The "You" gate:
/// the best voiceprint score must reach `youCut`, beat the best other speaker by `margin` (0 = no check, as
/// today) and the turn must have `youMinSeconds` of speech; a turn that fails the gate goes on as any other
/// (best unnamed speaker at `sameSpeaker`, else the short-turn fallback without "You" as a neighbour, else a
/// new speaker once it has `minNewSpeakerSeconds`).
private func assign(
    _ registry: inout [SpeakerRegistry.Speaker], embedding: [Float], seconds: Double, neighbour: Int?, params: SpeakerParams
) -> Int {
    let vector = Voiceprint.normalized(embedding)
    func best(fixed: Bool) -> (index: Int, score: Float)? {
        registry.indices.filter { registry[$0].fixed == fixed }
            .map { ($0, Voiceprint.cosine(vector, registry[$0].embedding)) }
            .max { $0.1 < $1.1 }
    }
    var gateFailed = false
    if let match = best(fixed: true), match.score >= params.youCut {
        let other = best(fixed: false)?.score ?? -1
        if (params.margin == 0 || match.score - other >= params.margin) && seconds >= params.youMinSeconds {
            registry[match.index].seconds += seconds
            registry[match.index].turns += 1
            return registry[match.index].id
        }
        gateFailed = true
    }
    if let match = best(fixed: false), match.score >= params.sameSpeaker {
        var speaker = registry[match.index]
        speaker.embedding = Voiceprint.normalizedMean([speaker.embedding, vector], weights: [max(speaker.seconds, 1e-3), max(seconds, 1e-3)])
        speaker.seconds += seconds
        speaker.turns += 1
        registry[match.index] = speaker
        return speaker.id
    }
    if seconds < SpeakerRegistry.minNewSpeakerSeconds {
        var neighbour = neighbour
        if let id = neighbour, registry.first(where: { $0.id == id })?.fixed == true, gateFailed || !params.neighbourMayBeYou {
            neighbour = nil
        }
        let fallback = best(fixed: false).flatMap { $0.score >= SpeakerRegistry.shortTurnFloor ? $0.index : nil }
            ?? neighbour.flatMap { id in registry.firstIndex { $0.id == id } }
        if let index = fallback {
            registry[index].seconds += seconds
            registry[index].turns += 1
            return registry[index].id
        }
    }
    let id = (registry.map(\.id).filter { $0 < SpeakerRegistry.rememberedIDBase }.max() ?? 0) + 1
    registry.append(SpeakerRegistry.Speaker(id: id, name: nil, voiceprintID: nil, fixed: false, embedding: vector, seconds: seconds, turns: 1))
    return id
}

/// `SpeakerRegistry.consolidated()` for registries without names (rule 3 only), with the stray's merge cutoff
/// as a parameter. At 0.4 it must agree with the real one; the sweep checks.
private func consolidatedAliases(_ speakers: [SpeakerRegistry.Speaker], strayCut: Float) -> [Int: Int] {
    var aliases: [Int: Int] = [:]
    func resolved(_ id: Int) -> Int {
        var id = id
        for _ in 0 ..< speakers.count { guard let next = aliases[id] else { break }; id = next }
        return id
    }
    let heard = speakers.filter { $0.turns > 0 }
    let total = heard.reduce(0) { $0 + $1.seconds }
    func isStray(_ s: SpeakerRegistry.Speaker) -> Bool {
        !s.fixed && s.name == nil && s.seconds < SpeakerRegistry.strayMaxSeconds && s.seconds < total * SpeakerRegistry.strayMaxShare
    }
    var settled = heard.filter { !isStray($0) }
    for stray in heard.filter(isStray).sorted(by: { $0.seconds > $1.seconds }) {
        if let (target, score) = settled.map({ ($0, Voiceprint.cosine(stray.embedding, $0.embedding)) }).max(by: { $0.1 < $1.1 }),
           score >= strayCut {
            aliases[stray.id] = resolved(target.id)
        }
        settled.append(stray)
    }
    return aliases
}

private struct SweepTable {
    var rows: [SpeakerRow]
    var totalSpeech: Double
    var speechInside: Double
    var userTurnsAtToday: Int
    var mismatches: Int

    func markdown(name: String, cache: SpeakersTurnCache, truth: [ClosedRange<Double>], truthSpec: String) -> String {
        func f(_ v: Double) -> String { String(format: "%.0f", v) }
        var out = "# Speaker cutoffs sweep: \(name)\n\n"
        out += "\(cache.audio), \(f(cache.duration)) s, \(cache.chunks) chunks of up to \(cache.chunkSeconds) s, \(cache.turns.count) turns, \(f(totalSpeech)) s of speech"
        out += truthSpec.isEmpty ? " (no truth windows: inside/outside columns are 0/all)\n" : "; truth windows \(truthSpec) (\(f(speechInside)) s of the speech lies inside them).\n"
        out += "\nColumns: You in = seconds of turns given to the user's voiceprint speaker that lie inside the truth windows; You out = outside (false). n = speakers heard; n20 = speakers with 20 s or more. "
        out += "\"before\" = the registry as assigned; \"after\" = after `consolidated()`; \"after*\" = consolidated with strays merging into the user only at the \"You\" cutoff instead of 0.4. "
        out += "Margin 0 = no margin check (today). Min = minimum speech seconds for a turn to be \"You\". Same = same-speaker threshold. NbrYou = a short unmatched turn may follow a \"You\" turn (today).\n\n"
        out += "| You cut | Margin | Min s | Same | NbrYou | before in | before out | n | n20 | after in | after out | n | n20 | after* in | after* out | n | n20 |\n|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|\n"
        for row in rows {
            let p = row.params
            out += "| \(p.youCut)\(p.isToday ? " **today**" : "") | \(p.margin) | \(p.youMinSeconds) | \(p.sameSpeaker) | \(p.neighbourMayBeYou ? "yes" : "no")"
            for o in [row.before, row.after, row.afterStrict] { out += " | \(f(o.youIn)) | \(f(o.youOut)) | \(o.count) | \(o.big)" }
            out += " |\n"
        }
        out += "\nconsolidated() mirror check against the real one at 0.4: \(mismatches) mismatches over \(rows.count) rows.\n"
        return out
    }

    func csv() -> String {
        var out = "youCut,margin,minSeconds,sameSpeaker,neighbourMayBeYou,beforeIn,beforeOut,beforeN,beforeN20,afterIn,afterOut,afterN,afterN20,afterStrictIn,afterStrictOut,afterStrictN,afterStrictN20\n"
        for row in rows {
            let p = row.params
            out += "\(p.youCut),\(p.margin),\(p.youMinSeconds),\(p.sameSpeaker),\(p.neighbourMayBeYou)"
            for o in [row.before, row.after, row.afterStrict] { out += String(format: ",%.2f,%.2f,%d,%d", o.youIn, o.youOut, o.count, o.big) }
            out += "\n"
        }
        return out
    }
}

private func sweepSpeakers(cache: SpeakersTurnCache, voiceprint: Voiceprint, truth: [ClosedRange<Double>]) -> SweepTable {
    // Seconds of each turn's speech inside the truth windows.
    let inside: [Double] = cache.turns.map { turn in
        turn.speech.reduce(0) { sum, range in
            sum + truth.reduce(0) { $0 + max(0, min(range[1], $1.upperBound) - max(range[0], $1.lowerBound)) }
        }
    }
    let totals = cache.turns.map(\.speechSeconds)

    var rows: [SpeakerRow] = []
    var mismatches = 0
    let seed = SpeakerRegistry(voiceprints: [voiceprint]).speakers
    for youCut: Float in [0.4, 0.5, 0.55, 0.6] {
        for margin: Float in [0, 0.05, 0.1] {
            for minSeconds in [0.0, 1.5, 3.0] {
                for same: Float in [0.4, 0.5, 0.6] {
                    for nbr in [true, false] {
                        let params = SpeakerParams(youCut: youCut, margin: margin, youMinSeconds: minSeconds, sameSpeaker: same, neighbourMayBeYou: nbr)
                        var speakers = seed
                        var assigned: [Int] = []
                        var last: Int?
                        for (number, turn) in cache.turns.enumerated() {
                            let id = assign(&speakers, embedding: turn.embedding, seconds: totals[number], neighbour: last, params: params)
                            assigned.append(id)
                            last = id
                        }
                        let userID = seed[0].id
                        func outcome(_ resolve: (Int) -> Int) -> SpeakerOutcome {
                            var o = SpeakerOutcome()
                            let user = resolve(userID)
                            for (number, id) in assigned.enumerated() {
                                if resolve(id) == user {
                                    o.youIn += inside[number]
                                    o.youOut += totals[number] - inside[number]
                                }
                            }
                            let heard = speakers.filter { $0.turns > 0 }
                            o.count = Set(heard.map { resolve($0.id) }).count
                            var seconds: [Int: Double] = [:]
                            for speaker in heard { seconds[resolve(speaker.id), default: 0] += speaker.seconds }
                            o.big = seconds.values.filter { $0 >= 20 }.count
                            return o
                        }
                        func resolver(_ aliases: [Int: Int]) -> (Int) -> Int {
                            { id in
                                var id = id
                                for _ in 0 ..< speakers.count { guard let next = aliases[id] else { break }; id = next }
                                return id
                            }
                        }
                        // The real consolidated(), through the registry's own Codable form.
                        let real = realConsolidated(speakers)
                        let mirror = consolidatedAliases(speakers, strayCut: SpeakerRegistry.matchThreshold)
                        let mirrorResolve = resolver(mirror)
                        if speakers.contains(where: { real.resolved($0.id) != mirrorResolve($0.id) }) { mismatches += 1 }
                        rows.append(SpeakerRow(
                            params: params,
                            before: outcome { $0 },
                            after: outcome { real.resolved($0) },
                            afterStrict: outcome(resolver(consolidatedAliases(speakers, strayCut: youCut)))
                        ))
                    }
                }
            }
        }
    }
    // Cost of a fix: user speech inside the windows that "You" lost against today's (before consolidation).
    if let today = rows.first(where: { $0.params.isToday }) {
        for index in rows.indices {
            rows[index].before.lostIn = max(0, today.before.youIn - rows[index].before.youIn)
            rows[index].after.lostIn = max(0, today.after.youIn - rows[index].after.youIn)
            rows[index].afterStrict.lostIn = max(0, today.after.youIn - rows[index].afterStrict.youIn)
        }
    }
    return SweepTable(rows: rows, totalSpeech: totals.reduce(0, +), speechInside: inside.reduce(0, +), userTurnsAtToday: 0, mismatches: mismatches)
}

/// A `SpeakerRegistry` holding `speakers`, built through its Codable form (the array is `private(set)`).
private func realConsolidated(_ speakers: [SpeakerRegistry.Speaker]) -> SpeakerRegistry {
    struct Box: Codable { var speakers: [SpeakerRegistry.Speaker] }
    let data = try! JSONEncoder().encode(Box(speakers: speakers))
    return try! JSONDecoder().decode(SpeakerRegistry.self, from: data).consolidated()
}
