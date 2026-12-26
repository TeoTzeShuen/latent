import AgentLink
import FilmSimCore
import Foundation

// What an agent may change, checked here and nowhere else: only photos the user opened to agents in the Light Table, never changing or
// removing a comment written by the user. Each call is one undo step in the Light Table.
extension AgentAccess {
    /// Several photos in one call.
    static let changeLimit = 1...200
    static let notOpenText = "not open to agents; the user can allow it in the Light Table"

    /// What happened to one photo of a call.
    private struct Outcome {
        let photo: String
        var done: [String] = []
        var refused: [String] = []

        var line: String {
            let parts = [done.isEmpty ? nil : done.joined(separator: ", "), refused.isEmpty ? nil : "REFUSED: " + refused.joined(separator: "; ")]
            return "\(photo): " + (parts.allSatisfy { $0 == nil } ? "nothing to change" : parts.compactMap { $0 }.joined(separator: ". "))
        }
    }

    private func answer(_ outcomes: [Outcome]) -> AgentAnswer {
        let refused = outcomes.count { !$0.refused.isEmpty }
        let head = refused == 0 ? "All \(outcomes.count) done." : "\(refused) of \(outcomes.count) photos had something refused."
        return AgentAnswer(([head] + outcomes.map(\.line)).joined(separator: "\n"), isError: outcomes.allSatisfy { $0.done.isEmpty && !$0.refused.isEmpty })
    }

    /// Each photo of the call with its arguments. An unknown ID is refused by itself; the same photo twice is an error of the call.
    private func items(_ input: AgentArguments) throws -> [(name: String, input: AgentArguments, frame: Result<RollFrame, AgentProblem>)] {
        try input.allow("photos")
        var seen: Set<UUID> = []
        return try input.objects("photos", count: Self.changeLimit).map { item in
            let id = try item.required("id", item.string("id"))
            let frame = photo(id)
            if case let .success(frame) = frame, !seen.insert(frame.id).inserted {
                throw AgentProblem("Photo \(id) is in the list twice. Nothing was changed.")
            }
            return ((try? frame.get()).map { "\(id) \(Self.quoted($0.name))" } ?? Self.quoted(id), item, frame)
        }
    }

    // MARK: - Flags, stars and comments

    static let commentLimit = 300

    func setMarks(_ input: AgentArguments) throws -> AgentAnswer {
        struct Marks { var flag: PhotoFlag?; var rating: Int; var comment: PhotoComment? }
        var new: [UUID: Marks] = [:]
        var outcomes: [Outcome] = []
        guard let session else { throw AgentProblem(End.finished.problem) }

        for (name, item, found) in try items(input) {
            // Read before anything is refused: a call with a mistake in it changes nothing.
            try item.allow("id", "flag", "stars", "comment")
            let flagText = try item.string("flag")
            guard flagText == nil || ["pick", "reject", "none"].contains(flagText) else {
                throw AgentProblem("“flag” of \(name) must be pick, reject or none. Nothing was changed.")
            }
            let stars = try item.integer("stars", in: 0...5)
            let text = try item.string("comment")
            if let text, text.unicodeScalars.count > Self.commentLimit {
                throw AgentProblem("The comment of \(name) is longer than \(Self.commentLimit) characters. Nothing was changed.")
            }
            guard flagText != nil || stars != nil || text != nil else {
                throw AgentProblem("\(name) has neither flag, stars nor comment. Nothing was changed.")
            }

            var outcome = Outcome(photo: name)
            defer { outcomes.append(outcome) }
            let frame: RollFrame
            switch found {
            case let .failure(problem): outcome.refused.append(problem.text); continue
            case let .success(photo): frame = photo
            }
            guard frame.agentMayEdit else {
                outcome.refused.append(Self.notOpenText)
                continue
            }
            var marks = Marks(flag: frame.flag, rating: frame.rating, comment: frame.comment)
            let ownFlag = frame.flag != nil && session.flags[frame.id] == frame.flag
            let userComment = frame.comment?.author == .user
            let agentComment = frame.comment?.author == .agent
            // Invisible characters alone are no reason either.
            let isBlank = text?.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters)).isEmpty ?? true
            let comment = isBlank ? nil : text.flatMap { PhotoComment($0, by: .agent) }

            if let flagText {
                let flag = PhotoFlag(rawValue: flagText)
                if flag != nil, userComment {
                    marks.flag = flag
                    let verb = flag == .pick ? "picked" : "rejected"
                    outcome.done.append("\(verb) (the user’s comment was kept; give your reason in your final message)")
                } else if flag != nil, comment == nil, !(agentComment && text == nil) {
                    outcome.refused.append("flag (it needs a comment with the reason)")
                } else {
                    marks.flag = flag
                    outcome.done.append(flag == nil ? "unflagged" : flag == .pick ? "picked" : "rejected")
                }
            }
            if let stars {
                marks.rating = stars
                outcome.done.append("\(stars) star\(stars == 1 ? "" : "s")")
            }
            if text != nil {
                if userComment {
                    outcome.refused.append("comment (written by the user)")
                } else if comment == nil, marks.flag != nil, ownFlag || agentComment {
                    outcome.refused.append("comment (a flag needs a reason; remove the flag too)")
                } else {
                    marks.comment = comment
                    outcome.done.append(comment == nil ? "comment removed" : "comment")
                }
            }
            if !outcome.done.isEmpty { new[frame.id] = marks }
        }

        let before = Dictionary(uniqueKeysWithValues: new.keys.compactMap { id in model.library.frame(id).map { (id, $0) } })
        model.library.setMarks(Array(new.keys), label: "Agent: flags, stars and comments", recordAgentEdit: true) { frame in
            guard let marks = new[frame.id] else { return }
            frame.flag = marks.flag
            frame.rating = marks.rating
            frame.comment = marks.comment
        }
        note { session in
            for (id, frame) in before {
                guard let marks = new[id] else { continue }
                if session.original[id] == nil { session.original[id] = frame }
                // Only what this call changed: a value of the user's that stayed is not the agent's.
                if marks.flag != frame.flag { session.flags[id] = marks.flag }
            }
        }
        activity = "Flagging and rating"
        return answer(outcomes)
    }

    // MARK: - Films

    /// What an agent can choose from: not the films that are off, even if the strip shows one because it is in use.
    var films: [FilmStripItem] { model.stripItems(for: model.enabledStocks) }

    /// Films and recipes under the IDs the agent knows them by.
    func film(_ id: String) throws -> FilmStripItem {
        guard let item = films.first(where: { $0.id == id }) else {
            throw AgentProblem("no film or recipe has the id “\(id)”; take ids from list_films")
        }
        if case let .recipe(recipe, _) = item.kind, let missing = model.missingAddonDescriptions(for: recipe).first {
            throw AgentProblem("the recipe “\(recipe.name)” needs \(missing), which isn’t installed")
        }
        return item
    }

    /// `edit` with another film or recipe, and the exposure if one is given.
    static func look(_ item: FilmStripItem, exposure: Double?, on edit: CatalogFrameEdit) -> CatalogFrameEdit {
        var look: CatalogFrameEdit = switch item.kind {
        case let .stock(id, _): edit.applyingStock(id)
        case let .recipe(recipe, _): edit.applyingRecipe(recipe)
        }
        if let exposure { look.settings.exposureEV = Float(exposure) }
        return look
    }

    static let exposureRange = Double(CatalogFrameEdit.exposureRange.lowerBound)...Double(CatalogFrameEdit.exposureRange.upperBound)

    func applyFilm(_ input: AgentArguments) throws -> AgentAnswer {
        var new: [UUID: LibraryModel.AgentLook] = [:]
        var outcomes: [Outcome] = []
        guard let session else { throw AgentProblem(End.finished.problem) }

        for (name, item, found) in try items(input) {
            try item.allow("id", "film", "exposure")
            let filmID = try item.string("film")
            let hasNullFilm = item.nulls.contains("film")
            let exposure = try item.number("exposure", in: Self.exposureRange)
            guard filmID != nil || hasNullFilm || exposure != nil else {
                throw AgentProblem("“\(name)” needs “film” (an id from list_films, or null to restore the start of the session) or “exposure”. Nothing was changed.")
            }
            if hasNullFilm && exposure != nil {
                throw AgentProblem("“film” of \(name) can’t be null with “exposure”. Nothing was changed.")
            }

            var outcome = Outcome(photo: name)
            defer { outcomes.append(outcome) }
            do {
                let frame = try found.get()
                guard frame.agentMayEdit else {
                    throw AgentProblem(Self.notOpenText)
                }
                let startFrame = session.original[frame.id] ?? frame
                let startEdit = startFrame.edit ?? model.defaultFrameEdit()
                if hasNullFilm {
                    if frame.edit != startFrame.edit || frame.history != startFrame.history {
                        new[frame.id] = .restore(edit: startFrame.edit, history: startFrame.history)
                        outcome.done.append(startFrame.edit == nil ? "film taken away" : "restored")
                    }
                    continue
                }
                if let filmID {
                    let film = try film(filmID)
                    // Always from the start of the session, so that a second choice has nothing left of the first.
                    let edit = Self.look(film, exposure: exposure, on: startEdit)
                    let ev = exposure.map { String(format: " %+.2f EV", $0) } ?? ""
                    new[frame.id] = .set(edit: edit, label: "Agent: \(film.title)\(ev)")
                    outcome.done.append(film.title + ev)
                } else if let exposure {
                    // Exposure alone builds on the look the photo has now.
                    var edit = frame.edit ?? model.defaultFrameEdit()
                    edit.settings.exposureEV = Float(exposure)
                    let ev = String(format: "%+.2f EV", exposure)
                    new[frame.id] = .set(edit: edit, label: "Agent: Exposure \(ev)")
                    outcome.done.append("exposure \(ev)")
                }
            } catch let problem as AgentProblem {
                outcome.refused.append(problem.text)
            }
        }

        let before = Dictionary(uniqueKeysWithValues: new.keys.compactMap { id in model.library.frame(id).map { (id, $0) } })
        model.library.setLooks(new, label: "Agent: films")
        note { session in
            for (id, frame) in before {
                if session.original[id] == nil { session.original[id] = frame }
            }
        }
        activity = "Choosing films"
        return answer(outcomes)
    }
}
