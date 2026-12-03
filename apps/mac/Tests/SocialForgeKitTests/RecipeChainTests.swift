import Foundation
import ImageIO
import Testing
@testable import SocialForgeKit

/// Generic recipes for chain and source tests: nothing here names a real model setup.
enum ChainFixtures {
    static let textToImage = """
    {"name": "generate-test", "version": 1, "description": "Text to image.",
     "inputs": {"prompt": {"type": "string", "to": [["text", "text"]], "required": true},
                "seed": {"type": "seed", "to": [["sample", "seed"]]}},
     "graph": {"text": {"class_type": "CLIPTextEncode", "inputs": {"text": ""}},
               "sample": {"class_type": "KSampler", "inputs": {"seed": 0, "positive": ["text", 0]}},
               "out": {"class_type": "SaveImage", "inputs": {"images": ["sample", 0]}}}}
    """

    static let imageToVideo = """
    {"name": "video-test-image", "version": 1, "description": "Image to video.",
     "inputs": {"prompt": {"type": "string", "to": [["text", "text"]], "required": true},
                "seconds": {"type": "int", "to": [["len", "seconds"]], "default": 4}},
     "images": {"to": ["load", "image"]},
     "graph": {"load": {"class_type": "LoadImage", "inputs": {"image": "x.png"}},
               "text": {"class_type": "CLIPTextEncode", "inputs": {"text": ""}},
               "len": {"class_type": "VideoLength", "inputs": {"seconds": 4, "image": ["load", 0]}},
               "out": {"class_type": "SaveVideo", "inputs": {"video": ["len", 0]}}}}
    """

    static var catalog: ComfyRecipeCatalog {
        ComfyRecipeCatalog(recipes: [try! ComfyRecipe.parse(Data(textToImage.utf8)), try! ComfyRecipe.parse(Data(imageToVideo.utf8))])
    }
}

@Suite("Recipe chains")
struct RecipeChainTests {
    let catalog = ChainFixtures.catalog
    var t2i: ComfyRecipe { catalog.recipe("generate-test")! }
    var i2v: ComfyRecipe { catalog.recipe("video-test-image")! }

    /// Text to image → image to video → last frame → image to video → join: the Automator-style chain.
    @Test func textToImageToVideoToLastFrameToVideoRuns() {
        var c = RecipeChain(name: "Two clips", prompt: "a lighthouse at dusk")
        c.append(.recipe, recipe: t2i)
        c.append(.recipe, recipe: i2v)
        c.append(.lastFrame)
        c.append(.recipe, recipe: i2v)
        c.append(.joinVideos)
        #expect(c.steps.map(\.input) == [.none, .previous, .previous, .previous, .none])
        #expect(c.issues(catalog: catalog).isEmpty, "\(c.issues(catalog: catalog))")
        #expect(c.startKind(catalog: catalog) == nil)
        #expect((0..<5).map { c.output(of: $0, catalog: catalog) } == [.image, .video, .image, .video, .video])
        #expect(c.videosToJoin(before: 4, catalog: catalog) == [1, 3])
        #expect(c.values(for: 1)["prompt"] == "a lighthouse at dusk")
    }

    @Test func videoIntoAnImageStepAsksForALastFrame() {
        var c = RecipeChain(name: "x", prompt: "p")
        c.append(.recipe, recipe: t2i)
        c.append(.recipe, recipe: i2v)
        c.append(.recipe, recipe: i2v)
        let issues = c.issues(catalog: catalog)
        #expect(issues.count == 1 && issues[0].step == 2 && issues[0].message.contains("Last Frame"))
    }

    @Test func emptyPromptAndUnknownRecipesAreReported() {
        var c = RecipeChain(name: "x")
        c.append(.recipe, recipe: t2i)
        c.steps.append(.init(recipe: "gone", input: .previous))
        let messages = c.issues(catalog: catalog).map(\.message)
        #expect(messages.contains { $0.contains("Prompt") })
        #expect(messages.contains { $0.contains("“gone”") })
    }

    @Test func aChainCanStartFromAChosenImage() {
        var c = RecipeChain(name: "x", prompt: "p")
        c.append(.recipe, recipe: i2v)
        #expect(c.steps[0].input == .start)
        #expect(c.startKind(catalog: catalog) == .image)
        #expect(c.issues(catalog: catalog).isEmpty)
    }

    @Test func joinNeedsTwoClips() {
        var c = RecipeChain(name: "x", prompt: "p")
        c.append(.recipe, recipe: t2i)
        c.append(.recipe, recipe: i2v)
        c.append(.joinVideos)
        #expect(c.issues(catalog: catalog).map(\.step) == [2])
    }

    @Test func movingAndRemovingKeepStepLinks() {
        var c = RecipeChain(name: "x", prompt: "p")
        c.append(.recipe, recipe: t2i)      // 1
        c.append(.recipe, recipe: i2v)      // 2
        c.append(.lastFrame)                // 3
        c.append(.recipe, recipe: i2v)      // 4
        c.steps[3].input = .step(1)         // animate the first image again
        let first = c.steps[0].id
        c.move(from: 2, to: 1)              // last frame now before the video it reads: link falls back
        #expect(c.steps[3].input == .step(1) && c.steps[0].id == first)
        c.remove(at: 0)
        #expect(c.steps[2].input == .previous)
    }

    @Test func filesRoundTripAndAcceptListsAndWrappers() throws {
        var c = RecipeChain(name: "Round trip", prompt: "p")
        c.append(.recipe, recipe: t2i)
        c.append(.recipe, recipe: i2v)
        c.append(.lastFrame)
        c.steps[1].loras = [.init(name: "style.safetensors", strength: 0.5)]
        let data = c.encodedFile()
        #expect(RecipeChain.decodeFile(data) == [c])
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains(#""do" : "last_frame""#) && text.contains(#""input" : "previous""#))
        let wrapped = Data(#"{"chains": [{"name": "a", "steps": [{"do": "recipe", "recipe": "generate-test", "input": "none"}]}]}"#.utf8)
        #expect(RecipeChain.decodeFile(wrapped).first?.steps.first?.recipe == "generate-test")
        let hand = Data(#"[{"name": "b", "steps": [{"recipe": "video-test-image", "input": "step:1"}, {"do": "join_videos"}]}]"#.utf8)
        let b = try #require(RecipeChain.decodeFile(hand).first)
        #expect(b.steps[0].input == .step(1) && b.steps[1].input == .none && b.steps[1].action == .joinVideos)
    }

    @Test func starterUsesTheSourcesRecipes() {
        let c = RecipeChain.starter(catalog: catalog)
        #expect(c.steps.map(\.action) == [.recipe, .recipe, .lastFrame, .recipe, .joinVideos])
        #expect(c.steps[0].recipe == "generate-test" && c.steps[1].recipe == "video-test-image")
    }
}

@Suite("Recipes from a URL")
struct ComfyRecipeSourceTests {
    let base = URL(string: "http://example.test/recipes/index")!

    @Test func indexWithInlineAndLinkedRecipesAndChains() async throws {
        let index = """
        {"version": 1,
         "recipes": [\(ChainFixtures.textToImage), "files/video-test-image.json"],
         "loras": {"style.safetensors": "test"},
         "chains": [{"name": "Shared", "prompt": "p", "steps": [{"recipe": "generate-test", "values": {"prompt": "{{prompt}}"}, "input": "none"}]}]}
        """
        var asked: [URL] = []
        let got = try await ComfyRecipeSource.parse(Data(index.utf8), base: base) { url in
            asked.append(url)
            return Data(ChainFixtures.imageToVideo.utf8)
        }
        #expect(asked == [URL(string: "http://example.test/recipes/files/video-test-image.json")!])
        #expect(got.catalog.recipes.map(\.name) == ["generate-test", "video-test-image"])
        #expect(got.catalog.loraFamilies == ["style.safetensors": "test"])
        #expect(got.chains.count == 1 && got.chains[0].isShared)
        #expect(got.catalog.problems.isEmpty)

        // The offline copy has every recipe inlined, so it reads back without the network.
        let cached = try ComfyRecipeSource.parseInline(got.normalized)
        #expect(cached.catalog.recipes.map(\.name) == got.catalog.recipes.map(\.name))
        #expect(cached.chains.map(\.name) == ["Shared"])
    }

    @Test func bareListsAndSingleRecipesAreIndexes() throws {
        #expect(try ComfyRecipeSource.parseInline(Data("[\(ChainFixtures.textToImage)]".utf8)).catalog.recipes.count == 1)
        #expect(try ComfyRecipeSource.parseInline(Data(ChainFixtures.imageToVideo.utf8)).catalog.recipes.first?.takesImage == true)
        #expect(throws: ComfyRecipeSource.SourceError.notAnIndex) { try ComfyRecipeSource.parseInline(Data(#"{"hello": 1}"#.utf8)) }
    }

    @Test func brokenLinksAndRecipesBecomeProblemsNotFailures() async throws {
        let index = #"{"recipes": ["missing.json", {"name": "bad"}], "chains": []}"#
        let got = try await ComfyRecipeSource.parse(Data(index.utf8), base: base) { _ in throw ComfyRecipeSource.SourceError.http(404) }
        #expect(got.catalog.recipes.isEmpty && got.catalog.problems.count == 2)
    }
}

@Suite("Chain steps on this Mac")
struct ChainMediaTests {
    /// Last frame → PNG at the clip's size; join → one MP4 as long as both clips, at the first clip's size.
    @Test func lastFrameAndJoin() async throws {
        let dir = Fixture.tempDir()
        let a = try await VideoExporter.export(VideoExportTests.design(seconds: 1), to: dir.appending(path: "a.mp4"), fps: 24)
        let b = try await VideoExporter.export(VideoExportTests.design(seconds: 1, width: 540, height: 960), to: dir.appending(path: "b.mp4"), fps: 24)

        let png = dir.appending(path: "last.png")
        try await ChainMedia.writeFrame(of: a, last: true, to: png)
        let image = try #require(CGImageSourceCreateWithURL(png as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        #expect(image.width == 360 && image.height == 640)

        try await ChainMedia.join([a, b], to: dir.appending(path: "joined.mp4"))
        let info = try #require(await AVProbe.info(dir.appending(path: "joined.mp4")))
        #expect(abs(info.duration - 2) < 0.15)
        #expect(info.width == 360 && info.height == 640)
    }
}

@Suite("Chains that end in a post")
struct ChainPostTests {
    let catalog = ChainFixtures.catalog

    @Test func createPostTakesTheVideoAndPassesItOn() {
        var c = RecipeChain(name: "x", prompt: "a lighthouse")
        c.append(.recipe, recipe: catalog.recipe("generate-test"))
        c.append(.recipe, recipe: catalog.recipe("video-test-image"))
        c.append(.createPost)
        #expect(c.steps[2].post == RecipeChain.PostSettings())
        #expect(c.steps[2].post?.status == .needsReview)
        #expect(c.needs(2, catalog: catalog) == .video && c.output(of: 2, catalog: catalog) == .video)
        #expect(c.issues(catalog: catalog).isEmpty, "\(c.issues(catalog: catalog))")
        // A Join after the post does not count the post as another clip.
        c.append(.joinVideos)
        #expect(c.videosToJoin(before: 3, catalog: catalog) == [1])
        #expect(c.filled("{{prompt}} at dusk") == "a lighthouse at dusk")
    }

    @Test func aPostNeedsAPlatform() {
        var c = RecipeChain(name: "x", prompt: "p")
        c.append(.recipe, recipe: catalog.recipe("generate-test"))
        c.append(.createPost)
        c.steps[1].post?.platforms = []
        #expect(c.issues(catalog: catalog).map(\.message) == ["Choose at least one platform to post to."])
    }

    @Test func postSettingsRoundTrip() {
        var c = RecipeChain(name: "x", prompt: "p")
        c.append(.recipe, recipe: catalog.recipe("generate-test"))
        c.append(.createPost)
        c.steps[1].post = .init(platforms: ["tiktok", "youtube"], title: "{{prompt}}", text: "New drop", aiCopy: true, status: .draft)
        let data = c.encodedFile()
        #expect(String(decoding: data, as: UTF8.self).contains(#""ai_copy" : true"#))
        #expect(RecipeChain.decodeFile(data) == [c])
        let hand = Data(#"{"name": "h", "steps": [{"do": "create_post", "input": "start", "post": {"platforms": ["x"]}}]}"#.utf8)
        #expect(RecipeChain.decodeFile(hand).first?.steps.first?.post == .init(platforms: ["x"], title: "", text: "", aiCopy: false, status: .needsReview))
    }
}

@Suite("Chains that wait for the person")
struct ChainWaitTests {
    let catalog = ChainFixtures.catalog

    /// Image → wait → animate it → wait → post: the waits pass the file on and add no issues.
    private func chain() -> RecipeChain {
        var c = RecipeChain(name: "Check as you go", prompt: "a lighthouse")
        c.append(.recipe, recipe: catalog.recipe("generate-test"))
        c.append(.wait)
        c.append(.recipe, recipe: catalog.recipe("video-test-image"))
        c.append(.wait)
        c.append(.createPost)
        return c
    }

    @Test func waitPassesTheFileOnAndChecksClean() {
        let c = chain()
        #expect(c.steps[1].input == .previous && c.steps[3].input == .previous)
        #expect(c.issues(catalog: catalog).isEmpty, "\(c.issues(catalog: catalog))")
        #expect((0..<5).map { c.output(of: $0, catalog: catalog) } == [.image, .image, .video, .video, .video])
        #expect(c.needs(1, catalog: catalog) == nil)
        #expect(c.needs(2, catalog: catalog) == .image)  // the animate step reads the image through the wait
        #expect(c.needs(4, catalog: catalog) == .video)  // the post gets the video through the wait
        #expect(c.startKind(catalog: catalog) == nil)
    }

    @Test func waitsAreNotJoinedAsClips() {
        var c = chain()
        c.steps.removeLast()
        c.append(.recipe, recipe: catalog.recipe("video-test-image"))
        c.steps[4].input = .step(1)
        c.append(.joinVideos)
        #expect(c.videosToJoin(before: 5, catalog: catalog) == [2, 4])
        #expect(c.issues(catalog: catalog).isEmpty, "\(c.issues(catalog: catalog))")
    }

    @Test func aWaitNeedsAStepAboveIt() {
        var c = RecipeChain(name: "x", prompt: "p")
        c.append(.wait)
        c.append(.recipe, recipe: catalog.recipe("generate-test"))
        #expect(c.issues(catalog: catalog).map(\.step) == [0])
        c.move(from: 1, to: 0)
        #expect(c.issues(catalog: catalog).isEmpty)
    }

    @Test func rerunTargetsTheNearestRealStep() {
        var c = chain()
        c.steps.insert(.init(action: .wait), at: 2)  // two waits in a row: both rerun step 1
        #expect(c.stepToRerun(before: 1) == 0)
        #expect(c.stepToRerun(before: 2) == 0)
        #expect(c.stepToRerun(before: 4) == 3)
        #expect(c.stepToRerun(before: 0) == nil)
    }

    /// Run, pause, rerun twice, continue, pause, continue: the order steps run in.
    @Test func cursorContinuesAndReruns() {
        let c = chain()
        var cursor = RecipeChain.Cursor()
        var ran: [Int] = []
        let choices: [RecipeChain.WaitChoice] = [.rerunLastStep, .rerunLastStep, .continue, .continue]
        var next = choices.makeIterator()
        while cursor.step < c.steps.count {
            ran.append(cursor.step)
            if c.steps[cursor.step].action == .wait { cursor.choose(next.next()!, in: c) } else { cursor.advance() }
        }
        #expect(ran == [0, 1, 0, 1, 0, 1, 2, 3, 4])
        #expect(cursor.returnTo == nil)
    }

    @Test func rerunWithNothingAboveJustContinues() {
        let c = RecipeChain(name: "x", steps: [.init(action: .wait), .init(action: .lastFrame)])
        var cursor = RecipeChain.Cursor()
        cursor.choose(.rerunLastStep, in: c)
        #expect(cursor.step == 1 && cursor.returnTo == nil)
    }

    @Test func waitRoundTripsWithItsNote() throws {
        var c = chain()
        c.steps[1].note = "hands and faces look right"
        let data = c.encodedFile()
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains(#""do" : "wait""#) && text.contains(#""note" : "hands and faces look right""#))
        #expect(RecipeChain.decodeFile(data) == [c])
        let hand = Data(#"{"name": "h", "steps": [{"do": "recipe", "recipe": "generate-test", "input": "none"}, {"do": "wait"}]}"#.utf8)
        let h = try #require(RecipeChain.decodeFile(hand).first)
        #expect(h.steps[1].action == .wait && h.steps[1].input == .previous && h.steps[1].note.isEmpty)
    }
}

@Suite("Recipe book guide")
struct RecipeBookGuideTests {
    @Test func theEmbeddedExtensionMatchesTheRepository() throws {
        let repo = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../../../comfyui/server/socialforge_recipes/__init__.py").standardized
        #expect(try String(contentsOf: repo, encoding: .utf8).trimmingCharacters(in: .newlines) == RecipeBookGuide.extensionSource,
                "Run python3 tools/gen-spec.py")
    }

    @Test func guideUsesTheConfiguredAddressOrAPlaceholder() {
        let md = RecipeBookGuide.markdown(comfyURL: "http://studio-pc.local:8188/")
        #expect(md.contains("http://studio-pc.local:8188/recipes/index"))
        #expect(md.contains("@PromptServer.instance.routes.get(\"/recipes/index\")"))
        #expect(md.contains("\"do\": \"create_post\""))
        #expect(RecipeBookGuide.indexURL("") == "http://<your-comfyui-host>:8188/recipes/index")
        #expect(RecipeBookGuide.indexURL("not a url") == "http://<your-comfyui-host>:8188/recipes/index")
        // The agent prompt in the guide is fenced so it pastes as one block.
        #expect(md.contains("````markdown\nSet up a \"recipe book\" endpoint"))
    }
}
