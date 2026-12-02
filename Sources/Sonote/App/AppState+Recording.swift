import Foundation
import SonoteCore

// MARK: - Meeting Lifecycle, Floating Capsule & Periodic Timers

extension AppState {

    public func startNewMeeting(
        from detectedApp: DetectedMeetingApp? = nil,
        calendarEvent: CalendarMeetingContext? = nil
    ) async {
        if isRecordingOrPaused {
            await stopRecordingAndFinalize(generateFinalSummary: false)
        }

        runtimeWarnings = []
        statusBannerMessage = nil
        volatileRemoteText = ""
        volatileMeText = ""
        lastSummarizedCharCount = 0
        lastSummarizedSegmentCount = 0
        lastSummarizedManualNotes = ""
        pendingLiveStarHighlight = false
        lastLiveHighlightFlash = nil
        liveSilenceWarning = nil
        consecutiveSilentSeconds = 0
        silenceWarningDismissedForSession = false
        activeSubtitleTranslationTask?.cancel()
        activeSubtitleTranslationTask = nil

        let now = Date()
        recordingClock.start(at: now)
        var calendarContext: CalendarMeetingContext? = calendarEvent
        if calendarContext == nil && settings.enableCalendarIntegration {
            calendarContext = CalendarContextService.shared.currentMeetingContext(at: now)
        }

        let title = calendarContext?.title ?? detectedApp?.appName ?? L("新录音", "New Recording")
        let calendarAttendees = calendarContext?.attendees ?? []
        let calendarHotwords = calendarContext?.asrHotwordHint ?? ""
        let combinedHotwords = [calendarHotwords, combinedVoiceprintHotwords]
            .filter { !$0.isEmpty }
            .joined(separator: ", ")

        let sourceLabel = detectedApp?.appName ?? (calendarEvent != nil ? L("日程会议", "Calendar") : L("新录音", "New Recording"))
        let session = MeetingSession(
            title: title,
            sourceAppName: sourceLabel,
            sourceBundleId: detectedApp?.bundleIdentifier,
            startedAt: now,
            status: .recording,
            template: settings.defaultMinutesTemplate,
            calendarAttendees: calendarAttendees
        )

        meetings.insert(session, at: 0)
        selectedMeetingID = session.id
        activeRecordingMeetingID = session.id
        isPaused = false
        audioMeters.reset()
        recordingTimer.reset()
        store.saveMeetingAsync(session)
        detector.markRecordingStarted(for: detectedApp)

        // Wire audio buffers -> isolated throttled meter + transcriber (no MainActor Task per buffer)
        let meters = self.audioMeters
        audioManager.onSystemBuffer = { [weak self] buffer, level in
            self?.transcriptionCoordinator.feedSystemAudio(buffer)
            meters.ingest(system: level)
        }
        audioManager.onMicBuffer = { [weak self] buffer, level in
            self?.transcriptionCoordinator.feedMicrophoneAudio(buffer)
            meters.ingest(mic: level)
        }
        audioManager.onDeviceRouteChanged = { [weak self] notice in
            Task { @MainActor [weak self] in
                self?.statusBannerMessage = notice
            }
        }

        let backupURL = settings.saveAudioBackup ? store.audioBackupURL(for: session.id) : nil
        let report = await audioManager.start(mode: settings.audioCaptureMode, saveBackupTo: backupURL, startedAt: now)
        systemAudioActive = report.systemAudioActive
        micAudioActive = report.microphoneActive
        runtimeWarnings.append(contentsOf: report.warnings)

        if let audioPath = report.backupFilePath {
            updateMeeting(id: session.id) { $0.audioFilePath = audioPath }
        }

        // Wire transcription callbacks
        transcriptionCoordinator.onVolatileUpdate = { [weak self] speaker, text in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch speaker {
                case .remote, .mixed: self.volatileRemoteText = text
                case .me: self.volatileMeText = text
                }
            }
        }
        transcriptionCoordinator.onCommittedSegment = { [weak self] segment in
            Task { @MainActor [weak self] in
                guard let self, let activeID = self.activeRecordingMeetingID else { return }
                var incoming = segment
                if self.pendingLiveStarHighlight {
                    incoming.isStarred = true
                    self.pendingLiveStarHighlight = false
                    self.flashLiveHighlight(L("已标星 \(incoming.formattedTimestamp)", "Starred \(incoming.formattedTimestamp)"))
                }
                self.appendTranscriptSegment(incoming, to: activeID)
                if self.isSubtitleBarVisible && self.settings.enableLiveSubtitleTranslation {
                    self.translateLatestSubtitle(incoming.text)
                }
            }
        }
        transcriptionCoordinator.onStatusNotice = { [weak self] msg in
            Task { @MainActor [weak self] in
                self?.statusBannerMessage = msg
            }
        }
        transcriptionCoordinator.onMLXModelStateChange = { [weak self] state in
            Task { @MainActor [weak self] in
                self?.mlxModelState = state
            }
        }

        if report.hasAnySource {
            let notices = await transcriptionCoordinator.start(
                settings: settings,
                captureRemote: report.systemAudioActive,
                captureMic: report.microphoneActive,
                sessionStartDate: now,
                recordingClock: recordingClock,
                extraContextHint: combinedHotwords,
                voiceprintProfiles: voiceprints
            )
            runtimeWarnings.append(contentsOf: notices)
        } else {
            runtimeWarnings.append(L("未能开启任何音频源（系统声音或麦克风）。请授予对应系统权限后重试，或先使用手动笔记。", "Could not start any audio source. Please grant Mic / System Audio permission and try again."))
        }

        startTimers()

        if settings.showFloatingCapsuleWhileRecording {
            collapseToTopLeftMiniWindow()
        }
    }

    public func togglePauseRecording() {
        guard let activeID = activeRecordingMeetingID else { return }
        isPaused.toggle()
        let now = Date()
        audioManager.setPaused(isPaused, at: now)
        if isPaused {
            recordingClock.pause(at: now)
            let pausedElapsed = recordingClock.elapsed(at: now)
            recordingTimer.update(elapsed: pausedElapsed)
            audioMeters.reset()
            updateMeeting(id: activeID) {
                $0.duration = pausedElapsed
                $0.status = .paused
            }
        } else {
            recordingClock.resume(at: now)
            updateMeeting(id: activeID) { $0.status = .recording }
        }
    }

    public func stopRecordingAndFinalize(generateFinalSummary: Bool = true) async {
        guard let activeID = activeRecordingMeetingID else { return }

        let stoppedAt = Date()
        recordingClock.pause(at: stoppedAt)
        stopTimers()
        activeSubtitleTranslationTask?.cancel()
        activeSubtitleTranslationTask = nil
        pendingLiveStarHighlight = false
        lastLiveHighlightFlash = nil
        liveSilenceWarning = nil
        consecutiveSilentSeconds = 0
        silenceWarningDismissedForSession = false
        pendingEndedMeeting = nil
        onHidePromptPanel?()
        setCapsuleVisible(false)
        setSubtitleBarVisible(false)
        liveSubtitleTranslation = ""

        audioManager.stop(at: stoppedAt)
        refreshAudioStorageStats()
        await transcriptionCoordinator.stop()

        // Compute exact pause-adjusted elapsed duration before resetting the clock
        let exactElapsed = max(recordingClock.elapsed(at: stoppedAt), activeRecordingMeeting?.duration ?? 0)
        recordingClock.reset()

        // Commit any leftover volatile text if substantial
        let leftRemote = volatileRemoteText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !leftRemote.isEmpty {
            appendTranscriptSegment(TranscriptSegment(timestamp: exactElapsed, speaker: .remote, text: leftRemote), to: activeID)
        }
        let leftMe = volatileMeText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !leftMe.isEmpty {
            appendTranscriptSegment(TranscriptSegment(timestamp: exactElapsed, speaker: .me, text: leftMe), to: activeID)
        }

        volatileRemoteText = ""
        volatileMeText = ""
        systemAudioActive = false
        micAudioActive = false
        audioMeters.reset()
        recordingTimer.reset()
        isPaused = false
        activeRecordingMeetingID = nil
        detector.resetAfterRecordingStopped()

        let hasContent: Bool = {
            guard let m = meetings.first(where: { $0.id == activeID }) else { return false }
            return !m.segments.isEmpty || !m.manualNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }()

        let shouldSummarize = generateFinalSummary && hasContent

        updateMeeting(id: activeID) { m in
            m.duration = exactElapsed
            m.endedAt = stoppedAt
            m.status = shouldSummarize ? .summarizing : .completed
        }

        // Bring main window forward to show the finished summary document
        selectedMeetingID = activeID
        onOpenMainWindow?()

        if shouldSummarize {
            await refreshMinutesNow(for: activeID, isFinal: true)
            updateMeeting(id: activeID) { $0.status = .completed }
        }
    }

    public func setCapsuleVisible(_ visible: Bool) {
        isCapsuleVisible = visible
        onUpdateCapsuleVisibility?(visible)
    }

    public func setSubtitleBarVisible(_ visible: Bool) {
        isSubtitleBarVisible = visible
        if !visible { liveSubtitleTranslation = "" }
        onUpdateSubtitleVisibility?(visible)
    }

    public func toggleSubtitleBar() {
        setSubtitleBarVisible(!isSubtitleBarVisible)
    }

    public func dismissLiveSilenceWarning() {
        silenceWarningDismissedForSession = true
        liveSilenceWarning = nil
    }

    /// Smart one-click live highlight during recording:
    /// 1) Stars the most recently committed segment if it finished within ~6.5s (and no new volatile speech is ahead),
    /// 2) Arms auto-star on the next committed segment if someone is speaking mid-sentence,
    /// 3) Falls back to starring the last unstarred segment or appending a timestamped Quick Note bookmark.
    public func highlightCurrentLiveMoment() {
        guard let activeID = activeRecordingMeetingID,
              let meeting = meetings.first(where: { $0.id == activeID }) else { return }

        let elapsed = recordingClock.elapsed()
        let tsLabel = MinutesTimestampMatcher.formatTimestamp(elapsed)
        let hasActiveVolatile = !volatileRemoteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !volatileMeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        if let last = meeting.segments.last, !last.isStarred, (elapsed - last.timestamp) <= 6.5, !hasActiveVolatile {
            toggleStarSegment(meetingID: activeID, segmentID: last.id)
            flashLiveHighlight(L("已标星 \(last.formattedTimestamp)", "Starred \(last.formattedTimestamp)"))
            return
        }

        if hasActiveVolatile {
            pendingLiveStarHighlight = true
            flashLiveHighlight(L("本句落盘后自动标星 ⭐", "Will star next line ⭐"))
            return
        }

        if let last = meeting.segments.last, !last.isStarred {
            toggleStarSegment(meetingID: activeID, segmentID: last.id)
            flashLiveHighlight(L("已标星 \(last.formattedTimestamp)", "Starred \(last.formattedTimestamp)"))
            return
        }

        // No unstarred segments yet — drop a timestamped bookmark in Quick Notes so the moment is never lost
        let bookmark = "[\(tsLabel)] ⭐ \(L("重点标记", "Highlighted moment"))"
        updateMeeting(id: activeID) { m in
            let existing = m.manualNotes.trimmingCharacters(in: .whitespacesAndNewlines)
            m.manualNotes = existing.isEmpty ? bookmark : "\(existing)\n\(bookmark)"
        }
        flashLiveHighlight(L("已记录重点书签 \(tsLabel)", "Bookmarked \(tsLabel)"))
    }

    private func flashLiveHighlight(_ text: String) {
        lastLiveHighlightFlash = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
            if self?.lastLiveHighlightFlash == text {
                self?.lastLiveHighlightFlash = nil
            }
        }
    }

    public func dismissInterruptedMeetingRecovery() {
        recoveredInterruptedMeetingID = nil
    }

    public func recoverInterruptedMeeting(generateSummary: Bool) {
        guard let id = recoveredInterruptedMeetingID else { return }
        recoveredInterruptedMeetingID = nil
        selectedMeetingID = id
        if generateSummary {
            Task { await refreshMinutesNow(for: id, isFinal: true) }
        }
    }

    func translateLatestSubtitle(_ text: String) {
        activeSubtitleTranslationTask?.cancel()
        subtitleTranslationGeneration &+= 1
        let gen = subtitleTranslationGeneration
        let snapshot = settings

        activeSubtitleTranslationTask = Task { [weak self] in
            guard let self else { return }
            if let translated = await self.gptClient.translateSubtitleLine(text, settings: snapshot) {
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.subtitleTranslationGeneration == gen, self.isSubtitleBarVisible else { return }
                    self.liveSubtitleTranslation = translated
                }
            }
        }
    }

    public func collapseToTopLeftMiniWindow() {
        setCapsuleVisible(true)
        onHideMainWindow?()
    }

    public func expandFromMiniWindowToMain() {
        if let activeID = activeRecordingMeetingID {
            selectedMeetingID = activeID
        }
        // Open and focus main workspace window first, then tear down the floating HUD on the next tick
        // so the button's mouseUp inside FloatingHUDPanel finishes cleanly.
        onOpenMainWindow?()
        DispatchQueue.main.async { [weak self] in
            self?.setCapsuleVisible(false)
        }
    }

    // MARK: - Timers & Periodic In-Meeting Smart Notes

    func startTimers() {
        stopTimers()

        var lastProcessedSecond = recordingTimer.elapsedSeconds
        let clockTimer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      let activeID = self.activeRecordingMeetingID,
                      !self.isPaused else { return }
                let elapsed = self.recordingClock.elapsed()
                let wholeSecond = max(0, Int(elapsed))
                self.recordingTimer.update(elapsed: elapsed)

                guard wholeSecond != lastProcessedSecond else { return }
                lastProcessedSecond = wholeSecond

                // Crash-safe checkpoint every 30s without mutating `@Published meetings` every second
                if wholeSecond > 0 && wholeSecond % 30 == 0 {
                    self.updateMeeting(id: activeID, persist: true) { $0.duration = elapsed }
                }

                // Live silence / muted-mic guard: warn gently after 20s of zero audio signal
                if self.systemAudioActive || self.micAudioActive {
                    let hasLiveVoice = self.audioMeters.combinedLevel > 0.012
                        || !self.volatileRemoteText.isEmpty
                        || !self.volatileMeText.isEmpty
                    if hasLiveVoice {
                        self.consecutiveSilentSeconds = 0
                        if self.liveSilenceWarning != nil {
                            self.liveSilenceWarning = nil
                        }
                    } else {
                        self.consecutiveSilentSeconds += 1
                        if self.consecutiveSilentSeconds >= 20,
                           !self.silenceWarningDismissedForSession,
                           self.liveSilenceWarning == nil {
                            self.liveSilenceWarning = self.micAudioActive && !self.systemAudioActive
                                ? L("持续 20 秒未检测到麦克风声音，请检查是否已静音或选错输入设备", "No mic audio detected for 20s — check mute or input device")
                                : L("持续 20 秒未检测到有效声音，请检查麦克风是否静音或会议音频输出", "No audio signal detected for 20s — check mic mute or meeting output")
                        }
                    }
                }
            }
        }
        clockTimer.tolerance = 0.02
        // Run in `.common` mode so dragging the floating capsule or opening menus never stalls the timer
        RunLoop.main.add(clockTimer, forMode: .common)
        durationTimer = clockTimer

        let interval = max(15, TimeInterval(settings.liveSummaryIntervalSeconds))
        let summaryTimer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.triggerLiveMinutesIfNeeded()
            }
        }
        summaryTimer.tolerance = 1.0
        RunLoop.main.add(summaryTimer, forMode: .common)
        liveSummaryTimer = summaryTimer
    }

    func stopTimers() {
        durationTimer?.invalidate()
        durationTimer = nil
        liveSummaryTimer?.invalidate()
        liveSummaryTimer = nil
    }

    func triggerLiveMinutesIfNeeded() async {
        guard settings.liveSummaryEnabled,
              !isGeneratingMinutes,
              !isPaused,
              let activeID = activeRecordingMeetingID,
              let meeting = meetings.first(where: { $0.id == activeID }) else {
            return
        }

        let currentCharCount = meeting.segments.reduce(0) { $0 + $1.text.count }
        let notesChanged = meeting.manualNotes != lastSummarizedManualNotes
            && !meeting.manualNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasEnoughNewSpeech = (currentCharCount - lastSummarizedCharCount) >= 25

        guard hasEnoughNewSpeech || notesChanged else { return }
        await refreshMinutesNow(for: activeID, isFinal: false)
    }
}
