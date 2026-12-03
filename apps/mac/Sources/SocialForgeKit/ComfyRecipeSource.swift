import Foundation

// Recipes from a URL: a recipe index served by the ComfyUI machine (comfyui/server in this
// repository adds GET /recipes/index), a static file host, or anything else that answers JSON.
// The app keeps no recipes of its own, so the people who run a server decide what it offers and
// update it there.
//
// An index is one of:
//   {"version": 1, "recipes": [<recipe> | "<url of a recipe file>"], "loras": {"<file>": "<family>"}, "chains": [<chain>]}
//   [<recipe> | "<url>"]          a bare list
//   <recipe>                      one recipe (an object with "graph")
// Relative recipe URLs are read against the index's own URL.

/// What a recipe source answered: recipes, LoRA families, and shared chains.
public struct ComfyRecipeIndex: Sendable, Equatable {
    public var catalog: ComfyRecipeCatalog
    public var chains: [RecipeChain]
    /// The index with every recipe inlined, to keep as the offline copy.
    public var normalized: Data

    public init(catalog: ComfyRecipeCatalog = ComfyRecipeCatalog(), chains: [RecipeChain] = [], normalized: Data = Data()) {
        self.catalog = catalog; self.chains = chains; self.normalized = normalized
    }
}

public enum ComfyRecipeSource {
    public enum SourceError: Error, Equatable, LocalizedError {
        case badAddress, notAnIndex, http(Int), empty

        public var errorDescription: String? {
            switch self {
            case .badAddress: "Enter the full address of a recipe index, like http://127.0.0.1:8188/recipes/index."
            case .notAnIndex: "That address did not answer with recipes (a JSON recipe index, list, or recipe)."
            case .http(404): "Nothing at that address (404). If it is your ComfyUI machine, install the SocialForge recipes extension there."
            case .http(let code): "The recipe source answered HTTP \(code)."
            case .empty: "The recipe source has no recipes yet."
            }
        }
    }

    /// The address of the recipe index on a ComfyUI server that has the SocialForge recipes extension.
    public static func serverIndexURL(comfy: URL) -> URL { comfy.appending(path: "recipes/index") }

    /// Reads an index. `fetch` loads any URL it names (recipe files listed by address).
    public static func parse(_ data: Data, base: URL, fetch: (URL) async throws -> Data) async throws -> ComfyRecipeIndex {
        let (list, loras, chains) = try split(data)
        var entries = list
        var problems: [String] = []
        for (i, entry) in entries.enumerated() {
            guard let link = entry.stringValue else { continue }
            guard let url = URL(string: link, relativeTo: base)?.absoluteURL else { problems.append("\(link): not an address"); entries[i] = .null; continue }
            do {
                let body = try await fetch(url)
                guard let v = try? JSONDecoder().decode(JSONValue.self, from: body) else { problems.append("\(link): not JSON"); entries[i] = .null; continue }
                entries[i] = v
            } catch {
                problems.append("\(link): \(error.localizedDescription)")
                entries[i] = .null
            }
        }
        var index = assemble(entries.filter { $0 != .null }, loras: loras, chains: chains)
        index.catalog.problems = problems + index.catalog.problems
        return index
    }

    /// Reads an index whose recipes are all inline, like the offline copy; links to recipe files are skipped.
    public static func parseInline(_ data: Data) throws -> ComfyRecipeIndex {
        let (entries, loras, chains) = try split(data)
        return assemble(entries.filter { $0.stringValue == nil }, loras: loras, chains: chains)
    }

    private static func split(_ data: Data) throws -> (entries: [JSONValue], loras: [String: String], chains: [JSONValue]) {
        guard let root = try? JSONDecoder().decode(JSONValue.self, from: data) else { throw SourceError.notAnIndex }
        switch root {
        case .array(let a):
            return (a, [:], [])
        case .object(let o) where o["graph"] != nil:
            return ([root], [:], [])
        case .object(let o):
            guard let list = o["recipes"]?.arrayValue else { throw SourceError.notAnIndex }
            return (list, (o["loras"]?.objectValue ?? [:]).compactMapValues(\.stringValue), o["chains"]?.arrayValue ?? [])
        default:
            throw SourceError.notAnIndex
        }
    }

    private static func assemble(_ values: [JSONValue], loras: [String: String], chains chainValues: [JSONValue]) -> ComfyRecipeIndex {
        var catalog = ComfyRecipeCatalog(loraFamilies: loras)
        var inlined: [JSONValue] = []
        for (i, value) in values.enumerated() {
            do {
                let r = try ComfyRecipe.parse((try? JSONEncoder().encode(value)) ?? Data())
                if let old = catalog.recipes.firstIndex(where: { $0.name == r.name }) {
                    catalog.recipes.remove(at: old)
                    inlined.removeAll { $0.objectValue?["name"]?.stringValue == r.name }
                }
                catalog.recipes.append(r)
                inlined.append(value)
            } catch {
                catalog.problems.append("\(value.objectValue?["name"]?.stringValue ?? "recipe \(i + 1)"): \(error.localizedDescription)")
            }
        }
        catalog.recipes.sort { $0.name < $1.name }

        var chains: [RecipeChain] = []
        for c in chainValues {
            guard let d = try? JSONEncoder().encode(c), var chain = try? JSONDecoder().decode(RecipeChain.self, from: d) else {
                catalog.problems.append("A shared chain could not be read.")
                continue
            }
            chain.isShared = true
            chains.append(chain)
        }

        let normalized = (try? JSONEncoder().encode(JSONValue.object([
            "version": .number(1), "recipes": .array(inlined),
            "loras": .object(loras.mapValues(JSONValue.string)), "chains": .array(chainValues),
        ]))) ?? Data()
        return ComfyRecipeIndex(catalog: catalog, chains: chains, normalized: normalized)
    }

    /// Fetches and reads an index. `token` is sent as a bearer token (the ComfyUI token, when the index is on that server).
    public static func load(_ url: URL, token: String? = nil, session: URLSession = .shared) async throws -> ComfyRecipeIndex {
        guard url.scheme == "http" || url.scheme == "https", url.host != nil else { throw SourceError.badAddress }
        if let problem = ComfyUIClient.transportProblem(url) { throw ComfyUIClient.ClientError.badResponse(problem) }
        func get(_ u: URL) async throws -> Data {
            var req = URLRequest(url: u, timeoutInterval: 30)
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            if let token, !token.isEmpty, u.host == url.host, u.port == url.port { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            let (data, response) = try await session.data(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 200
            guard (200..<300).contains(status) else { throw SourceError.http(status) }
            return data
        }
        let index = try await parse(try await get(url), base: url, fetch: get)
        if index.catalog.recipes.isEmpty && index.catalog.problems.isEmpty { throw SourceError.empty }
        return index
    }
}
