import AppKit
import IOKit.pwr_mgt
import SwiftData
import SwiftUI
import SocialForgeKit

/// Screenshot mode for agents.
///   APP_STORE=/tmp/test.store APP_SNAPSHOT=/tmp/shots ~/Applications/SocialForge.app/Contents/MacOS/SocialForge
/// writes <page>-light.png and <page>-dark.png for every sidebar page, and
/// settings-<tab>-light.png and settings-<tab>-dark.png for every Settings tab, then quits.
/// Each PNG gets a <page>-<mode>-layout.json with the grid probes (tools/check-layout.swift).
/// APP_SNAPSHOT_PAGES=home,bulk limits the pages. Add "settings" to include Settings.
/// Add APP_ACCENT=<id> to see the pages in another accent.
enum Snapshot {
    static func runIfRequested(model: AppModel, openSettings: OpenSettingsAction) {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["APP_SNAPSHOT"], !dir.isEmpty else { return }
        // Snapshots never run against the real database.
        guard Store.isOverridden else {
            print("SNAPSHOT refused: set APP_STORE to a file in /tmp")
            NSApp.terminate(nil)
            return
        }
        let only = env["APP_SNAPSHOT_PAGES"].map { Set($0.split(separator: ",").map(String.init)) }
        Task {
            // A sleeping display gives screencapture nothing. Declaring user
            // activity wakes it; the assertion keeps it on until the run quits.
            var activity: IOPMAssertionID = 0
            IOPMAssertionDeclareUserActivity("Snapshots" as CFString, kIOPMUserActiveLocal, &activity)
            var awake: IOPMAssertionID = 0
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                        IOPMAssertionLevel(kIOPMAssertionLevelOn), "Snapshots" as CFString, &awake)
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? await Task.sleep(for: .seconds(1.5))
            for mode in ["light", "dark"] {
                NSApp.appearance = NSAppearance(named: mode == "light" ? .aqua : .darkAqua)
                for page in AppPage.allCases where only?.contains(page.rawValue) ?? true {
                    model.page = page
                    if page == .studio, model.studio.document == nil {
                        // APP_STUDIO_VIDEO=1 opens a TikTok video design with a clip and music.
                        if env["APP_STUDIO_VIDEO"] == "1", let d = await SeedData.sampleVideoDesign(model) {
                            model.studio.open(d, designID: nil)
                            model.studio.time = 2.5
                            model.studio.selectedLayer = nil
                        } else if let d = SeedData.sampleDesign(model) { model.studio.open(d, designID: nil) }
                    }
                    if page == .calendar || page == .bulk { model.publicationSelection = [] }
                    // APP_AI_MODE=video or music shows AI Studio in that mode, with the starter workflows added.
                    if page == .ai, let m = env["APP_AI_MODE"], let mode = AIStudioModel.Mode.allCases.first(where: { $0.rawValue.lowercased() == m }) {
                        ComfyWorkflowIO.addStarters(model: model)
                        model.aiStudio.mode = mode
                        // APP_RECIPE=music-cover picks that recipe in Recipes mode.
                        if let r = env["APP_RECIPE"] { model.aiStudio.recipes.loadIfNeeded(); model.aiStudio.recipes.select(r) }
                        // APP_AI_MODE=chains APP_CHAIN_STARTER=1 shows the starter chain built from the loaded recipes.
                        // APP_CHAIN_STARTER=post: a short chain, image then Create Post.
                        if mode == .chains, env["APP_CHAIN_STARTER"] == "post" {
                            let runner = model.aiStudio.recipes
                            runner.loadIfNeeded()
                            var c = RecipeChain(name: "Image to Post", prompt: "a ceramic mug on a sunlit oak table")
                            c.append(.recipe, recipe: RecipeChain.starter(catalog: runner.catalog).steps.first.flatMap { runner.catalog.recipe($0.recipe) })
                            c.append(.wait)
                            c.steps[1].note = "the mug's handle and the light look right"
                            c.append(.createPost)
                            c.steps[2].post?.platforms = ["instagram", "pinterest"]
                            runner.chains.save(c)
                            model.aiStudio.chains.selectedID = c.id
                        }
                        if mode == .chains, env["APP_CHAIN_STARTER"] == "1" {
                            let runner = model.aiStudio.recipes
                            runner.loadIfNeeded()
                            var c = RecipeChain.starter(catalog: runner.catalog)
                            c.prompt = "a lighthouse at dusk, slow push in"
                            c.append(.createPost)
                            c.steps[c.steps.count - 1].post?.platforms = ["tiktok", "youtube"]
                            runner.chains.save(c)
                            model.aiStudio.chains.selectedID = c.id
                        }
                    }
                    try? await Task.sleep(for: .seconds(page == .studio ? 1.6 : 1.0))
                    capture(to: "\(dir)/\(page.rawValue)-\(mode).png")
                }
            }
            // "preview": the large result preview over AI Studio, on the newest image in the library.
            if only?.contains("preview") == true,
               let a = ((try? model.context.fetch(FetchDescriptor<MediaAsset>(sortBy: [SortDescriptor(\.importedAt, order: .reverse)]))) ?? []).first(where: { $0.kind == "image" }) {
                model.page = .ai
                model.aiStudio.resultIDs = [a.uuid]
                model.aiStudio.selectedResult = a.uuid
                model.aiStudio.previewResult = a.uuid
                for mode in ["light", "dark"] {
                    NSApp.appearance = NSAppearance(named: mode == "light" ? .aqua : .darkAqua)
                    try? await Task.sleep(for: .seconds(1.4))
                    capture(to: "\(dir)/preview-sheet-\(mode).png", window: NSApp.windows.first { $0.isSheet && $0.isVisible })
                }
                model.aiStudio.previewResult = nil
            }
            // "recipebook": Help › ComfyUI Recipe Book Setup.
            if only?.contains("recipebook") == true {
                model.page = .ai
                model.showRecipeBookGuide = true
                for mode in ["light", "dark"] {
                    NSApp.appearance = NSAppearance(named: mode == "light" ? .aqua : .darkAqua)
                    try? await Task.sleep(for: .seconds(1.2))
                    capture(to: "\(dir)/recipebook-sheet-\(mode).png", window: NSApp.windows.first { $0.isSheet && $0.isVisible })
                }
                model.showRecipeBookGuide = false
            }
            // "welcome": the first-launch brand sheet over the shell.
            if only?.contains("welcome") == true {
                model.page = .home
                model.showWelcome = true
                for mode in ["light", "dark"] {
                    NSApp.appearance = NSAppearance(named: mode == "light" ? .aqua : .darkAqua)
                    try? await Task.sleep(for: .seconds(1.2))
                    capture(to: "\(dir)/welcome-\(mode).png")
                    capture(to: "\(dir)/welcome-sheet-\(mode).png", window: NSApp.windows.first { $0.isSheet && $0.isVisible })
                }
                model.showWelcome = false
            }
            // "sizes": Generate all sizes finished (the Done bar), then the gallery with the size set.
            if only?.contains("sizes") == true {
                model.page = .studio
                if model.studio.document == nil, let d = SeedData.sampleDesign(model) { model.studio.open(d, designID: nil) }
                await model.studio.generateAllSizes(model: model)
                for mode in ["light", "dark"] {
                    NSApp.appearance = NSAppearance(named: mode == "light" ? .aqua : .darkAqua)
                    try? await Task.sleep(for: .seconds(1.6))
                    capture(to: "\(dir)/sizes-done-\(mode).png")
                }
                model.studio.document = nil  // selection kept on purpose: the inspector must survive it
                for mode in ["light", "dark"] {
                    NSApp.appearance = NSAppearance(named: mode == "light" ? .aqua : .darkAqua)
                    try? await Task.sleep(for: .seconds(2))
                    capture(to: "\(dir)/sizes-gallery-\(mode).png")
                }
            }
            if only == nil || only?.contains("settings") == true {
                let main = NSApp.windows.first { $0.canBecomeMain && !$0.isSheet }
                openSettings()
                try? await Task.sleep(for: .seconds(1))
                for mode in ["light", "dark"] {
                    NSApp.appearance = NSAppearance(named: mode == "light" ? .aqua : .darkAqua)
                    for tab in SettingsTab.allCases {
                        model.settingsTab = tab
                        try? await Task.sleep(for: .seconds(0.8))
                        let settings = NSApp.windows.first { $0.isVisible && $0 !== main && !$0.isSheet }
                        capture(to: "\(dir)/settings-\(tab.rawValue)-\(mode).png", window: settings)
                    }
                }
            }
            print("SNAPSHOT done \(dir)")
            // An open sheet refuses terminate, and the run would wait forever.
            for window in NSApp.windows { if let sheet = window.attachedSheet { window.endSheet(sheet) } }
            NSApp.terminate(nil)
        }
    }

    /// Captures the real window with screencapture, so glass, sidebars, and
    /// materials look exactly as on screen. That needs Screen Recording
    /// permission for the app that started this one (your terminal, or Claude).
    /// Without it, falls back to drawing the view hierarchy, which leaves
    /// sidebars and glass blank.
    private static func capture(to path: String, window: NSWindow? = nil) {
        // Another app can hide this one while snapshots run (computer use hides
        // apps it does not control). Hidden windows cannot be captured.
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        guard let window = window ?? NSApp.windows.first(where: { $0.canBecomeMain && !$0.isSheet }) else {
            print("SNAPSHOT no window")
            return
        }
        // Active, like a window someone is using: real accent colors and focus rings.
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        let size = window.contentView?.bounds.size ?? .zero
        GridProbes.shared.write(to: path.replacingOccurrences(of: ".png", with: "-layout.json"), window: size)
        try? FileManager.default.removeItem(atPath: path)
        // The first capture of a run sometimes misses the window. Try three times.
        for _ in 1...3 {
            let shot = Process()
            shot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            shot.arguments = ["-x", "-o", "-l", String(window.windowNumber), path]
            try? shot.run()
            shot.waitUntilExit()
            if FileManager.default.fileExists(atPath: path) {
                print("SNAPSHOT \(path)")
                return
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        guard let view = window.contentView?.superview ?? window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: path))
            print("SNAPSHOT \(path) (fallback: no Screen Recording permission, sidebars and glass are blank)")
        }
    }
}
