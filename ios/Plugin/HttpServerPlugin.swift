import Foundation
import Capacitor
import GCDWebServer
import UIKit
import Darwin

@objc(HttpServerPlugin)
public class HttpServerPlugin: CAPPlugin {

    private let stateLock = NSLock()
    private var webServer: GCDWebServer?
    private var currentPort: Int = 0
    private var maxBodyBytes: Int = HttpServerPlugin.defaultMaxBodyBytes
    private var fileBodyThresholdBytes: Int = HttpServerPlugin.defaultFileBodyThreshold
    private var isStarting: Bool = false
    private var isStopping: Bool = false
    private let requestBridge = HttpRequestBridge()
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var pendingBackgroundWork: DispatchWorkItem?

    private static let requestTimeout: TimeInterval = 60
    private static let backgroundGraceSeconds: TimeInterval = 25
    private static let defaultMaxBodyBytes: Int = 50 * 1024 * 1024
    private static let defaultFileBodyThreshold: Int = 1 * 1024 * 1024

    // MARK: - Lifecycle

    @objc public override func load() {
        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(appWillResignActive),
            name: UIApplication.willResignActiveNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(appDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(appWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        pendingBackgroundWork?.cancel()
    }

    // MARK: - Plugin methods

    @objc func start(_ call: CAPPluginCall) {
        stateLock.lock()
        if webServer != nil {
            let port = currentPort
            stateLock.unlock()
            let ip = primaryLanIPv4()
            let addresses = collectAddresses()
            if ip.isEmpty && addresses.isEmpty {
                emitNoReachableInterfaceWarning()
            }
            call.resolve(buildStartResult(port: port, localIp: ip, addresses: addresses))
            return
        }
        if isStarting {
            stateLock.unlock()
            call.reject("A concurrent start() call is already in progress")
            return
        }
        isStarting = true
        stateLock.unlock()

        defer {
            stateLock.lock()
            isStarting = false
            stateLock.unlock()
        }

        let requestedPort = call.getInt("port") ?? 0

        // Reset to defaults first so a start() call without options after a
        // previous start({ maxBodyBytes: N }) does not inherit the old value.
        self.maxBodyBytes = HttpServerPlugin.defaultMaxBodyBytes
        self.fileBodyThresholdBytes = HttpServerPlugin.defaultFileBodyThreshold
        if let v = call.getInt("maxBodyBytes"), v > 0 {
            self.maxBodyBytes = v
        } else if let v = call.getDouble("maxBodyBytes"), v > 0 {
            self.maxBodyBytes = Int(v)
        }
        if let v = call.getInt("fileBodyThresholdBytes"), v > 0 {
            self.fileBodyThresholdBytes = v
        } else if let v = call.getDouble("fileBodyThresholdBytes"), v > 0 {
            self.fileBodyThresholdBytes = Int(v)
        }

        do {
            let port: UInt16
            if requestedPort > 0 {
                port = UInt16(requestedPort)
            } else {
                port = try pickFreePort()
            }

            let server = GCDWebServer()
            installHandler(on: server)

            // GCDWebServer reads these options as NSNumber via objectForKey, so
            // wrap the primitives explicitly rather than relying on ObjC bridging.
            // It already opens both AF_INET and AF_INET6 listening sockets when
            // BindToLocalhost is false (dual-stack).
            let options: [String: Any] = [
                GCDWebServerOption_Port: NSNumber(value: port),
                GCDWebServerOption_BindToLocalhost: NSNumber(value: false),
                GCDWebServerOption_AutomaticallySuspendInBackground: NSNumber(value: false)
            ]
            try server.start(options: options)

            stateLock.lock()
            self.webServer = server
            self.currentPort = Int(port)
            self.isStopping = false
            stateLock.unlock()

            let ip = primaryLanIPv4()
            let addresses = collectAddresses()
            if ip.isEmpty && addresses.isEmpty {
                emitNoReachableInterfaceWarning()
            }
            call.resolve(buildStartResult(port: Int(port), localIp: ip, addresses: addresses))
        } catch {
            call.reject("Failed to start server: \(error.localizedDescription)", nil, error)
        }
    }

    @objc func stop(_ call: CAPPluginCall) {
        stateLock.lock()
        let server = webServer
        webServer = nil
        currentPort = 0
        isStopping = true
        let bgWork = pendingBackgroundWork
        pendingBackgroundWork = nil
        stateLock.unlock()

        bgWork?.cancel()

        // Drain pending requests first so any worker blocked on the bridge
        // is unblocked and GCDWebServer has nothing left in flight when we
        // actually tear down the server.
        if let draining = GCDWebServerDataResponse(text: "Server stopping") {
            draining.statusCode = 503
            requestBridge.drainAll(with: draining)
        }

        // Do NOT call server?.removeAllHandlers() on a running server:
        // GCDWebServer asserts `_options == nil` inside that method
        // (GWS_DCHECK in GCDWebServer.m), and in Debug builds GWS_DCHECK
        // is `abort()`. That would crash the host app deterministically
        // on every stop(). We don't need it anyway — we drop our only
        // reference to the GCDWebServer instance below and ARC releases
        // it, taking the handlers with it.
        //
        // GCDWebServer.stop() itself waits on an internal semaphore and can
        // block while in-flight requests unwind, so run the teardown on a
        // background queue and only resolve the JS promise once the socket
        // is actually closed; that way a start() issued right after
        // stopServer() cannot race the old socket.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            server?.stop()
            self?.cleanupTempDir()
            self?.endBackgroundTask()
            call.resolve()
        }
    }

    @objc func respond(_ call: CAPPluginCall) {
        guard let requestId = call.getString("requestId"), !requestId.isEmpty else {
            call.reject("requestId is required")
            return
        }
        let status = call.getInt("status") ?? 200
        let headersDict: [String: String] = {
            guard let raw = call.getObject("headers") else { return [:] }
            var result: [String: String] = [:]
            for (k, v) in raw {
                if let s = v as? String {
                    result[k] = s
                } else if let n = v as? NSNumber {
                    result[k] = n.stringValue
                }
            }
            return result
        }()
        let bodyText = call.getString("bodyText")
        let bodyBase64 = call.getString("bodyBase64")
        let bodyFilePath = call.getString("bodyFilePath")

        let contentType = headersDict.first { $0.key.lowercased() == "content-type" }?.value
            ?? "application/octet-stream"

        let response: GCDWebServerResponse
        if let path = bodyFilePath {
            if !FileManager.default.fileExists(atPath: path) {
                if let err = GCDWebServerDataResponse(text: "Response file not found: \(path)") {
                    err.statusCode = 500
                    requestBridge.complete(requestId, with: err)
                }
                call.resolve()
                return
            }
            guard let fileResp = GCDWebServerFileResponse(file: path) else {
                if let err = GCDWebServerDataResponse(text: "Failed to open response file") {
                    err.statusCode = 500
                    requestBridge.complete(requestId, with: err)
                }
                call.resolve()
                return
            }
            fileResp.contentType = contentType
            response = fileResp
        } else if let text = bodyText {
            guard let data = text.data(using: .utf8) else {
                call.reject("Unable to encode bodyText as UTF-8")
                return
            }
            response = GCDWebServerDataResponse(data: data, contentType: contentType)
        } else if let b64 = bodyBase64 {
            guard let data = Data(base64Encoded: b64) else {
                call.reject("Invalid base64 in bodyBase64")
                return
            }
            response = GCDWebServerDataResponse(data: data, contentType: contentType)
        } else {
            response = GCDWebServerResponse()
        }

        response.statusCode = status
        for (k, v) in headersDict {
            let lower = k.lowercased()
            if lower == "content-type" || lower == "content-length" || lower == "transfer-encoding" {
                continue
            }
            response.setValue(v, forAdditionalHeader: k)
        }

        requestBridge.complete(requestId, with: response)
        call.resolve()
    }

    // MARK: - Server handler

    private func installHandler(on server: GCDWebServer) {
        let matchBlock: GCDWebServerMatchBlock = { [weak self] method, url, headers, path, query in
            guard let self = self else { return nil }
            // HTTP header names are case-insensitive (RFC 7230); HTTP/2 clients
            // send them lower-cased. The match block runs before the request
            // object is built, so we cannot use request.contentLength here.
            let rawCl = headers.first { $0.key.caseInsensitiveCompare("Content-Length") == .orderedSame }?.value
            let cl = Int(rawCl ?? "0") ?? 0
            if cl > self.fileBodyThresholdBytes {
                return GCDWebServerFileRequest(
                    method: method,
                    url: url,
                    headers: headers,
                    path: path,
                    query: query
                )
            } else {
                return GCDWebServerDataRequest(
                    method: method,
                    url: url,
                    headers: headers,
                    path: path,
                    query: query
                )
            }
        }

        let asyncBlock: GCDWebServerAsyncProcessBlock = { [weak self] request, completion in
            guard let self = self else {
                if let resp = GCDWebServerDataResponse(text: "Server gone") {
                    resp.statusCode = 503
                    completion(resp)
                } else {
                    completion(nil)
                }
                return
            }
            self.handle(request: request, completion: completion)
        }

        server.addHandler(match: matchBlock, asyncProcessBlock: asyncBlock)
    }

    private func handle(request: GCDWebServerRequest, completion: @escaping (GCDWebServerResponse?) -> Void) {
        // Short-circuit if stop() ran between accept and handler dispatch.
        stateLock.lock()
        let stopping = isStopping
        stateLock.unlock()
        if stopping {
            if let resp = GCDWebServerDataResponse(text: "Server stopping") {
                resp.statusCode = 503
                completion(resp)
            } else {
                completion(nil)
            }
            return
        }

        // Enforce the max body size declared at start(). GCDWebServer already
        // streams large uploads to disk for GCDWebServerFileRequest, so this
        // guard mainly rejects oversized payloads early.
        //
        // GCDWebServerRequest.contentLength is NSUInteger and is imported in
        // Swift as UInt. GCDWebServer sets it to NSUIntegerMax (= UInt.max)
        // when the request has no Content-Length header (e.g. every GET), so
        // we must NOT convert to Int here — Int(UInt.max) traps with
        // "Not enough bits to represent the passed value". Compare in UInt
        // and treat the sentinel as a zero-length body.
        let rawContentLength = request.contentLength
        let declaredBodyLength: UInt = rawContentLength == UInt.max ? 0 : rawContentLength
        let limit = self.maxBodyBytes >= 0 ? UInt(self.maxBodyBytes) : 0
        if declaredBodyLength > limit {
            if let r = GCDWebServerDataResponse(text: "Payload exceeds maxBodyBytes") {
                r.statusCode = 413
                completion(r)
            } else {
                completion(nil)
            }
            return
        }

        let requestId = UUID().uuidString
        let headers = lowerCasedHeaders(request.headers)
        let contentType = headers["content-type"] ?? ""
        var tempFile: URL?
        var bodyText: String?
        var bodyBase64: String?
        var bodyFilePath: String?

        if let fileRequest = request as? GCDWebServerFileRequest {
            let src = URL(fileURLWithPath: fileRequest.temporaryPath)
            let dst = self.tempDir().appendingPathComponent("req-\(requestId)")
            do {
                try? FileManager.default.removeItem(at: dst)
                try FileManager.default.moveItem(at: src, to: dst)
                tempFile = dst
                bodyFilePath = dst.path
            } catch {
                // GCDWebServer will eventually clean up src; use it as-is.
                tempFile = src
                bodyFilePath = src.path
            }
        } else if let dataRequest = request as? GCDWebServerDataRequest, dataRequest.data.count > 0 {
            let data = dataRequest.data
            if self.isTextLike(contentType) {
                if let str = String(data: data, encoding: .utf8) {
                    bodyText = str
                } else {
                    bodyBase64 = data.base64EncodedString()
                }
            } else {
                bodyBase64 = data.base64EncodedString()
            }
        }

        var event: [String: Any] = [
            "requestId": requestId,
            "method": request.method.uppercased(),
            "path": request.path,
            "query": request.query ?? [:],
            "headers": headers
        ]
        if let v = bodyText { event["bodyText"] = v }
        if let v = bodyBase64 { event["bodyBase64"] = v }
        if let v = bodyFilePath { event["bodyFilePath"] = v }

        let capturedTempFile = tempFile
        let timeoutWork = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            guard self.requestBridge.consume(requestId) != nil else { return }
            if let f = capturedTempFile { try? FileManager.default.removeItem(at: f) }
            if let r = GCDWebServerDataResponse(text: "JS handler did not respond in time") {
                r.statusCode = 504
                completion(r)
            } else {
                completion(nil)
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + HttpServerPlugin.requestTimeout,
            execute: timeoutWork
        )

        requestBridge.register(
            requestId,
            entry: HttpRequestBridge.Pending(
                completion: { response in completion(response) },
                tempFile: tempFile,
                timeoutWork: timeoutWork
            )
        )

        // Re-check after register: if stop() ran between the pre-check and
        // here, the drainAll snapshot would have missed us and we'd hang 60s.
        stateLock.lock()
        let stoppingNow = isStopping
        stateLock.unlock()
        if stoppingNow {
            if let entry = requestBridge.consume(requestId) {
                entry.timeoutWork.cancel()
                if let f = entry.tempFile { try? FileManager.default.removeItem(at: f) }
                if let r = GCDWebServerDataResponse(text: "Server stopping") {
                    r.statusCode = 503
                    completion(r)
                } else {
                    completion(nil)
                }
            }
            return
        }

        self.notifyListeners("request", data: event)
    }

    // MARK: - Lifecycle observers

    @objc private func appWillResignActive() {
        // Ask the system for a short background execution window so we can
        // honour in-flight requests before iOS suspends the process. Best
        // effort only; iOS does not permit long-running HTTP servers in
        // background. Consumers should treat background as "server is dead"
        // and restart on foreground.
        beginBackgroundTask()
    }

    @objc private func appDidEnterBackground() {
        stateLock.lock()
        let stalePending = pendingBackgroundWork
        pendingBackgroundWork = nil
        let hasServer = webServer != nil
        stateLock.unlock()

        stalePending?.cancel()
        guard hasServer else { return }

        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock()
            let stillRunning = self.webServer != nil
            let stillScheduled = self.pendingBackgroundWork != nil
            self.stateLock.unlock()
            guard stillRunning, stillScheduled else { return }
            self.notifyListeners(
                "server-error",
                data: [
                    "message": "App moved to background; iOS is suspending the HTTP server.",
                    "fatal": true
                ]
            )
            self.endBackgroundTask()
        }

        stateLock.lock()
        pendingBackgroundWork = work
        stateLock.unlock()

        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + HttpServerPlugin.backgroundGraceSeconds,
            execute: work
        )
    }

    @objc private func appWillEnterForeground() {
        stateLock.lock()
        let work = pendingBackgroundWork
        pendingBackgroundWork = nil
        stateLock.unlock()
        work?.cancel()
        endBackgroundTask()
    }

    private func beginBackgroundTask() {
        if backgroundTask != .invalid { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "CapacitorHttpServer") { [weak self] in
            self?.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    // MARK: - Helpers

    private func tempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("httpserver", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private func cleanupTempDir() {
        let dir = tempDir()
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return
        }
        for file in files {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func isTextLike(_ contentType: String) -> Bool {
        let ct = contentType.lowercased()
        return ct.hasPrefix("text/") ||
            ct.hasPrefix("application/json") ||
            ct.hasPrefix("application/x-www-form-urlencoded") ||
            ct.hasPrefix("application/xml") ||
            ct.hasPrefix("application/javascript")
    }

    private func lowerCasedHeaders(_ headers: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for (k, v) in headers {
            result[k.lowercased()] = v
        }
        return result
    }

    private func pickFreePort() throws -> UInt16 {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        if s < 0 {
            throw NSError(domain: "HttpServer", code: 1, userInfo: [NSLocalizedDescriptionKey: "socket() failed"])
        }
        defer { close(s) }

        var yes: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = in_addr_t(0) // INADDR_ANY

        let bindResult = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(s, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if bindResult != 0 {
            throw NSError(domain: "HttpServer", code: 2, userInfo: [NSLocalizedDescriptionKey: "bind() failed"])
        }

        var resultAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &resultAddr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(s, sa, &len)
            }
        }
        if nameResult != 0 {
            throw NSError(domain: "HttpServer", code: 3, userInfo: [NSLocalizedDescriptionKey: "getsockname() failed"])
        }
        return UInt16(bigEndian: resultAddr.sin_port)
    }

    private func buildStartResult(port: Int, localIp: String, addresses: [String]) -> [String: Any] {
        [
            "port": port,
            "url": buildStartUrl(ip: localIp, port: port),
            "localIp": localIp,
            "addresses": addresses,
            "urls": addresses.map { buildStartUrl(ip: $0, port: port) }
        ]
    }

    private func buildStartUrl(ip: String, port: Int) -> String {
        if ip.isEmpty { return "" }
        let host = ip.contains(":") ? "[\(ip)]" : ip
        return "http://\(host):\(port)"
    }

    private func emitNoReachableInterfaceWarning() {
        notifyListeners(
            "server-error",
            data: [
                "message": "No reachable interface (no LAN IPv4 and no routable IPv6). " +
                    "Server is listening but cannot be reached from another device.",
                "fatal": false
            ]
        )
    }

    private struct ScoredAddress {
        let score: Int
        let host: String
        let isIpv4: Bool
    }

    /** Historical primary LAN IPv4 for `localIp` / `url`. */
    private func primaryLanIPv4() -> String {
        collectScoredAddresses()
            .filter { $0.isIpv4 }
            .max(by: { $0.score < $1.score })?
            .host ?? ""
    }

    /** Deduplicated hosts sorted by score (highest first). */
    private func collectAddresses() -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for candidate in collectScoredAddresses().sorted(by: { $0.score > $1.score }) {
            if seen.insert(candidate.host).inserted {
                result.append(candidate.host)
            }
        }
        return result
    }

    private func collectScoredAddresses() -> [ScoredAddress] {
        var candidates: [ScoredAddress] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            defer { ptr = cur.pointee.ifa_next }
            let iface = cur.pointee
            guard let ifaAddr = iface.ifa_addr else { continue }
            let flags = Int32(bitPattern: iface.ifa_flags)
            let family = ifaAddr.pointee.sa_family
            let isUp = (flags & IFF_UP) != 0
            let isRunning = (flags & IFF_RUNNING) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            guard isUp, isRunning, !isLoopback else { continue }

            let name = String(cString: iface.ifa_name)
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let res = getnameinfo(
                ifaAddr,
                socklen_t(ifaAddr.pointee.sa_len),
                &hostname,
                socklen_t(hostname.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard res == 0 else { continue }
            guard let host = normalizeHost(String(cString: hostname)) else { continue }

            if family == UInt8(AF_INET) {
                if host.hasPrefix("169.254.") { continue }
                let score = scoreIpv4(name: name, ipv4: host)
                if score > 0 {
                    candidates.append(ScoredAddress(score: score, host: host, isIpv4: true))
                }
            } else if family == UInt8(AF_INET6) {
                // Skip link-local (fe80::/10) and loopback; keep global + ULA.
                let lower = host.lowercased()
                if lower.hasPrefix("fe80") || lower == "::1" { continue }
                if isIpv4MappedIpv6(host) { continue }
                let ula = isUla(host)
                // Deprecated site-local fec0::/10 — skip unless ULA (fc00::/7).
                if lower.hasPrefix("fec") && !ula { continue }
                let score = scoreIpv6(name: name, ula: ula)
                if score > 0 {
                    candidates.append(ScoredAddress(score: score, host: host, isIpv4: false))
                }
            }
        }
        return candidates
    }

    /** Strip zone id (`fe80::1%en0` → `fe80::1`). */
    private func normalizeHost(_ raw: String) -> String? {
        let host = raw.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
            .first
            .map(String.init) ?? raw
        return host.isEmpty ? nil : host
    }

    private func isIpv4MappedIpv6(_ host: String) -> Bool {
        let lower = host.lowercased()
        return lower.hasPrefix("::ffff:") || lower.hasPrefix("0:0:0:0:0:ffff:")
    }

    /// ULA fc00::/7 — first byte is 0xfc or 0xfd.
    private func isUla(_ host: String) -> Bool {
        let lower = host.lowercased()
        // Compact form: fc… / fd…
        if lower.hasPrefix("fc") || lower.hasPrefix("fd") { return true }
        // Expanded leading zeros are uncommon from getnameinfo, but handle them.
        if lower.hasPrefix("00fc") || lower.hasPrefix("00fd") { return true }
        return false
    }

    private func isCellularInterface(_ name: String) -> Bool {
        ["pdp_ip", "rmnet", "ccmni", "wwan", "utun", "ipsec"].contains { name.hasPrefix($0) }
    }

    private func isWifiInterface(_ name: String) -> Bool {
        name == "en0" || name == "en1"
    }

    private func isEthernetInterface(_ name: String) -> Bool {
        name.hasPrefix("en") && !isWifiInterface(name)
    }

    private func isHotspotInterface(_ name: String) -> Bool {
        name.hasPrefix("bridge")
    }

    private func scoreIpv4(name: String, ipv4: String) -> Int {
        if isCellularInterface(name) { return 0 }
        if name.hasPrefix("awdl") || name.hasPrefix("llw") { return 0 }
        if isWifiInterface(name) { return 200 }
        if isEthernetInterface(name) { return 190 }
        if isHotspotInterface(name) { return 180 }
        if isRfc1918(ipv4) { return 150 }
        return 110
    }

    private func scoreIpv6(name: String, ula: Bool) -> Int {
        if name.hasPrefix("awdl") || name.hasPrefix("llw") { return 0 }
        if isWifiInterface(name) { return ula ? 70 : 100 }
        if isEthernetInterface(name) { return ula ? 65 : 90 }
        if isHotspotInterface(name) { return ula ? 60 : 80 }
        if isCellularInterface(name) { return ula ? 0 : 50 }
        return ula ? 30 : 40
    }

    private func isRfc1918(_ ipv4: String) -> Bool {
        let parts = ipv4.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        let (a, b) = (parts[0], parts[1])
        return a == 10
            || (a == 172 && (16...31).contains(b))
            || (a == 192 && b == 168)
    }
}
