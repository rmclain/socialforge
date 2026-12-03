import AppKit
import SwiftData
import SwiftUI
import UniformTypeIdentifiers
import SocialForgeKit

// AI Studio › Chains: recipes run one after another, each step taking what an earlier one made,
// like an Automator workflow. Text to image → image to video → last frame → image to video → join.

/// The chains saved on this Mac, plus the ones the recipe source shares (read-only until duplicated).
struct ChainLibrary {
    static let key = "comfy.chains.v1"
    var saved: [RecipeChain] = ChainLibrary.load()
    var shared: [RecipeChain] = []

    var all: [RecipeChain] { saved + shared.filter { s in !saved.contains { $0.id == s.id } } }
    func chain(_ id: UUID?) -> RecipeChain? { all.first { $0.id == id } }

    static func load() -> [RecipeChain] {
        guard !Store.isOverridden, let data = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([RecipeChain].self, from: data)) ?? []
    }

    mutating func save(_ chain: RecipeChain) {
        var c = chain
        c.isShared = false
        if let i = saved.firstIndex(where: { $0.id == c.id }) { saved[i] = c } else { saved.append(c) }
        persist()
    }

    mutating func delete(_ id: UUID) {
        saved.removeAll { $0.id == id }
        persist()
    }

    private func persist() {
        guard !Store.isOverridden else { return }
        UserDefaults.standard.set(try? JSONEncoder().encode(saved), forKey: Self.key)
    }
}

/// Runs a chain on ComfyUI and this Mac, step by step, keeping what each step made.
@Observable
final class ChainRunner {
    static let jobPrefix = "chain "

    var selectedID: UUID?
    /// The file the chain starts from, when its first steps take one.
    var startAssetID: UUID?
    /// The step running now (0-based).
    var currentStep: Int?
    /// Step id → what it made in the last run.
    var made: [UUID: [UUID]] = [:]
    /// Step id → the posts a Create Post step made in the last run.
    var posts: [UUID: [UUID]] = [:]
    var failedStep: Int?
    /// The Wait step the run is paused at, until Continue or Rerun Last Step.
    var waitingStep: Int?
    /// What the person chose at the wait; the run picks it up and clears it.
    private var choice: RecipeChain.WaitChoice?
    /// Step id → how many times it ran in the last run (shown after a rerun).
    var runs: [UUID: Int] = [:]

    /// Goes on past the Wait step the chain is paused at.
    func continueRun() { if waitingStep != nil { choice = .continue } }
    /// Runs the step before the Wait step again, then waits again.
    func rerunLastStep() { if waitingStep != nil { choice = .rerunLastStep } }

    /// Runs every step in order. A step's input is the first file its source step made.
    /// A Wait step pauses the run until the person clicks Continue or Rerun Last Step.
    @MainActor
    func run(_ chain: RecipeChain, model: AppModel, ai: AIStudioModel) {
        guard ai.running == nil, let ws = model.workspaceID else { return }
        let runner = ai.recipes
        let catalog = runner.catalog
        ai.lastError = nil
        if let first = chain.issues(catalog: catalog).first {
            ai.lastError = (first.step.map { "Step \($0 + 1): " } ?? "") + first.message
            return
        }
        let start = startAssetID.flatMap { model.asset($0) }
        if let kind = chain.startKind(catalog: catalog), start == nil || start?.kind != kind.mediaKind {
            ai.lastError = "Choose the \(kind.noun) this chain starts from."
            return
        }
        let needsComfy = chain.steps.contains { $0.action == .recipe }
        let client = model.comfyClient
        if needsComfy && client == nil { ai.lastError = "Set the ComfyUI address in Settings › ComfyUI."; return }

        let finalKind = chain.output(of: chain.steps.count - 1, catalog: catalog) ?? .image
        let job = AIJob(workspaceID: ws, provider: "ComfyUI", kind: finalKind.rawValue, prompt: chain.prompt.isEmpty ? chain.name : chain.prompt)
        job.serverURL = model.comfyURLString
        job.workflowName = Self.jobPrefix + chain.name
        job.modelName = chain.steps.map { $0.action == .recipe ? $0.recipe : $0.action.rawValue }.joined(separator: " → ")
        model.context.insert(job)
        try? model.context.save()
        ai.lastJobID = job.uuid
        ai.resultIDs = []
        made = [:]
        posts = [:]
        runs = [:]
        failedStep = nil
        waitingStep = nil
        choice = nil
        let total = chain.steps.count
        ai.progress = (0, total, 0, 0)

        ai.running = Task { @MainActor in
            defer { ai.running = nil; ai.progress = nil; currentStep = nil; waitingStep = nil; choice = nil }
            var outputs: [Int: [MediaAsset]] = [:]
            var uploaded: [UUID: String] = [:]
            var cursor = RecipeChain.Cursor()
            do {
                while cursor.step < total {
                    let i = cursor.step
                    let step = chain.steps[i]
                    try Task.checkCancellation()
                    currentStep = i
                    ai.progress = (i, total, 0, 0)
                    if step.action == .wait {
                        // Hand on what the step before made, then hold until the person decides.
                        outputs[i] = chain.sourceIndex(of: i).flatMap { outputs[$0] }
                        choice = nil
                        waitingStep = i
                        job.detail = "Waiting at step \(i + 1)"
                        try? model.context.save()
                        while choice == nil { try await Task.sleep(for: .milliseconds(100)) }
                        let picked = choice ?? .continue
                        choice = nil
                        waitingStep = nil
                        job.detail = ""
                        if picked == .rerunLastStep, let again = chain.stepToRerun(before: i) {
                            model.log("Chain \(chain.name): rerunning step \(again + 1)", symbol: "arrow.clockwise")
                        }
                        cursor.choose(picked, in: chain)
                        continue
                    }
                    runs[step.id, default: 0] += 1
                    let input: MediaAsset? = switch step.input {
                    case .none: nil
                    case .start: start
                    case .previous, .step: chain.sourceIndex(of: i).flatMap { outputs[$0]?.first }
                    }
                    let provenance = ["chain": chain.name, "chain_step": "\(i + 1)"]
                    var added: [MediaAsset] = []
                    do {
                        switch step.action {
                        case .recipe:
                            guard let recipe = catalog.recipe(step.recipe), let client else { throw CancellationError() }
                            var imageNames: [String] = [], audioName: String?
                            if let input, recipe.takesImage || recipe.takesAudio {
                                let name: String
                                if let done = uploaded[input.uuid] { name = done } else {
                                    name = try await runner.upload(input, client: client, server: model.comfyURLString)
                                    uploaded[input.uuid] = name
                                }
                                if recipe.takesImage { imageNames = [name] } else { audioName = name }
                            }
                            added = try await runner.runOnce(recipe, values: chain.values(for: i), imageNames: imageNames, audioName: audioName,
                                                             loras: step.loras, catalog: catalog, client: client, extraProvenance: provenance,
                                                             model: model, job: job) { value, max in
                                ai.progress = (i, total, value, max)
                                job.progress = (Double(i) + Double(value) / Double(Swift.max(1, max))) / Double(total)
                            }
                        case .lastFrame, .firstFrame:
                            guard let input else { throw ChainMedia.Failure.noFrame }
                            let png = Self.scratch("\(input.title.isEmpty ? "frame" : input.title)-\(step.action == .lastFrame ? "last" : "first")-frame.png")
                            try await ChainMedia.writeFrame(of: input.storedURL, last: step.action == .lastFrame, to: png)
                            added = await importLocal(png, collection: "AI frames", step: step, provenance: provenance, model: model, job: job, ai: ai)
                        case .joinVideos:
                            let clips = chain.videosToJoin(before: i, catalog: catalog).compactMap { outputs[$0]?.first?.storedURL }
                            let mp4 = Self.scratch("\(chain.name)-joined.mp4")
                            try await ChainMedia.join(clips, to: mp4)
                            added = await importLocal(mp4, collection: "AI video", step: step, provenance: provenance, model: model, job: job, ai: ai)
                        case .createPost:
                            guard let input else { throw ChainMedia.Failure.noFrame }
                            let made = await Self.createPost(step.post ?? .init(), asset: input, chain: chain, model: model)
                            guard !made.isEmpty else { throw PostFailure() }
                            posts[step.id] = made.map(\.uuid)
                            added = [input]  // later steps keep using the posted file
                            let state = made.first?.status.title ?? ""
                            model.log("Chain \(chain.name) made \(made.count) post\(made.count == 1 ? "" : "s") in \(state)", symbol: "square.and.pencil")
                        case .wait:
                            break  // handled above, before the step runs
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        failedStep = i
                        throw ChainStepError(step: i, underlying: error)
                    }
                    guard !added.isEmpty else { failedStep = i; throw ChainStepError(step: i, underlying: ChainMedia.Failure.noFrame) }
                    outputs[i] = added
                    if step.action != .createPost { made[step.id] = added.map(\.uuid) }
                    job.progress = Double(i + 1) / Double(total)
                    cursor.advance()
                }
                job.status = "done"
                job.detail = "\(total) step\(total == 1 ? "" : "s")"
                model.log("Chain \(chain.name) ran \(total) steps", symbol: "link")
            } catch is CancellationError {
                job.status = "canceled"
            } catch {
                job.status = "failed"
                job.detail = error.localizedDescription
                ai.lastError = error.localizedDescription
            }
            job.finishedAt = .now
            try? model.context.save()
        }
    }

    struct PostFailure: LocalizedError {
        var errorDescription: String? { "No post was made. Choose a brand workspace first." }
    }

    /// The post Composer would make for this file: one version per platform, adapted and checked the same way.
    /// It lands in Needs Review or Draft; a chain never approves, schedules, or publishes on its own.
    @MainActor
    static func createPost(_ settings: RecipeChain.PostSettings, asset: MediaAsset, chain: RecipeChain, model: AppModel) async -> [Publication] {
        let c = ComposerModel()
        c.startNew(model: model)
        c.assetID = asset.uuid
        c.extraAssetIDs = []
        c.link = asset.productURL
        c.altText = asset.altText
        c.title = chain.filled(settings.title).trimmingCharacters(in: .whitespacesAndNewlines)
        c.body = chain.filled(settings.text).trimmingCharacters(in: .whitespacesAndNewlines)
        for i in c.variants.indices { c.variants[i].enabled = settings.platforms.contains(c.variants[i].platform) }
        c.previewPlatform = settings.platforms.first ?? c.previewPlatform
        if asset.kind == "video", asset.height > asset.width { c.youtubeKind = "short" }
        if settings.aiCopy, model.textProvider != nil { await c.generateCopyWithAI(model: model) }
        let made = c.save(model: model, status: settings.status == .draft ? .draft : .needsReview)
        for p in made { p.runName = "Chain \(chain.name)" }
        try? model.context.save()
        return made
    }

    struct ChainStepError: LocalizedError {
        var step: Int
        var underlying: Error
        var errorDescription: String? { "Step \(step + 1) failed: \(underlying.localizedDescription)" }
    }

    static func scratch(_ name: String) -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "sf-chain-\(UUID().uuidString)", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let clean = String(name.map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" ? $0 : "-" })
        return dir.appending(path: clean)
    }

    /// A file made on this Mac joins the library and the batch like a ComfyUI result.
    @MainActor
    private func importLocal(_ url: URL, collection: String, step: RecipeChain.Step, provenance: [String: String],
                             model: AppModel, job: AIJob, ai: AIStudioModel) async -> [MediaAsset] {
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let added = await model.importMedia([url])
        let data = (try? JSONEncoder().encode(provenance.merging(["provider": "SocialForge", "action": step.action.rawValue, "job_id": job.uuid.uuidString]) { a, _ in a })) ?? Data()
        for a in added {
            a.collection = collection
            a.tags = ["ai", "chain", step.action.rawValue]
            a.notes = "\(step.action.title) · chain \(provenance["chain"] ?? "")"
            a.provenanceJSON = data
        }
        job.outputAssetIDs += added.map(\.uuid)
        ai.resultIDs += added.map(\.uuid)
        try? model.context.save()
        return added
    }
}

extension ComfyOutputKind {
    /// The Media Library's kind for files of this kind.
    var mediaKind: String { self == .audio ? "audio" : rawValue }
}

// MARK: - Composer

struct ChainComposer: View {
    @Environment(AppModel.self) private var model
    @State private var pickingStart = false
    @State private var confirmDelete = false

    private var ai: AIStudioModel { model.aiStudio }
    private var runner: RecipeRunner { model.aiStudio.recipes }
    private var chains: ChainRunner { model.aiStudio.chains }

    private var chain: RecipeChain? { runner.chains.chain(chains.selectedID) ?? runner.chains.all.first }

    /// Edits go straight to the saved chain.
    private func update(_ change: (inout RecipeChain) -> Void) {
        guard var c = chain, !c.isShared else { return }
        change(&c)
        runner.chains.save(c)
    }

    var body: some View {
        @Bindable var ai = model.aiStudio
        VStack(alignment: .leading, spacing: Space.lg) {
            HStack {
                PillPicker(options: AIStudioModel.Mode.allCases, selection: $ai.mode) { $0.rawValue }.fixedSize()
                Spacer()
                chainMenu
            }
            if runner.catalog.recipes.isEmpty {
                RecipeSourceBar()
                ContentUnavailableView("No Recipes Yet", systemImage: "link",
                                       description: Text("Chains run recipes. Load recipes from a URL above, or choose a recipes folder."))
            } else if let c = chain {
                header(c)
                if let kind = c.startKind(catalog: runner.catalog) { startWell(kind) }
                ForEach(Array(c.steps.enumerated()), id: \.element.id) { i, step in
                    if i > 0 { connector }
                    stepCard(c, i, step)
                }
                addStepMenu(c).disabled(c.isShared)
                actions(c)
                if !model.comfyState.isConnected && c.steps.contains(where: { $0.action == .recipe }) {
                    Label("ComfyUI is not reachable at \(model.comfyURLString). Start it, or change the address in Settings › ComfyUI.",
                          systemImage: "exclamationmark.triangle").font(DS.small).foregroundStyle(DS.amber)
                }
                if let e = ai.lastError { Text(e).font(DS.small).foregroundStyle(DS.red).textSelection(.enabled) }
            } else {
                ContentUnavailableView {
                    Label("No Chains", systemImage: "link")
                } description: {
                    Text("A chain runs recipes in order, each using what the step before made: an image, then a video of it, then its last frame, then the next clip.")
                } actions: {
                    Button("New Chain") { newChain(starter: true) }.buttonStyle(PrimaryButtonStyle())
                    Button("Import Chain…") { importChains() }.buttonStyle(SecondaryButtonStyle())
                }
            }
        }
        .card(padding: Space.xl)
        .task(id: model.comfyState.isConnected) {
            runner.loadIfNeeded()
            await runner.refreshIfStale(model: model)
            guard model.comfyState.isConnected else { return }
            if runner.installedLoras.isEmpty { await runner.loadLoras(model: model) }
            await runner.checkAll(model: model)
        }
        .sheet(isPresented: $pickingStart) {
            if let kind = chain?.startKind(catalog: runner.catalog) {
                RecipeMediaPicker(kind: kind.mediaKind, multiple: false) { chains.startAssetID = $0.first }
            }
        }
        .confirmationDialog("Delete the chain “\(chain?.name ?? "")”?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) {
                if let id = chain?.id { runner.chains.delete(id); chains.selectedID = runner.chains.all.first?.id }
            }
        } message: { Text("Files it made stay in the Media Library.") }
    }

    // MARK: Parts

    private var chainMenu: some View {
        Menu {
            ForEach(runner.chains.saved) { c in
                Button { chains.selectedID = c.id } label: { Label(c.name, systemImage: c.id == chain?.id ? "checkmark" : "link") }
            }
            if !runner.chains.shared.isEmpty {
                Section("From the recipe source") {
                    ForEach(runner.chains.shared.filter { s in !runner.chains.saved.contains { $0.id == s.id } }) { c in
                        Button { chains.selectedID = c.id } label: { Label(c.name, systemImage: c.id == chain?.id ? "checkmark" : "network") }
                    }
                }
            }
            Divider()
            Button("New Chain") { newChain(starter: false) }
            Button("New Chain from Starter") { newChain(starter: true) }
            Button("Duplicate") { duplicate() }.disabled(chain == nil)
            Divider()
            Button("Import Chain…") { importChains() }
            Button("Export Chain…") { exportChain() }.disabled(chain == nil)
            Divider()
            Button("Delete Chain…") { confirmDelete = true }.disabled(chain == nil || chain?.isShared == true)
        } label: {
            HStack(spacing: Space.xs) {
                Text("Chain").foregroundStyle(DS.text2)
                if let c = chain { Text(c.name).foregroundStyle(DS.text) }
            }
            .font(DS.body)
            .padding(.horizontal, Space.md).frame(height: 32)
            .background(DS.fill, in: RoundedRectangle(cornerRadius: DS.radiusControl, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: DS.radiusControl, style: .continuous).strokeBorder(DS.stroke))
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help("Choose, create, import, or export a chain")
    }

    private func header(_ c: RecipeChain) -> some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            HStack(spacing: Space.sm) {
                Image(systemName: "link").foregroundStyle(DS.accent)
                TextField("Chain name", text: Binding(get: { c.name }, set: { v in update { $0.name = v } }))
                    .textFieldStyle(.plain).font(DS.bodyMedium).disabled(c.isShared)
                Spacer()
                if c.isShared {
                    Text("Shared by the recipe source").font(DS.small).foregroundStyle(DS.text3)
                    Button("Duplicate to Edit") { duplicate() }.buttonStyle(SecondaryButtonStyle())
                }
            }
            TextField("Prompt: what {{prompt}} stands for in every step, like a ceramic mug on a sunlit oak table",
                      text: Binding(get: { c.prompt }, set: { v in update { $0.prompt = v } }), axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: 15)).lineLimit(2...5)
                .padding(Space.sm).background(DS.fill, in: RoundedRectangle(cornerRadius: DS.radiusControl, style: .continuous))
                .disabled(c.isShared)
            Text("Steps run top to bottom. Each one uses what the step it points at made; write {{prompt}} in a step to reuse the prompt.")
                .font(DS.small).foregroundStyle(DS.text3)
        }
    }

    private func startWell(_ kind: ComfyOutputKind) -> some View {
        HStack(spacing: Space.sm) {
            Text("Start from").font(DS.small).foregroundStyle(DS.text2)
            if let a = chains.startAssetID.flatMap({ model.asset($0) }), a.kind == kind.mediaKind {
                if kind == .image {
                    Thumbnail(path: a.storedPath, maxPixel: 120).frame(width: 48, height: 48).clipShape(RoundedRectangle(cornerRadius: 8))
                }
                Text(a.title.isEmpty ? a.filename : a.title).font(DS.body).lineLimit(1).truncationMode(.middle)
            }
            Button(chains.startAssetID == nil ? "Choose \(kind == .audio ? "Audio" : kind == .video ? "Video" : "Image")…" : "Replace…") { pickingStart = true }
                .buttonStyle(SecondaryButtonStyle())
            Spacer()
        }
        .dropDestination(for: URL.self) { urls, _ in
            Task { @MainActor in if let a = await model.importMedia(Array(urls.prefix(1))).first, a.kind == kind.mediaKind { chains.startAssetID = a.uuid } }
            return true
        }
    }

    private var connector: some View {
        Image(systemName: "arrow.down").font(.system(size: 12, weight: .semibold)).foregroundStyle(DS.text3)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, Space.lg)
    }

    private func stepCard(_ c: RecipeChain, _ i: Int, _ step: RecipeChain.Step) -> some View {
        let catalog = runner.catalog
        let recipe = step.action == .recipe ? catalog.recipe(step.recipe) : nil
        let issues = c.issues(catalog: catalog).filter { $0.step == i }
        let running = chains.currentStep == i && ai.running != nil
        let waiting = running && chains.waitingStep == i
        return VStack(alignment: .leading, spacing: Space.sm) {
            HStack(spacing: Space.sm) {
                Text("\(i + 1)").font(DS.mono).foregroundStyle(DS.onAccent)
                    .frame(width: 24, height: 24).background(running ? DS.accentFill : DS.text3, in: Circle())
                actionMenu(c, i, step, recipe).disabled(c.isShared)
                if step.action != .joinVideos, step.action != .wait, c.needs(i, catalog: catalog) != nil || step.input != .none { sourceMenu(c, i, step).disabled(c.isShared) }
                if step.action == .wait {
                    if let kind = c.output(of: i, catalog: catalog) {
                        Label("passes on \(kind == .image ? "the image" : "the \(kind.noun)")", systemImage: "pause")
                            .font(DS.small).foregroundStyle(DS.text3)
                    }
                } else if step.action == .createPost {
                    Label("posts \(c.needs(i, catalog: catalog) == .video ? "the video" : "the image")", systemImage: "paperplane")
                        .font(DS.small).foregroundStyle(DS.text3)
                } else if let kind = c.output(of: i, catalog: catalog) {
                    Label("makes \(kind == .image ? "an image" : "a \(kind.noun)")", systemImage: kind == .video ? "film" : kind == .audio ? "music.note" : "photo")
                        .font(DS.small).foregroundStyle(DS.text3)
                }
                Spacer()
                if waiting {
                    Label("Waiting for you", systemImage: "pause.circle.fill").font(DS.small).foregroundStyle(DS.accent)
                } else if running {
                    ProgressView().controlSize(.small)
                    if let p = ai.progress, p.steps > 0 { Text("\(p.step)/\(p.steps)").font(DS.mono).foregroundStyle(DS.text2) }
                }
                if !c.isShared {
                    Button { update { $0.move(from: i, to: i - 1) } } label: { Image(systemName: "chevron.up") }
                        .buttonStyle(.plain).disabled(i == 0).help("Move up")
                    Button { update { $0.move(from: i, to: i + 1) } } label: { Image(systemName: "chevron.down") }
                        .buttonStyle(.plain).disabled(i == c.steps.count - 1).help("Move down")
                    Button { update { $0.remove(at: i) } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.plain).foregroundStyle(DS.text2).help("Remove this step")
                }
            }
            if let recipe {
                if let problem = runner.readiness[recipe.name] {
                    Label("Not ready on this server. \(problem)", systemImage: "exclamationmark.triangle").font(DS.small).foregroundStyle(DS.amber)
                }
                stepInputs(c, i, step, recipe)
            } else if step.action == .createPost {
                postEditor(c, i, step)
            } else if step.action == .wait {
                waitEditor(c, i, step, waiting: waiting)
            } else if step.action == .joinVideos {
                let clips = c.videosToJoin(before: i, catalog: catalog).map { "\($0 + 1)" }
                Text(clips.isEmpty ? "Joins the videos made by earlier steps." : "Joins the videos from step\(clips.count == 1 ? "" : "s") \(clips.joined(separator: ", ")), in order, into one MP4.")
                    .font(DS.small).foregroundStyle(DS.text2)
            } else if step.action != .recipe {
                Text(step.action == .lastFrame ? "Saves the video's final frame as a PNG, so the next clip can continue from it."
                     : "Saves the video's first frame as a PNG.").font(DS.small).foregroundStyle(DS.text2)
            }
            ForEach(issues, id: \.message) { Label($0.message, systemImage: "exclamationmark.circle").font(DS.small).foregroundStyle(DS.amber) }
            if let ids = chains.made[step.id], !ids.isEmpty {
                HStack(spacing: Space.sm) {
                    ForEach(ids.prefix(4), id: \.self) { id in
                        if let a = model.asset(id) {
                            Group {
                                if a.kind == "image" { Thumbnail(path: a.storedPath, maxPixel: 160) }
                                else { Image(systemName: a.kind == "video" ? "film" : "waveform").foregroundStyle(DS.text2).frame(maxWidth: .infinity, maxHeight: .infinity).background(DS.fill) }
                            }
                            .frame(width: 56, height: 56).clipShape(RoundedRectangle(cornerRadius: 8))
                            .onTapGesture(count: 2) { ai.previewResult = a.uuid }
                            .help("\(a.title.isEmpty ? a.filename : a.title) · double-click to preview")
                        }
                    }
                }
            }
            if let n = chains.runs[step.id], n > 1 {
                Text("Ran \(n) times this run; the newest result is passed on.").font(DS.small).foregroundStyle(DS.text3)
            }
            if chains.failedStep == i { Label("This step failed", systemImage: "xmark.octagon").font(DS.small).foregroundStyle(DS.red) }
        }
        .padding(Space.md)
        .background(DS.fill, in: RoundedRectangle(cornerRadius: DS.radiusControl, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: DS.radiusControl, style: .continuous).strokeBorder(running ? DS.accentFill : DS.stroke))
    }

    private func actionMenu(_ c: RecipeChain, _ i: Int, _ step: RecipeChain.Step, _ recipe: ComfyRecipe?) -> some View {
        Menu {
            recipeButtons { r in update { ch in
                ch.steps[i].action = .recipe
                ch.steps[i].recipe = r.name
                ch.steps[i].values = ch.steps[i].values.filter { k, _ in r.input(k) != nil }
                if ch.steps[i].values.isEmpty, let key = ["prompt", "caption", "style"].first(where: { r.input($0) != nil }) { ch.steps[i].values[key] = RecipeChain.promptToken }
                if r.lora == nil { ch.steps[i].loras = [] }
                if !(r.takesImage || r.takesAudio) { ch.steps[i].input = .none } else if ch.steps[i].input == .none { ch.steps[i].input = i == 0 ? .start : .previous }
            } }
            Section("On this Mac") {
                ForEach([RecipeChain.Action.lastFrame, .firstFrame, .joinVideos], id: \.self) { a in
                    Button { update { ch in
                        ch.steps[i].action = a
                        ch.steps[i].recipe = ""; ch.steps[i].values = [:]; ch.steps[i].loras = []
                        ch.steps[i].input = a == .joinVideos ? .none : (i == 0 ? .start : .previous)
                        ch.steps[i].post = nil
                    } } label: { Label(a.title, systemImage: a.symbol) }
                }
            }
            Section("Publish") {
                Button { update { ch in
                    ch.steps[i].action = .createPost
                    ch.steps[i].recipe = ""; ch.steps[i].values = [:]; ch.steps[i].loras = []
                    ch.steps[i].input = i == 0 ? .start : .previous
                    ch.steps[i].post = ch.steps[i].post ?? .init()
                } } label: { Label(RecipeChain.Action.createPost.title, systemImage: RecipeChain.Action.createPost.symbol) }
            }
            Section("Control") {
                Button { update { ch in
                    ch.steps[i].action = .wait
                    ch.steps[i].recipe = ""; ch.steps[i].values = [:]; ch.steps[i].loras = []
                    ch.steps[i].input = .previous
                    ch.steps[i].post = nil
                } } label: { Label(RecipeChain.Action.wait.title, systemImage: RecipeChain.Action.wait.symbol) }
            }
        } label: {
            Label(recipe.map { "\($0.category.title) · \($0.title)" } ?? (step.action == .recipe ? (step.recipe.isEmpty ? "Choose Recipe" : step.recipe) : step.action.title),
                  systemImage: recipe?.category.symbol ?? step.action.symbol)
                .font(DS.bodyMedium)
        }
        .menuStyle(.button).fixedSize()
        .help(recipe?.summary ?? "What this step does")
    }

    private func sourceMenu(_ c: RecipeChain, _ i: Int, _ step: RecipeChain.Step) -> some View {
        let label: String = switch step.input {
        case .none: "no file"
        case .start: "from the start file"
        case .previous: i == 0 ? "from — (nothing before)" : "from step \(i)"
        case .step(let n): "from step \(n)"
        }
        return Menu {
            Button("The step before") { update { $0.steps[i].input = .previous } }.disabled(i == 0)
            Button("The starting file") { update { $0.steps[i].input = .start } }
            if i > 1 {
                Section("An earlier step") {
                    ForEach(0..<(i - 1), id: \.self) { n in
                        Button("Step \(n + 1)") { update { $0.steps[i].input = .step(n + 1) } }
                    }
                }
            }
            Button("No file") { update { $0.steps[i].input = .none } }
        } label: { Text(label).font(DS.small) }
            .menuStyle(.button).fixedSize()
            .help("Which file this step uses")
    }

    @ViewBuilder
    private func stepInputs(_ c: RecipeChain, _ i: Int, _ step: RecipeChain.Step, _ r: ComfyRecipe) -> some View {
        let binding = { (name: String) in
            Binding<String>(get: { step.values[name] ?? "" }, set: { v in update { ch in
                if v.isEmpty { ch.steps[i].values[name] = nil } else { ch.steps[i].values[name] = v }
            } })
        }
        ForEach(r.inputs.filter { $0.type == .string }) { input in
            HStack(alignment: .firstTextBaseline, spacing: Space.sm) {
                Text(input.label).font(DS.small).foregroundStyle(DS.text2).frame(width: 88, alignment: .leading)
                TextField(input.isRequired ? "{{prompt}} or text" : RecipeRunner.text(input.defaultValue).isEmpty ? "optional" : RecipeRunner.text(input.defaultValue),
                          text: binding(input.name), axis: .vertical)
                    .textFieldStyle(.plain).font(DS.body).lineLimit(1...4)
                    .padding(.horizontal, Space.sm).padding(.vertical, Space.xs)
                    .background(DS.panel, in: RoundedRectangle(cornerRadius: DS.radiusControl, style: .continuous))
                    .disabled(c.isShared)
            }
        }
        let numeric = r.inputs.filter { $0.type != .string }
        if !numeric.isEmpty {
            FlowLayout(spacing: Space.sm) {
                ForEach(numeric) { input in
                    HStack(spacing: Space.xs) {
                        Text(input.label).foregroundStyle(DS.text2)
                        TextField(input.type == .seed ? "Random" : RecipeRunner.text(input.defaultValue), text: binding(input.name))
                            .textFieldStyle(.plain).font(DS.mono).frame(width: input.type == .seed ? 88 : 52)
                            .disabled(c.isShared)
                    }
                    .font(DS.small)
                    .padding(.horizontal, Space.sm).frame(height: 28)
                    .background(DS.panel, in: RoundedRectangle(cornerRadius: DS.radiusControl, style: .continuous))
                    .help(input.type == .seed ? "Empty: a new seed each run" : "Empty: the recipe's default, \(RecipeRunner.text(input.defaultValue))")
                }
            }
        }
        if let family = r.lora?.family {
            let choices = runner.catalog.loraChoices(for: r, installed: runner.installedLoras)
            FlowLayout(spacing: Space.sm) {
                ForEach(step.loras, id: \.name) { l in
                    HStack(spacing: Space.xs) {
                        Text(l.name).lineLimit(1).truncationMode(.middle).frame(maxWidth: 220)
                        Text(String(format: "%.2f", l.strength)).font(DS.mono).foregroundStyle(DS.text2)
                        Stepper("", value: Binding(get: { l.strength }, set: { v in update { ch in
                            if let k = ch.steps[i].loras.firstIndex(where: { $0.name == l.name }) { ch.steps[i].loras[k].strength = (v * 20).rounded() / 20 }
                        } }), in: 0...1.5, step: 0.05).labelsHidden()
                        Button { update { $0.steps[i].loras.removeAll { $0.name == l.name } } } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(DS.text3) }
                            .buttonStyle(.plain).help("Remove \(l.name)")
                    }
                    .font(DS.small).padding(.horizontal, Space.sm).frame(height: 28)
                    .background(DS.panel, in: RoundedRectangle(cornerRadius: DS.radiusControl, style: .continuous))
                }
                Menu {
                    if choices.isEmpty { Text("No \(family) LoRAs found") }
                    ForEach(choices, id: \.name) { ch in
                        Button(ch.name + (ch.verified ? "" : " (family unknown)")) { update { $0.steps[i].loras.append(.init(name: ch.name)) } }
                            .disabled(step.loras.contains { $0.name == ch.name })
                    }
                } label: { Label("LoRA", systemImage: "plus").font(DS.small) }
                    .menuStyle(.button).fixedSize().disabled(c.isShared)
            }
        }
    }

    /// A Create Post step: where it posts, its copy, and whether it waits in Needs Review or Draft.
    @ViewBuilder
    private func postEditor(_ c: RecipeChain, _ i: Int, _ step: RecipeChain.Step) -> some View {
        let post = step.post ?? .init()
        let set = { (change: @escaping (inout RecipeChain.PostSettings) -> Void) in
            update { ch in var p = ch.steps[i].post ?? .init(); change(&p); ch.steps[i].post = p }
        }
        Text("Makes a post with this file, like Composer, one version per platform. It waits in \(post.status == .draft ? "Drafts" : "Needs Review") until you approve and schedule it.")
            .font(DS.small).foregroundStyle(DS.text2)
        FlowLayout(spacing: Space.sm) {
            ForEach(ComposerModel.supportedPlatforms, id: \.self) { p in
                Chip(text: PlatformRegistry.spec(p)?.name ?? p.capitalized, selected: post.platforms.contains(p)) {
                    guard !c.isShared else { return }
                    set { s in if let k = s.platforms.firstIndex(of: p) { s.platforms.remove(at: k) } else { s.platforms.append(p) } }
                }
            }
        }
        ForEach([("Title", \RecipeChain.PostSettings.title), ("Caption", \RecipeChain.PostSettings.text)], id: \.0) { label, key in
            HStack(alignment: .firstTextBaseline, spacing: Space.sm) {
                Text(label).font(DS.small).foregroundStyle(DS.text2).frame(width: 88, alignment: .leading)
                TextField(label == "Title" ? "{{prompt}} or a title" : "Optional; {{prompt}} works here too",
                          text: Binding(get: { post[keyPath: key] }, set: { v in set { $0[keyPath: key] = v } }), axis: .vertical)
                    .textFieldStyle(.plain).font(DS.body).lineLimit(1...4)
                    .padding(.horizontal, Space.sm).padding(.vertical, Space.xs)
                    .background(DS.panel, in: RoundedRectangle(cornerRadius: DS.radiusControl, style: .continuous))
                    .disabled(c.isShared)
            }
        }
        HStack(spacing: Space.md) {
            PillPicker(options: RecipeChain.PostSettings.Status.allCases,
                       selection: Binding(get: { post.status }, set: { v in set { $0.status = v } })) { $0 == .draft ? "Draft" : "Needs Review" }
                .fixedSize().disabled(c.isShared)
            Toggle("Write copy with AI", isOn: Binding(get: { post.aiCopy }, set: { v in set { $0.aiCopy = v } }))
                .toggleStyle(SFToggleStyle()).fixedSize().disabled(c.isShared)
                .help(model.textProvider == nil ? "Set up an AI text provider in Connections to use this" : "Writes the title and caption with \(model.textProviderID.displayName)")
            Spacer()
        }
        if let ids = chains.posts[step.id], !ids.isEmpty {
            let pubs = ids.compactMap { id in (try? model.context.fetch(FetchDescriptor<Publication>(predicate: #Predicate { $0.uuid == id })))?.first }
            HStack(spacing: Space.sm) {
                Label("\(pubs.count) post\(pubs.count == 1 ? "" : "s") in \(pubs.first?.status.title ?? "Needs Review")", systemImage: "checkmark.circle")
                    .font(DS.small).foregroundStyle(DS.green)
                Spacer()
                Button("Open in Composer") {
                    if let itemID = pubs.first?.contentItemID,
                       let item = (try? model.context.fetch(FetchDescriptor<ContentItem>(predicate: #Predicate { $0.uuid == itemID })))?.first {
                        model.composer.open(contentItem: item, model: model)
                        model.page = .composer
                    }
                }
                .buttonStyle(SecondaryButtonStyle())
            }
        }
    }

    /// A Wait step: an optional note on what to check, and, while the run is paused here, Continue and Rerun.
    @ViewBuilder
    private func waitEditor(_ c: RecipeChain, _ i: Int, _ step: RecipeChain.Step, waiting: Bool) -> some View {
        let again = c.stepToRerun(before: i)
        Text(again.map { "Pauses the run after step \($0 + 1) so you can look at what it made. Continue goes on; Rerun Last Step runs step \($0 + 1) again and pauses here again." }
             ?? "Pauses the run so you can look at what the step before made.")
            .font(DS.small).foregroundStyle(DS.text2)
        HStack(alignment: .firstTextBaseline, spacing: Space.sm) {
            Text("Check").font(DS.small).foregroundStyle(DS.text2).frame(width: 88, alignment: .leading)
            TextField("Optional: what to look at, like hands and faces look right",
                      text: Binding(get: { step.note }, set: { v in update { $0.steps[i].note = v } }), axis: .vertical)
                .textFieldStyle(.plain).font(DS.body).lineLimit(1...3)
                .padding(.horizontal, Space.sm).padding(.vertical, Space.xs)
                .background(DS.panel, in: RoundedRectangle(cornerRadius: DS.radiusControl, style: .continuous))
                .disabled(c.isShared)
        }
        if waiting {
            HStack(spacing: Space.sm) {
                if !step.note.isEmpty { Label(step.note, systemImage: "eye").font(DS.small).foregroundStyle(DS.text) }
                Spacer()
                if let again {
                    Button { chains.rerunLastStep() } label: { Label("Rerun Step \(again + 1)", systemImage: "arrow.clockwise") }
                        .buttonStyle(SecondaryButtonStyle())
                        .help("Run step \(again + 1) again, then pause here again (Shift-Option-Command-Return)")
                }
                Button { chains.continueRun() } label: { Label("Continue", systemImage: "play.fill") }
                    .buttonStyle(PrimaryButtonStyle())
                    .help("Go on to the next step (Option-Command-Return)")
            }
        }
    }

    /// Recipes by category, ready ones first in each.
    @ViewBuilder
    private func recipeButtons(_ pick: @escaping (ComfyRecipe) -> Void) -> some View {
        ForEach(ComfyRecipe.Category.allCases) { cat in
            let list = runner.catalog.recipes.filter { $0.category == cat }
            if !list.isEmpty {
                Section(cat.title) {
                    ForEach(list) { r in
                        let problem = runner.readiness[r.name]
                        Button { pick(r) } label: {
                            Label("\(r.title) — \(r.summary)" + (problem == nil ? "" : " (not ready on this server)"),
                                  systemImage: problem == nil ? cat.symbol : "exclamationmark.triangle")
                        }
                    }
                }
            }
        }
    }

    private func addStepMenu(_ c: RecipeChain) -> some View {
        Menu {
            recipeButtons { r in update { $0.append(.recipe, recipe: r) } }
            Section("On this Mac") {
                ForEach([RecipeChain.Action.lastFrame, .firstFrame, .joinVideos], id: \.self) { a in
                    Button { update { $0.append(a) } } label: { Label(a.title, systemImage: a.symbol) }
                }
            }
            Section("Publish") {
                Button { update { $0.append(.createPost) } } label: {
                    Label("Create Post (Needs Review or Draft)", systemImage: RecipeChain.Action.createPost.symbol)
                }
            }
            Section("Control") {
                Button { update { $0.append(.wait) } } label: {
                    Label("Wait for Me (Continue or Rerun Last Step)", systemImage: RecipeChain.Action.wait.symbol)
                }
                .disabled(c.steps.isEmpty)
            }
        } label: { Label("Add Step", systemImage: "plus") }
            .menuStyle(.button).fixedSize()
            .help("Add a recipe, a step done on this Mac (last frame, join videos), a post made from the result, or a pause to check the result")
    }

    private func actions(_ c: RecipeChain) -> some View {
        let issues = c.issues(catalog: runner.catalog)
        return HStack(spacing: Space.sm) {
            if let w = chains.waitingStep, ai.running != nil {
                Label("Paused at step \(w + 1)", systemImage: "pause.circle.fill").font(DS.small).foregroundStyle(DS.accent)
            } else if issues.isEmpty {
                Label("Ready to run", systemImage: "checkmark.circle").font(DS.small).foregroundStyle(DS.green)
            } else {
                Text("\(issues.count) thing\(issues.count == 1 ? "" : "s") to fix").font(DS.small).foregroundStyle(DS.amber)
            }
            Spacer()
            if ai.running != nil { Button("Stop") { ai.cancel() }.buttonStyle(SecondaryButtonStyle()) }
            if let w = chains.waitingStep, ai.running != nil {
                if let again = c.stepToRerun(before: w) {
                    Button { chains.rerunLastStep() } label: { Label("Rerun Last Step", systemImage: "arrow.clockwise") }
                        .buttonStyle(SecondaryButtonStyle())
                        .help("Run step \(again + 1) again, then pause here again (Shift-Option-Command-Return)")
                }
                Button { chains.continueRun() } label: { Label("Continue", systemImage: "play.fill") }
                    .buttonStyle(PrimaryButtonStyle())
                    .help("Go on past the Wait step (Option-Command-Return)")
            }
            Button { chains.run(c, model: model, ai: ai) } label: { Label("Run Chain", systemImage: "play.fill") }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(ai.running != nil || !issues.isEmpty)
                .keyboardShortcut(.return, modifiers: .command)
                .help("Run every step in order (Command-Return)")
        }
    }

    // MARK: Chain files

    private func newChain(starter: Bool) {
        let c = starter ? RecipeChain.starter(catalog: runner.catalog) : RecipeChain(name: "New Chain")
        runner.chains.save(c)
        chains.selectedID = c.id
    }

    private func duplicate() {
        guard var c = chain else { return }
        c.id = UUID()
        c.name += " Copy"
        c.isShared = false
        runner.chains.save(c)
        chains.selectedID = c.id
    }

    private func importChains() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        var found: [RecipeChain] = []
        for url in panel.urls { if let d = try? Data(contentsOf: url) { found += RecipeChain.decodeFile(d) } }
        guard !found.isEmpty else { model.lastError = "No chains found in the chosen file."; return }
        for var c in found {
            if runner.chains.saved.contains(where: { $0.id == c.id }) { c.id = UUID() }
            runner.chains.save(c)
            chains.selectedID = c.id
        }
        model.log("Imported \(found.count) chain\(found.count == 1 ? "" : "s")", symbol: "link")
    }

    private func exportChain() {
        guard let c = chain else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "\(c.name).chain.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try c.encodedFile().write(to: url, options: .atomic) } catch { model.lastError = error.localizedDescription }
    }
}

// MARK: - Recipe source

/// Where recipes come from: a URL (the ComfyUI machine's recipe index, or any host), or a folder.
struct RecipeSourceBar: View {
    @Environment(AppModel.self) private var model
    @State private var address = RecipeRunner.sourceURL

    private var runner: RecipeRunner { model.aiStudio.recipes }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.sm) {
                Image(systemName: "network").foregroundStyle(DS.text3)
                TextField("Recipe index URL, like http://127.0.0.1:8188/recipes/index", text: $address)
                    .fieldStyle()
                    .onSubmit { load() }
                if runner.loadingSource {
                    ProgressView().controlSize(.small)
                } else {
                    Button(address == RecipeRunner.sourceURL && !address.isEmpty ? "Reload" : "Load") { load() }
                        .buttonStyle(SecondaryButtonStyle())
                        .help("Fetch the recipes (and any shared chains) from this address")
                }
                Menu {
                    if let comfy = URL(string: model.comfyURLString) {
                        Button("Use This ComfyUI Server") { address = ComfyRecipeSource.serverIndexURL(comfy: comfy).absoluteString; load() }
                    }
                    Button("Choose Recipes Folder…") { RecipeFolderPanel.run(model: model) }
                    Divider()
                    Button("Set Up a Recipe Book on ComfyUI…") { model.showRecipeBookGuide = true }
                    Button("Save Recipe Book Guide as Markdown…") { RecipeBookHelp.save(model: model) }
                    Divider()
                    if !RecipeRunner.folderPath.isEmpty { Button("Stop Using the Folder") { RecipeRunner.folderPath = ""; runner.reload() } }
                    if !address.isEmpty { Button("Clear URL") { address = ""; load() } }
                } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.button).menuIndicator(.hidden).fixedSize().help("More recipe sources")
            }
            HStack(spacing: Space.sm) {
                Text(runner.sourceSummary).font(DS.small).foregroundStyle(DS.text2)
                if let e = runner.indexError { Text(e).font(DS.small).foregroundStyle(DS.amber).textSelection(.enabled) }
            }
        }
    }

    private func load() {
        address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        RecipeRunner.sourceURL = address
        Task { await runner.refreshSource(model: model) }
    }
}
