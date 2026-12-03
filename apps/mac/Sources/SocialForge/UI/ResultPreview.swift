import AppKit
import SwiftUI
import SocialForgeKit

/// A generated result, large: images fit the window (double-click or Z for actual size, pinch to zoom),
/// clips and songs play with full controls. Left and right arrows step through the batch.
struct ResultPreview: View {
    /// The batch, in order; the preview steps through it.
    let ids: [UUID]
    @State var current: UUID
    var onUseInStudio: (MediaAsset) -> Void = { _ in }
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var zoom: CGFloat = 1
    @State private var actualSize = false
    @State private var fullImage: NSImage?

    private var asset: MediaAsset? { model.asset(current) }
    private var index: Int { ids.firstIndex(of: current) ?? 0 }

    /// Most of the screen, like Quick Look.
    private static var size: CGSize {
        let f = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
        return CGSize(width: max(720, f.width * 0.82), height: max(520, f.height * 0.86))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ZStack {
                DS.main
                if let a = asset { content(a) } else {
                    ContentUnavailableView("Result Removed", systemImage: "photo", description: Text("This result is no longer in the library."))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(DS.panel)
        .noInitialFocus()
        .onChange(of: current) { zoom = 1; actualSize = false; fullImage = nil }
    }

    // MARK: Parts

    private var header: some View {
        HStack(spacing: Space.sm) {
            if ids.count > 1 {
                Button { step(-1) } label: { Image(systemName: "chevron.left") }
                    .keyboardShortcut(.leftArrow, modifiers: []).disabled(index == 0).help("Previous (←)")
                Button { step(1) } label: { Image(systemName: "chevron.right") }
                    .keyboardShortcut(.rightArrow, modifiers: []).disabled(index >= ids.count - 1).help("Next (→)")
                Text("\(index + 1) of \(ids.count)").font(DS.mono).foregroundStyle(DS.text3)
            }
            Text(title).font(DS.bodyMedium).lineLimit(1).truncationMode(.middle)
            Spacer()
            if let a = asset {
                if a.kind == "image" {
                    Button(actualSize ? "Fit" : "Actual Size") { actualSize.toggle(); zoom = 1 }
                        .keyboardShortcut("z", modifiers: []).help("Switch between fitting the window and 100% (Z)")
                }
                if RecipeRunner.provenance(of: a)?["recipe"] != nil {
                    Button("Use Settings") { model.aiStudio.recipes.restore(from: a); model.aiStudio.mode = .recipes; dismiss() }
                        .help("Load this result's recipe, inputs, seed, and LoRAs into the recipe form")
                }
                if a.kind == "image", model.aiStudio.recipes.catalog.recipe("remove-background") != nil {
                    Button("Remove Background") { model.aiStudio.recipes.removeBackground(a, model: model, ai: model.aiStudio); dismiss() }
                        .disabled(model.aiStudio.running != nil || !model.comfyState.isConnected)
                        .help("Cut the subject out as a transparent PNG (RMBG 3.0 on ComfyUI)")
                }
                if a.kind != "video" {
                    Button("Use as Recipe Input") { model.aiStudio.recipes.useAsInput(a); model.aiStudio.mode = .recipes; dismiss() }
                }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([a.storedURL]) }
                Button("Use in Creative Studio") { dismiss(); onUseInStudio(a) }.buttonStyle(.borderedProminent)
            }
            Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, Space.lg).padding(.vertical, Space.md)
    }

    @ViewBuilder
    private func content(_ a: MediaAsset) -> some View {
        switch a.kind {
        case "image":
            if actualSize {
                ScrollView([.horizontal, .vertical]) {
                    Group {
                        if let img = fullImage {
                            Image(nsImage: img).resizable().interpolation(.high)
                                .frame(width: CGFloat(max(1, a.width)) * zoom, height: CGFloat(max(1, a.height)) * zoom)
                        } else {
                            ProgressView()
                        }
                    }
                    .onTapGesture(count: 2) { actualSize = false; zoom = 1 }
                }
                .task(id: current) { fullImage = NSImage(contentsOf: a.storedURL) }
                .gesture(MagnifyGesture().onChanged { zoom = min(8, max(0.1, $0.magnification)) })
            } else {
                Thumbnail(path: a.storedPath, maxPixel: 2400, contentMode: .fit)
                    .aspectRatio(CGFloat(max(1, a.width)) / CGFloat(max(1, a.height)), contentMode: .fit)
                    .scaleEffect(zoom)
                    .padding(Space.xl)
                    .gesture(MagnifyGesture().onChanged { zoom = min(8, max(1, $0.magnification)) }.onEnded { _ in if zoom < 1.05 { zoom = 1 } })
                    .onTapGesture(count: 2) { actualSize = true }
                    .help("Double-click for actual size")
            }
        case "video":
            MediaPlayer(url: a.storedURL, autoplay: true, floatingControls: true).id(current)
        default:
            VStack(spacing: Space.lg) {
                Image(systemName: "waveform").font(.system(size: 96, weight: .light)).foregroundStyle(DS.accent)
                MediaPlayer(url: a.storedURL, autoplay: true).id(current).frame(height: 56).frame(maxWidth: 720)
            }
            .padding(Space.xxl)
        }
    }

    private var footer: some View {
        HStack(spacing: Space.md) {
            if let a = asset {
                Text(details(a)).font(DS.mono).foregroundStyle(DS.text3).lineLimit(1)
                Spacer()
                Text(promptText(a)).font(DS.small).foregroundStyle(DS.text2).lineLimit(2).textSelection(.enabled)
                    .frame(maxWidth: 640, alignment: .trailing)
            }
        }
        .padding(.horizontal, Space.lg).padding(.vertical, Space.sm)
    }

    // MARK: Text

    private var title: String {
        guard let a = asset else { return "" }
        return a.title.isEmpty ? a.filename : a.title
    }

    private func details(_ a: MediaAsset) -> String {
        var parts: [String] = []
        if a.width > 0 && a.height > 0 { parts.append("\(a.width) × \(a.height)") }
        if a.kind != "image", a.duration > 0 { parts.append(PostValidator.duration(a.duration)) }
        if let p = RecipeRunner.provenance(of: a) {
            if let r = p["recipe"] { parts.append(r + (p["recipe_version"].map { " v\($0)" } ?? "")) }
            if let s = p["seed"] { parts.append("seed \(s)") }
            if let l = p["loras"], !l.isEmpty { parts.append(l) }
        }
        parts.append(ByteCountFormatter.string(fromByteCount: Int64(a.bytes), countStyle: .file))
        return parts.joined(separator: " · ")
    }

    private func promptText(_ a: MediaAsset) -> String {
        let pieces = a.notes.components(separatedBy: " · ")
        return pieces.count > 3 ? pieces.dropFirst(3).joined(separator: " · ") : ""
    }

    private func step(_ by: Int) {
        let i = index + by
        guard ids.indices.contains(i) else { return }
        current = ids[i]
        model.aiStudio.selectedResult = current
    }
}

/// Wraps a result id for `.sheet(item:)`.
struct PreviewTarget: Identifiable {
    let id: UUID
}
