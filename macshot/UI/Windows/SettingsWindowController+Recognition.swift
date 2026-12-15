import Cocoa

extension SettingsWindowController {
    func recognitionLabel(_ key: String) -> String {
        LanguageManager.shared.localizedString(key, table: "Recognition")
    }

    @objc func chooseLocalOCR(_ sender: NSButton) {
        let defaults = UserDefaults.standard
        if EmbeddedOCRWorker.isBundled {
            let enabled = sender.state == .on
            defaults.set(enabled, forKey: LocalPaddleOCR.enabledDefaultsKey)
            if enabled {
                EmbeddedOCRWorker.shared.warmUp()
            } else {
                EmbeddedOCRWorker.shared.stop()
            }
            return
        }
        if sender.state == .off {
            defaults.set(false, forKey: "useLocalPaddleOCR")
            do { try LocalOCRPairing.remove() }
            catch { NSAlert(error: error).runModal() }
            return
        }
        sender.state = .off
        let panel = NSOpenPanel()
        panel.message = recognitionLabel("Start scripts/local-ocr/start.sh, then choose pairing.key. Vision is used if the local service is unavailable.")
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectoryForUser(NSUserName()) ?? NSHomeDirectory())
            .appendingPathComponent("Library/Application Support/MacShotPersonal/local-ocr")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        guard let info = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              info.isRegularFile == true, info.fileSize == 64,
              let token = try? String(contentsOf: url, encoding: .ascii),
              token.allSatisfy({ $0.isHexDigit }), token.count == 64 else {
            let warning = NSAlert()
            warning.messageText = recognitionLabel("Choose the pairing.key created by the local OCR service.")
            warning.runModal()
            return
        }
        do { try LocalOCRPairing.save(token) }
        catch {
            NSAlert(error: error).runModal()
            return
        }
        defaults.set(true, forKey: "useLocalPaddleOCR")
        sender.state = .on
    }

    @objc func editTranslationEndpoint() {
        let current = CustomTranslationConfiguration.load()
        let alert = NSAlert()
        alert.messageText = recognitionLabel("OpenAI-compatible translation")
        alert.informativeText = recognitionLabel("Only recognized text is sent to the selected service. Use HTTPS or a local server. Keys are stored in Keychain.")
        let form = NSStackView()
        form.orientation = .vertical
        form.alignment = .leading
        form.spacing = 6
        func field(_ title: String, _ value: String, _ hint: String, secure: Bool = false) -> NSTextField {
            let input: NSTextField = secure ? NSSecureTextField() : NSTextField()
            input.placeholderString = hint
            input.stringValue = value
            input.setAccessibilityLabel(title)
            input.widthAnchor.constraint(equalToConstant: 410).isActive = true
            input.isAutomaticTextCompletionEnabled = false
            form.addArrangedSubview(NSTextField(labelWithString: title))
            form.addArrangedSubview(input)
            return input
        }
        let endpoint = field(recognitionLabel("Chat completions URL"), current.endpointString, "https://api.openai.com/v1/chat/completions")
        let model = field(recognitionLabel("Model ID"), current.model, "gpt-4o-mini")
        let prompt = field(recognitionLabel("Translation instructions"), current.systemPrompt, recognitionLabel("Leave blank for the default instructions"))
        let key = field("API Key", "", recognitionLabel("Blank keeps the key for this endpoint"), secure: true)
        let clear = NSButton(checkboxWithTitle: recognitionLabel("Delete saved API key"), target: nil, action: nil)
        form.addArrangedSubview(clear)
        form.frame.size = form.fittingSize
        alert.accessoryView = form
        alert.addButton(withTitle: recognitionLabel("Save and use"))
        alert.addButton(withTitle: L("Cancel"))
        alert.window.initialFirstResponder = endpoint
        while alert.runModal() == .alertFirstButtonReturn {
            do {
                let config = CustomTranslationConfiguration(
                    endpointString: endpoint.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                    model: model.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                    systemPrompt: prompt.stringValue, timeoutSeconds: current.timeoutSeconds)
                let validated = try config.validated()
                let store = CustomTranslationKeychainStore()
                if clear.state == .on {
                    try store.delete()
                } else if !key.stringValue.isEmpty {
                    try store.save(secret: key.stringValue, forConfigurationKey: validated.cacheKey)
                }
                config.save()
                TranslationService.provider = .custom
                break
            } catch {
                alert.informativeText = error.localizedDescription
            }
        }
        enginePicker?.selectItem(withTitle: translationEngineTitle)
    }

    var translationEngineTitle: String {
        switch TranslationService.provider {
        case .apple where TranslationService.appleTranslationAvailable: return L("Apple (on-device)")
        case .custom: return recognitionLabel("Custom API")
        default: return L("Google Translate")
        }
    }
}
