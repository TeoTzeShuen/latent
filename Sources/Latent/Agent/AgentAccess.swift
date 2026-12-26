import AgentLink
import AppKit
import FilmSimCore
import Foundation
import Observation

/// Agents in Latent: whether they are allowed, the session of the one at work, and the calls it makes. While there is a session, nothing
/// else may change photos, the catalog, add-ons or settings (`DarkroomViewModel.isLocked`). Knows nothing of sockets and windows.
@MainActor
@Observable
final class AgentAccess {
    @ObservationIgnored unowned var model: DarkroomViewModel!
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
        isAllowed = defaults.object(forKey: "allowAgents") as? Bool ?? false
    }

    /// "Allow agents to use Latent" in Settings. The socket exists only while it is on.
    var isAllowed: Bool {
        didSet {
            guard isAllowed != oldValue else { return }
            defaults.set(isAllowed, forKey: "allowAgents")
            if !isAllowed {
                end(.notAllowed)
                if !model.library.hasAnyAgentEdit || model.library.filter.agent == .allowed,
                   model.library.filter.agent != .any {
                    model.library.filter.agent = .any
                }
            }
            onAllowedChange(isAllowed)
        }
    }
    @ObservationIgnored var onAllowedChange: (Bool) -> Void = { _ in }

    /// The socket agents come in through; `serve` makes it.
    @ObservationIgnored var server: AgentServer?
    /// Why agents can't reach Latent though they are allowed, for the Settings window; nil if all is well.
    var serverProblem: String?

    // MARK: - Session

    enum End: Equatable {
        case finished, stoppedByUser, disconnected, idle, notAllowed, quitting

        /// What the Light Table says before what was done.
        var note: String? {
            switch self {
            case .finished, .quitting: nil
            case .stoppedByUser: "Agent stopped."
            case .disconnected: "The agent disconnected."
            case .idle: "The agent did nothing for 5 minutes, so its session ended."
            case .notAllowed: "Agents are no longer allowed."
            }
        }

        /// What the agent is told when it goes on calling.
        var problem: String {
            switch self {
            case .stoppedByUser: "The user stopped this session. What you had done is kept. Don’t start another session unless the user asks for it."
            case .idle: "The session ended after 5 minutes without a call. What you had done is kept. Call start_session to go on."
            default: "There is no session. Call start_session first."
            }
        }
    }

    struct Session {
        let client: UUID
        /// All photos open to agents when the session started.
        let allowedIDs: [UUID]
        /// The photos it has changed, as they were before.
        var original: [UUID: RollFrame] = [:]
        /// The flags it set itself. A cleared one is gone from here.
        var flags: [UUID: PhotoFlag] = [:]
        /// Where the pictures it asked for as files are; made for the first one, deleted with the session.
        var pictureFolder: URL?
        var pictureCount = 0
    }

    private(set) var session: Session?
    /// What the agent is doing, for the cover over the window.
    var activity = ""
    /// Something the user tried that has to wait, for the cover.
    var notice: String?
    /// How many photos differ from what they were before the session.
    var changedCount: Int { changedIDs.count }
    /// How the last session ended, for its client's next call.
    @ObservationIgnored private var lastEnd: (client: UUID, reason: End)?
    /// No App Nap while an agent works in a window nobody looks at, and no idle sleep.
    @ObservationIgnored private var wakefulness: (any NSObjectProtocol)?

    private var changedIDs: [UUID] {
        guard let session, !session.original.isEmpty else { return [] }
        return model.frames.filter { frame in
            session.original[frame.id].map {
                $0.flag != frame.flag || $0.rating != frame.rating || $0.comment != frame.comment
                    || $0.edit != frame.edit || $0.history != frame.history
            } ?? false
        }.map(\.id)
    }

    /// Replaced in tests.
    @ObservationIgnored var hasOpenDialog: () -> Bool = {
        NSApp?.modalWindow != nil || NSApp?.windows.contains { $0.attachedSheet != nil } == true
    }

    /// Why no session can start now; nil if one can.
    var startRefusal: String? {
        if session != nil { return "Another agent is using Latent. Try again when it has finished." }
        if model.pendingCatalogUpdate != nil { return "Latent is waiting to update its catalog. Ask the user to update it first." }
        if model.worker == nil { return "Latent is still starting. Try again in a few seconds." }
        if let reason = model.unsavedReason { return "Latent can’t save changes now, so agents can’t work in it. \(reason)" }
        if hasOpenDialog() { return "A dialog is open in Latent. Ask the user to close it, then try again." }
        if model.isExporting || model.exportTab.isChecking || model.quitAfterExport != nil {
            return "Latent is exporting. Try again when the export has finished."
        }
        if model.isDeveloping { return "Latent is developing a photo. Try again when it has finished." }
        if model.isCropping { return "A photo is being cropped in Latent. Ask the user to finish the crop, then try again." }
        if model.filesBeingAdded > 0 { return "Photos are being added to Latent. Try again in a few seconds." }
        if !photos.contains(where: \.agentMayEdit) {
            return "No photo is open to agents. Ask the user to select photos in the Light Table and turn on “Allow agent edits”."
        }
        return nil
    }

    private func start(_ client: UUID) -> AgentAnswer {
        if session?.client == client { return problem("Your session is already running.") }
        if let startRefusal { return problem(startRefusal) }
        let library = model.library
        FloatingTabs.shared.finish()
        library.commitComment()
        model.commitPendingHistory()
        library.setTab(.lightTable)
        if library.isLoupeOpen { library.toggleLoupe() }
        library.dismissMessage()
        lastEnd = nil
        notice = nil
        activity = "Getting started"
        session = Session(client: client, allowedIDs: photos.filter(\.agentMayEdit).map(\.id))
        wakefulness = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "An agent is at work")
        DarkroomViewModel.showMainWindow()
        return AgentAnswer(welcome())
    }

    /// Ends the session. What was done stays, in a roll of its own, and is saved. Returns what to tell the agent.
    @discardableResult func end(_ reason: End) -> String {
        guard let active = session else { return End.finished.problem }
        let client = active.client
        let allowed = active.allowedIDs
        let changed = changedIDs
        session = nil
        if let folder = active.pictureFolder { try? FileManager.default.removeItem(at: folder) }
        lastEnd = (client, reason)
        idleTask?.cancel()
        if let wakefulness { ProcessInfo.processInfo.endActivity(wakefulness) }
        wakefulness = nil
        notice = nil
        for id in Array(pending.keys) { finish(id, problem(reason.problem)) }

        let library = model.library
        var summary = "No photo was changed."
        if !changed.isEmpty {
            library.closeAllAgentPermissions()
            let photos = "\(changed.count) photo\(changed.count == 1 ? "" : "s")"
            let name = Self.rollName(on: Date(), taken: library.rolls.map(\.name))
            library.addRoll(named: name, with: changed)
            if let roll = library.rolls.last { library.reveal(changed, in: .roll(roll.id)) }
            let text = [reason.note, "The agent changed \(photos)."].compactMap { $0 }.joined(separator: " ")
            if isAllowed && reason != .quitting {
                library.show(text, allowAgain: allowed)
            } else {
                library.show(text)
            }
            summary = "\(photos) changed. The user finds them in the roll “\(name)”."
        } else {
            library.show(reason.note ?? "The agent finished without changing a photo.")
        }
        if let failure = model.saveCatalogNow() { summary += " But the changes couldn’t be saved: \(failure)" }
        return summary
    }

    /// "Agent · 24 Dec", and "Agent · 24 Dec (2)" if there is one already.
    static func rollName(on date: Date, taken: [String]) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "d MMM"
        let name = "Agent · \(formatter.string(from: date))"
        guard taken.contains(name) else { return name }
        return (2...).lazy.map { "\(name) (\($0))" }.first { !taken.contains($0) }!
    }

    func stop() { end(.stoppedByUser) }

    func clientLeft(_ client: UUID) {
        if session?.client == client { end(.disconnected) }
    }

    // MARK: - Calls

    /// Shorter in tests.
    @ObservationIgnored var idleLimit: Duration = .seconds(300)
    /// A call answers within this, whatever it is waiting for.
    @ObservationIgnored var callLimit: Duration = .seconds(25)
    /// Replaced in tests, to hold a call while it runs.
    @ObservationIgnored var beforeRun: @MainActor () async -> Void = {}
    @ObservationIgnored private var idleTask: Task<Void, Never>?
    @ObservationIgnored private var pending: [UUID: CheckedContinuation<AgentAnswer, Never>] = [:]
    @ObservationIgnored private var work: [UUID: Task<Void, Never>] = [:]

    func call(_ name: String, _ arguments: [String: JSONValue], from client: UUID) async -> AgentAnswer {
        guard let tool = AgentTool(rawValue: name) else { return problem("There is no tool “\(name)”.") }
        guard isAllowed else { return problem(Self.notAllowedText) }
        if tool == .startSession {
            let answer = start(client)
            if session?.client == client { waitForNextCall() }
            return answer
        }
        guard session?.client == client else {
            if let lastEnd, lastEnd.client == client { return problem(lastEnd.reason.problem) }
            return problem(session == nil ? End.finished.problem : "Another agent is using Latent.")
        }
        if tool == .finishSession { return AgentAnswer(end(.finished)) }

        idleTask?.cancel()
        let id = UUID()
        let answer = await withCheckedContinuation { continuation in
            pending[id] = continuation
            work[id] = Task {
                await beforeRun()
                // Stopped before it began: not carried out.
                if !Task.isCancelled { finish(id, await run(tool, arguments)) }
            }
            // Weak: a timer mustn't keep this alive after the app's model, which it can't do without.
            Task { [weak self, callLimit] in
                try? await Task.sleep(for: callLimit)
                self?.finish(id, AgentAnswer("Latent is still working on this. Ask again in a few seconds.", isError: true))
            }
        }
        waitForNextCall()
        return answer
    }

    static let notAllowedText = "Agents aren’t allowed to use Latent. Ask the user to turn on “Allow agents to use Latent” in Latent’s Settings."

    /// Answers a call once: with what the tool says, that it takes too long, or that the session has ended.
    private func finish(_ id: UUID, _ answer: AgentAnswer) {
        guard let continuation = pending.removeValue(forKey: id) else { return }
        // What takes too long goes on in the background, so that it is ready next time.
        if session == nil { work[id]?.cancel() }
        work[id] = nil
        continuation.resume(returning: answer)
    }

    private func waitForNextCall() {
        idleTask?.cancel()
        guard session != nil, pending.isEmpty else { return }
        idleTask = Task { [weak self, idleLimit] in
            try? await Task.sleep(for: idleLimit)
            if !Task.isCancelled { self?.end(.idle) }
        }
    }

    private func problem(_ text: String) -> AgentAnswer { AgentAnswer(text, isError: true) }

    private func run(_ tool: AgentTool, _ arguments: [String: JSONValue]) async -> AgentAnswer {
        let input = AgentArguments(arguments)
        do {
            switch tool {
            case .startSession, .finishSession: return problem("")
            case .listPhotos: return try listPhotos(input)
            case .getPreviews: return try await getPreviews(input)
            case .inspectPhoto: return try await inspectPhoto(input)
            case .listFilms: return try listFilms(input)
            case .compareFilms: return try await compareFilms(input)
            case .setMarks: return try setMarks(input)
            case .applyFilm: return try applyFilm(input)
            }
        } catch {
            return problem((error as? AgentProblem)?.text ?? error.localizedDescription)
        }
    }

    // MARK: - For the tools

    /// Changes the session's records; nothing if it has ended meanwhile.
    func note(_ change: (inout Session) -> Void) {
        if session != nil { change(&session!) }
    }

    /// The photos an agent can see: not the HDR test chart, which has no file.
    var photos: [RollFrame] { model.frames.filter { $0.fileRef != nil } }

    /// How a photo is called towards the agent: the start of its ID, as long as needed to be unique. The same in every session, so an ID
    /// from an earlier one never means another photo.
    func shortIDs() -> [UUID: String] {
        let ids = photos.map(\.id)
        let count = Dictionary(ids.map { ($0.uuidString.prefix(8), 1) }, uniquingKeysWith: +)
        return Dictionary(uniqueKeysWithValues: ids.map { ($0, count[$0.uuidString.prefix(8)] == 1 ? String($0.uuidString.prefix(8)) : $0.uuidString) })
    }

    /// The photo with this ID, or what is wrong with it.
    func photo(_ id: String) -> Result<RollFrame, AgentProblem> {
        let found = id.count < 8 ? [] : photos.filter { $0.id.uuidString.hasPrefix(id.uppercased()) }
        if found.count == 1 { return .success(found[0]) }
        return .failure(AgentProblem(found.isEmpty ? "no photo has this id; take ids from list_photos" : "more than one photo has an id that starts like this"))
    }
}

/// Why a call, or one photo in it, was refused.
struct AgentProblem: Error, Equatable {
    let text: String
    init(_ text: String) { self.text = text }
}

/// The arguments of a call, checked: a wrong type, a missing or an unknown name is an error that says what is expected.
struct AgentArguments {
    private let values: [String: JSONValue]
    /// "photos[2]." in messages about a list's items.
    private let place: String

    init(_ values: [String: JSONValue], place: String = "") {
        self.values = values.filter { $0.value != .null }
        self.place = place
        nulls = Set(values.filter { $0.value == .null }.keys)
    }

    /// Names given as null, which only some arguments take ("take the film away").
    let nulls: Set<String>

    private func wrong(_ name: String, _ expected: String) -> AgentProblem { AgentProblem("“\(place)\(name)” must be \(expected).") }

    /// Call first: a misspelt argument must not be ignored.
    func allow(_ names: String...) throws {
        if let unknown = (Array(values.keys) + Array(nulls)).sorted().first(where: { !names.contains($0) }) {
            throw AgentProblem("There is no argument “\(place)\(unknown)”. \(names.isEmpty ? "This tool takes none." : "It can be: \(names.joined(separator: ", ")).")")
        }
    }

    func has(_ name: String) -> Bool { values[name] != nil }

    func string(_ name: String) throws -> String? {
        guard let value = values[name] else { return nil }
        guard case let .string(text) = value else { throw wrong(name, "a text") }
        return text
    }

    func bool(_ name: String) throws -> Bool? {
        guard let value = values[name] else { return nil }
        guard case let .bool(flag) = value else { throw wrong(name, "true or false") }
        return flag
    }

    func number(_ name: String, in range: ClosedRange<Double>) throws -> Double? {
        guard let value = values[name] else { return nil }
        guard case let .number(number) = value, range.contains(number) else {
            throw wrong(name, "a number from \(range.lowerBound.formatted()) to \(range.upperBound.formatted())")
        }
        return number
    }

    func integer(_ name: String, in range: ClosedRange<Int>) throws -> Int? {
        guard let value = values[name] else { return nil }
        guard case let .number(number) = value, let whole = Int(exactly: number), range.contains(whole) else {
            throw wrong(name, "a whole number from \(range.lowerBound) to \(range.upperBound)")
        }
        return whole
    }

    func strings(_ name: String, count: ClosedRange<Int>) throws -> [String] {
        guard case let .array(items) = values[name], count.contains(items.count) else {
            throw wrong(name, "a list of \(count.lowerBound) to \(count.upperBound) texts")
        }
        return try items.map {
            guard case let .string(text) = $0 else { throw wrong(name, "a list of texts") }
            return text
        }
    }

    func objects(_ name: String, count: ClosedRange<Int>) throws -> [AgentArguments] {
        guard case let .array(items) = values[name], count.contains(items.count) else {
            throw wrong(name, "a list of \(count.lowerBound) to \(count.upperBound) objects")
        }
        return try items.enumerated().map { i, item in
            guard case let .object(fields) = item else { throw wrong("\(name)[\(i)]", "an object") }
            return AgentArguments(fields, place: "\(name)[\(i)].")
        }
    }

    /// An object's own arguments ("region").
    func object(_ name: String) throws -> AgentArguments? {
        guard let value = values[name] else { return nil }
        guard case let .object(fields) = value else { throw wrong(name, "an object") }
        return AgentArguments(fields, place: "\(place)\(name).")
    }

    func required<T>(_ name: String, _ value: T?) throws -> T {
        guard let value else { throw AgentProblem("“\(place)\(name)” is missing.") }
        return value
    }
}
