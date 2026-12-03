import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SocialForgeKit

// Help › ComfyUI Recipe Book: how to make a ComfyUI machine serve recipes, as a Markdown guide
// people save, read, or hand to an AI agent on that machine. Filled in with the address in Settings.

enum RecipeBookHelp {
    @MainActor
    static func markdown(_ model: AppModel) -> String { RecipeBookGuide.markdown(comfyURL: model.comfyURLString) }

    @MainActor
    static func save(model: AppModel) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = RecipeBookGuide.filename
        panel.message = "Save the recipe book guide: setup steps, the ComfyUI extension, and the recipe and chain formats."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try Data(markdown(model).utf8).write(to: url, options: .atomic)
            model.log("Saved \(url.lastPathComponent)", symbol: "book")
        } catch { model.lastError = error.localizedDescription }
    }

    @MainActor
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

struct RecipeBookGuideSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var copied: String?

    var body: some View {
        let index = RecipeBookGuide.indexURL(model.comfyURLString)
        VStack(alignment: .leading, spacing: Space.lg) {
            HStack(spacing: Space.sm) {
                Image(systemName: "book").font(.system(size: 20)).foregroundStyle(DS.accent)
                Text("ComfyUI Recipe Book").font(DS.display(26))
            }
            Text("SocialForge ships no recipes. Your ComfyUI machine keeps them and serves them at one address, so they stay on your network and you edit them in one place.")
                .font(DS.body).foregroundStyle(DS.text2).fixedSize(horizontal: false, vertical: true)
            KeyValueRow(key: "Recipe book address") { Text(index).font(DS.mono).textSelection(.enabled) }
            if index.hasPrefix(RecipeBookGuide.placeholderHost) {
                Label("Set the ComfyUI address in Settings › ComfyUI to fill it in.", systemImage: "info.circle")
                    .font(DS.small).foregroundStyle(DS.amber)
            }

            VStack(alignment: .leading, spacing: Space.sm) {
                SectionLabel("Set it up")
                step(1, "Save the guide, or copy the agent prompt, and give it to Claude Code (or another coding agent) on the ComfyUI machine. It installs a small extension and points it at your recipes.")
                step(2, "Or do it by hand: the guide has the steps and the extension's code.")
                step(3, "Back here: AI Studio › Recipes › ⋯ › Use This ComfyUI Server.")
            }

            ScrollView {
                Text(RecipeBookHelp.markdown(model))
                    .font(DS.mono).foregroundStyle(DS.text2)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Space.md)
            }
            .frame(height: 240)
            .background(DS.fill, in: RoundedRectangle(cornerRadius: DS.radiusControl, style: .continuous))

            HStack(spacing: Space.sm) {
                if let copied { Label(copied, systemImage: "checkmark").font(DS.small).foregroundStyle(DS.green) }
                Spacer()
                Button("Copy Agent Prompt") {
                    RecipeBookHelp.copy(RecipeBookGuide.agentPrompt(index: index) + "\n\nThe extension's code (custom_nodes/socialforge_recipes/__init__.py):\n\n```python\n" + RecipeBookGuide.extensionSource + "\n```\n")
                    copied = "Prompt and code copied"
                }
                .buttonStyle(SecondaryButtonStyle())
                Button("Save as Markdown…") { RecipeBookHelp.save(model: model) }
                    .buttonStyle(SecondaryButtonStyle())
                    .keyboardShortcut("s")
                Button("Done") { dismiss() }
                    .buttonStyle(PrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(Space.xl)
        .frame(width: 640)
        .fitsContent()
        .noInitialFocus()
    }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.sm) {
            Text("\(n)").font(DS.mono).foregroundStyle(DS.onAccent)
                .frame(width: 20, height: 20).background(DS.accentFill, in: Circle())
            Text(text).font(DS.body).fixedSize(horizontal: false, vertical: true)
        }
    }
}
