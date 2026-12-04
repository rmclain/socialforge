import AppKit
import CryptoKit
import SwiftData
import SwiftUI
import UniformTypeIdentifiers
import SocialForgeKit

/// AI Studio › Recipes: runs comfy-recipes graphs (generate, edit, layers, upscale, video, music) on ComfyUI.
/// Recipes say where every value goes, so the form is built from the recipe and nothing is guessed.
@Observable
final class RecipeRunner {
    struct LayerObject: Identifiable, Equatable {
        var id = UUID()
        var name = ""
        var description = ""
    }

    var catalog = ComfyRecipeCatalog()
    /// Built-in recipes plus the chosen folder's, before the server's LoRA families are applied.
    private var baseCatalog = ComfyRecipeCatalog()
    /// LoRA file → family from the ComfyUI machine (GET /recipes/lora_families); nil when it has no such route.
    var serverLoraFamilies: [String: String]?
    var loaded = false
    /// LoRA files on the server (GET /models/loras); empty until loaded.
    var installedLoras: [String] = []
    var selectedName = "generate-klein"
    /// Values typed per recipe, so switching recipes keeps each one's edits.
    var values: [String: [String: String]] = [:]
    /// Library assets used as input: the first is the main image, the rest references.
    var imageIDs: [UUID] = []
    var audioID: UUID?
    var loras: [ComfyRecipe.LoraChoice] = []
    /// MOSS edits: what must stay as it is.
    var keep = ""
    var runs = 1
    /// Layers: split one image into several transparent layers, back to front.
    var splitLayers = true
    var layerBackground = ""
    var layerObjects: [LayerObject] = [LayerObject(name: "subject")]
    var upscaleLayers = false
    var lastLayerAssetIDs: [UUID] = []
    var checkReport: (ok: Bool, text: String)?
    /// The recipe last run, for Reroll.
    var lastRunName: String?
    /// Uploaded inputs per server and file hash, so rerolls do not upload again.
    private var uploads: [String: String] = [:]
    /// What the connected server can run (one /object_info fetch), or nil before the first check.
    var abilities: ComfyAbilities?
    var checkingAbilities = false
    /// Recipe name → why it cannot run on the connected server (missing nodes or models). Empty when all are ready.
    var readiness: [String: String] { abilities?.blocked ?? [:] }
    /// Source song from a link: downloaded on this Mac with yt-dlp, then used like any audio file.
    var sourceLink = ""
    var sourceStart = ""
    var sourceLength = ""
    var sourceProgress: Double?
    var sourceError: String?
    private var sourceTask: Task<Void, Never>?
    /// Jobs being collected after a restart, so each is watched once.
    private var recovering: Set<UUID> = []

    var recipe: ComfyRecipe? { catalog.recipe(selectedName) ?? catalog.recipes.first }
    var isLayerSplit: Bool { recipe?.category == .extract && splitLayers }

    // MARK: Loading

    /// Where the user keeps recipes (a comfy-recipes checkout or any folder of recipe files).
    /// The self-test and snapshots read APP_RECIPES instead, never the person's own setting.
    static var folderPath: String {
        get { Store.isOverridden ? ProcessInfo.processInfo.environment["APP_RECIPES"] ?? "" : UserDefaults.standard.string(forKey: "comfy.recipesFolder") ?? "" }
        set { if !Store.isOverridden { UserDefaults.standard.set(newValue, forKey: "comfy.recipesFolder") } }
    }

    /// A recipe index to load recipes from (the ComfyUI machine's /recipes/index, or any host). It wins over the folder.
    static var sourceURL: String {
        get { Store.isOverridden ? ProcessInfo.processInfo.environment["APP_RECIPES_URL"] ?? "" : UserDefaults.standard.string(forKey: "comfy.recipesURL") ?? "" }
        set { if !Store.isOverridden { UserDefaults.standard.set(newValue, forKey: "comfy.recipesURL") } }
    }

    /// What the recipe source last answered (also read from the offline copy at launch).
    var remote: ComfyRecipeIndex?
    var remoteLoadedAt: Date?
    var loadingSource = false
    /// Why the recipe source could not be read (the copy kept offline is used meanwhile).
    var indexError: String?
    /// Saved chains, plus the ones the recipe source shares.
    var chains = ChainLibrary()

    /// The offline copy of a source's index, so recipes stay when the server is off. Nil in the self-test and snapshots.
    static func cacheURL(for source: String) -> URL? {
        guard !Store.isOverridden, let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let key = SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined().prefix(16)
        return dir.appending(path: "SocialForge/recipe-index-\(key).json")
    }

    @MainActor
    func reload() {
        var c = ComfyRecipeCatalog()
        let path = Self.folderPath
        if !path.isEmpty { c = ComfyRecipeCatalog.load(from: URL(fileURLWithPath: path, isDirectory: true)) }
        if remote == nil, let url = URL(string: Self.sourceURL), let file = Self.cacheURL(for: Self.sourceURL),
           let data = try? Data(contentsOf: file) {
            // Synchronous at launch: the cached index has every recipe inlined, so nothing is fetched.
            remote = Self.parseCached(data, url: url)
            if let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate { remoteLoadedAt = date }
        }
        if let remote { c = c.merged(with: remote.catalog) }
        baseCatalog = c
        chains.shared = remote?.chains ?? []
        applyServerFamilies()
        loaded = true
        abilities = nil
    }

    static func parseCached(_ data: Data, url: URL) -> ComfyRecipeIndex? { try? ComfyRecipeSource.parseInline(data) }

    /// Loads recipes from the source URL and keeps an offline copy. Clearing the URL forgets them.
    @MainActor
    func refreshSource(model: AppModel) async {
        let text = Self.sourceURL.trimmingCharacters(in: .whitespacesAndNewlines)
        indexError = nil
        guard !text.isEmpty else {
            remote = nil; remoteLoadedAt = nil
            reload()
            return
        }
        guard let url = URL(string: text), !loadingSource else { if URL(string: text) == nil { indexError = ComfyRecipeSource.SourceError.badAddress.localizedDescription }; return }
        loadingSource = true
        defer { loadingSource = false }
        // The ComfyUI token goes only to the ComfyUI machine itself.
        let comfy = URL(string: model.comfyURLString)
        let token = comfy?.host == url.host && comfy?.port == url.port ? Keychain.read("comfy.token") : nil
        do {
            let index = try await ComfyRecipeSource.load(url, token: token)
            remote = index
            remoteLoadedAt = .now
            if let file = Self.cacheURL(for: text) {
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? index.normalized.write(to: file, options: .atomic)
            }
            reload()
            model.log("Loaded \(index.catalog.recipes.count) recipes" + (index.chains.isEmpty ? "" : " and \(index.chains.count) chains") + " from \(url.host ?? text)",
                      symbol: "square.stack.3d.up")
            await checkAll(model: model, force: true)
        } catch {
            indexError = error.localizedDescription + (remote == nil ? "" : " Using the copy from \(remoteLoadedAt?.formatted(date: .abbreviated, time: .shortened) ?? "earlier").")
        }
    }

    /// Fetches the source again when the copy is more than five minutes old, so edits on the server show up.
    @MainActor
    func refreshIfStale(model: AppModel) async {
        guard !Self.sourceURL.isEmpty, !loadingSource else { return }
        if let at = remoteLoadedAt, Date.now.timeIntervalSince(at) < 300 { return }
        await refreshSource(model: model)
    }

    /// Where the recipes come from, in one line.
    var sourceSummary: String {
        let n = catalog.recipes.count
        let count = "\(n) recipe\(n == 1 ? "" : "s")"
        if remote != nil, let host = URL(string: Self.sourceURL)?.host {
            let when = remoteLoadedAt.map { " · updated \($0.formatted(.relative(presentation: .named)))" } ?? ""
            return "\(count) from \(host)\(when)"
        }
        if !Self.folderPath.isEmpty { return "\(count) from \((Self.folderPath as NSString).abbreviatingWithTildeInPath)" }
        return "No recipe source yet"
    }

    @MainActor
    private func applyServerFamilies() {
        catalog = serverLoraFamilies.map(baseCatalog.withServerFamilies) ?? baseCatalog
    }

    /// Installed LoRAs and, when the server has the lora_families route, which model each one is for.
    @MainActor
    private func fetchLoras(_ client: ComfyUIClient) async {
        if let list = try? await client.loras() { installedLoras = list }
        // A server without the route clears what was known; a failed request keeps it.
        do { serverLoraFamilies = try await client.loraFamilies(); applyServerFamilies() } catch {}
    }

    @MainActor
    func loadIfNeeded() { if !loaded { reload() } }

    @MainActor
    func loadLoras(model: AppModel) async {
        guard let client = model.comfyClient else { return }
        await fetchLoras(client)
    }

    /// Checks every recipe against the server's nodes and models with one /object_info fetch,
    /// so every recipe menu (and the Image, Video, and Music model menus) can mark the ones that would be refused.
    /// Runs again when the server address changes, or when forced.
    @MainActor
    func checkAll(model: AppModel, force: Bool = false) async {
        loadIfNeeded()
        guard let client = model.comfyClient, !checkingAbilities else { return }
        let server = model.comfyURLString
        if !force && abilities?.server == server { return }
        checkingAbilities = true
        defer { checkingAbilities = false }
        guard let info = try? await client.objectInfo() else { return }
        await fetchLoras(client)
        abilities = ComfyAbilities.check(catalog, objectInfo: info, installedLoras: installedLoras, server: server)
    }

    // MARK: Values

    static func text(_ v: JSONValue?) -> String {
        switch v {
        case .string(let s): s
        case .number(let n): n.rounded() == n && abs(n) < 1e15 ? String(Int(n)) : String(n)
        case .bool(let b): b ? "true" : "false"
        default: ""
        }
    }

    func value(_ input: ComfyRecipe.Input) -> String {
        guard let r = recipe else { return "" }
        return values[r.name]?[input.name] ?? (input.type == .seed ? "" : Self.text(input.defaultValue))
    }

    func binding(_ input: ComfyRecipe.Input) -> Binding<String> {
        let name = recipe?.name ?? ""
        return Binding(get: { self.value(input) }, set: { self.values[name, default: [:]][input.name] = $0 })
    }

    func set(_ name: String, _ value: String) {
        guard let r = recipe else { return }
        values[r.name, default: [:]][name] = value
    }

    /// The values to build with, the MOSS keep line added to the prompt.
    func currentValues(for r: ComfyRecipe) -> [String: String] {
        var out: [String: String] = [:]
        for i in r.inputs { out[i.name] = values[r.name]?[i.name] ?? (i.type == .seed ? "" : Self.text(i.defaultValue)) }
        if r.lora?.family == "moss", r.category == .edit, let p = out["prompt"] { out["prompt"] = ComfyRecipeText.withKeep(p, keep: keep) }
        return out
    }

    /// Picks a recipe; an image or audio file already chosen stays when the new recipe takes one.
    @MainActor
    func select(_ name: String) {
        selectedName = name
        checkReport = nil
        guard let r = recipe else { return }
        if !r.takesImage { imageIDs = [] } else if !r.takesExtraImages, imageIDs.count > 1 { imageIDs = [imageIDs[0]] }
        if !r.takesAudio { audioID = nil }
        let allowed = Set(catalog.loraChoices(for: r, installed: installedLoras).map(\.name))
        loras.removeAll { !allowed.contains($0.name) }
    }

    /// A result or library file becomes the recipe's input, switching to a recipe that takes it when needed.
    @MainActor
    func useAsInput(_ a: MediaAsset) {
        loadIfNeeded()
        if a.kind == "audio" {
            if recipe?.takesAudio != true, catalog.recipe("music-cover") != nil { select("music-cover") }
            audioID = a.uuid
        } else if a.kind == "image" {
            if recipe?.takesImage != true { select(catalog.recipe("edit-klein") != nil ? "edit-klein" : catalog.recipes.first { $0.takesImage }?.name ?? selectedName) }
            imageIDs = [a.uuid]
        }
    }

    /// One click: the image goes through the remove-background recipe and the cutout joins the batch.
    @MainActor
    func removeBackground(_ a: MediaAsset, model: AppModel, ai: AIStudioModel) {
        loadIfNeeded()
        guard a.kind == "image", catalog.recipe("remove-background") != nil else { return }
        select("remove-background")
        imageIDs = [a.uuid]
        ai.mode = .recipes
        run(model: model, ai: ai)
    }

    /// The settings a recipe result was made with: recipe, every input (seed included), and LoRAs.
    /// Returns false when the asset was not made by a recipe this app has.
    @MainActor
    @discardableResult
    func restore(from a: MediaAsset) -> Bool {
        loadIfNeeded()
        guard let p = Self.provenance(of: a), let name = p["recipe"], let r = catalog.recipe(name) else { return false }
        select(name)
        if let json = p["inputs"], let used = (try? JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)))?.objectValue {
            for i in r.inputs { if let v = used[i.name] { values[name, default: [:]][i.name] = Self.text(v) } }
        }
        // The MOSS keep line is already part of the stored prompt.
        if r.lora?.family == "moss" { keep = "" }
        loras = (p["loras"] ?? "").split(separator: ",").compactMap { part in
            let s = part.trimmingCharacters(in: .whitespaces)
            guard let colon = s.lastIndex(of: ":"), let strength = Double(s[s.index(after: colon)...]) else { return nil }
            return ComfyRecipe.LoraChoice(name: String(s[..<colon]), strength: strength)
        }
        return true
    }

    static func provenance(of a: MediaAsset) -> [String: String]? {
        guard !a.provenanceJSON.isEmpty else { return nil }
        return try? JSONDecoder().decode([String: String].self, from: a.provenanceJSON)
    }

    // MARK: Source song from a link

    var sourceLinkURL: URL? { YouTubeAudio.link(sourceLink) }
    var canDownloadLocally: Bool { YouTubeAudio.locate("yt-dlp") != nil && YouTubeAudio.locate("ffmpeg") != nil }

    /// Downloads the link's audio as MP3 on this Mac, adds it to the library, and makes it the source song.
    @MainActor
    func downloadSource(model: AppModel) {
        sourceError = nil
        guard let url = sourceLinkURL else { sourceError = YouTubeAudio.Failure.notALink.localizedDescription; return }
        let start = Int(sourceStart.trimmingCharacters(in: .whitespaces)) ?? 0
        let length = Int(sourceLength.trimmingCharacters(in: .whitespaces)) ?? 0
        sourceProgress = 0
        sourceTask = Task { @MainActor in
            defer { sourceProgress = nil; sourceTask = nil }
            let folder = FileManager.default.temporaryDirectory.appending(path: "sf-source-\(UUID().uuidString)", directoryHint: .isDirectory)
            defer { try? FileManager.default.removeItem(at: folder) }
            do {
                let file = try await YouTubeAudio.download(url, start: start, length: length, to: folder) { p in
                    Task { @MainActor in if self.sourceProgress != nil { self.sourceProgress = p } }
                }
                let added = await model.importMedia([file])
                guard let a = added.first else { sourceError = "The downloaded file could not be added to the library."; return }
                a.title = file.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "_", with: " ")
                a.tags = Array(Set(a.tags + ["source", YouTubeAudio.isYouTube(url) ? "youtube" : "link"]))
                a.notes = "Source audio from \(url.absoluteString)" + (start > 0 || length > 0 ? " · from \(start) s" + (length > 0 ? " for \(length) s" : "") : "")
                try? model.context.save()
                audioID = a.uuid
                model.log("Downloaded source song \(a.title)", symbol: "music.note")
            } catch is CancellationError {
            } catch {
                sourceError = error.localizedDescription
            }
        }
    }

    @MainActor
    func cancelSourceDownload() { sourceTask?.cancel() }

    /// No yt-dlp here: the YouTube recipe downloads on the ComfyUI machine instead.
    @MainActor
    func useServerDownload() {
        guard catalog.recipe("music-youtube") != nil else { return }
        let link = sourceLink, lyrics = values[selectedName]?["lyrics"], style = values[selectedName]?["style"]
        select("music-youtube")
        set("url", link)
        if let s = Int(sourceStart) { set("start_seconds", "\(s)") }
        if let l = Int(sourceLength), l > 0 { set("clip_seconds", "\(l)") }
        if let lyrics { set("lyrics", lyrics) }
        if let style { set("style", style) }
    }

    // MARK: Running

    @MainActor
    func run(model: AppModel, ai: AIStudioModel, reroll: Bool = false) {
        guard ai.running == nil, model.workspaceID != nil, let recipe else { return }
        ai.lastError = nil
        guard model.comfyClient != nil else {
            ai.lastError = "Set the ComfyUI address in Settings › ComfyUI."
            return
        }
        if reroll { set("seed", String(Int.random(in: 0..<(1 << 32)))) }
        var vals = currentValues(for: recipe)

        // Layers run the extract recipe once per layer, with the same seed so they match.
        var plan: [(label: String, prompt: String)] = []
        var runRecipe = recipe
        if isLayerSplit {
            if !layerBackground.trimmingCharacters(in: .whitespaces).isEmpty {
                plan.append(("background", ComfyRecipeText.extractBackground(removing: layerBackground)))
            }
            for o in layerObjects where !o.description.trimmingCharacters(in: .whitespaces).isEmpty {
                let label = o.name.trimmingCharacters(in: .whitespaces)
                plan.append((label.isEmpty ? o.description : label, ComfyRecipeText.extractObject(o.description)))
            }
            guard !plan.isEmpty else { ai.lastError = "Describe at least one layer: the background to keep, or an object."; return }
            if upscaleLayers, let up = catalog.recipe("extract-upscale") { runRecipe = up }
            else if !upscaleLayers, let one = catalog.recipe("extract-layer") { runRecipe = one }
            if (vals["seed"] ?? "").isEmpty { vals["seed"] = String(Int.random(in: 0..<(1 << 32))) }
            vals = vals.filter { k, _ in runRecipe.input(k) != nil }
        }

        let images = imageIDs.compactMap { model.asset($0) }
        let audio = audioID.flatMap { model.asset($0) }
        let loras = self.loras
        // Refuse a bad form before anything is uploaded.
        do {
            var probe = vals
            if isLayerSplit { probe["prompt"] = plan[0].prompt }
            _ = try runRecipe.build(values: probe, images: images.map { _ in "probe" }, audio: audio.map { _ in "probe" },
                                    loras: loras, catalog: catalog.loraFamilies)
        } catch {
            ai.lastError = error.localizedDescription
            return
        }

        let kind = runRecipe.outputKind
        let mainText = vals["prompt"] ?? vals["caption"] ?? vals["style"] ?? vals["url"] ?? ""
        let steps: [(label: String?, values: [String: String])] = isLayerSplit
            ? plan.map { ($0.label, vals.merging(["prompt": $0.prompt]) { _, new in new }) }
            : (0..<(kind == .image ? runs : 1)).map { i in
                var v = vals
                if i > 0, let s = Int(v["seed"] ?? "") { v["seed"] = String(s + i) }
                return (nil, v)
            }
        lastRunName = recipe.name
        if isLayerSplit { lastLayerAssetIDs = [] }
        start(runRecipe, steps: steps, images: images, audio: audio, loras: loras,
              jobPrompt: isLayerSplit ? "Layers: " + plan.map(\.label).joined(separator: ", ") : (mainText.isEmpty ? runRecipe.title : mainText),
              isSplit: isLayerSplit, model: model, ai: ai)
    }

    /// Runs a recipe once per step (a batch, or one layer each), uploading inputs first, and adds every result
    /// to the library and the batch. The Image, Video, and Music tabs call this directly with their own values.
    @MainActor
    func start(_ runRecipe: ComfyRecipe, steps: [(label: String?, values: [String: String])], images: [MediaAsset], audio: MediaAsset?,
               loras: [ComfyRecipe.LoraChoice], jobPrompt: String, isSplit: Bool = false, extraProvenance: [String: String] = [:],
               model: AppModel, ai: AIStudioModel) {
        guard ai.running == nil, let ws = model.workspaceID, !steps.isEmpty else { return }
        guard let client = model.comfyClient else {
            ai.lastError = "Set the ComfyUI address in Settings › ComfyUI."
            return
        }
        ai.lastError = nil
        let catalog = self.catalog
        let kind = runRecipe.outputKind
        let job = AIJob(workspaceID: ws, provider: "ComfyUI", kind: kind.rawValue, prompt: jobPrompt)
        job.serverURL = model.comfyURLString
        job.workflowName = "\(runRecipe.name) v\(runRecipe.version)"
        job.modelName = runRecipe.name
        model.context.insert(job)
        try? model.context.save()
        ai.lastJobID = job.uuid
        ai.resultIDs = []

        let total = steps.count
        ai.progress = (0, total, 0, 0)
        ai.running = Task { @MainActor in
            defer { ai.running = nil; ai.progress = nil }
            do {
                let server = model.comfyURLString
                var imageNames: [String] = []
                for a in images { imageNames.append(try await upload(a, client: client, server: server)) }
                var audioName: String?
                if let audio { audioName = try await upload(audio, client: client, server: server) }
                var made = 0
                for (i, step) in steps.enumerated() {
                    try Task.checkCancellation()
                    let added = try await runOnce(runRecipe, values: step.values, imageNames: imageNames, audioName: audioName, loras: loras,
                                                  catalog: catalog, client: client, label: step.label, extraProvenance: extraProvenance,
                                                  model: model, job: job) { value, max in
                        ai.progress = (i, total, value, max)
                        job.progress = (Double(i) + Double(value) / Double(Swift.max(1, max))) / Double(total)
                    }
                    if isSplit { lastLayerAssetIDs += added.map(\.uuid) }
                    made += added.count
                    ai.progress = (i + 1, total, 0, 0)
                }
                job.status = "done"
                job.detail = isSplit ? "\(made) layer\(made == 1 ? "" : "s")" : "\(made) \(kind.noun)\(made == 1 ? "" : "s")"
                model.log("Recipe \(runRecipe.name) made \(job.detail)", symbol: runRecipe.category.symbol)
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

    /// Runs a recipe once with files already uploaded, and adds its results to the library and the batch.
    /// `progress` gets the sampler's step and step count.
    @MainActor
    func runOnce(_ recipe: ComfyRecipe, values: [String: String], imageNames: [String], audioName: String?, loras: [ComfyRecipe.LoraChoice],
                 catalog: ComfyRecipeCatalog, client: ComfyUIClient, label: String? = nil, extraProvenance: [String: String] = [:],
                 model: AppModel, job: AIJob, progress: @escaping @MainActor (Int, Int) -> Void) async throws -> [MediaAsset] {
        let (graph, used) = try recipe.build(values: values, images: imageNames, audio: audioName, loras: loras, catalog: catalog.loraFamilies)
        let seed = Int(used["seed"]?.numberValue ?? 0)
        job.seed = seed
        let clientID = UUID().uuidString
        let watcher = Task { @MainActor in
            for await p in client.progress(clientID: clientID) { progress(p.value, p.max) }
        }
        defer { watcher.cancel() }
        let jobUUID = job.uuid
        let files = try await client.runFiles(graph: graph, clientID: clientID,
                                              timeout: recipe.outputKind == .image ? .seconds(900) : .seconds(3600),
                                              onSubmitted: { pid in
                                                  Task { @MainActor in
                                                      let j = (try? model.context.fetch(FetchDescriptor<AIJob>(predicate: #Predicate { $0.uuid == jobUUID })))?.first
                                                      j?.remoteJobID = pid
                                                      try? model.context.save()
                                                  }
                                              })
        return try await importOutputs(files, recipe: recipe, used: used, loras: loras, seed: seed, label: label,
                                       extra: extraProvenance, model: model, job: job)
    }

    /// Uploads a library file into ComfyUI's input/app folder once per server.
    @MainActor
    func upload(_ a: MediaAsset, client: ComfyUIClient, server: String) async throws -> String {
        let key = "\(server)|\(a.sha256)"
        if let name = uploads[key] { return name }
        let data = try Data(contentsOf: a.storedURL)
        let ext = (a.filename as NSString).pathExtension.lowercased()
        let name = try await client.uploadImage(data, filename: "\(UUID().uuidString.lowercased()).\(ext.isEmpty ? "png" : ext)", subfolder: "app")
        uploads[key] = name
        return name
    }

    /// Downloads go straight into the library: ComfyUI clears image and audio results when it restarts.
    @MainActor
    private func importOutputs(_ files: [ComfyOutputFile], recipe: ComfyRecipe, used: [String: JSONValue], loras: [ComfyRecipe.LoraChoice],
                               seed: Int, label: String?, extra: [String: String] = [:], model: AppModel, job: AIJob,
                               showInBatch: Bool = true) async throws -> [MediaAsset] {
        let dir = FileManager.default.temporaryDirectory.appending(path: "sf-recipe-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let stem = (label ?? recipe.name).map { $0.isLetter || $0.isNumber ? $0 : "-" }
        var urls: [URL] = []
        for (i, f) in files.enumerated() {
            let ext = (f.filename as NSString).pathExtension.lowercased()
            let u = dir.appending(path: "\(String(stem))-\(seed)-\(i).\(ext.isEmpty ? "png" : ext)")
            try f.data.write(to: u)
            urls.append(u)
        }
        let added = await model.importMedia(urls)
        let inputs = String(decoding: (try? JSONEncoder().encode(JSONValue.object(used))) ?? Data(), as: UTF8.self)
        let provenance: [String: String] = [
            "provider": "ComfyUI", "recipe": recipe.name, "recipe_version": "\(recipe.version)", "inputs": inputs,
            "loras": loras.map { "\($0.name):\($0.strength)" }.joined(separator: ", "), "seed": "\(seed)",
            "job_id": job.uuid.uuidString, "remote_job_id": job.remoteJobID, "server": job.serverURL,
        ].merging(extra) { old, _ in old }
        let provenanceData = (try? JSONEncoder().encode(provenance)) ?? Data()
        let text = Self.text(used["prompt"] ?? used["caption"] ?? used["style"] ?? used["url"])
        for a in added {
            a.collection = switch recipe.category {
            case .extract: "AI layers"
            case .remove: "AI cutouts"
            case .upscale: "AI upscales"
            case .edit: "AI edits"
            case .video: "AI video"
            case .music: "AI music"
            default: "AI backgrounds"
            }
            if a.format == "psd" { a.collection = "AI layers" }  // a layered scene, like Extract's layers
            a.tags = ["ai", "comfyui", "recipe", recipe.name] + (label.map { [$0] } ?? [])
            if let label { a.title = label }
            a.notes = "ComfyUI · seed \(seed) · \(recipe.name) · \(text)"
            a.provenanceJSON = provenanceData
        }
        job.outputAssetIDs += added.map(\.uuid)
        if showInBatch { model.aiStudio.resultIDs += added.map(\.uuid) }
        try? model.context.save()
        return added
    }

    // MARK: Recovering jobs

    /// Recipe jobs still marked running from an earlier session (the app quit while ComfyUI worked):
    /// collects finished results, follows ones still queued, and marks lost ones failed.
    @MainActor
    func recoverJobs(model: AppModel, ai: AIStudioModel) async {
        loadIfNeeded()
        guard ai.running == nil, let client = model.comfyClient, let ws = model.workspaceID else { return }
        let server = model.comfyURLString
        let open = (try? model.context.fetch(FetchDescriptor<AIJob>(predicate: #Predicate { $0.status == "running" }))) ?? []
        for job in open where job.workspaceID == ws && job.provider == "ComfyUI" && !job.remoteJobID.isEmpty
            && job.serverURL == server && !recovering.contains(job.uuid) {
            if job.workflowName.hasPrefix(ChainRunner.jobPrefix) {
                // A chain cannot pick up where it stopped: its next steps needed this one's result in the app.
                job.status = "failed"
                job.detail = "SocialForge closed while the chain ran. Its finished steps are in the Media Library."
                job.finishedAt = .now
                try? model.context.save()
                continue
            }
            guard let name = job.workflowName.split(separator: " ").first.map(String.init), let recipe = catalog.recipe(name) else { continue }
            recovering.insert(job.uuid)
            let jobID = job.uuid
            Task { @MainActor in
                defer { recovering.remove(jobID) }
                let deadline = Date.now.addingTimeInterval(2 * 3600)
                while !Task.isCancelled {
                    let state: ComfyJobState
                    do { state = try await client.jobStatus(promptID: job.remoteJobID) } catch { return }  // server gone: try again next visit
                    switch state {
                    case .completed(let outputs):
                        do {
                            var files: [ComfyOutputFile] = []
                            for o in outputs { files.append(ComfyOutputFile(filename: o.filename, data: try await client.image(o))) }
                            let added = try await importOutputs(files, recipe: recipe, used: ["seed": .number(Double(job.seed))], loras: [],
                                                                seed: job.seed, label: nil, model: model, job: job, showInBatch: false)
                            job.status = "done"
                            job.detail = "\(added.count) \(recipe.outputKind.noun)\(added.count == 1 ? "" : "s"), collected after a restart"
                            model.log("Collected \(recipe.name) results finished while SocialForge was closed", symbol: recipe.category.symbol)
                        } catch {
                            job.status = "failed"
                            job.detail = "Finished on ComfyUI, but the download failed: \(error.localizedDescription)"
                        }
                    case .failed(let why):
                        job.status = "failed"; job.detail = why
                    case .notFound:
                        job.status = "failed"; job.detail = "ComfyUI no longer has this job (the server restarted, or it was canceled there)."
                    case .queued, .running:
                        if Date.now > deadline { return }
                        try? await Task.sleep(for: .seconds(5))
                        continue
                    }
                    job.finishedAt = .now
                    try? model.context.save()
                    return
                }
            }
        }
    }

    /// The layers just made, stacked back to front in a new design at their own size.
    @MainActor
    func openLayersInStudio(model: AppModel) {
        let ids = lastLayerAssetIDs
        let assets = model.assets(ids).sorted { (ids.firstIndex(of: $0.uuid) ?? 0) < (ids.firstIndex(of: $1.uuid) ?? 0) }
        guard let first = assets.first, first.width > 0, first.height > 0 else { return }
        var doc = CreativeDocument(name: "Layers", width: first.width, height: first.height, background: RGBA(1, 1, 1, 0))
        doc.layers = assets.map {
            CreativeLayer(name: $0.title.isEmpty ? "Layer" : $0.title, x: 0, y: 0, width: Double(first.width), height: Double(first.height),
                          content: .image(ImageLayer(path: $0.storedPath, mode: .fill)))
        }
        model.studio.open(doc, designID: nil)
        model.page = .studio
    }

    /// Checks that the server has every node, model, and LoRA this recipe needs.
    @MainActor
    func check(model: AppModel) async {
        guard let client = model.comfyClient, let recipe else { checkReport = (false, "ComfyUI is not configured."); return }
        var graph = recipe.graph
        if let lora = recipe.lora, !loras.isEmpty { ComfyRecipe.addLoras(&graph, after: lora.after, loras) }
        do {
            let v = try await client.validateGraph(graph)
            if v.isValid {
                checkReport = (true, "“\(recipe.name)” is ready on ComfyUI: every node and model is installed.")
            } else {
                var parts: [String] = []
                if !v.missingNodes.isEmpty { parts.append("Missing nodes: \(v.missingNodes.joined(separator: ", "))") }
                if !v.missingModels.isEmpty { parts.append("Missing files: \(v.missingModels.joined(separator: ", "))") }
                checkReport = (false, parts.joined(separator: " · "))
            }
        } catch {
            checkReport = (false, error.localizedDescription)
        }
    }

    /// What the comfy-recipes testing found, shown under the recipe.
    static func tip(for r: ComfyRecipe) -> String? {
        switch r.category {
        case .edit where r.lora?.family == "moss":
            "MOSS edits can remove things you did not mention. Name what to keep below."
        case .extract:
            "Layers are redrawn, not cut out, and shadows are left behind. Glass and other see-through objects vary a lot by seed: use Reroll."
        case .video where r.name.contains("wan"):
            "LTX usually does better: Wan made short clips with little motion in testing."
        case .video:
            "Videos take minutes and wait behind other jobs on the server. Seconds × frames per second sets the length."
        case .music where r.name.contains("youtube"):
            "The download runs on the ComfyUI machine. Only use material you have the rights to. Max seconds is a hard cap."
        case .music:
            "Lyrics are always yours: mark sections with [Verse] and [Chorus]. Max seconds is a hard cap and can cut a song off."
        default:
            r.outputKind == .image && (r.name.contains("alpha") || r.category == .remove) ? "Makes a transparent PNG, ready to place over a design." : nil
        }
    }
}

// MARK: - Composer

struct RecipeComposer: View {
    @Environment(AppModel.self) private var model
    @State private var picking: PickKind?

    enum PickKind: String, Identifiable { case image, reference, audio; var id: String { rawValue } }

    private var ai: AIStudioModel { model.aiStudio }
    private var runner: RecipeRunner { model.aiStudio.recipes }

    var body: some View {
        @Bindable var ai = model.aiStudio
        @Bindable var runner = model.aiStudio.recipes
        VStack(alignment: .leading, spacing: Space.lg) {
            HStack {
                PillPicker(options: AIStudioModel.Mode.allCases, selection: $ai.mode) { $0.rawValue }.fixedSize()
                Spacer()
                recipeMenu
            }
            RecipeSourceBar()
            if let r = runner.recipe {
                header(r)
                if r.takesImage { imageWell(r) }
                if r.takesAudio { audioWell }
                if r.category == .extract {
                    Picker("", selection: $runner.splitLayers) {
                        Text("Split into layers").tag(true)
                        Text("One layer").tag(false)
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                }
                if runner.isLayerSplit { layerPlan } else { textInputs(r) }
                if r.lora?.family == "moss", r.category == .edit {
                    VStack(alignment: .leading, spacing: Space.xs) {
                        Text("Keep unchanged").font(DS.small).foregroundStyle(DS.text2)
                        TextField("the pitcher, the apple and the table", text: $runner.keep).fieldStyle()
                    }
                }
                numberInputs(r)
                if r.lora != nil { loraSection(r) }
                actions(r)
                if let report = runner.checkReport {
                    Text(report.text).font(DS.small).foregroundStyle(report.ok ? DS.green : DS.amber).textSelection(.enabled)
                }
                if !model.comfyState.isConnected {
                    Label("ComfyUI is not reachable at \(model.comfyURLString). Start it, or change the address in Settings › ComfyUI.",
                          systemImage: "exclamationmark.triangle").font(DS.small).foregroundStyle(DS.amber)
                }
                if let e = ai.lastError { Text(e).font(DS.small).foregroundStyle(DS.red).textSelection(.enabled) }
            } else {
                ContentUnavailableView {
                    Label("No Recipes Yet", systemImage: "square.stack.3d.up")
                } description: {
                    Text("SocialForge comes without recipes. Enter the URL of a recipe book above (your ComfyUI machine's /recipes/index once it has the SocialForge recipes extension), or choose a folder of recipe files.")
                } actions: {
                    Button("Set Up a Recipe Book…") { model.showRecipeBookGuide = true }.buttonStyle(SecondaryButtonStyle())
                }
            }
        }
        .card(padding: Space.xl)
        // Runs again when the server comes up, so LoRAs, readiness, and unfinished jobs are picked up then.
        .task(id: model.comfyState.isConnected) {
            runner.loadIfNeeded()
            await runner.refreshIfStale(model: model)
            guard model.comfyState.isConnected else { return }
            if runner.installedLoras.isEmpty { await runner.loadLoras(model: model) }
            await runner.recoverJobs(model: model, ai: ai)
            await runner.checkAll(model: model)
        }
        .sheet(item: $picking) { kind in
            RecipeMediaPicker(kind: kind == .audio ? "audio" : "image", multiple: kind == .reference) { picked in
                switch kind {
                case .image: if let first = picked.first { if runner.imageIDs.isEmpty { runner.imageIDs = [first] } else { runner.imageIDs[0] = first } }
                case .reference: runner.imageIDs += picked.filter { !runner.imageIDs.contains($0) }
                case .audio: runner.audioID = picked.first
                }
            }
        }
    }

    // MARK: Parts

    private var recipeMenu: some View {
        Menu {
            ForEach(ComfyRecipe.Category.allCases) { cat in
                let list = runner.catalog.recipes.filter { $0.category == cat }
                if !list.isEmpty {
                    Section(cat.title) {
                        ForEach(list) { r in
                            let problem = runner.readiness[r.name]
                            Button { runner.select(r.name) } label: {
                                Label("\(r.title) — \(r.summary)" + (problem == nil ? "" : " (not ready on this server)"),
                                      systemImage: r.name == runner.recipe?.name ? "checkmark" : problem == nil ? cat.symbol : "exclamationmark.triangle")
                            }
                            .help(problem ?? r.summary)
                        }
                    }
                }
            }
            Divider()
            Button("Reload Recipes") { runner.reload(); Task { await runner.refreshSource(model: model) } }
            Button("Choose Recipes Folder…") { RecipeFolderPanel.run(model: model) }
        } label: {
            HStack(spacing: Space.xs) {
                Text("Recipe").foregroundStyle(DS.text2)
                if let r = runner.recipe { Text("\(r.category.title) · \(r.title)").foregroundStyle(DS.text) }
            }
            .font(DS.body)
            .padding(.horizontal, Space.md).frame(height: 32)
            .background(DS.fill, in: RoundedRectangle(cornerRadius: DS.radiusControl, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: DS.radiusControl, style: .continuous).strokeBorder(DS.stroke))
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help("Choose a ComfyUI recipe")
    }

    private func header(_ r: ComfyRecipe) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.sm) {
                Image(systemName: r.category.symbol).foregroundStyle(DS.accent)
                Text(r.summary).font(DS.bodyMedium)
                Spacer()
                Text("\(r.name) v\(r.version)").font(DS.mono).foregroundStyle(DS.text3)
            }
            if let tip = RecipeRunner.tip(for: r) { Text(tip).font(DS.small).foregroundStyle(DS.text2) }
            if let problem = runner.readiness[r.name] {
                Label("Not ready on this server. \(problem)", systemImage: "exclamationmark.triangle")
                    .font(DS.small).foregroundStyle(DS.amber).textSelection(.enabled)
            }
        }
    }

    private func imageWell(_ r: ComfyRecipe) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text(r.takesExtraImages ? "Image and references" : "Image").font(DS.small).foregroundStyle(DS.text2)
            HStack(spacing: Space.sm) {
                ForEach(Array(runner.imageIDs.enumerated()), id: \.element) { i, id in
                    if let a = model.asset(id) {
                        Thumbnail(path: a.storedPath, maxPixel: 160)
                            .frame(width: 72, height: 72).clipShape(RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(i == 0 ? DS.accentFill : DS.stroke, lineWidth: i == 0 ? 2 : 1))
                            .overlay(alignment: .topTrailing) {
                                Button { runner.imageIDs.remove(at: i) } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(DS.text2) }
                                    .buttonStyle(.plain).padding(2).help("Remove")
                            }
                            .help(i == 0 ? "Main image: \(a.filename)" : "Reference \(i): \(a.filename)")
                    }
                }
                Button(runner.imageIDs.isEmpty ? "Choose Image…" : "Replace…") { picking = .image }.buttonStyle(SecondaryButtonStyle())
                if r.takesExtraImages && !runner.imageIDs.isEmpty {
                    Button("Add Reference…") { picking = .reference }.buttonStyle(SecondaryButtonStyle())
                        .help("More images the model may borrow from: a product, a person, a style")
                }
                if runner.imageIDs.isEmpty { Text("or drop an image here").font(DS.small).foregroundStyle(DS.text3) }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            Task { @MainActor in
                let added = await model.importMedia(urls.filter { MediaFormats.kind(of: $0) == .image })
                if runner.imageIDs.isEmpty || !r.takesExtraImages { runner.imageIDs = Array(added.prefix(1).map(\.uuid)) + (r.takesExtraImages ? Array(runner.imageIDs.dropFirst()) : []) }
                else { runner.imageIDs += added.map(\.uuid) }
            }
            return true
        }
    }

    private var audioWell: some View {
        @Bindable var runner = model.aiStudio.recipes
        return VStack(alignment: .leading, spacing: Space.sm) {
            Text("Source song").font(DS.small).foregroundStyle(DS.text2)
            HStack(spacing: Space.sm) {
                if let a = runner.audioID.flatMap({ model.asset($0) }) {
                    Label(a.title.isEmpty ? a.filename : a.title, systemImage: "music.note").font(DS.body).lineLimit(1).truncationMode(.middle)
                    Text(PostValidator.duration(a.duration)).font(DS.mono).foregroundStyle(DS.text3)
                }
                Button(runner.audioID == nil ? "Choose Audio…" : "Replace…") { picking = .audio }.buttonStyle(SecondaryButtonStyle())
                if runner.audioID == nil { Text("or drop a song here").font(DS.small).foregroundStyle(DS.text3) }
            }
            if let a = runner.audioID.flatMap({ model.asset($0) }) {
                // Listen before spending minutes on a cover.
                MediaPlayer(url: a.storedURL).frame(height: 48).frame(maxWidth: 520)
            }
            // A link instead of a file: yt-dlp fetches the audio here, as MP3, into the library.
            HStack(spacing: Space.sm) {
                Image(systemName: "link").foregroundStyle(DS.text3)
                TextField("Or paste a YouTube link: https://www.youtube.com/watch?v=…", text: $runner.sourceLink)
                    .fieldStyle()
                    .onSubmit { if runner.sourceProgress == nil { runner.downloadSource(model: model) } }
                TextField("Start (s)", text: $runner.sourceStart).fieldStyle().frame(width: 72).help("Start at this many seconds (optional)")
                TextField("Length (s)", text: $runner.sourceLength).fieldStyle().frame(width: 80).help("Keep this many seconds (optional; empty keeps the rest)")
                if let p = runner.sourceProgress {
                    ProgressView(value: p).frame(width: 80)
                    Button("Stop") { runner.cancelSourceDownload() }.buttonStyle(SecondaryButtonStyle())
                } else {
                    Button("Get MP3") { runner.downloadSource(model: model) }
                        .buttonStyle(SecondaryButtonStyle())
                        .disabled(runner.sourceLinkURL == nil)
                        .help("Downloads the audio on this Mac with yt-dlp and ffmpeg and adds it to the Media Library")
                }
            }
            if let e = runner.sourceError {
                HStack(spacing: Space.sm) {
                    Text(e).font(DS.small).foregroundStyle(DS.red).textSelection(.enabled)
                    if !runner.canDownloadLocally, runner.catalog.recipe("music-youtube") != nil, runner.sourceLinkURL != nil {
                        Button("Download on ComfyUI Instead") { runner.useServerDownload() }.buttonStyle(LinkButtonStyle())
                    }
                }
            } else if !runner.canDownloadLocally {
                Text("Links need yt-dlp and ffmpeg on this Mac (brew install yt-dlp ffmpeg deno; deno helps with YouTube), or use the YouTube recipe, which downloads on the ComfyUI machine.")
                    .font(DS.small).foregroundStyle(DS.text3)
            }
            Text("The cover keeps this song's melody in the new style. Lyrics are not transcribed: type them below. Only use songs you have the rights to.")
                .font(DS.small).foregroundStyle(DS.text3)
        }
        .dropDestination(for: URL.self) { urls, _ in
            let songs = urls.filter { MediaFormats.kind(of: $0) == .audio }
            guard !songs.isEmpty else { return false }
            Task { @MainActor in
                if let a = await model.importMedia(Array(songs.prefix(1))).first { runner.audioID = a.uuid }
            }
            return true
        }
    }

    @ViewBuilder
    private func textInputs(_ r: ComfyRecipe) -> some View {
        ForEach(r.inputs.filter { $0.type == .string }) { input in
            VStack(alignment: .leading, spacing: Space.xs) {
                HStack {
                    Text(input.label + (input.isRequired ? "" : " (optional)")).font(DS.small).foregroundStyle(DS.text2)
                    Spacer()
                    if r.category == .extract && input.name == "prompt" {
                        Button("Object Wording") { runner.set("prompt", ComfyRecipeText.extractObject(runner.value(input))) }.buttonStyle(LinkButtonStyle())
                        Button("Background Wording") { runner.set("prompt", ComfyRecipeText.extractBackground(removing: runner.value(input))) }.buttonStyle(LinkButtonStyle())
                    }
                }
                if input.name == "lyrics" {
                    TextEditor(text: runner.binding(input)).font(DS.mono).frame(minHeight: 96, maxHeight: 180)
                        .scrollContentBackground(.hidden).padding(Space.sm)
                        .background(DS.fill, in: RoundedRectangle(cornerRadius: DS.radiusControl, style: .continuous))
                } else if input.isLongText {
                    TextField(placeholder(r, input), text: runner.binding(input), axis: .vertical)
                        .textFieldStyle(.plain).font(.system(size: input.name == "negative" ? 13 : 15)).lineLimit(input.name == "negative" ? 1...3 : 2...6)
                        .padding(Space.sm).background(DS.fill, in: RoundedRectangle(cornerRadius: DS.radiusControl, style: .continuous))
                } else {
                    TextField(placeholder(r, input), text: runner.binding(input)).fieldStyle()
                }
            }
        }
    }

    private func placeholder(_ r: ComfyRecipe, _ input: ComfyRecipe.Input) -> String {
        switch (r.category, input.name) {
        case (.edit, "prompt"): "Say what to change, like: make the apple green"
        case (.extract, "prompt"): "The object to lift out, then Object Wording"
        case (.video, "prompt"): "The shot: subject, motion, camera move, light, sound"
        case (.generate, "prompt"): "Describe the image: subject, setting, light, style"
        case (_, "url"): "https://www.youtube.com/watch?v=…"
        case (_, "style"), (_, "caption"): "Language, voice, genre, instruments, mood, tempo"
        default: input.label
        }
    }

    private var layerPlan: some View {
        @Bindable var runner = model.aiStudio.recipes
        return VStack(alignment: .leading, spacing: Space.sm) {
            Text("Layers, back to front").font(DS.small).foregroundStyle(DS.text2)
            HStack(spacing: Space.sm) {
                Text("Background").font(DS.body).frame(width: 96, alignment: .leading)
                TextField("removing… (the pitcher and apple); leave empty for no background layer", text: $runner.layerBackground).fieldStyle()
            }
            ForEach($runner.layerObjects) { $o in
                HStack(spacing: Space.sm) {
                    TextField("Name", text: $o.name).fieldStyle().frame(width: 96)
                    TextField("Describe the object: the blue pitcher", text: $o.description).fieldStyle()
                    Button { runner.layerObjects.removeAll { $0.id == o.id } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.plain).foregroundStyle(DS.text2).help("Remove this layer")
                }
            }
            HStack {
                Button { runner.layerObjects.append(.init()) } label: { Label("Add Object", systemImage: "plus") }.buttonStyle(SecondaryButtonStyle())
                Toggle("Upscale each layer 2×", isOn: $runner.upscaleLayers).toggleStyle(SFToggleStyle()).font(DS.body)
                    .disabled(runner.catalog.recipe("extract-upscale") == nil)
                Spacer()
            }
            Text("Each layer is a full-size transparent PNG at about 1 megapixel, so the layers stack exactly.").font(DS.small).foregroundStyle(DS.text3)
        }
    }

    private func numberInputs(_ r: ComfyRecipe) -> some View {
        let numeric = r.inputs.filter { $0.type != .string }
        let hasSize = r.input("width") != nil && r.input("height") != nil
        return FlowLayout(spacing: Space.sm) {
            if hasSize {
                let sizes = r.outputKind == .video ? AIStudioModel.videoAspects + [("16:9 HD", 1280, 720), ("9:16 HD", 720, 1280)] : AIStudioModel.aspects
                Menu {
                    ForEach(sizes, id: \.0) { s in Button("\(s.0) · \(s.1) × \(s.2)") { runner.set("width", "\(s.1)"); runner.set("height", "\(s.2)") } }
                } label: { field("Size", "\(runner.value(r.input("width")!)) × \(runner.value(r.input("height")!))") }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            }
            ForEach(numeric.filter { !(hasSize && ($0.name == "width" || $0.name == "height")) }) { input in
                HStack(spacing: Space.xs) {
                    Text(input.label).foregroundStyle(DS.text2)
                    TextField(input.type == .seed ? "Random" : RecipeRunner.text(input.defaultValue), text: runner.binding(input))
                        .textFieldStyle(.plain).font(DS.mono).frame(width: input.type == .seed ? 96 : 56)
                    if input.type == .seed {
                        Button { runner.set("seed", String(Int.random(in: 0..<(1 << 32)))) } label: { Image(systemName: "dice") }
                            .buttonStyle(.plain).help("Pick a seed")
                        if !runner.value(input).isEmpty {
                            Button { runner.set("seed", "") } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(DS.text3) }
                                .buttonStyle(.plain).help("Random each run")
                        }
                    }
                }
                .font(DS.body)
                .padding(.horizontal, Space.md).frame(height: 32)
                .background(DS.fill, in: RoundedRectangle(cornerRadius: DS.radiusControl, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: DS.radiusControl, style: .continuous).strokeBorder(DS.stroke))
                .help(input.type == .seed ? "Leave empty for a new seed each run; every result records the seed it used" : "Default \(RecipeRunner.text(input.defaultValue))")
            }
            if r.outputKind == .image && !runner.isLayerSplit {
                Menu { ForEach([1, 2, 4], id: \.self) { n in Button("\(n)") { runner.runs = n } } } label: { field("Runs", "\(runner.runs)") }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .help("Run several seeds in a row (a set seed counts up)")
            }
        }
    }

    private func field(_ key: String, _ value: String) -> some View {
        HStack(spacing: Space.xs) {
            Text(key).foregroundStyle(DS.text2)
            Text(value).foregroundStyle(DS.text)
        }
        .font(DS.body)
        .padding(.horizontal, Space.md).frame(height: 32)
        .background(DS.fill, in: RoundedRectangle(cornerRadius: DS.radiusControl, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: DS.radiusControl, style: .continuous).strokeBorder(DS.stroke))
    }

    private func loraSection(_ r: ComfyRecipe) -> some View {
        @Bindable var runner = model.aiStudio.recipes
        let choices = runner.catalog.loraChoices(for: r, installed: runner.installedLoras)
        return VStack(alignment: .leading, spacing: Space.xs) {
            HStack {
                Text("LoRAs (\(r.lora?.family ?? ""))").font(DS.small).foregroundStyle(DS.text2)
                Spacer()
                Menu {
                    let verified = choices.filter(\.verified), unverified = choices.filter { !$0.verified }
                    if choices.isEmpty { Text("No \(r.lora?.family ?? "") LoRAs found") }
                    ForEach(verified, id: \.name) { c in Button(c.name) { runner.loras.append(.init(name: c.name)) }.disabled(runner.loras.contains { $0.name == c.name }) }
                    if !unverified.isEmpty {
                        Section("Family unknown") {
                            ForEach(unverified, id: \.name) { c in Button(c.name) { runner.loras.append(.init(name: c.name)) }.disabled(runner.loras.contains { $0.name == c.name }) }
                        }
                    }
                    Divider()
                    Button("Reload from ComfyUI") { Task { await runner.loadLoras(model: model) } }
                } label: { Label("Add LoRA", systemImage: "plus") }
                    .menuStyle(.button).fixedSize()
                    .help("Only LoRAs for this recipe's model family are offered; ones of unknown family are listed apart")
            }
            // Rows are keyed by name, not by index, so removing one never reads a row that is gone.
            ForEach(runner.loras, id: \.name) { l in
                let name = l.name
                HStack(spacing: Space.sm) {
                    Text(name).font(DS.body).lineLimit(1).truncationMode(.middle)
                    if runner.catalog.loraFamilies[name] == nil { Text("unverified").font(DS.caption).foregroundStyle(DS.amber) }
                    Spacer()
                    Slider(value: Binding(get: { runner.loras.first { $0.name == name }?.strength ?? l.strength },
                                          set: { v in if let i = runner.loras.firstIndex(where: { $0.name == name }) { runner.loras[i].strength = v } }),
                           in: 0...1.5, step: 0.05).frame(width: 140)
                    Text(String(format: "%.2f", l.strength)).font(DS.mono).frame(width: 40)
                    Button { runner.loras.removeAll { $0.name == name } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.plain).foregroundStyle(DS.text2).help("Remove \(name)")
                }
            }
        }
    }

    private func actions(_ r: ComfyRecipe) -> some View {
        HStack(spacing: Space.sm) {
            Button("Check Recipe") { Task { await runner.check(model: model); await runner.checkAll(model: model, force: true) } }
                .buttonStyle(SecondaryButtonStyle()).disabled(!model.comfyState.isConnected)
                .help("Checks that ComfyUI has every node, model, and LoRA this recipe uses")
            if runner.isLayerSplit, !runner.lastLayerAssetIDs.isEmpty, ai.running == nil {
                Button("Open as Layers in Creative Studio") { runner.openLayersInStudio(model: model) }.buttonStyle(SecondaryButtonStyle())
            }
            Spacer()
            if ai.running != nil { Button("Stop") { ai.cancel() }.buttonStyle(SecondaryButtonStyle()) }
            Button("Reroll") { runner.run(model: model, ai: ai, reroll: true) }
                .buttonStyle(SecondaryButtonStyle())
                .disabled(ai.running != nil || runner.lastRunName != r.name || !model.comfyState.isConnected)
                .keyboardShortcut(.return, modifiers: [.command, .shift])
                .help("Run again with a new seed (Shift-Command-Return)")
            Button { runner.run(model: model, ai: ai) } label: { Label(runner.isLayerSplit ? "Make Layers" : "Run", systemImage: r.category.symbol) }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(ai.running != nil || !model.comfyState.isConnected)
                .keyboardShortcut(.return, modifiers: .command)
                .help("Run on ComfyUI (Command-Return)")
        }
    }
}

// MARK: - Picker

/// Chooses library images or audio for a recipe.
struct RecipeMediaPicker: View {
    let kind: String
    let multiple: Bool
    let onPick: ([UUID]) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \MediaAsset.importedAt, order: .reverse) private var allAssets: [MediaAsset]
    @State private var query = ""
    @State private var chosen: [UUID] = []

    private var mine: [MediaAsset] {
        allAssets.filter {
            $0.workspaceID == model.workspaceID && $0.kind == kind && !$0.isArchived
                && (query.isEmpty || $0.filename.localizedCaseInsensitiveContains(query) || $0.title.localizedCaseInsensitiveContains(query))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            HStack {
                Text(kind == "audio" ? "Choose Audio" : multiple ? "Choose References" : "Choose Image").font(DS.display(22))
                Spacer()
                TextField("Search library", text: $query).fieldStyle().frame(width: 220)
            }
            if mine.isEmpty {
                ContentUnavailableView("Nothing Here Yet", systemImage: kind == "audio" ? "music.note" : "photo",
                                       description: Text("Import \(kind == "audio" ? "a song" : "images") into the Media Library, or choose a file."))
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: Space.md)], spacing: Space.md) {
                        ForEach(mine) { a in
                            let on = chosen.contains(a.uuid)
                            Button {
                                if multiple { if on { chosen.removeAll { $0 == a.uuid } } else { chosen.append(a.uuid) } } else { chosen = [a.uuid] }
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Group {
                                        if kind == "audio" {
                                            Image(systemName: "waveform").font(.system(size: 28)).foregroundStyle(DS.text2)
                                                .frame(maxWidth: .infinity, maxHeight: .infinity).background(DS.fill)
                                        } else {
                                            Thumbnail(path: a.storedPath, maxPixel: 240)
                                        }
                                    }
                                    .aspectRatio(1, contentMode: .fit)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(on ? DS.accentFill : .clear, lineWidth: 2))
                                    Text(a.title.isEmpty ? a.filename : a.title).font(DS.caption).lineLimit(1)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            HStack {
                Button("Choose File…") { chooseFile() }.buttonStyle(SecondaryButtonStyle())
                Spacer()
                Button("Cancel") { dismiss() }.buttonStyle(SecondaryButtonStyle()).keyboardShortcut(.cancelAction)
                Button("Use") { onPick(chosen); dismiss() }.buttonStyle(PrimaryButtonStyle()).disabled(chosen.isEmpty).keyboardShortcut(.defaultAction)
            }
        }
        .padding(Space.xl)
        .frame(width: 640, height: 480)
        .background(DS.panel)
        .noInitialFocus()
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = kind == "audio" ? [.audio] : [.image]
        panel.allowsMultipleSelection = multiple
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        Task { @MainActor in
            let added = await model.importMedia(urls)
            guard !added.isEmpty else { return }
            onPick(added.map(\.uuid))
            dismiss()
        }
    }
}

enum RecipeFolderPanel {
    /// Chooses a comfy-recipes checkout (or any folder of recipe files); its recipes and loras.json are used from then on.
    @MainActor
    static func run(model: AppModel) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "Choose a folder of recipe files (or one with recipes/ and loras.json). Recipes from a URL replace ones of the same name."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let found = ComfyRecipeCatalog.load(from: url)
        guard !found.recipes.isEmpty else {
            model.lastError = "No recipes found in \(url.lastPathComponent)." + (found.problems.isEmpty ? "" : " " + found.problems.joined(separator: "; "))
            return
        }
        RecipeRunner.folderPath = url.path
        model.aiStudio.recipes.reload()
        model.log("Using \(found.recipes.count) ComfyUI recipes from \(url.lastPathComponent)", symbol: "square.stack.3d.up")
    }
}
