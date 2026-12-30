import Foundation
import DInference

extension QuickAudioPresentation {
    public static func isDeclaredMusic(_ operationID: String) -> Bool {
        guard let route = DeclaredModel.route(operationID) else { return false }
        return route.task == .music && route.output == .audio && route.model.offered
    }

    static func requiresSource(_ node: WorkflowNode) -> Bool {
        ["cover", "repaint"].contains(node.parameters["mode"]?.string ?? "")
    }

    public static func form(for draft: QuickDraft) -> Self? {
        WorkflowRegistry.standard.definition(for: draft.node)?.quickAudio
    }
    private static func schema(for draft: QuickDraft) -> EngineTaskSchema? {
        let rows = WorkflowModelRoutes.catalogEntries.filter { $0.workflowProfileID == draft.node.operationID }
        let schemas = rows.compactMap { $0.installationDeclaration?.tasks.first { $0.task == .music } }
        guard let schema = schemas.first, rows.count == schemas.count,
              schemas.allSatisfy({ $0 == schema }) else { return nil }
        return schema
    }

    /// Preserve the persisted field contract if a historical form used different
    /// options or a different default. The control and admission share this list.
    public static func choice(_ id: String, in draft: QuickDraft) -> (options: [String], initial: String)? {
        guard let field = WorkflowRegistry.standard.definition(for: draft.node)?.fields.first(where: { $0.id == id }),
              case .choice(let saved) = field.kind, let initial = field.defaultValue.string else { return nil }
        if let parameter = schema(for: draft)?.parameters.first(where: { $0.id == id }),
           let projected = try? parameter.field(), case .choice(let options) = projected.kind,
           options.count == saved.count, Set(options) == Set(saved), projected.defaultValue == field.defaultValue {
            return (options, initial)
        }
        return (saved, initial)
    }

    /// Project the signed generation schema into the existing compact editor.
    /// Lyrics language has a dedicated editor. Loading and budget are host controls.
    public static func advancedFields(_ draft: QuickDraft) -> [String] {
        guard let form = form(for: draft), !requiresWorkflow(draft),
              let definition = WorkflowRegistry.standard.definition(for: draft.node) else { return [] }
        let order = ["seed", "steps", "guidance", "bpm", "keyScale", "meter"]
        let controls = form == .vocalTrack ? ["loadingStrategy", "memoryBudgetGiB"] : []
        let fieldIDs = Set(definition.fields.map(\.id))
        guard let schema = schema(for: draft) else { return (order + controls).filter(fieldIDs.contains) }
        let rules = schema.activeRules(for: draft.node)
        let visible = schema.parameters.filter { field in
            field.group == .advanced && field.id != "language" && fieldIDs.contains(field.id) &&
                !rules.contains { $0.hide?.contains(field.id) == true || $0.forbid?.contains(field.id) == true }
        }.map(\.id)
        return order.filter(visible.contains) + visible.filter { !order.contains($0) && !controls.contains($0) }
            + controls.filter(fieldIDs.contains)
    }

    public static func requiresWorkflow(_ draft: QuickDraft) -> Bool {
        guard QuickCategory.category(for: draft.node.operationID) == .audio else { return false }
        if let route = DeclaredModel.route(draft.node.operationID) {
            let editable = route.inputs.filter { $0.kinds.contains(.audio) || $0.assetListKind == .audio }.map(\.id)
            return draft.node.dataConfiguration != nil || !Set(draft.inputs.keys).isSubset(of: editable)
        }
        guard let form = form(for: draft) else { return true }
        // Explicit ports retain their provenance and precedence. The compact form
        // edits parameter text only; never silently discard even an empty condition.
        guard draft.inputs.isEmpty, draft.node.dataConfiguration == nil else { return true }
        return form == .vocalTrack && draft.node.parameters["mode"]?.string != "generate"
    }
    public static func validationIssue(_ draft: QuickDraft, replay: Bool = false) -> DIssue? {
        guard QuickCategory.category(for: draft.node.operationID) == .audio else { return nil }
        // A saved text source may be valid even though the Quick form edits inline text.
        let frozenInputs = replay && draft.node.dataConfiguration == nil &&
            DeclaredModel.route(draft.node.operationID).map { Set(draft.inputs.keys).isSubset(of: $0.schema.inputs.keys) } == true
        if !frozenInputs && requiresWorkflow(draft) {
            return .init("This creation uses advanced audio settings. Continue in the node workflow.", code: "quick.audio.complex")
        }
        if DeclaredModel.route(draft.node.operationID)?.acceptsScoreSources == true,
           draft.inputs["lyrics"] == nil, draft.inputs["pitch"] == nil {
            guard let raw = draft.node.parameters["notes"]?.string,
                  let grid = try? JSONDecoder().decode(MelodyGrid.self, from: Data(raw.utf8)),
                  (try? MelodyTimeline(grid).canRun) == true else { return .init(code: "melody.unreadable") }
        }
        switch form(for: draft) {
        case .timedPrompt:
            if let raw = draft.fieldText["quickDurationSeconds"], frames(seconds: raw) == nil {
                return .init("Enter 0.04–16 seconds in steps of 0.04 seconds.", code: "quick.audio.durationGrid")
            }
            guard let frames = draft.node.parameters["durationFrames"]?.integer, (1...400).contains(frames) else {
                return .init("Enter 0.04–16 seconds in steps of 0.04 seconds.", code: "quick.audio.durationGrid")
            }
            guard let seed = UInt64(draft.node.parameters["seed"]?.string ?? ""), seed <= AudioRequest.mrt2MaximumSeed else {
                return .init("Enter a seed from 0 to 4294967295.", code: "quick.audio.seedInvalid")
            }
            if let definition = WorkflowRegistry.standard.definition(for: draft.node),
               let issue = WorkflowPromptCheck.issue(for: draft.node, definition: definition,
                                                      connected: Set(draft.inputs.keys)) { return issue }
            do {
                let condition = try WorkflowMRT2Condition.make(notes: nil, chords: nil, durationFrames: frames)
                try AudioRequest(prompt: draft.node.parameters["promptText"]?.string ?? "", seed: seed, noteSequence: condition).validate()
            } catch {
                return .init(error.localizedDescription, code: "quick.audio.descriptionInvalid")
            }
        case .vocalTrack:
            let p = draft.node.parameters, lyrics = p["lyricsText"]?.string ?? ""
            guard let value = p["vocal"]?.string, choice("vocal", in: draft)?.options.contains(value) == true else {
                return .init("Choose Instrumental or With lyrics.", code: "quick.audio.vocalInvalid")
            }
            if p["vocal"]?.string == "instrumental", !lyrics.isEmpty {
                return .init("Lyrics are preserved. Choose With lyrics, or explicitly clear the lyrics before generating instrumental audio.", code: "quick.audio.lyricsConflict")
            }
            if p["mode"]?.string == "generate",
               (p["promptText"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               lyrics.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .init(code: "workflow.input.musicRequired")
            }
            do {
                _ = try WorkflowACEOperation.request(node: draft.node, prompt: p["promptText"]?.string ?? "",
                    lyrics: lyrics, reference: nil, source: nil)
            } catch {
                return .init("Check the audio generation settings. " + error.localizedDescription, code: "quick.audio.invalidSettings")
            }
        case nil: break
        }
        return nil
    }
    public static func batchIssue(_ draft: QuickDraft) -> DIssue? {
        guard form(for: draft) != nil || isDeclaredMusic(draft.node.operationID), draft.attempts > 1,
              let seed = UInt64(draft.node.parameters["seed"]?.string ?? "") else { return nil }
        let (last, overflow) = seed.addingReportingOverflow(UInt64(draft.attempts - 1))
        let limit = DeclaredModel.route(draft.node.operationID)?.schema.parameters
            .first { $0.id == "seed" && $0.type == .seed }?.max
        if overflow || Decimal(last) > (limit ?? Decimal(UInt32.max)) {
            return .init("The final attempt exceeds this model's seed range. Reduce the number to generate or the seed.", code: "quick.audio.seedBatch")
        }
        return nil
    }
    public static func hasUnexpectedOutput(_ run: QuickRunRecord) -> Bool {
        guard form(for: run.draft) != nil || isDeclaredMusic(run.draft.node.operationID) else { return false }
        func unexpected(_ value: WorkflowValue) -> Bool {
            switch value {
            case .asset(let ref), .data(.asset(let ref)): return ref.kind != .audio
            case .data, .receipt: return true
            case .collection(let candidates): return candidates.contains { $0.asset.map { $0.kind != .audio } ?? false }
            }
        }
        return run.outputs.values.contains(where: unexpected)
            || run.candidates.contains { $0.asset.map { $0.kind != .audio } ?? false }
    }
    /// Decimal arithmetic rejects off-grid input; displaying a saved frame count
    /// never mutates it. In particular 123 frames stays 4.92 seconds.
    public static func seconds(frames: Int) -> String {
        NSDecimalNumber(decimal: Decimal(frames) / 25).stringValue
    }
    public static func frames(seconds text: String) -> Int? {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, raw.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }),
              raw.filter({ $0 == "." }).count <= 1,
              let seconds = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")) else { return nil }
        var value = seconds * 25, rounded = Decimal()
        NSDecimalRound(&rounded, &value, 0, .plain)
        guard value == rounded, value >= 1, value <= 400 else { return nil }
        return NSDecimalNumber(decimal: value).intValue
    }
}
