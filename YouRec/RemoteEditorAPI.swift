@preconcurrency import AVFoundation
import CryptoKit
import UIKit

@MainActor
final class RemoteEditorAPI {
    private weak var store: ProjectStore?
    private weak var editor: EditorController?
    private var projectID: UUID?
    private var allowedProjects = Set<UUID>()
    private var editorID: UUID?
    private var selection: (() -> TimelineSelection)?
    private var canEdit: (() -> Bool)?
    private var announce: ((String) -> Void)?
    private var session = UUID()
    private var receipts = [UUID: (Data, RemoteReply)]()
    private var busy = false
    private var lastSheet: (String, RemoteEditorMedia.Sheet)?
    private struct Transcript {
        var revision: String
        let words: [SubtitleWord]
        let range: ClosedRange<Double>
        let language: String
    }
    private var transcript: Transcript?
    private var draft: (id: UUID, revision: String, state: EditState, name: String)?
    private var job: Task<Void, Never>?
    private var jobID: UUID?
    private var jobState = "", jobMessage = "", jobProgress = 0.0
    private var ownsExport = false

    func attach(_ id: UUID, editor: EditorController, selection: @escaping () -> TimelineSelection,
                canEdit: @escaping () -> Bool, announce: @escaping (String) -> Void) {
        self.editor = editor; editorID = id; self.selection = selection; self.canEdit = canEdit; self.announce = announce
    }
    func begin(store: ProjectStore, project: Project) {
        end(); self.store = store; projectID = project.id; allowedProjects = [project.id]
    }
    func end() {
        session = UUID(); resetJob()
        lastSheet = nil; draft = nil; transcript = nil; receipts.removeAll()
        projectID = nil; allowedProjects.removeAll(); store = nil; busy = false
    }
    func detach() { selection = nil; canEdit = nil; announce = nil; editor = nil; editorID = nil }

    private func current() throws -> Project {
        guard let p = store?.selected, p.id == projectID else { throw RemoteFailure(409, "The authorized project is no longer open.") }
        return p
    }
    private func revision(_ p: Project) -> String {
        "\(p.id.uuidString).\(p.historyCursor).\(p.updatedAt.timeIntervalSinceReferenceDate.bitPattern)"
    }
    private func checkedEditor(_ p: Project) throws -> EditorController {
        guard editorID == p.id, let editor else { throw RemoteFailure(409, "The editor is opening the project. Retry shortly.") }
        return editor
    }
    private func checkedItem(_ p: Project) throws -> AVPlayerItem {
        let ed = try checkedEditor(p)
        guard let item = ed.coverItem(for: p.edit) else { throw RemoteFailure(409, "The edited preview is being prepared. Retry shortly.") }
        return item
    }
    func documentation() throws -> RemoteReply {
        let p = try current()
        return try .json([
            "api": "YouRec/1", "project": p.title, "id": p.id.uuidString, "revision": revision(p),
            "time": "All times are seconds on the edited timeline. Ranges are [start,end). The edit clock has 240000 ticks per second. Keep the returned timestamps at full precision. Video exports display frames at their output cadence. Word timings are estimates.",
            "session": "Reuse the HTTPS pin and session cookie from this connection. All routes are relative. Keep the editor open.",
            "workflow": "GET /timeline, /transcript and /sheet. Inspect a passage, duplicate the project, then POST /draft. Inspect the draft, POST /commit when satisfied. Each commit is one Undo.",
            "reads": [
                "GET /timeline": "Tracks with stable IDs and source runs, effects, marks, playhead, selection, output size, duration, revision.",
                "GET /projects": "The original project and this session’s copies. Each has an ID and title.",
                "GET /sheet?start=0&end=8&size=4&mode=hybrid": "JSON tile map and JPEG URL. size 2..8. even = equal time, shots = distinct visual changes (can return fewer tiles), hybrid = changes within time bands, joins = before/after each cut. Each tile has a sample time, an estimated interval for closer inspection, and speech/cueID when available. Fetch its image before requesting another sheet.",
                "GET /frame?time=1.2": "Rendered JPEG. size=full requests native resolution. Optional source=<source UUID> uses original-source seconds. X-YouRec-Time is the sample time.",
                "GET /audition?start=0&end=2": "Rendered MP4 with sound, up to 12 seconds. /frame, /sheet and /audition accept draft=<draft UUID>.",
                "GET /transcript": "Timestamped phrases and words. Word timing is approximate. Optional start/end; POST /transcribe if there are no captions.",
                "GET /job?id=UUID": "Transcription or export status. POST /cancel-job with {id:UUID} to cancel."
            ],
            "writes": [
                "envelope": "POST application/json. Include requestID (new UUID per command; reuse unchanged on retry) and revision from /timeline. Operations inside a batch run sequentially. Items omitted means all eligible items. Ranges inside assemble all refer to its input.",
                "/duplicate": "Add name. Makes and opens an independent project copy. Use the returned revision.",
                "/open": "Use the currently open revision and a projectID from /projects to switch back to the original or a copy. Switching discards the current draft and transient analysis.",
                "/edits": "Add name and operations array. Commits atomically. /draft accepts identical input without committing and returns a draft UUID. /commit takes draft instead of operations.",
                "/seek": "Add time to show a frame in the phone editor.", "/transcribe": "Optional range and language (default Auto). Uses installed on-device model; adds no visible captions. Poll /job, then GET /transcript.",
                "/play and /pause": "Control the phone’s transport. Pause returns the stopped timestamp to use directly in a cut.",
                "/export": "Start the normal local export with project settings. Poll /job. The resulting movie is available in the editor's Export panel."
            ],
            "example": ["method": "POST", "path": "/draft", "body": ["revision": revision(p), "requestID": UUID().uuidString,
                "name": "Opening in portrait", "operations": [["op": "assemble", "ranges": [["start": 0, "end": min(3, p.edit.duration)]]],
                    ["op": "reframe", "shape": "portrait"]]]] as [String: Any],
            "operations": [
                "assemble": #"{"op":"assemble","ranges":[{"start":8,"end":10},{"start":1,"end":4}]} or supply cueIDs in desired order instead of ranges."#,
                "reframe": "shape: portrait (9:16), landscape, square or feed. Optional items, x/y 0..1, zoom 1..8. Sets project canvas and fills selected video items.",
                "grade": "look: " + ColorLook.allCases.map(\.rawValue).joined(separator: ", ") + ". Optional amount 0..1, range, items, rise (seconds to reach strength).",
                "volume": "db -60..12, optional muted and audio items.", "split": "time, optional items.", "move": "items and delta seconds.", "speed": "rate 0.05..10, optional items.", "mark": "time and optional text.",
                "captions": "Add visible captions from this revision's completed /transcribe job. Optional wordsPerCaption 1..16. Use before assemble to carry captions with passages."
            ]
        ])
    }

    private struct Command: Decodable {
        var requestID: UUID
        var revision: String
        var name: String?
        var operations: [RemoteEditOperation]?
        var time: Double?
        var draft: UUID?
        var projectID: UUID?
        var range: RemoteSpan?
        var language: String?
    }
    private func summary(_ p: Project) -> [String: Any] {
        ["project": p.title, "projectID": p.id.uuidString, "revision": revision(p), "duration": p.edit.duration]
    }
    private func timeline(_ p: Project) throws -> RemoteReply {
        let edit = p.edit, timeline = edit.timeline
        func runs(_ map: SourcePlaybackMap) -> [[String: Any]] {
            map.runs.map { ["duration": $0.duration.seconds, "sourceStart": $0.sourceStart, "sourceEnd": $0.sourceEnd, "silent": $0.silent] }
        }
        var result = summary(p)
        let ed = try checkedEditor(p), target = selection?()
        result["playhead"] = ed.editPoint
        result["playing"] = ed.playing
        result["selection"] = ["items": Array(target?.ids ?? []).map(\.uuidString), "range": target?.range.map { [$0.start.seconds, $0.end.seconds] } ?? []] as [String: Any]
        result["video"] = timeline.video.map { ["id": $0.id.uuidString, "source": $0.content.sourceID.uuidString, "start": $0.start.seconds, "end": $0.end.seconds, "layer": $0.layer, "runs": runs($0.mapping)] as [String: Any] }
        result["audio"] = timeline.audio.map { ["id": $0.id.uuidString, "source": $0.sourceID.uuidString, "start": $0.start.seconds, "end": $0.end.seconds, "db": $0.volumeDB, "muted": $0.muted, "runs": runs($0.mapping)] as [String: Any] }
        result["sources"] = p.sources.map { ["id": $0.id.uuidString, "duration": $0.duration] as [String: Any] }
        result["links"] = timeline.links.map { $0.members.map(\.uuidString).sorted() }
        result["marks"] = timeline.resolvedBookmarks.map { ["id": $0.id.uuidString, "time": $0.time.seconds, "label": $0.bookmark.label] as [String: Any] }
        result["effects"] = edit.toolRegions.map { ["id": $0.effectID.uuidString, "item": $0.clipID.uuidString, "tool": $0.tool.rawValue, "label": $0.label, "start": $0.range.lowerBound, "end": $0.range.upperBound] as [String: Any] }
        if let size = edit.outputSize ?? ed.canvas { result["canvas"] = [size.width, size.height] }
        return try .json(result)
    }

    func respond(_ request: RemoteRequest) async throws -> RemoteReply {
        let p = try current(), rev = revision(p), generation = session
        if ownsExport, let ed = editor, let store {
            if ed.rendering { jobState = "running"; jobProgress = ed.progress; jobMessage = ed.exportProgress.step.title }
            else if ed.exportPaused { jobState = "paused"; jobMessage = "Resume in the Export panel." }
            else {
                ownsExport = false
                if ed.exportProgress.step == .complete, ed.matchingExport(p, folder: store.folder(p)) != nil {
                    jobState = "complete"; jobProgress = 1; jobMessage = ""
                } else { jobState = "failed"; jobMessage = ed.error ?? "Export stopped." }
            }
        }
        if request.method == "GET" {
            switch request.path {
            case "/projects":
                let accessible = store?.projects.filter { allowedProjects.contains($0.id) } ?? []
                return try .json(["current": p.id.uuidString, "projects": accessible.map { ["id": $0.id.uuidString, "title": $0.title] }])
            case "/timeline": return try timeline(p)
            case "/transcript": return try transcriptReply(p, request: request)
            case "/job":
                guard let jobID, request.query["id"] == jobID.uuidString else { throw RemoteFailure(404, "Unknown job.") }
                return try .json(["id": jobID.uuidString, "state": jobState, "progress": jobProgress, "message": jobMessage])
            case "/sheet.jpg":
                guard let (r, sheet) = lastSheet, r == rev, request.query["id"] == sheet.id.uuidString else { throw RemoteFailure(404, "Generate the contact sheet again.") }
                return RemoteReply(type: "image/jpeg", data: sheet.jpeg)
            default: break
            }
        } else if request.path == "/cancel-job" {
            struct Cancel: Decodable { var id: UUID }
            guard let id = try? JSONDecoder().decode(Cancel.self, from: request.body).id, jobID == id else { throw RemoteFailure(404, "Unknown job.") }
            guard jobState == "running" else { return try .json(["state": jobState]) }
            if ownsExport && editor?.rendering == true { editor?.cancel() }
            job?.cancel(); ownsExport = false; jobState = "cancelled"
            return try .json(["state": jobState])
        }
        guard !busy else { throw RemoteFailure(409, "Another editor request is running. Retry shortly.") }
        busy = true
        defer { if generation == session { busy = false } }
        if request.method == "GET" {
            let result = try await media(request, project: p)
            guard session == generation, try revision(current()) == rev else { throw RemoteFailure(409, "Project changed. Reread /timeline.") }
            return result
        }
        let command: Command
        do { command = try JSONDecoder().decode(Command.self, from: request.body) }
        catch { throw RemoteFailure(400, "Invalid command. Include revision and a UUID requestID. " + error.localizedDescription) }
        let digest = Data(SHA256.hash(data: Data(request.path.utf8) + request.body))
        if let (previous, reply) = receipts[command.requestID] {
            guard previous == digest else { throw RemoteFailure(409, "requestID already used with different input.") }
            return reply
        }
        guard command.revision == rev else { throw RemoteFailure(409, "Project changed. Reread /timeline and replan.") }
        guard receipts.count < 1024 else { throw RemoteFailure(409, "Start a new session to continue.") }
        let ed = try checkedEditor(p)
        guard store?.unsavedDrafts[p.id] == nil, canEdit?() == true else { throw RemoteFailure(409, "Finish the open editor operation or retry the pending save first.") }
        let response: RemoteReply
        switch request.path {
        case "/duplicate":
            guard let store, !store.importing, let title = command.name?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty, title.count <= 120 else { throw RemoteFailure(422, "Supply a project name of 1–120 characters.") }
            let copy = try await store.duplicateSnapshot(p, title: title) { _ in }
            guard generation == session, !Task.isCancelled, try revision(current()) == rev else { throw RemoteFailure(409, "The copy is in Projects. The editor changed during duplication.") }
            guard store.select(copy.id) else { throw RemoteFailure(409, "Could not open the copy.") }
            allowedProjects.insert(copy.id); projectID = copy.id; draft = nil; lastSheet = nil
            if transcript?.revision == rev { transcript?.revision = revision(copy) }
            resetJob()
            response = try .json(summary(copy))
        case "/open":
            guard let id = command.projectID, allowedProjects.contains(id) else { throw RemoteFailure(403, "Choose a project from this session’s /projects.") }
            if id == p.id { response = try .json(summary(p)); break }
            guard let store, store.select(id), let opened = store.selected else { throw RemoteFailure(409, "Could not open the project.") }
            projectID = id; draft = nil; lastSheet = nil; transcript = nil; resetJob()
            response = try .json(summary(opened))
        case "/draft", "/edits":
            let candidate = try edited(p, command, canvas: p.edit.outputSize ?? ed.canvas)
            if request.path == "/draft" {
                let id = UUID()
                draft = (id, rev, candidate, command.name ?? "Remote edit")
                response = try .json(["draft": id.uuidString, "revision": rev, "duration": candidate.duration])
            } else { response = try commit(candidate, p, name: command.name) }
        case "/commit":
            guard let d = draft, d.id == command.draft, d.revision == rev else { throw RemoteFailure(409, "Draft expired. Prepare it again.") }
            response = try commit(d.state, p, name: d.name)
        case "/seek":
            guard let t = command.time, t >= 0, t <= p.edit.duration else { throw RemoteFailure(422, "Time outside project.") }
            ed.pause(); ed.seek(t, frameAccurate: true); response = try .json(["time": t])
        case "/play":
            _ = try checkedItem(p)
            if !ed.playing { ed.togglePlay() }
            response = try .json(["time": ed.editPoint, "playing": ed.playing])
        case "/pause":
            ed.pause()
            response = try .json(["time": ed.editPoint, "playing": ed.playing])
        case "/transcribe":
            guard !["running","paused"].contains(jobState) else { throw RemoteFailure(409, "Another job is active.") }
            guard SubtitleModelPack.installed else { throw RemoteFailure(409, "Download the speech model in Tools → Subtitles first.") }
            let item = try checkedItem(p)
            let span = try (command.range ?? RemoteSpan(start: 0, end: p.edit.duration)).checked(p.edit.duration)
            let lang = command.language ?? "Auto"
            let id = newJob()
            let report: @Sendable (Double, String) -> Void = { [weak self] progress, label in
                Task { @MainActor in
                    guard let self, self.jobID == id, self.jobState == "running" else { return }
                    self.jobProgress = progress; self.jobMessage = label
                }
            }
            job = Task { [weak self] in
                do {
                    let words = try await SubtitleTranscriber.shared.transcribe(asset: item.asset, mix: item.audioMix, range: span.seconds, language: lang, progress: report)
                    guard let self, self.jobID == id, !Task.isCancelled else { return }
                    self.transcript = Transcript(revision: rev, words: words, range: span.seconds, language: lang); self.jobState = "complete"; self.jobProgress = 1; self.jobMessage = ""
                } catch {
                    guard let self, self.jobID == id else { return }
                    self.jobState = Task.isCancelled ? "cancelled" : "failed"; self.jobMessage = error.localizedDescription
                }
            }
            response = try .json(["job": id.uuidString], status: 202)
        case "/export":
            guard !["running","paused"].contains(jobState), let store else { throw RemoteFailure(409, "Another job is active.") }
            let id = newJob()
            ed.render(p, folder: store.folder(p), preview: false); ownsExport = ed.rendering
            if !ed.rendering { jobState = "failed"; jobMessage = ed.error ?? "Unable to start export." }
            response = try .json(["job": id.uuidString], status: 202)
        default: throw RemoteFailure(404, "Unknown command. See /get-api-doc.")
        }
        receipts[command.requestID] = (digest, response)
        return response
    }

    private func resetJob() {
        job?.cancel(); job = nil; jobID = nil; ownsExport = false; jobMessage = ""; jobState = ""; jobProgress = 0
    }
    private func newJob() -> UUID {
        resetJob(); let id = UUID(); jobID = id; jobState = "running"; return id
    }
    private func commit(_ state: EditState, _ project: Project, name: String?) throws -> RemoteReply {
        guard let store else { throw RemoteFailure(409, "Session ended.") }
        editor?.pause()
        guard store.commit(project.id, state), let saved = store.selected else { throw RemoteFailure(409, store.error ?? "Could not save edit.") }
        draft = nil; lastSheet = nil
        let title = String((name ?? "Remote edit").prefix(120))
        announce?(title + " · Undo available")
        var result = summary(saved); result["edit"] = title; result["canUndo"] = saved.canUndo
        return try .json(result)
    }

    private func edited(_ project: Project, _ command: Command, canvas: CGSize?) throws -> EditState {
        guard let ops = command.operations, (1...128).contains(ops.count) else { throw RemoteFailure(422, "Supply 1–128 operations.") }
        var edit = project.edit
        for (index, var op) in ops.enumerated() {
            do {
                if op.op == "captions" {
                    guard index == 0, let transcript, transcript.revision == revision(project), !transcript.words.isEmpty,
                          (1...16).contains(op.wordsPerCaption ?? 6) else { throw RemoteFailure(422, "Apply captions first, using a completed transcript for this revision.") }
                    edit.timeline.installSubtitles(transcript.words, range: transcript.range, language: transcript.language)
                    edit.timeline.regroupSubtitles(op.wordsPerCaption ?? 6)
                } else {
                    if op.op == "assemble", let ids = op.cueIDs {
                        guard index == 0 || (index == 1 && ops[0].op == "captions"), op.ranges == nil else { throw RemoteFailure(422, "Use cueIDs against the input revision.") }
                        let cues = Dictionary(uniqueKeysWithValues: availableCues(project).map { ($0.id, $0) })
                        op.ranges = try ids.map { id in
                            guard let cue = cues[id] else { throw RemoteFailure(422, "Unknown cue ID. Read /transcript.") }
                            return RemoteSpan(start: cue.start, end: cue.end)
                        }
                    }
                    try op.apply(to: &edit, canvas: edit.outputSize ?? canvas ?? .zero)
                }
            } catch let e as RemoteFailure { throw RemoteFailure(e.status, "Operation \(index + 1): " + e.message) }
        }
        return edit
    }

    private func availableCues(_ p: Project) -> [SubtitleCue] {
        guard let transcript, transcript.revision == revision(p) else { return p.edit.timeline.subtitleCues }
        let grouped = SubtitleTiming.group(transcript.words, maxWords: 12)
        var phrases = [[SubtitleWord]]()
        for word in grouped {
            if let last = phrases.last?.last, last.phraseID == word.phraseID { phrases[phrases.count - 1].append(word) }
            else { phrases.append([word]) }
        }
        return phrases.map { group in SubtitleCue(id: group[0].id.uuidString, audioID: p.id, wordIDs: group.map(\.id),
            text: SubtitleTiming.joined(group.map(\.text)), start: group[0].start, end: group[group.count-1].end) }
    }

    private func transcriptReply(_ p: Project, request: RemoteRequest) throws -> RemoteReply {
        let span = try scope(request, duration: p.edit.duration)
        let fresh = transcript?.revision == revision(p)
        var words: [UUID: (String, Double, Double)] = [:]
        if fresh, let list = transcript?.words {
            for w in list { words[w.id] = (w.text, w.start, w.end) }
        }
        let tracks = Dictionary(uniqueKeysWithValues: p.edit.timeline.audio.map { ($0.id, $0) })
        let wordIndex = tracks.mapValues { track in Dictionary((track.subtitleWords ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }) }
        let cues = availableCues(p).filter { $0.end > span.start.seconds && $0.start < span.end.seconds }.map { cue -> [String: Any] in
            var timed: [[String: Any]] = []
            if fresh {
                for id in cue.wordIDs {
                    if let w = words[id] { timed.append(["id": id.uuidString, "text": w.0, "start": w.1, "end": w.2]) }
                }
            } else if let track = tracks[cue.audioID] {
                let included = cue.wordIDs.compactMap { wordIndex[cue.audioID]?[$0] }
                var cursor = track.start.seconds
                for run in track.mapping.runs {
                    defer { cursor += run.duration.seconds }
                    guard !run.silent, run.sourceEnd > run.sourceStart, cursor < cue.end, cursor + run.duration.seconds > cue.start else { continue }
                    let scale = run.duration.seconds / (run.sourceEnd - run.sourceStart)
                    for w in included where w.end > run.sourceStart && w.start < run.sourceEnd {
                        timed.append(["id": w.id.uuidString, "text": w.text, "start": cursor + (max(run.sourceStart,w.start) - run.sourceStart) * scale, "end": cursor + (min(run.sourceEnd,w.end) - run.sourceStart) * scale])
                    }
                }
            }
            return ["id": cue.id, "text": cue.text, "start": cue.start, "end": cue.end, "words": timed]
        }
        return try .json(["revision": revision(p), "estimatedWordTiming": true, "phrases": cues, "modelInstalled": SubtitleModelPack.installed])
    }
    private func scope(_ request: RemoteRequest, duration: Double) throws -> EditInterval {
        guard let start = Double(request.query["start"] ?? "0"), let end = Double(request.query["end"] ?? String(duration)) else { throw RemoteFailure(422, "Invalid range.") }
        return try RemoteSpan(start: start, end: end).checked(duration)
    }

    private func media(_ request: RemoteRequest, project: Project) async throws -> RemoteReply {
        guard ["/sheet","/frame","/audition"].contains(request.path), let store else { throw RemoteFailure(404, "Unknown route. See /get-api-doc.") }
        var state = project.edit, lease: PreparedTimeline?
        var duration = state.duration
        let item: AVPlayerItem
        if let id = request.query["source"] {
            guard request.path == "/frame", request.query["draft"] == nil, let source = project.sources.first(where: { $0.id.uuidString == id }), source.audioOnly != true
            else { throw RemoteFailure(422, "Choose a video source from /timeline.") }
            item = AVPlayerItem(url: store.mediaURL(project, source)); duration = source.duration
        } else if let id = request.query["draft"] {
            guard let draft, id == draft.id.uuidString, draft.revision == revision(project) else { throw RemoteFailure(409, "Draft expired.") }
            state = draft.state; duration = state.duration
            var proposed = project; proposed.history = [state]; proposed.historyCursor = 0
            let prepared = try await SourceMediaCache.shared.prepared(project: proposed, folder: store.folder(project), effectPreparation: .cached) { _ in }
            lease = prepared; item = AVPlayerItem(asset: prepared.media.composition)
            item.videoComposition = prepared.media.playbackVideoComposition
            try AudioGainMix.install(prepared.media.audioMix, on: item)
        } else { item = try checkedItem(project) }
        defer { withExtendedLifetime(lease) {} }
        if request.path == "/frame" {
            guard let t = request.query["time"].flatMap(Double.init), t >= 0, t < duration else { throw RemoteFailure(422, "Supply time inside the video.") }
            let (image, actual) = try await RemoteEditorMedia.frame(item, at: t, edge: request.query["size"] == "full" ? 0 : 2048)
            guard let jpeg = UIImage(cgImage: image).jpegData(compressionQuality: 0.92) else { throw RemoteFailure(422, "Frame unavailable.") }
            return RemoteReply(type: "image/jpeg", data: jpeg, headers: ["X-YouRec-Time": String(actual)])
        }
        let span = try scope(request, duration: duration)
        if request.path == "/audition" {
            return try await RemoteReply(type: "video/mp4", data: RemoteEditorMedia.audition(item, range: span))
        }
        guard let size = Int(request.query["size"] ?? "4"), (2...8).contains(size) else { throw RemoteFailure(422, "Use a grid size from 2 to 8.") }
        let mode = request.query["mode"] ?? "hybrid"
        guard ["even","shots","hybrid","joins"].contains(mode) else { throw RemoteFailure(422, "Unknown sampling mode.") }
        let cuts = Set(state.timeline.video.flatMap { [$0.start.seconds, $0.end.seconds] }).sorted()
        let sheet = try await RemoteEditorMedia.sheet(item: item, span: span, side: size, mode: mode, cuts: cuts)
        try Task.checkCancellation()
        lastSheet = (revision(project), sheet)
        let cues = request.query["draft"] == nil ? availableCues(project) : state.timeline.subtitleCues
        let tiles = sheet.tiles.map { tile in
            var result = tile
            if let t = tile["time"] as? Double, let phrase = cues.first(where: { $0.start <= t && t < $0.end }) {
                result["speech"] = phrase.text; result["cueID"] = phrase.id
            }
            return result
        }
        return try .json(["revision": revision(project), "image": "/sheet.jpg?id=" + sheet.id.uuidString, "mode": mode, "tiles": tiles])
    }
}
