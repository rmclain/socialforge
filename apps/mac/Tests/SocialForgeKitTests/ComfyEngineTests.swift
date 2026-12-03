import Foundation
import Testing
@testable import SocialForgeKit

/// Needs the real recipes: SF_RECIPES=/path/to/recipes swift test --filter ComfyEngineTests
@Suite("ComfyUI recipe models for the Image, Video, and Music tabs", .enabled(if: ComfyRecipeTests.hasPrivateRecipes))
struct ComfyEngineTests {
    let catalog = ComfyRecipeTests.privateCatalog

    @Test func everyEngineRecipeShipsAndMakesItsKind() throws {
        for e in ComfyEngines.all {
            for name in e.recipeNames {
                let r = try #require(catalog.recipe(name), "\(e.id) → \(name)")
                #expect(r.outputKind == e.kind, "\(name)")
            }
            if let name = e.imageRecipe { #expect(catalog.recipe(name)?.takesImage == true, "\(name)") }
            if let name = e.audioRecipe { #expect(catalog.recipe(name)?.takesAudio == true, "\(name)") }
            if let name = e.textRecipe { #expect(catalog.recipe(name)?.takesImage == false, "\(name)") }
        }
        #expect(ComfyEngines.engines(for: .image, in: catalog).map(\.id) == ["klein9b", "klein4b", "zimage", "moss", "alpha"])
        #expect(ComfyEngines.engines(for: .video, in: catalog).first?.id == "ltx")
        #expect(ComfyEngines.engines(for: .audio, in: catalog).count == 2)
    }

    @Test func attachmentPicksTheRecipe() {
        let klein = ComfyEngines.engine("klein9b")!, yue = ComfyEngines.engine("yue")!, alpha = ComfyEngines.engine("alpha")!
        #expect(klein.recipeName(image: false, audio: false) == "generate-klein")
        #expect(klein.recipeName(image: true, audio: false) == "edit-klein")
        #expect(ComfyEngines.engine("zimage")!.recipeName(image: true, audio: false) == "img2img-zimage")
        #expect(ComfyEngines.engine("ltx")!.recipeName(image: true, audio: false) == "video-ltx-image")
        #expect(yue.recipeName(image: false, audio: true) == "music-cover")
        #expect(alpha.recipeName(image: true, audio: false) == nil)
    }

    @Test func pickSkipsEnginesTheServerCannotRun() {
        let abilities = ComfyAbilities(server: "s", blocked: ["generate-klein": "Missing files: x"], checked: ["generate-klein", "generate-klein4b"])
        #expect(ComfyEngines.pick(nil, kind: .image, catalog: catalog, abilities: abilities)?.id == "klein4b")
        #expect(ComfyEngines.pick(nil, kind: .image, catalog: catalog, abilities: nil)?.id == "klein9b")
        // A choice the person made stays, even when not ready: the tab says why instead of switching silently.
        #expect(ComfyEngines.pick("klein9b", kind: .image, catalog: catalog, abilities: abilities)?.id == "klein9b")
        #expect(abilities.problem(ComfyEngines.engine("klein9b")!, image: false, audio: false) == "Missing files: x")
        #expect(abilities.problem(ComfyEngines.engine("alpha")!, image: true, audio: false) != nil)
    }

    @Test func tabControlsMapToEachRecipesOwnInputs() throws {
        let ltx = try #require(catalog.recipe("video-ltx"))
        let v = ComfyEngines.values(for: ltx, text: "a mug", width: 704, height: 1216, seconds: 4, seed: 9)
        #expect(v == ["prompt": "a mug", "width": "704", "height": "1216", "seconds": "4", "seed": "9"])

        // Wan counts frames at 24 a second plus the first: 5 s is its default 121.
        let wan = try #require(catalog.recipe("video-wan"))
        #expect(ComfyEngines.values(for: wan, text: "x", seconds: 5)["frames"] == "121")

        // MiniMax takes a caption, YuE a style; both take lyrics and a maximum length.
        let minimax = try #require(catalog.recipe("music-minimax"))
        #expect(ComfyEngines.values(for: minimax, text: "indie pop", lyrics: "[Verse]", seconds: 120)
                == ["caption": "indie pop", "lyrics": "[Verse]", "max_seconds": "120"])
        let yue = try #require(catalog.recipe("music-lyrics"))
        #expect(ComfyEngines.values(for: yue, text: "indie pop", lyrics: "la")["style"] == "indie pop")

        // An edit has no size inputs: the size is not sent, and tuned defaults (steps, megapixels) stay.
        let edit = try #require(catalog.recipe("edit-klein"))
        let e = ComfyEngines.values(for: edit, text: "make it blue", width: 832, height: 1248, seed: 1)
        #expect(e == ["prompt": "make it blue", "seed": "1"])

        // Every engine recipe builds from the tab's values alone (plus lyrics for music).
        for name in ComfyEngines.all.flatMap(\.recipeNames) {
            let r = try #require(catalog.recipe(name))
            let vals = ComfyEngines.values(for: r, text: "test", lyrics: "[Verse] la", width: 768, height: 768, seconds: 4, seed: 3)
            _ = try r.build(values: vals, images: r.takesImage ? ["app/a.png"] : [], audio: r.takesAudio ? "app/s.flac" : nil)
        }
    }

    @Test func abilitiesComeFromOneObjectInfo() throws {
        // A server with only the Z-Image nodes and files.
        let info = try JSONDecoder().decode(JSONValue.self, from: Data("""
        {
          "UNETLoader": {"input": {"required": {"unet_name": [["z_image_turbo_bf16.safetensors"]], "weight_dtype": [["default"]]}}},
          "ModelSamplingAuraFlow": {"input": {"required": {}}},
          "CLIPLoader": {"input": {"required": {"clip_name": [["qwen_3_4b.safetensors"]], "type": [["lumina2"]]}}},
          "VAELoader": {"input": {"required": {"vae_name": [["ae.safetensors"]]}}},
          "CLIPTextEncode": {"input": {"required": {}}},
          "ConditioningZeroOut": {"input": {"required": {}}},
          "EmptySD3LatentImage": {"input": {"required": {}}},
          "KSampler": {"input": {"required": {}}},
          "VAEDecode": {"input": {"required": {}}},
          "PreviewImage": {"input": {"required": {}}}
        }
        """.utf8)).objectValue!
        var cat = catalog
        cat.loraFamilies = ["z.safetensors": "zimage", "sys.safetensors": "system"]
        let ab = ComfyAbilities.check(cat, objectInfo: info, installedLoras: ["z.safetensors", "sys.safetensors", "new.safetensors"], server: "s")
        #expect(ab.isReady("generate-zimage"))
        #expect(!ab.isReady("generate-klein") && ab.blocked["generate-klein"]?.contains("flux-2-klein-9b") == true)
        #expect(!ab.isReady("video-ltx"))
        #expect(ab.readyCount == 1 && ab.checked.count == cat.recipes.count && ab.nodeCount == 10)
        #expect(ab.lorasByFamily == ["zimage": ["z.safetensors"], "unknown": ["new.safetensors"]])
        #expect(ab.summary(.image, catalog: cat).hasPrefix("Z-Image Turbo · not ready: FLUX.2 Klein 9B"))
        #expect(ab.tools(catalog: cat).isEmpty)
    }

    @Test func newRecipesHaveReadableNames() throws {
        #expect(catalog.recipe("img2img-zimage")?.category == .edit)
        #expect(catalog.recipe("generate-klein4b")?.title == "Klein 4B")
        #expect(catalog.recipe("generate-zimage")?.title == "Z-Image")
    }
}
