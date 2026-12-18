// AuraFX: YouTube links for Add Layer > From a link.
// Finds the video with YouTubeKit (on the phone first, then its yt-dlp fallback server),
// downloads the best H.264 video up to 1080p plus the AAC audio, and merges them into one mp4.
// Called from AurPhone.mm through plain C functions, so no generated Swift header is needed.

import Foundation
import AVFoundation
@_implementationOnly import YouTubeKit

/// kind 0 = progress message, 1 = finished (text is the file path), 2 = failed (text is the reason)
typealias AurYTCallback = @convention(c) (Int32, UnsafePointer<CChar>?) -> Void

@_cdecl("AurYTFetch")
func AurYTFetch(_ linkC: UnsafePointer<CChar>, _ dirC: UnsafePointer<CChar>, _ cb: AurYTCallback)
{
    let link = String(cString: linkC)
    let dir = String(cString: dirC)
    Task.detached(priority: .userInitiated) {
        let say: (Int32, String) -> Void = { k, s in s.withCString { cb(k, $0) } }
        do {
            let path = try await AurYT.fetch(link: link, dir: dir) { say(0, $0) }
            say(1, path)
        } catch {
            say(2, AurYT.explain(error))
        }
    }
}

private struct AurYTFail: Error { let text: String }

/// bytes finished so far and the file size, shared with the progress ticker
private final class AurYTCount
{
    private let lock = NSLock()
    private var pos: Int64 = 0, total: Int64 = -1
    func set(_ p: Int64, _ t: Int64) { lock.lock(); pos = p; total = t; lock.unlock() }
    func get() -> (Int64, Int64) { lock.lock(); defer { lock.unlock() }; return (pos, total) }
}

private enum AurYT
{
    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 60
        c.timeoutIntervalForResource = 60 * 60
        c.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: c)
    }()

    static func height(_ s: YouTubeKit.Stream) -> Int { s.videoResolution ?? 0 }

    static func fetch(link: String, dir: String, say: @escaping (String) -> Void) async throws -> String
    {
        guard let url = URL(string: link) else { throw AurYTFail(text: "That doesn't look like a YouTube link") }
        say("Finding the YouTube video…")
        let yt = YouTube(url: url, methods: [.local, .remote])
        let streams = try await yt.streams
        if streams.isEmpty { throw AurYTFail(text: "YouTube didn't give any video for this link") }

        // separate video (up to 1080p, H.264 first so editing stays smooth) + AAC audio
        let videoOnly = streams.filter { $0.includesVideoTrack && !$0.includesAudioTrack && $0.fileExtension == .mp4 && $0.isNativelyPlayable && height($0) <= 1080 }
        let h264 = videoOnly.filter { $0.videoCodec == .avc1 }
        let pickVideo = (h264.isEmpty ? videoOnly : h264).max { a, b in
            height(a) != height(b) ? height(a) < height(b) : (a.bitrate ?? 0) < (b.bitrate ?? 0)
        }
        let pickAudio = streams.filter { $0.includesAudioTrack && !$0.includesVideoTrack && $0.audioCodec == .mp4a }
            .max { ($0.bitrate ?? 0) < ($1.bitrate ?? 0) }
        // one file with both (YouTube only offers these up to 360p now)
        let pickBoth = streams.filter { $0.includesVideoAndAudioTrack && $0.fileExtension == .mp4 && $0.isNativelyPlayable }
            .max { height($0) < height($1) }

        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let key = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let out = URL(fileURLWithPath: dir).appendingPathComponent(key + ".mp4")

        if let v = pickVideo, let a = pickAudio, height(v) > (pickBoth.map(height) ?? 0)
        {
            let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            let vf = tmp.appendingPathComponent(key + "-v.mp4"), af = tmp.appendingPathComponent(key + "-a.m4a")
            defer { try? FileManager.default.removeItem(at: vf); try? FileManager.default.removeItem(at: af) }
            try await v.waitUntilAvailable()
            try await download(v.url, to: vf, label: "Downloading \(height(v))p video", say: say)
            try await download(a.url, to: af, label: "Downloading the sound", say: say)
            say("Putting the video and sound together…")
            try await merge(video: vf, audio: af, out: out)
        }
        else if let b = pickBoth
        {
            try await b.waitUntilAvailable()
            try await download(b.url, to: out, label: "Downloading \(height(b))p video", say: say)
        }
        else if let v = pickVideo
        {
            try await v.waitUntilAvailable()
            try await download(v.url, to: out, label: "Downloading \(height(v))p video (no sound found)", say: say)
        }
        else
        {
            throw AurYTFail(text: "YouTube only offered formats iPhone can't play for this video")
        }

        let tracks = try await AVURLAsset(url: out).loadTracks(withMediaType: .video)
        if tracks.isEmpty
        {
            try? FileManager.default.removeItem(at: out)
            throw AurYTFail(text: "The download didn't contain a playable video")
        }
        return out.path
    }

    /// YouTube slows down whole-file downloads, so fetch it in ~9 MB pieces.
    /// progress for the download card (AurPhone.mm): "\u{1}label\tbytes\ttotal"
    static func prog(_ label: String, _ pos: Int64, _ total: Int64) -> String { "\u{1}\(label)\t\(pos)\t\(total)" }

    /// bytes of the piece being fetched right now, so the bar moves between pieces too
    static func liveBytes() async -> Int64
    {
        let tasks: [URLSessionTask] = await withCheckedContinuation { c in AurYT.session.getAllTasks { c.resume(returning: $0) } }
        return tasks.filter { $0.state == .running }.reduce(Int64(0)) { $0 + $1.countOfBytesReceived }
    }

    static func download(_ u: URL, to file: URL, label: String, say: @escaping (String) -> Void) async throws
    {
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let h = try FileHandle(forWritingTo: file)
        defer { try? h.close() }
        let chunk: Int64 = 9 * 1024 * 1024
        var pos: Int64 = 0, total: Int64 = -1
        let done = AurYTCount()
        say(prog(label, 0, -1))
        let ticker = Task.detached {
            while !Task.isCancelled
            {
                try? await Task.sleep(nanoseconds: 250_000_000)
                if Task.isCancelled { break }
                let (p, t) = done.get()
                let live = await AurYT.liveBytes()
                if Task.isCancelled { break }
                say(AurYT.prog(label, p + live, t))
            }
        }
        defer { ticker.cancel() }
        while total < 0 || pos < total
        {
            var rq = URLRequest(url: u)
            rq.setValue("bytes=\(pos)-\(pos + chunk - 1)", forHTTPHeaderField: "Range")
            var got: (Data, HTTPURLResponse)? = nil
            var lastError: Error? = nil
            for attempt in 0..<4
            {
                do {
                    let (d, r) = try await session.data(for: rq)
                    if let hr = r as? HTTPURLResponse
                    {
                        got = (d, hr)
                        if hr.statusCode == 200 || hr.statusCode == 206 || hr.statusCode == 416 { break }
                    }
                } catch { lastError = error }
                if attempt < 3 { try await Task.sleep(nanoseconds: UInt64(attempt + 1) * 700_000_000) }
            }
            guard let g = got else { throw lastError ?? AurYTFail(text: "the download stopped") }
            let (d, r) = g
            if r.statusCode == 416 { break }
            guard r.statusCode == 200 || r.statusCode == 206 else { throw AurYTFail(text: "YouTube refused the download (HTTP \(r.statusCode))") }
            if d.isEmpty { break }
            // the server ignored the range and sent the whole file: start the file over, don't append it
            if r.statusCode == 200 && pos > 0 { try h.truncate(atOffset: 0); pos = 0 }
            try h.write(contentsOf: d)
            pos += Int64(d.count)
            if r.statusCode == 200 { break }   // the server sent the whole file at once
            if total < 0, let cr = r.value(forHTTPHeaderField: "Content-Range"), let slash = cr.lastIndex(of: "/"),
               let t = Int64(cr[cr.index(after: slash)...]) { total = t }
            done.set(pos, total)
            if total < 0 && Int64(d.count) < chunk { break }
        }
        if pos == 0 { throw AurYTFail(text: "YouTube sent an empty file") }
    }

    static func merge(video: URL, audio: URL, out: URL) async throws
    {
        let va = AVURLAsset(url: video), aa = AVURLAsset(url: audio)
        guard let vt = try await va.loadTracks(withMediaType: .video).first else { throw AurYTFail(text: "the video part was empty") }
        let vDur = try await va.load(.duration)
        let comp = AVMutableComposition()
        guard let cv = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw AurYTFail(text: "couldn't build the video") }
        try cv.insertTimeRange(CMTimeRange(start: .zero, duration: vDur), of: vt, at: .zero)
        cv.preferredTransform = try await vt.load(.preferredTransform)
        if let at = try await aa.loadTracks(withMediaType: .audio).first,
           let ca = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        {
            let aDur = try await aa.load(.duration)
            try ca.insertTimeRange(CMTimeRange(start: .zero, duration: CMTimeMinimum(vDur, aDur)), of: at, at: .zero)
        }
        try? FileManager.default.removeItem(at: out)
        guard let ex = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough)
        else { throw AurYTFail(text: "couldn't save the video") }
        ex.outputURL = out
        ex.outputFileType = .mp4
        ex.shouldOptimizeForNetworkUse = false
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in ex.exportAsynchronously { c.resume() } }
        if ex.status != .completed
        {
            throw AurYTFail(text: "couldn't save the video (\(ex.error?.localizedDescription ?? "unknown"))")
        }
    }

    static func explain(_ e: Error) -> String
    {
        if let f = e as? AurYTFail { return "YouTube: " + f.text }
        let d = (e as? LocalizedError)?.errorDescription ?? e.localizedDescription
        return "YouTube blocked this one (\(d)). Try again in a bit, or screen-record it and add it with From Phone…"
    }
}
