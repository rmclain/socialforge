import Foundation

// AI Studio's Image, Video, and Music tabs run recipes too: a person picks a model (an engine),
// and the recipe follows from what they attached (nothing, a reference image, or a source song).
// The tab's plain controls (prompt, size, length, lyrics, seed) are written to the recipe's own
// declared inputs, so the graph is never guessed from node types.

/// One model a simple tab offers, and the recipe it runs for each kind of input.
public struct ComfyEngine: Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    /// One line under the title in the menu.
    public var detail: String
    public var kind: ComfyOutputKind
    /// The recipe with no input file.
    public var textRecipe: String?
    /// The recipe when a reference image is attached (edit, reimagine, image to video).
    public var imageRecipe: String?
    /// The recipe when a source song is attached (cover).
    public var audioRecipe: String?

    public init(id: String, title: String, detail: String, kind: ComfyOutputKind,
                textRecipe: String?, imageRecipe: String? = nil, audioRecipe: String? = nil) {
        self.id = id; self.title = title; self.detail = detail; self.kind = kind
        self.textRecipe = textRecipe; self.imageRecipe = imageRecipe; self.audioRecipe = audioRecipe
    }

    /// The recipe for what is attached; nil when this engine cannot use it (for example a transparent PNG from a reference).
    public func recipeName(image: Bool, audio: Bool) -> String? {
        if audio { return audioRecipe }
        if image { return imageRecipe }
        return textRecipe
    }

    /// Every recipe this engine may run.
    public var recipeNames: [String] { [textRecipe, imageRecipe, audioRecipe].compactMap { $0 } }
}

public enum ComfyEngines {
    /// In menu order; the first one that is ready is the default.
    public static let all: [ComfyEngine] = [
        ComfyEngine(id: "klein9b", title: "FLUX.2 Klein 9B", detail: "Best quality · edits with a reference", kind: .image,
                    textRecipe: "generate-klein", imageRecipe: "edit-klein"),
        ComfyEngine(id: "klein4b", title: "FLUX.2 Klein 4B", detail: "Faster, lighter · edits with a reference", kind: .image,
                    textRecipe: "generate-klein4b", imageRecipe: "edit-klein4b"),
        ComfyEngine(id: "zimage", title: "Z-Image Turbo", detail: "Fast photoreal · reimagines a reference", kind: .image,
                    textRecipe: "generate-zimage", imageRecipe: "img2img-zimage"),
        ComfyEngine(id: "moss", title: "MOSS", detail: "Negative prompt and CFG · edits with a reference", kind: .image,
                    textRecipe: "generate-moss", imageRecipe: "edit-moss"),
        ComfyEngine(id: "alpha", title: "Transparent PNG", detail: "A subject with no background, ready to place", kind: .image,
                    textRecipe: "generate-alpha"),
        ComfyEngine(id: "ltx", title: "LTX-2.3", detail: "With sound · animates a reference image", kind: .video,
                    textRecipe: "video-ltx", imageRecipe: "video-ltx-image"),
        ComfyEngine(id: "wan", title: "Wan 2.2", detail: "Silent · animates a reference image", kind: .video,
                    textRecipe: "video-wan", imageRecipe: "video-wan-image"),
        ComfyEngine(id: "minimax", title: "MiniMax Music 3", detail: "Song from a description and lyrics", kind: .audio,
                    textRecipe: "music-minimax"),
        ComfyEngine(id: "yue", title: "YuE2", detail: "Song from a style and lyrics · covers a source song", kind: .audio,
                    textRecipe: "music-lyrics", audioRecipe: "music-cover"),
    ]

    /// The engines for a tab whose recipes this catalog has.
    public static func engines(for kind: ComfyOutputKind, in catalog: ComfyRecipeCatalog) -> [ComfyEngine] {
        all.filter { $0.kind == kind && $0.recipeNames.contains { catalog.recipe($0) != nil } }
    }

    public static func engine(_ id: String) -> ComfyEngine? { all.first { $0.id == id } }

    /// The chosen engine if it can run, else the first ready one, else the first one at all.
    public static func pick(_ chosen: String?, kind: ComfyOutputKind, catalog: ComfyRecipeCatalog, abilities: ComfyAbilities?) -> ComfyEngine? {
        let list = engines(for: kind, in: catalog)
        if let chosen, let e = list.first(where: { $0.id == chosen }) { return e }
        return list.first { e in e.textRecipe.map { abilities?.isReady($0) ?? true } ?? false } ?? list.first
    }

    /// The values a simple tab sets on a recipe, by the recipe's own input names. Inputs the tab has no
    /// control for keep the recipe's tuned defaults (steps, CFG, negative prompts, megapixels).
    ///
    /// - Parameters:
    ///   - text: the prompt; for music, the style or caption line.
    ///   - seconds: video length, or a song's maximum length.
    public static func values(for recipe: ComfyRecipe, text: String, lyrics: String? = nil, width: Int? = nil, height: Int? = nil,
                              seconds: Double? = nil, seed: Int? = nil) -> [String: String] {
        var v: [String: String] = [:]
        func put(_ name: String, _ value: String?) { if let value, recipe.input(name) != nil { v[name] = value } }
        // The main text goes to the first text input the recipe has.
        if let key = ["prompt", "caption", "style"].first(where: { recipe.input($0) != nil }) { v[key] = text }
        put("lyrics", lyrics)
        put("width", width.map(String.init))
        put("height", height.map(String.init))
        if let seconds {
            if recipe.outputKind == .audio {
                put("max_seconds", String(Int(seconds.rounded())))
            } else if recipe.input("seconds") != nil {
                put("seconds", String(max(1, Int(seconds.rounded()))))
            } else if recipe.input("frames") != nil {
                // Wan renders 24 frames a second, plus the first frame (121 frames is 5 s).
                put("frames", String(Int((seconds * 24).rounded()) + 1))
            }
        }
        put("seed", seed.map(String.init))
        return v
    }
}

// MARK: - What the server can do

/// What the connected ComfyUI can run, from one `/object_info` fetch: the recipes that would be
/// refused and why, plus the LoRAs installed for each recipe family.
public struct ComfyAbilities: Sendable, Equatable {
    public var server: String
    public var checkedAt: Date
    /// Recipe name → what the server lacks (missing nodes or model files). Absent = ready.
    public var blocked: [String: String]
    /// Recipe names checked.
    public var checked: [String]
    /// Node types the server has.
    public var nodeCount: Int
    /// LoRA family → installed files the catalog knows to be that family.
    public var lorasByFamily: [String: [String]]

    public init(server: String, checkedAt: Date = .now, blocked: [String: String] = [:], checked: [String] = [],
                nodeCount: Int = 0, lorasByFamily: [String: [String]] = [:]) {
        self.server = server; self.checkedAt = checkedAt; self.blocked = blocked; self.checked = checked
        self.nodeCount = nodeCount; self.lorasByFamily = lorasByFamily
    }

    public func isReady(_ recipe: String) -> Bool { blocked[recipe] == nil }
    public var readyCount: Int { checked.filter(isReady).count }

    /// Whether an engine can run for what is attached; the reason when it cannot.
    public func problem(_ engine: ComfyEngine, image: Bool, audio: Bool) -> String? {
        guard let name = engine.recipeName(image: image, audio: audio) else {
            return audio ? "\(engine.title) cannot cover a song." : "\(engine.title) cannot use a reference image."
        }
        return blocked[name]
    }

    /// Checks every recipe in the catalog against an `/object_info` answer.
    public static func check(_ catalog: ComfyRecipeCatalog, objectInfo: [String: JSONValue], installedLoras: [String] = [],
                             server: String, now: Date = .now) -> ComfyAbilities {
        var blocked: [String: String] = [:]
        for r in catalog.recipes {
            let v = ComfyUIClient.validate(r.graph, catalog: objectInfo)
            if !v.isValid { blocked[r.name] = describe(v) }
        }
        var loras: [String: [String]] = [:]
        for file in installedLoras {
            let family = catalog.loraFamilies[file] ?? "unknown"
            if family != "system" { loras[family, default: []].append(file) }
        }
        return ComfyAbilities(server: server, checkedAt: now, blocked: blocked, checked: catalog.recipes.map(\.name),
                              nodeCount: objectInfo.count, lorasByFamily: loras.mapValues { $0.sorted() })
    }

    public static func describe(_ v: ComfyWorkflowValidation) -> String {
        var parts: [String] = []
        if !v.missingNodes.isEmpty { parts.append("Missing nodes: \(v.missingNodes.joined(separator: ", "))") }
        if !v.missingModels.isEmpty { parts.append("Missing files: \(v.missingModels.joined(separator: ", "))") }
        return parts.joined(separator: " · ")
    }

    /// One line per tab: "Image: FLUX.2 Klein 9B, Z-Image Turbo · not ready: MOSS".
    public func summary(_ kind: ComfyOutputKind, catalog: ComfyRecipeCatalog) -> String {
        let list = ComfyEngines.engines(for: kind, in: catalog)
        let ready = list.filter { e in e.recipeNames.contains { catalog.recipe($0) != nil && isReady($0) } }.map(\.title)
        let notReady = list.map(\.title).filter { !ready.contains($0) }
        if list.isEmpty { return "No recipes" }
        return (ready.isEmpty ? "None ready" : ready.joined(separator: ", ")) + (notReady.isEmpty ? "" : " · not ready: " + notReady.joined(separator: ", "))
    }

    /// The tools beyond the three tabs (layers, cut out, upscale) that are ready.
    public func tools(catalog: ComfyRecipeCatalog) -> [String] {
        let cats: [ComfyRecipe.Category] = [.extract, .remove, .upscale]
        return cats.filter { c in catalog.recipes.contains { $0.category == c && isReady($0.name) } }.map(\.title)
    }
}
