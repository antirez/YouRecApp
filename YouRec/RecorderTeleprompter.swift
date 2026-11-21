import SwiftUI
import UIKit

enum PromptMode: String {
    case scroll, duration
}

private enum PromptBackground: String, CaseIterable {
    case light, medium, dark, outline

    var title: String {
        switch self {
        case .light: "Light shade"
        case .medium: "Medium shade"
        case .dark: "Dark shade"
        case .outline: "Outline only"
        }
    }

    var opacity: Double {
        switch self {
        case .light: 0.22
        case .medium: 0.48
        case .dark: 0.80
        case .outline: 0
        }
    }
}

// Drawing the white face over the stroked glyph keeps the border outside the
// letter. A single centered stroke eats into narrow stems at small text sizes.
private final class PromptLabel: UILabel {
    private var whiteFace: UILabel?

    func configure(text: String, background: PromptBackground, points: Double) {
        let readerFont = UIFontMetrics(forTextStyle: .title2).scaledFont(
            for: .systemFont(ofSize: CGFloat(points), weight: .semibold), compatibleWith: traitCollection)
        font = readerFont
        var attributes: [NSAttributedString.Key: Any] = [.font: readerFont, .foregroundColor: UIColor.white]
        if background == .outline {
            let face = whiteFace ?? UILabel()
            face.numberOfLines = numberOfLines
            face.lineBreakMode = lineBreakMode
            face.isAccessibilityElement = false
            face.attributedText = NSAttributedString(string: text, attributes: attributes)
            if whiteFace == nil {
                whiteFace = face
                addSubview(face)
            }
            face.frame = bounds
            attributes[.strokeWidth] = -8.0
            attributes[.strokeColor] = UIColor.black
        } else {
            whiteFace?.removeFromSuperview()
            whiteFace = nil
            let shadow = NSShadow()
            shadow.shadowColor = UIColor.black.withAlphaComponent(0.85)
            shadow.shadowBlurRadius = 2
            shadow.shadowOffset = CGSize(width: 0, height: 1)
            attributes[.shadow] = shadow
        }
        attributedText = NSAttributedString(string: text, attributes: attributes)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        whiteFace?.frame = bounds
    }
}

private enum PromptKey {
    static let enabled = "teleprompter.enabled"
    static let script = "teleprompter.script"
    static let mode = "teleprompter.mode"
    static let seconds = "teleprompter.seconds"
    static let background = "teleprompter.background"
    static let textSize = "teleprompter.textSize"
    static let panelHeight = "teleprompter.panelHeight"
    static let defaultSize = 24.0
}

struct TeleprompterSettingsLabel: View {
    @AppStorage(PromptKey.enabled) private var enabled = false

    var body: some View {
        LabeledContent {
            Text(enabled ? "On" : "Off").foregroundStyle(.secondary)
        } label: {
            Label("Teleprompter", systemImage: "text.alignleft")
        }
    }
}

struct TeleprompterSettings: View {
    let close: () -> Void
    @AppStorage(PromptKey.enabled) private var enabled = false
    @AppStorage(PromptKey.script) private var script = ""
    @AppStorage(PromptKey.mode) private var mode = PromptMode.scroll
    @AppStorage(PromptKey.seconds) private var seconds = 60
    @AppStorage(PromptKey.background) private var background = PromptBackground.light
    @AppStorage(PromptKey.textSize) private var textSize = PromptKey.defaultSize
    @State private var editingTime = false

    var body: some View {
        Form {
            Section {
                Toggle("Enable teleprompter", isOn: $enabled)
                    .accessibilityIdentifier("prompt.enabled")
            } footer: {
                Text("Your script appears on the camera preview and stays out of the video.")
            }
            Section("Scrolling") {
                Picker("Mode", selection: $mode) {
                    Text("Scroll").tag(PromptMode.scroll)
                    Text("Duration").tag(PromptMode.duration)
                }.pickerStyle(.segmented)
                if mode == .duration {
                    DisclosureGroup(isExpanded: $editingTime) {
                        HStack {
                            Picker("Minutes", selection: Binding(get: { seconds / 60 }, set: {
                                seconds = max(1, $0 * 60 + seconds % 60)
                            })) {
                                ForEach(0..<100) { Text("\($0) min").tag($0) }
                            }
                            Picker("Seconds", selection: Binding(get: { seconds % 60 }, set: {
                                seconds = max(1, seconds / 60 * 60 + $0)
                            })) {
                                ForEach(0..<60) { Text("\($0) sec").tag($0) }
                            }
                        }.pickerStyle(.wheel).frame(height: 96).clipped()
                    } label: {
                        LabeledContent("Reading time") {
                            Text(String(format: "%d:%02d", seconds / 60, seconds % 60)).monospacedDigit()
                        }
                    }
                }
                Text(mode == .scroll ? "Swipe the script as you read." : "Scrolling starts with recording and pauses with it. Swipe to another line to continue at the same speed.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("Script") {
                TextEditor(text: $script)
                    .frame(minHeight: 150)
                    .accessibilityLabel("Script")
                    .accessibilityIdentifier("prompt.script")
                    .overlay(alignment: .topLeading) {
                        if script.isEmpty {
                            Text("Write or paste your script…").foregroundStyle(.tertiary)
                                .padding(.top, 8).padding(.leading, 5).allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
            }
            Section("Appearance") {
                Picker("Background", selection: $background) {
                    ForEach(PromptBackground.allCases, id: \.self) { Text($0.title).tag($0) }
                }.pickerStyle(.menu).accessibilityIdentifier("prompt.background")
                VStack(spacing: 8) {
                    LabeledContent("Text size") {
                        Text("\(Int(textSize)) pt").monospacedDigit().foregroundStyle(.secondary)
                    }
                    Slider(value: $textSize, in: 16...48, step: 2)
                        .accessibilityLabel("Text size").accessibilityValue("\(Int(textSize)) points")
                        .accessibilityIdentifier("prompt.textSize")
                }.padding(.vertical, 3)
                PromptSample(text: String(script.prefix(120)).split(whereSeparator: { $0.isNewline }).first.map(String.init) ?? "Read at your own pace.",
                             background: background, points: textSize)
                    .frame(height: 80).padding(.horizontal, 12)
                    .background(.black.opacity(background.opacity), in: RoundedRectangle(cornerRadius: 10))
                    .padding(8)
                    .background(LinearGradient(colors: [Color(white: 0.26), Color(white: 0.92)],
                                               startPoint: .leading, endPoint: .trailing))
                    .listRowInsets(EdgeInsets())
                    .accessibilityHidden(true)
            }
        }
        .accessibilityIdentifier("prompt.settings")
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Teleprompter").navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) {
            Button("Done", action: close).accessibilityIdentifier("prompt.done")
        } }
    }
}

private struct PromptSample: UIViewRepresentable {
    let text: String
    let background: PromptBackground
    let points: Double

    func makeUIView(context: Context) -> PromptLabel {
        let label = PromptLabel()
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    func updateUIView(_ label: PromptLabel, context: Context) {
        label.configure(text: text, background: background, points: points)
    }
}

// Keep the reading position through camera layout changes without publishing a
// SwiftUI update (and redrawing the camera controls) on every display refresh.
final class TeleprompterPosition: ObservableObject {
    var fraction: CGFloat = 0
    var script = ""
    @Published private(set) var take = 0
    func rewind() {
        fraction = 0
        take += 1
    }
}

struct CameraTeleprompter: View {
    let recording: Bool
    @ObservedObject var position: TeleprompterPosition
    @Environment(\.scenePhase) private var phase
    @AppStorage(PromptKey.enabled) private var enabled = false
    @AppStorage(PromptKey.script) private var script = ""
    @AppStorage(PromptKey.mode) private var mode = PromptMode.scroll
    @AppStorage(PromptKey.seconds) private var seconds = 60
    @AppStorage(PromptKey.background) private var background = PromptBackground.light
    @AppStorage(PromptKey.textSize) private var textSize = PromptKey.defaultSize
    @AppStorage(PromptKey.panelHeight) private var preferredHeight = 186.0
    @GestureState private var dragHeight: CGFloat = 0

    var body: some View {
        if enabled && !script.isEmpty && !script.allSatisfy(\.isWhitespace) {
            GeometryReader { slot in
                let maximum = slot.size.height
                let limits = min(116, maximum)...maximum
                let start = clamped(preferredHeight, to: limits)
                let height = clamped(start + dragHeight, to: limits)
                let gripHeight = min(44, height / 2)
                VStack(spacing: 0) {
                    PromptReader(script: script, background: background, points: textSize, timed: mode == .duration, seconds: seconds,
                                 running: recording && phase == .active, position: position)
                        .id(position.take)
                    resizeHandle(start: start, height: height, limits: limits)
                        .frame(width: 84, height: gripHeight)
                }
                .frame(width: min(520, slot.size.width), height: height)
                .background {
                    RoundedRectangle(cornerRadius: 14).fill(.black.opacity(background.opacity))
                        .padding(.bottom, gripHeight / 2)
                }
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .frame(maxWidth: .infinity)
            }
            .padding(.vertical, 4)
        }
    }

    private func clamped(_ height: CGFloat, to limits: ClosedRange<CGFloat>) -> CGFloat {
        min(limits.upperBound, max(limits.lowerBound, height))
    }

    private func resizeHandle(start: CGFloat, height: CGFloat, limits: ClosedRange<CGFloat>) -> some View {
        Capsule()
            .fill(.white)
            .frame(width: 40, height: 5)
            .overlay { Capsule().strokeBorder(.black.opacity(0.75), lineWidth: 1) }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .updating($dragHeight) { value, translation, _ in translation = value.translation.height }
                .onEnded { value in preferredHeight = clamped(start + value.translation.height, to: limits) })
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Teleprompter height")
            .accessibilityValue("\(Int(height.rounded())) points")
            .accessibilityHint("Drag up or down to resize the reading area.")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: preferredHeight = clamped(start + 32, to: limits)
                case .decrement: preferredHeight = clamped(start - 32, to: limits)
                @unknown default: break
                }
            }
            .accessibilityIdentifier("prompt.resize")
    }
}

private struct PromptReader: UIViewRepresentable {
    let script: String
    let background: PromptBackground
    let points: Double
    let timed: Bool
    let seconds: Int
    let running: Bool
    let position: TeleprompterPosition

    func makeUIView(context: Context) -> PromptScrollView { PromptScrollView(position: position) }

    func updateUIView(_ view: PromptScrollView, context: Context) {
        view.configure(script: script, background: background, points: points, timed: timed, seconds: seconds, running: running)
    }

    static func dismantleUIView(_ view: PromptScrollView, coordinator: ()) { view.stopClock() }
}

private final class PromptScrollView: UIScrollView, UIScrollViewDelegate {
    private let position: TeleprompterPosition
    private let label = PromptLabel()
    private var background = PromptBackground.light
    private var points = PromptKey.defaultSize
    private var automaticOffset: CGFloat = 0
    private var travel: CGFloat = 0
    private var laidOutSize = CGSize.zero
    private var clock: CADisplayLink?
    private var lastTick: CFTimeInterval?
    private var timed = false
    private var running = false
    private var seconds = 60

    init(position: TeleprompterPosition) {
        self.position = position
        super.init(frame: .zero)
        delegate = self
        contentInsetAdjustmentBehavior = .never
        bounces = false
        showsVerticalScrollIndicator = true
        indicatorStyle = .white
        label.numberOfLines = 0
        label.textColor = .white
        addSubview(label)
        isAccessibilityElement = true
        accessibilityIdentifier = "prompt.reader"
        accessibilityTraits = [.adjustable]
        accessibilityHint = "Swipe up or down to move through the script."
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: PromptScrollView, _) in
            view.applyAppearance(to: view.label.text ?? "")
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func applyAppearance(to text: String) {
        label.configure(text: text, background: background, points: points)
        laidOutSize = .zero
        setNeedsLayout()
    }

    func configure(script: String, background: PromptBackground, points: Double, timed: Bool, seconds: Int, running: Bool) {
        if label.text != script || self.background != background || self.points != points {
            if position.script != script { position.script = script; position.fraction = 0 }
            self.background = background
            self.points = points
            applyAppearance(to: script)
            accessibilityLabel = script
        }
        self.timed = timed
        self.seconds = max(1, seconds)
        self.running = running
        updateClock()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 32, bounds.height > 0, laidOutSize != bounds.size else { return }
        let fraction = position.fraction
        let width = bounds.width - 32
        // A vertical drag changes the viewport without rewrapping the script.
        let height = laidOutSize.width == bounds.width ? label.bounds.height :
            ceil(label.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        laidOutSize = bounds.size
        let line = ceil(label.font.lineHeight)
        let readingLine = max(0, min(18, (bounds.height - line) / 2))
        label.frame = CGRect(x: 16, y: readingLine, width: width, height: height)
        travel = max(0, height - line)
        contentSize = CGSize(width: bounds.width, height: bounds.height + travel)
        automaticOffset = travel * fraction
        contentOffset.y = automaticOffset
        updateClock()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateClock()
    }

    func stopClock() {
        clock?.invalidate()
        clock = nil
        lastTick = nil
    }

    private func updateClock() {
        guard window != nil, running, timed, !isDragging, !isDecelerating,
              travel > 0, contentOffset.y < travel else { stopClock(); return }
        guard clock == nil else { return }
        automaticOffset = contentOffset.y
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFramesPerSecond = 30
        lastTick = CACurrentMediaTime()
        clock = link
        link.add(to: .main, forMode: .common)
    }

    @objc private func tick(_ link: CADisplayLink) {
        // Tracking begins at touch-down, before UIScrollView recognizes a drag.
        let now = CACurrentMediaTime()
        defer { if clock != nil { lastTick = now } }
        guard !isTracking, !isDragging, let lastTick else { return }
        let step = CGFloat(now - lastTick) * travel / CGFloat(seconds)
        automaticOffset = min(travel, automaticOffset + step)
        contentOffset.y = automaticOffset
        if automaticOffset >= travel { stopClock() }
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { stopClock() }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                   targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        if timed { targetContentOffset.pointee = contentOffset }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { resumeAfterGesture() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { resumeAfterGesture() }

    private func resumeAfterGesture() {
        // UIKit clears isDragging/isDecelerating after the delegate callback.
        DispatchQueue.main.async { [weak self] in self?.updateClock() }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if travel > 0 && laidOutSize == bounds.size {
            position.fraction = min(1, max(0, contentOffset.y / travel))
        }
    }

    override var accessibilityValue: String? {
        get { "\(Int((position.fraction * 100).rounded()))%" }
        set {}
    }

    override func accessibilityIncrement() { advancePage(1) }
    override func accessibilityDecrement() { advancePage(-1) }
    private func advancePage(_ direction: CGFloat) {
        contentOffset.y = min(travel, max(0, contentOffset.y + direction * max(label.font.lineHeight, bounds.height * 0.75)))
        automaticOffset = contentOffset.y
        updateClock()
    }
}
