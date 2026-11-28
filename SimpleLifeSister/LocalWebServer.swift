import Foundation
import Network
import MachO
import os

final class LocalWebServer {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "nlch.game.imouto.webserver", qos: .userInitiated)
    private let streamQueue = DispatchQueue(label: "nlch.game.imouto.stream", qos: .userInitiated, attributes: .concurrent)
    private let streamSemaphore = DispatchSemaphore(value: 16)
    private let bundleWwwRoot: URL
    private let documentsRoot: URL
    private let saveRoot: URL
    private let overrideWwwRoot: URL
    private let announcementsRoot: URL
    private let snapshotRoot: URL

    private(set) var port: UInt16 = 43721

    init() {
        let fm = FileManager.default
        if let resWww = Bundle.main.resourceURL?.appendingPathComponent("www", isDirectory: true) {
            self.bundleWwwRoot = resWww
        } else {
            self.bundleWwwRoot = Bundle.main.bundleURL.appendingPathComponent("www", isDirectory: true)
        }

        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
        self.documentsRoot = docs
        self.saveRoot = docs.appendingPathComponent("sister_save", isDirectory: true)
        self.snapshotRoot = saveRoot.appendingPathComponent("snapshot", isDirectory: true)
        self.overrideWwwRoot = docs.appendingPathComponent("www_override", isDirectory: true)
        self.announcementsRoot = docs.appendingPathComponent("dataEx/announcements", isDirectory: true)

        try? fm.createDirectory(at: saveRoot, withIntermediateDirectories: true)
        try? fm.createDirectory(at: snapshotRoot, withIntermediateDirectories: true)
        try? fm.createDirectory(at: announcementsRoot, withIntermediateDirectories: true)
        seedInitialSavesIfNeeded()
    }

    private func seedInitialSavesIfNeeded() {
        let fm = FileManager.default
        let seedDir = bundleWwwRoot.appendingPathComponent("seed_save", isDirectory: true)
        guard let items = try? fm.contentsOfDirectory(at: seedDir, includingPropertiesForKeys: [.isRegularFileKey]) else {
            return
        }
        for srcUrl in items {
            if srcUrl.hasDirectoryPath { continue }
            let dstUrl = saveRoot.appendingPathComponent(srcUrl.lastPathComponent)
            if !fm.fileExists(atPath: dstUrl.path) {
                try? fm.copyItem(at: srcUrl, to: dstUrl)
            }
        }
    }

    var saveDirectoryURL: URL { saveRoot }

    func start(completion: @escaping (UInt16) -> Void) {
        startOnPort(43721) { [weak self] boundPort in
            if let boundPort = boundPort {
                self?.port = boundPort
                completion(boundPort)
            } else {
                self?.startOnPort(0) { fallbackPort in
                    let p = fallbackPort ?? 43721
                    self?.port = p
                    completion(p)
                }
            }
        }
    }

    private func startOnPort(_ preferredPort: UInt16, completion: @escaping (UInt16?) -> Void) {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        if preferredPort != 0, let nwPort = NWEndpoint.Port(rawValue: preferredPort) {
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)
        } else {
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        }

        guard let newListener = try? NWListener(using: params) else {
            completion(nil)
            return
        }

        var completed = false
        let finish: (UInt16?) -> Void = { p in
            guard !completed else { return }
            completed = true
            completion(p)
        }

        newListener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                finish(newListener.port?.rawValue)
            case .failed, .cancelled:
                finish(nil)
            default:
                break
            }
        }

        newListener.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }

        self.listener = newListener
        newListener.start(queue: queue)
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        readHttpRequest(connection, buffer: Data())
    }

    private func readHttpRequest(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if error != nil {
                connection.cancel()
                return
            }
            var acc = buffer
            if let data = data, !data.isEmpty {
                acc.append(data)
            }

            if let headerEnd = acc.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = acc.subdata(in: 0..<headerEnd.lowerBound)
                let bodyStart = headerEnd.upperBound
                guard let headerText = String(data: headerData, encoding: .utf8) ?? String(data: headerData, encoding: .isoLatin1) else {
                    self.sendSimple(connection, status: 400, text: "Bad Request")
                    return
                }

                let lines = headerText.components(separatedBy: "\r\n")
                guard let requestLine = lines.first else {
                    self.sendSimple(connection, status: 400, text: "Bad Request")
                    return
                }
                let parts = requestLine.split(separator: " ", maxSplits: 2)
                guard parts.count >= 2 else {
                    self.sendSimple(connection, status: 400, text: "Bad Request")
                    return
                }

                let method = String(parts[0]).uppercased()
                let rawTarget = String(parts[1])
                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    if let colon = line.firstIndex(of: ":") {
                        let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                        headers[k] = v
                    }
                }

                let contentLength = Int(headers["content-length"] ?? "0") ?? 0
                let currentBodyCount = acc.count - bodyStart
                if currentBodyCount < contentLength && !isComplete {
                    self.readHttpRequest(connection, buffer: acc)
                    return
                }

                let bodyEnd = min(acc.count, bodyStart + contentLength)
                let body = acc.subdata(in: bodyStart..<bodyEnd)
                self.dispatchRequest(connection, method: method, rawTarget: rawTarget, headers: headers, body: body)
                return
            }

            if isComplete {
                connection.cancel()
            } else {
                self.readHttpRequest(connection, buffer: acc)
            }
        }
    }

    private func dispatchRequest(
        _ connection: NWConnection,
        method: String,
        rawTarget: String,
        headers: [String: String],
        body: Data
    ) {
        if method == "OPTIONS" {
            sendResponse(connection, status: 204, headers: corsHeaders(), body: Data())
            return
        }

        let comps = URLComponents(string: "http://127.0.0.1" + rawTarget)
        let path = comps?.path ?? "/"
        var query: [String: String] = [:]
        for item in comps?.queryItems ?? [] {
            query[item.name] = item.value ?? ""
        }

        if path.hasPrefix("/___ios_api/") {
            handleApi(connection, method: method, path: path, query: query, headers: headers, body: body)
            return
        }

        if method != "GET" && method != "HEAD" {
            sendSimple(connection, status: 405, text: "Method Not Allowed")
            return
        }

        serveStaticFile(connection, method: method, rawPath: path, requestHeaders: headers)
    }

    private func handleApi(
        _ connection: NWConnection,
        method: String,
        path: String,
        query: [String: String],
        headers: [String: String],
        body: Data
    ) {
        switch path {
        case "/___ios_api/ping":
            sendSimple(connection, status: 200, text: "ok")

        case "/___ios_api/save":
            guard let name = sanitizeSaveFilename(query["name"]) else {
                sendSimple(connection, status: 400, text: "Invalid name")
                return
            }
            let target = saveRoot.appendingPathComponent(name)
            do {
                try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)
                try body.write(to: target, options: .atomic)
                sendSimple(connection, status: 200, text: "ok")
            } catch {
                sendSimple(connection, status: 500, text: error.localizedDescription)
            }

        case "/___ios_api/load":
            guard let name = sanitizeSaveFilename(query["name"]) else {
                sendSimple(connection, status: 400, text: "Invalid name")
                return
            }
            let target = saveRoot.appendingPathComponent(name)
            if let data = try? Data(contentsOf: target) {
                sendResponse(connection, status: 200, headers: baseHeaders(contentType: "text/plain; charset=utf-8", length: data.count), body: data)
            } else {
                sendSimple(connection, status: 404, text: "Not Found")
            }

        case "/___ios_api/exists":
            guard let name = sanitizeSaveFilename(query["name"]) else {
                sendSimple(connection, status: 200, text: "false")
                return
            }
            let target = saveRoot.appendingPathComponent(name)
            let exists = FileManager.default.fileExists(atPath: target.path)
            sendSimple(connection, status: 200, text: exists ? "true" : "false")

        case "/___ios_api/remove":
            guard let name = sanitizeSaveFilename(query["name"]) else {
                sendSimple(connection, status: 200, text: "ok")
                return
            }
            let target = saveRoot.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: target)
            sendSimple(connection, status: 200, text: "ok")

        case "/___ios_api/list":
            let files = (try? FileManager.default.contentsOfDirectory(atPath: saveRoot.path)) ?? []
            let jsonData = (try? JSONSerialization.data(withJSONObject: files)) ?? Data("[]".utf8)
            sendResponse(connection, status: 200, headers: baseHeaders(contentType: "application/json; charset=utf-8", length: jsonData.count), body: jsonData)

        case "/___ios_api/check_storage":
            let source = query["source"] ?? "asset"
            let rel = query["path"] ?? ""
            let result = checkStorage(source: source, relPath: rel)
            sendSimple(connection, status: 200, text: result)

        case "/___ios_api/snapshot":
            let baseName = sanitizeSaveFilename(query["name"]) ?? "Snapshot"
            let ext = (query["ext"] == "jpg") ? "jpg" : "png"
            let result = writeUniqueSnapshot(baseName: baseName, ext: ext, data: body)
            sendJson(connection, status: 200, obj: result)

        case "/___ios_api/announcements/list":
            let items = readAnnouncementFiles()
            let jsonData = (try? JSONSerialization.data(withJSONObject: items)) ?? Data("[]".utf8)
            sendResponse(connection, status: 200, headers: baseHeaders(contentType: "application/json; charset=utf-8", length: jsonData.count), body: jsonData)

        case "/___ios_api/announcements/write":
            guard let name = sanitizeAnnouncementName(query["name"]) else {
                sendSimple(connection, status: 400, text: "Invalid announcement name")
                return
            }
            let target = announcementsRoot.appendingPathComponent(name)
            do {
                try FileManager.default.createDirectory(at: announcementsRoot, withIntermediateDirectories: true)
                try body.write(to: target, options: .atomic)
                sendSimple(connection, status: 200, text: "ok")
            } catch {
                sendSimple(connection, status: 500, text: error.localizedDescription)
            }

        case "/___ios_api/memory":
            sendJson(connection, status: 200, obj: currentMemoryMetrics())

        case "/___ios_api/trace":
            if let text = String(data: body, encoding: .utf8), !text.isEmpty {
                appendTrace("[JS] \(text)")
            }
            sendSimple(connection, status: 200, text: "ok")

        case "/___ios_api/open_url":
            if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let urlStr = obj["url"] as? String {
                NotificationCenter.default.post(name: .simpleLifeOpenExternalUrl, object: urlStr)
            }
            sendSimple(connection, status: 200, text: "ok")

        case "/___ios_api/open_saves":
            NotificationCenter.default.post(name: .simpleLifeOpenSaveFolder, object: saveRoot)
            sendSimple(connection, status: 200, text: "ok")

        case "/___ios_api/http":
            handleProxyHttp(connection, body: body)

        default:
            sendSimple(connection, status: 404, text: "Unknown API")
        }
    }

    private func handleProxyHttp(_ connection: NWConnection, body: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let urlStr = obj["url"] as? String,
              let url = URL(string: urlStr),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host?.lowercased(),
              host != "127.0.0.1" && host != "localhost" else {
            sendJson(connection, status: 400, obj: ["ok": false, "status": 0, "error": "Invalid URL"])
            return
        }

        var req = URLRequest(url: url)
        req.httpMethod = (obj["method"] as? String)?.uppercased() ?? "GET"
        let timeoutMs = (obj["timeoutMs"] as? Double) ?? 15000
        req.timeoutInterval = max(1.0, timeoutMs / 1000.0)

        if let hdrs = obj["headers"] as? [String: Any] {
            for (k, v) in hdrs {
                req.setValue(String(describing: v), forHTTPHeaderField: k)
            }
        }
        if let bodyBase64 = obj["bodyBase64"] as? String, let decoded = Data(base64Encoded: bodyBase64) {
            req.httpBody = decoded
        } else if let bodyText = obj["bodyText"] as? String {
            req.httpBody = Data(bodyText.utf8)
        }

        let task = URLSession.shared.dataTask(with: req) { [weak self] data, response, error in
            guard let self = self else { return }
            if let error = error {
                self.sendJson(connection, status: 200, obj: [
                    "ok": false,
                    "status": 0,
                    "error": error.localizedDescription
                ])
                return
            }
            let httpResp = response as? HTTPURLResponse
            let status = httpResp?.statusCode ?? 0
            var respHeaders: [String: String] = [:]
            if let allHeaders = httpResp?.allHeaderFields {
                for (k, v) in allHeaders {
                    respHeaders[String(describing: k)] = String(describing: v)
                }
            }
            let payloadBase64 = (data ?? Data()).base64EncodedString()
            self.sendJson(connection, status: 200, obj: [
                "ok": status >= 200 && status < 300,
                "status": status,
                "url": httpResp?.url?.absoluteString ?? urlStr,
                "headers": respHeaders,
                "dataBase64": payloadBase64
            ])
        }
        task.resume()
    }

    private func sanitizeSaveFilename(_ raw: String?) -> String? {
        guard let raw = raw, !raw.isEmpty else { return nil }
        let base = (raw as NSString).lastPathComponent
        if base.isEmpty || base == "." || base == ".." || base.contains("/") || base.contains("\\") {
            return nil
        }
        return base
    }

    private func sanitizeAnnouncementName(_ raw: String?) -> String? {
        guard let name = sanitizeSaveFilename(raw) else { return nil }
        return name.hasSuffix(".md") ? name : nil
    }

    private func checkStorage(source: String, relPath: String) -> String {
        let cleanRel = relPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if cleanRel.contains("..") { return "false" }
        let root = (source == "root") ? documentsRoot : bundleWwwRoot
        if let resolved = resolveSafeUrl(root: root, relPath: cleanRel) {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir) {
                if isDir.boolValue {
                    let entries = (try? FileManager.default.contentsOfDirectory(atPath: resolved.path)) ?? []
                    if let jsonData = try? JSONSerialization.data(withJSONObject: entries),
                       let s = String(data: jsonData, encoding: .utf8) {
                        return s
                    }
                    return "[]"
                }
                return "true"
            }
        }
        return "false"
    }

    private func writeUniqueSnapshot(baseName: String, ext: String, data: Data) -> [String: Any] {
        let fm = FileManager.default
        try? fm.createDirectory(at: snapshotRoot, withIntermediateDirectories: true)
        var cleanBase = baseName
        if cleanBase.lowercased().hasSuffix("." + ext) {
            cleanBase = String(cleanBase.dropLast(ext.count + 1))
        }
        var index = 1
        var fileName = "\(cleanBase).\(ext)"
        while fm.fileExists(atPath: snapshotRoot.appendingPathComponent(fileName).path) && index < 1000 {
            index += 1
            fileName = "\(cleanBase) \(index).\(ext)"
        }
        let target = snapshotRoot.appendingPathComponent(fileName)
        do {
            try data.write(to: target, options: .atomic)
            return ["ok": true, "path": "Documents/sister_save/snapshot/\(fileName)", "filePath": target.path]
        } catch {
            return ["ok": false, "error": error.localizedDescription]
        }
    }

    private func readAnnouncementFiles() -> [[String: String]] {
        let fm = FileManager.default
        var byName: [String: URL] = [:]
        let bundleAnn = bundleWwwRoot.appendingPathComponent("dataEx/announcements", isDirectory: true)
        if let bundled = try? fm.contentsOfDirectory(at: bundleAnn, includingPropertiesForKeys: nil) {
            for url in bundled where url.pathExtension.lowercased() == "md" {
                byName[url.lastPathComponent] = url
            }
        }
        if let local = try? fm.contentsOfDirectory(at: announcementsRoot, includingPropertiesForKeys: nil) {
            for url in local where url.pathExtension.lowercased() == "md" {
                byName[url.lastPathComponent] = url
            }
        }
        var result: [[String: String]] = []
        for (name, url) in byName.sorted(by: { $0.key < $1.key }) {
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                result.append(["name": name, "text": text, "baseUrl": "/dataEx/announcements/\(name)"])
            }
        }
        return result
    }

    private let traceQueue = DispatchQueue(label: "com.simplelifesister.trace")
    private lazy var traceFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    func traceMemorySummary() -> String {
        let m = currentMemoryMetrics()
        let used = (m["footprintMB"] as? Int) ?? -1
        let avail = (m["availableMB"] as? Int) ?? -1
        let ratio = (m["usedRatio"] as? Double) ?? -1
        return "fp=\(used)MB avail=\(avail)MB ratio=\(ratio)"
    }

    func appendTrace(_ message: String) {
        let timestamp = Date()
        traceQueue.async { [self, saveRoot] in
            let line = "[\(traceFormatter.string(from: timestamp))] \(message)\n"
            let fileURL = saveRoot.appendingPathComponent("crash_trace.log")
            guard let data = line.data(using: .utf8) else { return }
            let fm = FileManager.default
            try? fm.createDirectory(at: saveRoot, withIntermediateDirectories: true)
            if !fm.fileExists(atPath: fileURL.path) {
                try? data.write(to: fileURL, options: .atomic)
                return
            }
            if let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
               let size = attrs[.size] as? NSNumber,
               size.int64Value > 600_000,
               let existing = try? Data(contentsOf: fileURL) {
                let keepStart = max(0, existing.count - 300_000)
                var trimmed = existing.subdata(in: keepStart..<existing.count)
                if let nl = trimmed.firstIndex(of: 0x0A) {
                    trimmed = trimmed.subdata(in: trimmed.index(after: nl)..<trimmed.count)
                }
                trimmed.append(data)
                try? trimmed.write(to: fileURL, options: .atomic)
                return
            }
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            }
        }
    }

    private func currentMemoryMetrics() -> [String: Any] {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        let usedBytes = (kr == KERN_SUCCESS) ? UInt64(info.phys_footprint) : 0
        let totalBytes = ProcessInfo.processInfo.physicalMemory
        let availBytes: UInt64
        if #available(iOS 13.0, *) {
            availBytes = UInt64(os_proc_available_memory())
        } else {
            availBytes = totalBytes > usedBytes ? (totalBytes - usedBytes) : 0
        }
        let appImpact = Int(usedBytes / (1024 * 1024))
        let availMB = Int(availBytes / (1024 * 1024))
        let totalMB = Int(totalBytes / (1024 * 1024))
        return [
            "appImpact": appImpact,
            "avail": availMB,
            "total": totalMB,
            "lowMemory": availMB > 0 && availMB < 200
        ]
    }

    private func serveStaticFile(
        _ connection: NWConnection,
        method: String,
        rawPath: String,
        requestHeaders: [String: String]
    ) {
        var decoded = rawPath.removingPercentEncoding ?? rawPath
        if decoded.hasSuffix("/") { decoded += "index.html" }
        let relPath = decoded.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if relPath.contains("..") {
            sendSimple(connection, status: 403, text: "Forbidden")
            return
        }

        let fileUrl = resolveSafeUrl(root: overrideWwwRoot, relPath: relPath)
            ?? resolveSafeUrl(root: bundleWwwRoot, relPath: relPath)

        guard let targetUrl = fileUrl,
              let attrs = try? FileManager.default.attributesOfItem(atPath: targetUrl.path),
              let fileType = attrs[.type] as? FileAttributeType,
              fileType == .typeRegular,
              let sizeNum = attrs[.size] as? NSNumber else {
            sendSimple(connection, status: 404, text: "Not Found")
            return
        }

        let totalSize = sizeNum.uint64Value
        let mime = mimeType(for: targetUrl.pathExtension.lowercased())

        var statusCode = 200
        var start: UInt64 = 0
        var end: UInt64 = totalSize > 0 ? totalSize - 1 : 0

        if totalSize > 0, let rangeHeader = requestHeaders["range"],
           let parsed = parseRange(rangeHeader, totalSize: totalSize) {
            statusCode = 206
            start = parsed.start
            end = parsed.end
        }

        let contentLength: UInt64 = totalSize == 0 ? 0 : (end - start + 1)
        var headers = baseHeaders(contentType: mime, length: Int(contentLength))
        headers["Accept-Ranges"] = "bytes"
        headers["Cache-Control"] = "no-cache"
        if statusCode == 206 {
            headers["Content-Range"] = "bytes \(start)-\(end)/\(totalSize)"
        }

        let headStr = buildHead(status: statusCode, headers: headers)
        if method == "HEAD" || contentLength == 0 {
            connection.send(content: Data(headStr.utf8), completion: .contentProcessed { _ in
                connection.cancel()
            })
            return
        }

        streamQueue.async { [weak self] in
            guard let self = self else {
                connection.cancel()
                return
            }
            self.streamSemaphore.wait()
            guard let handle = try? FileHandle(forReadingFrom: targetUrl) else {
                self.streamSemaphore.signal()
                self.sendSimple(connection, status: 500, text: "Read Error")
                return
            }
            try? handle.seek(toOffset: start)

            connection.send(content: Data(headStr.utf8), completion: .contentProcessed { [weak self] err in
                if err != nil {
                    try? handle.close()
                    self?.streamSemaphore.signal()
                    connection.cancel()
                    return
                }
                self?.streamFileChunks(connection, handle: handle, remaining: contentLength)
            })
        }
    }

    private func streamFileChunks(_ connection: NWConnection, handle: FileHandle, remaining: UInt64) {
        if remaining == 0 {
            try? handle.close()
            streamSemaphore.signal()
            connection.cancel()
            return
        }
        let chunkSize = Int(min(remaining, 262144))
        let data = (try? handle.read(upToCount: chunkSize)) ?? Data()
        if data.isEmpty {
            try? handle.close()
            streamSemaphore.signal()
            connection.cancel()
            return
        }
        let nextRemaining = remaining - UInt64(data.count)
        connection.send(content: data, completion: .contentProcessed { [weak self] err in
            if err != nil {
                try? handle.close()
                self?.streamSemaphore.signal()
                connection.cancel()
                return
            }
            self?.streamFileChunks(connection, handle: handle, remaining: nextRemaining)
        })
    }

    private func resolveSafeUrl(root: URL, relPath: String) -> URL? {
        let fm = FileManager.default
        let stdRoot = root.standardizedFileURL.path
        for candidateRel in [relPath, relPath.precomposedStringWithCanonicalMapping, relPath.decomposedStringWithCanonicalMapping] {
            let candidate = root.appendingPathComponent(candidateRel).standardizedFileURL
            if (candidate.path == stdRoot || candidate.path.hasPrefix(stdRoot + "/")),
               fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    private func parseRange(_ header: String, totalSize: UInt64) -> (start: UInt64, end: UInt64)? {
        let lower = header.lowercased().trimmingCharacters(in: .whitespaces)
        guard lower.hasPrefix("bytes="), totalSize > 0 else { return nil }
        let spec = String(lower.dropFirst(6)).split(separator: ",").first.map(String.init) ?? ""
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 else { return nil }

        if parts[0].isEmpty {
            guard let suffix = UInt64(parts[1]), suffix > 0 else { return nil }
            let start = totalSize > suffix ? totalSize - suffix : 0
            return (start, totalSize - 1)
        }
        guard let start = UInt64(parts[0]), start < totalSize else { return nil }
        let end: UInt64
        if parts[1].isEmpty {
            end = totalSize - 1
        } else if let parsedEnd = UInt64(parts[1]) {
            end = min(parsedEnd, totalSize - 1)
        } else {
            return nil
        }
        guard start <= end else { return nil }
        return (start, end)
    }

    private func mimeType(for ext: String) -> String {
        switch ext {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "txt", "md", "yaml", "yml": return "text/plain; charset=utf-8"
        case "wasm": return "application/wasm"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "svg": return "image/svg+xml"
        case "ico": return "image/x-icon"
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "webm": return "video/webm"
        case "ogg": return "audio/ogg"
        case "m4a": return "audio/mp4"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        default: return "application/octet-stream"
        }
    }

    private func corsHeaders() -> [String: String] {
        [
            "Access-Control-Allow-Origin": "*",
            "Access-Control-Allow-Methods": "GET, HEAD, POST, OPTIONS",
            "Access-Control-Allow-Headers": "Content-Type, Range",
            "Connection": "close"
        ]
    }

    private func baseHeaders(contentType: String, length: Int) -> [String: String] {
        var h = corsHeaders()
        h["Content-Type"] = contentType
        h["Content-Length"] = "\(length)"
        return h
    }

    private func buildHead(status: Int, headers: [String: String]) -> String {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 204: reason = "No Content"
        case 206: reason = "Partial Content"
        case 400: reason = "Bad Request"
        case 403: reason = "Forbidden"
        case 404: reason = "Not Found"
        case 405: reason = "Method Not Allowed"
        default: reason = "Error"
        }
        var res = "HTTP/1.1 \(status) \(reason)\r\n"
        for (k, v) in headers {
            res += "\(k): \(v)\r\n"
        }
        res += "\r\n"
        return res
    }

    private func sendSimple(_ connection: NWConnection, status: Int, text: String) {
        let data = Data(text.utf8)
        sendResponse(connection, status: status, headers: baseHeaders(contentType: "text/plain; charset=utf-8", length: data.count), body: data)
    }

    private func sendJson(_ connection: NWConnection, status: Int, obj: Any) {
        let data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        sendResponse(connection, status: status, headers: baseHeaders(contentType: "application/json; charset=utf-8", length: data.count), body: data)
    }

    private func sendResponse(_ connection: NWConnection, status: Int, headers: [String: String], body: Data) {
        var packet = Data(buildHead(status: status, headers: headers).utf8)
        packet.append(body)
        connection.send(content: packet, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

extension Notification.Name {
    static let simpleLifeOpenExternalUrl = Notification.Name("SimpleLifeOpenExternalUrl")
    static let simpleLifeOpenSaveFolder = Notification.Name("SimpleLifeOpenSaveFolder")
}
