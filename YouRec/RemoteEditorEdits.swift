import Foundation
import CoreGraphics

struct RemoteSpan: Codable {
    let start: Double
    let end: Double

    func checked(_ duration: Double) throws -> EditInterval {
        guard start.isFinite, end.isFinite, start >= 0, EditTime(end) <= EditTime(duration),
              end <= duration + 0.000003, EditTime(end) > EditTime(start) else {
            throw RemoteFailure(422, "A range must be inside the timeline with start < end.")
        }
        return EditInterval(EditTime(start), EditTime(end))
    }
}

struct RemoteEditOperation: Decodable {
    let op: String
    var cueIDs: [String]?
    var wordsPerCaption: Int?
    var ranges: [RemoteSpan]?
    var range: RemoteSpan?
    var items: [UUID]?
    var time: Double?
    var delta: Double?
    var db: Double?
    var muted: Bool?
    var shape: String?
    var x: Double?
    var y: Double?
    var zoom: Double?
    var rate: Double?
    var look: String?
    var amount: Double?
    var text: String?
    var rise: Double?

    func apply(to state: inout EditState, canvas: CGSize) throws {
        let timeline = state.timeline
        let ids = items.map(Set.init) ?? timeline.allIDs
        guard !ids.isEmpty, ids.isSubset(of: timeline.allIDs) else { throw RemoteFailure(422, "Unknown or empty item selection. Reread /timeline.") }
        let selection = timeline.selection(ids: ids)
        switch op {
        case "assemble":
            guard let ranges else { throw RemoteFailure(422, "Supply ordered ranges.") }
            state.timeline = try Self.assembled(timeline, ranges: ranges)
        case "split":
            guard let time, time > 0, time < state.duration else { throw RemoteFailure(422, "Choose an interior cut time.") }
            guard state.layout.transition(at: time) == nil else { throw RemoteFailure(422, "Remove the overlapping transition before splitting here.") }
            guard !state.timeline.split(at: EditTime(time), selection: selection).isEmpty else { throw RemoteFailure(422, "No selected item spans that frame.") }
        case "move":
            guard items != nil, let delta, abs(delta) <= 604800 else { throw RemoteFailure(422, "Supply items and a displacement in seconds.") }
            state.timeline.move(selection, by: EditTime(delta))
        case "volume":
            guard let db, (-60...12).contains(db), !selection.audio.isEmpty else { throw RemoteFailure(422, "Select sound and supply db from -60 to 12.") }
            for i in state.timeline.audio.indices where selection.audio.contains(state.timeline.audio[i].id) {
                state.timeline.audio[i].volumeDB = db
                if let muted { state.timeline.audio[i].muted = muted }
            }
        case "speed":
            guard let rate, SpeedSettings.rates.contains(rate) else { throw RemoteFailure(422, "Use a rate from 0.05 to 10.") }
            state.timeline.setSpeed(SpeedSettings(rate: rate), selection: timeline.expanded(selection))
        case "reframe":
            guard let shape, let format = OutputShape(rawValue: shape), let aspect = format.aspect,
                  !selection.video.isEmpty, canvas.width > 0, canvas.height > 0,
                  (0...1).contains(x ?? 0.5), (0...1).contains(y ?? 0.5), (1...8).contains(zoom ?? 1)
            else { throw RemoteFailure(422, "Choose portrait, landscape, square or feed. x/y are 0…1, zoom is 1…8.") }
            state.outputSize = OutputShape.canvas(source: canvas, aspect: aspect)
            for i in state.timeline.video.indices where selection.video.contains(state.timeline.video[i].id) {
                var clip = state.timeline.video[i].content
                guard clip.framingVariants?.isEmpty != false, clip.crop?.motion == nil else {
                    throw RemoteFailure(422, "This clip already has animated or ranged framing. Adjust it in Crop.")
                }
                clip.crop = CropSettings(id: clip.crop?.id ?? UUID(), x: x ?? 0.5, y: y ?? 0.5, zoom: zoom ?? 1)
                state.timeline.video[i].content = clip
            }
        case "grade":
            let span = try (range ?? RemoteSpan(start: 0, end: state.duration)).checked(state.duration)
            guard !selection.video.isEmpty, let name = look, let chosen = ColorLook(rawValue: name), (0...1).contains(amount ?? 1) else { throw RemoteFailure(422, "Supply a built-in look and amount from 0 to 1.") }
            var grade = ColorSettings(look: chosen, amount: amount ?? 1)
            if let rise {
                guard rise > 0, rise <= span.duration.seconds else { throw RemoteFailure(422, "Rise must fit inside the grade range.") }
                var initial = grade; initial.amount = 0
                var motion = EffectAnimation(initial.pose, duration: span.duration.seconds)
                motion.b = grade.pose; motion.timing = EffectTiming(curve: .riseAndHold, rise: rise)
                grade.motion = motion
            }
            state.setGrade(grade, in: span.seconds, videos: selection.video)
        case "mark":
            guard let time, time >= 0, time <= state.duration, (text ?? "").count <= 120 else { throw RemoteFailure(422, "Invalid mark time or label.") }
            state.timeline.bookmarks.append(TimelineBookmark(label: text ?? "", anchor: .project(EditTime(time))))
        default: throw RemoteFailure(422, "Unknown operation: " + op)
        }
    }

    /// Every range in a selects list refers to the same input revision, even
    /// when repeated or out of order. Copy/paste retains layers, links and cues.
    static func assembled(_ original: TrackTimeline, ranges: [RemoteSpan]) throws -> TrackTimeline {
        guard (1...128).contains(ranges.count) else { throw RemoteFailure(422, "Choose 1–128 passages.") }
        var result = TrackTimeline()
        for requested in ranges {
            let span = try requested.checked(original.duration.seconds)
            let scoped = original.scoped(original.entireSelection(range: span))
            var fragment = scoped.timeline.clipboardFragment(scoped.selection, keepGaps: true)
            guard !fragment.isEmpty, fragment.timeline.duration == span.duration else {
                throw RemoteFailure(422, "This passage begins or ends in a gap or partial transition. Choose its media boundaries.")
            }
            // Project marks have no clip owner. The ordinary clipboard omits
            // them, but when assembling an entire passage they travel with it.
            fragment.timeline.bookmarks += original.bookmarks.compactMap { mark in
                guard case .project(let time) = mark.anchor, span.contains(time) else { return nil }
                var copy = mark; copy.anchor = .project(time - span.start); return copy
            }
            guard result.duration.seconds + span.duration.seconds <= 604800 else { throw RemoteFailure(422, "Assembled timeline is too long.") }
            result.paste(fragment, at: result.duration)
        }
        return result
    }
}
