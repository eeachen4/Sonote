import Foundation
import SwiftUI

/// Lock-protected, zero-MainActor-hop audio level store read directly by display-synced
/// `Canvas` waveform views at native 60/120 Hz without invalidating SwiftUI view trees.
public final class AudioMeterState: @unchecked Sendable {
    private let lock = NSLock()
    private var pendingSystem: Float = 0
    private var pendingMic: Float = 0
    private var lastSystemUptime: TimeInterval = 0
    private var lastMicUptime: TimeInterval = 0

    public init() {}

    /// Thread-safe ingestion callable directly from real-time audio capture callbacks (~50-100 Hz).
    public func ingest(system: Float? = nil, mic: Float? = nil) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        if let system {
            pendingSystem = pendingSystem * 0.45 + system * 0.55
            lastSystemUptime = now
        }
        if let mic {
            pendingMic = pendingMic * 0.45 + mic * 0.55
            lastMicUptime = now
        }
        lock.unlock()
    }

    /// Reads the latest smoothed combined level with natural exponential decay when callbacks go quiet.
    public func currentCombinedLevel() -> Float {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        let sys = pendingSystem
        let mic = pendingMic
        let sysAge = max(0, now - lastSystemUptime)
        let micAge = max(0, now - lastMicUptime)
        lock.unlock()

        let decayedSys: Float = sysAge > 0.09 ? sys * Float(exp(-(sysAge - 0.09) / 0.14)) : sys
        let decayedMic: Float = micAge > 0.09 ? mic * Float(exp(-(micAge - 0.09) / 0.14)) : mic
        let level = max(decayedSys, decayedMic)
        return level < 0.002 ? 0 : level
    }

    public var combinedLevel: Float {
        currentCombinedLevel()
    }

    public func reset() {
        lock.lock()
        pendingSystem = 0
        pendingMic = 0
        lastSystemUptime = 0
        lastMicUptime = 0
        lock.unlock()
    }
}

/// Isolated 1-second recording clock state so only tiny duration text labels re-render each second
/// instead of mutating `AppState.meetings` and invalidating the entire app hierarchy.
@MainActor
public final class RecordingTimerState: ObservableObject {
    @Published public private(set) var elapsedSeconds: Int = 0

    public init() {}

    public var formattedDuration: String {
        Self.format(seconds: elapsedSeconds)
    }

    public func update(elapsed: TimeInterval) {
        let whole = max(0, Int(elapsed))
        if whole != elapsedSeconds {
            elapsedSeconds = whole
        }
    }

    public func reset() {
        if elapsedSeconds != 0 {
            elapsedSeconds = 0
        }
    }

    public static func format(seconds: Int) -> String {
        let total = max(0, seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}

/// Lightweight text view observing only `RecordingTimerState` so digits tick cleanly at 1.000s cadence.
struct LiveDurationText: View {
    @ObservedObject var timer: RecordingTimerState

    var body: some View {
        Text(timer.formattedDuration)
            .monospacedDigit()
    }
}

/// Display-synced waveform history & frame-rate-independent smoother backing `LiveWaveformCanvasView`.
@MainActor
private final class WaveformCanvasDriver: ObservableObject {
    private let barCount: Int
    private let shiftInterval: TimeInterval = 0.05 // steady 20 Hz scroll cadence
    private var targetSamples: [Float]
    private var displaySamples: [Float]
    private var lastFrameTime: TimeInterval?
    private var shiftAccumulator: TimeInterval = 0
    private var peakSinceShift: Float = 0

    init(barCount: Int) {
        self.barCount = barCount
        self.targetSamples = Array(repeating: 0, count: barCount)
        self.displaySamples = Array(repeating: 0, count: barCount)
    }

    func advance(now: TimeInterval, level: Float, isRunning: Bool) -> [Float] {
        guard isRunning else {
            lastFrameTime = nil
            shiftAccumulator = 0
            peakSinceShift = 0
            for i in 0..<barCount {
                targetSamples[i] = 0
                displaySamples[i] = 0
            }
            return displaySamples
        }

        let dt: TimeInterval
        if let prev = lastFrameTime {
            dt = min(0.1, max(0, now - prev))
        } else {
            dt = 1.0 / 60.0
        }
        lastFrameTime = now
        peakSinceShift = max(peakSinceShift, level)
        shiftAccumulator += dt

        while shiftAccumulator >= shiftInterval {
            shiftAccumulator -= shiftInterval
            targetSamples.removeFirst()
            // Subtle deterministic organic variation instead of harsh random pops
            let wave = Float(0.92 + 0.08 * sin(now * 17.0))
            let sample = peakSinceShift > 0.015 ? min(1.0, peakSinceShift * wave) : 0
            targetSamples.append(sample)
            peakSinceShift = level * 0.65
        }

        // Frame-rate-independent exponential smoothing at native 60/120 Hz
        let alpha = Float(1.0 - exp(-dt * 20.0))
        for i in 0..<barCount {
            let delta = targetSamples[i] - displaySamples[i]
            displaySamples[i] += delta * alpha
        }
        return displaySamples
    }
}

/// GPU-composited `Canvas` waveform synced to the display refresh rate with zero SwiftUI layout thrashing.
private struct LiveWaveformCanvasView: View {
    let meters: AudioMeterState
    let isActive: Bool
    let isPaused: Bool
    let barCount: Int
    let barWidth: CGFloat
    let spacing: CGFloat
    let minHeight: CGFloat
    let maxHeight: CGFloat
    let heightGain: CGFloat
    let activeThreshold: Float
    let activeOpacity: Double
    let totalHeight: CGFloat

    @ObservedObject private var theme = ThemeManager.shared
    @StateObject private var driver: WaveformCanvasDriver

    init(
        meters: AudioMeterState,
        isActive: Bool,
        isPaused: Bool,
        barCount: Int,
        barWidth: CGFloat,
        spacing: CGFloat,
        minHeight: CGFloat,
        maxHeight: CGFloat,
        heightGain: CGFloat,
        activeThreshold: Float,
        activeOpacity: Double,
        totalHeight: CGFloat
    ) {
        self.meters = meters
        self.isActive = isActive
        self.isPaused = isPaused
        self.barCount = barCount
        self.barWidth = barWidth
        self.spacing = spacing
        self.minHeight = minHeight
        self.maxHeight = maxHeight
        self.heightGain = heightGain
        self.activeThreshold = activeThreshold
        self.activeOpacity = activeOpacity
        self.totalHeight = totalHeight
        _driver = StateObject(wrappedValue: WaveformCanvasDriver(barCount: barCount))
    }

    private var totalWidth: CGFloat {
        CGFloat(barCount) * barWidth + CGFloat(max(0, barCount - 1)) * spacing
    }

    var body: some View {
        let running = isActive && !isPaused
        let activeColor = AppTheme.accentColor(for: theme.accent).opacity(activeOpacity)
        let inactiveColor = AppTheme.waveformInactive

        TimelineView(.animation(paused: !running)) { timeline in
            Canvas(opaque: false, rendersAsynchronously: false) { context, size in
                let bars = driver.advance(
                    now: timeline.date.timeIntervalSinceReferenceDate,
                    level: meters.currentCombinedLevel(),
                    isRunning: running
                )
                let midY = size.height * 0.5
                let step = barWidth + spacing
                let radius = barWidth * 0.5

                for i in 0..<barCount {
                    let v = running ? bars[i] : 0
                    let h = running ? max(minHeight, min(maxHeight, minHeight + CGFloat(v) * heightGain)) : minHeight
                    let rect = CGRect(x: CGFloat(i) * step, y: midY - h * 0.5, width: barWidth, height: h)
                    let path = Path(roundedRect: rect, cornerRadius: radius)
                    context.fill(
                        path,
                        with: .color(running && v > activeThreshold ? activeColor : inactiveColor)
                    )
                }
            }
        }
        .frame(width: totalWidth, height: totalHeight)
    }
}

/// Full-width live transcript dock waveform observing only `AudioMeterState` via `Canvas`.
struct MeteredDottedWaveformView: View {
    let meters: AudioMeterState
    let isActive: Bool
    let isPaused: Bool

    var body: some View {
        LiveWaveformCanvasView(
            meters: meters,
            isActive: isActive,
            isPaused: isPaused,
            barCount: 52,
            barWidth: 2.5,
            spacing: 4,
            minHeight: 3.5,
            maxHeight: 22,
            heightGain: 20,
            activeThreshold: 0.08,
            activeOpacity: 0.70,
            totalHeight: 24
        )
    }
}

/// Compact floating capsule waveform observing only `AudioMeterState` via `Canvas`.
struct MeteredMiniDottedWaveformView: View {
    let meters: AudioMeterState
    let isActive: Bool
    let isPaused: Bool

    var body: some View {
        LiveWaveformCanvasView(
            meters: meters,
            isActive: isActive,
            isPaused: isPaused,
            barCount: 16,
            barWidth: 2,
            spacing: 2.5,
            minHeight: 3,
            maxHeight: 14,
            heightGain: 13,
            activeThreshold: 0.06,
            activeOpacity: 0.75,
            totalHeight: 15
        )
    }
}
