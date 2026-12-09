import AppKit
import AVFoundation
import CoreAudio
import Foundation
import HexCore

/// What the Mac-audio track is doing, reported to the engine (and from there to the pill).
enum MacAudioState: Equatable, Sendable {
	case starting
	case on(OutputKind)
	case off
	/// The tap runs but delivers only zeros while another app plays: the permission is probably missing.
	case blocked
	/// The tap could not start or be rebuilt; it is no longer capturing audio.
	case failed(String)
	/// A minute of only zeros while another app plays, on a Mac whose tap has delivered sound before: the
	/// permission may have been revoked, or a call is just quiet. Said, but the track keeps running.
	case silent
	/// The default output changed during a session.
	case outputChanged(OutputKind)
}

/// Microphone capture for a notes session, separate from dictation's `RecordingClient`. Audio is converted
/// to 16 kHz mono, cut by `NotesChunker`, and each chunk lands in `pending/` as a 16-bit WAV: written as
/// `<index>.wav.partial`, synced, then renamed, so the transcribe loop never sees half a chunk.
/// At most ~30 s of audio is ever held in memory.
///
/// With a Mac-audio source (`NotesRecordSource.hasMac`) the Mac's output is a second track in the same chunk
/// (`NotesTwoTrackChunker`, files `<index>.mac.wav` and `<index>.wav`). A mic-only session never touches that
/// path: it keeps the plain `NotesChunker` until the Mac track is added.
final class NotesCaptureController: @unchecked Sendable {
	private let folder: NotesSessionFolder
	private let deviceUID: String?
	private let voiceIsolation: Bool
	private let onChunk: @Sendable (Int) -> Void
	private let onMeter: @Sendable (Meter) -> Void
	private let onFailure: @Sendable (String) -> Void
	private let onMacState: @Sendable (MacAudioState) -> Void
	private let useMacTap: Bool
	private let logger = HexLog.notes
	private let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

	/// Everything below is touched only on `queue`.
	private let queue = DispatchQueue(label: "com.genovamongalo.LegacyScribe.NotesCapture")
	private let queueKey = DispatchSpecificKey<Void>()
	private var terminateObserver: NSObjectProtocol?
	private var engine: AVAudioEngine?
	private var converter: AVAudioConverter?
	private var observer: NSObjectProtocol?
	/// Bumped whenever the engine is torn down, so callbacks from an old engine are dropped.
	private var generation = 0
	private var chunker = NotesChunker()
	private var nextIndex: Int
	/// Chunks that couldn't be written (disk full, say); retried before each later chunk.
	private var unwritten: [(index: Int, samples: [Float])] = []
	private var stopped = false

	// Two-track state, all on `queue`. `twoTrack` is nil for a session that never had Mac audio.
	private var source: NotesRecordSource
	private var twoTrack: NotesTwoTrackChunker?
	private var unwrittenPairs: [NotesChunkPair] = []
	/// The session's sample axis starts at this host time; each track's first buffer is placed by its own.
	private var sessionHost: UInt64 = 0
	private var micPosition = 0
	private var macPosition = 0
	private var micNeedsSync = true
	private var tap: MacAudioTap?

	init(
		folder: NotesSessionFolder,
		firstIndex: Int = 0,
		deviceUID: String?,
		voiceIsolation: Bool = false,
		onChunk: @escaping @Sendable (Int) -> Void,
		onMeter: @escaping @Sendable (Meter) -> Void,
		onFailure: @escaping @Sendable (String) -> Void,
		source: NotesRecordSource = .microphone,
		useMacTap: Bool = true,
		onMacState: @escaping @Sendable (MacAudioState) -> Void = { _ in }
	) {
		self.folder = folder
		self.nextIndex = firstIndex
		self.deviceUID = deviceUID
		self.voiceIsolation = voiceIsolation
		self.onChunk = onChunk
		self.onMeter = onMeter
		self.onFailure = onFailure
		self.source = source
		self.useMacTap = useMacTap
		self.onMacState = onMacState
		if source.hasMac {
			twoTrack = NotesTwoTrackChunker(primary: source.hasMic ? .mic : .mac)
			sessionHost = mach_absolute_time()
		}
		queue.setSpecific(key: queueKey, value: ())
	}

	/// `microphone: false` (the Debug harness feeds the mic) arms no engine.
	func start(microphone: Bool = true) throws {
		try queue.sync {
			guard !stopped else { return }
			if microphone, source.hasMic { try armEngine(reason: "start") }
			if terminateObserver == nil {
				terminateObserver = NotificationCenter.default.addObserver(
					forName: NSApplication.willTerminateNotification, object: nil, queue: nil
				) { [weak self] _ in
					self?.stop()
				}
			}
			if source.hasMac, useMacTap { startTap() }
		}
	}

	/// What the session records right now.
	var currentSource: NotesRecordSource { queue.sync { source } }

	/// Adds the Mac's audio to a running mic-only session, or takes it off a mic + Mac one. The tap starts on
	/// its own queue (`AudioDeviceStart` can block seconds on Bluetooth), so this returns at once.
	func setMacAudio(_ on: Bool) {
		queue.async { [self] in
			guard !stopped else { return }
			if on {
				guard !source.hasMac else { return }
				if twoTrack == nil {
					// Cut what the mic has buffered as its own (short) chunk, then start the shared axis.
					if let tail = chunker.finish() { emit(tail) }
					twoTrack = NotesTwoTrackChunker(primary: .mic)
					sessionHost = mach_absolute_time()
					micPosition = 0
					micNeedsSync = false
				}
				source = .microphoneAndMac
				onMacState(.starting)
				startTap()
			} else {
				guard source.hasMac, source.hasMic else { return }
				tap?.stop()
				tap = nil
				source = .microphone
				onMacState(.off)
			}
		}
	}

	/// Stops the microphone and writes whatever audio is still buffered as the last chunk.
	/// Returns the number of chunks written in total.
	@discardableResult
	func stop() -> Int {
		if DispatchQueue.getSpecific(key: queueKey) != nil { return stopLocked() }
		return queue.sync { stopLocked() }
	}

	private func stopLocked() -> Int {
		guard !stopped else { return nextIndex }
		if let terminateObserver {
			NotificationCenter.default.removeObserver(terminateObserver)
			self.terminateObserver = nil
		}
		stopped = true
		detachEngine()
		tap?.stop()
		tap = nil
		if twoTrack != nil {
			if let tail = twoTrack?.finish() { emitPair(tail) }
		} else if let tail = chunker.finish() {
			emit(tail)
		}
		flushUnwritten()
		let unsaved = unwritten.count + unwrittenPairs.count
		if unsaved > 0 {
			logger.error("Notes capture stopped with \(unsaved) chunks unwritten")
			onFailure("\(unsaved) audio chunks could not be saved")
		}
		return nextIndex
	}

	// MARK: - Engine

	private func armEngine(reason: String) throws {
		let engine = AVAudioEngine()
		let inputNode = engine.inputNode
		// Before choosing the device: turning voice processing on swaps the input unit.
		if voiceIsolation {
			VoiceIsolation.enable(on: engine)
		}
		if let deviceID = Self.deviceID(uid: deviceUID), let unit = inputNode.audioUnit {
			var device = deviceID
			let status = AudioUnitSetProperty(
				unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
				&device, UInt32(MemoryLayout<AudioDeviceID>.size)
			)
			if status != noErr {
				logger.error("Notes capture couldn't select input \(deviceID): \(status); using the default")
			}
		}
		let inputFormat = inputNode.inputFormat(forBus: 0)
		guard inputFormat.sampleRate > 0, let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
			throw NotesCaptureError.noInput
		}
		if inputFormat.channelCount > 1 {
			converter.channelMap = [NSNumber(value: 0)]
		}

		generation += 1
		let generation = generation
		self.converter = converter
		// After a (re)start the mic's first buffer is placed by its host time on the two-track axis.
		micNeedsSync = true
		inputNode.installTap(onBus: 0, bufferSize: 4_096, format: inputFormat) { [weak self] buffer, when in
			guard let self, let copy = Self.clone(buffer) else { return }
			let host = when.isHostTimeValid ? when.hostTime : nil
			queue.async { self.process(copy, generation: generation, host: host) }
		}
		engine.prepare()
		do {
			try engine.start()
		} catch {
			inputNode.removeTap(onBus: 0)
			RetiredAudioEngines.retire(engine)
			self.converter = nil
			throw error
		}
		self.engine = engine
		observer = NotificationCenter.default.addObserver(
			forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
		) { [weak self] _ in
			guard let self else { return }
			queue.async { self.restart(generation: generation) }
		}
		logger.notice("Notes capture armed reason=\(reason, privacy: .public) input=\(inputFormat.sampleRate, format: .fixed(precision: 0)) Hz × \(inputFormat.channelCount)")
	}

	private func detachEngine() {
		generation += 1
		if let observer {
			NotificationCenter.default.removeObserver(observer)
			self.observer = nil
		}
		if let engine {
			engine.inputNode.removeTap(onBus: 0)
			engine.stop()
			RetiredAudioEngines.retire(engine)
		}
		engine = nil
		converter = nil
	}

	/// A device change (headphones plugged in, the selected mic unplugged) stops the engine.
	/// Rebuild it; the chunker and the chunk index carry on, so the session just continues.
	private func restart(generation: Int, attempt: Int = 1) {
		guard !stopped, generation == self.generation else { return }
		detachEngine()
		do {
			try armEngine(reason: "configuration-change")
		} catch {
			logger.error("Notes capture restart \(attempt) failed: \(error.localizedDescription, privacy: .public)")
			guard attempt < 5 else {
				onFailure("The microphone stopped: \(error.localizedDescription)")
				return
			}
			let next = self.generation
			queue.asyncAfter(deadline: .now() + 1) { self.restart(generation: next, attempt: attempt + 1) }
		}
	}

	// MARK: - Audio

	#if DEBUG
	/// 16 kHz mono samples from somewhere other than the microphone (the notes harness feeds a file).
	func ingest(_ samples: [Float]) {
		queue.sync {
			guard !stopped else { return }
			if twoTrack != nil {
				handleMic(samples, host: nil)
				return
			}
			for chunk in chunker.append(samples) {
				emit(chunk)
			}
		}
	}

	/// The Mac track from somewhere other than the tap (the notes harness feeds a file), in step with `ingest`.
	func ingestMac(_ samples: [Float]) {
		queue.sync {
			guard !stopped else { return }
			handleMac(samples, host: nil, first: false)
		}
	}
	#endif

	private func process(_ buffer: AVAudioPCMBuffer, generation: Int, host: UInt64?) {
		guard generation == self.generation, !stopped,
		      let converted = convert(buffer), let channel = converted.floatChannelData?[0]
		else { return }
		let samples = Array(UnsafeBufferPointer(start: channel, count: Int(converted.frameLength)))
		if twoTrack != nil {
			handleMic(samples, host: host)
			return
		}
		onMeter(Self.meter(samples))
		for chunk in chunker.append(samples) {
			emit(chunk)
		}
	}

	// MARK: - Mac audio

	/// The output kind as the session sees it. Debug builds can force one (`LEGACYSCRIBE_OUTPUT_KIND=headphones`)
	/// to exercise the two-track path on a Mac whose output is its built-in speakers.
	private func resolved(_ kind: OutputKind) -> OutputKind {
		#if DEBUG
		if let forced = ProcessInfo.processInfo.environment["LEGACYSCRIBE_OUTPUT_KIND"].flatMap(OutputKind.init(rawValue:)) { return forced }
		#endif
		return kind
	}

	private func startTap() {
		let tap = MacAudioTap(
			onSamples: { [weak self] samples, host, first in
				guard let self else { return }
				queue.async { self.handleMac(samples, host: host, first: first) }
			},
			onStarted: { [weak self] kind in
				guard let self else { return }
				queue.async {
					guard !self.stopped else { return }
					self.onMacState(.on(self.resolved(kind)))
				}
			},
			onOutputChanged: { [weak self] kind in
				guard let self else { return }
				queue.async {
					guard !self.stopped else { return }
					self.onMacState(.outputChanged(self.resolved(kind)))
				}
			},
			onBlocked: { [weak self] afterSound in
				guard let self else { return }
				queue.async { self.onMacState(afterSound ? .silent : .blocked) }
			},
			onUnblocked: { [weak self] kind in
				guard let self else { return }
				queue.async {
					guard !self.stopped else { return }
					// `.on` again: the reducer clears the blocked flag; it shows no notice unless the Mac track is being added.
					self.onMacState(.on(self.resolved(kind)))
				}
			},
			onFailed: { [weak self] message in
				guard let self else { return }
				queue.async {
					guard !self.stopped else { return }
					self.logger.error("Mac audio unavailable: \(message, privacy: .public)")
					if self.source.hasMic {
						// The mic keeps recording; the dead tap goes so Mac audio can be added again.
						self.tap?.stop()
						self.tap = nil
						self.source = .microphone
					}
					self.onMacState(.failed("Mac audio couldn't start: \(message)"))
				}
			}
		)
		self.tap = tap
		tap.start()
	}

	private func hostPosition(_ host: UInt64) -> Int {
		max(0, Int((HostClock.seconds(host) - HostClock.seconds(sessionHost)) * Double(NotesChunker.sampleRate)))
	}

	private func handleMic(_ samples: [Float], host: UInt64?) {
		onMeter(Self.meter(samples))
		guard source.hasMic else { return }
		var position = micPosition
		if let host {
			let hostSamplePosition = hostPosition(host)
			if hostSamplePosition > position + 16_000 {
				logger.notice("Notes mic capture gap: \(hostSamplePosition - position) samples")
				position = hostSamplePosition
			} else if micNeedsSync {
				position = max(position, hostSamplePosition)
			}
		}
		micNeedsSync = false
		micPosition = position + samples.count
		for pair in twoTrack?.append(.mic, samples, position: position) ?? [] {
			emitPair(pair)
		}
	}

	private func handleMac(_ samples: [Float], host: UInt64?, first: Bool) {
		guard !stopped, twoTrack != nil else { return }
		if !source.hasMic { onMeter(Self.meter(samples)) }
		var position = macPosition
		if let host {
			let hostSamplePosition = hostPosition(host)
			if hostSamplePosition > position + 16_000 {
				logger.notice("Notes Mac capture gap: \(hostSamplePosition - position) samples")
				position = hostSamplePosition
			} else if first {
				position = max(position, hostSamplePosition)
			}
		}
		macPosition = position + samples.count
		for pair in twoTrack?.append(.mac, samples, position: position) ?? [] {
			emitPair(pair)
		}
	}

	/// Both tracks are always kept, on any output: echo of the Mac on the mic (speakers) is dropped per turn
	/// after transcription (`NotesEchoFilter`), so a wrong guess about the output never loses the user's voice.
	private func emitPair(_ pair: NotesChunkPair) {
		var pair = pair
		guard pair.mic != nil || pair.mac != nil else { return }
		pair.index = nextIndex
		nextIndex += 1
		flushUnwritten()
		if !writePair(pair) {
			unwrittenPairs.append(pair)
			onFailure("Couldn't save audio; retrying")
		}
	}

	/// `<index>.mac.wav` is renamed into place first and `<index>.wav` last. `onChunk` follows both renames; while
	/// capture runs the engine takes only reported chunks (`NotesSessionFolder.nextChunk`), never half a pair.
	private func writePair(_ pair: NotesChunkPair) -> Bool {
		let fm = FileManager.default
		var partials: [(partial: URL, destination: URL)] = []
		do {
			for (samples, destination) in [(pair.mac, folder.pendingMacChunkURL(pair.index)), (pair.mic, folder.pendingChunkURL(pair.index))] {
				guard let samples else { continue }
				let partial = destination.appendingPathExtension("partial")
				fm.removeItemIfExists(at: partial)
				guard fm.createFile(atPath: partial.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
				let handle = try FileHandle(forWritingTo: partial)
				defer { try? handle.close() }
				try handle.write(contentsOf: PCM16WAV.data(samples: samples))
				try handle.synchronize()
				partials.append((partial, destination))
			}
			for (partial, destination) in partials {
				guard rename(partial.path, destination.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
			}
			onChunk(pair.index)
			return true
		} catch {
			for (partial, _) in partials { fm.removeItemIfExists(at: partial) }
			logger.error("Notes chunk \(pair.index) not written: \(error.localizedDescription, privacy: .public)")
			return false
		}
	}

	private func emit(_ samples: [Float]) {
		let index = nextIndex
		nextIndex += 1
		flushUnwritten()
		if !write(samples, index: index) {
			unwritten.append((index, samples))
			onFailure("Couldn't save audio; retrying")
		}
	}

	private func flushUnwritten() {
		while let first = unwritten.first, write(first.samples, index: first.index) {
			unwritten.removeFirst()
		}
		while let first = unwrittenPairs.first, writePair(first) {
			unwrittenPairs.removeFirst()
		}
	}

	private func write(_ samples: [Float], index: Int) -> Bool {
		let destination = folder.pendingChunkURL(index)
		let partial = destination.appendingPathExtension("partial")
		do {
			let fm = FileManager.default
			fm.removeItemIfExists(at: partial)
			guard fm.createFile(atPath: partial.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
			let handle = try FileHandle(forWritingTo: partial)
			defer { try? handle.close() }
			try handle.write(contentsOf: PCM16WAV.data(samples: samples))
			try handle.synchronize()
			guard rename(partial.path, destination.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
			onChunk(index)
			return true
		} catch {
			logger.error("Notes chunk \(index) not written: \(error.localizedDescription, privacy: .public)")
			return false
		}
	}

	private func convert(_ input: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
		guard let converter else { return nil }
		let capacity = AVAudioFrameCount((Double(input.frameLength) * targetFormat.sampleRate / input.format.sampleRate).rounded(.up) + 32)
		guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return nil }
		var consumed = false
		var error: NSError?
		let status = converter.convert(to: output, error: &error) { _, outStatus in
			if consumed {
				outStatus.pointee = .noDataNow
				return nil
			}
			consumed = true
			outStatus.pointee = .haveData
			return input
		}
		if let error {
			logger.error("Notes capture conversion failed: \(error.localizedDescription, privacy: .public)")
			return nil
		}
		guard status != .error, output.frameLength > 0 else { return nil }
		return output
	}

	private static func meter(_ samples: [Float]) -> Meter {
		guard !samples.isEmpty else { return Meter(averagePower: 0, peakPower: 0) }
		var sum: Float = 0
		var peak: Float = 0
		for sample in samples {
			sum += sample * sample
			peak = max(peak, abs(sample))
		}
		return Meter(averagePower: Double((sum / Float(samples.count)).squareRoot()), peakPower: Double(peak))
	}

	private static func clone(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
		guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return nil }
		copy.frameLength = buffer.frameLength
		let source = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
		let destination = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
		for index in source.indices {
			guard let from = source[index].mData, let to = destination[index].mData else { continue }
			memcpy(to, from, Int(source[index].mDataByteSize))
			destination[index].mDataByteSize = source[index].mDataByteSize
		}
		return copy
	}

	/// The input chosen in Settings (a device UID, or a numeric ID from older settings); nil means the system default.
	static func deviceID(uid: String?) -> AudioDeviceID? {
		guard let uid else { return nil }
		var address = AudioObjectPropertyAddress(
			mSelector: kAudioHardwarePropertyDeviceForUID,
			mScope: kAudioObjectPropertyScopeGlobal,
			mElement: kAudioObjectPropertyElementMain
		)
		var cfUID = uid as CFString
		var deviceID = AudioDeviceID(0)
		var size = UInt32(MemoryLayout<AudioDeviceID>.size)
		let status = withUnsafePointer(to: &cfUID) {
			AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<CFString>.size), $0, &size, &deviceID)
		}
		if status == noErr, deviceID != kAudioObjectUnknown { return deviceID }
		return AudioDeviceID(uid)
	}
}

enum NotesCaptureError: Error, LocalizedError {
	case noInput

	var errorDescription: String? {
		switch self {
		case .noInput: "No microphone input is available"
		}
	}
}
