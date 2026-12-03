import AVKit
import AppKit
import SwiftData
import SwiftUI
import UniformTypeIdentifiers
import SocialForgeKit

/// AI Studio state: the prompt, options, the running batch, and results.
@Observable
final class AIStudioModel {
    /// What AI Studio makes: a background image, a video clip, or a music track.
    enum Mode: String, CaseIterable, Identifiable {
        case image = "Image", video = "Video", music = "Music", recipes = "Recipes", chains = "Chains"
        var id: String { rawValue }
        var output: ComfyOutputKind { switch self { case .image, .recipes, .chains: .image; case .video: .video; case .music: .audio } }
        var symbol: String { switch self { case .image: "photo"; case .video: "film"; case .music: "music.note"; case .recipes: "square.stack.3d.up"; case .chains: "link" } }
    }

    var mode: Mode = .image
    var prompt = "Warm minimal product backdrop, linen tablecloth on oak, soft window light from the left, winter morning, negative space in the top third for a headline."
    var videoPrompt = "Slow push-in on a ceramic mug on a sunlit oak table, steam rising, soft morning light, shallow depth of field."
    var musicStyle = "English, female vocal, indie pop, acoustic guitar, warm, 100 BPM"
    var lyrics = "[Verse 1]\nMorning light on a wooden table\nSteam is rising, slow and gentle\n\n[Chorus]\nHold it close, the day is new\nWarm hands, a cup for you"
    var videoAspect = "9:16"
    var videoSeconds: Double = 4
    /// A song's maximum length: the music recipes stop there, so it is generous (a short cap cuts a song off).
    var musicSeconds: Double = 120
    /// The recipe model chosen for each mode (nil = the first one the server can run).
    var engineIDs: [Mode: String] = [:]
    /// An imported workflow chosen instead of a recipe model, per mode.
    var workflowIDs: [Mode: UUID] = [:]
    /// Image: the built-in checkpoint graph chosen instead of a recipe model.
    var useCheckpointGraph = false
    var aspect = "2:3"
    var batch = 4
    var seed = Int.random(in: 1...99_999)
    var useBrandStyle = true
    /// Let the image model draw words (signs, labels, a slogan). Off: SocialForge asks for no text and adds type in Studio.
    var allowText = false
    var checkpoints: [String] = []
    var checkpoint: String?
    /// The image workflow (nil = the built-in text to image).
    var workflowID: UUID? {
        get { workflowIDs[.image] }
        set { workflowIDs[.image] = newValue }
    }
    var running: Task<Void, Never>?
    var progress: (done: Int, total: Int, step: Int, steps: Int)?
    var resultIDs: [UUID] = []
    var selectedResult: UUID?
    /// The result open in the large preview (double-click, or ⌘Y).
    var previewResult: UUID?
    var confirmClearHistory = false
    var lastError: String?
    var lastJobID: UUID?
    /// Set by Creative Studio: offer "Use in Studio" prominently.
    var sendToStudio = false
    var referenceAssetID: UUID?
    /// The command panel's starting text (from the automation bar).
    var pendingCommand = ""
    var verified: [AIProviderID: String] = [:]
    var workflowCheckReport: String?
    /// AI Studio › Recipes: comfy-recipes graphs with explicit inputs.
    let recipes = RecipeRunner()
    /// AI Studio › Chains: recipes run in order, each using what an earlier step made.
    let chains = ChainRunner()

    func resetForWorkspaceSwitch() {
        running?.cancel()
        running = nil
        progress = nil
        resultIDs = []
        selectedResult = nil
        lastJobID = nil
        referenceAssetID = nil
        sendToStudio = false
        workflowCheckReport = nil
    }

    static let aspects: [(String, Int, Int)] = [("2:3", 832, 1248), ("1:1", 1024, 1024), ("4:5", 896, 1120), ("16:9", 1344, 768), ("9:16", 768, 1344)]

    var size: (Int, Int) {
        if mode == .video {
            let a = Self.videoAspects.first { $0.0 == videoAspect } ?? Self.videoAspects[0]
            return (a.1, a.2)
        }
        let a = Self.aspects.first { $0.0 == aspect } ?? Self.aspects[0]
        return (a.1, a.2)
    }

    /// Video sizes in multiples of 32 that LTX, Wan, and Hunyuan accept; Studio scales them to 1080 wide on export.
    static let videoAspects: [(String, Int, Int)] = [("9:16", 704, 1216), ("1:1", 768, 768), ("4:5", 768, 960), ("16:9", 1216, 704)]

    /// How the current mode makes its result on ComfyUI.
    enum Route {
        /// A recipe model: the recipe follows from what is attached.
        case recipe(ComfyEngine, ComfyRecipe)
        /// An imported workflow, or the built-in checkpoint graph.
        case workflow
        /// The engine cannot use what is attached (for example a transparent PNG from a reference image).
        case unavailable(String)
    }

    /// The attached reference image (Image, Video) or source song (Music).
    @MainActor
    func attachment(model: AppModel) -> (image: MediaAsset?, audio: MediaAsset?) {
        guard let a = referenceAssetID.flatMap({ model.asset($0) }) else { return (nil, nil) }
        switch mode {
        case .image, .video: return (a.kind == "image" ? a : nil, nil)
        case .music: return (nil, a.kind == "audio" ? a : nil)
        case .recipes, .chains: return (nil, nil)
        }
    }

    @MainActor
    func route(model: AppModel) -> Route {
        if workflowIDs[mode] != nil || (mode == .image && useCheckpointGraph) { return .workflow }
        let runner = recipes
        runner.loadIfNeeded()
        guard let engine = ComfyEngines.pick(engineIDs[mode], kind: mode.output, catalog: runner.catalog, abilities: runner.abilities) else {
            return .workflow
        }
        let att = attachment(model: model)
        guard let name = engine.recipeName(image: att.image != nil, audio: att.audio != nil) else {
            return .unavailable(att.audio != nil ? "\(engine.title) cannot cover a song. Choose YuE2, or remove the source song."
                                : "\(engine.title) cannot use a reference image. Choose another model, or remove the reference.")
        }
        guard let recipe = runner.catalog.recipe(name) else { return .unavailable("The \(name) recipe is missing. Reload recipes in Settings › ComfyUI.") }
        return .recipe(engine, recipe)
    }

    /// The model chosen in the current mode's menu.
    @MainActor
    func chooseEngine(_ id: String) {
        engineIDs[mode] = id
        workflowIDs[mode] = nil
        if mode == .image { useCheckpointGraph = false }
        workflowCheckReport = nil
    }

    /// The prompt as the model gets it: the brand style and, for new pictures, the no-text line added.
    /// An edit instruction ("make the mug blue") is sent as written.
    @MainActor
    func finalPrompt(model: AppModel, isEdit: Bool = false) -> String {
        var p = currentPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard mode.output != .audio, !isEdit else { return p }
        if useBrandStyle, let style = model.brandKit?.imageStyle, !style.isEmpty { p += ". Style: \(style)" }
        if mode.output == .image && !(mode == .image && allowText) { p += ". No text, no letters, no logos, no watermark." }
        return p
    }

    /// The recipe values the current tab's controls set, one entry per run of the batch.
    @MainActor
    func recipeSteps(_ recipe: ComfyRecipe, model: AppModel) -> [(label: String?, values: [String: String])] {
        let isEdit = mode == .image && attachment(model: model).image != nil
        let text = finalPrompt(model: model, isEdit: isEdit)
        let (w, h) = size
        let count = mode == .image ? batch : 1
        return (0..<count).map { i in
            (nil, ComfyEngines.values(for: recipe, text: text, lyrics: mode == .music ? lyrics : nil,
                                      width: mode == .music ? nil : w, height: mode == .music ? nil : h,
                                      seconds: mode == .video ? videoSeconds : mode == .music ? musicSeconds : nil, seed: seed + i))
        }
    }

    /// Carries this tab's settings into AI Studio › Recipes, for LoRAs, steps, and every other input.
    @MainActor
    func openInRecipes(model: AppModel) {
        guard case .recipe(_, let recipe) = route(model: model), var values = recipeSteps(recipe, model: model).first?.values else { return }
        let att = attachment(model: model)
        values["seed"] = nil
        recipes.select(recipe.name)
        recipes.values[recipe.name] = values
        recipes.imageIDs = att.image.map { [$0.uuid] } ?? []
        recipes.audioID = att.audio?.uuid
        recipes.runs = mode == .image ? batch : 1
        mode = .recipes
    }

    /// The text sent as the prompt in the current mode (the style line for music).
    var currentPrompt: String {
        get { switch mode { case .image, .recipes, .chains: prompt; case .video: videoPrompt; case .music: musicStyle } }
        set { switch mode { case .image, .recipes, .chains: prompt = newValue; case .video: videoPrompt = newValue; case .music: musicStyle = newValue } }
    }

    @MainActor
    func generate(model: AppModel) {
        if mode == .recipes { recipes.run(model: model, ai: self); return }
        if mode == .chains {
            if let c = recipes.chains.chain(chains.selectedID) ?? recipes.chains.all.first { chains.run(c, model: model, ai: self) }
            return
        }
        guard running == nil, let ws = model.workspaceID else { return }
        // Video and music come from ComfyUI; images from the chosen image provider.
        let provider = mode == .image ? model.imageProviderID : .comfyui
        if provider == .comfyui {
            switch route(model: model) {
            case .unavailable(let why):
                lastError = why
                return
            case .recipe(let engine, let recipe):
                runRecipe(engine: engine, recipe: recipe, model: model)
                return
            case .workflow:
                break
            }
        }
        let outputKind = mode.output
        let mode = self.mode
        let lyricsText = lyrics, videoSeconds = videoSeconds, musicSeconds = musicSeconds
        var finalPrompt = currentPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if outputKind != .audio, useBrandStyle, let style = model.brandKit?.imageStyle, !style.isEmpty { finalPrompt += ". Style: \(style)" }
        // Typography is a design operation: the model only makes the background.
        let allowText = mode == .image && self.allowText
        if outputKind == .image && !allowText { finalPrompt += ". No text, no letters, no logos, no watermark." }
        let job = AIJob(workspaceID: ws, provider: provider == .comfyui ? "ComfyUI" : provider.displayName, kind: outputKind.rawValue, prompt: currentPrompt)
        job.seed = seed
        job.serverURL = provider == .comfyui ? model.comfyURLString : (model.aiConfigs[provider]?.baseURL ?? "")
        job.modelName = provider == .comfyui ? (checkpoint ?? "") : (model.aiConfigs[provider]?.imageModel ?? "")
        model.context.insert(job)
        try? model.context.save()
        lastJobID = job.uuid
        lastError = nil
        resultIDs = []
        let count = mode == .image ? batch : 1, (w, h) = size, baseSeed = seed
        let refAsset = referenceAssetID.flatMap { model.asset($0) }
        progress = (0, count, 0, 0)
        running = Task { @MainActor in
            defer { running = nil; progress = nil; seed = Int.random(in: 1...99_999) }
            do {
                var made = 0
                if provider == .comfyui {
                    guard let client = model.comfyClient else { throw AIError.notConfigured("Set the ComfyUI address in Connections or Settings > ComfyUI.") }
                    let workflow = try comfyWorkflow(model: model, mode: mode)
                    job.workflowName = workflow.name
                    // Upload reference image once if the workflow has a LoadImage input.
                    var uploadedInputName: String?
                    if let refAsset, workflow.mapping.inputImage != nil,
                       let data = try? Data(contentsOf: refAsset.storedURL) {
                        uploadedInputName = try await client.uploadImage(data, filename: refAsset.filename)
                    }
                    // Only override checkpoint on the built-in Text-to-Image workflow (never silently overwrite custom workflows).
                    let overrideCheckpoint = (mode == .image && workflowID == nil) ? checkpoint : nil
                    for i in 0..<count {
                        try Task.checkCancellation()
                        // nil keeps the workflow's own negative prompt (text workflows tune theirs).
                        let negative = outputKind == .audio || allowText ? nil : outputKind == .video ? "blurry, distorted, watermark, text"
                            : "text, letters, words, watermark, logo, blurry"
                        let graph = workflow.applying(prompt: finalPrompt, negative: negative, seed: baseSeed + i,
                                                      width: outputKind == .audio ? nil : w, height: outputKind == .audio ? nil : h,
                                                      batch: 1, checkpoint: overrideCheckpoint,
                                                      length: mode == .video ? workflow.frames(forSeconds: videoSeconds) : nil,
                                                      seconds: mode == .music ? musicSeconds : nil,
                                                      lyrics: mode == .music ? lyricsText : nil,
                                                      inputImage: uploadedInputName)
                        let clientID = UUID().uuidString
                        let watcher = Task { @MainActor in
                            for await p in client.progress(clientID: clientID) {
                                progress = (i, count, p.value, p.max)
                                job.progress = (Double(i) + Double(p.value) / Double(max(1, p.max))) / Double(count)
                            }
                        }
                        defer { watcher.cancel() }
                        // Video and music take longer than a picture.
                        let jobUUID = job.uuid
                        let files = try await client.runFiles(
                            graph: graph,
                            clientID: clientID,
                            timeout: outputKind == .image ? .seconds(600) : .seconds(1800),
                            onSubmitted: { pid in
                                Task { @MainActor in
                                    if let j = (try? model.context.fetch(FetchDescriptor<AIJob>(predicate: #Predicate { $0.uuid == jobUUID })))?.first {
                                        j.remoteJobID = pid
                                        try? model.context.save()
                                    }
                                }
                            }
                        )
                        made += files.count
                        try await importOutputs(files.map { ($0.data, ($0.filename as NSString).pathExtension) }, kind: outputKind,
                                                model: model, job: job, seed: baseSeed + i)
                        progress = (i + 1, count, 0, 0)
                    }
                } else {
                    guard let config = model.aiConfigs[provider], let p = makeImageProvider(config, apiKey: model.aiKey(provider)) else {
                        throw AIError.notConfigured("\(provider.displayName) cannot make images with the current settings.")
                    }
                    let (images, usage) = try await p.generate(prompt: finalPrompt, width: w, height: h, count: count)
                    job.inputTokens = usage.inputTokens ?? 0
                    job.outputTokens = usage.outputTokens ?? 0
                    made = images.count
                    try await importOutputs(images.map { ($0, "png") }, kind: .image, model: model, job: job, seed: baseSeed)
                }
                job.status = "done"
                job.detail = "\(made) \(outputKind.noun)\(made == 1 ? "" : "s")"
                model.log("AI made \(made) \(outputKind.noun)\(made == 1 ? "" : "s") with \(job.provider)",
                          symbol: outputKind == .audio ? "music.note" : outputKind == .video ? "film" : "sparkles")
            } catch is CancellationError {
                job.status = "canceled"
            } catch AIError.cancelled {
                job.status = "canceled"
            } catch {
                job.status = "failed"
                job.detail = error.localizedDescription
                lastError = error.localizedDescription
            }
            job.finishedAt = .now
            try? model.context.save()
        }
    }

    /// Runs the chosen recipe model with this tab's controls: a batch of images, one clip, or one song.
    @MainActor
    private func runRecipe(engine: ComfyEngine, recipe: ComfyRecipe, model: AppModel) {
        let att = attachment(model: model)
        let steps = recipeSteps(recipe, model: model)
        // Refuse a bad form (no lyrics, say) before anything is uploaded.
        do {
            _ = try recipe.build(values: steps[0].values, images: att.image.map { _ in ["probe"] } ?? [], audio: att.audio.map { _ in "probe" },
                                 catalog: recipes.catalog.loraFamilies)
        } catch {
            lastError = error.localizedDescription
            return
        }
        if let problem = recipes.abilities?.blocked[recipe.name] {
            lastError = "\(engine.title) is not ready on this ComfyUI. \(problem)"
            return
        }
        recipes.start(recipe, steps: steps, images: att.image.map { [$0] } ?? [], audio: att.audio, loras: [],
                      jobPrompt: currentPrompt, extraProvenance: ["engine": engine.id], model: model, ai: self)
        seed = Int.random(in: 1...99_999)
    }

    @MainActor
    func cancel() { running?.cancel() }

    /// Forgets this workspace's finished AI jobs. Their files stay in the library, and the batch on show stays.
    /// Jobs still running (here, or on ComfyUI waiting to be collected) are kept.
    @MainActor
    func clearHistory(model: AppModel) {
        guard let ws = model.workspaceID else { return }
        if resultIDs.isEmpty, let job = lastJobID { resultIDs = model.aiJobOutputs(job) }
        let jobs = (try? model.context.fetch(FetchDescriptor<AIJob>(predicate: #Predicate { $0.workspaceID == ws && $0.status != "running" }))) ?? []
        for j in jobs { model.context.delete(j) }
        if let id = lastJobID, jobs.contains(where: { $0.uuid == id }) { lastJobID = nil }
        try? model.context.save()
        model.log("Cleared \(jobs.count) AI job\(jobs.count == 1 ? "" : "s") from history", symbol: "clock.arrow.circlepath")
    }

    /// Deletes one result: gone from the batch, the library, and the history, with its file in the Trash.
    @MainActor
    func deleteResult(_ a: MediaAsset, model: AppModel) {
        let id = a.uuid
        if selectedResult == id { selectedResult = nil }
        if resultIDs.isEmpty, let job = lastJobID { resultIDs = model.aiJobOutputs(job) }
        resultIDs.removeAll { $0 == id }
        model.deleteMedia([a], trashFiles: true)
    }

    @MainActor
    private func importOutputs(_ files: [(data: Data, ext: String)], kind: ComfyOutputKind, model: AppModel, job: AIJob, seed: Int) async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "sf-ai-\(job.uuid.uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var urls: [URL] = []
        for (i, f) in files.enumerated() {
            // Keep the real file type (mp4, webm, flac, mp3…) so the library reads it as video or audio.
            let u = dir.appending(path: "ai-\(seed)-\(i).\(f.ext.isEmpty ? "png" : f.ext.lowercased())")
            try f.data.write(to: u)
            urls.append(u)
        }
        let added = await model.importMedia(urls)
        let provenance: [String: String] = [
            "provider": job.provider,
            "workflow": job.workflowName,
            "model": job.modelName,
            "seed": "\(seed)",
            "job_id": job.uuid.uuidString,
            "remote_job_id": job.remoteJobID,
        ]
        let provenanceData = (try? JSONEncoder().encode(provenance)) ?? Data()
        for a in added {
            a.collection = kind == .audio ? "AI music" : kind == .video ? "AI video" : "AI backgrounds"
            a.tags = ["ai", job.provider.lowercased()] + (kind == .image ? [] : [kind.rawValue])
            a.notes = "\(job.provider) · seed \(seed) · \(job.prompt)"
            a.provenanceJSON = provenanceData
        }
        job.outputAssetIDs += added.map(\.uuid)
        resultIDs += added.map(\.uuid)
        try? model.context.save()
    }

    @MainActor
    func checkCurrentWorkflow(model: AppModel) async {
        guard let client = model.comfyClient else {
            workflowCheckReport = "ComfyUI is not configured."
            return
        }
        switch route(model: model) {
        case .unavailable(let why):
            workflowCheckReport = why
            return
        case .recipe(let engine, let recipe):
            await recipes.checkAll(model: model, force: true)
            if recipes.abilities == nil {
                workflowCheckReport = "ComfyUI did not answer the check."
            } else if let problem = recipes.abilities?.blocked[recipe.name] {
                workflowCheckReport = "\(engine.title) (\(recipe.name)) is not ready: \(problem)"
            } else {
                workflowCheckReport = "\(engine.title) (\(recipe.name)) is ready on ComfyUI: every node and model is installed."
            }
            return
        case .workflow:
            break
        }
        do {
            let wf = try comfyWorkflow(model: model, mode: mode)
            let v = try await client.validateWorkflow(wf)
            if v.isValid && v.warnings.isEmpty {
                workflowCheckReport = "“\(wf.name)” is ready on ComfyUI (all nodes and models present)."
            } else {
                var parts: [String] = []
                if !v.missingNodes.isEmpty { parts.append("Missing nodes: \(v.missingNodes.joined(separator: ", "))") }
                if !v.missingModels.isEmpty { parts.append("Missing models: \(v.missingModels.joined(separator: ", "))") }
                parts += v.warnings
                workflowCheckReport = parts.joined(separator: " · ")
            }
        } catch {
            workflowCheckReport = error.localizedDescription
        }
    }

    @MainActor
    func comfyWorkflow(model: AppModel, mode: Mode? = nil) throws -> ComfyWorkflow {
        let mode = mode ?? self.mode
        let records = (try? model.context.fetch(FetchDescriptor<ComfyWorkflowRecord>(sortBy: [SortDescriptor(\.createdAt)]))) ?? []
        // The chosen workflow, else the first one that makes this kind (video and music have no built-in graph).
        let chosen = workflowIDs[mode].flatMap { id in records.first { $0.uuid == id } }
            ?? (mode == .image ? nil : records.first { (try? ComfyWorkflow.parse(name: $0.name, json: $0.json))?.outputKind == mode.output })
        if let rec = chosen {
            let wf = try ComfyWorkflow.parse(name: rec.name, json: rec.json)
            if !wf.unmappedRequired.isEmpty { throw AIError.badResponse("“\(rec.name)” has no prompt input SocialForge can fill.") }
            return wf
        }
        if mode != .image {
            throw AIError.notConfigured("Add a \(mode == .video ? "video" : "music") workflow first: Workflow › Add Starter Workflows, or import your own.")
        }
        guard let ckpt = checkpoint ?? checkpoints.first else {
            throw AIError.notConfigured("ComfyUI reported no checkpoints. Add a model to ComfyUI, or import your own workflow.")
        }
        return ComfyWorkflow.textToImage(checkpoint: ckpt)
    }

    @MainActor
    func loadCheckpoints(model: AppModel) async {
        guard let client = model.comfyClient else { return }
        if let list = try? await client.checkpoints() {
            checkpoints = list
            if checkpoint == nil { checkpoint = list.first }
        }
    }
}

extension AppModel {
    /// Keeps a record of every AI request: provider, tokens, and outcome. Never stores keys or full responses.
    func recordAI(kind: String, prompt: String, usage: AIUsage?, ok: Bool, detail: String = "", providerName: String? = nil) {
        guard let workspaceID else { return }
        let j = AIJob(workspaceID: workspaceID, provider: providerName ?? textProviderID.displayName, kind: kind, prompt: String(prompt.prefix(200)))
        j.status = ok ? "done" : "failed"
        j.detail = detail
        j.inputTokens = usage?.inputTokens ?? 0
        j.outputTokens = usage?.outputTokens ?? 0
        j.finishedAt = .now
        context.insert(j)
        try? context.save()
    }
}

// MARK: - Page

struct AIStudioView: View {
    @Environment(AppModel.self) private var model
    @Query(sort: \AIJob.createdAt, order: .reverse) private var allJobs: [AIJob]
    @Query(sort: \ComfyWorkflowRecord.createdAt) private var workflows: [ComfyWorkflowRecord]
    @State private var confirmDelete: MediaAsset?
    @State private var pickingAttachment = false

    private var ai: AIStudioModel { model.aiStudio }

    var body: some View {
        @Bindable var ai = model.aiStudio
        ScrollView {
            VStack(alignment: .leading, spacing: Space.xl) {
                if ai.mode == .recipes {
                    RecipeComposer()
                } else if ai.mode == .chains {
                    ChainComposer()
                } else {
                VStack(alignment: .leading, spacing: Space.md) {
                    HStack {
                        PillPicker(options: AIStudioModel.Mode.allCases, selection: $ai.mode) { $0.rawValue }
                            .fixedSize()
                        Spacer()
                    }
                    TextField(ai.mode == .image && ai.attachment(model: model).image != nil && model.imageProviderID == .comfyui
                              ? "Describe the change to the reference, like: make the mug matte black, keep everything else."
                              : ai.mode == .image ? (ai.allowText ? "Describe the image. Put words to draw in quotes, like a mug printed with \"GOOD MORNING\"."
                                                   : "Describe the background. Leave room for your headline; text is added later as real type.")
                              : ai.mode == .video ? "Describe the shot: subject, camera move, light. Text and logo go on top in Creative Studio."
                              : "Style: language, voice, genre, instruments, mood, tempo",
                              text: $ai.currentPrompt, axis: .vertical)
                        .textFieldStyle(.plain).font(.system(size: 16)).lineLimit(2...5)
                    if ai.mode == .music {
                        VStack(alignment: .leading, spacing: Space.xs) {
                            Text("Lyrics").font(DS.small).foregroundStyle(DS.text2)
                            TextEditor(text: $ai.lyrics).font(DS.mono).frame(minHeight: 96, maxHeight: 180)
                                .scrollContentBackground(.hidden).padding(Space.sm)
                                .background(DS.fill, in: RoundedRectangle(cornerRadius: DS.radiusControl, style: .continuous))
                            Text("Mark sections with [Verse 1], [Chorus], [Bridge]. The recipe models need lyrics; nothing writes or transcribes them for you.")
                                .font(DS.small).foregroundStyle(DS.text3)
                        }
                    }
                    FlowLayout(spacing: Space.sm) {
                        if ai.mode == .image {
                            chipMenu("Provider", model.imageProviderID == .comfyui ? "ComfyUI · \(model.comfyIsLocal ? "Local" : "Remote")" : model.imageProviderID.displayName) {
                                ForEach(AIProviderID.allCases.filter(\.supportsImage), id: \.self) { p in Button(p.displayName) { model.imageProviderID = p } }
                            }
                        } else {
                            chipLabel("Provider", "ComfyUI · \(model.comfyIsLocal ? "Local" : "Remote")")
                                .help("Video and music come from ComfyUI workflows")
                        }
                        if ai.mode != .image || model.imageProviderID == .comfyui {
                            modelMenu
                            if ai.mode == .image && ai.useCheckpointGraph && ai.workflowID == nil {
                                chipMenu("Checkpoint", ai.checkpoint ?? (ai.checkpoints.isEmpty ? "—" : ai.checkpoints[0])) {
                                    ForEach(ai.checkpoints, id: \.self) { c in Button(c) { ai.checkpoint = c } }
                                    Button("Reload from ComfyUI") { Task { await ai.loadCheckpoints(model: model) } }
                                }
                            }
                            attachmentMenu
                        }
                        switch ai.mode {
                        case .image:
                            chipMenu("Aspect", ai.aspect.replacingOccurrences(of: ":", with: " : ")) {
                                ForEach(AIStudioModel.aspects, id: \.0) { a in Button("\(a.0) · \(a.1) × \(a.2)") { ai.aspect = a.0 } }
                            }
                            chipMenu("Batch", "\(ai.batch)") { ForEach([1, 2, 4, 8], id: \.self) { n in Button("\(n)") { ai.batch = n } } }
                            Button { ai.allowText.toggle() } label: { chipLabel("Text in image", ai.allowText ? "Allowed" : "Off") }.buttonStyle(.plain)
                                .help(ai.allowText ? "The model may draw words. Put them in quotes in the prompt, like \"GOOD MORNING\"."
                                      : "SocialForge asks for no text; headlines are added as real type in Creative Studio")
                        case .video:
                            chipMenu("Aspect", ai.videoAspect.replacingOccurrences(of: ":", with: " : ")) {
                                ForEach(AIStudioModel.videoAspects, id: \.0) { a in Button("\(a.0) · \(a.1) × \(a.2)") { ai.videoAspect = a.0 } }
                            }
                            chipMenu("Length", "\(Int(ai.videoSeconds)) s") {
                                ForEach([2.0, 4, 6, 8, 10], id: \.self) { n in Button("\(Int(n)) seconds") { ai.videoSeconds = n } }
                            }
                        case .music:
                            chipMenu("Up to", PostValidator.duration(ai.musicSeconds)) {
                                ForEach([30.0, 60, 120, 180, 240], id: \.self) { n in Button(PostValidator.duration(n)) { ai.musicSeconds = n } }
                            }
                            .help("The longest the song may run. A short limit can cut a song off mid-verse.")
                        case .recipes, .chains:
                            EmptyView()
                        }
                        if ai.mode != .music, let kit = model.brandKit {
                            Button { ai.useBrandStyle.toggle() } label: { chipLabel("Style", ai.useBrandStyle ? kit.name : "None") }.buttonStyle(.plain)
                                .help(kit.imageStyle.isEmpty ? "Add a preferred image style to the brand kit" : "Adds: \(kit.imageStyle)")
                        }
                    }
                    HStack(spacing: Space.sm) {
                        if ai.mode != .image || model.imageProviderID == .comfyui {
                            let isRecipe = { if case .recipe = ai.route(model: model) { true } else { false } }()
                            Button(isRecipe ? "Check Model" : "Check Workflow") { Task { await ai.checkCurrentWorkflow(model: model) } }
                                .buttonStyle(SecondaryButtonStyle())
                                .disabled(!model.comfyState.isConnected)
                                .help("Checks that ComfyUI has every node and model file this needs")
                            if isRecipe {
                                Button("Open in Recipes") { ai.openInRecipes(model: model) }
                                    .buttonStyle(SecondaryButtonStyle())
                                    .help("Carry these settings to AI Studio › Recipes, for LoRAs, steps, and every other input")
                            }
                        }
                        Spacer()
                        if ai.running != nil {
                            Button("Stop") { ai.cancel() }.buttonStyle(SecondaryButtonStyle())
                        }
                        let provider = ai.mode == .image ? model.imageProviderID : .comfyui
                        Button { ai.generate(model: model) } label: { Label("Generate \(ai.mode == .image ? "" : ai.mode.rawValue)", systemImage: "sparkles") }
                            .buttonStyle(PrimaryButtonStyle())
                            .disabled(ai.running != nil || ai.currentPrompt.isEmpty || !model.isConfigured(provider))
                            .keyboardShortcut(.return, modifiers: .command)
                            .help(model.isConfigured(provider) ? "Generate (Command-Return)" : "Set up \(provider.displayName) first")
                    }
                    if ai.mode != .image || model.imageProviderID == .comfyui { routeHint }
                    if let report = ai.workflowCheckReport {
                        Text(report).font(DS.small).foregroundStyle(report.contains("ready") ? DS.green : DS.amber)
                    }
                    if !model.isConfigured(ai.mode == .image ? model.imageProviderID : .comfyui) {
                        Label(ai.mode != .image || model.imageProviderID == .comfyui ? "ComfyUI is not reachable at \(model.comfyURLString). Start it, or change the address in Settings > ComfyUI."
                              : "Add an API key for \(model.imageProviderID.displayName) in Settings > AI Providers.", systemImage: "exclamationmark.triangle")
                            .font(DS.small).foregroundStyle(DS.amber)
                    }
                    if let e = ai.lastError { Text(e).font(DS.small).foregroundStyle(DS.red) }
                }
                .card(padding: Space.xl)
                }

                results

                history
            }
            .padding(Space.xxl)
        }
        .task {
            ai.recipes.loadIfNeeded()
            if model.comfyState == .unknown { await model.checkComfy() }
        }
        // Each time the server comes up: what it can run (one /object_info fetch), and its checkpoints.
        .task(id: model.comfyState.isConnected) {
            guard model.comfyState.isConnected else { return }
            await ai.recipes.checkAll(model: model)
            if ai.checkpoints.isEmpty { await ai.loadCheckpoints(model: model) }
        }
        .sheet(isPresented: $pickingAttachment) {
            RecipeMediaPicker(kind: ai.mode == .music ? "audio" : "image", multiple: false) { picked in
                if let first = picked.first { ai.referenceAssetID = first; ai.workflowCheckReport = nil }
            }
        }
        .sheet(item: Binding(get: { ai.previewResult.map(PreviewTarget.init) }, set: { ai.previewResult = $0?.id })) { target in
            ResultPreview(ids: currentResultIDs, current: target.id, onUseInStudio: useInStudio)
        }
        .alert("Clear AI History?", isPresented: $ai.confirmClearHistory) {
            Button("Cancel", role: .cancel) {}
            Button("Clear History", role: .destructive) { ai.clearHistory(model: model) }
        } message: {
            Text("Removes every finished AI job from this workspace's history. Generated images, clips, and tracks stay in the Media Library. Jobs still running are kept.")
        }
        .alert("Delete Generated Result?", isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } })) {
            Button("Cancel", role: .cancel) { confirmDelete = nil }
            Button("Move to Trash", role: .destructive) {
                if let a = confirmDelete { ai.deleteResult(a, model: model) }
                confirmDelete = nil
            }
        } message: {
            if let a = confirmDelete {
                let usage = model.mediaUsage([a])
                Text(usage.posts == 0 && usage.designs == 0
                     ? "Move \"\(a.filename)\" to the Trash and remove it from your Media Library?"
                     : "Warning: used in \(usage.posts) post(s) and \(usage.designs) design(s). Deleting \"\(a.filename)\" will detach it from those items.")
            }
        }
    }

    /// The batch on show, in order.
    private var currentResultIDs: [UUID] {
        let ids = ai.resultIDs.isEmpty ? (allJobs.first { $0.uuid == ai.lastJobID }?.outputAssetIDs ?? []) : ai.resultIDs
        return ids.filter { model.asset($0) != nil }
    }

    @ViewBuilder
    private var results: some View {
        let job = allJobs.first { $0.uuid == ai.lastJobID }
        let ids = ai.resultIDs.isEmpty ? (job?.outputAssetIDs ?? []) : ai.resultIDs
        let assets = model.assets(ids).sorted { a, b in (ids.firstIndex(of: a.uuid) ?? 0) < (ids.firstIndex(of: b.uuid) ?? 0) }
        if ai.running != nil || !assets.isEmpty {
            VStack(alignment: .leading, spacing: Space.md) {
                HStack(spacing: Space.sm) {
                    Text("Batch").font(.system(size: 15, weight: .semibold))
                    if let p = ai.progress {
                        Text("\(job?.workflowName.isEmpty == false && ai.mode == .recipes ? job!.workflowName : job?.provider ?? "") · \(p.done) of \(p.total) complete").foregroundStyle(DS.text2)
                    } else {
                        Text("\(job?.provider ?? "") · \(assets.count) \(ComfyOutputKind(rawValue: job?.kind ?? "image")?.noun ?? "image")\(assets.count == 1 ? "" : "s")").foregroundStyle(DS.text2)
                    }
                    Spacer()
                    if let sel = ai.selectedResult, let a = model.asset(sel) {
                        Button { ai.previewResult = sel } label: { Label("Preview", systemImage: "arrow.up.left.and.arrow.down.right") }
                            .buttonStyle(SecondaryButtonStyle())
                            .help("Open large (double-click a result, or ⌘Y)")
                        Button(role: .destructive) { delete(a) } label: { Label("Delete", systemImage: "trash") }
                            .buttonStyle(SecondaryButtonStyle())
                            .help("Delete this \(ComfyOutputKind(rawValue: a.kind)?.noun ?? "result") and move its file to the Trash (⌘⌫)")
                        Button("Use in Creative Studio") { useInStudio(a) }
                            .buttonStyle(PrimaryButtonStyle())
                            .help(a.kind == "audio" ? "Adds the track under the open design (or a new video design)"
                                  : a.kind == "video" ? "Adds the clip to the open design (or a new video design)" : "Puts the image in the photo slot")
                    }
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Space.lg), count: 4), spacing: Space.lg) {
                    ForEach(assets) { a in
                        VStack(alignment: .leading, spacing: Space.xs) {
                            Group {
                                if a.kind != "image" && ai.selectedResult == a.uuid {
                                    // The selected clip or track plays in place.
                                    MediaPlayer(url: a.storedURL)
                                } else {
                                    Thumbnail(path: a.storedPath, maxPixel: 600)
                                }
                            }
                            .aspectRatio(a.kind == "audio" ? 2 : CGFloat(max(1, a.width)) / CGFloat(max(1, a.height)), contentMode: .fit)
                                .clipShape(RoundedRectangle(cornerRadius: DS.radiusCard, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: DS.radiusCard, style: .continuous).strokeBorder(ai.selectedResult == a.uuid ? DS.accentFill : .clear, lineWidth: 2))
                                // Double-click opens it large; a single click selects (and plays a clip in place).
                                .onTapGesture(count: 2) { ai.selectedResult = a.uuid; ai.previewResult = a.uuid }
                                .onTapGesture { ai.selectedResult = a.uuid }
                                .overlay(alignment: .topTrailing) { ResultDeleteButton { delete(a) } }
                                .overlay(alignment: .topLeading) { ResultExpandButton { ai.selectedResult = a.uuid; ai.previewResult = a.uuid } }
                                .draggable(a.storedURL) { Thumbnail(path: a.storedPath, maxPixel: 200).frame(width: 96, height: 96) }
                                .contextMenu {
                                    Button("Preview") { ai.selectedResult = a.uuid; ai.previewResult = a.uuid }
                                    Button("Use in Creative Studio") { useInStudio(a) }
                                    if RecipeRunner.provenance(of: a)?["recipe"] != nil {
                                        Button("Use These Settings") { ai.recipes.restore(from: a); ai.mode = .recipes }
                                    }
                                    if a.kind == "image", ai.recipes.catalog.recipe("remove-background") != nil || !ai.recipes.loaded {
                                        Button("Remove Background") { ai.recipes.removeBackground(a, model: model, ai: ai) }
                                            .disabled(ai.running != nil || !model.comfyState.isConnected)
                                    }
                                    if a.kind != "video" {
                                        Button("Use as Recipe Input") { ai.recipes.useAsInput(a); ai.mode = .recipes }
                                    }
                                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([a.storedURL]) }
                                    Divider()
                                    Button("Delete", role: .destructive) { delete(a) }
                                }
                            Text(a.notes.components(separatedBy: " · ").dropFirst().first ?? "").font(DS.mono).foregroundStyle(DS.text3)
                        }
                    }
                    if let p = ai.progress {
                        VStack(alignment: .leading, spacing: Space.sm) {
                            Spacer()
                            Text(p.steps > 0 ? "Sampling · step \(p.step) / \(p.steps)" : "Waiting for the server…").font(DS.small).foregroundStyle(DS.textBody)
                            ThinProgress(segments: [(p.steps > 0 ? Double(p.step) / Double(p.steps) : 0.05, DS.accentFill)])
                        }
                        .padding(Space.md)
                        .aspectRatio(placeholderAspect(job), contentMode: .fit)
                        .background(DS.fillStrong, in: RoundedRectangle(cornerRadius: DS.radiusCard, style: .continuous))
                    }
                }
            }
        }
    }

    private var history: some View {
        let jobs = allJobs.filter { $0.workspaceID == model.workspaceID }.prefix(12)
        return VStack(alignment: .leading, spacing: Space.md) {
            HStack {
                Text("History").font(.system(size: 15, weight: .semibold))
                Spacer()
                if !jobs.isEmpty {
                    Button("Clear History…") { ai.confirmClearHistory = true }
                        .buttonStyle(LinkButtonStyle())
                        .help("Removes the list of past AI jobs. Images, clips, and tracks stay in the Media Library.")
                }
            }
            if jobs.isEmpty { Text("Generated backgrounds, clips, music, and AI copy show up here, with token counts.").foregroundStyle(DS.text2) }
            ForEach(Array(jobs)) { j in
                HStack(spacing: Space.md) {
                    Image(systemName: j.kind == "image" ? "photo" : j.kind == "video" ? "film" : j.kind == "audio" ? "music.note"
                          : j.kind == "plan" ? "list.bullet.rectangle" : "text.alignleft").foregroundStyle(DS.text2).frame(width: 20)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(j.prompt).font(DS.body).lineLimit(1)
                        Text([j.provider, j.createdAt.formatted(.relative(presentation: .named)), j.inputTokens + j.outputTokens > 0 ? "\(j.inputTokens) in / \(j.outputTokens) out tokens" : "", j.detail]
                            .filter { !$0.isEmpty }.joined(separator: " · ")).font(DS.small).foregroundStyle(DS.text2).lineLimit(1)
                    }
                    Spacer()
                    StatusDot(text: j.status.capitalized, color: j.status == "done" ? DS.green : j.status == "failed" ? DS.red : DS.text2)
                    if ["image", "video", "audio"].contains(j.kind), !j.outputAssetIDs.isEmpty {
                        Button("Show") { ai.lastJobID = j.uuid; ai.resultIDs = j.outputAssetIDs }.buttonStyle(LinkButtonStyle())
                    }
                }
                Divider().overlay(DS.stroke)
            }
        }
    }

    /// The running tile's shape: a track is wide; a recipe uses its size inputs; otherwise the chosen aspect.
    private func placeholderAspect(_ job: AIJob?) -> CGFloat {
        if ai.mode == .recipes {
            let r = ai.recipes
            if job?.kind == "audio" { return 2 }
            if let recipe = r.recipe, let wi = recipe.input("width"), let hi = recipe.input("height"),
               let w = Double(r.value(wi)), let h = Double(r.value(hi)), w > 0, h > 0 {
                return CGFloat(w / h)
            }
            return job?.kind == "video" ? 16.0 / 9.0 : 1
        }
        return ai.mode == .music ? 2 : CGFloat(ai.size.0) / CGFloat(ai.size.1)
    }

    /// Prompts before deleting a generated result (warns if used in posts or designs).
    private func delete(_ a: MediaAsset) { confirmDelete = a }

    /// Images fill the photo slot; clips and music go onto the open design, or a new TikTok-sized video design.
    private func useInStudio(_ a: MediaAsset) {
        let studio = model.studio
        if a.kind == "image" {
            if studio.document != nil, ai.sendToStudio {
                studio.change { $0 = $0.hasPhotoSlot ? $0.withPhoto(a.storedPath) : $0 }
            } else {
                studio.openNew(model: model, photoPath: a.storedPath)
            }
        } else {
            if studio.document == nil {
                studio.openNew(model: model)
                if let tiktok = CanvasPreset.video.first { studio.resize(to: tiktok) }
                // A clip replaces the empty photo slot rather than sitting under it.
                if a.kind == "video" { studio.change { $0.layers.removeAll { if case .image(let i) = $0.content { i.role == "photo" } else { false } } } }
            }
            studio.add(a)
        }
        ai.sendToStudio = false
        model.page = .studio
    }

    // MARK: Model, reference, and route

    /// Recipe models first (each marked when this server cannot run it), then imported workflows.
    private var modelMenu: some View {
        let runner = ai.recipes
        let engines = ComfyEngines.engines(for: ai.mode.output, in: runner.catalog)
        let mine = workflows.filter { ComfyWorkflowIO.kind(of: $0) == ai.mode.output }
        let chosenWorkflow = ai.workflowIDs[ai.mode].flatMap { id in mine.first { $0.uuid == id } }
        let att = ai.attachment(model: model)
        let current: String = {
            if let w = chosenWorkflow { return w.name }
            if ai.mode == .image && ai.useCheckpointGraph { return "Checkpoint (built in)" }
            switch ai.route(model: model) {
            case .recipe(let e, _): return e.title
            case .unavailable: return ComfyEngines.pick(ai.engineIDs[ai.mode], kind: ai.mode.output, catalog: runner.catalog, abilities: runner.abilities)?.title ?? "—"
            case .workflow: return ai.mode == .image ? "Text to image" : mine.first?.name ?? "None yet"
            }
        }()
        let usingEngine = chosenWorkflow == nil && !(ai.mode == .image && ai.useCheckpointGraph)
        let pickedEngine = usingEngine ? ComfyEngines.pick(ai.engineIDs[ai.mode], kind: ai.mode.output, catalog: runner.catalog, abilities: runner.abilities) : nil
        return chipMenu("Model", current) {
            if !engines.isEmpty {
                Section("Recipes") {
                    ForEach(engines) { e in
                        let problem = runner.abilities?.problem(e, image: att.image != nil, audio: att.audio != nil)
                        Button { ai.chooseEngine(e.id) } label: {
                            Label("\(e.title) — \(e.detail)" + (problem == nil ? "" : " (not ready)"),
                                  systemImage: e.id == pickedEngine?.id ? "checkmark" : problem == nil ? "circle" : "exclamationmark.triangle")
                        }
                        .help(problem ?? e.detail)
                    }
                }
            }
            Section("Your workflows") {
                if ai.mode == .image {
                    Button { ai.workflowIDs[.image] = nil; ai.useCheckpointGraph = true } label: {
                        Label("Text to image with a checkpoint (built in)", systemImage: ai.useCheckpointGraph && chosenWorkflow == nil ? "checkmark" : "circle")
                    }
                }
                ForEach(mine) { w in
                    Button {
                        ai.workflowIDs[ai.mode] = w.uuid
                        // A text workflow is chosen to draw words: allow them.
                        if ai.mode == .image { ai.allowText = (try? ComfyWorkflow.parse(name: w.name, json: w.json))?.drawsText ?? false }
                    } label: { Label(w.name, systemImage: chosenWorkflow?.uuid == w.uuid ? "checkmark" : "circle") }
                }
                Button("Add Starter Workflows") { ComfyWorkflowIO.addStarters(model: model) }
                Button("Import Workflow (API format)…") { ComfyWorkflowIO.importWorkflow(model: model) }
            }
            Divider()
            Button("Check Server Again") { Task { await runner.checkAll(model: model, force: true) } }
                .disabled(!model.comfyState.isConnected)
            Button("Reload Recipes") { runner.reload(); Task { await runner.checkAll(model: model, force: true) } }
        }
        .help("Recipes are tested ComfyUI graphs from comfy-recipes; the model and what you attach pick the recipe")
    }

    /// The reference image (Image, Video) or source song (Music) the recipe works from.
    @ViewBuilder
    private var attachmentMenu: some View {
        let isMusic = ai.mode == .music
        let att = ai.attachment(model: model)
        let a = att.image ?? att.audio
        Menu {
            Button(isMusic ? "Choose Source Song…" : "Choose Reference Image…") { pickingAttachment = true }
            if a != nil { Button(isMusic ? "Remove Source Song" : "Remove Reference") { ai.referenceAssetID = nil } }
        } label: {
            HStack(spacing: Space.xs) {
                Text(isMusic ? "Source song" : "Reference").foregroundStyle(DS.text2)
                if let a, a.kind == "image" {
                    Thumbnail(path: a.storedPath, maxPixel: 48).frame(width: 20, height: 20).clipShape(RoundedRectangle(cornerRadius: 4))
                }
                Text(a.map { $0.title.isEmpty ? $0.filename : $0.title } ?? "None").foregroundStyle(DS.text).lineLimit(1).frame(maxWidth: 160)
            }
            .font(DS.body)
            .padding(.horizontal, Space.md).frame(height: 32)
            .background(DS.fill, in: RoundedRectangle(cornerRadius: DS.radiusControl, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: DS.radiusControl, style: .continuous).strokeBorder(DS.stroke))
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help(isMusic ? "A song to cover: YuE2 keeps its melody in your style. Lyrics are still yours."
              : ai.mode == .video ? "An image to animate as the first frame" : "An image to edit by instruction, or to reimagine")
    }

    /// Which recipe will run and what the testing found, or why it cannot run here.
    @ViewBuilder
    private var routeHint: some View {
        switch ai.route(model: model) {
        case .recipe(let engine, let recipe):
            let problem = ai.recipes.abilities?.blocked[recipe.name]
            VStack(alignment: .leading, spacing: 2) {
                Text("Runs the \(recipe.name) recipe: \(recipe.summary)" + (RecipeRunner.tip(for: recipe).map { " " + $0 } ?? ""))
                    .font(DS.small).foregroundStyle(DS.text2)
                if let problem {
                    Label("\(engine.title) is not ready on this ComfyUI. \(problem)", systemImage: "exclamationmark.triangle")
                        .font(DS.small).foregroundStyle(DS.amber).textSelection(.enabled)
                }
            }
        case .unavailable(let why):
            Label(why, systemImage: "exclamationmark.triangle").font(DS.small).foregroundStyle(DS.amber)
        case .workflow:
            EmptyView()
        }
    }

    private func chipMenu<C: View>(_ key: String, _ value: String, @ViewBuilder _ content: () -> C) -> some View {
        Menu { content() } label: { chipLabel(key, value) }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
    }

    private func chipLabel(_ key: String, _ value: String) -> some View {
        HStack(spacing: Space.xs) {
            Text(key).foregroundStyle(DS.text2)
            Text(value).foregroundStyle(DS.text)
        }
        .font(DS.body)
        .padding(.horizontal, Space.md).frame(height: 32)
        .background(DS.fill, in: RoundedRectangle(cornerRadius: DS.radiusControl, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: DS.radiusControl, style: .continuous).strokeBorder(DS.stroke))
    }
}

enum ComfyWorkflowIO {
    /// Where people download the starter workflows for their own ComfyUI.
    static let startersPage = URL(string: "https://github.com/rmclain/socialforge/tree/main/comfyui/workflows")!

    /// What a saved workflow makes (parsed each time; the graphs are small).
    static func kind(of rec: ComfyWorkflowRecord) -> ComfyOutputKind? {
        (try? ComfyWorkflow.parse(name: rec.name, json: rec.json))?.outputKind
    }

    /// The starter workflows that ship inside the app (Contents/Resources/Workflows).
    static var bundledStarters: [URL] {
        guard let dir = Bundle.main.resourceURL?.appending(path: "Workflows") else { return [] }
        return ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Adds every starter that is not already in the list (by name), and picks each as its mode's workflow.
    @MainActor
    static func addStarters(model: AppModel) {
        let existing = Set(((try? model.context.fetch(FetchDescriptor<ComfyWorkflowRecord>())) ?? []).map(\.name))
        var added = 0
        for url in bundledStarters {
            let name = url.deletingPathExtension().lastPathComponent
            guard !existing.contains(name), let data = try? Data(contentsOf: url), let wf = try? ComfyWorkflow.parse(name: name, json: data) else { continue }
            let rec = ComfyWorkflowRecord(name: name, json: data)
            model.context.insert(rec)
            added += 1
            _ = wf
        }
        try? model.context.save()
        // Adding again is harmless, so it says nothing; only a build without starters is worth a message.
        model.aiStudio.lastError = bundledStarters.isEmpty ? "This build has no starter workflows." : nil
        if added > 0 { model.log("Added \(added) starter ComfyUI workflows", symbol: "square.stack.3d.down.right") }
    }

    @MainActor
    static func importWorkflow(model: AppModel) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.message = "Choose a workflow saved from ComfyUI with “Save (API Format)”."
        guard panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url) else { return }
        do {
            let wf = try ComfyWorkflow.parse(name: url.deletingPathExtension().lastPathComponent, json: data)
            if !wf.unmappedRequired.isEmpty {
                model.lastError = "SocialForge could not find a prompt text input in “\(wf.name)”. It needs a CLIPTextEncode (or similar) connected to the sampler."
                return
            }
            let rec = ComfyWorkflowRecord(name: wf.name, json: data)
            model.context.insert(rec)
            try? model.context.save()
            model.aiStudio.workflowID = rec.uuid
        } catch {
            model.lastError = error.localizedDescription
        }
    }
}

// MARK: - Providers inspector

struct AIProvidersInspector: View {
    @Environment(AppModel.self) private var model
    @Query(sort: \ComfyWorkflowRecord.createdAt) private var workflows: [ComfyWorkflowRecord]

    var body: some View {
        let configured = AIProviderID.allCases.filter { model.isConfigured($0) }.count
        VStack(spacing: 0) {
            PanelHeader(title: "AI Providers") { Text("\(configured) configured") }
            Divider().overlay(DS.stroke)
            InspectorScroll {
                comfyCard
                VStack(alignment: .leading, spacing: 0) {
                    SectionLabel("Cloud and local providers").padding(.bottom, Space.sm)
                    ForEach(AIProviderID.allCases.filter { $0 != .comfyui }, id: \.self) { p in
                        ProviderRow(id: p)
                        Divider().overlay(DS.stroke)
                    }
                    Button("Manage keys in Settings") { model.settingsTab = .ai; model.page = .settings }.buttonStyle(LinkButtonStyle()).padding(.top, Space.sm)
                }
                VStack(alignment: .leading, spacing: Space.sm) {
                    SectionLabel("Routing")
                    HStack {
                        Text("Text").font(DS.body).foregroundStyle(DS.text2).frame(width: 52, alignment: .leading)
                        Picker("", selection: Binding(get: { model.textProviderID }, set: { model.textProviderID = $0 })) {
                            ForEach(AIProviderID.allCases.filter(\.supportsText), id: \.self) { Text($0.displayName).tag($0) }
                        }.labelsHidden()
                    }
                    HStack {
                        Text("Images").font(DS.body).foregroundStyle(DS.text2).frame(width: 52, alignment: .leading)
                        Picker("", selection: Binding(get: { model.imageProviderID }, set: { model.imageProviderID = $0 })) {
                            ForEach(AIProviderID.allCases.filter(\.supportsImage), id: \.self) { Text($0.displayName).tag($0) }
                        }.labelsHidden()
                    }
                    Text("Backgrounds are made by the image provider; headlines, prices, and logos are always real text and layers in Creative Studio. Images leave this Mac only when you generate with a cloud provider; copy requests send titles, filenames, and links, never images.")
                        .font(DS.small).foregroundStyle(DS.text2)
                        .padding(Space.md).background(DS.fill, in: RoundedRectangle(cornerRadius: DS.radiusControl, style: .continuous))
                }
            }
        }
    }

    private var comfyCard: some View {
        let ai = model.aiStudio
        return VStack(alignment: .leading, spacing: Space.md) {
            HStack(spacing: Space.md) {
                Image(systemName: "cpu").foregroundStyle(DS.green).frame(width: 36, height: 36).background(DS.green.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 1) {
                    Text("ComfyUI · \(model.comfyIsLocal ? "Local" : "Remote")").font(DS.bodyMedium)
                    Text(model.comfyURLString).font(DS.mono).foregroundStyle(DS.text2).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                StatusDot(text: model.comfyState.isConnected ? "Connected" : model.comfyState == .checking ? "Checking" : "Offline", color: model.comfyState.color)
            }
            VStack(spacing: 0) {
                KeyValueRow("Device", model.comfyState.isConnected ? model.comfyState.detail.components(separatedBy: " · ").last ?? "" : "—")
                if let ab = ai.recipes.abilities {
                    let cat = ai.recipes.catalog
                    KeyValueRow("Recipes", "\(ab.readyCount) of \(ab.checked.count) ready")
                    KeyValueRow("Image", ab.summary(.image, catalog: cat))
                    KeyValueRow("Video", ab.summary(.video, catalog: cat))
                    KeyValueRow("Music", ab.summary(.audio, catalog: cat))
                    let tools = ab.tools(catalog: cat)
                    KeyValueRow("Tools", tools.isEmpty ? "—" : tools.joined(separator: ", "))
                    let loraCount = ab.lorasByFamily.filter { $0.key != "unknown" }.values.map(\.count).reduce(0, +)
                    KeyValueRow("LoRAs", loraCount == 0 ? "—" : "\(loraCount) for recipes" + (ab.lorasByFamily["unknown"].map { ", \($0.count) unsorted" } ?? ""))
                } else {
                    KeyValueRow("Recipes", ai.recipes.checkingAbilities ? "Checking…" : model.comfyState.isConnected ? "Not checked" : "—")
                }
                KeyValueRow("Checkpoints", ai.checkpoints.isEmpty ? "—" : "\(ai.checkpoints.count)")
                KeyValueRow("Queue", ai.progress.map { "\($0.done) of \($0.total) running" } ?? "Idle")
            }
            HStack {
                Button("Test") {
                    Task {
                        await model.checkComfy()
                        await ai.loadCheckpoints(model: model)
                        if model.comfyState.isConnected { await ai.recipes.checkAll(model: model, force: true) }
                    }
                }.buttonStyle(SecondaryButtonStyle())
                .help("Checks the connection, then which recipes this ComfyUI can run")
                Button("Import Workflow…") { ComfyWorkflowIO.importWorkflow(model: model) }.buttonStyle(SecondaryButtonStyle())
            }
        }
        .padding(Space.lg)
        .background(model.comfyState.isConnected ? DS.green.opacity(0.06) : DS.fill, in: RoundedRectangle(cornerRadius: DS.radiusCard, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: DS.radiusCard, style: .continuous).strokeBorder(model.comfyState.isConnected ? DS.green.opacity(0.35) : DS.stroke))
    }
}

struct ProviderRow: View {
    let id: AIProviderID
    @Environment(AppModel.self) private var model

    var body: some View {
        let configured = model.isConfigured(id)
        let verified = model.aiStudio.verified[id]
        HStack(spacing: Space.md) {
            InitialBadge(text: initials, size: 32)
            VStack(alignment: .leading, spacing: 1) {
                Text(id.displayName).font(DS.bodyMedium)
                Text(model.aiConfigs[id].map { [$0.textModel, $0.imageModel].filter { !$0.isEmpty }.joined(separator: " · ") } ?? "").font(DS.small).foregroundStyle(DS.text2).lineLimit(1)
            }
            Spacer()
            if let verified {
                StatusDot(text: verified, color: verified == "Verified" ? DS.green : DS.red)
            } else {
                StatusDot(text: configured ? (id.needsKey ? "Key saved" : "Ready") : "Not set up", color: configured ? DS.amber : DS.text3)
            }
        }
        .padding(.vertical, Space.sm)
        .help(configured ? "Saved, not yet verified with a request. Use Test in Settings." : "Add a key in Settings > AI Providers.")
    }

    private var initials: String {
        switch id {
        case .openai: "OA"
        case .anthropic: "A"
        case .gemini: "G"
        case .openaiCompatible: "L"
        case .comfyui: "C"
        }
    }
}

// MARK: - Generate step in Bulk Publisher

struct GenerateSection: View {
    let publications: [Publication]
    @Environment(AppModel.self) private var model
    @State private var onlyEmpty = true
    @State private var runningTask: Task<Void, Never>?
    @State private var done = 0
    @State private var failed = 0
    @State private var error: String?

    var body: some View {
        let targets = publications.filter { $0.status.isLocal }
        VStack(alignment: .leading, spacing: Space.sm) {
            SectionLabel("Generate", trailing: AnyView(Image(systemName: "sparkles").foregroundStyle(DS.accent)))
            if model.textProvider == nil {
                Text("Titles and descriptions come from the CSV or filename. Add a text provider in Connections or Settings > AI Providers to write them with AI.")
                    .font(DS.small).foregroundStyle(DS.text2)
                Button("Set Up AI") { model.page = .accounts }.buttonStyle(SecondaryButtonStyle())
            } else {
                Toggle("Only fill empty or filename titles", isOn: $onlyEmpty).toggleStyle(SFToggleStyle()).font(DS.body)
                HStack(spacing: Space.sm) {
                    Button(runningTask != nil ? "Writing \(done) of \(targets.count)…" : "Write copy for \(targets.count) posts") {
                        runningTask = Task { await run(targets) }
                    }
                    .buttonStyle(SecondaryButtonStyle(fullWidth: true))
                    .disabled(runningTask != nil || targets.isEmpty)
                    if runningTask != nil {
                        Button("Cancel") { runningTask?.cancel() }.buttonStyle(SecondaryButtonStyle())
                    }
                }
                Text("Uses \(model.textProviderID.displayName) with your brand voice. Sends titles, filenames, and links; never images. You review everything before it publishes.")
                    .font(DS.caption).foregroundStyle(DS.text3)
                if let error { Text(error).font(DS.small).foregroundStyle(DS.red) }
            }
        }
    }

    private func run(_ targets: [Publication]) async {
        guard let provider = model.textProvider else { return }
        done = 0
        failed = 0
        error = nil
        defer { runningTask = nil }
        for p in targets {
            if Task.isCancelled {
                error = "Cancelled after \(done) of \(targets.count) posts."
                break
            }
            let asset = model.asset(p.assetID)
            let fromFilename = asset.map { BulkSession.titleFromFilename($0.filename) == p.title } ?? false
            if onlyEmpty && !(p.title.isEmpty || fromFilename || p.desc.isEmpty) { done += 1; continue }
            let req = CopyRequest(platform: p.platform, productName: p.title, filename: asset?.filename ?? "", link: p.link,
                                  existingTitle: p.title, existingDescription: p.desc, extra: [:], brand: model.brandKit?.voiceForAI)
            do {
                let (copy, usage) = try await PostCopyGenerator.generate(req, provider: provider)
                if !onlyEmpty || p.title.isEmpty || fromFilename { p.title = copy.title }
                if !onlyEmpty || p.desc.isEmpty {
                    let tags = copy.hashtags.prefix(5).map { "#" + $0 }.joined(separator: " ")
                    var combined = copy.description + (tags.isEmpty ? "" : "\n\n" + tags)
                    // Enforce platform body limit after appending hashtags.
                    if let spec = PlatformRegistry.spec(p.platform) {
                        let maxChars = ["description", "caption", "text", "commentary", "message"]
                            .compactMap { spec.text[$0] }
                            .first(where: \.enforced)?.max
                        if let maxChars, combined.count > maxChars {
                            combined = String(combined.prefix(max(0, maxChars - 1))) + "…"
                        }
                    }
                    p.desc = combined
                }
                if p.altText.isEmpty { p.altText = copy.altText }
                p.updatedAt = .now
                p.invalidateApprovalIfChanged()
                model.recordAI(kind: "text", prompt: "Copy for \(p.title)", usage: usage, ok: true)
            } catch AIError.cancelled {
                error = "Cancelled after \(done) of \(targets.count) posts."
                break
            } catch {
                failed += 1
                self.error = "\(failed) failed (latest: \(error.localizedDescription))"
                model.recordAI(kind: "text", prompt: "Copy for \(p.title)", usage: nil, ok: false, detail: error.localizedDescription)
            }
            done += 1
        }
        try? model.context.save()
    }
}

/// A small trash button in the corner of a result, shown while the pointer is over it.
/// Opens a result large; shows on hover, like the delete button.
private struct ResultExpandButton: View {
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 12, weight: .semibold))
                .frame(width: 28, height: 28)
                .background(.regularMaterial, in: Circle())
        }
        .buttonStyle(.plain)
        .padding(Space.sm)
        .opacity(hovering ? 1 : 0.001)
        .onHover { hovering = $0 }
        .help("Preview large (double-click)")
        .accessibilityLabel("Preview")
    }
}

private struct ResultDeleteButton: View {
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "trash").font(.system(size: 12, weight: .semibold))
                .frame(width: 28, height: 28)
                .background(.regularMaterial, in: Circle())
        }
        .buttonStyle(.plain)
        .padding(Space.sm)
        .opacity(hovering ? 1 : 0.001)
        .onHover { hovering = $0 }
        .help("Delete")
        .accessibilityLabel("Delete")
    }
}
