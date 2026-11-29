@preconcurrency import AVFoundation
import UIKit

enum RemoteEditorMedia {
    struct Tile {
        let time: Double
        let image: CGImage
        let difference: Double
    }
    struct Sheet {
        let id = UUID()
        let jpeg: Data
        let tiles: [[String: Any]]
    }

    static func generator(_ item: AVPlayerItem, edge: CGFloat) -> AVAssetImageGenerator {
        let gen = AVAssetImageGenerator(editorAsset: item.asset, composition: item.videoComposition)
        gen.maximumSize = CGSize(width: edge, height: edge)
        // Real media can be VFR. Return the actual sample time with the image.
        gen.requestedTimeToleranceBefore = .zero
        return gen
    }

    private static func sample(_ generator: AVAssetImageGenerator, at seconds: Double) async throws -> (image: CGImage, actualTime: CMTime) {
        let time = TrackRenderer.time(EditTime(seconds))
        do { return try await generator.image(at: time) }
        catch {
            try Task.checkCancellation()
            generator.requestedTimeToleranceBefore = CMTime(seconds: 0.15, preferredTimescale: 600)
            defer { generator.requestedTimeToleranceBefore = .zero }
            return try await generator.image(at: time)
        }
    }

    private static func signature(_ image: CGImage) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: 8 * 6 * 4)
        pixels.withUnsafeMutableBytes { bytes in
            let ctx = CGContext(data: bytes.baseAddress, width: 8, height: 6, bitsPerComponent: 8, bytesPerRow: 32,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            ctx?.interpolationQuality = .low
            ctx?.draw(image, in: CGRect(x: 0, y: 0, width: 8, height: 6))
        }
        return pixels
    }

    static func frame(_ item: AVPlayerItem, at seconds: Double, edge: CGFloat) async throws -> (CGImage, Double) {
        let generator = generator(item, edge: edge)
        let r = try await sample(generator, at: seconds)
        return (r.image, r.actualTime.seconds)
    }

    static func sheet(item: AVPlayerItem, span: EditInterval, side: Int, mode: String, cuts: [Double]) async throws -> Sheet {
        let capacity = side * side
        let first = span.start.seconds, last = span.end.seconds
        let step = item.videoComposition?.frameDuration.seconds ?? 1.0 / 30
        let frame = step.isFinite && step > 0 ? step : 1.0 / 30
        // Keep the frames exactly as requested, even when an editor timeline has black gaps.
        let limit = min(capacity, max(1, Int(ceil(span.duration.seconds / frame))))
        let candidates: [Double]
        if mode == "joins" {
            let points = cuts.filter { $0 > first && $0 < last }
            guard !points.isEmpty else { throw RemoteFailure(422, "No clip boundaries in this range.") }
            guard points.count <= capacity / 2 else { throw RemoteFailure(422, "Too many joins. Narrow the range or increase size.") }
            candidates = points.flatMap { [max(first, $0 - frame), $0] }
        } else {
            let n = mode == "even" ? limit : min(limit * 3, max(limit, Int(ceil(span.duration.seconds / frame))))
            var times: [Double] = (0..<n).map { index in
                let t = first + (Double(index) + 0.5) * (last - first) / Double(n)
                return max(first, min(last - min(frame, span.duration.seconds), floor(t / frame + 0.00001) * frame))
            }
            if mode != "even" {
                // Include short edited shots that fall entirely between regular samples.
                let edges = [first] + cuts.filter { first < $0 && $0 < last } + [last]
                let intervals = edges.count - 1, budget = min(limit * 2, intervals)
                for i in 0..<budget {
                    let index = i * intervals / budget
                    times.append((edges[index] + edges[index + 1]) / 2)
                }
            }
            candidates = mode == "even" ? times : Set(times).sorted()
        }
        let gen = generator(item, edge: 280)
        var chosen: [Tile] = [], previous = [UInt8]()
        var bands = [Tile?](repeating: nil, count: limit)
        for t in candidates {
            try Task.checkCancellation()
            let r = try await sample(gen, at: t)
            if mode == "even" || mode == "joins" {
                chosen.append(Tile(time: r.actualTime.seconds, image: r.image, difference: 0))
                continue
            }
            let sig = signature(r.image)
            let distance = zip(sig, previous).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
            let difference = Double(distance) / (8 * 6 * 3 * 255)
            let tile = Tile(time: r.actualTime.seconds, image: r.image, difference: difference)
            if mode == "hybrid" {
                let band = min(limit - 1, max(0, Int((t - first) / (last - first) * Double(limit))))
                if difference > (bands[band]?.difference ?? -1) { bands[band] = tile }
                previous = sig
            } else if previous.isEmpty || difference >= 0.07 {
                // Measure against the previous distinct image so a gradual dissolve
                // can register too. Always keep the opening shot and cap retained images.
                chosen.append(tile)
                previous = sig
                if chosen.count > limit, let weakest = chosen.indices.dropFirst().min(by: { chosen[$0].difference < chosen[$1].difference }) {
                    chosen.remove(at: weakest)
                }
            }
        }
        if mode == "hybrid" { chosen = bands.compactMap { $0 } }
        guard let picture = chosen.first?.image else { throw RemoteFailure(422, "No frames in the requested range.") }
        let aspect = Double(picture.width) / Double(picture.height)
        let height = min(260, max(96, Int(270 / aspect)))
        let width = max(136, min(320, Int(Double(height) * aspect)))
        let label = 24
        let columns = min(chosen.count, mode == "joins" ? 2 : side)
        let rows = (chosen.count + columns - 1) / columns
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        var manifest: [[String: Any]] = []
        let image = UIGraphicsImageRenderer(size: CGSize(width: width * columns, height: (height + label) * rows), format: format).image { ctx in
            UIColor.black.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: width * columns, height: (height + label) * rows))
            for (i, tile) in chosen.enumerated() {
                let x = width * (i % columns), y = (height + label) * (i / columns)
                let box = CGRect(x: x + 1, y: y, width: width - 2, height: height)
                let size = CGSize(width: tile.image.width, height: tile.image.height)
                UIImage(cgImage: tile.image).draw(in: AVMakeRect(aspectRatio: size, insideRect: box))
                let id = "R\(i / columns + 1)C\(i % columns + 1)"
                let from = i == 0 ? first : (mode == "shots" ? tile.time : (chosen[i - 1].time + tile.time) / 2)
                let until = i + 1 == chosen.count ? last : (mode == "shots" ? chosen[i + 1].time : (tile.time + chosen[i + 1].time) / 2)
                manifest.append(["id": id, "time": tile.time, "start": max(first, from), "end": min(last, until)])
                let stamp = String(format: "%@   %02d:%06.3f", id, Int(tile.time / 60), tile.time.truncatingRemainder(dividingBy: 60))
                (stamp as NSString).draw(at: CGPoint(x: x + 5, y: y + height + 2), withAttributes: [.font: UIFont.monospacedDigitSystemFont(ofSize: 15, weight: .semibold), .foregroundColor: UIColor.white])
            }
        }
        guard let jpeg = image.jpegData(compressionQuality: 0.85) else { throw RemoteFailure(422, "Could not encode contact sheet.") }
        return Sheet(jpeg: jpeg, tiles: manifest)
    }

    static func audition(_ item: AVPlayerItem, range: EditInterval) async throws -> Data {
        guard range.duration.seconds <= 12 else { throw RemoteFailure(422, "Auditions are limited to 12 seconds.") }
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("yourec-audition-" + UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: dest) }
        let scope = CMTimeRange(start: TrackRenderer.time(range.start), end: TrackRenderer.time(range.end))
        try await MediaRenderer.encode(item.asset, preset: AVAssetExportPresetMediumQuality, to: dest, type: .mp4, range: scope,
                                       videoComposition: item.videoComposition, audioMix: item.audioMix) { _ in }
        return try Data(contentsOf: dest, options: .mappedIfSafe)
    }
}
