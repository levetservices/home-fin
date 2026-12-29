import AVFoundation
import Foundation
import HomeFinKit
import Observation
#if os(iOS)
import UIKit
#endif

/// Netflix-style downloads: films and episodes saved to the device for watching offline. They
/// come through background sessions, so they keep downloading when the app isn't open: originals as
/// one file, converted copies in chunks (HLS). Either carries on from where it was cut off.
@MainActor
@Observable
final class DownloadManager: NSObject {
    /// Every download for every profile on this device (views filter by the signed-in user).
    private(set) var records: [DownloadRecord] = []

    let store: DownloadStore
    @ObservationIgnored private var session: URLSession!
    @ObservationIgnored private var chunkSession: AVAssetDownloadURLSession!
    /// Being set up right now, so two taps (or a tap and an automatic restart) don't start it twice.
    @ObservationIgnored private var starting: Set<String> = []
    /// Carries on a download the system reports as cut off; set once someone is signed in.
    @ObservationIgnored private var restart: (@MainActor (DownloadRecord) async -> Void)?

    static let sessionIdentifier = "app.homefin.downloads"
    static let chunkSessionIdentifier = "app.homefin.downloads.chunks"

    override init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var directory = base.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Re-downloadable, so keep it out of iCloud backups.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? directory.setResourceValues(values)
        store = DownloadStore(directory: directory)
        super.init()
        session = URLSession(configuration: Self.configuration(Self.sessionIdentifier), delegate: self, delegateQueue: nil)
        chunkSession = AVAssetDownloadURLSession(configuration: Self.configuration(Self.chunkSessionIdentifier),
                                                 assetDownloadDelegate: self, delegateQueue: nil)
        reload()
        Task { await findInterrupted() }
    }

    private static func configuration(_ identifier: String) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.background(withIdentifier: identifier)
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        configuration.timeoutIntervalForRequest = 300
        return configuration
    }

    private func reload() {
        records = store.all()
    }

    // MARK: asking

    func records(for userId: String?) -> [DownloadRecord] {
        records.filter { $0.userId == userId }
    }

    func record(_ itemId: String) -> DownloadRecord? {
        records.first { $0.id == itemId }
    }

    /// A finished download's file, for playing offline.
    func localFile(for itemId: String) -> URL? {
        guard let record = record(itemId), record.state == .finished else { return nil }
        let url = store.fileURL(for: record)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func artwork(for record: DownloadRecord) -> URL? {
        store.artworkURL(for: record)
    }

    func bytesUsed(for userId: String?) -> Int64 {
        store.totalBytes(userId: userId)
    }

    // MARK: downloading

    /// Downloads a film or episode (fetches its media details first), or carries on one that
    /// failed: from where it stopped when the system kept its place, otherwise from the beginning.
    func download(_ item: Item, jellyfin: JellyfinClient, quality: DownloadQuality, wifiOnly: Bool) async {
        guard record(item.id) == nil || record(item.id)?.state == .failed, let userId = jellyfin.userId,
              starting.insert(item.id).inserted else { return }
        defer { starting.remove(item.id) }

        if let partial = partialPackage(item.id) {
            restarted(item.id)
            startChunks(partial, id: item.id, title: item.name, wifiOnly: wifiOnly)
            return
        }
        if record(item.id) != nil, let resumeData = store.takeResumeData(for: item.id) {
            restarted(item.id)
            let task = session.downloadTask(withResumeData: resumeData)
            task.taskDescription = item.id
            task.resume()
            return
        }

        let full = (try? await jellyfin.item(item.id)) ?? item
        var series: Item?
        if let seriesId = full.seriesId { series = try? await jellyfin.item(seriesId) }

        let source = jellyfin.downloadSource(for: full, quality: quality)
        var record = DownloadRecord(item: full, series: series, fileName: "\(full.id).\(source.fileExtension)", quality: quality, userId: userId)
        record.bytesExpected = source.expectedBytes
        record.state = .downloading
        store.upsert(record)
        reload()

        if source.isOriginal {
            var request = URLRequest(url: source.url)
            request.allowsCellularAccess = !wifiOnly
            request.allowsExpensiveNetworkAccess = !wifiOnly
            let task = session.downloadTask(with: request)
            task.taskDescription = full.id
            if let expected = source.expectedBytes { task.countOfBytesClientExpectsToReceive = expected }
            task.resume()
        } else {
            do {
                try await jellyfin.checkDownload(source)
            } catch {
                failed(full.id, reason: error.localizedDescription, interrupted: (error as? HomeFinError)?.code == "offline")
                return
            }
            // Deleted while we were asking.
            guard store.record(full.id) != nil else { return }
            startChunks(source.url, id: full.id, title: full.name, wifiOnly: wifiOnly)
        }

        await saveArtwork(for: full, series: series, jellyfin: jellyfin)
    }

    /// Fetches a converted copy chunk by chunk. `url` is the server's playlist, or a part-finished
    /// package on this device, which the system carries on filling.
    private func startChunks(_ url: URL, id: String, title: String?, wifiOnly: Bool) {
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetAllowsCellularAccessKey: !wifiOnly,
            AVURLAssetAllowsExpensiveNetworkAccessKey: !wifiOnly
        ])
        let task = chunkSession.makeAssetDownloadTask(downloadConfiguration: AVAssetDownloadConfiguration(asset: asset, title: title ?? "Home Fin"))
        task.taskDescription = id
        task.resume()
    }

    /// What a cut-off chunked download has fetched so far, if it's still there.
    private func partialPackage(_ itemId: String) -> URL? {
        guard let record = store.record(itemId), record.assetPath != nil else { return nil }
        let url = store.fileURL(for: record)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private func restarted(_ itemId: String) {
        store.update(itemId) {
            $0.state = .downloading
            $0.failure = nil
            $0.interrupted = nil
        }
        reload()
    }

    /// Tasks still in the system's hands, in either session.
    private func runningTasks() async -> [URLSessionTask] {
        let files = await session.allTasks
        let chunks = await chunkSession.allTasks
        return files + chunks
    }

    /// Every episode of a season that isn't downloaded yet.
    func download(episodes: [Item], jellyfin: JellyfinClient, quality: DownloadQuality, wifiOnly: Bool) async {
        for episode in episodes where record(episode.id) == nil {
            await download(episode, jellyfin: jellyfin, quality: quality, wifiOnly: wifiOnly)
        }
    }

    func delete(_ itemId: String) {
        cancelTask(for: itemId)
        store.remove(itemId)
        reload()
    }

    func deleteAll(userId: String?) {
        for record in records(for: userId) { cancelTask(for: record.id) }
        store.removeAll(userId: userId)
        reload()
    }

    private func cancelTask(for itemId: String) {
        for session in [session as URLSession, chunkSession as URLSession] {
            session.getAllTasks { tasks in
                tasks.filter { $0.taskDescription == itemId }.forEach { $0.cancel() }
            }
        }
    }

    /// Finds records left "downloading" with no task behind them (the app was killed).
    private func findInterrupted() async {
        // Listed before asking for the tasks: a download started meanwhile isn't interrupted.
        let candidates = store.all().filter { $0.state == .downloading && !starting.contains($0.id) }.map(\.id)
        let running = Set(await runningTasks().compactMap(\.taskDescription))
        for id in candidates where !running.contains(id) {
            guard let record = store.record(id), record.state == .downloading else { continue }
            let file = store.fileURL(for: record)
            if record.assetPath != nil, AVURLAsset(url: file).assetCache?.isPlayableOffline == true {
                finished(id, bytes: Self.size(ofPackage: file))
            } else if record.assetPath == nil, let size = try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64, size > 0 {
                // It arrived (files are only moved here when complete); the news just hasn't.
                finished(id, bytes: size)
            } else {
                store.update(id) {
                    $0.state = .failed
                    $0.failure = "It was interrupted."
                    $0.interrupted = true
                }
            }
        }
        reload()
    }

    /// Carries on this viewer's interrupted downloads: on signing in, and each time the app comes
    /// back to the front.
    func resumeInterrupted(jellyfin: JellyfinClient, preferences: Preferences) async {
        restart = { [weak self] record in
            guard record.userId == jellyfin.userId else { return }
            await self?.download(record.item, jellyfin: jellyfin, quality: record.quality, wifiOnly: preferences.downloadOnWifiOnly)
        }
        await findInterrupted()
        for record in records(for: jellyfin.userId) where record.state == .failed && record.interrupted == true {
            await restart?(record)
        }
    }

    /// Signed out or switching profile: nothing restarts until someone is signed in again.
    func pauseRestarts() {
        restart = nil
    }

    /// Poster and backdrop saved next to the video so the Downloads page works offline.
    private func saveArtwork(for item: Item, series: Item?, jellyfin: JellyfinClient) async {
        let source = item.isEpisode ? item : (series ?? item)
        guard let url = jellyfin.landscapeURL(source, maxWidth: 640, preferEpisodeStill: item.isEpisode) ?? jellyfin.posterURL(item),
              let (data, _) = try? await URLSession.shared.data(from: url) else { return }
        let name = "\(item.id)-art.jpg"
        try? data.write(to: store.directory.appendingPathComponent(name))
        store.update(item.id) { $0.artworkFile = name }
        reload()
    }

    // MARK: watching offline

    func savePosition(_ itemId: String, seconds: Double, played: Bool) {
        store.savePosition(itemId, seconds: seconds, played: played)
        reload()
    }

    /// Positions watched offline → the server (on reconnect, after playing a download).
    func sync(with jellyfin: JellyfinClient) async {
        if await store.syncPositions(with: jellyfin) > 0 { reload() }
    }

    // MARK: delegate hops

    fileprivate func progressed(_ itemId: String, written: Int64, expected: Int64) {
        guard let current = store.record(itemId), current.state != .finished else { return }
        let new = store.update(itemId, saving: false) { record in
            record.bytesWritten = written
            if expected > 0 { record.bytesExpected = expected }
            record.state = .downloading
        }
        // Repainting on every chunk is wasteful; a whole percent or a few megabytes is enough.
        guard let new, let old = record(itemId) else { return }
        if old.state != .downloading || old.bytesWritten == 0 || Int(new.fraction * 100) != Int(old.fraction * 100)
            || abs(new.bytesWritten - old.bytesWritten) > 5_000_000 { reload() }
    }

    fileprivate func chunksProgressed(_ itemId: String, fraction: Double, received: Int64) {
        guard let current = store.record(itemId), current.state != .finished else { return }
        let new = store.update(itemId, saving: false) { record in
            // After carrying on, the system counts from nothing for a moment: never go backwards.
            record.progress = max(record.progress ?? 0, fraction)
            record.bytesWritten = max(record.bytesWritten, received)
            record.state = .downloading
        }
        guard let new, let old = record(itemId) else { return }
        if old.state != .downloading || old.bytesWritten == 0 || Int(new.fraction * 100) != Int(old.fraction * 100) { reload() }
    }

    /// The system couldn't carry on a part-finished package (its sign-in expired, or it's damaged):
    /// drop it and fetch a new copy. That one starts from the server, so this can't go round in circles.
    fileprivate func startAfresh(_ itemId: String, reason: String) {
        guard let current = store.record(itemId) else { return }
        try? FileManager.default.removeItem(at: store.fileURL(for: current))
        store.update(itemId) {
            $0.assetPath = nil
            $0.progress = nil
            $0.bytesWritten = 0
        }
        failed(itemId, reason: reason, interrupted: true)
        if let restart, let record = record(itemId) { Task { await restart(record) } }
    }

    /// A chunked download is a folder of chunks.
    nonisolated fileprivate static func size(ofPackage url: URL) -> Int64 {
        let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey])
        var total: Int64 = 0
        while let file = files?.nextObject() as? URL {
            total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        return total
    }

    fileprivate func finished(_ itemId: String, bytes: Int64) {
        store.update(itemId) { record in
            record.state = .finished
            record.failure = nil
            record.interrupted = nil
            record.bytesWritten = bytes
            record.bytesExpected = bytes
        }
        reload()
    }

    fileprivate func failed(_ itemId: String, reason: String, interrupted: Bool = false) {
        store.update(itemId) {
            $0.state = .failed
            $0.failure = reason
            $0.interrupted = interrupted
        }
        reload()
    }

    /// The system cancelled it because the app was force-quit (we hear about it at the next launch).
    fileprivate func cutOff(_ itemId: String) {
        guard store.record(itemId)?.state != .finished else { return }
        failed(itemId, reason: "It was interrupted.", interrupted: true)
        if let restart, let record = record(itemId) { Task { await restart(record) } }
    }
}

extension DownloadManager: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                                totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let id = downloadTask.taskDescription else { return }
        Task { @MainActor in self.progressed(id, written: totalBytesWritten, expected: totalBytesExpectedToWrite) }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let id = downloadTask.taskDescription else { return }
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            Task { @MainActor in self.failed(id, reason: DownloadRecord.failureMessage(status: status)) }
            return
        }
        // The temporary file disappears when this returns, so move it now (synchronously).
        guard let record = store.record(id) else { return }
        let destination = store.fileURL(for: record)
        try? FileManager.default.removeItem(at: destination)
        do {
            try FileManager.default.moveItem(at: location, to: destination)
            let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? Int64) ?? 0
            Task { @MainActor in self.finished(id, bytes: size) }
        } catch {
            let reason = error.localizedDescription
            Task { @MainActor in self.failed(id, reason: reason) }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let id = task.taskDescription else { return }
        let chunks = task as? AVAssetDownloadTask
        guard let error else {
            // A single file has already been dealt with in didFinishDownloadingTo.
            if chunks != nil, let record = store.record(id), record.assetPath != nil {
                let size = Self.size(ofPackage: store.fileURL(for: record))
                Task { @MainActor in self.finished(id, bytes: size) }
            }
            return
        }
        let info = (error as NSError).userInfo
        let cancelled = (error as? URLError)?.code == .cancelled
        // The chunk session doesn't always give a reason, but the viewer deleting it removes the
        // record first: if that's still here, the system did it.
        let bySystem = info[NSURLErrorBackgroundTaskCancelledReasonKey] != nil
            || (cancelled && chunks != nil && store.record(id) != nil)
        // A plain cancel is the viewer deleting it.
        if cancelled, !bySystem { return }
        // Its place in the file (originals; a chunked download's package is its own bookmark).
        if store.record(id) != nil, let data = info[NSURLSessionDownloadTaskResumeData] as? Data {
            store.saveResumeData(data, for: id)
        }
        let reason = error.localizedDescription
        // A lost connection leaves a package worth keeping; any other error carrying one on doesn't.
        let connectionErrors: Set<URLError.Code> = [
            .notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotConnectToHost, .cannotFindHost,
            .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff
        ]
        let lostConnection = (error as? URLError).map { connectionErrors.contains($0.code) } ?? false
        let carryingOn = chunks?.urlAsset.url.isFileURL == true
        // Cancelled from the system's own download display: leave it alone.
        let byViewer = (error as NSError).domain == NSCocoaErrorDomain && (error as NSError).code == NSUserCancelledError
        Task { @MainActor in
            if carryingOn, !bySystem, !lostConnection, !byViewer {
                self.startAfresh(id, reason: reason)
            } else if bySystem { self.cutOff(id) } else { self.failed(id, reason: reason, interrupted: error is URLError) }
        }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let identifier = session.configuration.identifier ?? ""
        Task { @MainActor in
            BackgroundDownloadEvents.completions.removeValue(forKey: identifier)?()
        }
    }
}

extension DownloadManager: AVAssetDownloadDelegate {
    /// Where the package is going, known before the first chunk: remembered straight away, so it can
    /// be found again however the download ends.
    nonisolated func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask, willDownloadTo location: URL) {
        remember(location, for: assetDownloadTask)
    }

    /// Called for cancelled and failed downloads too, with what they'd fetched, so this doesn't mean
    /// it's complete: didCompleteWithError decides that.
    nonisolated func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask, didFinishDownloadingTo location: URL) {
        remember(location, for: assetDownloadTask)
    }

    nonisolated private func remember(_ location: URL, for task: AVAssetDownloadTask) {
        guard let id = task.taskDescription else { return }
        if store.update(id, { $0.assetPath = DownloadStore.assetPath(for: location) }) == nil {
            // Deleted by the viewer meanwhile: don't leave the chunks behind.
            try? FileManager.default.removeItem(at: location)
        }
    }

    nonisolated func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask, didLoad timeRange: CMTimeRange,
                                totalTimeRangesLoaded loadedTimeRanges: [NSValue], timeRangeExpectedToLoad: CMTimeRange) {
        guard let id = assetDownloadTask.taskDescription else { return }
        let expected = timeRangeExpectedToLoad.duration.seconds
        guard expected.isFinite, expected > 0 else { return }
        let loaded = loadedTimeRanges.reduce(0.0) { $0 + $1.timeRangeValue.duration.seconds }
        let received = assetDownloadTask.countOfBytesReceived
        Task { @MainActor in self.chunksProgressed(id, fraction: loaded / expected, received: received) }
    }
}

/// iOS hands the app a completion handler when it wakes it to finish background downloads; it's
/// called once the session has delivered everything.
@MainActor
enum BackgroundDownloadEvents {
    /// By session identifier: there's one session for files and one for chunks.
    static var completions: [String: () -> Void] = [:]
}
