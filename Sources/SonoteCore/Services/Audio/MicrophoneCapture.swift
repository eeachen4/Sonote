import Foundation
import AVFoundation
import SonoteAudioSupport
import Synchronization

public enum MicrophoneCaptureError: LocalizedError {
    case permissionDenied
    case invalidInputFormat

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return SonoteLocale.t("未获得麦克风访问权限。请在「系统设置 → 隐私与安全性 → 麦克风」中允许「Sonote」。", "Microphone permission denied. Enable Sonote in System Settings -> Privacy & Security -> Microphone.")
        case .invalidInputFormat:
            return SonoteLocale.t("无法获取有效的麦克风音频格式，请检查本机音频输入设备。", "Could not read microphone audio format. Check your input device.")
        }
    }
}

public final class MicrophoneCapture: @unchecked Sendable {
    private let controlQueue = DispatchQueue(label: "com.sonote.mic-capture.control")
    private var engine: AVAudioEngine?
    private var tapInstalled = false
    private var generation = 0
    private var isRunning = false
    private let isPaused = Atomic(false)
    private var configChangeObserver: NSObjectProtocol?
    private var pendingReconnectWork: DispatchWorkItem?

    public var onAudioBuffer: ((AVAudioPCMBuffer, Float) -> Void)?
    public var onRouteChanged: ((String) -> Void)?

    public init() {}

    deinit {
        stop()
    }

    public static func authorizationStatus() -> AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    public static func requestPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
        default:
            return false
        }
    }

    public func setPaused(_ paused: Bool) {
        isPaused.store(paused, ordering: .relaxed)
    }

    public func start() async throws {
        let request = controlQueue.sync { (generation: generation, isRunning: isRunning) }
        guard !request.isRunning else { return }
        guard await Self.requestPermission() else { throw MicrophoneCaptureError.permissionDenied }

        for attempt in 0...1 {
            do {
                try controlQueue.sync {
                    guard generation == request.generation else { throw CancellationError() }
                    guard !isRunning else { return }
                    isPaused.store(false, ordering: .relaxed)
                    do {
                        try installTapAndStartLocked()
                    } catch {
                        releaseEngineLocked()
                        throw error
                    }
                    isRunning = true
                }
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard attempt == 0 else { throw error }
                // Bluetooth may still be negotiating the hands-free profile.
                try await Task.sleep(nanoseconds: 650_000_000)
            }
        }
    }

    public func stop() {
        controlQueue.sync {
            generation &+= 1
            isRunning = false
            pendingReconnectWork?.cancel()
            pendingReconnectWork = nil
            releaseEngineLocked()
        }
    }

    private func releaseEngineLocked() {
        removeConfigurationObserverLocked()
        guard let engine else { return }
        engine.stop()
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        self.engine = nil
    }

    private func installTapAndStartLocked() throws {
        releaseEngineLocked()
        // A reused input node can retain the previous route's client sample rate.
        let engine = AVAudioEngine()
        self.engine = engine
        defer { observeConfigurationChangesLocked(for: engine) }

        let inputNode = engine.inputNode
        let hardwareFormat = inputNode.inputFormat(forBus: 0)
        guard hardwareFormat.sampleRate > 0, hardwareFormat.channelCount > 0 else {
            throw MicrophoneCaptureError.invalidInputFormat
        }

        tapInstalled = SonoteInstallMicrophoneTap(inputNode) { [weak self] buffer, _ in
            guard let self, !self.isPaused.load(ordering: .relaxed) else { return }
            let rms = WAVEncoder.computeRMS(buffer: buffer)
            self.onAudioBuffer?(buffer, rms)
        }
        guard tapInstalled else { throw MicrophoneCaptureError.invalidInputFormat }
        try engine.start()
    }

    private func observeConfigurationChangesLocked(for engine: AVAudioEngine) {
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self, weak engine] _ in
            self?.controlQueue.async { [weak self, weak engine] in
                guard let self, let engine, self.engine === engine, self.isRunning else { return }
                self.scheduleReconnect(after: 0.3, retry: true)
            }
        }
    }

    private func removeConfigurationObserverLocked() {
        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            configChangeObserver = nil
        }
    }

    private func scheduleReconnect(after delay: TimeInterval, retry: Bool) {
        pendingReconnectWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isRunning else { return }
            do {
                try self.installTapAndStartLocked()
                self.onRouteChanged?(SonoteLocale.t("麦克风已重新连接", "Microphone reconnected"))
            } catch {
                if retry {
                    self.scheduleReconnect(after: 0.65, retry: false)
                } else {
                    self.onRouteChanged?(SonoteLocale.t("麦克风重连失败，请检查输入设备", "Microphone reconnection failed. Check your input device."))
                }
            }
        }
        pendingReconnectWork = work
        controlQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }
}
