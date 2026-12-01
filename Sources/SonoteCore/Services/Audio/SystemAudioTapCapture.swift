import Foundation
import CoreAudio
import AVFoundation

public enum SystemAudioTapError: LocalizedError {
    case failedToCreateTap(OSStatus)
    case failedToReadTapFormat(OSStatus)
    case failedToCreateAggregateDevice(OSStatus)
    case failedToCreateIOProc(OSStatus)
    case failedToStartDevice(OSStatus)
    case invalidAudioFormat

    public var errorDescription: String? {
        switch self {
        case .failedToCreateTap(let status):
            return SonoteLocale.t("无法创建系统声音采集通道 (OSStatus \(status))。请在「系统设置 → 隐私与安全性 → 仅系统音频录制」中允许「Sonote」。", "Failed to create system audio tap (OSStatus \(status)). Enable Sonote in System Settings -> Privacy & Security -> System Audio Recording Only.")
        case .failedToReadTapFormat(let status):
            return SonoteLocale.t("无法读取系统音频格式 (OSStatus \(status))。", "Failed to read system audio format (OSStatus \(status)).")
        case .failedToCreateAggregateDevice(let status):
            return SonoteLocale.t("无法创建虚拟音频聚合设备 (OSStatus \(status))。", "Failed to create audio aggregate device (OSStatus \(status)).")
        case .failedToCreateIOProc(let status):
            return SonoteLocale.t("无法注册音频采集回调 (OSStatus \(status))。", "Failed to register audio IO callback (OSStatus \(status)).")
        case .failedToStartDevice(let status):
            return SonoteLocale.t("无法启动系统声音采集 (OSStatus \(status))。", "Failed to start system audio capture (OSStatus \(status)).")
        case .invalidAudioFormat:
            return SonoteLocale.t("系统音频格式不受支持。", "Unsupported system audio format.")
        }
    }
}

/// Captures macOS system output audio via CoreAudio Process Tap (macOS 14.2+),
/// requiring only System Audio Recording permission (no Screen Recording permission).
public final class SystemAudioTapCapture: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.sonote.system-audio-tap", qos: .userInteractive)
    private let controlQueue = DispatchQueue(label: "com.sonote.system-audio-tap.control")
    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var formatListener: AudioObjectPropertyListenerBlock?
    private var isRunning = false
    private var isPaused = false
    private var routeListenerRegistered = false
    private var routeListenerBlock: AudioObjectPropertyListenerBlock?
    private var pendingReconnectWork: DispatchWorkItem?

    public var onAudioBuffer: ((AVAudioPCMBuffer, Float) -> Void)?
    var onTimedAudioBuffer: ((AVAudioPCMBuffer, Float, Date) -> Void)?
    public var onRouteChanged: ((String) -> Void)?

    public init() {}

    deinit {
        stop()
    }

    public func setPaused(_ paused: Bool) {
        queue.async { [weak self] in
            self?.isPaused = paused
        }
    }

    public func start() throws {
        try controlQueue.sync {
            guard !isRunning else { return }
            try startTapLocked(preservePausedState: false)
            isRunning = true
            registerDefaultOutputDeviceListenerLocked()
        }
    }

    public func stop() {
        controlQueue.sync {
            isRunning = false
            pendingReconnectWork?.cancel()
            pendingReconnectWork = nil
            unregisterDefaultOutputDeviceListenerLocked()
            cleanupLocked()
        }
    }

    private func startTapLocked(preservePausedState: Bool) throws {
        // Exclude our own app process so we never create feedback loops
        var excludedProcesses: [AudioObjectID] = []
        if let ownProcessObj = Self.translatePIDToAudioObjectID(ProcessInfo.processInfo.processIdentifier) {
            excludedProcesses.append(ownProcessObj)
        }

        let tapDescription = CATapDescription(stereoGlobalTapButExcludeProcesses: excludedProcesses)
        tapDescription.uuid = UUID()
        tapDescription.name = "Sonote System Audio Tap"
        tapDescription.muteBehavior = .unmuted
        tapDescription.isPrivate = true

        var createdTapID: AudioObjectID = kAudioObjectUnknown
        let tapStatus = AudioHardwareCreateProcessTap(tapDescription, &createdTapID)
        guard tapStatus == noErr, createdTapID != kAudioObjectUnknown else {
            throw SystemAudioTapError.failedToCreateTap(tapStatus)
        }
        self.tapID = createdTapID

        let avFormat: AVAudioFormat
        do {
            avFormat = try Self.readTapFormat(createdTapID)
        } catch {
            cleanupLocked()
            throw error
        }

        // Only the process tap belongs in the aggregate. Adding a duplex output
        // device also exposes its microphone to the input IOProc.
        let aggregateDesc = Self.aggregateDescription(tapUUID: tapDescription.uuid)
        var createdAggregateID: AudioObjectID = kAudioObjectUnknown
        let aggStatus = AudioHardwareCreateAggregateDevice(aggregateDesc as CFDictionary, &createdAggregateID)
        guard aggStatus == noErr, createdAggregateID != kAudioObjectUnknown else {
            cleanupLocked()
            throw SystemAudioTapError.failedToCreateAggregateDevice(aggStatus)
        }
        self.aggregateDeviceID = createdAggregateID

        // Attach IOProc block
        var createdIOProcID: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(&createdIOProcID, createdAggregateID, queue) { [weak self] _, inInputData, inputTime, _, _ in
            guard let self, !self.isPaused else { return }
            guard let pcmBuffer = Self.makePCMBuffer(from: inInputData, format: avFormat) else { return }
            let rms = WAVEncoder.computeRMS(buffer: pcmBuffer)
            self.onAudioBuffer?(pcmBuffer, rms)
            if let onTimedAudioBuffer = self.onTimedAudioBuffer {
                let timestamp = inputTime.pointee
                let age: TimeInterval
                if timestamp.mFlags.contains(.hostTimeValid) {
                    age = AVAudioTime.seconds(forHostTime: mach_absolute_time())
                        - AVAudioTime.seconds(forHostTime: timestamp.mHostTime)
                } else {
                    age = Double(pcmBuffer.frameLength) / pcmBuffer.format.sampleRate
                }
                onTimedAudioBuffer(pcmBuffer, rms, Date().addingTimeInterval(-age))
            }
        }
        guard ioStatus == noErr, let validIOProc = createdIOProcID else {
            cleanupLocked()
            throw SystemAudioTapError.failedToCreateIOProc(ioStatus)
        }
        self.ioProcID = validIOProc

        let startStatus = AudioDeviceStart(createdAggregateID, validIOProc)
        guard startStatus == noErr else {
            cleanupLocked()
            throw SystemAudioTapError.failedToStartDevice(startStatus)
        }

        observeTapFormatLocked(createdTapID, format: avFormat)
        if !preservePausedState {
            queue.sync { self.isPaused = false }
        }
    }

    package static func aggregateDescription(tapUUID: UUID) -> [String: Any] {
        [
            kAudioAggregateDeviceNameKey: "Sonote System Tap Aggregate",
            kAudioAggregateDeviceUIDKey: "com.sonote.aggregate.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapUIDKey: tapUUID.uuidString, kAudioSubTapDriftCompensationKey: true]
            ]
        ]
    }

    private static var tapFormatAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func readTapFormat(_ id: AudioObjectID) throws -> AVAudioFormat {
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout.size(ofValue: asbd))
        var address = tapFormatAddress
        let status = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &asbd)
        guard status == noErr else { throw SystemAudioTapError.failedToReadTapFormat(status) }
        guard asbd.mSampleRate > 0, asbd.mChannelsPerFrame > 0,
              let format = AVAudioFormat(streamDescription: &asbd),
              format.commonFormat == .pcmFormatFloat32 || format.commonFormat == .pcmFormatInt16 else {
            throw SystemAudioTapError.invalidAudioFormat
        }
        return format
    }

    private func observeTapFormatLocked(_ id: AudioObjectID, format: AVAudioFormat) {
        // A headset can switch profiles without changing the default output device.
        var address = Self.tapFormatAddress
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.isRunning, self.tapID == id,
                  (try? Self.readTapFormat(id)) != format else { return }
            self.scheduleTapReconnect()
        }
        if AudioObjectAddPropertyListenerBlock(id, &address, controlQueue, block) == noErr {
            formatListener = block
        }
    }

    private func registerDefaultOutputDeviceListenerLocked() {
        guard !routeListenerRegistered else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.scheduleTapReconnect()
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            controlQueue,
            block
        )
        if status == noErr {
            routeListenerBlock = block
            routeListenerRegistered = true
        }
    }

    private func unregisterDefaultOutputDeviceListenerLocked() {
        guard routeListenerRegistered, let block = routeListenerBlock else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            controlQueue,
            block
        )
        routeListenerBlock = nil
        routeListenerRegistered = false
    }

    private func scheduleTapReconnect(after delay: TimeInterval = 0.35, retry: Bool = true) {
        guard isRunning else { return }
        pendingReconnectWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isRunning else { return }
            self.cleanupLocked()
            do {
                try self.startTapLocked(preservePausedState: true)
                self.onRouteChanged?(SonoteLocale.t("系统声音采集已重新连接", "System audio capture reconnected"))
            } catch {
                if retry {
                    self.scheduleTapReconnect(after: 0.6, retry: false)
                } else {
                    self.onRouteChanged?(SonoteLocale.t("系统声音重连失败，请检查输出设备", "System audio reconnection failed. Check your output device."))
                }
            }
        }
        pendingReconnectWork = work
        controlQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cleanupLocked() {
        if let formatListener {
            var address = Self.tapFormatAddress
            AudioObjectRemovePropertyListenerBlock(tapID, &address, controlQueue, formatListener)
            self.formatListener = nil
        }
        if aggregateDeviceID != kAudioObjectUnknown {
            if let proc = ioProcID {
                AudioDeviceStop(aggregateDeviceID, proc)
                AudioDeviceDestroyIOProcID(aggregateDeviceID, proc)
                ioProcID = nil
            }
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = kAudioObjectUnknown
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = kAudioObjectUnknown
        }
    }

    package static func makePCMBuffer(
        from inputListPtr: UnsafePointer<AudioBufferList>,
        format: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputListPtr))
        let channels = Int(format.channelCount)
        let channelsPerBuffer = format.isInterleaved ? channels : 1
        let bytesPerFrame = Int(format.streamDescription.pointee.mBytesPerFrame)
        // Reject stale layouts during a route change before accessing any samples.
        guard channels > 0, bytesPerFrame > 0,
              buffers.count == (format.isInterleaved ? 1 : channels),
              let first = buffers.first, first.mDataByteSize > 0,
              Int(first.mDataByteSize).isMultiple(of: bytesPerFrame),
              buffers.allSatisfy({ $0.mNumberChannels == channelsPerBuffer &&
                  $0.mDataByteSize == first.mDataByteSize && $0.mData != nil }) else { return nil }

        let frames = Int(first.mDataByteSize) / bytesPerFrame
        guard let floatFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                              sampleRate: format.sampleRate,
                                              channels: format.channelCount, interleaved: false),
              let output = AVAudioPCMBuffer(pcmFormat: floatFormat, frameCapacity: AVAudioFrameCount(frames)),
              let destination = output.floatChannelData else { return nil }
        output.frameLength = AVAudioFrameCount(frames)

        for ch in 0..<channels {
            let buffer = buffers[format.isInterleaved ? 0 : ch]
            let offset = format.isInterleaved ? ch : 0
            switch format.commonFormat {
            case .pcmFormatFloat32:
                let src = buffer.mData!.assumingMemoryBound(to: Float.self) + offset
                if channelsPerBuffer == 1 {
                    destination[ch].update(from: src, count: frames)
                } else {
                    for f in 0..<frames { destination[ch][f] = src[f * channelsPerBuffer] }
                }
            case .pcmFormatInt16:
                let src = buffer.mData!.assumingMemoryBound(to: Int16.self) + offset
                for f in 0..<frames {
                    destination[ch][f] = Float(src[f * channelsPerBuffer]) / 32768
                }
            default:
                return nil
            }
        }
        return output
    }

    private static func translatePIDToAudioObjectID(_ pid: pid_t) -> AudioObjectID? {
        var mutablePID = pid
        var processObjID: AudioObjectID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            UInt32(MemoryLayout<pid_t>.size),
            &mutablePID,
            &size,
            &processObjID
        )
        if status == noErr && processObjID != kAudioObjectUnknown {
            return processObjID
        }
        return nil
    }

}
