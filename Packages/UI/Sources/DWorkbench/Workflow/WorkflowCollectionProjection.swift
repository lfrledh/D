import Foundation

extension WorkflowRuntimeAssetSource {
    public init(call: WorkflowCallReference, port: String, value: WorkflowValue, itemID: String? = nil, input: Bool = false) throws {
        self.call = call; self.port = port; self.input = input ? true : nil
        switch value {
        case .collection, .data(.list): self.itemID = itemID; wholeValue = itemID == nil ? true : nil
        default:
            guard itemID == nil || itemID == "value" else { throw DIssue("Invalid scalar item identity.", code: "container.issue.sourceUnavailable") }
            self.itemID = nil; wholeValue = true
        }
        outputDigest = try Self.digest(value)
    }
    private init(base: Self, itemID: String?, wholeValue: Bool?) {
        call = base.call; port = base.port; input = base.input; outputDigest = base.outputDigest
        self.itemID = itemID; self.wholeValue = wholeValue
    }
    /// One full digest for a bounded projection; each member still resolves and
    /// validates that complete version before any durable mutation.
    public static func projectedItems(call: WorkflowCallReference, port: String, value: WorkflowValue, input: Bool = false) throws -> [(item: WorkflowAssetContainer.Item, source: Self)] {
        let base = try Self(call: call, port: port, value: value, input: input)
        let collection: Bool
        switch value { case .collection, .data(.list): collection = true; default: collection = false }
        return try WorkflowAssetContainer.items(in: value).map { item in
            (item, Self(base: base, itemID: collection ? item.id : nil, wholeValue: collection ? nil : true))
        }
    }
    public func annotationIdentity(owner: WorkflowAssetLibraryOwner, value: WorkflowValue) throws -> WorkflowValueIdentity {
        let member = wholeValue == true || itemID == nil ? nil : itemID
        return try WorkflowValueIdentity(projectID: owner.projectID, instanceID: owner.instanceID, call: call,
            port: input == true ? "preview" : port, value: value, itemID: member, sourceVersion: member == nil ? nil : outputDigest)
    }
    public static func capture(_ record: WorkflowPlanCallRecord, port: String, itemID: String? = nil) throws -> Self {
        // The complete original input survives acceptance and rejection. Do not
        // redirect an already collected preview to the later filtered output.
        let isInput = [WorkflowAssetContainer.filterID, "d.asset.choose", "d.text.confirm"].contains(record.step.node.operationID) && port == "preview"
        let key = isInput ? "input" : port
        guard let value = (isInput ? record.step.inputs : record.step.outputs)[key] else { throw DIssue("Output is unavailable.", code: "container.issue.sourceUnavailable") }
        return try .init(call: .init(address: record.address, stepID: record.id), port: key, value: value, itemID: itemID, input: isInput)
    }
    public static func digest(_ value: WorkflowValue) throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return DChecksum.sha256(try encoder.encode(value))
    }
    public func validateForCollection(in runs: [WorkflowRun]) throws {
        guard let record = runs.first(where: { $0.id == call.address.runID })?.planCheckpoint?.records.first(where: { $0.address == call.address && $0.id == call.stepID }),
              (input == true
                ? [WorkflowAssetContainer.filterID, "d.asset.choose", "d.text.confirm"].contains(record.step.node.operationID) && [.waiting, .completed, .partial, .rejected].contains(record.step.status)
                : [.completed, .partial].contains(record.step.status)) else {
            throw DIssue("Wait until this output has a stable saved version before collecting it.", code: "container.issue.sourceUnsettled")
        }
        _ = try resolve(in: runs)
    }
    public func resolve(in runs: [WorkflowRun]) throws -> WorkflowValue {
        guard let run = runs.first(where: { $0.id == call.address.runID }),
              let record = run.planCheckpoint?.records.first(where: { $0.address == call.address && $0.id == call.stepID }),
              let output = (input == true ? record.step.inputs : record.step.outputs)[port], try Self.digest(output) == outputDigest else {
            throw DIssue("The exact saved output is no longer available.", code: "container.issue.sourceUnavailable")
        }
        let expectedWhole: Bool?
        switch output {
        case .collection, .data(.list): expectedWhole = itemID == nil ? true : nil
        default:
            guard itemID == nil else { throw DIssue("Saved scalar member identity is inconsistent.", code: "container.issue.sourceUnavailable") }
            expectedWhole = true
        }
        guard wholeValue == expectedWhole, input != false else { throw DIssue("Saved output member identity is inconsistent.", code: "container.issue.sourceUnavailable") }
        if let itemID {
            guard let item = try WorkflowAssetContainer.items(in: output).first(where: { $0.id == itemID }),
                  item.selectable, let value = item.value else { throw DIssue("The selected output item is unavailable.", code: "container.issue.sourceUnavailable") }
            return value
        }
        return output
    }
}

extension WorkflowValueIdentity {
    public init(projectID: UUID, instanceID: UUID, call: WorkflowCallReference, port: String,
                value: WorkflowValue, candidateID: UUID? = nil, itemID: String? = nil, sourceVersion: String? = nil) throws {
        struct Payload: Encodable {
            let version: Int
            let project: UUID
            let instance: UUID
            let call: WorkflowCallReference
            let port: String
            let candidate: UUID?
            let itemID: String?
            let sourceVersion: String?
            let value: WorkflowValue
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(Payload(version: 1, project: projectID, instance: instanceID,
            call: call, port: port, candidate: candidateID, itemID: itemID, sourceVersion: sourceVersion, value: value))
        storageKey = "runtime-value-v1:" + DChecksum.sha256(bytes)
    }
}

extension WorkflowAssetCollectionRequest {
    public static func event(_ record: WorkflowPlanCallRecord, previous: WorkflowPlanCallRecord?, owner: WorkflowAssetLibraryOwner) throws -> Self? {
        guard let rule = record.step.node.collectionRule else { return nil }
        let value: WorkflowValue, ids: [String], input: Bool
        if record.step.node.operationID == WorkflowAssetContainer.filterID,
           record.step.decision?.accepted == true, previous?.step.decision == nil,
           let original = record.step.inputs["input"], let chosen = record.step.decision?.selectedItemIDs {
            value = original; ids = chosen; input = true
        } else if record.step.node.operationID == WorkflowAssetContainer.previewID,
                  record.step.status == .completed, previous?.step.status != .completed,
                  let output = record.step.outputs["output"] {
            value = output; ids = try WorkflowAssetContainer.items(in: value).filter(\.selectable).map(\.id); input = false
        } else { return nil }
        var seen = Set<String>()
        let sources = try WorkflowAssetContainer.items(in: value).filter { ids.contains($0.id) }.map { item -> WorkflowLibrarySource in
            if let asset = item.value?.asset { return .asset(asset) }
            return .runtime(try .init(call: .init(address: record.address, stepID: record.id), port: input ? "input" : "output", value: value, itemID: item.id, input: input))
        }.filter { seen.insert($0.key).inserted }
        guard !sources.isEmpty else { return nil }
        return try .init(trigger: rule.id.uuidString + ":" + record.id.uuidString,
            owner: owner, sources: sources, folderID: rule.folderID, tagIDs: rule.tagIDs, origin: .init(address: record.address, stepID: record.id))
    }
}

extension SharedLibraryStore {
    public func applyCollectionOrganization(_ request: WorkflowAssetCollectionRequest, runs: [WorkflowRun]) throws {
        let keys = Set(try request.sources.map { try $0.metadataKey(owner: request.owner, runs: runs) })
        if let folder = request.folderID { try addMembers(keys, to: folder) }
        if let tags = request.tagIDs, !tags.isEmpty { try addTags(tags, to: keys) }
    }
}

extension WorkflowLibrarySource {
    public func metadataKey(owner: WorkflowAssetLibraryOwner, runs: [WorkflowRun]) throws -> String {
        switch self {
        case .asset(let ref):
            guard ref.projectID == owner.projectID else { throw DIssue("Asset project differs from collection owner.", code: "container.issue.sourceUnavailable") }
            return "asset:" + ref.projectID.uuidString + ":" + ref.assetID.uuidString
        case .runtime(let ref):
            return try ref.annotationIdentity(owner: owner, value: ref.resolve(in: runs)).storageKey
        }
    }
}
