import CryptoKit
import Foundation
import HuggingFace

enum ModelDownload {
    static func huggingFaceRequest(_ url: URL) async throws -> URLRequest {
        var request = URLRequest(url: url)
        if url.scheme == "https", url.host == "huggingface.co", let token = try await TokenProvider.environment.getToken() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    static func install(
        _ plan: ModelDownloadPlan,
        at directory: URL,
        progress: @escaping @Sendable (ModelTransfer) -> Void
    ) async throws {
        let fileManager = FileManager.default
        let staging = stagingDirectory(for: directory)
        if fileManager.fileExists(atPath: staging.path) { try fileManager.removeItem(at: staging) }
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: staging) }

        let totalBytes = plan.totalBytes
        var installedBytes: Int64 = 0
        for asset in plan.files {
            let previousBytes = installedBytes
            let target = staging.appending(path: asset.filename)
            try fileManager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try await FileDownload.fetch(asset.source, to: target, size: asset.size) { written in
                progress(.init(downloadedBytes: previousBytes + min(written, asset.size), totalBytes: totalBytes, currentFile: asset.filename))
            }
            guard try matches(target, size: asset.size, sha256: asset.sha256) else {
                throw AppFailure.modelDownloadFailed("File verification failed: \(asset.filename).")
            }
            if !asset.modelMetadata.isEmpty {
                let file = try FileHandle(forWritingTo: target)
                defer { try? file.close() }
                try file.seekToEnd()
                try file.write(contentsOf: asset.modelMetadata)
            }
            installedBytes += asset.size
            progress(.init(downloadedBytes: installedBytes, totalBytes: totalBytes))
        }
        let files = Set(plan.files.map(\.filename))
        if case .text = plan.request, files.contains(ModelWeightIndex.filename),
           !ModelWeightIndex.isValid(in: staging, files: files) {
            throw AppFailure.modelDownloadFailed("The MLX weight index is invalid or references missing model shards.")
        }
        if fileManager.fileExists(atPath: directory.path) {
            _ = try fileManager.replaceItemAt(directory, withItemAt: staging)
        } else {
            try fileManager.moveItem(at: staging, to: directory)
        }
    }

    static func stagingDirectory(for directory: URL) -> URL {
        directory.deletingLastPathComponent().appending(path: ".download-\(directory.lastPathComponent)")
    }

    static func verifiedCache(_ model: GigaAMModel, at directory: URL) -> Bool {
        guard model.isDownloaded(at: directory) else { return false }
        return model.assets.allSatisfy { asset in
            (try? matches(directory.appending(path: asset.filename), size: asset.installedSize, sha256: asset.installedSHA256 ?? asset.sha256)) == true
        }
    }

    private static func matches(_ url: URL, size: Int64, sha256: String?) throws -> Bool {
        guard try url.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init) == size else { return false }
        guard let sha256 else { return true }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let data = try file.read(upToCount: 1_048_576), !data.isEmpty {
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined() == sha256
    }
}

private final class FileDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let target: URL
    private let size: Int64
    private let progress: @Sendable (Int64) -> Void
    private let continuation: CheckedContinuation<Void, any Error>
    // URLSession calls these methods on its serial delegate queue.
    private var result: Result<Void, any Error>?
    private var lastReportedBytes: Int64 = 0

    private init(target: URL, size: Int64, progress: @escaping @Sendable (Int64) -> Void, continuation: CheckedContinuation<Void, any Error>) {
        self.target = target
        self.size = size
        self.progress = progress
        self.continuation = continuation
    }

    static func fetch(_ url: URL, to target: URL, size: Int64, progress: @escaping @Sendable (Int64) -> Void) async throws {
        var resumeData: Data?
        for attempt in 0...2 {
            do {
                try await download(url, resumeData: resumeData, to: target, size: size, progress: progress)
                return
            } catch let error as URLError where attempt < 2 && [.networkConnectionLost, .timedOut].contains(error.code) {
                resumeData = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data
                if resumeData == nil { progress(0) }
            }
        }
    }

    private static func download(_ url: URL, resumeData: Data?, to target: URL, size: Int64, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let request = try await ModelDownload.huggingFaceRequest(url)
        try await withCheckedThrowingContinuation { continuation in
            let delegate = FileDownload(target: target, size: size, progress: progress, continuation: continuation)
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            let task = resumeData.map(session.downloadTask(withResumeData:)) ?? session.downloadTask(with: request)
            task.resume()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        var forwarded = request
        if request.url?.host != "huggingface.co" || request.url?.scheme != "https" {
            forwarded.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        completionHandler(forwarded)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > size || totalBytesExpectedToWrite > size {
            result = .failure(AppFailure.modelDownloadFailed("The server sent more data than listed in the download review."))
            downloadTask.cancel()
            return
        }
        guard totalBytesWritten - lastReportedBytes >= 1_048_576 else { return }
        lastReportedBytes = totalBytesWritten
        progress(totalBytesWritten)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        result = Result {
            guard let response = downloadTask.response as? HTTPURLResponse, 200..<300 ~= response.statusCode else {
                let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
                throw AppFailure.modelDownloadFailed("Download returned HTTP \(status).")
            }
            try FileManager.default.moveItem(at: location, to: target)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        defer { session.finishTasksAndInvalidate() }
        if let result {
            continuation.resume(with: result)
        } else if let error {
            continuation.resume(throwing: error)
        } else {
            continuation.resume(throwing: AppFailure.modelDownloadFailed("Download did not return a file."))
        }
    }
}
