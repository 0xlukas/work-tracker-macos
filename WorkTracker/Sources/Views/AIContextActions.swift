import SwiftUI
import SwiftData
import AppKit
import UniformTypeIdentifiers

/// "Copy for AI" and "Save for AI…": everything an assistant needs (`ContextExport`), to
/// paste into any AI chat. File ▸ Copy for AI (⇧⌘C) and the Overview's toolbar.
@MainActor
enum AIContextActions {
    /// Copies the Markdown document; returns an error message if it couldn't be made.
    @discardableResult
    static func copy(_ tools: AssistantTools) -> String? {
        do {
            let markdown = try ContextExport.markdown(tools)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(markdown, forType: .string)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Asks where to save the Markdown (or JSON) document and saves it.
    static func save(_ tools: AssistantTools, json: Bool) {
        let panel = NSSavePanel()
        panel.title = tr("Save for AI")
        panel.nameFieldStringValue = "WorkTracker-\(ToolFormat.day(Date()))." + (json ? "json" : "md")
        panel.allowedContentTypes = [json ? .json : UTType(filenameExtension: "md") ?? .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = json ? try ContextExport.json(tools) : Data(try ContextExport.markdown(tools).utf8)
            try data.write(to: url, options: .atomic)
        } catch {
            let alert = NSAlert(error: error)
            alert.runModal()
        }
    }
}

/// File menu: Copy for AI (⇧⌘C), Save for AI…, Save for AI as JSON…
struct AIContextCommands: Commands {
    let tools: AssistantTools?

    var body: some Commands {
        CommandGroup(after: .importExport) {
            Divider()
            Button(tr("Copy for AI")) { if let tools { AIContextActions.copy(tools) } }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(tools == nil)
            Button(tr("Save for AI…")) { if let tools { AIContextActions.save(tools, json: false) } }
                .disabled(tools == nil)
            Button(tr("Save for AI as JSON…")) { if let tools { AIContextActions.save(tools, json: true) } }
                .disabled(tools == nil)
        }
    }
}

/// Toolbar button that copies the document and says so for a moment.
struct CopyForAIButton: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(Preferences.self) private var preferences
    @Environment(WorkTimer.self) private var timer
    @Environment(DeviceSync.self) private var deviceSync
    @State private var copied = false
    @State private var error: String?

    var body: some View {
        Button {
            let tools = AssistantTools(context: modelContext, preferences: preferences, timer: timer, deviceSync: deviceSync)
            error = AIContextActions.copy(tools)
            guard error == nil else { return }
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(2))
                copied = false
            }
        } label: {
            Label(copied ? tr("Copied") : tr("Copy for AI"), systemImage: copied ? "checkmark" : "sparkles")
        }
        .help(tr("Copy balances, schedule, vacation, absences, projects and recent entries as one document for an AI chat (⇧⌘C)"))
        .alert(tr("Export failed"), isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button(tr("OK")) {}
        } message: {
            Text(error ?? "")
        }
    }
}
