import AppKit
import AVFoundation

/// The reading passage drawn as a conversation: one bubble per turn, the first speaker on the left
/// and the other on the right, each bubble carrying its own source, translation and speak buttons
/// inside its own frame.
@MainActor
final class ReadingChatView: NSStackView {
    enum Mode: Int {
        case source = 0
        case translation = 1
        case both = 2
    }

    /// Called with the line to read out loud, and whether the slow button asked for it.
    var onSpeak: ((String, Bool) -> Void)?
    /// Called with the practised word behind an underlined term when it is clicked.
    var onWord: ((String) -> Void)?
    /// Called with the line to open in the translate panel's Learn mode.
    var onLearn: ((String) -> Void)?
    /// Called with the line to open in the translate panel's Translate mode.
    var onTranslate: ((String) -> Void)?
    var onQuickTranslate: ((String, @escaping @MainActor (String) -> Void) -> Void)? {
        didSet { selectionBar.onQuickTranslate = onQuickTranslate }
    }
    /// Called right before the microphone opens, so playback does not bleed into the recording.
    var onWillRecord: (() -> Void)?
    /// Scores a recorded WAV of the line; the completion runs on main.
    var onAssess: ((String, URL, @escaping @MainActor (Result<PronunciationResult, Error>) -> Void) -> Void)?

    private let recorder = DictationRecorder()
    /// Plays back a line's last recording; one at a time.
    private var player: AVAudioPlayer?
    private weak var recordingBubble: BubbleView?
    private var bubbles: [BubbleView] = []
    private var globalMode: Mode = .both
    private let selectionBar = ReadingSelectionBar()
    private let autoPlayButton = NSButton(title: "Auto Play", target: nil, action: nil)
    let playbackControls = NSStackView()
    private var autoPlayIndex: Int?
    private let speedPicker = NSPopUpButton(frame: .zero, pullsDown: false)
    private let playbackRates: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 2]
    var autoPlayRate: Float? { autoPlayIndex == nil ? nil : playbackRates[speedPicker.indexOfSelectedItem] }
    var onAutoPlayRateChanged: ((Float) -> Void)?
    private(set) var isAutoPlayPaused = false
    var onPauseAutoPlay: ((Bool) -> Void)?

    @objc private func changeAutoPlayRate() {
        if let autoPlayRate { onAutoPlayRateChanged?(autoPlayRate) }
    }

    func stopAutoPlay() {
        autoPlayIndex = nil
        isAutoPlayPaused = false
        autoPlayButton.title = "Auto Play"
        bubbles.forEach { $0.isAutoPlayActive = false }
    }

    func nextAutoPlayLine() -> String? {
        guard let index = autoPlayIndex, index + 1 < bubbles.count else {
            stopAutoPlay()
            return nil
        }
        return selectAutoPlayLine(index + 1)
    }

    private func selectAutoPlayLine(_ index: Int) -> String {
        autoPlayIndex = index
        for (offset, bubble) in bubbles.enumerated() {
            bubble.isAutoPlayActive = offset == index
        }
        let bubble = bubbles[index]
        layoutSubtreeIfNeeded()
        if let scroll = enclosingScrollView, let document = scroll.documentView {
            let clip = scroll.contentView
            let frame = bubble.convert(bubble.bounds, to: document)
            let target = NSPoint(x: clip.bounds.minX, y: frame.midY - clip.bounds.height / 2)
            let constrained = clip.constrainBoundsRect(NSRect(origin: target, size: clip.bounds.size)).origin
            NSAnimationContext.runAnimationGroup { context in
                context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.35
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                clip.animator().setBoundsOrigin(constrained)
            }
        }
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let animation = CABasicAnimation(keyPath: "opacity")
            animation.fromValue = 0.55
            animation.toValue = 1
            animation.duration = 0.25
            bubble.layer?.add(animation, forKey: "activeLine")
        }
        return bubble.source
    }

    /// During Auto Play a click on a line (not on its buttons) carries playback on from that line.
    @objc private func bubbleClicked(_ recognizer: NSClickGestureRecognizer) {
        guard autoPlayIndex != nil,
              let bubble = recognizer.view as? BubbleView,
              let index = bubbles.firstIndex(where: { $0 === bubble }) else { return }
        var hit = bubble.hitTest(recognizer.location(in: bubble.superview))
        while let view = hit, view !== bubble {
            if view is NSButton { return }
            hit = view.superview
        }
        isAutoPlayPaused = false
        autoPlayButton.title = "Pause"
        onSpeak?(selectAutoPlayLine(index), false)
    }

    @objc private func toggleAutoPlay() {
        if autoPlayIndex != nil {
            isAutoPlayPaused.toggle()
            autoPlayButton.title = isAutoPlayPaused ? "Resume" : "Pause"
            onPauseAutoPlay?(isAutoPlayPaused)
        } else if !bubbles.isEmpty {
            autoPlayButton.title = "Pause"
            onSpeak?(selectAutoPlayLine(0), false)
        }
    }

    init() {
        super.init(frame: .zero)
        orientation = .vertical
        spacing = 10
        alignment = .leading
        translatesAutoresizingMaskIntoConstraints = false
        speedPicker.addItems(withTitles: playbackRates.map { "\($0)×" })
        speedPicker.selectItem(at: 2)
        speedPicker.target = self
        speedPicker.action = #selector(changeAutoPlayRate)
        speedPicker.setAccessibilityLabel("Auto Play speed")
        selectionBar.onSpeak = { [weak self] text, isSlow in
            self?.stopAutoPlay()
            self?.onSpeak?(text, isSlow)
        }
        selectionBar.onLearn = { [weak self] text in self?.onLearn?(text) }
        selectionBar.onTranslate = { [weak self] text in self?.onTranslate?(text) }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(selectionChanged),
            name: NSTextView.didChangeSelectionNotification,
            object: nil
        )
    }

    /// The bar follows the field editor rather than any one label: a selectable `NSTextField` hands
    /// its text to the window's shared editor, which is what reports the selection.
    @objc private func selectionChanged(_ note: Notification) {
        guard let editor = note.object as? NSTextView,
              let label = (editor.delegate as AnyObject?) as? LinkedLabel,
              label.isDescendant(of: self) else { return }
        let range = editor.selectedRange()
        guard range.length > 0 else {
            // Clicking the bar drops the label's selection, so a click already in flight wins.
            if !selectionBar.isPointerInside { selectionBar.hide() }
            return
        }
        let text = (editor.string as NSString).substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { selectionBar.hide(); return }
        selectionBar.show(text: text, over: editor.firstRect(forCharacterRange: range, actualRange: nil), in: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private var shown: (dialogue: ReadingDialogue, words: [String])?

    /// Rebuilds the bubbles at the current text zoom. Per-line mode overrides reset, like a new passage.
    func applyZoom() {
        guard let shown else { return }
        show(shown.dialogue, words: shown.words)
    }

    func show(_ dialogue: ReadingDialogue, words: [String]) {
        stopAutoPlay()
        shown = (dialogue, words)
        selectionBar.hide()
        arrangedSubviews.forEach { $0.removeFromSuperview() }
        autoPlayButton.target = self
        autoPlayButton.action = #selector(toggleAutoPlay)
        autoPlayButton.bezelStyle = .rounded
        playbackControls.setViews([autoPlayButton, NSTextField(labelWithString: "Speed"), speedPicker], in: .leading)
        playbackControls.spacing = 8
        bubbles = []
        for turn in dialogue.turns {
            let bubble = BubbleView(turn: turn, words: words)
            let spoken = bubble.source
            bubble.onSpeak = { [weak self] isSlow in
                self?.stopAutoPlay()
                self?.onSpeak?(spoken, isSlow)
            }
            bubble.onWord = { [weak self] word in self?.onWord?(word) }
            bubble.onLearn = { [weak self] in self?.onLearn?(spoken) }
            bubble.onReplay = { [weak self] url in self?.playRecording(url) }
            bubble.onRecord = { [weak self, weak bubble] in
                guard let bubble else { return }
                self?.toggleRecording(bubble)
            }
            let click = NSClickGestureRecognizer(target: self, action: #selector(bubbleClicked(_:)))
            // The default holds mouseDown until the click fails, so a plain click never reached the
            // underlined word inside; only a drag (which fails the click) got through.
            click.delaysPrimaryMouseButtonEvents = false
            bubble.addGestureRecognizer(click)
            bubbles.append(bubble)

            // A spacer opposite the bubble is what pushes each speaker to their own side.
            let spacer = NSView()
            spacer.setContentHuggingPriority(.init(1), for: .horizontal)
            let views: [NSView] = turn.isFirstSpeaker ? [bubble, spacer] : [spacer, bubble]
            let row = NSStackView(views: views)
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8
            row.translatesAutoresizingMaskIntoConstraints = false
            addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        }
        setGlobalMode(globalMode)
        needsLayout = true
    }

    /// Every bubble is as wide as its widest language, so switching the toolbar between source,
    /// translation and both never makes the column jump. The width is settled here rather than in
    /// `show` because the cap follows the window.
    override func layout() {
        super.layout()
        guard bounds.width > 0 else { return }
        let cap = min(bounds.width * 0.86, Self.readableColumn * Self.characterWidth)
        for bubble in bubbles {
            let width = ceil(bubble.preferredWidth(cap: cap))
            if abs(bubble.widthConstraint.constant - width) > 0.5 {
                bubble.widthConstraint.constant = width
            }
        }
    }

    /// Past roughly this many characters a line is tiring to read, however wide the window gets.
    private static let readableColumn: CGFloat = 72
    private static var characterWidth: CGFloat {
        let font = NSFont.systemFont(ofSize: TextZoom.size(sourceSize), weight: .regular)
        return NSAttributedString(string: "0", attributes: [.font: font]).size().width
    }

    /// Unscaled sizes; match the translate popup body so both windows read alike.
    static let sourceSize: CGFloat = 14
    static let translationSize: CGFloat = 14

    /// Switching the whole passage also clears every per-bubble choice, so what is on screen always
    /// matches what the toolbar says.
    func setGlobalMode(_ mode: Mode) {
        selectionBar.hide()
        globalMode = mode
        bubbles.forEach { $0.apply(global: mode, clearingOverride: true) }
    }

    var currentMode: Mode { globalMode }

    /// One recording at a time: any mic click while recording stops it and scores that line.
    private func toggleRecording(_ bubble: BubbleView) {
        if recorder.isRecording {
            guard let active = recordingBubble, let url = recorder.stop() else { return }
            recordingBubble = nil
            active.setRecording(.scoring)
            // The recorder reuses one file, so each line keeps its own copy for replay.
            // Boosted for replay only; scoring gets the raw file.
            if let copy = DictationRecorder.normalizedCopy(of: url) { active.setRecordingURL(copy) }
            onAssess?(active.source, url) { [weak active] result in active?.showAssessment(result) }
            return
        }
        player?.stop()
        onWillRecord?()
        // Finishing the line sends it for scoring without a second click.
        recorder.onSilence = { [weak self, weak bubble] in
            guard let self, let bubble, self.recordingBubble === bubble else { return }
            self.toggleRecording(bubble)
        }
        recorder.start(wav: true) { [weak self, weak bubble] started in
            guard let bubble else { return }
            if started {
                self?.recordingBubble = bubble
                bubble.setRecording(.recording)
            } else {
                bubble.showAssessment(.failure(NSError(domain: "Pronunciation", code: 3, userInfo: [
                    NSLocalizedDescriptionKey: "Microphone unavailable. Allow access in System Settings > Privacy & Security.",
                ])))
            }
        }
    }

    private func playRecording(_ url: URL) {
        player?.stop()
        player = try? AVAudioPlayer(contentsOf: url)
        player?.play()
    }

    /// Loading, playing and paused belong to one line at one speed; every other button is idle.
    func updateSpeech(line: String?, isSlow: Bool, action: SpeechButtonAction) {
        for bubble in bubbles {
            bubble.applySpeech(bubble.source == line ? action : .play, isSlow: isSlow)
        }
        selectionBar.applySpeech(selectionBar.text == line ? action : .play, isSlow: isSlow)
    }

    // MARK: - One turn

    private final class BubbleView: NSView {
        var onSpeak: ((Bool) -> Void)?
        var onLearn: (() -> Void)?
        var onRecord: (() -> Void)?
        var onReplay: ((URL) -> Void)?
        private var recordingURL: URL?
        var onWord: ((String) -> Void)? {
            didSet { sourceLabel.onWord = onWord }
        }
        /// Set while this line is pinned to both languages; clearing it hands the line back to the
        /// toolbar's choice.
        private var isForcedBoth = false
        let source: String
        /// The row of buttons, inside the bubble under a hairline and always visible.
        let controls = NSStackView()
        /// Driven by `ReadingChatView.layout`; see `preferredWidth`.
        private(set) lazy var widthConstraint: NSLayoutConstraint = {
            let constraint = widthAnchor.constraint(equalToConstant: 240)
            constraint.priority = .init(999)
            constraint.isActive = true
            return constraint
        }()

        private let sourceLabel = LinkedLabel(wrappingLabelWithString: "")
        private let textDivider = NSBox()
        private let translationLabel = NSTextField(wrappingLabelWithString: "")
        private let bothButton: NSButton
        private let speakButton: NSButton
        private let slowButton: NSButton
        private let learnButton: NSButton
        private let recordButton: NSButton
        private let replayButton: NSButton
        private weak var pill: NSStackView?
        /// Score and per-word feedback from the last reading; hidden until the first one.
        private let assessmentLabel = NSTextField(wrappingLabelWithString: "")
        /// The source as first drawn, so each new score recolors from a clean slate.
        private var baseSource = NSAttributedString()
        private let isFirstSpeaker: Bool
        private var globalMode: Mode = .both

        init(turn: ReadingDialogue.Turn, words: [String]) {
            isFirstSpeaker = turn.isFirstSpeaker
            let plainSource = ReadingHighlight.inlineCode(turn.source)
            let plainTranslation = ReadingHighlight.inlineCode(turn.translation)
            source = plainSource.text
            bothButton = Self.smallButton(title: "")
            speakButton = Self.smallButton(title: "")
            slowButton = Self.smallButton(title: "")
            learnButton = Self.smallButton(title: "")
            recordButton = Self.smallButton(title: "")
            replayButton = Self.smallButton(title: "")
            super.init(frame: .zero)
            translatesAutoresizingMaskIntoConstraints = false
            wantsLayer = true
            layer?.cornerRadius = 14
            layer?.borderWidth = 1
            updateLayerColors()

            sourceLabel.attributedStringValue = ReadingHighlight.applyCodeFont(
                plainSource.spans,
                to: ReadingHighlight.attributed(
                    source,
                    words: words,
                    font: .systemFont(ofSize: TextZoom.size(ReadingChatView.sourceSize), weight: .regular),
                    color: .labelColor,
                    linked: true
                ),
                size: TextZoom.size(ReadingChatView.sourceSize)
            )
            baseSource = sourceLabel.attributedStringValue
            sourceLabel.allowsEditingTextAttributes = true
            sourceLabel.isSelectable = true
            let translationSize = TextZoom.size(ReadingChatView.translationSize)
            translationLabel.attributedStringValue = ReadingHighlight.applyCodeFont(
                plainTranslation.spans,
                to: NSAttributedString(string: plainTranslation.text, attributes: [
                    .font: NSFont.systemFont(ofSize: translationSize, weight: .regular),
                    .foregroundColor: NSColor.labelColor
                ]),
                size: translationSize
            )
            // Without this the field editor redraws the text in its default font on click.
            translationLabel.allowsEditingTextAttributes = true
            translationLabel.isSelectable = true

            bothButton.target = self
            bothButton.action = #selector(bothClicked)
            speakButton.target = self
            speakButton.action = #selector(speakClicked)
            slowButton.target = self
            slowButton.action = #selector(speakSlowClicked)
            learnButton.target = self
            learnButton.action = #selector(learnClicked)
            symbolize(learnButton, symbol: "brain.head.profile", title: "Learn this line")
            recordButton.target = self
            recordButton.action = #selector(recordClicked)
            setRecording(.idle)
            replayButton.target = self
            replayButton.action = #selector(replayClicked)
            symbolize(replayButton, symbol: "play.circle", title: "Play back your recording")
            replayButton.isEnabled = false
            assessmentLabel.font = .systemFont(ofSize: TextZoom.size(11), weight: .regular)
            assessmentLabel.textColor = .secondaryLabelColor
            assessmentLabel.isSelectable = true
            assessmentLabel.isHidden = true
            // Each symbol has its own intrinsic width, so the buttons only line up once every cell
            // is the same square. Thin dividers give each action room to breathe.
            let buttonList = [speakButton, slowButton, bothButton, learnButton]
            for (index, button) in buttonList.enumerated() {
                if index > 0 {
                    controls.addArrangedSubview(Self.verticalDivider())
                }
                button.widthAnchor.constraint(equalToConstant: Self.buttonSide).isActive = true
                button.heightAnchor.constraint(equalToConstant: Self.buttonSide).isActive = true
                controls.addArrangedSubview(button)
            }
            applyBothButton()
            applySpeech(.play, isSlow: false)
            controls.orientation = .horizontal
            controls.alignment = .centerY
            controls.spacing = Self.buttonGap
            controls.translatesAutoresizingMaskIntoConstraints = false
            controls.setContentHuggingPriority(.required, for: .horizontal)
            controls.setContentCompressionResistancePriority(.required, for: .horizontal)

            // A spacer on the far side keeps the buttons under the speaker's own edge.
            let pusher = NSView()
            pusher.setContentHuggingPriority(.init(1), for: .horizontal)
            let controlsRow = NSStackView(views: isFirstSpeaker ? [controls, pusher] : [pusher, controls])
            controlsRow.orientation = .horizontal
            controlsRow.spacing = 0

            textDivider.boxType = .separator
            textDivider.translatesAutoresizingMaskIntoConstraints = false

            let separator = NSBox()
            separator.boxType = .separator
            separator.translatesAutoresizingMaskIntoConstraints = false

            // Record and replay share a pill beside the line they score.
            let pill = NSStackView(views: [recordButton, replayButton])
            pill.orientation = .horizontal
            pill.spacing = 2
            pill.edgeInsets = NSEdgeInsets(top: 1, left: 6, bottom: 1, right: 6)
            pill.wantsLayer = true
            pill.layer?.cornerRadius = 11
            // NSStackView sizes itself by its own hugging, not content hugging; without this the
            // row hands its spare width to the pill instead of the text.
            pill.setHuggingPriority(.required, for: .horizontal)
            pill.setContentCompressionResistancePriority(.required, for: .horizontal)
            self.pill = pill
            for button in [recordButton, replayButton] {
                button.widthAnchor.constraint(equalToConstant: Self.buttonSide).isActive = true
                button.heightAnchor.constraint(equalToConstant: Self.buttonSide).isActive = true
            }
            sourceLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            sourceLabel.setContentHuggingPriority(.init(1), for: .horizontal)
            let sourceRow = NSStackView(views: [sourceLabel, pill])
            sourceRow.orientation = .horizontal
            sourceRow.alignment = .top
            sourceRow.spacing = 8

            let stack = NSStackView(views: [sourceRow, assessmentLabel, textDivider, translationLabel, separator, controlsRow])
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 5
            stack.setCustomSpacing(6, after: sourceRow)
            stack.setCustomSpacing(6, after: textDivider)
            stack.setCustomSpacing(7, after: translationLabel)
            stack.setCustomSpacing(4, after: separator)
            stack.translatesAutoresizingMaskIntoConstraints = false
            addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.padding),
                stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.padding),
                stack.topAnchor.constraint(equalTo: topAnchor, constant: 9),
                stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
                sourceRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
                assessmentLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
                textDivider.widthAnchor.constraint(equalTo: stack.widthAnchor),
                translationLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
                separator.widthAnchor.constraint(equalTo: stack.widthAnchor),
                controlsRow.widthAnchor.constraint(equalTo: stack.widthAnchor)
            ])
        }

        override func layout() {
            super.layout()
            updateLayerColors()
        }

        var isAutoPlayActive = false {
            didSet { updateLayerColors() }
        }

        private func updateLayerColors() {
            let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            effectiveAppearance.performAsCurrentDrawingAppearance {
                layer?.backgroundColor = (isFirstSpeaker
                    ? NSColor.adaptive(light: .black.withAlphaComponent(0.04), dark: .labelColor.withAlphaComponent(0.08))
                    : NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.22 : 0.1)).cgColor
                layer?.borderColor = (isFirstSpeaker
                    ? NSColor.adaptive(light: .black.withAlphaComponent(0.06), dark: .separatorColor)
                    : NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.35 : 0.18)).cgColor
                layer?.borderWidth = isAutoPlayActive ? 3 : 1
                if isAutoPlayActive {
                    layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.35 : 0.18).cgColor
                    layer?.borderColor = NSColor.controlAccentColor.cgColor
                }
                pill?.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(isDark ? 0.1 : 0.06).cgColor
            }
        }

        private static let padding: CGFloat = 12
        private static let buttonSide: CGFloat = 20
        private static let buttonGap: CGFloat = 8

        private static func verticalDivider() -> NSView {
            let view = VerticalDivider()
            view.translatesAutoresizingMaskIntoConstraints = false
            view.widthAnchor.constraint(equalToConstant: 1).isActive = true
            view.heightAnchor.constraint(equalToConstant: 11).isActive = true
            return view
        }

        /// The bubble is sized by whichever is widest: the source, the translation, or the row of
        /// buttons. Measuring the hidden language too is what stops the width from moving when the
        /// toolbar switches mode.
        func preferredWidth(cap: CGFloat) -> CGFloat {
            let chrome = Self.padding * 2
            let textCap = max(cap - chrome, 60)
            let pillWidth = Self.buttonSide * 2 + 2 + 12 + 8
            let widest = max(Self.measure(sourceLabel.attributedStringValue, cap: textCap - pillWidth) + pillWidth,
                             Self.measure(translationLabel.attributedStringValue, cap: textCap))
            // 4 buttons + 3 dividers (1pt each) + 6 gaps
            let buttons = Self.buttonSide * 4 + 3 * 1 + Self.buttonGap * 6
            return ReadingBubbleWidth.clamp(text: widest, buttons: buttons, chrome: chrome, cap: cap)
        }

        private static func measure(_ text: NSAttributedString, cap: CGFloat) -> CGFloat {
            guard text.length > 0 else { return 0 }
            let box = NSSize(width: cap, height: .greatestFiniteMagnitude)
            let rect = text.boundingRect(with: box, options: [.usesLineFragmentOrigin, .usesFontLeading])
            // The label pads each line fragment, so the measured text needs the same slack.
            return min(ceil(rect.width) + 4, cap)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        func apply(global mode: Mode, clearingOverride: Bool) {
            globalMode = mode
            if clearingOverride { isForcedBoth = false }
            let shown: Mode = isForcedBoth ? .both : mode
            // Both languages always stay on screen; the one not chosen is blurred until clicked.
            translationLabel.isHidden = translationLabel.stringValue.isEmpty
            textDivider.isHidden = translationLabel.isHidden
            setBlurred(sourceLabel, shown == .translation && !translationLabel.isHidden)
            setBlurred(translationLabel, shown == .source)
            applyBothButton()
        }

        /// Blur lives on a layer and a click recognizer only while blurred; revealing drops both and
        /// puts the original text back, so the label renders and selects exactly as before.
        private func setBlurred(_ label: NSTextField, _ blurred: Bool) {
            let isBlurred = label.layer?.filters?.isEmpty == false
            guard blurred != isBlurred else { return }
            let text = label.attributedStringValue
            if blurred {
                label.wantsLayer = true
                label.layerUsesCoreImageFilters = true
                label.layer?.filters = [CIFilter(name: "CIGaussianBlur", parameters: [kCIInputRadiusKey: 5])!]
                label.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(blurredClicked)))
            } else {
                label.layer?.filters = nil
                label.layerUsesCoreImageFilters = false
                label.wantsLayer = false
                label.gestureRecognizers.forEach { label.removeGestureRecognizer($0) }
            }
            label.isSelectable = !blurred
            label.toolTip = blurred ? "Click to reveal" : nil
            label.attributedStringValue = text
        }

        @objc private func blurredClicked() {
            isForcedBoth = true
            apply(global: globalMode, clearingOverride: false)
            // Mở lớp mờ là nghe luôn câu nguồn, khỏi bấm thêm nút loa.
            onSpeak?(false)
        }

        /// The button is lit only while it overrides the toolbar, so it always reads as "this line
        /// is doing something of its own".
        private func applyBothButton() {
            let title = isForcedBoth ? "Follow the toolbar again" : "Show both languages"
            symbolize(bothButton, symbol: "translate", title: title)
            bothButton.contentTintColor = isForcedBoth ? .controlAccentColor : .secondaryLabelColor
        }

        private func symbolize(_ button: NSButton, symbol: String, title: String) {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?
                .withSymbolConfiguration(.init(pointSize: 11.5, weight: .regular))
            button.imagePosition = .imageOnly
            button.toolTip = title
            button.setAccessibilityLabel(title)
        }

        /// Only the button that asked for the audio shows its state; the other stays on its idle
        /// symbol, so it is always clear which speed is running.
        func applySpeech(_ action: SpeechButtonAction, isSlow: Bool) {
            style(speakButton, action: action.applies(whenSlow: false, activeIsSlow: isSlow), idle: "speaker.wave.2", label: "line")
            style(slowButton, action: action.applies(whenSlow: true, activeIsSlow: isSlow), idle: "tortoise", label: "line slowly")
        }

        private func style(_ button: NSButton, action: SpeechButtonAction, idle: String, label: String) {
            ReadingSelectionBar.style(button, action: action, idle: idle, label: label)
        }

        @objc private func bothClicked() {
            isForcedBoth.toggle()
            apply(global: globalMode, clearingOverride: false)
        }

        @objc private func learnClicked() { onLearn?() }
        @objc private func recordClicked() { onRecord?() }
        @objc private func replayClicked() { if let recordingURL { onReplay?(recordingURL) } }

        func setRecordingURL(_ url: URL) {
            if let old = recordingURL { try? FileManager.default.removeItem(at: old) }
            recordingURL = url
            replayButton.isEnabled = true
        }

        enum RecordingState { case idle, recording, scoring }

        func setRecording(_ state: RecordingState) {
            switch state {
            case .idle:
                symbolize(recordButton, symbol: "mic", title: "Read this line aloud for a pronunciation score")
                recordButton.contentTintColor = .secondaryLabelColor
            case .recording:
                symbolize(recordButton, symbol: "stop.circle.fill", title: "Stop and score")
                recordButton.contentTintColor = .systemRed
            case .scoring:
                symbolize(recordButton, symbol: "ellipsis", title: "Scoring")
                recordButton.contentTintColor = .secondaryLabelColor
            }
            recordButton.isEnabled = state != .scoring
        }

        /// Colors each word by its accuracy and lists the weak sounds under the line.
        func showAssessment(_ result: Result<PronunciationResult, Error>) {
            setRecording(.idle)
            assessmentLabel.isHidden = false
            switch result {
            case let .failure(error):
                assessmentLabel.textColor = .systemRed
                assessmentLabel.stringValue = error.localizedDescription
            case let .success(assessment):
                let colored = NSMutableAttributedString(attributedString: baseSource)
                // Tint the whole line by the overall score: LLM scoring lists only faulty words (and
                // sometimes the whole line, which matches no word), so the score is what the rest
                // of the line says. Faults recolor their own words below.
                let base: NSColor = assessment.score < 60 ? .systemRed : assessment.score < 80 ? .systemOrange : .systemGreen
                colored.addAttribute(.foregroundColor, value: base, range: NSRange(location: 0, length: colored.length))
                for (range, word) in PronunciationHighlight.ranges(of: assessment.words, in: source) {
                    colored.addAttribute(.foregroundColor, value: Self.color(for: word), range: range)
                    if word.isOmitted {
                        colored.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: range)
                    }
                }
                sourceLabel.attributedStringValue = colored
                let header = assessment.header
                let feedback = assessment.feedbackLines
                assessmentLabel.textColor = feedback.isEmpty && assessment.score >= 80 ? .systemGreen : .secondaryLabelColor
                assessmentLabel.stringValue = ([header] + (feedback.isEmpty ? ["All words clear."] : feedback)).joined(separator: "\n")
            }
        }

        private static func color(for word: PronunciationResult.Word) -> NSColor {
            // ponytail: the model lists only faulty words, so every listed word is red.
            .systemRed
        }

        @objc private func speakClicked() { onSpeak?(false) }
        @objc private func speakSlowClicked() { onSpeak?(true) }

        private static func smallButton(title: String) -> NSButton {
            let button = NSButton(title: title, target: nil, action: nil)
            button.isBordered = false
            button.font = .systemFont(ofSize: 10, weight: .regular)
            button.contentTintColor = .secondaryLabelColor
            button.setButtonType(.momentaryChange)
            button.translatesAutoresizingMaskIntoConstraints = false
            return button
        }
    }

    /// A wrapping label that reports which practised word was clicked. The field editor is not
    /// involved: the click is mapped to a character with the label's own attributed string, so it
    /// works whether or not the label ever takes focus.
    private final class LinkedLabel: NSTextField {
        var onWord: ((String) -> Void)?

        override func mouseDown(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            if isSelectable, let word = word(at: point) {
                onWord?(word)
                return
            }
            super.mouseDown(with: event)
        }

        /// Once the label has been clicked, the shared field editor sits on top and swallows clicks,
        /// so a click on an underlined word is claimed here before it reaches the editor.
        override func hitTest(_ point: NSPoint) -> NSView? {
            let local = convert(point, from: superview)
            if isSelectable, bounds.contains(local), word(at: local) != nil { return self }
            return super.hitTest(point)
        }

        override func resetCursorRects() {
            super.resetCursorRects()
            addCursorRect(bounds, cursor: .arrow)
        }

        private func word(at point: NSPoint) -> String? {
            let textRect = cell?.drawingRect(forBounds: bounds) ?? bounds
            let storage = NSTextStorage(attributedString: attributedStringValue)
            let container = NSTextContainer(size: NSSize(width: textRect.width, height: .greatestFiniteMagnitude))
            container.lineFragmentPadding = 2
            let layout = NSLayoutManager()
            layout.addTextContainer(container)
            storage.addLayoutManager(layout)
            layout.ensureLayout(for: container)
            let location = NSPoint(x: point.x - textRect.minX,
                                   y: isFlipped ? point.y - textRect.minY : textRect.maxY - point.y)
            let glyph = layout.glyphIndex(for: location, in: container)
            guard glyph < layout.numberOfGlyphs,
                  layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
                    .insetBy(dx: -2, dy: -2).contains(location) else { return nil }
            let index = layout.characterIndexForGlyph(at: glyph)
            guard index < storage.length else { return nil }
            return storage.attribute(ReadingHighlight.wordAttribute, at: index, effectiveRange: nil) as? String
        }
    }

    /// A 1pt wide vertical hairline between buttons, matching the current theme.
    private final class VerticalDivider: NSView {
        init() {
            super.init(frame: .zero)
            wantsLayer = true
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override func layout() {
            super.layout()
            effectiveAppearance.performAsCurrentDrawingAppearance {
                layer?.backgroundColor = NSColor.separatorColor.cgColor
            }
        }
    }
}
