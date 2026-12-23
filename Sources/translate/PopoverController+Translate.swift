// Translate / Learn / Images requests, history records, and copy-out of the result.
import AppKit
import Carbon.HIToolbox

extension PopoverController {
    func translateAtCursor(forceSimulatedCopy: Bool = false) {
        beginAtCursor(loading: PopoverFeedback.translating, forceSimulatedCopy: forceSimulatedCopy) { [weak self] resolved in
            guard let self else { return }
            guard self.prepareInputFromSelection(resolved) else { return }
            self.lastExecutionMode = .translate
            let generation = self.beginRequest()
            self.setResultText(PopoverFeedback.translating)
            self.reflowLayout()
            self.presentPanel(activatesApp: true, restoresPreviousAppOnCloseValue: false)
            self.performTranslate(generation: generation)
        }
    }

    /// Shows the panel right away with `loading`, then resolves the selection off the main thread
    /// and hands the result back on main. The read waits for modifier release and polls the
    /// pasteboard for up to ~1s, which used to delay the panel by that whole amount.
    ///
    /// The panel is shown without activating the app: the simulated Command+C has to land in
    /// whichever app owns the selection, so activation only happens once the read is done.
    func beginAtCursor(
        loading: String,
        forceSimulatedCopy: Bool = false,
        handler: @escaping @MainActor (TranslatableInputResolution) -> Void
    ) {
        // Without Accessibility both paths are dead (no AXSelectedText, no synthetic Command+C),
        // so prompt and stop instead of silently translating stale clipboard content.
        // A selection inside one of our own windows (Study, New words) has to be read before the
        // panel opens: the panel becoming key clears the text view's selection, so both the
        // accessibility probe and the simulated Command+C would come back empty.
        if let text = ownWindowSelection() {
            previousApp = NSWorkspace.shared.frontmostApplication
            let resolved = TranslatableInputResolution(input: .text(text), source: .selection, accessibilityError: nil)
            if !panel.isVisible {
                invalidateTranslationRequest()
                invalidateSpeech(stopPlayback: true)
                setPendingImage(nil)
                clearStatus()
                setResultText(loading)
            }
            handler(resolved)
            return
        }
        guard AXIsProcessTrusted() else {
            requestAccessibilityPermissionIfNeeded(forcePrompt: true)
            showEmptySelectionPanel(message: PopoverFeedback.accessibilityRequired)
            return
        }
        translator?.prewarm()
        previousApp = NSWorkspace.shared.frontmostApplication
        let pointer = NSEvent.mouseLocation
        if !panel.isVisible {
            showMousePoint = pointer
            invalidateTranslationRequest()
            invalidateSpeech(stopPlayback: true)
            setPendingImage(nil)
            inputTextView.string = ""
            clearStatus()
            setResultText(loading)
            reflowLayout()
            updateBusyState()
            presentPanel(activatesApp: false, restoresPreviousAppOnCloseValue: false)
        } else if !isPinned {
            movePanelToPointer(pointer)
            panel.makeKeyAndOrderFront(nil)
        }

        #if DEBUG
        let hotkeyStart = DispatchTime.now()
        #endif
        let simulateCopy = PopoverIntegrationPolicy.shouldSimulateCopy(
            force: forceSimulatedCopy,
            configured: config.ui.simulateCopy
        )
        DispatchQueue.global(qos: .userInitiated).async {
            var resolved: TranslatableInputResolution?
            var failure: String?
            do {
                resolved = try SelectionReader.resolveTranslatableInputWithDiagnostics(
                    simulateCopy: simulateCopy,
                    forceCopy: forceSimulatedCopy
                )
            } catch {
                failure = "Error: \(error)"
            }
            let result = resolved
            let message = failure
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                #if DEBUG
                NSLog("[NTranslate][timing] hotkey to handler=\(SelectionReader.ms(since: hotkeyStart))")
                #endif
                if let message {
                    self.showEmptySelectionPanel(message: message)
                } else if let result {
                    handler(result)
                } else {
                    self.showEmptySelectionPanel()
                }
            }
        }
    }

    /// Selected text in one of our own key windows, excluding the translate panel itself so a
    /// selection inside the panel's own input doesn't hijack the hotkey.
    private func ownWindowSelection() -> String? {
        guard let key = NSApp.keyWindow, key !== panel else { return nil }
        guard let textView = key.firstResponder as? NSTextView else { return nil }
        let range = textView.selectedRange()
        guard range.length > 0 else { return nil }
        let text = (textView.string as NSString).substring(with: range)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// Loads an already-read selection into the main input pane. Returns false when it handled the
    /// failure path (over-length text) and the caller should stop.
    func prepareInputFromSelection(_ resolved: TranslatableInputResolution) -> Bool {
        if !isPinned { showMousePoint = NSEvent.mouseLocation }
        if resolved.accessibilityError != nil {
            setStatus(PopoverFeedback.accessibilityFallbackNote(source: resolved.source))
        } else {
            clearStatus()
        }
        invalidateTranslationRequest()
        invalidateSpeech(stopPlayback: true)
        inputContextLabel.stringValue = ""
        inputContextLabel.toolTip = nil
        inputContextLabel.isHidden = true
        switch resolved.input {
        case let .text(text):
            setPendingImage(nil)
            inputTextView.string = text
            guard text.count <= config.maxTranslateLength else {
                setResultText(PopoverFeedback.textTooLong)
                reflowLayout()
                updateBusyState()
                presentPanel(activatesApp: true, restoresPreviousAppOnCloseValue: false)
                return false
            }
            updateLanguageSelection(for: text)
        case let .image(data):
            inputTextView.string = ""
            setPendingImage(data)
        }
        return true
    }

    @objc func runTranslate() {
        lastExecutionMode = .translate
        invalidateSpeech(stopPlayback: true)
        performTranslate(generation: nil)
    }

    func performTranslate(generation existingGeneration: Int?, bypassCache: Bool = false) {
        invalidateCurrentRecord()
        closeFollowUpPanesIfSourceChanged(inputTextView.string.trimmingCharacters(in: .whitespacesAndNewlines))
        // Re-running the same source keeps the follow-up conversation; only a source change (which
        // already dropped the pane above) resets the Ask field.
        if qaSection == nil {
            qaInputField.stringValue = ""
            qaInputField.isHidden = true
        }
        let generation = existingGeneration ?? beginRequest()
        guard let translator else {
            finishRequest(generation: generation)
            return
        }
        if existingGeneration == nil {
            setResultText(PopoverFeedback.translating)
            reflowLayout()
        }
        if let image = pendingImage {
            // The image's language is unknown until the model reads it, so a fixed target can end up
            // equal to the source ("translate Vietnamese into Vietnamese") and the model just echoes
            // the transcription back. Send the auto-detect target instead and let the prompt switch
            // away when the two collide.
            let targetLang = LanguageDetector.normalizeTarget(
                selectedTargetLanguage(),
                targetLanguages: config.targetLanguages,
                fallback: config.resolvedNativeLang
            )
            imageStreamAdoptedSource = false
            // On-device OCR fills the source pane with raw text while the model still reads the image;
            // the model's own transcription replaces it once it arrives.
            VisionOCR.recognize(image) { [weak self] text in
                Task { @MainActor in self?.showOCRPreview(text, generation: generation) }
            }
            mainRequest = translator.translateImage(
                image,
                targetLang: targetLang,
                onPartial: { [weak self] partial in
                    Task { @MainActor in
                        self?.appendStreamedResult(partial, generation: generation, scope: .main)
                    }
                },
                onSourceText: { [weak self] source in
                    Task { @MainActor in
                        self?.adoptStreamedTranscription(source, generation: generation)
                    }
                }
            ) { [weak self] result in
                Task { @MainActor in self?.finishImageTranslation(result, generation: generation) }
            }
            return
        }
        let text = inputTextView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isSourceTextRunnable(text, invalidatingRequest: true) else { return }
        let sourceWasAutoDetect = selectedSourceLanguage() == LanguageDetector.autoDetect
        let pair = resolvedLanguagePair(for: text)
        updateLanguageSelection(for: text)
        if !bypassCache, let record = historyStore.reusableRecord(
            mode: .translate,
            sourceText: text,
            sourceLanguage: pair.source,
            targetLanguage: pair.target,
            sourceIsAutoDetect: sourceWasAutoDetect
        ) {
            applyReusableRecord(record, mode: .translate, generation: generation)
            finishRequest(generation: generation)
            return
        }
        if PopoverIntegrationPolicy.shouldPrefetchSource(
            enabled: config.autoPrefetchSpeech,
            hasPendingImage: pendingImage != nil,
            text: text
        ), PopoverIntegrationPolicy.shouldPrefetchSource(
            selected: selectedSourceLanguage(),
            resolved: resolvedSourceLanguage
        ) {
            prefetchSpeech(sourceSpeechIdentity(recordID: nil), translationGeneration: generation)
        }
        let requestSource = pair.source == LanguageDetector.autoDetect
            ? LanguageDetector.confidentSourceLanguage(text, target: pair.target, candidates: config.languages) ?? pair.source
            : pair.source
        mainRequest = translator.translate(
            text,
            sourceLang: requestSource,
            targetLang: pair.target,
            onPartial: { [weak self] partial in
                Task { @MainActor in
                    self?.appendStreamedResult(partial, generation: generation, scope: .main)
                }
            }
        ) { [weak self] result in
            Task { @MainActor in self?.finishTextTranslation(result, generation: generation, source: text, pair: pair, bypassCache: bypassCache) }
        }
    }

    /// Raw Vision text shown while image mode is still active, so a retry still sends the image.
    func showOCRPreview(_ text: String, generation: Int) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard generation == requestGeneration, pendingImage != nil, !imageStreamAdoptedSource, !text.isEmpty else { return }
        inputTextView.string = text
        imagePlaceholderLabel.isHidden = true
        reflowLayout()
    }

    /// The transcription arrives before the translation, so the input pane can drop image mode mid
    /// stream and show real text while the translation is still being written.
    func adoptStreamedTranscription(_ text: String, generation: Int) {
        guard generation == requestGeneration, pendingImage != nil, !text.isEmpty else { return }
        inputTextView.string = text
        setPendingImage(nil)
        imageStreamAdoptedSource = true
        resolvedSourceLanguage = LanguageDetector.detectedLanguage(text)
        reflowLayout()
    }

    func finishImageTranslation(_ result: Result<Translator.ImageTranslation, Error>, generation: Int) {
        defer { finishRequest(generation: generation) }
        guard generation == requestGeneration, pendingImage != nil || imageStreamAdoptedSource else { return }
        invalidateCurrentRecord()
        switch result {
        case let .success(value):
            // Once the model returns a transcription, drop image mode: the source pane now holds
            // real text, so speak / subtranslate / Q&A / save all work as they do for text input.
            if !value.sourceText.isEmpty {
                inputTextView.string = value.sourceText
                setPendingImage(nil)
                applyImageLanguages(value)
            }
            setResultText(value.translation)
            if !value.sourceText.isEmpty {
                prefetchSpeech(sourceSpeechIdentity(), translationGeneration: nil)
            }
            prefetchSpeech(resultSpeechIdentity(), translationGeneration: nil)
        case let .failure(error):
            if PopoverFeedback.userFacingError(error) == PopoverFeedback.stopped { return }
            setResultText(PopoverFeedback.userFacingError(error), style: .error)
        }
        reflowLayout()
        textView.scrollToBeginningOfDocument(nil)
        updateBusyState()
    }

    /// Adopts the languages the model reported for an image, so the pane labels, speech models and
    /// any follow-up translation match what was actually transcribed and produced.
    func applyImageLanguages(_ value: Translator.ImageTranslation) {
        let source = value.sourceLanguage.isEmpty
            ? LanguageDetector.detectedLanguage(value.sourceText)
            : value.sourceLanguage
        selectLanguage(source, kind: .source)
        resolvedSourceLanguage = source
        if !value.targetLanguage.isEmpty, value.targetLanguage != source {
            selectLanguage(value.targetLanguage, kind: .target)
            UserDefaults.standard.set(value.targetLanguage, forKey: Self.lastTargetLangKey)
        }
        updatePaneLanguageLabels()
    }

    func finishTextTranslation(_ result: Result<TranslationResult, Error>, generation: Int, source: String, pair: (source: String, target: String), bypassCache: Bool = false) {
        defer { finishRequest(generation: generation) }
        guard generation == requestGeneration, pendingImage == nil else { return }
        switch result {
        case let .success(value):
            if selectedSourceLanguage() == LanguageDetector.autoDetect {
                resolvedSourceLanguage = value.sourceLanguage
            }
            let sourceLanguage = effectiveSourceLanguage(for: source)
            let record = TranslationRecord(
                id: UUID(), timestamp: Date(), mode: .translate, sourceText: source, resultText: value.text,
                sourceLanguage: sourceLanguage, targetLanguage: pair.target,
                sourceAudioPath: nil, resultAudioPath: nil, isSaved: false
            )
            setResultText(value.text)
            do {
                let stored = try storeResult(record, generation: generation, bypassCache: bypassCache)
                if stored.id != record.id && !bypassCache {
                    pendingSourceSpeech.removeValue(forKey: generation)
                    applyReusableRecord(stored, mode: .translate, generation: generation)
                } else {
                    currentRecordID = stored.id
                    attachPendingSourceSpeech(for: generation, recordID: stored.id)
                    _historyWindowController?.reloadHistory()
                    prefetchSpeech(sourceSpeechIdentity(recordID: stored.id), translationGeneration: generation)
                    prefetchSpeech(resultSpeechIdentity(recordID: stored.id), translationGeneration: nil)
                    updatePaneLanguageLabels()
                    // A request outlives the panel now, so a finished answer must not grab the
                    // clipboard behind the user's back after they dismissed it.
                    if config.ui.autoCopy, panel.isVisible {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(value.text, forType: .string)
                        flashCopied()
                    }
                    maybeHintSubtranslate()
                }
            } catch {
                currentRecordID = nil
                setStatus("History failed: \(error.localizedDescription)", autoClearAfter: 12)
            }
        case let .failure(error):
            invalidateCurrentRecord()
            let message = PopoverFeedback.userFacingError(error)
            if message == PopoverFeedback.stopped {
                // Stop is itself a `.loading` call, so the stream throttle would swallow it and
                // leave the card showing the text from up to one window earlier.
                lastLearnCardRender = .distantPast
                if lastStreamedMain.isEmpty {
                    setResultText(PopoverFeedback.stopped, style: .loading)
                } else {
                    setResultText(lastStreamedMain, style: .loading)
                }
            } else {
                setResultText(message, style: .error)
                // A malformed response used to be dumped into the pane as raw JSON. Keep it for
                // debugging, but behind the tooltip instead of in the user's face.
                let raw = lastStreamedMain
                if !raw.isEmpty, raw.hasPrefix("{") || raw.hasPrefix("```"), error is Translator.ResponseError {
                    textView.toolTip = raw
                }
            }
        }
        reflowLayout()
        textView.scrollToBeginningOfDocument(nil)
        updateBusyState()
    }

    @objc func runImages() {
        runImageSearch(text: inputTextView.string)
    }

    @objc func runSubImages() {
        runImageSearch(text: subSection?.sourceText ?? "")
    }

    func runImageSearch(text: String) {
        guard pendingImage == nil, let translator else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard trimmed.count <= config.maxTranslateLength else { setStatus(PopoverFeedback.textTooLong); return }
        setStatus("Generating search query...")
        translator.imageSearchQuery(trimmed) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                if let url = PopoverIntegrationPolicy.resolvedImageSearchURL(queryResult: result, fallbackText: trimmed) {
                    NSWorkspace.shared.open(url)
                }
                switch result {
                case .success:
                    self.setStatus("Opened Google Images")
                case .failure:
                    self.setStatus("Image query failed; searched source text")
                }
                self.updateBusyState()
            }
        }
    }
}
