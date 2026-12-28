import DInference
import Foundation

/// Reviewed, descriptive projections of adapters already present in the source tree.
/// This catalog neither discovers installations nor validates or submits inference requests.
public enum ModelNodeCatalog {
    public static let entries: [ModelNodeDescriptor] = DeclaredModel.supplied.filter { $0.id == ModelCatalog.flux2ID }.map(imageDetails) + TextModelProfiles.legacySpecifications.compactMap { spec -> ModelNodeDescriptor? in
        guard let validation = spec.validationKey,
              let model = DeclaredModel.supplied.first(where: { $0.id == spec.catalogID }),
              model.revision == spec.profile.revision, model.repository == spec.profile.repository else { return nil }
        return textDetails(model, id: spec.profile.id, availability: .workbench, validation: validation)
    } + [
        stableAudio(profile: "sm-music", title: "Stable Audio 3 · Small Music",
                    maximumDuration: 120, availability: .workbench,
                    validation: "modelNode.owned.c006"),
        stableAudio(profile: "sm-sfx", title: "Stable Audio 3 · Small SFX",
                    maximumDuration: 120, availability: .evaluation,
                    validation: "modelNode.owned.c007"),
        stableAudio(profile: "medium", title: "Stable Audio 3 · Medium",
                    maximumDuration: 380, availability: .backend,
                    validation: "modelNode.owned.c009"),
    ] + declaredDetails + [singing] + declaredVideoDetails + externalVideoEntries + ReleaseModelDescriptors.entries

    private static let declaredDetails = DeclaredModel.supplied.compactMap { model -> ModelNodeDescriptor? in
        guard let profile = (try? FrozenModelCatalog.entries())?.first(where: { $0.id == model.id })?.workflowProfileID else { return nil }
        if profile == WorkflowMusicOperations.pitch.definition.id { return pitchDetails(model) }
        return profile == WorkflowMusicOperations.musicID ? musicDetails(model) : nil
    }

    public static func declaredFamily(for id: String, operationID: String? = nil) -> String? {
        if let exact = DeclaredModel.supplied.first(where: { $0.id == id }) { return exact.display.family }
        guard let operationID, let entries = try? FrozenModelCatalog.entries() else { return nil }
        let ids = Set(entries.filter { $0.workflowProfileID == operationID }.map(\.id))
        let groups = Set(DeclaredModel.supplied.filter { ids.contains($0.id) }.map(\.display.family))
        return groups.count == 1 ? groups.first : nil
    }

    private static func textDetails(_ model: EngineDeclaration, id: String,
                             availability: ModelNodeAvailability, validation: String) -> ModelNodeDescriptor {
        ModelNodeDescriptor(
            id: id,
            modality: .text,
            title: model.display.name,
            summary: "modelNode.owned.c010",
            modelIdentity: model.repository,
            revision: model.revision,
            engine: model.display.engineLabel ?? model.engine.id,
            device: "modelNode.owned.c011",
            precision: "modelNode.owned.c012",
            availability: availability,
            deploymentNote: validation,
            operations: [
                ModelNodeOperation(
                    id: "text.generate/1",
                    title: "modelNode.owned.c013",
                    summary: "modelNode.owned.c014",
                    inputs: [
                        ModelNodePort(id: "prompt", title: "modelNode.owned.c015", dataType: "String / UTF-8",
                                      requirement: .required,
                                      detail: "modelNode.owned.c016")
                    ],
                    outputs: [
                        ModelNodePort(id: "textDelta", title: "modelNode.owned.c017", dataType: "String stream",
                                      requirement: .required,
                                      detail: "modelNode.owned.c018")
                    ],
                    parameters: textParameters
                )
            ],
            notes: [
                "modelNode.owned.c019",
                "modelNode.owned.c020",
                "modelNode.owned.c021",
                "modelNode.owned.c022",
                "modelNode.owned.c023",
                "modelNode.owned.c024"
            ],
            evidencePaths: [
                "Packages/UI/Sources/DWorkbench/Models/TextModelProfiles.swift",
                "Packages/UI/Sources/DWorkbench/Text/TextGenerationSettings.swift",
                "Packages/UI/Sources/DWorkbench/Text/TextDraftSession.swift",
                "Packages/UI/Sources/DWorkbench/Text/TextSourcesContext.swift",
                "Sources/DInference/TextExecutionCapability.swift",
                "Engines/\(model.engine.id)/Sources/TextEngine.swift",
                "Models/\(model.id)/model.json",
                "docs/MODEL_SUPPORT_AND_RELEASE.zh-CN.md"
            ]
        )
    }

    private static let textParameters: [ModelNodeParameter] = [
        ModelNodeParameter(id: "maximumPromptTokens", title: "modelNode.owned.c025", defaultValue: String(WorkflowLanguageOperations.tokenDefaults(visual: false).input),
                           acceptedValues: "modelNode.owned.c026",
                           detail: "modelNode.owned.c027", isAdjustable: true),
        ModelNodeParameter(id: "maximumOutputTokens", title: "modelNode.owned.c028", defaultValue: String(WorkflowLanguageOperations.tokenDefaults(visual: false).output),
                           acceptedValues: "modelNode.owned.c029",
                           detail: "modelNode.owned.c030", isAdjustable: true),
        ModelNodeParameter(id: "temperature", title: "modelNode.owned.c031", defaultValue: "0.7",
                           acceptedValues: "modelNode.owned.c032",
                           detail: "modelNode.owned.c033", isAdjustable: true),
        ModelNodeParameter(id: "topP", title: "Top-p", defaultValue: "0.95",
                           acceptedValues: "modelNode.owned.c034",
                           detail: "modelNode.owned.c035", isAdjustable: true)
    ]

    private static func imageDetails(_ model: EngineDeclaration) -> ModelNodeDescriptor {
        ModelNodeDescriptor(
        id: model.id,
        modality: .image,
        title: model.display.name,
        summary: "modelNode.owned.c036",
        modelIdentity: model.repository,
        revision: model.revision,
        engine: model.display.engineLabel ?? model.engine.id,
        device: "modelNode.owned.c037",
        precision: model.display.precisionKey ?? model.display.precision,
        availability: .workbench,
        deploymentNote: "modelNode.owned.c039",
        operations: [
            fluxOperation(id: "verified512/1", title: "modelNode.owned.c040", reference: false,
                          geometryDefault: "512", geometryAccepted: "modelNode.owned.c041", adjustableGeometry: false),
            fluxOperation(id: "scalableKlein4B/1", title: "modelNode.owned.c042", reference: false,
                          geometryDefault: "512", geometryAccepted: "modelNode.owned.c043", adjustableGeometry: true),
            fluxOperation(id: "referenceKlein4B/1", title: "modelNode.owned.c044", reference: true,
                          geometryDefault: "512", geometryAccepted: "modelNode.owned.c043", adjustableGeometry: true)
        ],
        notes: [
            "modelNode.owned.c045",
            "modelNode.owned.c046",
            "modelNode.owned.c047",
            "modelNode.owned.c048",
            "modelNode.owned.c049",
            "modelNode.owned.c050"
        ],
        evidencePaths: [
            "Packages/UI/Sources/DWorkbench/Models/ModelLibraryTypes.swift",
            "Backends/MLX/Sources/DMLXBackend/ImageExecutionProfile.swift",
            "Models/\(model.id)/model.json",
            "Backends/MLX/Sources/DMLXBackend/ImageArtifactStore.swift",
            "Sources/DInference/ImageExecutionCapability.swift",
            "Sources/DInference/ImageReference.swift",
            "Packages/UI/Sources/DMedia/ImageReferencePixels.swift",
            "docs/MODEL_SUPPORT_AND_RELEASE.zh-CN.md"
        ]
        )
    }

    private static func fluxOperation(id: String, title: String, reference: Bool,
                                      geometryDefault: String, geometryAccepted: String,
                                      adjustableGeometry: Bool) -> ModelNodeOperation {
        var inputs = [
            ModelNodePort(id: "prompt", title: "modelNode.owned.c015", dataType: "String / UTF-8",
                          requirement: .required,
                          detail: "modelNode.owned.c051")
        ]
        if reference {
            inputs.append(ModelNodePort(id: "referenceImage", title: "modelNode.owned.c052", dataType: "frozen ImageReference · rgb8-srgb-v1 pixels + SHA-256",
                                        requirement: .required,
                                        detail: "modelNode.owned.c053"))
        }
        return ModelNodeOperation(
            id: id,
            title: title,
            summary: reference ? "modelNode.owned.c054" : "modelNode.owned.c055",
            inputs: inputs,
            outputs: [
                ModelNodePort(id: "png", title: "modelNode.owned.c056", dataType: "PNG · 8-bit DeviceRGB",
                              requirement: .required,
                              detail: "modelNode.owned.c057")
            ],
            parameters: [
                ModelNodeParameter(id: "width", title: "modelNode.owned.c058", defaultValue: geometryDefault,
                                   acceptedValues: geometryAccepted,
                                   detail: "modelNode.owned.c059", isAdjustable: adjustableGeometry),
                ModelNodeParameter(id: "height", title: "modelNode.owned.c060", defaultValue: geometryDefault,
                                   acceptedValues: geometryAccepted,
                                   detail: "modelNode.owned.c061", isAdjustable: adjustableGeometry),
                ModelNodeParameter(id: "steps", title: "modelNode.owned.c062", defaultValue: "4", acceptedValues: "modelNode.owned.c063",
                                   detail: "modelNode.owned.c064", isAdjustable: false),
                ModelNodeParameter(id: "guidance", title: "Guidance", defaultValue: "1", acceptedValues: "modelNode.owned.c065",
                                   detail: "modelNode.owned.c066", isAdjustable: false),
                ModelNodeParameter(id: "conditioningLength", title: "modelNode.owned.c067", defaultValue: "512", acceptedValues: "modelNode.owned.c068",
                                   detail: "modelNode.owned.c069", isAdjustable: false),
                ModelNodeParameter(id: "seed", title: "Seed", defaultValue: "modelNode.owned.c070",
                                   acceptedValues: "UInt64：0…18446744073709551615",
                                   detail: "modelNode.owned.c071", isAdjustable: true)
            ]
        )
    }

    private static func stableAudio(profile: String, title: String, maximumDuration: Int,
                                    availability: ModelNodeAvailability, validation: String) -> ModelNodeDescriptor {
        ModelNodeDescriptor(
            id: profile,
            modality: .audio,
            title: title,
            summary: "modelNode.audio.summary",
            modelIdentity: "stabilityai/stable-audio-3-optimized / \(profile)",
            revision: "da6edc54ddba10bfd79a077102ded687f80e882b",
            engine: "mlx.audio.sa3 · Python MLX · DiT + T5 Gemma + codec",
            device: "modelNode.owned.c072",
            precision: "modelNode.owned.c073",
            availability: availability,
            deploymentNote: validation,
            operations: stableAudioOperations(maximumDuration: maximumDuration),
            notes: [
                "modelNode.owned.c074",
                "modelNode.owned.c075",
                "modelNode.owned.c076",
                "modelNode.owned.c077",
                "modelNode.owned.c078"
            ],
            evidencePaths: [
                "Backends/Audio/Models/\(profile).json",
                "Backends/MLX/Sources/DMLXBackend/AudioExecutionCapabilities.swift",
                "Backends/MLX/Sources/DMLXBackend/AudioBackendConfiguration.swift",
                "Sources/DInference/AudioRequest.swift"
            ], localizationArguments: ["profile": profile]
        )
    }

    private static func stableAudioOperations(maximumDuration: Int) -> [ModelNodeOperation] {
        [
            stableAudioOperation(id: "audio.sa3.diffusion.generate", title: "modelNode.owned.c079", reference: false,
                                 inpaint: false, maximumDuration: maximumDuration),
            stableAudioOperation(id: "audio.sa3.diffusion.variation", title: "modelNode.owned.c080", reference: true,
                                 inpaint: false, maximumDuration: maximumDuration),
            stableAudioOperation(id: "audio.sa3.diffusion.inpaint", title: "modelNode.owned.c081", reference: true,
                                 inpaint: true, maximumDuration: maximumDuration)
        ]
    }

    private static func stableAudioOperation(id: String, title: String, reference: Bool,
                                             inpaint: Bool, maximumDuration: Int) -> ModelNodeOperation {
        var inputs = [
            ModelNodePort(id: "prompt", title: "modelNode.owned.c082", dataType: "String / UTF-8",
                          requirement: .required,
                          detail: "modelNode.owned.c083")
        ]
        if reference {
            inputs.append(ModelNodePort(id: "referenceAudio", title: "modelNode.owned.c084", dataType: "44.1 kHz stereo WAV",
                                        requirement: .required,
                                        detail: "modelNode.owned.c085"))
        }
        if inpaint {
            inputs.append(ModelNodePort(id: "editRegion", title: "modelNode.owned.c086", dataType: "modelNode.owned.c087",
                                        requirement: .required,
                                        detail: "modelNode.owned.c088"))
        }
        let strengthFixed = !reference
        return ModelNodeOperation(
            id: id,
            title: title,
            summary: inpaint ? "modelNode.owned.c089" : (reference ? "modelNode.owned.c090" : "modelNode.owned.c091"),
            inputs: inputs,
            outputs: [
                ModelNodePort(id: "audio", title: "modelNode.owned.c092", dataType: "44.1 kHz stereo Float32 WAV",
                              requirement: .required, detail: "modelNode.owned.c093")
            ],
            parameters: [
                ModelNodeParameter(id: "duration", title: "modelNode.owned.c094", defaultValue: "modelNode.owned.c095",
                                   acceptedValues: "modelNode.audio.durationLimit",
                                   detail: reference ? "modelNode.owned.c096" : "modelNode.owned.c097", isAdjustable: true, localizationArguments: ["seconds": String(maximumDuration)]),
                ModelNodeParameter(id: "seed", title: "Seed", defaultValue: "42", acceptedValues: "0…4294967294",
                                   detail: "modelNode.owned.c098", isAdjustable: true),
                ModelNodeParameter(id: "steps", title: "modelNode.owned.c062", defaultValue: "8", acceptedValues: "1…100",
                                   detail: "modelNode.owned.c099", isAdjustable: true),
                ModelNodeParameter(id: "guidance", title: "Guidance", defaultValue: "1", acceptedValues: "1…15",
                                   detail: "modelNode.owned.c100", isAdjustable: true),
                ModelNodeParameter(id: "strength", title: "Strength",
                                   defaultValue: strengthFixed ? "1" : "modelNode.owned.c101",
                                   acceptedValues: strengthFixed ? "modelNode.owned.c102" : "0.01…1",
                                   detail: strengthFixed ? "modelNode.owned.c103" : "modelNode.owned.c104",
                                   isAdjustable: !strengthFixed)
            ]
        )
    }

    private static func musicDetails(_ model: EngineDeclaration) -> ModelNodeDescriptor {
        ModelNodeDescriptor(
            id: model.id,
            modality: .audio,
            title: model.display.name,
            summary: "modelNode.owned.c105",
            modelIdentity: model.display.engineLabel ?? model.repository,
            revision: model.revision,
            engine: "modelNode.owned.c106",
            device: "modelNode.owned.c107",
            precision: "modelNode.owned.c108",
            availability: .workbench,
            deploymentNote: "modelNode.owned.c109",
            operations: [
                ModelNodeOperation(
                    id: "audio.mrt2.note-conditioned",
                    title: "modelNode.owned.c110",
                    summary: "modelNode.owned.c111",
                    inputs: [
                        ModelNodePort(id: "prompt", title: "modelNode.owned.c112", dataType: "String / UTF-8",
                                      requirement: .required,
                                      detail: "modelNode.owned.c113"),
                        ModelNodePort(id: "noteSequence", title: "modelNode.owned.c114", dataType: "AudioNoteSequence · 25 Hz",
                                      requirement: .required,
                                      detail: "modelNode.owned.c115")
                    ],
                    outputs: [
                        ModelNodePort(id: "audio", title: "modelNode.owned.c116", dataType: "48 kHz stereo Float32 WAV",
                                      requirement: .required, detail: "modelNode.owned.c093")
                    ],
                    parameters: [
                        ModelNodeParameter(id: "durationFrames", title: "modelNode.owned.c117", defaultValue: "modelNode.owned.c118",
                                           acceptedValues: "modelNode.owned.c119",
                                           detail: "modelNode.owned.c120", isAdjustable: true),
                        ModelNodeParameter(id: "seed", title: "Seed", defaultValue: "42", acceptedValues: "0…4294967295",
                                           detail: "modelNode.owned.c121", isAdjustable: true),
                        ModelNodeParameter(id: "notes", title: "modelNode.owned.c122", defaultValue: "modelNode.owned.c123",
                                           acceptedValues: "modelNode.owned.c124",
                                           detail: "modelNode.owned.c125", isAdjustable: true),
                        ModelNodeParameter(id: "warmupSteps", title: "Warmup", defaultValue: "5", acceptedValues: "modelNode.owned.c126",
                                           detail: "modelNode.owned.c127", isAdjustable: false),
                        ModelNodeParameter(id: "temperature", title: "modelNode.owned.c031", defaultValue: "1.3", acceptedValues: "modelNode.owned.c128",
                                           detail: "modelNode.owned.c127", isAdjustable: false),
                        ModelNodeParameter(id: "topK", title: "Top-k", defaultValue: "40", acceptedValues: "modelNode.owned.c129",
                                           detail: "modelNode.owned.c127", isAdjustable: false),
                        ModelNodeParameter(id: "cfg", title: "CFG", defaultValue: "MusicCoCa 3 / notes 1 / drums 1",
                                           acceptedValues: "modelNode.owned.c130",
                                           detail: "modelNode.owned.c131", isAdjustable: false)
                    ]
                )
            ],
            notes: [
                "modelNode.owned.c132",
                "modelNode.owned.c133",
                "modelNode.owned.c134"
            ],
            evidencePaths: [
                "Models/\(model.id)/model.json",
                "Engines/\(model.engine.id)/engine.json",
                "Packages/UI/Sources/DWorkbench/Audio/MusicCreationDraft.swift"
            ])
    }

    private static func pitchDetails(_ model: EngineDeclaration) -> ModelNodeDescriptor {
        ModelNodeDescriptor(
            id: model.id,
            modality: .audio,
            title: "modelNode.owned.c135",
            summary: "modelNode.owned.c136",
            modelIdentity: "\(model.display.engineLabel ?? model.repository) · sha256 \(model.executionRevision)",
            revision: model.executionRevision,
            engine: "\(model.engine.id) · ONNX Runtime CPUExecutionProvider",
            device: "CPU",
            precision: "modelNode.owned.c137",
            availability: .workbench,
            deploymentNote: "modelNode.owned.c138",
            operations: [
                ModelNodeOperation(
                    id: "audio.pitch.analyze",
                    title: "modelNode.owned.c139",
                    summary: "modelNode.owned.c140",
                    inputs: [
                        ModelNodePort(id: "sourceSelection", title: "modelNode.owned.c141", dataType: "validated asset + frame range",
                                      requirement: .required,
                                      detail: "modelNode.owned.c142")
                    ],
                    outputs: [
                        ModelNodePort(id: "analysis", title: "modelNode.owned.c143", dataType: "application/vnd.d.pitch-analysis+json",
                                      requirement: .required,
                                      detail: "modelNode.owned.c144"),
                        ModelNodePort(id: "interpretation", title: "modelNode.owned.c145", dataType: "PitchInterpretation",
                                      requirement: .optional,
                                      detail: "modelNode.owned.c146")
                    ],
                    parameters: [
                        ModelNodeParameter(id: "frequencyRange", title: "modelNode.owned.c147", defaultValue: "46.875…2093.75 Hz",
                                           acceptedValues: "modelNode.owned.c148",
                                           detail: "modelNode.owned.c149", isAdjustable: false),
                        ModelNodeParameter(id: "confidenceThreshold", title: "modelNode.owned.c150", defaultValue: "> 0.9",
                                           acceptedValues: "modelNode.owned.c151",
                                           detail: "modelNode.owned.c152", isAdjustable: false),
                        ModelNodeParameter(id: "hop", title: "Hop", defaultValue: "256 samples @ 16 kHz",
                                           acceptedValues: "modelNode.owned.c153",
                                           detail: "modelNode.owned.c154", isAdjustable: false)
                    ]
                )
            ],
            notes: [
                "modelNode.owned.c155",
                "modelNode.owned.c156",
                "modelNode.owned.c157",
                "modelNode.owned.c158"
            ],
            evidencePaths: [
                "Sources/DInference/PitchAnalysis.swift",
                "Engines/\(model.engine.id)/Sources/PitchAnalysisBackend.swift",
                "Engines/\(model.engine.id)/Sources/PitchAnalysisProviderProtocol.swift"
            ]
        )
    }

    private static let singing = ModelNodeDescriptor(
        id: "audio.singing.qixuan",
        modality: .audio,
        title: "modelNode.owned.c159",
        summary: "modelNode.owned.c160",
        modelIdentity: "Qixuan 绮萱 2.7.0 DiffSinger/OpenUtau ONNX + nvidia/bigvgan_v2_44khz_128band_512x",
        revision: "BigVGAN 95a9d1dcb12906c03edd938d77b9333d6ded7dfb · Qixuan 2.7.0 fixture-bound",
        engine: "audio.singing.qixuan · Qixuan ONNX acoustic + BigVGAN vocoder",
        device: "modelNode.owned.c162",
        precision: "modelNode.owned.c163",
        availability: .backend,
        deploymentNote: "modelNode.owned.c164",
        operations: [
            ModelNodeOperation(
                id: "audio.singing.qixuan",
                title: "modelNode.owned.c165",
                summary: "modelNode.owned.c166",
                inputs: [
                    ModelNodePort(id: "phrase", title: "modelNode.owned.c167", dataType: "SingingPhrase",
                                  requirement: .required,
                                  detail: "modelNode.owned.c168"),
                    ModelNodePort(id: "pronunciations", title: "modelNode.owned.c169", dataType: "SingingPronunciations",
                                  requirement: .required,
                                  detail: "modelNode.owned.c170"),
                    ModelNodePort(id: "vowelIndices", title: "modelNode.owned.c171", dataType: "[Int?]",
                                  requirement: .required,
                                  detail: "modelNode.owned.c172")
                ],
                outputs: [
                    ModelNodePort(id: "audio", title: "modelNode.owned.c173", dataType: "44.1 kHz mono Float32 WAV",
                                  requirement: .required, detail: "modelNode.owned.c174")
                ],
                parameters: [
                    ModelNodeParameter(id: "executionProfile", title: "modelNode.owned.c175",
                                       defaultValue: "modelNode.owned.c176",
                                       acceptedValues: "qixuan-2.7.0-bigvgan-44k-approx-v1 / qixuan-2.7.0-bigvgan-44k-approx-mps-fp32-v1",
                                       detail: "modelNode.owned.c177", isAdjustable: true),
                    ModelNodeParameter(id: "timebase", title: "modelNode.owned.c178", defaultValue: "1,000,000 ticks/s",
                                       acceptedValues: "modelNode.owned.c179",
                                       detail: "modelNode.owned.c180", isAdjustable: false),
                    ModelNodeParameter(id: "recipe", title: "modelNode.owned.c181",
                                       defaultValue: "hop 512 / head-tail 8 frames / depth 0.6",
                                       acceptedValues: "pitch 10 / variance 20 / acoustic 20 steps；context 500,000 ticks",
                                       detail: "modelNode.owned.c182", isAdjustable: false)
                ]
            )
        ],
        notes: [
            "modelNode.owned.c183",
            "modelNode.owned.c184",
            "modelNode.owned.c185",
            "modelNode.owned.c186",
            "modelNode.owned.c187",
            "modelNode.owned.c188"
        ],
        evidencePaths: [
            "Sources/DInference/SingingRequest.swift",
            "Backends/MLX/Sources/DMLXBackend/SingingBackendConfiguration.swift",
            "Backends/MLX/Sources/DMLXBackend/SingingProviderProtocol.swift",
            "Backends/MLX/Sources/DMLXBackend/SingingBackend.swift",
            "Backends/Audio/Fixtures/Singing/qixuan-bigvgan-profile-v1.json",
            "Backends/Audio/Fixtures/Singing/qixuan-bigvgan-mps-fp32-profile-v1.json"
        ]
    )

    private static let declaredVideoDetails = DeclaredModel.supplied.compactMap { model -> ModelNodeDescriptor? in
        guard let frozen = (try? FrozenModelCatalog.entries())?.first(where: { $0.id == model.id }),
              frozen.workflowProfileID == WorkflowLanguageOperations.video.definition.id,
              case .string(let profile)? = model.engine.config["profile"] else { return nil }
        return ModelNodeDescriptor(
            id: profile,
            modality: .video,
            title: model.display.engineLabel ?? model.display.name,
            summary: "modelNode.owned.c189",
            modelIdentity: model.repository,
            revision: model.revision,
            engine: "\(model.engine.id) · Python MLX · software H.264 encode",
            device: "modelNode.owned.c190",
            precision: "modelNode.owned.c191",
            availability: .workbench,
            deploymentNote: "modelNode.owned.c192",
            operations: [
                ModelNodeOperation(
                    id: "video.generate/1",
                    title: "modelNode.owned.c193",
                    summary: "modelNode.owned.c194",
                    inputs: [
                        ModelNodePort(id: "positivePrompt", title: "modelNode.owned.c195", dataType: "String",
                                      requirement: .required,
                                      detail: "modelNode.owned.c196"),
                        ModelNodePort(id: "negativePrompt", title: "modelNode.owned.c197", dataType: "String",
                                      requirement: .optional,
                                      detail: "modelNode.owned.c198")
                    ],
                    outputs: [
                        ModelNodePort(id: "video", title: "modelNode.owned.c199", dataType: "H.264 MP4 · Rec.709",
                                      requirement: .required,
                                      detail: "modelNode.owned.c200")
                    ],
                    parameters: [
                        ModelNodeParameter(id: "geometry", title: "modelNode.owned.c201", defaultValue: "832 × 480",
                                           acceptedValues: "modelNode.owned.c202",
                                           detail: "modelNode.owned.c203", isAdjustable: true),
                        ModelNodeParameter(id: "frames", title: "modelNode.owned.c204", defaultValue: "17",
                                           acceptedValues: "modelNode.owned.c205",
                                           detail: "modelNode.owned.c206", isAdjustable: true),
                        ModelNodeParameter(id: "frameRate", title: "modelNode.owned.c207", defaultValue: "16/1 fps",
                                           acceptedValues: "modelNode.owned.c208",
                                           detail: "modelNode.owned.c209", isAdjustable: true),
                        ModelNodeParameter(id: "steps", title: "modelNode.owned.c062", defaultValue: "50", acceptedValues: "1…1000",
                                           detail: "modelNode.owned.c099", isAdjustable: true),
                        ModelNodeParameter(id: "guidance", title: "Guidance", defaultValue: "6", acceptedValues: "modelNode.owned.c210",
                                           detail: "modelNode.owned.c211", isAdjustable: true),
                        ModelNodeParameter(id: "shift", title: "Shift", defaultValue: "8", acceptedValues: "modelNode.owned.c210",
                                           detail: "modelNode.owned.c212", isAdjustable: true),
                        ModelNodeParameter(id: "seed", title: "Seed", defaultValue: "42", acceptedValues: "0…4294967295",
                                           detail: "modelNode.owned.c213", isAdjustable: true)
                    ]
                )
            ],
            notes: [
                "modelNode.owned.c214",
                "modelNode.owned.c215",
                "modelNode.owned.c216",
                "modelNode.owned.c217"
            ],
            evidencePaths: [
                "Models/\(model.id)/model.json",
                "Engines/\(model.engine.id)/Sources/VideoBackendConfiguration.swift",
                "Sources/DInference/VideoRequest.swift",
                "Sources/DInference/VideoExecutionCapability.swift"
            ]
        )
    }
}
