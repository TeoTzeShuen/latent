import AppKit
import FilmSimCore
import Foundation

// Crop mode (spec docs/specs/crop.md §3). The session draws a draft; `crop` changes only when Done ends it, as one history
// step. While it runs, the film strip, histogram, microscope and compare mode are overridden by the `effective…` flags below,
// so nothing the user set (and nothing stored in UserDefaults) is touched and nothing needs restoring.
extension DarkroomViewModel {
    var isCropping: Bool { cropSession != nil }

    /// Crop and Tilt to Horizon work on an open photo that is not being loaded or developed.
    var canCrop: Bool {
        library.tab == .darkroom && activeFrameID != nil && !isLoadingFrame && !isDeveloping && !isDecodingRaw
            && displayedAfterTexture != nil && activeFrame?.isOffline != true
    }

    // MARK: - What the mode overrides

    var effectiveShowFilmStrip: Bool { showFilmStrip && !isCropping }
    var effectiveShowHistogram: Bool { showHistogram && !isCropping }
    var effectiveWhiteBorder: Bool { showWhiteBorder && !isCropping }
    var effectiveMicroscope: Bool { microscopeEnabled && !isCropping }
    var effectiveCompareMode: CompareMode { isCropping ? .after : compareMode }
    /// The inspector is open in crop mode (it holds the crop controls), and closes again afterwards.
    var effectiveShowInspector: Bool { showInspector || isCropping }

    // MARK: - Session

    func beginCrop(horizon: Bool = false) {
        guard cropSession == nil, canCrop, !isLocked, let id = activeFrameID, let texture = displayedAfterTexture?.texture else { return }
        commitPendingHistory()
        let full = activeFullSize.width > 0 ? activeFullSize : (width: texture.width, height: texture.height)
        let session = CropSession(
            // The full photo's size: a preview's is rounded, which would cost a pixel of output.
            frameID: id, entry: crop, sourceWidth: Double(full.width), sourceHeight: Double(full.height),
            fullWidth: full.width, fullHeight: full.height
        )
        if horizon { session.mode = .horizon }
        cropSession = session
        announce(horizon ? "Tilt to Horizon. Drag the rings onto the horizon, then choose Level." : "Crop mode. Choose an aspect ratio, tilt, or drag the box. Return finishes, Escape cancels.")
    }

    /// Tells VoiceOver about a change that has no control to focus.
    private func announce(_ text: String) {
        NSAccessibility.post(
            element: NSApp as Any, notification: .announcementRequested,
            userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue]
        )
    }

    /// Ends the session. Done (`apply`) stores the draft as one history step, and nothing at all if nothing changed; Cancel
    /// leaves the edit and its history untouched. Safe to call with no session.
    func endCropSession(apply: Bool) {
        guard let session = cropSession else { return }
        // A number still being typed belongs to the draft, so it has to arrive while the session is live.
        NumberField.endTyping(commit: apply)
        cropSession = nil
        if !apply { announce("Crop cancelled") }
        guard apply, session.editor.hasChanges, session.frameID == activeFrameID else { return }
        let result = session.editor.result
        applyCrop(result, label: result?.historyLabel ?? "Crop Off")
        announce(result.map { "Crop applied: \(CropSession.summary(of: $0))" } ?? "Crop removed")
    }

    /// Makes `new` the active photo's crop as exactly one explicit history step.
    func applyCrop(_ new: FrameCrop?, label: String) {
        let normalized = new.flatMap { $0.isNoOp || !$0.isValid ? nil : $0 }
        guard normalized != crop, activeFrameID != nil else { return }
        commitPendingHistory()
        pendingExplicitHistoryLabel = label
        crop = normalized
        pendingExplicitHistoryLabel = nil
    }

    // MARK: - Tilt to Horizon

    func startHorizon() {
        guard let session = cropSession else { return beginCrop(horizon: true) }
        guard session.mode == .crop else { return }
        NumberField.endTyping(commit: true)
        session.horizon = nil
        session.mode = .horizon
    }

    func cancelHorizon() {
        guard let session = cropSession, session.mode == .horizon else { return }
        session.mode = .crop
        session.horizon = nil
    }

    /// Level: turns the photo by the line's tilt over 0.25 s (at once with Reduce Motion), then back to the crop box.
    func levelHorizon() {
        guard let session = cropSession, session.mode == .horizon, let line = session.horizon else { return }
        let from = session.editor.totalDegrees
        session.editor.level(lineAngle: line.degrees)
        session.mode = .crop
        session.horizon = nil
        let to = CropEditor.nearestDegrees(from: from, to: session.editor.totalDegrees)
        guard from != to, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        session.animatedDegrees = from
        Task { @MainActor [weak session] in
            let steps = 15
            for step in 1...steps {
                try? await Task.sleep(for: .milliseconds(17))
                guard let session, session.animatedDegrees != nil else { return }
                let t = Double(step) / Double(steps)
                let eased = t * t * (3 - 2 * t)
                session.animatedDegrees = from + (to - from) * eased
            }
            session?.animatedDegrees = nil
        }
    }

    // MARK: - Keys and commands

    /// Return, `R`.
    func cropDone() {
        guard let session = cropSession else { return }
        if session.mode == .horizon { levelHorizon() } else { endCropSession(apply: true) }
    }

    /// Escape.
    func cropCancel() {
        guard let session = cropSession else { return }
        if session.mode == .horizon { cancelHorizon() } else { endCropSession(apply: false) }
    }

    /// ⌘Z / ⇧⌘Z in crop mode step inside the session.
    func cropUndo() { cropSession?.undo() }
    func cropRedo() { cropSession?.redo() }
}
