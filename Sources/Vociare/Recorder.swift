import AVFoundation
import CoreAudio
import FluidAudio
import os

/// Captures the default microphone into memory and reports its level for the overlay.
@MainActor
final class Recorder {
    private var engine: AVAudioEngine?
    private var deviceCapture: DeviceCapture?
    private var format: AVAudioFormat?
    private var configurationObserver: NSObjectProtocol?
    private let buffer = SampleBuffer()
    private let logger = Logger(subsystem: "me.ecamel.vociare", category: "Recorder")
    // Turning voice processing on takes over a second, so its engine is set up in the background
    // and kept between recordings. It's never used with Bluetooth audio (see `allowsVoiceProcessing`).
    private var voiceEngine: VoiceEngine?
    private var preparingVoiceEngine = false

    var voiceProcessing = false {
        didSet { voiceProcessing ? prepareVoiceEngine() : (voiceEngine = nil) }
    }

    init() {
        // Plugging in or switching headphones must drop or rebuild the kept engine before the next dictation.
        for selector in [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDefaultOutputDevice] {
            var address = AudioObjectPropertyAddress(
                mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            let status = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main) {
                [weak self] _, _ in
                MainActor.assumeIsolated {
                    guard let self, self.voiceProcessing, !self.isRecording else { return }
                    self.prepareVoiceEngine()
                }
            }
            if status != noErr { logger.error("Can't follow audio device changes: OSStatus \(status, privacy: .public)") }
        }
    }

    /// `onReady` fires with the first captured audio.
    func start(onReady: @escaping @MainActor () -> Void, onLevel: @escaping @MainActor (Float) -> Void) throws {
        buffer.reset()
        let tap = Tap(buffer: buffer, onReady: onReady, onLevel: onLevel)
        // Bluetooth headphones take half a second to open their microphone, which records at 16 kHz in
        // headset mode. The Mac's own is within reach, since the dictation key is.
        if Self.transportType(Self.defaultInputDevice()).map(Self.bluetoothTransports.contains) == true,
            let builtIn = Self.builtInInputDevice()
        {
            do {
                let capture = try DeviceCapture(device: builtIn, tap: tap)
                try capture.start()
                format = AVAudioFormat(standardFormatWithSampleRate: capture.sampleRate, channels: 1)
                deviceCapture = capture
                return
            } catch {
                logger.error("Can't record from the built-in microphone, using the headphones: \(error, privacy: .public)")
            }
        }
        let engine: AVAudioEngine
        if voiceProcessing, Self.allowsVoiceProcessing {
            let device = Self.defaultInputDevice()
            // Not ready yet, or the input device changed since: set it up now.
            if voiceEngine?.device != device { voiceEngine = try VoiceEngine(device: device) }
            engine = voiceEngine!.engine
        } else {
            // A fresh engine per recording picks up input device changes (e.g. headphones plugged in).
            engine = AVAudioEngine()
        }
        do {
            format = try tap.install(on: engine.inputNode)
        } catch {
            // No stop follows a failed start, so this is the last chance to drop an engine Bluetooth audio can't keep.
            if voiceProcessing { prepareVoiceEngine() }
            throw error
        }
        do {
            try engine.start()
        } catch {
            // The voice engine is kept for the next try, where a second tap on its node would raise an exception;
            // it's rebuilt, in case its state is what failed.
            engine.inputNode.removeTap(onBus: 0)
            if voiceProcessing {
                voiceEngine = nil
                prepareVoiceEngine()
            }
            throw error
        }
        // Voice processing's aggregate device can reconfigure right after start, and a device can change
        // mid-recording: either stops the engine, which doesn't restart on its own.
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.engine === engine, !engine.isRunning else { return }
                engine.inputNode.removeTap(onBus: 0)
                self.format = try? tap.install(on: engine.inputNode)
                try? engine.start()
            }
        }
        self.engine = engine
    }

    /// Stops capturing and returns the recording as 16 kHz mono, the format Parakeet expects.
    func stop() throws -> [Float] {
        let samples = stopCapture()
        guard let format, !samples.isEmpty,
            let mono = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 1),
            let pcm = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(samples.count))
        else { return [] }
        pcm.frameLength = pcm.frameCapacity
        samples.withUnsafeBufferPointer { pcm.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        return try AudioConverter().resampleBuffer(pcm)
    }

    /// Stops capturing and drops the recording.
    func cancel() {
        _ = stopCapture()
    }

    private func stopCapture() -> [Float] {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        deviceCapture?.stop()
        deviceCapture = nil
        if voiceProcessing { prepareVoiceEngine() }
        return buffer.drain()
    }

    private var isRecording: Bool { engine != nil || deviceCapture != nil }

    private func prepareVoiceEngine() {
        guard Self.allowsVoiceProcessing else {
            voiceEngine = nil
            return
        }
        let device = Self.defaultInputDevice()
        // While recording, the stop prepares it.
        guard !isRecording, !preparingVoiceEngine, voiceEngine?.device != device else { return }
        preparingVoiceEngine = true
        Task {
            let prepared = await Task.detached { try? VoiceEngine(device: device) }.value
            preparingVoiceEngine = false
            // While recording, `start()` may have cached a newer engine: the stop prepares again anyway.
            guard voiceProcessing, !isRecording else { return }
            if Self.allowsVoiceProcessing, Self.defaultInputDevice() == device {
                // A dictation in the meantime may have left one that works.
                if voiceEngine?.device != device { voiceEngine = prepared }
            } else {
                // The devices changed while it was being built, and that call found `preparingVoiceEngine` set.
                prepareVoiceEngine()
            }
        }
    }

    /// Bluetooth headphones drop to mono 16 kHz while a voice processing engine exists, even an idle one
    /// on another microphone, and turning one on there delays and cuts the dictation: with Bluetooth audio
    /// dictation goes without it.
    private static var allowsVoiceProcessing: Bool {
        !mayBeBluetooth(defaultInputDevice()) && !mayBeBluetooth(defaultDevice(kAudioHardwarePropertyDefaultOutputDevice))
    }

    /// False on a Mac with no microphone, such as a Mac mini or a closed laptop with none plugged in.
    static var hasInputDevice: Bool { defaultInputDevice() != kAudioObjectUnknown }

    nonisolated private static func defaultInputDevice() -> AudioDeviceID {
        defaultDevice(kAudioHardwarePropertyDefaultInputDevice)
    }

    nonisolated private static func defaultDevice(_ selector: AudioObjectPropertySelector) -> AudioDeviceID {
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        return device
    }

    nonisolated private static let bluetoothTransports = [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE]

    /// Aggregate and virtual devices can play through Bluetooth without saying so, and an unknown transport
    /// can be anything: they count as Bluetooth, since wrongly doing so only costs the noise reduction.
    nonisolated private static func mayBeBluetooth(_ device: AudioDeviceID) -> Bool {
        guard let transport = transportType(device) else { return true }
        return (bluetoothTransports + [
            kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeUnknown,
        ]).contains(transport)
    }

    nonisolated private static func transportType(_ device: AudioDeviceID) -> UInt32? {
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr else { return nil }
        return transport
    }

    /// The Mac's own microphone; nil on a Mac without one, or a laptop with its lid closed.
    nonisolated private static func builtInInputDevice() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return nil }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &devices) == noErr else { return nil }
        return devices.first { device in
            var streams = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain)
            var streamsSize: UInt32 = 0
            AudioObjectGetPropertyDataSize(device, &streams, 0, nil, &streamsSize)
            return transportType(device) == kAudioDeviceTransportTypeBuiltIn && streamsSize > 0
        }
    }

    /// Maps RMS from -50…0 dBFS to 0…1, the range where speech actually moves the bars.
    nonisolated static func normalizedLevel(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        let rms = sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count))
        let db = 20 * log10(max(rms, 1e-7))
        return min(max((db + 50) / 50, 0), 1)
    }
}

/// An engine with voice processing on, bound to the input device that was the default when it was set up.
/// Built off the main thread, then used only on it.
private struct VoiceEngine: @unchecked Sendable {
    let engine = AVAudioEngine()
    let device: AudioDeviceID

    init(device: AudioDeviceID) throws {
        self.device = device
        try engine.inputNode.setVoiceProcessingEnabled(true)
        // By default voice processing turns other audio down while recording.
        engine.inputNode.voiceProcessingOtherAudioDuckingConfiguration = .init(
            enableAdvancedDucking: false, duckingLevel: .min)
    }
}

/// Feeds one recording's buffer from an engine's input node, reinstalled with the new format after a
/// reconfiguration, or from a `DeviceCapture`.
private final class Tap: @unchecked Sendable {
    private let buffer: SampleBuffer
    private let onReady: @MainActor () -> Void
    private let onLevel: @MainActor (Float) -> Void
    // Only touched from the tap block, which runs serially on the audio thread.
    private var notifiedReady = false

    init(buffer: SampleBuffer, onReady: @escaping @MainActor () -> Void, onLevel: @escaping @MainActor (Float) -> Void) {
        self.buffer = buffer
        self.onReady = onReady
        self.onLevel = onLevel
    }

    func install(on input: AVAudioInputNode) throws -> AVAudioFormat {
        let format = input.outputFormat(forBus: 0)
        // With no input device the format is empty, and installing a tap on it raises an exception.
        guard format.sampleRate > 0, format.channelCount > 0 else { throw RecorderError.noInputDevice }
        // Voice processing adds channels and puts the cleaned voice in the first; reading channel 0
        // through floatChannelData only works on non-interleaved float.
        guard format.commonFormat == .pcmFormatFloat32, !format.isInterleaved else { throw RecorderError.unsupportedFormat }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [self] pcm, _ in
            guard let channel = pcm.floatChannelData?[0] else { return }
            receive(Array(UnsafeBufferPointer(start: channel, count: Int(pcm.frameLength))))
        }
        return format
    }

    func receive(_ samples: [Float]) {
        if !notifiedReady {
            notifiedReady = true
            let onReady = self.onReady
            Task { @MainActor in onReady() }
        }
        buffer.append(samples)
        let level = Recorder.normalizedLevel(samples)
        let onLevel = self.onLevel
        Task { @MainActor in onLevel(level) }
    }
}

/// Records one device, mono, through a HAL unit with only its input on. AVAudioEngine always opens the default
/// input first, even when told to use another device: with Bluetooth headphones that alone takes over half a second.
private final class DeviceCapture: @unchecked Sendable {
    let sampleRate: Double
    private let unit: AudioUnit
    private let tap: Tap

    init(device: AudioDeviceID, tap: Tap) throws {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        var instance: AudioUnit?
        guard let component = AudioComponentFindNext(nil, &description),
            AudioComponentInstanceNew(component, &instance) == noErr, let unit = instance
        else { throw RecorderError.noInputDevice }
        do {
            var on: UInt32 = 1
            var off: UInt32 = 0
            var device = device
            let size = UInt32(MemoryLayout<UInt32>.size)
            try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on, size))
            try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &off, size))
            try Self.check(AudioUnitSetProperty(
                unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device,
                UInt32(MemoryLayout<AudioDeviceID>.size)))
            var hardware = AudioStreamBasicDescription()
            var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try Self.check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hardware, &formatSize))
            guard hardware.mSampleRate > 0 else { throw RecorderError.noInputDevice }
            var mono = AudioStreamBasicDescription(
                mSampleRate: hardware.mSampleRate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
                mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32,
                mReserved: 0)
            try Self.check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &mono, formatSize))
            sampleRate = hardware.mSampleRate
        } catch {
            AudioComponentInstanceDispose(unit)
            throw error
        }
        self.unit = unit
        self.tap = tap
    }

    deinit {
        AudioComponentInstanceDispose(unit)
    }

    func start() throws {
        var callback = AURenderCallbackStruct(
            inputProc: { refCon, flags, timestamp, bus, frames, _ in
                Unmanaged<DeviceCapture>.fromOpaque(refCon).takeUnretainedValue().render(flags, timestamp, bus, frames)
            },
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try Self.check(AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &callback,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)))
        try Self.check(AudioUnitInitialize(unit))
        try Self.check(AudioOutputUnitStart(unit))
    }

    func stop() {
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
    }

    private func render(
        _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ timestamp: UnsafePointer<AudioTimeStamp>,
        _ bus: UInt32, _ frames: UInt32
    ) -> OSStatus {
        var samples = [Float](repeating: 0, count: Int(frames))
        let status = samples.withUnsafeMutableBufferPointer { pointer in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: frames * 4, mData: pointer.baseAddress))
            return AudioUnitRender(unit, flags, timestamp, bus, frames, &list)
        }
        if status == noErr { tap.receive(samples) }
        return status
    }

    private static func check(_ status: OSStatus) throws {
        if status != noErr { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
}

enum RecorderError: Error {
    case noInputDevice
    case unsupportedFormat
}

/// The audio tap runs on a realtime thread, so samples cross to the main actor through a lock.
private final class SampleBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []

    func reset() { lock.withLock { samples = [] } }
    func append(_ chunk: [Float]) { lock.withLock { samples += chunk } }
    func drain() -> [Float] { lock.withLock { defer { samples = [] }; return samples } }
}
