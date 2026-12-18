import AppKit

/// A speech model got by hand: a WhisperKit model's folder, chosen on disk and used where it
/// is (modelFolder in settings.json). For a model the list does not have, or a Mac where the
/// download in the app does not work.
@MainActor
enum HandModel {
    /// The one to get: Whisper large-v3 turbo, as WhisperKit keeps it on Hugging Face.
    static let variant = "openai_whisper-large-v3-v20240930"
    static let page = URL(string: "https://huggingface.co/argmaxinc/whisperkit-coreml/tree/main/\(variant)")!
    static let command = "hf download argmaxinc/whisperkit-coreml --include '\(variant)/*' --local-dir ~/Downloads/whisperkit"

    /// Asks for the folder; the model's folder in it (the one chosen, or one inside), or nil
    /// (cancelled, or no model there: then it says what a model's folder holds).
    static func choose() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Use This Model"
        panel.message = "A WhisperKit model's folder (AudioEncoder.mlmodelc, TextDecoder.mlmodelc, config.json…), or a folder with one inside"
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        if let model = SpeechModel.whisperModel(in: url) {
            log("settings: calls are transcribed with the model in \(model.path) from now on")
            return model
        }
        let alert = NSAlert()
        alert.messageText = "No WhisperKit model in “\(url.lastPathComponent)”"
        alert.informativeText = "A model's folder holds AudioEncoder.mlmodelc, MelSpectrogram.mlmodelc, TextDecoder.mlmodelc, config.json and generation_config.json, each downloaded whole."
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "How to Get One…")
        return alert.runModal() == .alertSecondButtonReturn ? howTo() : nil
    }

    /// How to get the recommended model by hand: its page, the command that downloads it, and
    /// choosing its folder. The model's folder when one was chosen from here.
    static func howTo() -> URL? {
        let alert = NSAlert()
        alert.messageText = "Get a speech model by hand"
        alert.informativeText = """
            For a model the list does not have, or when the download in the app does not work. Recommended: Whisper large-v3 turbo, 1.6 GB, 99 languages, from WhisperKit on Hugging Face.

            1. Download its folder, \(variant). Its page on Hugging Face has the files to download one by one; Terminal gets the whole folder at once with Hugging Face's hf (brew install huggingface-cli), the command Copy Command copies.
            2. Choose that folder: Choose Folder… here, or in the menu's Transcription Model. Calls are transcribed with it from then on.

            Its tokenizer (tokenizer.json, a few MB) comes from Hugging Face on the first call, unless it is in the folder too.
            """
        alert.addButton(withTitle: "Choose Folder…")
        alert.addButton(withTitle: "Open Hugging Face")
        alert.addButton(withTitle: "Copy Command")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return choose()
        case .alertSecondButtonReturn:
            NSWorkspace.shared.open(page)
        case .alertThirdButtonReturn:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
        default:
            break
        }
        return nil
    }
}
