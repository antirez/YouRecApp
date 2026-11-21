import SwiftUI
import UIKit

enum PromptMode: String {
    case scroll, duration
}

private enum PromptKey {
    static let enabled = "teleprompter.enabled"
    static let script = "teleprompter.script"
    static let mode = "teleprompter.mode"
    static let seconds = "teleprompter.seconds"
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
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Teleprompter").navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) {
            Button("Done", action: close).accessibilityIdentifier("prompt.done")
        } }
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

    var body: some View {
        if enabled && !script.isEmpty && !script.allSatisfy(\.isWhitespace) {
            PromptReader(script: script, timed: mode == .duration, seconds: seconds,
                         running: recording && phase == .active, position: position)
                .id(position.take)
                .frame(maxWidth: 520, maxHeight: 142)
                .background(.black.opacity(0.84), in: RoundedRectangle(cornerRadius: 14))
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .padding(.vertical, 4)
        }
    }
}

private struct PromptReader: UIViewRepresentable {
    let script: String
    let timed: Bool
    let seconds: Int
    let running: Bool
    let position: TeleprompterPosition

    func makeUIView(context: Context) -> PromptScrollView { PromptScrollView(position: position) }

    func updateUIView(_ view: PromptScrollView, context: Context) {
        view.configure(script: script, timed: timed, seconds: seconds, running: running)
    }

    static func dismantleUIView(_ view: PromptScrollView, coordinator: ()) { view.stopClock() }
}

private final class PromptScrollView: UIScrollView, UIScrollViewDelegate {
    private let position: TeleprompterPosition
    private let label = UILabel()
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
        label.font = readerFont
        addSubview(label)
        isAccessibilityElement = true
        accessibilityIdentifier = "prompt.reader"
        accessibilityTraits = [.adjustable]
        accessibilityHint = "Swipe up or down to move through the script."
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: PromptScrollView, _) in
            view.label.font = view.readerFont
            view.laidOutSize = .zero
            view.setNeedsLayout()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var readerFont: UIFont {
        UIFontMetrics(forTextStyle: .title2).scaledFont(for: .systemFont(ofSize: 24, weight: .semibold),
                                                         compatibleWith: traitCollection)
    }

    func configure(script: String, timed: Bool, seconds: Int, running: Bool) {
        if label.text != script {
            if position.script != script { position.script = script; position.fraction = 0 }
            label.text = script
            accessibilityLabel = script
            laidOutSize = .zero
            setNeedsLayout()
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
        laidOutSize = bounds.size
        let width = bounds.width - 32
        let height = ceil(label.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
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
        if travel > 0 { position.fraction = min(1, max(0, contentOffset.y / travel)) }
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
