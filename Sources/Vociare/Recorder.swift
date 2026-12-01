import AVFoundation
import CoreAudio
import FluidAudio
import os

/// Captures the default microphone into memory and reports its level for the overlay.
@MainActor
final class Recorder {
    private var engine: AVAudioEngine?
    private var format: AVAudioFormat?
    private var configurationObserver: NSObjectProtocol?
    private let buffer = SampleBuffer()
    private let logger = Logger(subsystem: "me.ecamel.vociare", category: "Recorder")
    // Turning voice processing on takes over a second, so its engine is set up in the background
    // and kept between recordings, except with Bluetooth audio (see `keepsVoiceEngine`).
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
                    guard let self, self.voiceProcessing, self.engine == nil else { return }
                    self.prepareVoiceEngine()
                }
            }
            if status != noErr { logger.error("Can't follow audio device changes: OSStatus \(status, privacy: .public)") }
        }
    }

    /// `onReady` fires with the first captured audio.
    func start(onReady: @escaping @MainActor () -> Void, onLevel: @escaping @MainActor (Float) -> Void) throws {
        let engine: AVAudioEngine
        if voiceProcessing {
            let device = Self.defaultInputDevice()
            // Not ready yet, or the input device changed since: set it up now.
            if voiceEngine?.device != device { voiceEngine = try VoiceEngine(device: device) }
            engine = voiceEngine!.engine
        } else {
            // A fresh engine per recording picks up input device changes (e.g. headphones plugged in).
            engine = AVAudioEngine()
        }
        buffer.reset()
        let tap = Tap(buffer: buffer, onReady: onReady, onLevel: onLevel)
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
        if voiceProcessing { prepareVoiceEngine() }
        return buffer.drain()
    }

    private func prepareVoiceEngine() {
        guard Self.keepsVoiceEngine else {
            voiceEngine = nil
            return
        }
        let device = Self.defaultInputDevice()
        // While recording, the stop prepares it.
        guard engine == nil, !preparingVoiceEngine, voiceEngine?.device != device else { return }
        preparingVoiceEngine = true
        Task {
            let prepared = await Task.detached { try? VoiceEngine(device: device) }.value
            preparingVoiceEngine = false
            // While recording, `start()` may have cached a newer engine: the stop prepares again anyway.
            guard voiceProcessing, engine == nil else { return }
            if Self.keepsVoiceEngine, Self.defaultInputDevice() == device {
                // A dictation in the meantime may have left one that works.
                if voiceEngine?.device != device { voiceEngine = prepared }
            } else {
                // The devices changed while it was being built, and that call found `preparingVoiceEngine` set.
                prepareVoiceEngine()
            }
        }
    }

    /// Bluetooth headphones drop to mono 16 kHz while a voice processing engine exists, even an idle one
    /// on another microphone, so music sounds muffled: with Bluetooth audio the engine lives only during a dictation.
    private static var keepsVoiceEngine: Bool {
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

    /// Aggregate and virtual devices can play through Bluetooth without saying so, and an unknown transport
    /// can be anything: they count as Bluetooth, since wrongly dropping the engine only costs a slower start.
    nonisolated private static func mayBeBluetooth(_ device: AudioDeviceID) -> Bool {
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr else { return true }
        return [
            kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE, kAudioDeviceTransportTypeAggregate,
            kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeUnknown,
        ].contains(transport)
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

/// Feeds one recording's buffer from the input node; reinstalled with the new format after a reconfiguration.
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
            if !notifiedReady {
                notifiedReady = true
                let onReady = self.onReady
                Task { @MainActor in onReady() }
            }
            let samples = Array(UnsafeBufferPointer(start: channel, count: Int(pcm.frameLength)))
            buffer.append(samples)
            let level = Recorder.normalizedLevel(samples)
            let onLevel = self.onLevel
            Task { @MainActor in onLevel(level) }
        }
        return format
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
