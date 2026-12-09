import AppKit
import AVFoundation
import CoreAudio
import Foundation
import HexCore

/// Core Audio property helpers shared by the tap, the output watcher and the "is the Mac playing" check.
enum CoreAudioProps {
	static func address(
		_ selector: AudioObjectPropertySelector,
		_ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
	) -> AudioObjectPropertyAddress {
		AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
	}

	static func uint32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
		var address = address(selector, scope)
		var value: UInt32 = 0
		var size = UInt32(MemoryLayout<UInt32>.size)
		return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
	}

	static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
		var address = address(selector)
		var value: Unmanaged<CFString>?
		var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
		let status = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0) }
		return status == noErr ? value?.takeRetainedValue() as String? : nil
	}

	static var defaultOutputDevice: AudioObjectID {
		uint32(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice) ?? AudioObjectID(kAudioObjectUnknown)
	}

	/// Headphones, speakers or unknown, from the output's transport type and data source (`OutputKind.classify`).
	static func outputKind(of device: AudioObjectID) -> OutputKind {
		guard device != kAudioObjectUnknown, let transport = uint32(device, kAudioDevicePropertyTransportType) else { return .unknown }
		let dataSource = uint32(device, kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput)
		return OutputKind.classify(transport: transport, dataSource: dataSource)
	}

	static func fourCC(_ value: Int32) -> String {
		let v = UInt32(bitPattern: value)
		let bytes = [UInt8((v >> 24) & 255), UInt8((v >> 16) & 255), UInt8((v >> 8) & 255), UInt8(v & 255)]
		return String(bytes: bytes, encoding: .ascii).map { "'\($0)'" } ?? "\(value)"
	}
}

enum HostClock {
	private static let timebase: mach_timebase_info_data_t = {
		var info = mach_timebase_info_data_t()
		mach_timebase_info(&info)
		return info
	}()

	static func seconds(_ host: UInt64) -> Double {
		Double(host) * Double(timebase.numer) / Double(timebase.denom) / 1e9
	}
}

/// Tells when the default output device changes (or, on the built-in output, when the jack is plugged), with
/// the new device and what kind it is. Cheap: two property listeners, no audio.
final class OutputObserver: @unchecked Sendable {
	private let queue = DispatchQueue(label: "com.genovamongalo.LegacyScribe.OutputObserver")
	private let onChange: @Sendable (AudioObjectID, OutputKind) -> Void
	private var device = AudioObjectID(kAudioObjectUnknown)
	private var defaultBlock: AudioObjectPropertyListenerBlock?
	private var sourceBlock: AudioObjectPropertyListenerBlock?
	private var running = false

	init(onChange: @escaping @Sendable (AudioObjectID, OutputKind) -> Void) {
		self.onChange = onChange
	}

	func start() {
		queue.sync {
			guard !running else { return }
			running = true
			var address = CoreAudioProps.address(kAudioHardwarePropertyDefaultOutputDevice)
			let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.defaultChanged() }
			defaultBlock = block
			AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
			watchSource(of: CoreAudioProps.defaultOutputDevice)
		}
	}

	func stop() {
		queue.sync {
			guard running else { return }
			running = false
			if let defaultBlock {
				var address = CoreAudioProps.address(kAudioHardwarePropertyDefaultOutputDevice)
				AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, defaultBlock)
			}
			defaultBlock = nil
			unwatchSource()
		}
	}

	private func watchSource(of newDevice: AudioObjectID) {
		unwatchSource()
		device = newDevice
		guard newDevice != kAudioObjectUnknown else { return }
		var address = CoreAudioProps.address(kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput)
		let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.sourceChanged() }
		sourceBlock = block
		AudioObjectAddPropertyListenerBlock(newDevice, &address, queue, block)
	}

	private func unwatchSource() {
		if let sourceBlock, device != kAudioObjectUnknown {
			var address = CoreAudioProps.address(kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput)
			AudioObjectRemovePropertyListenerBlock(device, &address, queue, sourceBlock)
		}
		sourceBlock = nil
		device = AudioObjectID(kAudioObjectUnknown)
	}

	private func defaultChanged() {
		guard running else { return }
		let new = CoreAudioProps.defaultOutputDevice
		watchSource(of: new)
		onChange(new, CoreAudioProps.outputKind(of: new))
	}

	private func sourceChanged() {
		guard running else { return }
		onChange(device, CoreAudioProps.outputKind(of: device))
	}
}

/// Captures what the Mac plays (a global Core Audio process tap, our own process excluded) as 16 kHz mono
/// Float32. The sequence is the one measured in the 2026-11-08 spike: tap, aggregate device on the current
/// output with the tap in its tap list, IOProc, `AudioDeviceStart`. `AudioDeviceStart` can block 2-4.5 s on a
/// Bluetooth output, so everything runs on this object's own queue, never on the caller's.
///
/// A default-output change destroys and recreates the aggregate (same tap); the samples missed meanwhile
/// are the caller's to pad (it places each first batch by its host time).
final class MacAudioTap: @unchecked Sendable {
	/// 16 kHz mono samples, the host time of the first one, and whether this is the first batch since the tap
	/// (re)started, so the receiver can place it by its host time and pad what was missed.
	typealias SamplesHandler = @Sendable ([Float], UInt64, Bool) -> Void

	private let onSamples: SamplesHandler
	private let onLevel: @Sendable (Float) -> Void
	private let onStarted: @Sendable (OutputKind) -> Void
	private let onOutputChanged: @Sendable (OutputKind) -> Void
	/// Only zeros while another app plays; true when a tap on this Mac has delivered sound before.
	private let onBlocked: @Sendable (Bool) -> Void
	/// Real sound arrived after `onBlocked` fired (the call unmuted, the permission was granted).
	private let onUnblocked: @Sendable (OutputKind) -> Void
	private let onFailed: @Sendable (String) -> Void
	private let logger = HexLog.notes

	/// Start, stop and device changes. The IOProc runs on `ioQueue`.
	private let queue = DispatchQueue(label: "com.genovamongalo.LegacyScribe.MacAudioTap")
	private let ioQueue = DispatchQueue(label: "com.genovamongalo.LegacyScribe.MacAudioTap.io", qos: .userInitiated)
	private var tapID = AudioObjectID(kAudioObjectUnknown)
	private var aggregateID = AudioObjectID(kAudioObjectUnknown)
	private var procID: AudioDeviceIOProcID?
	private var outputDevice = AudioObjectID(kAudioObjectUnknown)
	private var observer: OutputObserver?
	private var terminateObserver: NSObjectProtocol?

	private let flags = NSLock()
	private var stopRequested = false
	private var blockedFired = false

	/// Every live tap, so app exit can tear them all down.
	private static let live = NSHashTable<MacAudioTap>.weakObjects()
	private static let liveLock = NSLock()

	/// The first time any tap delivers non-zero samples is remembered: from then on "the Mac is playing" can be
	/// decided by tap level (`probe`) instead of running-output processes alone.
	static let confirmedKey = "macAudioTapConfirmed"
	static var confirmed: Bool {
		get { UserDefaults.standard.bool(forKey: confirmedKey) }
		set { UserDefaults.standard.set(newValue, forKey: confirmedKey) }
	}

	init(
		onSamples: @escaping SamplesHandler,
		onLevel: @escaping @Sendable (Float) -> Void = { _ in },
		onStarted: @escaping @Sendable (OutputKind) -> Void = { _ in },
		onOutputChanged: @escaping @Sendable (OutputKind) -> Void = { _ in },
		onBlocked: @escaping @Sendable (Bool) -> Void = { _ in },
		onUnblocked: @escaping @Sendable (OutputKind) -> Void = { _ in },
		onFailed: @escaping @Sendable (String) -> Void = { _ in }
	) {
		self.onSamples = onSamples
		self.onLevel = onLevel
		self.onStarted = onStarted
		self.onOutputChanged = onOutputChanged
		self.onBlocked = onBlocked
		self.onUnblocked = onUnblocked
		self.onFailed = onFailed
	}

	// MARK: - Lifecycle

	/// Starts the tap on its own queue and returns at once; `onStarted` or `onFailed` follows.
	func start() {
		Self.liveLock.withLock { Self.live.add(self) }
		queue.async { [self] in
			guard !isStopRequested else { return }
			startLocked()
		}
	}

	/// Tears the tap and aggregate down on the tap's queue and returns at once.
	func stop() {
		flags.withLock { stopRequested = true }
		queue.async { [self] in tearDown() }
	}

	/// Tears down and waits (app exit, the harness before it exits). May wait out a blocked `AudioDeviceStart`.
	func stopAndWait() {
		flags.withLock { stopRequested = true }
		queue.sync { tearDown() }
	}

	/// App exit: no tap or aggregate is left behind.
	static func tearDownAll() {
		let taps = liveLock.withLock { live.allObjects }
		for tap in taps { tap.stopAndWait() }
	}

	private var isStopRequested: Bool { flags.withLock { stopRequested } }

	private func startLocked() {
		let description = CATapDescription(stereoGlobalTapButExcludeProcesses: Self.ownProcessObjects())
		description.name = "LegacyScribe Notes tap"
		description.isPrivate = true
		description.muteBehavior = .unmuted
		var tap = AudioObjectID(kAudioObjectUnknown)
		let status = AudioHardwareCreateProcessTap(description, &tap)
		guard status == noErr else {
			logger.error("Mac audio tap not created: \(CoreAudioProps.fourCC(status), privacy: .public) (\(status))")
			onFailed("Mac audio tap not created (\(CoreAudioProps.fourCC(status)))")
			Self.liveLock.withLock { Self.live.remove(self) }
			return
		}
		tapID = tap
		logger.notice("Mac audio tap \(tap) created")
		guard buildAggregate(tapUID: description.uuid.uuidString) else {
			tearDown()
			return
		}
		let observer = OutputObserver { [weak self] device, kind in
			self?.queue.async { self?.outputChanged(device: device, kind: kind, tapUID: description.uuid.uuidString) }
		}
		self.observer = observer
		observer.start()
		terminateObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in
			self?.stopAndWait()
		}
		onStarted(CoreAudioProps.outputKind(of: outputDevice))
	}

	/// Our own process object, so the app's sounds (start/stop cues) never reach the notes.
	private static func ownProcessObjects() -> [AudioObjectID] {
		var address = CoreAudioProps.address(kAudioHardwarePropertyTranslatePIDToProcessObject)
		var pid = getpid()
		var object = AudioObjectID(kAudioObjectUnknown)
		var size = UInt32(MemoryLayout<AudioObjectID>.size)
		let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
		return status == noErr && object != kAudioObjectUnknown ? [object] : []
	}

	/// The number of buffers a device's IOProc gets on its input side (0 if it can't be read).
	private static func inputBufferCount(_ device: AudioObjectID) -> Int {
		var address = CoreAudioProps.address(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput)
		var size = UInt32(0)
		guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
		let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
		defer { raw.deallocate() }
		guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, raw) == noErr else { return 0 }
		return Int(raw.assumingMemoryBound(to: AudioBufferList.self).pointee.mNumberBuffers)
	}

	/// Creates the aggregate on the current default output with the tap in it, adds the IOProc and starts it.
	private func buildAggregate(tapUID: String) -> Bool {
		var formatAddress = CoreAudioProps.address(kAudioTapPropertyFormat)
		var format = AudioStreamBasicDescription()
		var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
		guard AudioObjectGetPropertyData(tapID, &formatAddress, 0, nil, &formatSize, &format) == noErr, format.mSampleRate > 0 else {
			onFailed("Mac audio tap has no format")
			return false
		}
		let output = CoreAudioProps.defaultOutputDevice
		guard let outputUID = CoreAudioProps.string(output, kAudioDevicePropertyDeviceUID) else {
			onFailed("No output device for Mac audio")
			return false
		}
		let aggregateUID = UUID().uuidString
		let dictionary: [String: Any] = [
			kAudioAggregateDeviceNameKey: "LegacyScribe Notes tap",
			kAudioAggregateDeviceUIDKey: aggregateUID,
			kAudioAggregateDeviceMainSubDeviceKey: outputUID,
			kAudioAggregateDeviceIsPrivateKey: true,
			kAudioAggregateDeviceIsStackedKey: false,
			kAudioAggregateDeviceTapAutoStartKey: true,
			kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
			kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: tapUID]],
		]
		var aggregate = AudioObjectID(kAudioObjectUnknown)
		var status = AudioHardwareCreateAggregateDevice(dictionary as CFDictionary, &aggregate)
		guard status == noErr else {
			logger.error("Mac audio aggregate not created: \(CoreAudioProps.fourCC(status), privacy: .public)")
			onFailed("Mac audio aggregate not created (\(CoreAudioProps.fourCC(status)))")
			return false
		}
		aggregateID = aggregate
		outputDevice = output
		logger.notice("Mac audio aggregate \(aggregate) created at \(format.mSampleRate, format: .fixed(precision: 0)) Hz × \(format.mChannelsPerFrame)")
		// The output subdevice may also have inputs (a USB headset's microphone); their buffers come before the
		// tap's in the aggregate's input list. Everything before the tap's own buffers is skipped.
		let tapBuffers = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0 ? max(1, Int(format.mChannelsPerFrame)) : 1
		let inputBufferSkip = max(0, Self.inputBufferCount(aggregate) - tapBuffers)
		if inputBufferSkip > 0 { logger.notice("Mac audio skips \(inputBufferSkip) output-device input buffers") }

		let state = IOState(format: format, inputBufferSkip: inputBufferSkip, onSamples: onSamples, onLevel: onLevel, onZeros: { [weak self] seconds in self?.zerosOnly(seconds: seconds) }, onSound: { [weak self] in self?.soundReturned() })
		var proc: AudioDeviceIOProcID?
		status = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, ioQueue) { _, input, inputTime, _, _ in
			state.process(input, host: inputTime.pointee.mHostTime)
		}
		guard status == noErr, let proc else {
			onFailed("Mac audio IOProc not created (\(CoreAudioProps.fourCC(status)))")
			return false
		}
		procID = proc
		guard !isStopRequested else { return false }
		// Blocks 2-4.5 s on a Bluetooth output: this is the tap's own queue.
		let began = Date()
		status = AudioDeviceStart(aggregate, proc)
		logger.notice("Mac audio started in \(Date().timeIntervalSince(began), format: .fixed(precision: 2)) s, status \(status)")
		guard status == noErr else {
			onFailed("Mac audio did not start (\(CoreAudioProps.fourCC(status)))")
			return false
		}
		return true
	}

	private func destroyAggregate() {
		if aggregateID != kAudioObjectUnknown {
			if let procID {
				AudioDeviceStop(aggregateID, procID)
				AudioDeviceDestroyIOProcID(aggregateID, procID)
			}
			let status = AudioHardwareDestroyAggregateDevice(aggregateID)
			logger.notice("Mac audio aggregate \(self.aggregateID) destroyed, status \(status)")
		}
		procID = nil
		aggregateID = AudioObjectID(kAudioObjectUnknown)
	}

	private func tearDown() {
		observer?.stop()
		observer = nil
		if let terminateObserver { NotificationCenter.default.removeObserver(terminateObserver) }
		terminateObserver = nil
		destroyAggregate()
		if tapID != kAudioObjectUnknown {
			let status = AudioHardwareDestroyProcessTap(tapID)
			logger.notice("Mac audio tap \(self.tapID) destroyed, status \(status)")
			tapID = AudioObjectID(kAudioObjectUnknown)
			#if DEBUG
			logger.notice("Mac audio taps left in the system: \(Self.tapCount())")
			#endif
		}
		Self.liveLock.withLock { Self.live.remove(self) }
	}

	#if DEBUG
	private static func tapCount() -> Int {
		var address = CoreAudioProps.address(kAudioHardwarePropertyTapList)
		var size = UInt32(0)
		guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return -1 }
		return Int(size) / MemoryLayout<AudioObjectID>.size
	}
	#endif

	private func outputChanged(device: AudioObjectID, kind: OutputKind, tapUID: String) {
		guard !isStopRequested, tapID != kAudioObjectUnknown else { return }
		if device != outputDevice {
			logger.notice("Mac audio: output changed, rebuilding the aggregate")
			destroyAggregate()
			guard buildAggregate(tapUID: tapUID) else { return }
		}
		onOutputChanged(kind)
	}

	/// Exact zeros while another process has the output running: the permission is probably missing or was
	/// revoked (the OS gives zeros, not an error). Reported after 10 s on a Mac whose tap never delivered
	/// sound, after 60 s once one has (`MacAudioZeros`). Once per tap.
	private func zerosOnly(seconds: Double) {
		let confirmed = Self.confirmed
		guard MacAudioZeros.shouldReport(zeroSeconds: seconds, everDeliveredSound: confirmed),
		      !flags.withLock({ blockedFired }), !Self.otherProcessesRunningOutput().isEmpty else { return }
		flags.withLock { blockedFired = true }
		logger.notice("Mac audio: \(Int(seconds)) s of zeros while another app plays; permission looks missing (sound heard before: \(confirmed))")
		onBlocked(confirmed)
	}

	/// Sound after a reported block: the report is cleared (zeros can be reported again) and the pill's blocked
	/// state goes. Called on the IOProc queue, so the callback hops off it.
	private func soundReturned() {
		let wasBlocked = flags.withLock { () -> Bool in
			defer { blockedFired = false }
			return blockedFired
		}
		guard wasBlocked else { return }
		queue.async { [self] in
			guard !isStopRequested else { return }
			onUnblocked(CoreAudioProps.outputKind(of: outputDevice))
		}
	}

	// MARK: - IOProc

	/// Everything the IOProc touches, kept off the tap object so a rebuild gets fresh state (the sample rate
	/// may differ on the new output).
	private final class IOState: @unchecked Sendable {
		private let inputBufferSkip: Int
		private let channels: Int
		private let nonInterleaved: Bool
		private let rate: Double
		private let inputFormat: AVAudioFormat
		private let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
		private let converter: AVAudioConverter?
		private let onSamples: SamplesHandler
		private let onLevel: @Sendable (Float) -> Void
		/// Called every 10 s of unbroken zeros with how long they have lasted.
		private let onZeros: @Sendable (Double) -> Void
		/// Called when sound arrives after at least one `onZeros` report.
		private let onSound: @Sendable () -> Void
		private var zeroChecked: Double = 0
		private var levelSum: Double = 0
		private var levelCount = 0
		private var zeroFrames = 0
		private var firstDelivered = false

		init(format: AudioStreamBasicDescription, inputBufferSkip: Int, onSamples: @escaping SamplesHandler, onLevel: @escaping @Sendable (Float) -> Void, onZeros: @escaping @Sendable (Double) -> Void, onSound: @escaping @Sendable () -> Void) {
			self.inputBufferSkip = inputBufferSkip
			channels = max(1, Int(format.mChannelsPerFrame))
			nonInterleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
			rate = format.mSampleRate
			inputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.mSampleRate, channels: 1, interleaved: false)!
			converter = AVAudioConverter(from: inputFormat, to: outputFormat)
			self.onSamples = onSamples
			self.onLevel = onLevel
			self.onZeros = onZeros
			self.onSound = onSound
		}

		func process(_ data: UnsafePointer<AudioBufferList>, host: UInt64) {
			let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: data))
			guard let mono = mix(list), !mono.isEmpty else { return }
			let silent = !mono.contains { $0 != 0 }
			if silent {
				zeroFrames += mono.count
				let seconds = Double(zeroFrames) / rate
				if seconds >= zeroChecked + 10 {
					zeroChecked = seconds
					onZeros(seconds)
				}
			} else {
				if zeroChecked > 0 { onSound() }
				zeroFrames = 0
				zeroChecked = 0
				if !MacAudioTap.confirmed { MacAudioTap.confirmed = true }
			}
			guard let samples = convert(mono) else { return }
			for sample in samples { levelSum += Double(sample * sample) }
			levelCount += samples.count
			if levelCount >= 16_000 {
				let rms = (levelSum / Double(levelCount)).squareRoot()
				onLevel(rms > 0 ? Float(20 * log10(rms)) : -160)
				levelSum = 0
				levelCount = 0
			}
			if !samples.isEmpty {
				onSamples(samples, host, !firstDelivered)
				firstDelivered = true
			}
		}

		private func mix(_ list: UnsafeMutableAudioBufferListPointer) -> [Float]? {
			let skip = inputBufferSkip
			guard list.count > skip else { return nil }
			if nonInterleaved, list.count - skip >= 2 {
				guard let first = list[skip].mData, let second = list[skip + 1].mData else { return nil }
				let count = Int(min(list[skip].mDataByteSize, list[skip + 1].mDataByteSize)) / 4
				let left = first.assumingMemoryBound(to: Float.self)
				let right = second.assumingMemoryBound(to: Float.self)
				return (0 ..< count).map { 0.5 * (left[$0] + right[$0]) }
			}
			let buffer = list[skip]
			guard let raw = buffer.mData else { return nil }
			let pointer = raw.assumingMemoryBound(to: Float.self)
			let frames = Int(buffer.mDataByteSize) / 4 / channels
			if channels == 1 { return Array(UnsafeBufferPointer(start: pointer, count: frames)) }
			return (0 ..< frames).map { frame in
				var sum: Float = 0
				for channel in 0 ..< channels { sum += pointer[frame * channels + channel] }
				return sum / Float(channels)
			}
		}

		private func convert(_ mono: [Float]) -> [Float]? {
			guard let converter,
			      let input = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(mono.count)),
			      let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(Double(mono.count) * 16_000 / rate) + 64)
			else { return nil }
			input.frameLength = AVAudioFrameCount(mono.count)
			mono.withUnsafeBufferPointer { input.floatChannelData![0].update(from: $0.baseAddress!, count: mono.count) }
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
			guard error == nil, status != .error, let channel = output.floatChannelData?[0] else { return nil }
			return Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
		}
	}

	// MARK: - Is the Mac playing?

	/// Bundle IDs (or pids) of the other processes that have audio output running. Zoom holds the output open
	/// while silent, so this is only a prefilter: tap level is the real test (`probe`).
	static func otherProcessesRunningOutput() -> [String] {
		otherProcesses(running: kAudioProcessPropertyIsRunningOutput)
	}

	/// Bundle IDs (or pids) of the other processes recording audio input: on headphones, with one playing,
	/// most likely a call (`MacAudioSuggestion.callOnHeadphones`).
	static func otherProcessesRunningInput() -> [String] {
		otherProcesses(running: kAudioProcessPropertyIsRunningInput)
	}

	private static func otherProcesses(running property: AudioObjectPropertySelector) -> [String] {
		var address = CoreAudioProps.address(kAudioHardwarePropertyProcessObjectList)
		var size = UInt32(0)
		let system = AudioObjectID(kAudioObjectSystemObject)
		guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
		var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
		guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else { return [] }
		let own = UInt32(getpid())
		return objects.compactMap { object in
			guard (CoreAudioProps.uint32(object, property) ?? 0) != 0 else { return nil }
			let pid = CoreAudioProps.uint32(object, kAudioProcessPropertyPID) ?? 0
			guard pid != own else { return nil }
			return CoreAudioProps.string(object, kAudioProcessPropertyBundleID) ?? "pid \(pid)"
		}
	}

	/// Runs a tap for about `seconds` of sound and says whether it heard anything at -60 dBFS or louder in any
	/// 1 s. False when the tap could not start or the permission is missing (zeros). Gives up after 15 s.
	static func probe(seconds: Int = 3) async -> Bool {
		await withCheckedContinuation { continuation in
			let state = ProbeState(continuation: continuation, windows: seconds)
			let tap = MacAudioTap(
				onSamples: { _, _, _ in },
				onLevel: { state.level($0) },
				onFailed: { _ in state.finish(false) }
			)
			state.tap = tap
			tap.start()
			DispatchQueue.global().asyncAfter(deadline: .now() + 15) { state.finishHeard() }
		}
	}

	private final class ProbeState: @unchecked Sendable {
		private let lock = NSLock()
		private var continuation: CheckedContinuation<Bool, Never>?
		private var windows: Int
		private var heard = false
		var tap: MacAudioTap?

		init(continuation: CheckedContinuation<Bool, Never>, windows: Int) {
			self.continuation = continuation
			self.windows = windows
		}

		func level(_ dB: Float) {
			let done = lock.withLock { () -> Bool in
				if dB >= -60 { heard = true }
				windows -= 1
				return heard || windows <= 0
			}
			if done { finishHeard() }
		}

		func finishHeard() {
			finish(lock.withLock { heard })
		}

		func finish(_ result: Bool) {
			let pending = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
				defer { continuation = nil }
				return continuation
			}
			guard let pending else { return }
			tap?.stop()
			tap = nil
			pending.resume(returning: result)
		}
	}
}
