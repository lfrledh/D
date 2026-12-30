@testable import DInference
import DRuntime
import Foundation
import Testing

private let digest = String(repeating: "a", count: 64)
private let revision = String(repeating: "b", count: 40)
private let keys: Set<String> = ["purpose", "option"]

private func definition(_ task: EngineTask, model: String, engine: String,
                        replacing: (String) -> String = { $0 }) throws -> EngineDeclaration {
    let port = switch task {
    case .text: "messages"
    case .speech: "text"
    case .pitch: "audio"
    default: "prompt"
    }
    let raw = """
    {"id":"\(model)","repository":"local/probe","revision":"\(revision)",
     "files":[{"path":"data","size":6,"sha256":"\(digest)"}],
     "display":{"family":"Probe","name":"Isolated probe","precision":"test","purposeKey":"purpose"},
     "engine":{"id":"\(engine)","minVersion":2,"config":{"scale":3}},
     "tasks":[{"task":"\(task.rawValue)","inputs":{"\(port)":{"required":true,"maximum":2}},
      "output":{"format":"test"},"parameters":[
       {"id":"width","group":"basic","helpKey":"option","type":"integer","default":32,"multipleOf":8,"min":8},
       {"id":"height","group":"basic","helpKey":"option","type":"integer","default":16,"fixed":16},
       {"id":"steps","group":"advanced","helpKey":"option","type":"integer","default":9,"step":{"base":1,"every":4},"max":33},
       {"id":"switch","group":"basic","helpKey":"option","type":"text","default":"off","oneOf":["on","off"]},
       {"id":"seed","group":"basic","helpKey":"option","type":"seed","default":42}],
      "maxProduct":[{"factors":["width","height"],"limit":1024}],
      "conditions":[{"when":{"switch":"off"},"hide":["steps"],"forbid":["steps"]}]}],
     "residency":["full","low"],"memory":{"bytes":128},"preparation":[],"offered":true,"verification":["fixture"]}
    """
    return try JSONDecoder().decode(EngineDeclaration.self, from: Data(replacing(raw).utf8))
}

private actor Probe: ModelEngine {
    private var seal = "v1"
    private var attachment: String?
    func attach(_ id: String) { attachment = id }
    private var executed = [EngineJob]()
    private var releases = 0
    let block: Bool
    let requiresAttachment: Bool
    init(block: Bool = false, requiresAttachment: Bool = false) {
        self.block = block
        self.requiresAttachment = requiresAttachment
    }
    func change() { seal += "x" }
    func counts() -> [Int] { [executed.count, releases] }
    func inspect(_ model: ModelReference, residency: EngineResidency, declaration: EngineDeclaration) -> EngineInspection {
        .init(seal: seal, retainedBytes: 6, requiredFreeBytes: 0,
              needsCopy: requiresAttachment && residency == .low && attachment == nil,
              componentSeal: attachment)
    }
    func estimate(_ job: EngineJob, declaration: EngineDeclaration) -> [EngineEstimate] {
        [.init(method: nil, version: 1, resources: .init(peakBytes: 128)),
         .init(method: .layered, version: 2, resources: .init(peakBytes: 32))]
    }
    func prepare(_ request: EnginePreparation, declaration: EngineDeclaration,
                 emit: @escaping EngineEmitter) throws -> EngineInspection {
        throw InferenceFailure.invalidRequest("No converter declared")
    }
    func run(_ job: EngineJob, declaration: EngineDeclaration, emit: @escaping EngineEmitter) async throws -> InferenceResult {
        guard job.seal == seal else { throw InferenceFailure.inputIntegrityChanged("engine load") }
        executed.append(job)
        try await emit(.stage("compute"))
        if block { try await Task.sleep(for: .seconds(60)) }
        try await emit(.progress(completed: 1, total: 1))
        try await emit(.measurement(name: "steps", value: 1))
        if job.invocation.task == .text {
            try await emit(.textPartial(raw: "ab", reasoning: "a", text: "b"))
        }
        let media = job.invocation.task.resultMediaType
        let files = media.map { [ArtifactReference(url: job.invocation.outputDirectory.appendingPathComponent("output"), mediaType: $0)] }
        return .init(artifacts: files ?? [], metadata: ["task": job.invocation.task.rawValue, "model": declaration.id],
                     textResponse: media == nil ? .init(rawText: "ab", reasoningText: "a", finalText: "b", finishReason: .stop) : nil)
    }
    func release() { releases += 1 }
    func last() -> EngineJob? { executed.last }
}

private struct Fixture {
    let spec: EngineDeclaration
    let input: [String: [EngineInputValue]]
    let model = ModelReference(directory: FileManager.default.temporaryDirectory,
                               revision: revision, installationID: UUID())
    init(_ task: EngineTask) throws {
        spec = try definition(task, model: UUID().uuidString, engine: UUID().uuidString)
        input = switch task {
        case .pitch: ["audio": [.file(url: model.directory.appendingPathComponent("test"), sha256: digest)]]
        case .text: ["messages": [.message(.init(role: .user, parts: [.text("hello")]))]]
        case .speech: ["text": [.text("hello")]]
        default: ["prompt": [.text("hello")]]
        }
    }
    func request(_ fields: [String: EngineScalar] = [:], budget: UInt64 = 64) throws -> InferenceRequest {
        let call = try spec.invocation(for: spec.tasks[0].task, inputs: input, parameters: fields,
                                       outputDirectory: FileManager.default.temporaryDirectory)
        return .init(model: model, input: .declared(call), memoryBudgetBytes: budget, loadingSelection: .automatic)
    }
    func runtime(_ probe: Probe, _ decide: @escaping @Sendable (LowMemoryProposal) async -> LowMemoryDecision) throws -> InferenceRuntime {
        let adapter = try RegisteredEngine(id: spec.engine.id, versions: [spec.engine.id: 2], engine: probe,
                                           models: [spec], languageKeys: keys, authorize: { _ in (FileManager.default.temporaryDirectory, .installation) })
        return try InferenceRuntime(backends: [adapter], configuration: .init(memoryBudgetBytes: 192), decideLowMemory: decide)
    }
}

@Suite struct RegisteredEngineTests {
    #if DEBUG
    @Test func oneTrialConfigurationReusesAnExistingNativeEngine() throws {
        let shared = try JSONDecoder().decode(EngineRegistration.self, from: Data(#"""
            {"id":"probe","version":2,"mode":"native","tasks":["image.generate"],"converters":{}}
            """#.utf8))
        let live = try definition(.image, model: "regular", engine: "probe")
        let trial = try definition(.image, model: "alternate", engine: "probe") {
            $0.replacingOccurrences(of: #""offered":true"#, with: #""offered":false,"extensionTrial":true,"workflowNamespace":"alternate""#)
        }
        #expect(throws: (any Error).self) {
            try EngineCatalog(engines: [shared], models: [trial], languageKeys: keys)
        }
        let catalog = try EngineCatalog(engines: [shared], models: [live, trial], languageKeys: keys)
        #expect(catalog.projection(includingDevelopment: false).models.filter(\.offered) == [live])
        #expect(catalog.forExtensionTrial.engines == [shared])
        #expect(catalog.forExtensionTrial.models.map(\.id) == ["regular", "alternate"])
        #expect(catalog.forExtensionTrial.models.allSatisfy { $0.offered })
        #expect(catalog.models == [live, trial])
    }

    @Test func extensionBuildExposesOnlySelectedDeclarationsWithoutMutatingSource() throws {
        let native = try JSONDecoder().decode(EngineRegistration.self, from: Data(#"""
            {"id":"probe","version":2,"developmentOnly":true,"mode":"native","tasks":["image.generate"],"converters":{}}
            """#.utf8))
        let candidate = try definition(.image, model: "sample", engine: "probe") {
            $0.replacingOccurrences(of: #""offered":true"#, with: #""offered":false,"extensionTrial":true"#)
        }
        let sibling = try definition(.image, model: "other", engine: "probe") {
            $0.replacingOccurrences(of: #""offered":true"#, with: #""offered":false"#)
                .replacingOccurrences(of: revision, with: String(repeating: "c", count: 40))
        }
        let original = try EngineCatalog(engines: [native], models: [candidate, sibling], languageKeys: keys)
        let shipped = original.projection(includingDevelopment: false)
        #expect(shipped.models.isEmpty && shipped.engines.isEmpty)
        let selected = original.forExtensionTrial
        #expect(selected.models.map(\.id) == ["sample"])
        #expect(selected.models.first?.offered == true)
        #expect(selected.engines == [native])
        #expect(original.models == [candidate, sibling])
        #expect(!candidate.offered && !sibling.offered)
        let invalid = try definition(.image, model: "bad", engine: "probe") {
            $0.replacingOccurrences(of: #""offered":true"#, with: #""offered":true,"extensionTrial":true"#)
        }
        #expect(throws: (any Error).self) {
            try EngineCatalog(engines: [native], models: [invalid], languageKeys: keys)
        }
    }
    #endif

    @Test func validateIndependentTextSamplingBeforeRegistration() throws {
        let probe = try definition(.text, model: "sample-test", engine: "engine")
        let raw = try JSONEncoder().encode(probe)
        let base = try #require(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        let advice: [String: Any] = ["temperature": 0.6, "topP": 0.85, "topK": 33,
                                     "minP": 0.12, "repetitionPenalty": 1, "presencePenalty": -0.1]
        func validate(_ row: [String: Any]) throws {
            var object = base
            var task = try #require((base["tasks"] as? [[String: Any]])?.first)
            var params = try #require(task["parameters"] as? [[String: Any]])
            for (key, value) in advice {
                params.append(["id": key, "type": key == "topK" ? "integer" : "decimal",
                               "default": value, "group": "advanced", "helpKey": "option"])
            }
            params.append(["id": "thinking", "type": "boolean", "default": true, "group": "basic", "helpKey": "option"])
            task["parameters"] = params
            task["recommendedSampling"] = ["thinking": row, "ordinary": advice]
            object["tasks"] = [task]
            let model = try JSONDecoder().decode(EngineDeclaration.self, from: JSONSerialization.data(withJSONObject: object))
            try model.validate(engines: ["engine": 2], keys: keys)
        }
        try validate(advice)
        for (key, value) in [("topK", 0.25), ("topP", 1.1), ("temperature", -1), ("repetitionPenalty", 0)] {
            var invalid = advice
            invalid[key] = value
            #expect(throws: InferenceFailure.self) { try validate(invalid) }
        }
        #expect(throws: InferenceFailure.self) { try validate([:]) }
    }

    @Test func invalidPreparationBudgetsAndLayoutsFailBeforeAdmission() throws {
        func validate(_ metadata: String) throws {
            let model = try definition(.image, model: "example", engine: "engine") { raw in
                raw.replacingOccurrences(of: #""preparation":[]"#, with: metadata)
            }
            try model.validate(engines: ["engine": 2], keys: keys)
        }
        let conversion = #""preparation":[{"engine":"engine","converter":"pack","version":1}]"#
        let layout = #""assembly":"folderWithManifest","executionNamespace":"v1""#
        try validate(conversion + #","preparedOutputBytes":10"#)
        try validate(layout + #","preparation":[]"#)
        for bad in [conversion + #","preparedOutputBytes":0"#,
                    conversion + #","preparedOutputBytes":9223372036854775807"#,
                    layout + "," + conversion, #""assembly":"localComponentSet","preparation":[]"#,
                    #""preparedOutputBytes":1024,"preparation":[]"#] {
            #expect(throws: InferenceFailure.self) { try validate(bad) }
        }
    }

    @Test func conversionRouteMustBeUnambiguous() throws {
        func validate(_ steps: String) throws {
            let model = try definition(.music, model: "example", engine: "engine") { original in
                original.replacingOccurrences(of: #""preparation":[]"#, with: #""preparation":[\#(steps)]"#)
            }
            try model.validate(engines: ["engine": 2], keys: keys)
        }
        let acquire = #"{"engine":"engine","converter":"index","version":1}"#
        let onDemand = #"{"engine":"engine","converter":"split","version":1,"residency":"low"}"#
        try validate(acquire + "," + onDemand)
        for step in [acquire, onDemand] {
            let next = step.replacingOccurrences(of: #""version":1"#, with: #""version":2"#)
            #expect(throws: InferenceFailure.self) { try validate(step + "," + next) }
        }
    }

    @Test(arguments: EngineTask.allCases)
    func frozenLeasesOnlyChangeExecutionFiles(task: EngineTask) throws {
        let fixture = try Fixture(task)
        let value = try fixture.request()
        let original = try InferenceRequest.freeze(id: value.id, model: value.model, input: value.input,
            memoryBudgetBytes: 136, priority: .background, loadingSelection: .automatic)
        let copy = ModelReference(directory: fixture.model.directory.appendingPathComponent("copy"),
                                  revision: revision, installationID: UUID())
        let backend = BackendDescriptor(id: fixture.spec.engine.id, version: "1", capabilities: [task.capability])
        for method in [LowMemoryMethod.layered, .streaming] {
            let selected = try original.lowMemoryRequest(method: method)
            let call = try fixture.spec.invocation(for: task, inputs: fixture.input, parameters: [:],
                method: method, outputDirectory: FileManager.default.temporaryDirectory)
            #expect(selected.input == .declared(call))
            #expect(selected.loadingSelection == nil && original.explicitLowMemoryMethod == nil)
            #expect(selected.id == original.id && selected.model == original.model)
            #expect(selected.memoryBudgetBytes == 136 && selected.priority == .background)
            let log = InferenceExecutionRecord(request: selected, backend: backend, budget: 136)
            #expect(log.preferredMode == method.rawValue && log.method == method && log.explicitlySelected)
            #expect(throws: InferenceFailure.self) {
                try InferenceRequest.freeze(model: selected.model, input: selected.input, loadingSelection: .automatic)
            }
            #expect(throws: InferenceFailure.self) {
                try InferenceExecutionPlan(request: selected, method: method == .layered ? .streaming : .layered,
                    strategyVersion: 1, modelIdentityToken: "seal").validateSemantics(original: original)
            }
        }
        let prepared = try original.bindingExecutionFiles(copy)
        #expect(prepared.model == copy && original.model == fixture.model)
        #expect(prepared.input == original.input && prepared.id == original.id)
        #expect(prepared.priority == .background && prepared.memoryBudgetBytes == 136)
        #expect(prepared.loadingSelection == .automatic)
        #expect(try original.resolvingDefaultBudget(7) == original)
        let unspecified = try InferenceRequest.freeze(id: original.id, model: original.model, input: original.input,
            priority: .background, loadingSelection: .automatic)
        #expect(try unspecified.resolvingDefaultBudget(136) == original)
        #expect(unspecified.memoryBudgetBytes == nil)
        #expect(throws: InferenceFailure.self) { try unspecified.resolvingDefaultBudget(0) }
        #expect(throws: InferenceFailure.self) {
            try original.bindingExecutionFiles(.init(directory: copy.directory, revision: revision + "changed"))
        }
        #expect(throws: InferenceFailure.self) {
            try InferenceRequest.freeze(model: fixture.model, input: value.input, memoryBudgetBytes: 0)
        }
    }

    @Test(arguments: [false, true])
    func prepareOnSameInstallationPreservesSelection(explicit: Bool) async throws {
        let value = try Fixture(.music)
        let probe = Probe(requiresAttachment: true)
        let adapter = try RegisteredEngine(id: value.spec.engine.id, versions: [value.spec.engine.id: 2],
            engine: probe, models: [value.spec], languageKeys: keys,
            authorize: { _ in (FileManager.default.temporaryDirectory, .installation) })
        let runtime = try InferenceRuntime(backends: [adapter], configuration: .init(memoryBudgetBytes: 192),
            decideLowMemory: { _ in
                #expect(!explicit)
                return .allowOnce
            }, prepareModelFiles: { proposed, _ in
                #expect(proposed.explicitLowMemoryMethod == .layered)
                await probe.attach("ready")
                return .init(reference: proposed.model, preparationIdentity: "prepared", release: {})
            })
        let original = try value.request()
        let request = try explicit ? original.lowMemoryRequest(method: .layered) : original
        let run = try await runtime.submit(request, backendID: value.spec.engine.id)
        for try await _ in run.events {}
        guard case .completed = await run.outcome() else { Issue.record("Not executed after preparation"); return }
        #expect(await probe.last()?.invocation.method == .layered)
        #expect(await probe.last()?.componentSeal == "ready")
        #expect(await probe.counts() == [1, 1])
    }

    @Test func swappedComponentRejectsBothRevalidationAndReload() async throws {
        let value = try Fixture(.music)
        let probe = Probe(requiresAttachment: true)
        await probe.attach("first")
        let adapter = try RegisteredEngine(id: value.spec.engine.id, versions: [value.spec.engine.id: 2],
            engine: probe, models: [value.spec], languageKeys: keys,
            authorize: { _ in (FileManager.default.temporaryDirectory, .installation) })
        let request = try value.request()
        _ = try await adapter.estimate(request)
        let plan = try #require(try await adapter.lowMemoryPlans(for: request).first)
        _ = try await adapter.estimate(plan.request)
        await probe.attach("other")
        await #expect(throws: InferenceFailure.self) { try await adapter.validate(plan, for: request) }
        await #expect(throws: InferenceFailure.self) { _ = try await adapter.estimate(plan.request) }
        await #expect(throws: InferenceFailure.self) { _ = try await adapter.execute(plan.request, emit: { _ in }) }
        #expect(await probe.last() == nil)
        await adapter.release()
        _ = try await adapter.estimate(request)
        await #expect(throws: InferenceFailure.self) { try await adapter.validate(plan, for: request) }
        await adapter.release()
        await probe.attach("first")
        _ = try await adapter.estimate(request)
        try await adapter.validate(plan, for: request)
        await adapter.release()
    }

    @Test(arguments: EngineTask.allCases)
    func coldRequestAndDecision(_ task: EngineTask) async throws {
        let value = try Fixture(task)
        let probe = Probe()
        let runtime = try value.runtime(probe) { _ in .allowOnce }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let request = try value.request(["seed": .number(Decimal(UInt64.max))])
        try JSONEncoder().encode(request).write(to: root, options: .withoutOverwriting)
        let reopened = try JSONDecoder().decode(InferenceRequest.self, from: Data(contentsOf: root))
        #expect(request == reopened)
        let run = try await runtime.submit(reopened, backendID: value.spec.engine.id)
        var events = [InferenceOutput]()
        for try await event in run.events { events.append(event) }
        guard case .completed(let result) = await run.outcome() else { Issue.record("run failed"); return }
        #expect(result.metadata["model"] == value.spec.id && result.metadata["task"] == task.rawValue)
        #expect(events.compactMap(\.safeTextDelta) == (task == .text ? ["b"] : []))
        #expect(events.contains(.stage("compute")) && events.contains(.measurement(name: "steps", value: 1)))
        let last = await probe.last()
        #expect(last?.invocation.seed == UInt64.max)
        #expect(last?.invocation.residency == .low && last?.model == request.model)
        #expect(await run.executionRecord()?.decision == .allowOnce)
        #expect(await probe.counts() == [1, 1])
    }

    @Test(arguments: EngineTask.allCases)
    func cancellationDrainsBeforeCompletion(_ task: EngineTask) async throws {
        let value = try Fixture(task)
        let probe = Probe(block: true)
        let runtime = try value.runtime(probe) { _ in Issue.record("unexpected proposal"); return .userStopped }
        let run = try await runtime.submit(value.request(budget: 150), backendID: value.spec.engine.id)
        var iterator = run.events.makeAsyncIterator()
        #expect(try await iterator.next() == .stage("compute"))
        await run.cancel()
        #expect(await run.outcome() == .cancelled)
        #expect(await probe.counts() == [1, 1])
    }

    @Test(arguments: [UInt64(64), 192])
    func inheritHostBudget(_ budget: UInt64) async throws {
        let value = try Fixture(.video)
        let probe = Probe()
        let adapter = try RegisteredEngine(id: value.spec.engine.id, versions: [value.spec.engine.id: 2], engine: probe,
                                           models: [value.spec], languageKeys: keys, authorize: { _ in (FileManager.default.temporaryDirectory, .installation) })
        let host = try InferenceRuntime(backends: [adapter], configuration: .init(memoryBudgetBytes: budget),
                                        decideLowMemory: { _ in .allowOnce })
        let request = try InferenceRequest(model: value.model, input: value.request().input, loadingSelection: .automatic)
        let run = try await host.submit(request, backendID: value.spec.engine.id)
        let outcome = await run.outcome()
        guard case .completed = outcome else { Issue.record("failed: \(outcome)"); return }
        let job = await probe.last()
        #expect(request.memoryBudgetBytes == nil)
        #expect(job?.memoryBudgetBytes == budget)
        #expect(job?.invocation.residency == (budget == 64 ? .low : .full))
    }

    @Test func missingOptInIsDifferentFromExplicitZero() throws {
        let spec = try definition(.image, model: "fixture", engine: "test") {
            $0.replacingOccurrences(of: "\"type\":\"seed\"", with: "\"type\":\"seed\",\"optional\":true")
        }
        try spec.validate(engines: ["test": 2], keys: keys)
        let folder = FileManager.default.temporaryDirectory
        let ports: [String: [EngineInputValue]] = ["prompt": [.text("hello")]]
        let unset = try spec.invocation(for: .image, inputs: ports, parameters: [:], outputDirectory: folder)
        let zero = try spec.invocation(for: .image, inputs: ports, parameters: ["seed": .number(0)], outputDirectory: folder)
        #expect(unset.seed == nil && zero.seed == 0)
        #expect(try spec.checkedInvocation(unset) == unset)
        #expect(try spec.checkedInvocation(zero) == zero)
        #expect(throws: InferenceFailure.self) {
            _ = try spec.invocation(for: .image, inputs: ports, parameters: ["seed": .number(-1)], outputDirectory: folder)
        }
    }

    @Test(arguments: EngineTask.allCases)
    func checkedFrozenInputsPinDeclarationAndOutput(_ task: EngineTask) throws {
        let f = try Fixture(task), root = URL(fileURLWithPath: "/owned/Tasks", isDirectory: true)
        let frozen = try f.spec.invocation(for: task, inputs: f.input, parameters: ["seed": .number(Decimal(UInt64.max))],
                                           method: .layered, outputDirectory: root)
        let decoded = try JSONDecoder().decode(EngineInvocation.self, from: JSONEncoder().encode(frozen))
        let checked = try f.spec.checkedInvocation(decoded)
        #expect(checked == frozen)
        let other = try Fixture(task)
        #expect(throws: InferenceFailure.self) { try other.spec.checkedInvocation(decoded) }
        let child = root.appendingPathComponent("reservation", isDirectory: true)
        if task == .video || task == .music || task == .speech {
            let remote = try #require(URL(string: "file://elsewhere/owned/Tasks/reservation/"))
            #expect(throws: InferenceFailure.self) { try f.spec.checkedInvocation(checked, reserving: remote) }
            for path in ["file://:4567/owned/Tasks/reservation/", "file://user@/owned/Tasks/reservation/",
                         "file:///owned/Tasks/other%2Freservation/", "file:///owned/Tasks/%2e%2e/"] {
                let url = try #require(URL(string: path))
                #expect(throws: InferenceFailure.self) { try f.spec.checkedInvocation(checked, reserving: url) }
            }
            let moved = try f.spec.checkedInvocation(checked, reserving: child)
            #expect(moved.outputDirectory == child && moved.method == frozen.method && moved.seed == UInt64.max)
            #expect(try f.spec.checkedInvocation(moved) == moved)
            #expect(throws: InferenceFailure.self) { try f.spec.checkedInvocation(checked, reserving: root.deletingLastPathComponent()) }
        } else {
            #expect(throws: InferenceFailure.self) { try f.spec.checkedInvocation(checked, reserving: child) }
        }
    }

    @Test func frozenFieldsMustNotBeRepairedByNewDefaults() throws {
        let f = try Fixture(.pitch)
        guard case .declared(let call) = try f.request().input else { Issue.record("fixture"); return }
        let bytes = try JSONEncoder().encode(call)
        for field in ["width", "seed"] {
            var raw = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            var values = try #require(raw["parameters"] as? [String: Any])
            if field == "seed" { values[field] = 42 } else { values.removeValue(forKey: field) }
            raw["parameters"] = values
            let bad = try JSONDecoder().decode(EngineInvocation.self, from: JSONSerialization.data(withJSONObject: raw))
            #expect(throws: InferenceFailure.self) { try f.spec.checkedInvocation(bad) }
        }
    }

    @Test func frozenMediaPreservesIdentityAndClock() throws {
        let file = URL(fileURLWithPath: "/isolated/record")
        func build(_ task: EngineTask, port: String, input: EngineInputValue) throws -> EngineInvocation {
            let spec = try definition(task, model: "fixture", engine: "local") {
                $0.replacingOccurrences(of: #""inputs":{"#, with: #""inputs":{"\#(port)":{"required":true},"#)
            }
            try spec.validate(engines: ["local": 2], keys: keys)
            return try spec.invocation(for: task, inputs: ["prompt": [.text("a")], port: [input]],
                                       parameters: [:], outputDirectory: file.deletingLastPathComponent())
        }
        let frame = EngineInputValue.frame(.init(url: file, width: 32, height: 16, byteCount: 104, contentSHA256: digest))
        let audio = EngineInputValue.audioSource(.init(url: file, sha256: digest, frameCount: 128, sampleRate: 44_100, channels: 2))
        for (task, port, input) in [(EngineTask.video, "firstFrame", frame), (.video, "lastFrame", frame),
                                    (.music, "referenceAudio", audio), (.music, "sourceAudio", audio)] {
            let command = try build(task, port: port, input: input)
            let read = try JSONDecoder().decode(EngineInvocation.self, from: JSONEncoder().encode(command))
            #expect(read.inputs[port] == [input])
            #expect(throws: InferenceFailure.self) {
                try build(task, port: port, input: .file(url: file, sha256: digest))
            }
        }
        #expect(throws: InferenceFailure.self) { try build(.video, port: "firstFrame", input: audio) }
        #expect(throws: InferenceFailure.self) { try build(.music, port: "sourceAudio", input: frame) }
        #expect(throws: InferenceFailure.self) {
            try build(.video, port: "lastFrame", input: .frame(.init(url: file, width: 1, height: 1, byteCount: 0, contentSHA256: digest)))
        }
        #expect(throws: InferenceFailure.self) {
            try build(.music, port: "referenceAudio", input: .audioSource(.init(url: file, sha256: digest, frameCount: 2, sampleRate: 0, channels: 2)))
        }
    }

    @Test func preparedIdentityPinsOneRecipeAndOneRevision() throws {
        func make(_ prefix: String, extra: String = "") throws -> EngineDeclaration {
            let value = try definition(.video, model: "prepared", engine: "host") {
                $0.replacingOccurrences(of: #""files":"#, with: #""executionNamespace":"\#(prefix)",\#(extra)"files":"#)
            }
            try value.validate(engines: ["host": 2], keys: keys)
            return value
        }
        #expect(try make("variant-1").executionRevision == "variant-1@" + revision)
        #expect(throws: InferenceFailure.self) { try make("escape@fake") }
        #expect(throws: InferenceFailure.self) { try make("variant", extra: #""executionArtifact":"data","#) }
    }

    @Test func executionIdentityMustPinAnExistingFile() throws {
        func artifact(_ name: String) throws -> EngineDeclaration {
            try definition(.pitch, model: "sample", engine: "native") {
                $0.replacingOccurrences(of: "\"files\":", with: "\"executionArtifact\":\"\(name)\",\"files\":")
            }
        }
        let pinned = try artifact("data")
        try pinned.validate(engines: ["native": 2], keys: keys)
        #expect(pinned.executionRevision == digest)
        #expect(pinned.revision == revision)
        #expect(throws: InferenceFailure.self) {
            try artifact("other").validate(engines: ["native": 2], keys: keys)
        }
    }

    @Test func explicitFolderNeverInventsAnInstallation() throws {
        let value = try Fixture(.image)
        let request = try InferenceRequest(
            model: .init(directory: value.model.directory, revision: value.model.revision),
            input: value.request().input, memoryBudgetBytes: 64)
        #expect(throws: InferenceFailure.self) { try EngineJob(request: request, declaration: value.spec, seal: "v1") }
        #expect(throws: InferenceFailure.self) {
            try EngineJob(request: request, declaration: value.spec, seal: "v1",
                          access: .folder(value.model.directory.appendingPathComponent("other")))
        }
        let job = try EngineJob(request: request, declaration: value.spec, seal: "v1",
                                access: .folder(value.model.directory))
        #expect(job.model.installationID == nil)
        #expect(!EngineAccess.folder(value.model.directory).permits(value.model))
    }

    @Test func rejectConflictingInputsAndUnrelatedResults() throws {
        let conflict = try definition(.text, model: "test", engine: "test") {
            $0.replacingOccurrences(of: "\"messages\":", with: "\"prompt\":{\"required\":true},\"messages\":")
        }
        #expect(throws: InferenceFailure.self) { try conflict.validate(engines: ["test": 2], keys: keys) }
        let f = try Fixture(.image)
        let job = try EngineJob(request: f.request(), declaration: f.spec, seal: "v1")
        #expect(throws: InferenceFailure.self) { try job.validate(InferenceResult()) }
        let other = ArtifactReference(url: URL(fileURLWithPath: "/outside.png"), mediaType: "image/png")
        #expect(throws: InferenceFailure.self) { try job.validate(.init(artifacts: [other])) }
        #expect(throws: InferenceFailure.self) { try EngineJob.validate(.preview(other), running: job) }
        #expect(throws: InferenceFailure.self) { try EngineJob.validate(.textDelta("bad"), running: nil) }
    }

    @Test func rejectForgedRoleMetadata() throws {
        let value = try Fixture(.text)
        for message in [TextMessage(role: .tool, parts: [.text("orphan")], toolCallID: "missing"),
                        TextMessage(role: .user, parts: [.text("question")], reasoningContent: "not assistant")] {
            #expect(throws: InferenceFailure.self) {
                try value.spec.invocation(for: .text, inputs: ["messages": [.message(message)]], parameters: [:],
                                          outputDirectory: value.model.directory)
            }
        }
    }

    @Test(arguments: EngineTask.allCases)
    func withdrawnDeclaresHistoryButIsNotOfferedForExecution(_ task: EngineTask) async throws {
        let original = try Fixture(task)
        let request = try original.request()
        let engine = original.spec.engine.id
        let spec = try definition(task, model: original.spec.id, engine: engine) {
            $0.replacingOccurrences(of: "\"offered\":true", with: "\"offered\":false")
        }
        try spec.validate(engines: [engine: 2], keys: keys)
        let adapter = try RegisteredEngine(id: engine, versions: [engine: 2], engine: Probe(),
                                           models: [spec], languageKeys: keys, authorize: { _ in (FileManager.default.temporaryDirectory, .installation) })
        #expect(adapter.descriptor.capabilities.isEmpty)
        await #expect(throws: InferenceFailure.self) { try await adapter.estimate(request) }
    }

    @Test func registrationDoesNotDisplacePendingApproval() async throws {
        let value = try Fixture(.image)
        let probe = Probe()
        let backend = try RegisteredEngine(id: value.spec.engine.id, versions: [value.spec.engine.id: 2],
            engine: probe, models: [value.spec], languageKeys: keys,
            authorize: { _ in (FileManager.default.temporaryDirectory, .installation) })
        let first = try value.request()
        _ = try await backend.estimate(first)
        let low = try #require(try await backend.lowMemoryPlans(for: first).first)
        // A model picker can validate another folder while this prompt is open.
        let second = InferenceRequest(model: .init(directory: value.model.directory,
            revision: value.model.revision, installationID: UUID()), input: first.input, memoryBudgetBytes: 200)
        _ = try await backend.inspectForRegistration(second)
        try await backend.validate(low, for: first)
        #expect(await probe.counts() == [0, 0])
        await backend.release()
    }

    @Test func swappedAfterApprovalNeverRuns() async throws {
        let value = try Fixture(.image)
        let probe = Probe()
        let runtime = try value.runtime(probe) { _ in await probe.change(); return .allowedByPreference }
        let run = try await runtime.submit(value.request(), backendID: value.spec.engine.id)
        guard case .failed(.inputIntegrityChanged) = await run.outcome() else { Issue.record("lost seal"); return }
        #expect(await probe.counts() == [0, 1])
    }

    @Test func schemaAndExecutionRejectInvalidValues() throws {
        let value = try Fixture(.image)
        for (before, after) in [("option","missing"), ("\"default\":32","\"default\":33"),
                                ("\"every\":4","\"every\":0"), ("\"data\"","\"../data\""),
                                ("\"minVersion\":2","\"minVersion\":3"), ("\"width\",\"height\"","\"missing\",\"height\"")] {
            let spec = try definition(.image, model: "model", engine: "engine") { $0.replacingOccurrences(of: before, with: after) }
            #expect(throws: InferenceFailure.self) { try spec.validate(engines: ["engine": 2], keys: keys) }
        }
        let invalid: [[String: EngineScalar]] = [
            ["unknown": .flag(true)], ["width": .number(7)], ["width": .number(72)], ["height": .number(15)],
            ["steps": .number(9)], ["switch": .text("other")], ["switch": .text("on"), "steps": .number(10)],
            ["switch": .text("on"), "steps": .number(37)], ["seed": .number(-1)], ["seed": .number(1.5)]
        ]
        for params in invalid { #expect(throws: InferenceFailure.self) { try value.request(params) } }
        #expect(value.spec.tasks[0].hiddenFields(for: [:]) == ["steps"])
        for ports: [String: [EngineInputValue]] in [[:], ["prompt": []], ["prompt": [.text("1"),.text("2"),.text("3")]],
                                                    ["prompt": [.text("a")], "firstFrame": [.text("test")]]] {
            #expect(throws: InferenceFailure.self) {
                try value.spec.invocation(for: .image, inputs: ports, parameters: [:], outputDirectory: value.model.directory)
            }
        }
    }
}
