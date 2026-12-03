import Foundation

// Chains: recipes run one after another, each step taking what an earlier step made, like an
// Automator workflow. Text to image → image to video → last frame → image to video → join.
// Chains are plain JSON, so they can be exported, shared, and served in a recipe index.

public struct RecipeChain: Codable, Sendable, Equatable, Identifiable {
    /// What a step does: run a recipe on ComfyUI, or a step done on this Mac.
    public enum Action: String, Codable, Sendable, CaseIterable {
        case recipe
        case lastFrame = "last_frame"
        case firstFrame = "first_frame"
        case joinVideos = "join_videos"
        /// Hands the file to the app's posting flow: a post per platform in Needs Review or Draft.
        case createPost = "create_post"
        /// Pauses the run until the person clicks Continue or Rerun Last Step. Passes on what the step before it made.
        case wait

        public var title: String {
            switch self {
            case .recipe: "Run Recipe"
            case .lastFrame: "Last Frame of Video"
            case .firstFrame: "First Frame of Video"
            case .joinVideos: "Join Videos"
            case .createPost: "Create Post"
            case .wait: "Wait for Me"
            }
        }
        public var symbol: String {
            switch self {
            case .recipe: "square.stack.3d.up"
            case .lastFrame: "forward.end"
            case .firstFrame: "backward.end"
            case .joinVideos: "film.stack"
            case .createPost: "square.and.pencil"
            case .wait: "pause.circle"
            }
        }
    }

    /// Where a step's input file comes from.
    public enum Source: Sendable, Equatable, Hashable, Codable {
        /// The step takes no file.
        case none
        /// What the step before it made.
        case previous
        /// The file chosen when the chain is run.
        case start
        /// What step n made (1-based, so hand-written chains read naturally).
        case step(Int)

        public init(from decoder: Decoder) throws {
            let s = try decoder.singleValueContainer().decode(String.self)
            self = Source(text: s) ?? .previous
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            try c.encode(text)
        }

        public init?(text: String) {
            switch text {
            case "none": self = .none
            case "previous": self = .previous
            case "start": self = .start
            default:
                guard text.hasPrefix("step:"), let n = Int(text.dropFirst(5)), n > 0 else { return nil }
                self = .step(n)
            }
        }

        public var text: String {
            switch self {
            case .none: "none"
            case .previous: "previous"
            case .start: "start"
            case .step(let n): "step:\(n)"
            }
        }
    }

    /// What a Create Post step makes: the same post Composer would, never approved by the chain.
    public struct PostSettings: Codable, Sendable, Equatable {
        /// Needs Review (the default) or Draft; approving and publishing stay with the person.
        public enum Status: String, Codable, Sendable, CaseIterable { case needsReview, draft }

        public var platforms: [String]
        /// `{{prompt}}` is replaced by the chain's prompt.
        public var title: String
        public var text: String
        /// Write the title and text with the AI text provider when it is set up (kept when it is not).
        public var aiCopy: Bool
        public var status: Status

        public init(platforms: [String] = ["instagram"], title: String = RecipeChain.promptToken, text: String = "",
                    aiCopy: Bool = false, status: Status = .needsReview) {
            self.platforms = platforms; self.title = title; self.text = text; self.aiCopy = aiCopy; self.status = status
        }

        enum CodingKeys: String, CodingKey { case platforms, title, text, aiCopy = "ai_copy", status }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            platforms = try c.decodeIfPresent([String].self, forKey: .platforms) ?? []
            title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
            text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
            aiCopy = try c.decodeIfPresent(Bool.self, forKey: .aiCopy) ?? false
            status = (try? c.decodeIfPresent(Status.self, forKey: .status)) ?? .needsReview
        }
    }

    public struct Step: Codable, Sendable, Equatable, Identifiable {
        public var id: UUID
        public var action: Action
        /// The recipe's name, for `.recipe`.
        public var recipe: String
        /// Input name → value. `{{prompt}}` is replaced by the chain's prompt when it runs.
        public var values: [String: String]
        public var loras: [ComfyRecipe.LoraChoice]
        public var input: Source
        /// For `.createPost`.
        public var post: PostSettings?
        /// For `.wait`: what to check before continuing, shown while the chain waits.
        public var note: String

        public init(id: UUID = UUID(), action: Action = .recipe, recipe: String = "", values: [String: String] = [:],
                    loras: [ComfyRecipe.LoraChoice] = [], input: Source = .previous, post: PostSettings? = nil, note: String = "") {
            self.id = id; self.action = action; self.recipe = recipe; self.values = values; self.loras = loras; self.input = input
            self.post = post ?? (action == .createPost ? PostSettings() : nil)
            self.note = note
        }

        enum CodingKeys: String, CodingKey { case id, action = "do", recipe, values, loras, input, post, note }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
            action = try c.decodeIfPresent(Action.self, forKey: .action) ?? .recipe
            recipe = try c.decodeIfPresent(String.self, forKey: .recipe) ?? ""
            values = try c.decodeIfPresent([String: String].self, forKey: .values) ?? [:]
            loras = try c.decodeIfPresent([ComfyRecipe.LoraChoice].self, forKey: .loras) ?? []
            input = try c.decodeIfPresent(Source.self, forKey: .input) ?? (action == .joinVideos ? .none : .previous)
            post = try c.decodeIfPresent(PostSettings.self, forKey: .post) ?? (action == .createPost ? PostSettings() : nil)
            note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id, forKey: .id)
            try c.encode(action, forKey: .action)
            if action == .recipe {
                try c.encode(recipe, forKey: .recipe)
                if !values.isEmpty { try c.encode(values, forKey: .values) }
                if !loras.isEmpty { try c.encode(loras, forKey: .loras) }
            }
            if action == .createPost { try c.encode(post ?? PostSettings(), forKey: .post) }
            if action == .wait, !note.isEmpty { try c.encode(note, forKey: .note) }
            try c.encode(input, forKey: .input)
        }
    }

    public var id: UUID
    public var name: String
    /// The text `{{prompt}}` stands for in every step.
    public var prompt: String
    public var steps: [Step]
    /// Came from the recipe source: shown, run, and duplicated, but not edited in place.
    public var isShared: Bool

    public init(id: UUID = UUID(), name: String, prompt: String = "", steps: [Step] = [], isShared: Bool = false) {
        self.id = id; self.name = name; self.prompt = prompt; self.steps = steps; self.isShared = isShared
    }

    enum CodingKeys: String, CodingKey { case id, name, prompt, steps }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Chain"
        prompt = try c.decodeIfPresent(String.self, forKey: .prompt) ?? ""
        steps = try c.decodeIfPresent([Step].self, forKey: .steps) ?? []
        isShared = false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(prompt, forKey: .prompt)
        try c.encode(steps, forKey: .steps)
    }

    public static let promptToken = "{{prompt}}"

    // MARK: Editing

    /// A new step that takes what the last step made, when the recipe can use it.
    public mutating func append(_ action: Action, recipe: ComfyRecipe? = nil) {
        var step = Step(action: action, recipe: recipe?.name ?? "", post: action == .createPost ? PostSettings() : nil)
        if action == .wait {
            step.input = .previous  // a wait passes on what the step before it made
        } else if let recipe {
            for key in ["prompt", "caption", "style"] where recipe.input(key) != nil { step.values[key] = Self.promptToken; break }
            step.input = recipe.takesImage || recipe.takesAudio ? (steps.isEmpty ? .start : .previous) : .none
        } else {
            step.input = action == .joinVideos ? .none : (steps.isEmpty ? .start : .previous)
        }
        steps.append(step)
    }

    /// Moves a step, keeping every `step:n` link pointed at the same step.
    public mutating func move(from: Int, to: Int) {
        guard steps.indices.contains(from), steps.indices.contains(to), from != to else { return }
        let ids = steps.map(\.id)
        let moved = steps.remove(at: from)
        steps.insert(moved, at: to)
        let number = Dictionary(uniqueKeysWithValues: steps.enumerated().map { ($1.id, $0 + 1) })
        remap { old in ids.indices.contains(old - 1) ? number[ids[old - 1]] : nil }
    }

    /// Removes a step; links to it fall back to the step before.
    public mutating func remove(at index: Int) {
        guard steps.indices.contains(index) else { return }
        let ids = steps.map(\.id)
        steps.remove(at: index)
        let number = Dictionary(uniqueKeysWithValues: steps.enumerated().map { ($1.id, $0 + 1) })
        remap { old in old - 1 == index || !ids.indices.contains(old - 1) ? nil : number[ids[old - 1]] }
    }

    private mutating func remap(_ newNumber: (Int) -> Int?) {
        for i in steps.indices {
            if case .step(let n) = steps[i].input {
                if let m = newNumber(n), m < i + 1 { steps[i].input = m == i ? .previous : .step(m) } else { steps[i].input = .previous }
            }
        }
    }

    // MARK: Checking

    /// The step index a source reads from, or nil for none and start.
    public func sourceIndex(of step: Int) -> Int? {
        switch steps[step].input {
        case .none, .start: nil
        case .previous: step > 0 ? step - 1 : nil
        case .step(let n): n - 1
        }
    }

    /// What a step makes.
    public func output(of index: Int, catalog: ComfyRecipeCatalog) -> ComfyOutputKind? {
        let s = steps[index]
        switch s.action {
        case .recipe: return catalog.recipe(s.recipe)?.outputKind
        case .lastFrame, .firstFrame: return .image
        case .joinVideos: return .video
        case .createPost: return needs(index, catalog: catalog)  // the posted file, for any step after it
        case .wait: return sourceIndex(of: index).flatMap { $0 < index ? output(of: $0, catalog: catalog) : nil }  // passed on
        }
    }

    /// The kind of file a step needs as its input, or nil when it takes none.
    public func needs(_ index: Int, catalog: ComfyRecipeCatalog) -> ComfyOutputKind? {
        let s = steps[index]
        switch s.action {
        case .recipe:
            guard let r = catalog.recipe(s.recipe) else { return nil }
            return r.takesImage ? .image : r.takesAudio ? .audio : nil
        case .lastFrame, .firstFrame: return .video
        case .joinVideos, .wait: return nil
        case .createPost:
            // An image or a video, whichever the step it reads made.
            let made = sourceIndex(of: index).flatMap { output(of: $0, catalog: catalog) }
            return made == .video ? .video : .image
        }
    }

    /// The kind of file to choose before running, or nil when the chain starts from text.
    public func startKind(catalog: ComfyRecipeCatalog) -> ComfyOutputKind? {
        steps.indices.first { steps[$0].input == .start && needs($0, catalog: catalog) != nil }.flatMap { needs($0, catalog: catalog) }
    }

    /// Indexes of the steps whose videos a Join step at `index` puts together, in order: every earlier recipe step that makes video.
    public func videosToJoin(before index: Int, catalog: ComfyRecipeCatalog) -> [Int] {
        (0..<index).filter { i in
            output(of: i, catalog: catalog) == .video && ![.joinVideos, .createPost, .wait].contains(steps[i].action)
        }
    }

    public struct Issue: Sendable, Equatable {
        /// The step (0-based), or nil for the whole chain.
        public var step: Int?
        public var message: String
    }

    /// Everything that would stop this chain, step by step. Empty when it can run.
    public func issues(catalog: ComfyRecipeCatalog) -> [Issue] {
        var out: [Issue] = []
        if steps.isEmpty { out.append(Issue(step: nil, message: "Add a step.")) }
        var startKind: ComfyOutputKind?
        for (i, s) in steps.enumerated() {
            func issue(_ m: String) { out.append(Issue(step: i, message: m)) }
            var recipe: ComfyRecipe?
            if s.action == .recipe {
                guard let r = catalog.recipe(s.recipe) else {
                    issue(s.recipe.isEmpty ? "Choose a recipe." : "The recipe “\(s.recipe)” is not in the recipe source.")
                    continue
                }
                recipe = r
                let unknown = Set(s.values.keys).subtracting(r.inputs.map(\.name))
                if !unknown.isEmpty { issue("“\(r.name)” has no input called \(unknown.sorted().joined(separator: ", ")).") }
                for input in r.inputs where input.isRequired && input.defaultValue == nil && input.type != .seed {
                    let v = (s.values[input.name] ?? "").replacingOccurrences(of: Self.promptToken, with: prompt)
                    if v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { issue("Fill in “\(input.label)”.") }
                }
                if !s.loras.isEmpty && r.lora == nil { issue("“\(r.name)” does not take LoRAs.") }
            }
            if s.action == .createPost {
                if (s.post?.platforms ?? []).isEmpty { issue("Choose at least one platform to post to.") }
                if let from = sourceIndex(of: i), output(of: from, catalog: catalog) == .audio {
                    issue("A track can't be posted on its own. Post a video or an image.")
                    continue
                }
            }
            if s.action == .wait {
                if stepToRerun(before: i) == nil { issue("A Wait step pauses after another step; move it below one.") }
                continue
            }
            if s.action == .joinVideos {
                if videosToJoin(before: i, catalog: catalog).count < 2 { issue("Join needs at least two video steps before it.") }
                continue
            }
            let need = needs(i, catalog: catalog)
            if s.input == .start, let need {
                if let k = startKind, k != need { issue("Steps that use the starting file must all take the same kind of file (\(k.noun)).") }
                startKind = need
                continue
            }
            guard let need else {
                if s.input != .none && s.action == .recipe { issue("“\(recipe?.name ?? s.recipe)” takes no file; set its input to None.") }
                continue
            }
            if case .step(let n) = s.input, n - 1 >= i || n < 1 { issue("A step can only use a step before it."); continue }
            guard s.input != .none, let from = sourceIndex(of: i) else {
                issue(s.input == .previous ? "The first step has nothing before it: use the starting file." : "This step needs \(need == .image ? "an image" : "a \(need.noun)").")
                continue
            }
            guard let made = output(of: from, catalog: catalog) else { continue }  // that step's own problem is listed there
            if made != need {
                let hint = made == .video && need == .image ? " Add a Last Frame step between them." : ""
                issue("Step \(from + 1) makes \(made == .image ? "an image" : "a \(made.noun)"), but this step needs \(need == .image ? "an image" : "a \(need.noun)").\(hint)")
            }
        }
        return out
    }

    // MARK: Waiting

    /// The step a Wait step at `index` reruns: the nearest step above it that is not itself a wait.
    public func stepToRerun(before index: Int) -> Int? {
        (0..<min(index, steps.count)).last { steps[$0].action != .wait }
    }

    /// What the person chose at a Wait step.
    public enum WaitChoice: Sendable, Equatable {
        /// Go on to the step after the wait.
        case `continue`
        /// Run the step before the wait again, then wait again.
        case rerunLastStep
    }

    /// Which step runs next. Kept apart from the runner so pausing and rerunning can be tested without ComfyUI.
    public struct Cursor: Sendable, Equatable {
        /// The step to run now (0-based).
        public private(set) var step = 0
        /// The Wait step to come back to after a rerun.
        public private(set) var returnTo: Int?

        public init() {}

        /// The current step finished: go on, or back to the wait that asked for the rerun.
        public mutating func advance() {
            if let r = returnTo { step = r; returnTo = nil } else { step += 1 }
        }

        /// At a Wait step: continue past it, or rerun the step before it and come back.
        public mutating func choose(_ choice: WaitChoice, in chain: RecipeChain) {
            guard choice == .rerunLastStep, let again = chain.stepToRerun(before: step) else { advance(); return }
            returnTo = step
            step = again
        }
    }

    /// Text with `{{prompt}}` replaced by the chain's prompt.
    public func filled(_ text: String) -> String { text.replacingOccurrences(of: Self.promptToken, with: prompt) }

    /// The values a recipe step runs with: `{{prompt}}` filled in.
    public func values(for index: Int) -> [String: String] {
        steps[index].values.mapValues { $0.replacingOccurrences(of: Self.promptToken, with: prompt) }
    }

    // MARK: Files

    /// Chains in a file: one chain, a list, or {"chains": [...]}.
    public static func decodeFile(_ data: Data) -> [RecipeChain] {
        let d = JSONDecoder()
        if let one = try? d.decode(RecipeChain.self, from: data), !one.steps.isEmpty { return [one] }
        if let list = try? d.decode([RecipeChain].self, from: data) { return list }
        struct Wrapper: Decodable { var chains: [RecipeChain] }
        return (try? d.decode(Wrapper.self, from: data))?.chains ?? []
    }

    public func encodedFile() -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? e.encode(self)) ?? Data()
    }

    /// A starting point: text to image, animate it, continue from its last frame, and join the clips.
    public static func starter(catalog: ComfyRecipeCatalog) -> RecipeChain {
        var c = RecipeChain(name: "Image to Two Clips", prompt: "")
        // The Image and Video tabs' first models, then any recipe of the right shape.
        let image = ComfyEngines.engines(for: .image, in: catalog).lazy.compactMap { $0.textRecipe.flatMap(catalog.recipe) }.first
            ?? catalog.recipes.first { $0.category == .generate && $0.outputKind == .image && !$0.takesImage }
        let animate = ComfyEngines.engines(for: .video, in: catalog).lazy.compactMap { $0.imageRecipe.flatMap(catalog.recipe) }.first
            ?? catalog.recipes.first { $0.outputKind == .video && $0.takesImage }
        c.append(.recipe, recipe: image)
        if image == nil { c.steps[0].input = .none }
        c.append(.recipe, recipe: animate)
        c.append(.lastFrame)
        c.append(.recipe, recipe: animate)
        c.append(.joinVideos)
        return c
    }
}
