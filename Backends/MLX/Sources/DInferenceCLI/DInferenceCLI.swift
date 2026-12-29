import DCompiledEngines
import Darwin
import DInference
import DMLXBackend
import DRuntime
import Foundation

@main
@MainActor
struct DInferenceCLI {
    static func main() async {
        // A closed stdout pipe should trigger managed cancellation, not terminate before cleanup.
        signal(SIGPIPE, SIG_IGN)
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == "--request-file" || arguments.first == "--legacy-request" {
            do {
                let command = try DocumentInvocation(arguments)
                if command.options.inspect {
                    var result = CLIReport()
                    result.backend = command.backend.descriptor
                    result.document = command.provenance
                    do {
                        let estimate = try await command.backend.estimate(command.request)
                        result.inspection = CLIInspection(estimate: estimate,
                            withinBudget: estimate.peakBytes <= command.options.memoryBudgetBytes)
                    } catch {
                        await command.backend.release()
                        throw error
                    }
                    await command.backend.release()
                    try command.workspace.write(result)
                    return
                }
                let runtime = try InferenceRuntime(backends: [command.backend],
                    configuration: .init(memoryBudgetBytes: command.options.memoryBudgetBytes))
                let control = ExecutionControl()
                let monitor = SignalMonitor(control: control)
                var report = CLIReport()
                report.backend = command.backend.descriptor
                report.document = command.provenance
                let start = ProcessInfo.processInfo.systemUptime
                let run = await execute(iteration: 1, options: command.options, runtime: runtime,
                    recorder: LifecycleRecorder(), control: control, backendID: command.backend.descriptor.id,
                    cleanup: nil, document: command.request)
                await runtime.shutdown()
                await monitor.stop()
                report.runs = [run]
                report.elapsedSeconds = ProcessInfo.processInfo.systemUptime - start
                report.exitCode = run.outcome == "cancelled" ? 130 :
                    (run.outcome == "completed" && run.outputError == nil ? 0 : 1)
                try command.workspace.write(report)
                exit(report.exitCode)
            } catch {
                CLIOutput.diagnostic("Document command failed: \(error)")
                exit(1)
            }
        }
        let started = ProcessInfo.processInfo.systemUptime
        var report = CLIReport()
        var reportPath = CLIOptions.reportDestination(in: arguments)
        var runtime: InferenceRuntime?
        var cleanup: EngineCommand.Cleanup?
        let control = ExecutionControl()
        var signalMonitor: SignalMonitor?

        do {
            guard let options = try CLIOptions.parse(arguments) else {
                try CLIOutput.text(CLIOptions.usage + "\n")
                return
            }
            report.options = options
            reportPath = options.report
            if !options.inspect { signalMonitor = SignalMonitor(control: control) }
            let recorder = LifecycleRecorder()
            let provider: any CommandBackend
            let model = try options.signedModel()
            let command = try CompiledEngines.command(for: options.capability.task, modelID: model.id)
            switch options.capability {
            case .text:
                guard case .text(let create) = command else {
                    throw CLIArgumentError("Unavailable text command.")
                }
                provider = try create(MLXBackendConfiguration(
                        maximumPromptTokens: options.maxPromptTokens,
                        maximumOutputTokens: options.maxOutputTokens,
                        cacheLimitBytes: options.cacheLimitBytes),
                    { event in await recorder.append(event) })
            case .image:
                guard let path = options.artifacts else {
                    throw CLIArgumentError("Image mode requires --artifacts.")
                }
                let directory = URL(fileURLWithPath: path, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                guard case .image(let profiles, let create) = command,
                      let profile = profiles.first(where: { $0.identifier == options.imageProfile }) else {
                    throw CLIArgumentError("Unavailable image command.")
                }
                let (image, discard) = try create(.init(artifactDirectory: directory,
                    profile: profile, memoryLimitBytes: options.imageMemoryLimitBytes),
                    { event in await recorder.append(event) })
                if !options.inspect { cleanup = discard }
                provider = image
            case .video:
                guard let artifacts = options.artifacts, let python = options.videoPython,
                      let script = options.videoScript else {
                    throw CLIArgumentError("Incomplete video launch configuration.")
                }
                let directory = URL(fileURLWithPath: artifacts, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                guard case .video(_, let create) = command else {
                    throw CLIArgumentError("Unavailable video command.")
                }
                provider = try create(URL(fileURLWithPath: python), URL(fileURLWithPath: script),
                                     directory, options.memoryBudgetBytes, options.timeoutSeconds)
            case .audio:
                guard let artifactPath = options.artifacts,
                      let python = options.audioPython,
                      let script = options.audioScript,
                      let vendor = options.audioVendor,
                      let manifest = options.audioManifest,
                      let profile = options.audioProfile else {
                    throw CLIArgumentError("Audio launch configuration is incomplete.")
                }
                let directory = URL(fileURLWithPath: artifactPath, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                guard case .audio(_, _, let create) = command else {
                    throw CLIArgumentError("Unavailable audio command.")
                }
                provider = try create(URL(fileURLWithPath: python), URL(fileURLWithPath: script),
                                     URL(fileURLWithPath: vendor, isDirectory: true), URL(fileURLWithPath: manifest),
                                     directory, profile, options.audioLicenseAcknowledged, options.timeoutSeconds)
            }
            let backend = try provider.scoped(to: URL(fileURLWithPath: options.model), declaration: model)
            report.backend = backend.descriptor
            if options.inspect {
                let estimate = try await backend.estimate(makeRequest(options: options))
                report.inspection = CLIInspection(
                    estimate: estimate, withinBudget: estimate.peakBytes <= options.memoryBudgetBytes)
            } else {
                let engine = try InferenceRuntime(
                    backends: [backend],
                    configuration: RuntimeConfiguration(memoryBudgetBytes: options.memoryBudgetBytes))
                runtime = engine

                for iteration in 1...options.repeatCount {
                    if await control.interruption != nil { break }
                    let runReport = await execute(iteration: iteration, options: options,
                                                  runtime: engine, recorder: recorder, control: control,
                                                  backendID: backend.descriptor.id, cleanup: cleanup)
                    report.runs.append(runReport)
                    if runReport.outcome == "failed" || runReport.outputError != nil
                        || runReport.artifactCleanupError != nil {
                        report.exitCode = 1
                    } else if runReport.outcome == "cancelled", report.exitCode == 0 {
                        report.exitCode = 130
                    }
                    if options.capability != .text, report.exitCode != 0 { break }
                }
            }
        } catch let error as CLIArgumentError {
            report.failure = error.localizedDescription
            report.exitCode = 2
            CLIOutput.diagnostic(error.localizedDescription + "\n" + CLIOptions.usage)
        } catch {
            report.failure = error.localizedDescription
            report.exitCode = 1
            CLIOutput.diagnostic("Execution failed: \(error.localizedDescription)")
        }

        // Outcome awaits per-run cleanup; shutdown also closes admission and drains any residual work.
        await runtime?.shutdown()
        do { try await cleanup?() }
        catch {
            report.artifactCleanupError = error.localizedDescription
            report.exitCode = 1
            CLIOutput.diagnostic("Artifact cleanup failed: \(error.localizedDescription)")
        }
        await signalMonitor?.stop()
        if let interruption = await control.interruption {
            report.terminationSignal = interruption.number
            if !report.hasInputIntegrityFailure { report.exitCode = 130 }
        }
        report.elapsedSeconds = ProcessInfo.processInfo.systemUptime - started
        if let reportPath {
            do {
                try report.write(to: reportPath)
                CLIOutput.diagnostic("Report saved: \(URL(fileURLWithPath: reportPath).path)")
            } catch {
                report.exitCode = 1
                CLIOutput.diagnostic("Cannot save report: \(error.localizedDescription)")
            }
        }
        signalMonitor?.restore()
        exit(report.exitCode)
    }

    private static func execute(iteration: Int, options: CLIOptions,
                                runtime: InferenceRuntime,
                                recorder: LifecycleRecorder,
                                control: ExecutionControl,
                                backendID: String, cleanup: EngineCommand.Cleanup?,
                                document: InferenceRequest? = nil) async -> CLIRunReport {
        let runID = document?.id ?? UUID()
        let started = ProcessInfo.processInfo.systemUptime
        var report = CLIRunReport(iteration: iteration, runID: runID, startedAt: Date())
        CLIOutput.diagnostic("Run \(iteration)/\(options.repeatCount): \(runID)")

        do {
            let request = try document ?? makeRequest(options: options, id: runID)
            report.request = request
            let run = try await runtime.submit(request, backendID: backendID)
            await control.activate(run)
            var outputFailure: String?
            do {
                for try await event in run.events {
                    var thresholdReached = false
                    let elapsed = ProcessInfo.processInfo.systemUptime - started
                    switch event {
                    case .textDelta(let fragment), .textPartial(_, _, let fragment):
                    guard !fragment.isEmpty else { continue }
                        report.chunkCount += 1
                        report.text += fragment
                        if report.firstChunkSeconds == nil { report.firstChunkSeconds = elapsed }
                        if outputFailure == nil {
                            do { try CLIOutput.text(fragment) }
                            catch { outputFailure = error.localizedDescription }
                        }
                        thresholdReached = options.cancelAfterChunks.map { report.chunkCount >= $0 } ?? false
                    case .stage, .measurement: break
                    case .videoPhase(let phase):
                        CLIOutput.diagnostic("[\(request.id)] video \(phase)")
                    case .progress(let completed, let total):
                        report.progress.append(CLIProgress(completed: completed, total: total, elapsedSeconds: elapsed))
                        if report.firstProgressSeconds == nil { report.firstProgressSeconds = elapsed }
                        CLIOutput.diagnostic("[\(request.id)] progress \(completed)/\(total)")
                        thresholdReached = options.cancelAfterSteps.map { completed >= $0 } ?? false
                    case .artifact(let artifact):
                        // Retain the reference before attempting stdout: published files survive
                        // output failure and remain discoverable in the execution report.
                        report.artifacts.append(artifact)
                        if report.firstArtifactSeconds == nil { report.firstArtifactSeconds = elapsed }
                        if outputFailure == nil {
                            do { try CLIOutput.artifact(artifact, runID: request.id) }
                            catch { outputFailure = error.localizedDescription }
                        }
                    case .preview:
                        break
                    }
                    if report.cancellationRequestedSeconds == nil, thresholdReached || outputFailure != nil {
                        report.cancellationRequestedSeconds = ProcessInfo.processInfo.systemUptime - started
                        await run.cancel()
                        // Keep consuming until the stream terminates; never abandon the task here.
                    }
                }
            } catch {
                report.streamError = error.localizedDescription
            }

            let outcome = await run.outcome()
            await control.clear(run.id)
            let finished = ProcessInfo.processInfo.systemUptime - started
            if report.cancellationRequestedSeconds == nil, case .cancelled = outcome,
               let interruption = await control.interruption {
                report.cancellationRequestedSeconds = max(0, interruption.uptimeSeconds - started)
            }
            if let requested = report.cancellationRequestedSeconds {
                report.cancellationLatencySeconds = max(0, finished - requested)
            }
            switch outcome {
            case .completed(let result):
                report.outcome = "completed"
                report.result = result
                // A backend may return a final artifact without an earlier artifact event.
                for artifact in result.artifacts where !report.artifacts.contains(artifact) {
                    report.artifacts.append(artifact)
                    if report.firstArtifactSeconds == nil {
                        report.firstArtifactSeconds = ProcessInfo.processInfo.systemUptime - started
                    }
                    if outputFailure == nil, options.capability != .text {
                        do { try CLIOutput.artifact(artifact, runID: request.id) }
                        catch { outputFailure = error.localizedDescription }
                    }
                }
            case .cancelled:
                report.outcome = "cancelled"
            case .failed(let failure):
                report.outcome = "failed"
                report.failure = failure
                report.errorMessage = failure.localizedDescription
            }
            if let outputFailure {
                report.outputError = "Cannot write stdout: \(outputFailure)"
            }
            if outputFailure == nil, options.capability == .text {
                do { try CLIOutput.text("\n") }
                catch {
                    report.outputError = "Cannot write stdout: \(error.localizedDescription)"
                }
            }
        } catch {
            report.outcome = "failed"
            report.failure = error as? InferenceFailure
            report.errorMessage = error.localizedDescription
        }
        // The run has drained before this host-owned cleanup. Published artifacts are retained.
        do { try await cleanup?() }
        catch {
            report.artifactCleanupError = error.localizedDescription
            CLIOutput.diagnostic("Artifact cleanup failed: \(error.localizedDescription)")
        }
        report.lifecycle = await recorder.take(for: runID)
        report.elapsedSeconds = ProcessInfo.processInfo.systemUptime - started
        let outputCount = options.capability == .text
            ? "\(report.chunkCount) chunks" : "\(report.artifacts.count) artifacts"
        CLIOutput.diagnostic("Run \(iteration): \(report.outcome), \(outputCount), "
            + String(format: "%.3f seconds", report.elapsedSeconds))
        if let errorMessage = report.errorMessage { CLIOutput.diagnostic(errorMessage) }
        if let outputError = report.outputError { CLIOutput.diagnostic(outputError) }
        return report
    }

    private static func makeRequest(options: CLIOptions, id: UUID = UUID()) throws -> InferenceRequest {
        return try InferenceRequest.freeze(id: id,
            model: ModelReference(directory: URL(fileURLWithPath: options.model), revision: options.revision),
            input: .declared(try options.invocation()))
    }
}
