import AVFoundation
import CoreAudio
import CoreMedia
import Foundation

// MARK: - Live Microphone Health State (OS Mute, 0% Input Gain & All-Zero Digital Silence)

enum MicHealthState: Equatable {
    case disabled
    case healthy
    case permissionDenied
    case noDevice
    case mutedByOS(deviceName: String)
    case zeroInputGain(deviceName: String)
    case digitalSilenceFlatline(deviceName: String)

    var isWarning: Bool {
        switch self {
        case .mutedByOS, .zeroInputGain, .digitalSilenceFlatline, .permissionDenied:
            return true
        case .disabled, .healthy, .noDevice:
            return false
        }
    }

    var shortReadout: String {
        switch self {
        case .disabled:
            return "Audio Off (Video-Only)"
        case .healthy:
            return "48 kHz AAC Ready"
        case .permissionDenied:
            return "⚠ Mic Permission Off (No Audio)"
        case .noDevice:
            return "No Mic (Video-Only)"
        case .mutedByOS:
            return "⚠ MIC MUTED in macOS (No Audio!)"
        case .zeroInputGain:
            return "⚠ MIC INPUT 0% in macOS (No Audio!)"
        case .digitalSilenceFlatline:
            return "⚠ SILENT MIC (All-Zero Signal!)"
        }
    }

    var hudWarningSummary: String? {
        switch self {
        case .mutedByOS(let name):
            return "⚠ MICROPHONE MUTED IN MACOS (\(name)): Clips will have NO audio until unmuted. Click 'Fix Mic'."
        case .zeroInputGain(let name):
            return "⚠ MICROPHONE INPUT VOLUME IS 0% (\(name)): Clips will have NO audio. Click 'Fix Mic'."
        case .digitalSilenceFlatline(let name):
            return "⚠ MICROPHONE STREAM IS PURE SILENCE (\(name)): Check mute switch, lid, or Sound Input settings."
        case .permissionDenied:
            return "⚠ MICROPHONE PERMISSION DENIED: Clips will record Video-Only until Microphone access is allowed."
        case .disabled, .healthy, .noDevice:
            return nil
        }
    }
}

struct CoreAudioInputStatus: Equatable {
    let deviceID: AudioDeviceID
    let isMuted: Bool
    let volumeScalar: Float32?
    let canSetMute: Bool
    let canSetVolume: Bool
}

// MARK: - Digital All-Zero Flatline Detector (Thread-Safe on mediaSampleQueue)

/// Distinguishes a dead/muted digital-zero stream (`sample == 0` continuously) from a real quiet room
/// (where microphone preamp + ADC thermal floor always contains non-zero LSB dithering).
final class DigitalSilenceDetector {
    private var consecutiveZeroSamples: Int64 = 0
    private var totalObservedSamples: Int64 = 0
    private let flatlineThresholdSeconds: Double

    init(flatlineThresholdSeconds: Double = 2.5) {
        self.flatlineThresholdSeconds = max(0.5, flatlineThresholdSeconds)
    }

    func reset() {
        consecutiveZeroSamples = 0
        totalObservedSamples = 0
    }

    /// Feeds mono Int16 PCM samples and returns `true` if the stream has been 100% exact digital zero
    /// (`0x0000`) for at least `flatlineThresholdSeconds`.
    @discardableResult
    func observePCM16(_ samples: UnsafePointer<Int16>, count: Int, sampleRate: Int = 48_000) -> Bool {
        guard count > 0, sampleRate > 0 else { return false }
        var sawNonZero = false
        for i in 0..<count {
            if samples[i] != 0 {
                sawNonZero = true
                break
            }
        }
        totalObservedSamples += Int64(count)
        if sawNonZero {
            consecutiveZeroSamples = 0
            return false
        }
        consecutiveZeroSamples += Int64(count)
        let thresholdSamples = Int64((flatlineThresholdSeconds * Double(sampleRate)).rounded())
        return consecutiveZeroSamples >= thresholdSamples
    }

    var isFlatlineSilent: Bool {
        return consecutiveZeroSamples >= Int64((flatlineThresholdSeconds * 48_000.0).rounded())
    }
}

// MARK: - Format-Safe Audio Buffer Extractor

enum AudioSampleExtractor {
    /// Extracts mono 16-bit signed PCM samples from an arbitrary linear PCM `CMSampleBuffer`
    /// (Int16, Int32, or Float32; mono or multi-channel; interleaved or non-interleaved).
    static func extractMonoPCM16(from sampleBuffer: CMSampleBuffer) -> (samples: [Int16], sampleRate: Int)? {
        guard let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc) else {
            return nil
        }
        let asbd = asbdPtr.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM else { return nil }

        let sampleRate = max(8_000, Int(asbd.mSampleRate.rounded()))
        let channels = max(1, Int(asbd.mChannelsPerFrame))
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let bits = Int(asbd.mBitsPerChannel)

        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        var totalLen = 0
        var ptr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(
            block,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLen,
            dataPointerOut: &ptr
        ) == noErr, let rawPtr = ptr, totalLen > 0 else {
            return nil
        }

        let numFrames = Int(CMSampleBufferGetNumSamples(sampleBuffer))
        guard numFrames > 0 else { return nil }

        if !isFloat && bits == 16 && channels == 1 && !isNonInterleaved {
            let count = min(numFrames, totalLen / 2)
            guard count > 0 else { return nil }
            var out = [Int16](repeating: 0, count: count)
            rawPtr.withMemoryRebound(to: Int16.self, capacity: count) { src in
                out.withUnsafeMutableBufferPointer { dst in
                    if let d = dst.baseAddress {
                        d.initialize(from: src, count: count)
                    }
                }
            }
            return (out, sampleRate)
        }

        var out = [Int16](repeating: 0, count: numFrames)

        if isFloat && bits == 32 {
            let totalFloats = totalLen / 4
            rawPtr.withMemoryRebound(to: Float32.self, capacity: totalFloats) { src in
                if isNonInterleaved {
                    let framesAvail = min(numFrames, totalFloats / channels)
                    for f in 0..<framesAvail {
                        var sum: Float32 = 0
                        for ch in 0..<channels {
                            sum += src[ch * framesAvail + f]
                        }
                        let avg = max(-1.0, min(1.0, sum / Float32(channels)))
                        out[f] = Int16((avg * 32767.0).rounded())
                    }
                } else {
                    let framesAvail = min(numFrames, totalFloats / channels)
                    for f in 0..<framesAvail {
                        var sum: Float32 = 0
                        for ch in 0..<channels {
                            sum += src[f * channels + ch]
                        }
                        let avg = max(-1.0, min(1.0, sum / Float32(channels)))
                        out[f] = Int16((avg * 32767.0).rounded())
                    }
                }
            }
            return (out, sampleRate)
        }

        if !isFloat && bits == 16 {
            let totalInt16 = totalLen / 2
            rawPtr.withMemoryRebound(to: Int16.self, capacity: totalInt16) { src in
                let framesAvail = min(numFrames, totalInt16 / channels)
                if isNonInterleaved {
                    for f in 0..<framesAvail {
                        var sum = 0
                        for ch in 0..<channels {
                            sum += Int(src[ch * framesAvail + f])
                        }
                        out[f] = Int16(max(-32768, min(32767, sum / channels)))
                    }
                } else {
                    for f in 0..<framesAvail {
                        var sum = 0
                        for ch in 0..<channels {
                            sum += Int(src[f * channels + ch])
                        }
                        out[f] = Int16(max(-32768, min(32767, sum / channels)))
                    }
                }
            }
            return (out, sampleRate)
        }

        if !isFloat && bits == 32 {
            let totalInt32 = totalLen / 4
            rawPtr.withMemoryRebound(to: Int32.self, capacity: totalInt32) { src in
                let framesAvail = min(numFrames, totalInt32 / channels)
                for f in 0..<framesAvail {
                    var sum: Int64 = 0
                    for ch in 0..<channels {
                        let idx = isNonInterleaved ? (ch * framesAvail + f) : (f * channels + ch)
                        sum += Int64(src[idx] >> 16)
                    }
                    out[f] = Int16(max(-32768, min(32767, sum / Int64(channels))))
                }
            }
            return (out, sampleRate)
        }

        return nil
    }
}

// MARK: - Public CoreAudio Microphone Input Monitor (100% App Sandbox & MAS Safe)

final class CoreAudioMicMonitor {
    private var observedDeviceID: AudioDeviceID = 0
    private var defaultInputListenerInstalled = false
    private var deviceListenersInstalled = false
    private let callbackQueue = DispatchQueue.main

    var onMicPropertyChanged: (() -> Void)?
    var onInputDeviceChanged: (() -> Void)?

    private var defaultDeviceBlock: AudioObjectPropertyListenerBlock?
    private var muteListenerBlock: AudioObjectPropertyListenerBlock?
    private var volumeListenerBlock: AudioObjectPropertyListenerBlock?
    private var aliveListenerBlock: AudioObjectPropertyListenerBlock?

    deinit {
        stopMonitoring()
    }

    func startMonitoring(deviceUID: String?) {
        stopMonitoring()

        let defBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.onInputDeviceChanged?()
        }
        defaultDeviceBlock = defBlock
        var defAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &defAddr,
            callbackQueue,
            defBlock
        ) == noErr {
            defaultInputListenerInstalled = true
        }

        guard let devID = Self.resolveInputDeviceID(preferredUID: deviceUID) else { return }
        observedDeviceID = devID

        let mBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.onMicPropertyChanged?()
        }
        let vBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.onMicPropertyChanged?()
        }
        let aBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.onInputDeviceChanged?()
        }
        muteListenerBlock = mBlock
        volumeListenerBlock = vBlock
        aliveListenerBlock = aBlock

        for elem: UInt32 in [kAudioObjectPropertyElementMain, 1] {
            var mAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioObjectPropertyScopeInput,
                mElement: elem
            )
            if AudioObjectHasProperty(devID, &mAddr) {
                AudioObjectAddPropertyListenerBlock(devID, &mAddr, callbackQueue, mBlock)
            }

            var vAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioObjectPropertyScopeInput,
                mElement: elem
            )
            if AudioObjectHasProperty(devID, &vAddr) {
                AudioObjectAddPropertyListenerBlock(devID, &vAddr, callbackQueue, vBlock)
            }
        }

        var aliveAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(devID, &aliveAddr) {
            AudioObjectAddPropertyListenerBlock(devID, &aliveAddr, callbackQueue, aBlock)
        }

        deviceListenersInstalled = true
    }

    func stopMonitoring() {
        if defaultInputListenerInstalled, let blk = defaultDeviceBlock {
            var defAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultInputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defAddr, callbackQueue, blk)
        }
        defaultInputListenerInstalled = false
        defaultDeviceBlock = nil

        if deviceListenersInstalled && observedDeviceID != 0 {
            let devID = observedDeviceID
            if let mBlock = muteListenerBlock {
                for elem: UInt32 in [kAudioObjectPropertyElementMain, 1] {
                    var mAddr = AudioObjectPropertyAddress(
                        mSelector: kAudioDevicePropertyMute,
                        mScope: kAudioObjectPropertyScopeInput,
                        mElement: elem
                    )
                    if AudioObjectHasProperty(devID, &mAddr) {
                        AudioObjectRemovePropertyListenerBlock(devID, &mAddr, callbackQueue, mBlock)
                    }
                }
            }
            if let vBlock = volumeListenerBlock {
                for elem: UInt32 in [kAudioObjectPropertyElementMain, 1] {
                    var vAddr = AudioObjectPropertyAddress(
                        mSelector: kAudioDevicePropertyVolumeScalar,
                        mScope: kAudioObjectPropertyScopeInput,
                        mElement: elem
                    )
                    if AudioObjectHasProperty(devID, &vAddr) {
                        AudioObjectRemovePropertyListenerBlock(devID, &vAddr, callbackQueue, vBlock)
                    }
                }
            }
            if let aBlock = aliveListenerBlock {
                var aliveAddr = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyDeviceIsAlive,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )
                if AudioObjectHasProperty(devID, &aliveAddr) {
                    AudioObjectRemovePropertyListenerBlock(devID, &aliveAddr, callbackQueue, aBlock)
                }
            }
        }
        deviceListenersInstalled = false
        observedDeviceID = 0
        muteListenerBlock = nil
        volumeListenerBlock = nil
        aliveListenerBlock = nil
    }

    static func resolveInputDeviceID(preferredUID: String?) -> AudioDeviceID? {
        if let targetUID = preferredUID, !targetUID.isEmpty {
            var propAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDevices,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var dataSize: UInt32 = 0
            if AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &propAddr, 0, nil, &dataSize) == noErr,
               dataSize > 0 {
                let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
                var ids = [AudioDeviceID](repeating: 0, count: count)
                if AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &propAddr, 0, nil, &dataSize, &ids) == noErr {
                    for id in ids {
                        var uidRef: Unmanaged<CFString>?
                        var uSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
                        var uAddr = AudioObjectPropertyAddress(
                            mSelector: kAudioDevicePropertyDeviceUID,
                            mScope: kAudioObjectPropertyScopeGlobal,
                            mElement: kAudioObjectPropertyElementMain
                        )
                        if AudioObjectGetPropertyData(id, &uAddr, 0, nil, &uSize, &uidRef) == noErr,
                           let uid = uidRef?.takeRetainedValue() as String?,
                           uid == targetUID {
                            return id
                        }
                    }
                }
            }
        }

        var defID = AudioDeviceID(0)
        var defSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        var defAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &defAddr, 0, nil, &defSize, &defID) == noErr,
              defID != 0 else {
            return nil
        }
        return defID
    }

    static func queryInputStatus(preferredUID: String?) -> CoreAudioInputStatus? {
        guard let devID = resolveInputDeviceID(preferredUID: preferredUID) else { return nil }

        var isMuted = false
        var canSetMute = false
        for elem: UInt32 in [kAudioObjectPropertyElementMain, 1] {
            var mAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioObjectPropertyScopeInput,
                mElement: elem
            )
            if AudioObjectHasProperty(devID, &mAddr) {
                var mutedVal: UInt32 = 0
                var mSize = UInt32(MemoryLayout<UInt32>.size)
                if AudioObjectGetPropertyData(devID, &mAddr, 0, nil, &mSize, &mutedVal) == noErr {
                    isMuted = (mutedVal != 0)
                }
                var settable: DarwinBoolean = false
                if AudioObjectIsPropertySettable(devID, &mAddr, &settable) == noErr {
                    canSetMute = settable.boolValue
                }
                break
            }
        }

        var volScalar: Float32? = nil
        var canSetVol = false
        for elem: UInt32 in [kAudioObjectPropertyElementMain, 1] {
            var vAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioObjectPropertyScopeInput,
                mElement: elem
            )
            if AudioObjectHasProperty(devID, &vAddr) {
                var volVal: Float32 = 0.0
                var vSize = UInt32(MemoryLayout<Float32>.size)
                if AudioObjectGetPropertyData(devID, &vAddr, 0, nil, &vSize, &volVal) == noErr {
                    volScalar = volVal
                }
                var settable: DarwinBoolean = false
                if AudioObjectIsPropertySettable(devID, &vAddr, &settable) == noErr {
                    canSetVol = settable.boolValue
                }
                break
            }
        }

        return CoreAudioInputStatus(
            deviceID: devID,
            isMuted: isMuted,
            volumeScalar: volScalar,
            canSetMute: canSetMute,
            canSetVolume: canSetVol
        )
    }

    /// Only invoked when the user explicitly clicks "Fix Mic". Attempts to unmute and raise 0% gain to 75%.
    /// Returns `true` only if re-reading confirms the mic is now unmuted with non-zero input gain.
    static func attemptUnmuteAndRestoreGain(preferredUID: String?, targetGain: Float32 = 0.75) -> Bool {
        guard let status = queryInputStatus(preferredUID: preferredUID) else { return false }
        let devID = status.deviceID

        for elem: UInt32 in [kAudioObjectPropertyElementMain, 1] {
            var mAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioObjectPropertyScopeInput,
                mElement: elem
            )
            if AudioObjectHasProperty(devID, &mAddr) {
                var settable: DarwinBoolean = false
                if AudioObjectIsPropertySettable(devID, &mAddr, &settable) == noErr, settable.boolValue {
                    var zero: UInt32 = 0
                    _ = AudioObjectSetPropertyData(devID, &mAddr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &zero)
                }
            }
            var vAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioObjectPropertyScopeInput,
                mElement: elem
            )
            if AudioObjectHasProperty(devID, &vAddr) {
                var settable: DarwinBoolean = false
                if AudioObjectIsPropertySettable(devID, &vAddr, &settable) == noErr, settable.boolValue {
                    var curVol: Float32 = 0.0
                    var vSize = UInt32(MemoryLayout<Float32>.size)
                    if AudioObjectGetPropertyData(devID, &vAddr, 0, nil, &vSize, &curVol) == noErr, curVol < 0.05 {
                        var target = max(0.20, min(1.0, targetGain))
                        _ = AudioObjectSetPropertyData(devID, &vAddr, 0, nil, UInt32(MemoryLayout<Float32>.size), &target)
                    }
                }
            }
        }

        guard let verify = queryInputStatus(preferredUID: preferredUID) else { return false }
        let gainOK = (verify.volumeScalar ?? 1.0) >= 0.05
        return !verify.isMuted && gainOK
    }
}
