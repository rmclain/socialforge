import Foundation

// ComfyUI recipes: API-format graphs plus the inputs an app may set, as written by the
// comfy-recipes project (recipes/*.json, loras.json). Unlike an imported workflow, a recipe
// says exactly where every value goes, so nothing is guessed from node types.
//
// This file ports comfy-recipes' reference client (comfyr.py: build, add_reference, add_loras).

/// One recipe: what it makes, the values it takes, and the graph it fills.
public struct ComfyRecipe: Sendable, Equatable, Identifiable {
    public enum ValueType: String, Sendable, Equatable { case string, int, float, seed }

    /// One named value and every `[node, input]` it is written to.
    public struct Input: Sendable, Equatable, Identifiable {
        public var name: String
        public var type: ValueType
        public var defaultValue: JSONValue?
        public var isRequired: Bool
        public var targets: [ComfyInputRef]
        public var id: String { name }

        /// "max_seconds" → "Max seconds".
        public var label: String {
            let words = name.replacingOccurrences(of: "_", with: " ")
            switch name {
            case "hff": return "Detail (HFF)"
            case "cfg": return "CFG"
            case "fps": return "Frames per second"
            default: return words.prefix(1).uppercased() + words.dropFirst()
            }
        }

        /// Long text (prompts, lyrics) gets a multi-line editor.
        public var isLongText: Bool { type == .string && ["prompt", "lyrics", "caption", "style", "negative"].contains(name) }
    }

    /// Where an uploaded file goes. `extra` ("flux" or "moss") allows more images as references.
    public struct FileSlot: Sendable, Equatable {
        public var target: ComfyInputRef
        public var extra: String?
    }

    /// User LoRAs of `family` are chained after node `after`.
    public struct LoraSlot: Sendable, Equatable {
        public var family: String
        public var after: String
    }

    public enum Category: String, Sendable, CaseIterable, Identifiable {
        case generate, edit, extract, remove, upscale, video, music, other
        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .generate: "Generate"
            case .edit: "Edit"
            case .extract: "Layers"
            case .remove: "Cut Out"
            case .upscale: "Upscale"
            case .video: "Video"
            case .music: "Music"
            case .other: "Other"
            }
        }
        public var symbol: String {
            switch self {
            case .generate: "sparkles"
            case .edit: "wand.and.stars"
            case .extract: "square.3.layers.3d"
            case .remove: "scissors"
            case .upscale: "arrow.up.left.and.arrow.down.right"
            case .video: "film"
            case .music: "music.note"
            case .other: "square.stack.3d.up"
            }
        }
    }

    public var name: String
    public var version: Int
    public var summary: String
    /// In display order: text first, then sizes and quality, the seed last.
    public var inputs: [Input]
    public var images: FileSlot?
    public var audio: FileSlot?
    public var lora: LoraSlot?
    public var graph: [String: JSONValue]
    public var id: String { name }

    public var category: Category {
        let first = String(name.split(separator: "-").first ?? "")
        // "img2img-zimage" reimagines an image: grouped with edits.
        return first == "img2img" ? .edit : Category(rawValue: first) ?? .other
    }

    /// "generate-klein" → "Klein", "video-ltx-image" → "LTX image".
    public var title: String {
        let rest = name.split(separator: "-").dropFirst().map(String.init)
        guard !rest.isEmpty else { return name }
        let known = ["ltx": "LTX", "wan": "Wan", "seedvr2": "SeedVR2", "minimax": "MiniMax", "moss": "MOSS", "klein": "Klein", "klein4b": "Klein 4B", "zimage": "Z-Image",
                     "youtube": "YouTube", "steppe": "Steppe", "alpha": "Transparent", "fast": "Fast 4×", "layer": "Layer",
                     "upscale": "and upscale", "background": "background", "lyrics": "Lyrics", "cover": "Cover", "image": "image"]
        return rest.map { known[$0] ?? $0 }.joined(separator: " ")
    }

    public var outputKind: ComfyOutputKind { ComfyWorkflow.outputKind(of: graph) }
    public var takesImage: Bool { images != nil }
    public var takesExtraImages: Bool { images?.extra != nil }
    public var takesAudio: Bool { audio != nil }
    public func input(_ name: String) -> Input? { inputs.first { $0.name == name } }

    // MARK: Parsing

    public enum ParseError: Error, Equatable, LocalizedError {
        case notJSON, missing(String), badInput(String), badTarget(String)

        public var errorDescription: String? {
            switch self {
            case .notJSON: "This file is not a recipe (it is not a JSON object)."
            case .missing(let key): "This recipe has no “\(key)”."
            case .badInput(let name): "The recipe input “\(name)” is not valid."
            case .badTarget(let what): "The recipe points \(what) at a node its graph does not have."
            }
        }
    }

    static let inputOrder = ["prompt", "caption", "style", "lyrics", "url", "negative", "start_seconds", "clip_seconds", "width", "height",
                             "megapixels", "scale", "seconds", "frames", "fps", "max_seconds", "steps", "cfg", "hff", "seed"]

    public static func parse(_ data: Data) throws(ParseError) -> ComfyRecipe {
        guard let root = (try? JSONDecoder().decode(JSONValue.self, from: data))?.objectValue else { throw .notJSON }
        guard let name = root["name"]?.stringValue, !name.isEmpty else { throw .missing("name") }
        guard let graph = root["graph"]?.objectValue, !graph.isEmpty else { throw .missing("graph") }

        func ref(_ value: JSONValue?) -> ComfyInputRef? {
            guard let a = value?.arrayValue, a.count == 2, let node = a[0].stringValue, let input = a[1].stringValue else { return nil }
            return ComfyInputRef(node: node, input: input)
        }
        func checked(_ r: ComfyInputRef, _ what: String) throws(ParseError) -> ComfyInputRef {
            guard graph[r.node]?.objectValue != nil else { throw .badTarget(what) }
            return r
        }

        var inputs: [Input] = []
        for (key, spec) in root["inputs"]?.objectValue ?? [:] {
            guard let s = spec.objectValue, let type = s["type"]?.stringValue.flatMap(ValueType.init(rawValue:)),
                  let to = s["to"]?.arrayValue, !to.isEmpty else { throw .badInput(key) }
            var targets: [ComfyInputRef] = []
            for t in to {
                guard let r = ref(t) else { throw .badInput(key) }
                targets.append(try checked(r, "“\(key)”"))
            }
            let required = s["required"] == .bool(true)
            inputs.append(Input(name: key, type: type, defaultValue: s["default"], isRequired: required, targets: targets))
        }
        inputs.sort { a, b in
            let x = inputOrder.firstIndex(of: a.name) ?? inputOrder.count - 1, y = inputOrder.firstIndex(of: b.name) ?? inputOrder.count - 1
            return x == y ? a.name < b.name : x < y
        }

        func slot(_ key: String) throws(ParseError) -> FileSlot? {
            guard let o = root[key]?.objectValue else { return nil }
            guard let r = ref(o["to"]) else { throw .badInput(key) }
            return FileSlot(target: try checked(r, "its \(key)"), extra: o["extra"]?.stringValue)
        }
        var lora: LoraSlot?
        if let l = root["lora"]?.objectValue {
            guard let family = l["family"]?.stringValue, let after = l["after"]?.stringValue else { throw .badInput("lora") }
            guard graph[after] != nil else { throw .badTarget("its LoRAs") }
            lora = LoraSlot(family: family, after: after)
        }
        return ComfyRecipe(name: name, version: Int(root["version"]?.numberValue ?? 1), summary: root["description"]?.stringValue ?? "",
                           inputs: inputs, images: try slot("images"), audio: try slot("audio"), lora: lora, graph: graph)
    }

    // MARK: Building

    /// A LoRA the user chose, and how strongly it applies.
    public struct LoraChoice: Sendable, Equatable, Hashable, Codable {
        public var name: String
        public var strength: Double
        public init(name: String, strength: Double = 1) { self.name = name; self.strength = strength }
    }

    public enum BuildError: Error, Equatable, LocalizedError {
        case unknownInput([String]), missingInput(String), badValue(String, String), needsImage, oneImageOnly, takesNoImage
        case needsAudio, takesNoAudio, takesNoLoras, wrongLoraFamily(String, String, String)

        public var errorDescription: String? {
            switch self {
            case .unknownInput(let names): "This recipe has no input called \(names.joined(separator: ", "))."
            case .missingInput(let name): "Fill in “\(name.replacingOccurrences(of: "_", with: " "))” first."
            case .badValue(let name, let value): "“\(value)” is not a valid value for \(name.replacingOccurrences(of: "_", with: " "))."
            case .needsImage: "This recipe needs an input image."
            case .oneImageOnly: "This recipe takes one image."
            case .takesNoImage: "This recipe takes no image."
            case .needsAudio: "This recipe needs an audio file."
            case .takesNoAudio: "This recipe takes no audio."
            case .takesNoLoras: "This recipe does not take LoRAs."
            case .wrongLoraFamily(let file, let family, let wanted): "\(file) is a \(family) LoRA; this recipe needs \(wanted)."
            }
        }
    }

    /// The graph to submit, and the value every input actually used (seeds included), to store with the result.
    ///
    /// - Parameters:
    ///   - values: input name → value. Text is converted to the input's type. Unset seeds are random.
    ///   - images: server names from `uploadImage`, the first is the main image, the rest references.
    ///   - audio: server name of an uploaded audio file.
    ///   - loras: chained in order after the recipe's LoRA node.
    ///   - catalog: LoRA file → family, from loras.json. A known family that does not match is refused.
    public func build(values: [String: String], images: [String] = [], audio: String? = nil, loras: [LoraChoice] = [],
                      catalog: [String: String] = [:], randomSeed: () -> Int = { Int.random(in: 0..<(1 << 32)) })
        throws(BuildError) -> (graph: [String: JSONValue], used: [String: JSONValue]) {
        var g = graph
        let unknown = Set(values.keys).subtracting(inputs.map(\.name))
        if !unknown.isEmpty { throw .unknownInput(unknown.sorted()) }

        var used: [String: JSONValue] = [:]
        for spec in inputs {
            let raw = values[spec.name]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let value: JSONValue
            if let raw, !raw.isEmpty || spec.type == .string {
                switch spec.type {
                case .string:
                    // A blank required text is still missing; a blank optional one is sent as written.
                    if raw.isEmpty && spec.isRequired { throw .missingInput(spec.name) }
                    value = .string(values[spec.name] ?? "")
                case .int, .seed:
                    guard let n = Int(raw) ?? Double(raw).flatMap({ $0.rounded() == $0 ? Int($0) : nil }) else { throw .badValue(spec.name, raw) }
                    value = .number(Double(n))
                case .float:
                    guard let n = Double(raw), n.isFinite else { throw .badValue(spec.name, raw) }
                    value = .number(n)
                }
            } else if spec.type == .seed {
                value = .number(Double(randomSeed()))
            } else if let d = spec.defaultValue {
                value = d
            } else {
                throw .missingInput(spec.name)
            }
            used[spec.name] = value
            for t in spec.targets { Self.set(&g, t, value) }
        }

        if let slot = self.images {
            guard let first = images.first else { throw .needsImage }
            if images.count > 1 && slot.extra == nil { throw .oneImageOnly }
            Self.set(&g, slot.target, .string(first))
            for (i, name) in images.dropFirst().enumerated() {
                Self.addReference(&g, index: i + 1, filename: name, style: slot.extra ?? "flux")
            }
        } else if !images.isEmpty {
            throw .takesNoImage
        }
        if let slot = self.audio {
            guard let audio else { throw .needsAudio }
            Self.set(&g, slot.target, .string(audio))
        } else if audio != nil {
            throw .takesNoAudio
        }
        if !loras.isEmpty {
            guard let lora else { throw .takesNoLoras }
            for l in loras {
                let family = catalog[l.name] ?? "unknown"
                if family != lora.family && family != "unknown" { throw .wrongLoraFamily(l.name, family, lora.family) }
            }
            Self.addLoras(&g, after: lora.after, loras)
        }
        return (g, used)
    }

    static func set(_ g: inout [String: JSONValue], _ ref: ComfyInputRef, _ value: JSONValue) {
        guard var node = g[ref.node]?.objectValue else { return }
        var ins = node["inputs"]?.objectValue ?? [:]
        ins[ref.input] = value
        node["inputs"] = .object(ins)
        g[ref.node] = .object(node)
    }

    static func link(_ id: String) -> JSONValue { .array([.string(id), .number(0)]) }
    static func node(_ cls: String, _ inputs: [String: JSONValue]) -> JSONValue { .object(["class_type": .string(cls), "inputs": .object(inputs)]) }

    /// One more reference image: loaded and scaled like the main one, then fed to MOSS's encoders,
    /// or VAE-encoded and chained into the guider's conditioning for FLUX.
    static func addReference(_ g: inout [String: JSONValue], index: Int, filename: String, style: String) {
        let scaled = "scaled\(index)"
        g["load\(index)"] = node("LoadImage", ["image": .string(filename)])
        var scaleInputs = ComfyWorkflow.inputs(g, "scaled")
        scaleInputs["image"] = link("load\(index)")
        g[scaled] = node("ImageScaleToTotalPixels", scaleInputs)
        if style == "moss" {
            for key in ["positive", "negative"] where g[key] != nil { set(&g, ComfyInputRef(node: key, input: "images.image_\(index)"), link(scaled)) }
        } else {
            g["encoded\(index)"] = node("VAEEncode", ["pixels": link(scaled), "vae": link("vae")])
            let conditioning = ComfyWorkflow.inputs(g, "guider")["conditioning"] ?? .null
            g["ref\(index)"] = node("ReferenceLatent", ["conditioning": conditioning, "latent": link("encoded\(index)")])
            set(&g, ComfyInputRef(node: "guider", input: "conditioning"), link("ref\(index)"))
        }
    }

    /// Chains LoRA loaders after `after`; everything that read `after` reads the end of the chain.
    public static func addLoras(_ g: inout [String: JSONValue], after: String, _ loras: [LoraChoice]) {
        let consumers = ComfyWorkflow.sortedIDs(g.keys).flatMap { id in
            ComfyWorkflow.inputs(g, id).compactMap { key, value in value == link(after) ? ComfyInputRef(node: id, input: key) : nil }
        }
        var last = after
        for (i, l) in loras.enumerated() {
            let id = "user_lora\(i)"
            g[id] = node("LoraLoaderModelOnly", ["model": link(last), "lora_name": .string(l.name), "strength_model": .number(l.strength)])
            last = id
        }
        for c in consumers { set(&g, c, link(last)) }
    }
}

// MARK: - Catalog

/// The recipes and LoRA families from one folder: a comfy-recipes checkout (recipes/*.json and loras.json)
/// or a flat folder of recipe files.
public struct ComfyRecipeCatalog: Sendable, Equatable {
    public var recipes: [ComfyRecipe]
    /// LoRA file → family (klein9b, klein4b, moss, system, unknown).
    public var loraFamilies: [String: String]
    /// Files that could not be read, with the reason.
    public var problems: [String]

    public init(recipes: [ComfyRecipe] = [], loraFamilies: [String: String] = [:], problems: [String] = []) {
        self.recipes = recipes; self.loraFamilies = loraFamilies; self.problems = problems
    }

    public static func load(from folder: URL) -> ComfyRecipeCatalog {
        let fm = FileManager.default
        let sub = folder.appending(path: "recipes", directoryHint: .isDirectory)
        var isDir: ObjCBool = false
        let dir = fm.fileExists(atPath: sub.path, isDirectory: &isDir) && isDir.boolValue ? sub : folder
        var catalog = ComfyRecipeCatalog()
        let files = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" && $0.lastPathComponent != "loras.json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for f in files {
            guard let data = try? Data(contentsOf: f) else { continue }
            do { catalog.recipes.append(try ComfyRecipe.parse(data)) } catch { catalog.problems.append("\(f.lastPathComponent): \(error.localizedDescription)") }
        }
        for candidate in [folder.appending(path: "loras.json"), dir.appending(path: "loras.json")] {
            if let data = try? Data(contentsOf: candidate), let obj = (try? JSONDecoder().decode(JSONValue.self, from: data))?.objectValue {
                catalog.loraFamilies = obj.compactMapValues(\.stringValue)
                break
            }
        }
        return catalog
    }

    /// Recipes from `overrides` replace those of the same name in `base`.
    public func merged(with overrides: ComfyRecipeCatalog) -> ComfyRecipeCatalog {
        let names = Set(overrides.recipes.map(\.name))
        let recipes = (recipes.filter { !names.contains($0.name) } + overrides.recipes).sorted { $0.name < $1.name }
        return ComfyRecipeCatalog(recipes: recipes, loraFamilies: loraFamilies.merging(overrides.loraFamilies) { _, new in new },
                                  problems: problems + overrides.problems)
    }

    /// Families the ComfyUI machine reported for its LoRAs, over these from loras.json.
    /// The server reads the files as they are now, so it wins; a loras.json entry is kept only where
    /// the server could not tell (unknown) or does not list the file, since that is a correction made by hand.
    public func withServerFamilies(_ server: [String: String]) -> ComfyRecipeCatalog {
        var c = self
        c.loraFamilies = server.merging(loraFamilies.filter { server[$0.key] == nil || server[$0.key] == "unknown" }) { _, hand in hand }
        return c
    }

    public func recipe(_ name: String) -> ComfyRecipe? { recipes.first { $0.name == name } }

    /// LoRAs a person may pick for this recipe: installed files whose family matches, then unverified ones.
    /// `system` files (parts of recipes) are never offered.
    public func loraChoices(for recipe: ComfyRecipe, installed: [String]) -> [(name: String, verified: Bool)] {
        guard let family = recipe.lora?.family else { return [] }
        let names = installed.isEmpty ? Array(loraFamilies.keys) : installed
        let matching = names.filter { loraFamilies[$0] == family }.sorted()
        let unknown = names.filter { (loraFamilies[$0] ?? "unknown") == "unknown" }.sorted()
        return matching.map { ($0, true) } + unknown.map { ($0, false) }
    }
}

// MARK: - Recipe helpers

public enum ComfyRecipeText {
    /// The extract recipes' wording for one object.
    public static func extractObject(_ description: String) -> String {
        "Extract the object described by the text, preserving fine details and transparency: \(description.trimmingCharacters(in: .whitespacesAndNewlines))"
    }

    /// The extract recipes' wording for a clean background.
    public static func extractBackground(removing things: String) -> String {
        var t = things.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasSuffix(".") { t.removeLast() }
        return "Extract the background only, removing \(t)."
    }

    /// MOSS edits can drop things nobody mentioned, so name what stays: "Keep the pitcher and apple unchanged."
    public static func withKeep(_ prompt: String, keep: String) -> String {
        let k = keep.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return prompt }
        var p = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !p.isEmpty, !".!?".contains(p.last!) { p += "." }
        let subject = k.lowercased().hasPrefix("the ") ? k : "the \(k)"
        return (p.isEmpty ? "" : p + " ") + "Keep \(subject) unchanged."
    }
}

extension ComfyWorkflow {
    /// What a graph makes, from its output nodes (preview nodes included, as recipes use them).
    public static func outputKind(of graph: [String: JSONValue]) -> ComfyOutputKind {
        let classes = Set(graph.values.compactMap { $0.objectValue?["class_type"]?.stringValue })
        if !classes.isDisjoint(with: videoOutputs) { return .video }
        if classes.contains(where: { $0.hasPrefix("SaveAudio") || $0 == "PreviewAudio" }) { return .audio }
        return .image
    }
}
