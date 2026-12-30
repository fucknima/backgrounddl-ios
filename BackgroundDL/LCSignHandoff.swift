import Foundation
import Network
import UIKit

private let lcsignURLSafeASCII = CharacterSet(
    charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~"
)

enum LCSignHandoffError: LocalizedError {
    case notInstalled
    case fileMissing
    case serverFailed(String)
    case cannotOpen

    var errorDescription: String? {
        switch self {
        case .notInstalled:
            return "未安装 LCSign。请先安装 LCSign 后再发送 IPA。"
        case .fileMissing:
            return "找不到本地 IPA 文件，可能已在「文件」App 中移动或删除。"
        case .serverFailed(let message):
            return "无法准备本地文件传输：\(message)"
        case .cannotOpen:
            return "无法打开 LCSign。"
        }
    }
}

/// LCSign's `loadcontroller://import` only accepts an http(s) URL, not file://.
/// To hand over a local IPA without re-downloading it, serve the file from a
/// short-lived tokenized loopback server while LCSign downloads it, then open
/// the documented URL scheme.
@MainActor
final class LCSignHandoff {
    static let shared = LCSignHandoff()

    private var server: LoopbackIPAServer?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var cleanupWorkItem: DispatchWorkItem?
    private var generation = 0

    private init() {}

    func handOff(fileURL: URL, filename: String, completion: @escaping (Result<Void, Error>) -> Void) {
        stopActive()
        let expectedGeneration = generation
        guard UIApplication.shared.canOpenURL(URL(string: "loadcontroller://")!) else {
            completion(.failure(LCSignHandoffError.notInstalled))
            return
        }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            completion(.failure(LCSignHandoffError.fileMissing))
            return
        }

        let name = Self.safeName(filename)
        do {
            let server = try LoopbackIPAServer(fileURL: fileURL, filename: name)
            self.server = server
            Task { @MainActor in
                do {
                    let port = try await server.start()
                    guard self.generation == expectedGeneration else {
                        server.stop()
                        return
                    }
                    let localURL = server.serveURL(port: port)
                    let deepLink = Self.deepLink(localURL: localURL, name: name)
                    self.beginBackgroundTask(for: expectedGeneration)
                    UIApplication.shared.open(deepLink, options: [:]) { success in
                        Task { @MainActor in
                            guard self.generation == expectedGeneration else { return }
                            if success {
                                self.scheduleCleanup(for: expectedGeneration)
                                completion(.success(()))
                            } else {
                                self.stopActive()
                                completion(.failure(LCSignHandoffError.cannotOpen))
                            }
                        }
                    }
                } catch {
                    server.stop()
                    guard self.generation == expectedGeneration else { return }
                    self.server = nil
                    self.endBackgroundTask()
                    completion(.failure(LCSignHandoffError.serverFailed(error.localizedDescription)))
                }
            }
        } catch {
            completion(.failure(LCSignHandoffError.serverFailed(error.localizedDescription)))
        }
    }

    static func deepLink(localURL: URL, name: String) -> URL {
        // The loopback URL is pure ASCII (token + download.ipa). Encode the name
        // strictly so characters like & or % cannot break LCSign's query parsing.
        let encodedName = name.addingPercentEncoding(withAllowedCharacters: lcsignURLSafeASCII) ?? "download.ipa"
        let raw = "loadcontroller://import?url=\(localURL.absoluteString)&name=\(encodedName)"
        return URL(string: raw) ?? URL(string: "loadcontroller://import")!
    }

    private func beginBackgroundTask(for expectedGeneration: Int) {
        endBackgroundTask()
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "LCSignIPAHandoff") { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == expectedGeneration else { return }
                self.stopActive()
            }
        }
    }

    private func scheduleCleanup(for expectedGeneration: Int) {
        cleanupWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == expectedGeneration else { return }
                self.stopActive()
            }
        }
        cleanupWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 90, execute: item)
    }

    private func stopActive() {
        generation &+= 1
        cleanupWorkItem?.cancel()
        cleanupWorkItem = nil
        server?.stop()
        server = nil
        endBackgroundTask()
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private static func safeName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned = trimmed.components(separatedBy: CharacterSet(charactersIn: "/\\:\0\r\n"))
            .joined(separator: "_")
        guard !cleaned.isEmpty, cleaned != ".", cleaned != ".." else { return "下载文件.ipa" }
        guard cleaned.count > 180 else { return cleaned }
        let ext = URL(fileURLWithPath: cleaned).pathExtension
        let suffix = ext.isEmpty ? "" : "." + ext
        let base = suffix.isEmpty ? cleaned : String(cleaned.dropLast(suffix.count))
        return String(base.prefix(max(1, 180 - suffix.count))) + suffix
    }
}

private final class LoopbackIPAServer {
    private let queue = DispatchQueue(label: "com.example.backgrounddl.loopback", qos: .userInitiated)
    private let fileURL: URL
    private let filename: String
    private let fileSize: UInt64
    private let token: String
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var startContinuation: CheckedContinuation<UInt16, Error>?
    private var finishedStarting = false
    private var stopped = false
    private var startAttempt = 0

    init(fileURL: URL, filename: String) throws {
        let values = try fileURL.resourceValues(forKeys: [.fileSizeKey])
        guard let size = values.fileSize, size > 0 else {
            throw NSError(domain: "BackgroundDL.LCSignHandoff", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "IPA 文件为空或无法读取。"])
        }
        self.fileURL = fileURL
        self.filename = filename
        self.fileSize = UInt64(size)
        self.token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    }

    func serveURL(port: UInt16) -> URL {
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = Int(port)
        components.path = "/\(token)/download.ipa"
        return components.url ?? URL(string: "http://127.0.0.1:\(port)/\(token)/download.ipa")!
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: NSError(domain: "BackgroundDL.LCSignHandoff", code: 2))
                    return
                }
                guard !self.stopped else {
                    continuation.resume(throwing: NSError(domain: "BackgroundDL.LCSignHandoff", code: 3,
                        userInfo: [NSLocalizedDescriptionKey: "本地传输已取消。"]))
                    return
                }
                self.startContinuation = continuation
                self.beginListener(attempt: 0)
            }
        }
    }

    func stop() {
        queue.async {
            self.stopped = true
            if let continuation = self.startContinuation {
                self.startContinuation = nil
                self.finishedStarting = true
                continuation.resume(throwing: NSError(domain: "BackgroundDL.LCSignHandoff", code: 4,
                    userInfo: [NSLocalizedDescriptionKey: "本地传输已停止。"]))
            }
            self.listener?.cancel()
            self.listener = nil
            for connection in self.connections.values {
                connection.cancel()
            }
            self.connections.removeAll()
        }
    }

    private func beginListener(attempt: Int) {
        startAttempt += 1
        let token = startAttempt
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        switch attempt {
        case 0:
            // Bind explicitly to IPv4 loopback so the IPA is never exposed to the LAN.
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        case 1:
            parameters.requiredInterfaceType = .loopback
        default:
            break
        }
        do {
            let listener = try NWListener(using: parameters)
            self.listener = listener
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.stateUpdateHandler = { [weak self] state in
                self?.listenerStateChanged(state, token: token, attempt: attempt)
            }
            listener.start(queue: queue)
        } catch {
            handleListenerStartFailure(error, attempt: attempt)
        }
    }

    private func handleListenerStartFailure(_ error: Error, attempt: Int) {
        guard !finishedStarting, !stopped else { return }
        startAttempt += 1
        listener?.cancel()
        listener = nil
        if attempt < 2 {
            beginListener(attempt: attempt + 1)
        } else {
            finishStart(.failure(error))
        }
    }

    private func listenerStateChanged(_ state: NWListener.State, token: Int, attempt: Int) {
        guard token == startAttempt, !finishedStarting else { return }
        switch state {
        case .ready:
            guard let port = listener?.port?.rawValue else {
                handleListenerStartFailure(NSError(domain: "BackgroundDL.LCSignHandoff", code: 5,
                    userInfo: [NSLocalizedDescriptionKey: "无法获取本地端口。"]), attempt: attempt)
                return
            }
            finishStart(.success(port))
        case .failed(let error):
            handleListenerStartFailure(error, attempt: attempt)
        case .cancelled:
            finishStart(.failure(NSError(domain: "BackgroundDL.LCSignHandoff", code: 6,
                userInfo: [NSLocalizedDescriptionKey: "本地端口已关闭。"])))
        default:
            break
        }
    }

    private func finishStart(_ result: Result<UInt16, Error>) {
        guard !finishedStarting else { return }
        finishedStarting = true
        let continuation = startContinuation
        startContinuation = nil
        continuation?.resume(with: result)
    }

    private func accept(_ connection: NWConnection) {
        guard !stopped, Self.isLoopback(connection.endpoint) else {
            connection.cancel()
            return
        }
        let key = ObjectIdentifier(connection)
        connections[key] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            switch state {
            case .failed, .cancelled:
                if let connection {
                    self?.connections.removeValue(forKey: ObjectIdentifier(connection))
                }
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveRequest(on: connection, buffer: Data())
    }

    private func receiveRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let range = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = buffer.subdata(in: 0..<range.lowerBound)
                self.handleRequest(headerData, on: connection)
                return
            }
            if error != nil || isComplete || buffer.count > 32 * 1024 {
                connection.cancel()
                return
            }
            self.receiveRequest(on: connection, buffer: buffer)
        }
    }

    private func handleRequest(_ headerData: Data, on connection: NWConnection) {
        guard let text = String(data: headerData, encoding: .utf8) else {
            respondError(connection, status: "400 Bad Request")
            return
        }
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            respondError(connection, status: "400 Bad Request")
            return
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            respondError(connection, status: "400 Bad Request")
            return
        }
        let method = parts[0].uppercased()
        let target = String(parts[1])
        guard method == "GET" || method == "HEAD" else {
            respondError(connection, status: "405 Method Not Allowed")
            return
        }
        let path = URLComponents(string: target)?.path ?? target.components(separatedBy: "?").first ?? target
        guard path == "/\(token)" || path.hasPrefix("/\(token)/") else {
            respondError(connection, status: "404 Not Found")
            return
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }

        let range: (start: UInt64, end: UInt64)?
        if let requested = headers["range"] {
            guard let parsed = Self.parseRange(requested, size: fileSize) else {
                var response = "HTTP/1.1 416 Range Not Satisfiable\r\n"
                response += "Content-Range: bytes */\(fileSize)\r\n"
                response += "Content-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(response.utf8), contentContext: .finalMessage, isComplete: true,
                                completion: .contentProcessed { _ in connection.cancel() })
                return
            }
            range = parsed
        } else {
            range = (0, fileSize - 1)
        }
        guard let range else { return }
        let length = range.end - range.start + 1
        let partial = headers["range"] != nil

        var response = "HTTP/1.1 \(partial ? "206 Partial Content" : "200 OK")\r\n"
        response += "Content-Type: application/octet-stream\r\n"
        response += "Content-Length: \(length)\r\n"
        response += "Accept-Ranges: bytes\r\n"
        response += "Content-Disposition: attachment; filename=\"download.ipa\"; filename*=UTF-8''\(Self.headerEncoded(filename))\r\n"
        response += "Cache-Control: no-store\r\n"
        response += "Connection: close\r\n"
        if partial {
            response += "Content-Range: bytes \(range.start)-\(range.end)/\(fileSize)\r\n"
        }
        response += "\r\n"

        guard let headerData = response.data(using: .utf8) else {
            connection.cancel()
            return
        }
        if method == "HEAD" {
            connection.send(content: headerData, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        guard let handle = try? FileHandle(forReadingFrom: fileURL),
              (try? handle.seek(toOffset: range.start)) != nil else {
            respondError(connection, status: "500 Internal Server Error")
            return
        }
        connection.send(content: headerData, contentContext: .defaultMessage, isComplete: false,
                        completion: .contentProcessed { [weak self] error in
            guard error == nil, let self else {
                try? handle.close()
                connection.cancel()
                return
            }
            self.sendBody(connection: connection, handle: handle, remaining: length)
        })
    }

    private func sendBody(connection: NWConnection, handle: FileHandle, remaining: UInt64) {
        guard remaining > 0 else {
            try? handle.close()
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        let chunkLength = Int(min(remaining, 2 * 1024 * 1024))
        guard let data = try? handle.read(upToCount: chunkLength), !data.isEmpty else {
            try? handle.close()
            connection.cancel()
            return
        }
        connection.send(content: data, contentContext: .defaultMessage, isComplete: false,
                        completion: .contentProcessed { [weak self] error in
            guard error == nil, let self else {
                try? handle.close()
                connection.cancel()
                return
            }
            self.sendBody(connection: connection, handle: handle, remaining: remaining - UInt64(data.count))
        })
    }

    private func respondError(_ connection: NWConnection, status: String) {
        let response = "HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(response.utf8), contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { _ in connection.cancel() })
    }

    private static func parseRange(_ header: String, size: UInt64) -> (start: UInt64, end: UInt64)? {
        guard size > 0, header.lowercased().hasPrefix("bytes=") else { return nil }
        let spec = header.dropFirst(6).trimmingCharacters(in: .whitespaces)
        guard !spec.contains(","), let dash = spec.firstIndex(of: "-") else { return nil }
        let startText = spec[..<dash].trimmingCharacters(in: .whitespaces)
        let endText = spec[spec.index(after: dash)...].trimmingCharacters(in: .whitespaces)
        if startText.isEmpty {
            guard let suffix = UInt64(endText), suffix > 0 else { return nil }
            let start = size > suffix ? size - suffix : 0
            return (start, size - 1)
        }
        guard let start = UInt64(startText), start < size else { return nil }
        let end: UInt64
        if endText.isEmpty {
            end = size - 1
        } else {
            guard let requestedEnd = UInt64(endText), requestedEnd >= start else { return nil }
            end = min(requestedEnd, size - 1)
        }
        return (start, end)
    }

    private static func headerEncoded(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: lcsignURLSafeASCII) ?? "download.ipa"
    }

    private static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        let text = "\(host)"
        return text == "127.0.0.1" || text == "::1" || text == "::ffff:127.0.0.1"
    }
}
