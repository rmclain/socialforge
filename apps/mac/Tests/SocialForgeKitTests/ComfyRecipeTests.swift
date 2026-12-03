import Foundation
import Testing
@testable import SocialForgeKit

@Suite("ComfyUI recipes")
struct ComfyRecipeTests {
    /// A private recipe folder to check (SF_RECIPES=/path/to/recipes). SocialForge ships no recipes,
    /// so tests of real recipes run only when one is given.
    static let privateFolder: URL? = ProcessInfo.processInfo.environment["SF_RECIPES"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    static var hasPrivateRecipes: Bool { privateFolder != nil }
    static var privateCatalog: ComfyRecipeCatalog { privateFolder.map(ComfyRecipeCatalog.load(from:)) ?? ComfyRecipeCatalog() }

    /// A FLUX-style edit recipe: guider conditioning, a scaled main image, and a LoRA point after the UNet.
    let editRecipe = """
    {
      "name": "edit-test", "version": 2, "description": "Edit by instruction.",
      "inputs": {
        "prompt": {"type": "string", "to": [["text", "text"]], "required": true},
        "seed": {"type": "seed", "to": [["noise", "noise_seed"]]},
        "steps": {"type": "int", "to": [["sigmas", "steps"]], "default": 4},
        "megapixels": {"type": "float", "to": [["scaled", "megapixels"]], "default": 1.0}
      },
      "images": {"to": ["load", "image"], "extra": "flux"},
      "lora": {"family": "klein9b", "after": "unet"},
      "graph": {
        "unet": {"class_type": "UNETLoader", "inputs": {"unet_name": "klein.safetensors"}},
        "vae": {"class_type": "VAELoader", "inputs": {"vae_name": "ae.safetensors"}},
        "text": {"class_type": "CLIPTextEncode", "inputs": {"text": "", "clip": ["clip", 0]}},
        "load": {"class_type": "LoadImage", "inputs": {"image": "x.png"}},
        "scaled": {"class_type": "ImageScaleToTotalPixels", "inputs": {"image": ["load", 0], "megapixels": 1.0, "upscale_method": "lanczos"}},
        "guider": {"class_type": "BasicGuider", "inputs": {"model": ["unet", 0], "conditioning": ["text", 0]}},
        "noise": {"class_type": "RandomNoise", "inputs": {"noise_seed": 0}},
        "sigmas": {"class_type": "Flux2Scheduler", "inputs": {"steps": 4, "model": ["unet", 0]}},
        "out": {"class_type": "PreviewImage", "inputs": {"images": ["guider", 0]}}
      }
    }
    """

    func input(_ g: [String: JSONValue], _ node: String, _ key: String) -> JSONValue? { g[node]?.objectValue?["inputs"]?.objectValue?[key] }

    @Test func parsesInputsInDisplayOrder() throws {
        let r = try ComfyRecipe.parse(Data(editRecipe.utf8))
        #expect(r.name == "edit-test" && r.version == 2 && r.category == .edit && r.outputKind == .image)
        #expect(r.inputs.map(\.name) == ["prompt", "megapixels", "steps", "seed"])
        #expect(r.input("prompt")?.isRequired == true && r.input("steps")?.defaultValue == .number(4))
        #expect(r.takesImage && r.takesExtraImages && !r.takesAudio)
        #expect(r.lora == ComfyRecipe.LoraSlot(family: "klein9b", after: "unet"))
    }

    @Test func buildWritesEveryTargetAndRecordsSeed() throws {
        let r = try ComfyRecipe.parse(Data(editRecipe.utf8))
        let (g, used) = try r.build(values: ["prompt": "make it green", "steps": "8"], images: ["app/a.png"], randomSeed: { 1234 })
        #expect(input(g, "text", "text") == .string("make it green"))
        #expect(input(g, "sigmas", "steps") == .number(8))
        #expect(input(g, "scaled", "megapixels") == .number(1))
        #expect(input(g, "noise", "noise_seed") == .number(1234))
        #expect(input(g, "load", "image") == .string("app/a.png"))
        #expect(used["seed"] == .number(1234) && used["megapixels"] == .number(1))
    }

    @Test func buildRefusesBadInput() throws {
        let r = try ComfyRecipe.parse(Data(editRecipe.utf8))
        #expect(throws: ComfyRecipe.BuildError.missingInput("prompt")) { try r.build(values: [:], images: ["a"]) }
        #expect(throws: ComfyRecipe.BuildError.missingInput("prompt")) { try r.build(values: ["prompt": "  "], images: ["a"]) }
        #expect(throws: ComfyRecipe.BuildError.needsImage) { try r.build(values: ["prompt": "x"]) }
        #expect(throws: ComfyRecipe.BuildError.badValue("steps", "four")) { try r.build(values: ["prompt": "x", "steps": "four"], images: ["a"]) }
        #expect(throws: ComfyRecipe.BuildError.unknownInput(["width"])) { try r.build(values: ["prompt": "x", "width": "5"], images: ["a"]) }
        #expect(throws: ComfyRecipe.BuildError.takesNoAudio) { try r.build(values: ["prompt": "x"], images: ["a"], audio: "s.flac") }
    }

    @Test func fluxReferencesChainIntoTheGuider() throws {
        let r = try ComfyRecipe.parse(Data(editRecipe.utf8))
        let (g, _) = try r.build(values: ["prompt": "x"], images: ["main", "ref-a", "ref-b"])
        #expect(input(g, "load1", "image") == .string("ref-a"))
        #expect(input(g, "scaled2", "image") == .array([.string("load2"), .number(0)]))
        #expect(input(g, "scaled1", "upscale_method") == .string("lanczos"))
        #expect(input(g, "encoded1", "vae") == .array([.string("vae"), .number(0)]))
        // text → ref1 → ref2 → guider
        #expect(input(g, "ref1", "conditioning") == .array([.string("text"), .number(0)]))
        #expect(input(g, "ref2", "conditioning") == .array([.string("ref1"), .number(0)]))
        #expect(input(g, "guider", "conditioning") == .array([.string("ref2"), .number(0)]))
    }

    @Test func mossReferencesGoToBothEncoders() {
        var g: [String: JSONValue] = [
            "scaled": ComfyRecipe.node("ImageScaleToTotalPixels", ["megapixels": .number(1)]),
            "positive": ComfyRecipe.node("TextEncodeMOSSImageEdit", ["prompt": .string("")]),
            "negative": ComfyRecipe.node("TextEncodeMOSSImageEdit", ["prompt": .string("")]),
        ]
        ComfyRecipe.addReference(&g, index: 1, filename: "r.png", style: "moss")
        #expect(input(g, "positive", "images.image_1") == .array([.string("scaled1"), .number(0)]))
        #expect(input(g, "negative", "images.image_1") == .array([.string("scaled1"), .number(0)]))
        #expect(g["encoded1"] == nil)
    }

    @Test func lorasChainAfterTheirNodeAndRewireConsumers() throws {
        let r = try ComfyRecipe.parse(Data(editRecipe.utf8))
        let loras = [ComfyRecipe.LoraChoice(name: "style.safetensors", strength: 0.8), .init(name: "mystery.safetensors")]
        let (g, _) = try r.build(values: ["prompt": "x"], images: ["a"], loras: loras, catalog: ["style.safetensors": "klein9b"])
        #expect(input(g, "user_lora0", "model") == .array([.string("unet"), .number(0)]))
        #expect(input(g, "user_lora0", "strength_model") == .number(0.8))
        #expect(input(g, "user_lora1", "model") == .array([.string("user_lora0"), .number(0)]))
        #expect(input(g, "guider", "model") == .array([.string("user_lora1"), .number(0)]))
        #expect(input(g, "sigmas", "model") == .array([.string("user_lora1"), .number(0)]))
        #expect(throws: ComfyRecipe.BuildError.wrongLoraFamily("small.safetensors", "klein4b", "klein9b")) {
            try r.build(values: ["prompt": "x"], images: ["a"], loras: [.init(name: "small.safetensors")], catalog: ["small.safetensors": "klein4b"])
        }
    }

    @Test func loraChoicesHideSystemAndOtherFamilies() throws {
        let r = try ComfyRecipe.parse(Data(editRecipe.utf8))
        let catalog = ComfyRecipeCatalog(loraFamilies: ["a.safetensors": "klein9b", "b.safetensors": "klein4b", "c.safetensors": "system"])
        let choices = catalog.loraChoices(for: r, installed: ["a.safetensors", "b.safetensors", "c.safetensors", "new.safetensors"])
        #expect(choices.map(\.name) == ["a.safetensors", "new.safetensors"])
        #expect(choices.map(\.verified) == [true, false])
    }

    @Test func helperText() {
        #expect(ComfyRecipeText.withKeep("Change only the wall to brick", keep: "pitcher, apple and table")
                == "Change only the wall to brick. Keep the pitcher, apple and table unchanged.")
        #expect(ComfyRecipeText.withKeep("Make it blue.", keep: "") == "Make it blue.")
        #expect(ComfyRecipeText.extractBackground(removing: "the pitcher and apple.") == "Extract the background only, removing the pitcher and apple.")
        #expect(ComfyRecipeText.extractObject(" the red apple ").hasSuffix("transparency: the red apple"))
    }

    @Test func validatesOldAndComboChoiceLists() {
        let graph: [String: JSONValue] = [
            "1": ComfyRecipe.node("UNETLoader", ["unet_name": .string("missing.safetensors")]),
            "2": ComfyRecipe.node("LoraLoaderModelOnly", ["lora_name": .string("here.safetensors")]),
            "3": ComfyRecipe.node("LoadImage", ["image": .string("app/upload.png")]),
            "4": ComfyRecipe.node("YtDlpAudioDownload", ["url": .string("x")]),
        ]
        let catalog: [String: JSONValue] = [
            "UNETLoader": .object(["input": .object(["required": .object(["unet_name": .array([.array([.string("klein.safetensors")])])])])]),
            "LoraLoaderModelOnly": .object(["input": .object(["required": .object([
                "lora_name": .array([.string("COMBO"), .object(["options": .array([.string("here.safetensors")])])])])])]),
            "LoadImage": .object(["input": .object(["required": .object(["image": .array([.array([])])])])]),
        ]
        let v = ComfyUIClient.validate(graph, catalog: catalog)
        #expect(v.missingNodes == ["YtDlpAudioDownload"])
        #expect(v.missingModels == ["UNETLoader.unet_name: missing.safetensors"])
    }

    @Test func catalogOverridesByName() throws {
        let a = try ComfyRecipe.parse(Data(editRecipe.utf8))
        var b = a
        b.version = 9
        let merged = ComfyRecipeCatalog(recipes: [a], loraFamilies: ["x": "klein9b"])
            .merged(with: ComfyRecipeCatalog(recipes: [b], loraFamilies: ["y": "moss"]))
        #expect(merged.recipes.count == 1 && merged.recipe("edit-test")?.version == 9)
        #expect(merged.loraFamilies == ["x": "klein9b", "y": "moss"])
    }

    @Test func serverFamiliesWinExceptWhereTheServerCannotTell() throws {
        let r = try ComfyRecipe.parse(Data(editRecipe.utf8))
        let folder = ComfyRecipeCatalog(recipes: [r], loraFamilies: ["old.safetensors": "klein4b", "moss.safetensors": "moss", "gone.safetensors": "zimage"])
        let c = folder.withServerFamilies(["old.safetensors": "klein9b", "moss.safetensors": "unknown", "new.safetensors": "klein9b"])
        #expect(c.loraFamilies == ["old.safetensors": "klein9b", "moss.safetensors": "moss", "new.safetensors": "klein9b", "gone.safetensors": "zimage"])
        let choices = c.loraChoices(for: r, installed: ["old.safetensors", "moss.safetensors", "new.safetensors"])
        #expect(choices.map(\.name) == ["new.safetensors", "old.safetensors"])
        #expect(choices.map(\.verified) == [true, true])
    }

    /// Every recipe in SF_RECIPES parses, and builds with only its required values plus placeholder files.
    @Test(.enabled(if: ComfyRecipeTests.hasPrivateRecipes)) func everyPrivateRecipeBuilds() throws {
        let catalog = Self.privateCatalog
        #expect(catalog.problems.isEmpty, "\(catalog.problems)")
        #expect(catalog.recipes.count >= 18)
        for r in catalog.recipes {
            var values: [String: String] = [:]
            for i in r.inputs where i.isRequired { values[i.name] = "test \(i.name)" }
            let images = r.takesImage ? (r.takesExtraImages ? ["app/main.png", "app/ref.png"] : ["app/main.png"]) : []
            let (g, used) = try r.build(values: values, images: images, audio: r.takesAudio ? "app/song.flac" : nil, randomSeed: { 77 })
            for i in r.inputs {
                #expect(used[i.name] != nil, "\(r.name).\(i.name)")
                for t in i.targets { #expect(input(g, t.node, t.input) == used[i.name], "\(r.name) \(t.node).\(t.input)") }
            }
            if let slot = r.images { #expect(input(g, slot.target.node, slot.target.input) == .string("app/main.png"), "\(r.name)") }
            // The graph still encodes as the /prompt body.
            _ = try JSONEncoder().encode(JSONValue.object(g))
        }
        #expect(catalog.recipe("video-ltx")?.outputKind == .video)
        #expect(catalog.recipe("music-cover")?.outputKind == .audio && catalog.recipe("music-cover")?.takesAudio == true)
        #expect(catalog.recipe("edit-moss")?.lora?.family == "moss")
        #expect(catalog.recipe("upscale-seedvr2")?.input("scale")?.targets.first?.input == "resize_type.multiplier")
    }

    /// ComfyUI's V3 nodes: a dynamic combo's choice brings nested inputs with dotted keys; autogrow inputs hold links.
    @Test func checkFollowsDynamicInputs() throws {
        let info = try JSONDecoder().decode(JSONValue.self, from: Data("""
        {"SaveVideo": {"input": {"required": {
            "video": ["VIDEO", {}],
            "format": ["COMFY_DYNAMICCOMBO_V3", {"options": [
                {"key": "auto", "inputs": {"required": {"codec": ["COMFY_DYNAMICCOMBO_V3", {"options": [{"key": "auto", "inputs": {}}, {"key": "h264", "inputs": {}}]}]}}},
                {"key": "webm", "inputs": {}}]}]}}},
         "Math": {"input": {"required": {"expression": ["STRING", {}], "values": ["COMFY_AUTOGROW_V3", {"template": {"names": ["a", "b"]}}]}}},
         "Loader": {"input": {"required": {"name": ["COMBO", {"options": ["a.safetensors"]}]}}}}
        """.utf8)).objectValue!
        func graph(_ format: String, _ codec: String, _ model: String) -> [String: JSONValue] {
            ["1": .object(["class_type": .string("SaveVideo"), "inputs": .object(["video": .array([.string("2"), .number(0)]), "format": .string(format), "format.codec": .string(codec)])]),
             "2": .object(["class_type": .string("Math"), "inputs": .object(["expression": .string("a"), "values.a": .array([.string("3"), .number(0)])])]),
             "3": .object(["class_type": .string("Loader"), "inputs": .object(["name": .string(model)])])]
        }
        #expect(ComfyUIClient.validate(graph("auto", "h264", "a.safetensors"), catalog: info).isValid)
        #expect(ComfyUIClient.validate(graph("auto", "prores", "a.safetensors"), catalog: info).missingModels == ["SaveVideo.format.codec: prores"])
        #expect(ComfyUIClient.validate(graph("gif", "h264", "a.safetensors"), catalog: info).missingModels == ["SaveVideo.format: gif"])
        #expect(ComfyUIClient.validate(graph("auto", "auto", "b.safetensors"), catalog: info).missingModels == ["Loader.name: b.safetensors"])
    }

    @Test(.enabled(if: ComfyRecipeTests.hasPrivateRecipes)) func ltxRecipesTakeLtxLoras() throws {
        let catalog = Self.privateCatalog
        for name in ["video-ltx", "video-ltx-image"] {
            let r = try #require(catalog.recipe(name))
            #expect(r.lora?.family == "ltx")
            let (g, _) = try r.build(values: ["prompt": "a slow pan"], images: r.takesImage ? ["app/a.png"] : [],
                                     loras: [.init(name: "motion.safetensors", strength: 0.7)], catalog: ["motion.safetensors": "ltx"])
            #expect(g["user_lora0"]?.objectValue?["class_type"] == .string("LoraLoaderModelOnly"))
            #expect(throws: ComfyRecipe.BuildError.self) {
                try r.build(values: ["prompt": "x"], images: r.takesImage ? ["app/a.png"] : [], loras: [.init(name: "k.safetensors")], catalog: ["k.safetensors": "klein9b"])
            }
        }
    }
}
