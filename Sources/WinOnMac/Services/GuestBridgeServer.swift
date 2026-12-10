import Foundation
import AppKit

/// A file moving between Mac and Windows. Outgoing: the guest agent downloads it from /file/<token>.
/// Incoming: Windows uploads it to /upload/<name> and it lands in the Mac's Downloads folder.
struct FileTransfer: Identifiable, Equatable {
    enum State: Equatable { case waiting, sending, done, failed(String) }
    let id: String
    var name: String
    let size: Int64
    var sent: Int64 = 0
    var state: State = .waiting
    var handedOutAt: Date?
    var incoming = false
    var savedURL: URL?
}

/// Files offered to the guest, readable from the socket threads without hopping to the main actor.
final class ServedFiles: @unchecked Sendable {
    static let shared = ServedFiles()
    private let lock = NSLock()
    private var files: [String: (url: URL, size: Int64)] = [:]
    
    func add(_ token: String, url: URL, size: Int64) { lock.lock(); files[token] = (url, size); lock.unlock() }
    func remove(_ token: String) { lock.lock(); files[token] = nil; lock.unlock() }
    func get(_ token: String) -> (url: URL, size: Int64)? { lock.lock(); defer { lock.unlock() }; return files[token] }
}

@MainActor
final class GuestBridgeServer: ObservableObject {
    static let port: UInt16 = 18991
    
    @Published var isAgentConnected: Bool = false
    @Published var lastGuestStatusMessage: String = ""
    @Published var transfers: [FileTransfer] = []
    
    /// What the Windows helper can do right now, so waiting files can say why they are waiting.
    enum HelperState: Equatable { case notConnected, needsUpdate, ready }
    @Published private(set) var helperState: HelperState = .notConnected
    
    /// Bumped whenever the agent script gains a command. Older agents ask for an update on their next poll;
    /// agents from before versioning (no `v=`) never receive files, because they would drop the command.
    nonisolated static let agentVersion = 5
    /// Handed to our QEMU process at launch; file drops from its window carry it back. Any other
    /// process on this Mac could post the same notification, so drops without it are ignored.
    nonisolated static let dropToken: String = {
        // Kept across launches: a Windows window started by an earlier run of the manager still
        // carries the old token, and its file drops must keep working after the manager restarts
        if let saved = UserDefaults.standard.string(forKey: "GuestDropToken") { return saved }
        let token = UUID().uuidString
        UserDefaults.standard.set(token, forKey: "GuestDropToken")
        return token
    }()
    /// Mirrors the per-VM "clipboard sharing" switch; when off nothing is read from or written to the Mac clipboard
    var clipboardSharingEnabled = true
    private var connectedAgentVersion = 0
    private var fileQueue: [String] = []
    
    private var serverFD: Int32 = -1
    private var pendingCommand: String = "NONE"
    private var pendingCommandQueuedAt: Date = .distantPast
    private var lastBootstrapCommand: String = "RUN_OPTIMIZER"
    private var lastPollTimestamp: Date = .distantPast
    
    // Bidirectional Clipboard Sync State
    private var clipboardTimer: Timer?
    private var lastPasteboardChangeCount: Int = NSPasteboard.general.changeCount
    private var latestMacClipboard: String = ""
    private var hasPendingMacClipboardForGuest: Bool = false
    
    weak var backend: QEMUBackendService?
    
    init(backend: QEMUBackendService) {
        self.backend = backend
        startHTTPListener()
        setupTitlebarNotificationListener()
        startClipboardSyncMonitor()
    }
    
    private func startClipboardSyncMonitor() {
        let server = self
        clipboardTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { _ in
            Task { @MainActor in
                server.checkMacPasteboardChanges()
                server.refreshHelperState()
            }
        }
    }
    
    private func checkMacPasteboardChanges() {
        // Skip pasteboard polling completely when no VM is actively running
        guard clipboardSharingEnabled, backend?.vmStatuses.values.contains(.running) == true else { return }
        let pb = NSPasteboard.general
        guard pb.changeCount != lastPasteboardChangeCount else { return }
        lastPasteboardChangeCount = pb.changeCount
        guard let str = pb.string(forType: .string), !str.isEmpty, str != latestMacClipboard else { return }
        guard str.utf8.count <= 65536 else { return }
        latestMacClipboard = str
        hasPendingMacClipboardForGuest = true
    }
    
    deinit {
        if serverFD >= 0 {
            close(serverFD)
        }
    }
    
    private func setupTitlebarNotificationListener() {
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.jjshim.WinOnMac.GuestAction"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let action = note.userInfo?["action"] as? String else { return }
            let paths = note.userInfo?["paths"] as? [String] ?? []
            let token = note.userInfo?["token"] as? String
            Task { @MainActor in
                if action == "SEND_FILES" {
                    guard token == Self.dropToken else { return }
                    // Dropped on the Windows window itself
                    self?.sendFilesToWindows(paths.map { URL(fileURLWithPath: $0) })
                } else {
                    self?.handleTitlebarGuestAction(action)
                }
            }
        }
    }
    
    private func handleTitlebarGuestAction(_ action: String) {
        guard let backend = backend else { return }
        if action == "PAUSE_VM" {
            backend.pauseAnyActiveVM()
        } else if action == "RESUME_VM" {
            backend.resumeAnyActiveVM()
        } else if action == "RUN_OPTIMIZER" {
            if let activeVMID = backend.runningProcesses.keys.first {
                let qmpPath = "/tmp/winonmac-\(activeVMID.uuidString.prefix(8))-qmp.sock"
                dispatchCommand("RUN_OPTIMIZER", qmpSocketPath: qmpPath)
            } else {
                dispatchCommand("RUN_OPTIMIZER", qmpSocketPath: Self.findAnyLiveQMPSocket())
            }
        } else if action == "OPEN_SHARED_FOLDER" {
            if let vmDirs = try? FileManager.default.contentsOfDirectory(at: backend.baseStorageDir, includingPropertiesForKeys: nil) {
                for dir in vmDirs {
                    let shareDir = dir.appendingPathComponent("SharedWithWindows")
                    if FileManager.default.fileExists(atPath: shareDir.path) {
                        NSWorkspace.shared.open(shareDir)
                        break
                    }
                }
            }
            dispatchCommand("OPEN_EXPLORER", qmpSocketPath: Self.findAnyLiveQMPSocket())
        }
    }
    
    static func findAnyLiveQMPSocket() -> String? {
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: "/tmp") else { return nil }
        for f in files where f.hasPrefix("winonmac-") && f.hasSuffix("-qmp.sock") {
            return "/tmp/\(f)"
        }
        return nil
    }
    
    /// Commands only travel through the Windows agent, which polls /poll. We no longer type a
    /// PowerShell command into the guest when the agent is missing: simulated keystrokes land in the
    /// wrong place when the Korean IME is on or another window has focus.
    func dispatchCommand(_ command: String, qmpSocketPath: String?) {
        self.pendingCommand = command
        self.pendingCommandQueuedAt = Date()
        self.lastBootstrapCommand = command
        
        let agentRecentlyPolled = Date().timeIntervalSince(lastPollTimestamp) < 4.0
        if agentRecentlyPolled {
            isAgentConnected = true
            lastGuestStatusMessage = String(localized: "Windows에 명령을 보냈습니다.")
        } else {
            isAgentConnected = false
            lastGuestStatusMessage = String(localized: "Windows 도우미가 연결되지 않았습니다. Windows의 MAC SHARED 드라이브의 WinOnMac 폴더에서 1_Click_Install_Network_And_Display.bat을 한 번 실행해 주세요. 연결되면 2분 안에 자동으로 실행됩니다.")
        }
    }
    
    // MARK: - Lightweight POSIX TCP/HTTP Server (127.0.0.1:18991 <- Guest 10.0.2.2:18991)
    
    private func startHTTPListener() {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        // No SO_REUSEPORT: a second copy of the app must not share the guest's port with the live one
        
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = Self.port.bigEndian
        // Loopback only: QEMU user-mode networking maps the guest's 10.0.2.2 to the host's 127.0.0.1,
        // so the guest still reaches us while other machines on the LAN cannot read or write the clipboard.
        addr.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
        
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0, listen(fd, 16) == 0 else {
            close(fd)
            return
        }
        self.serverFD = fd
        
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            while true {
                var clientAddr = sockaddr_in()
                var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        accept(fd, $0, &clientLen)
                    }
                }
                if clientFD < 0 { break }
                self?.handleClientSocket(clientFD)
            }
        }
    }
    
    nonisolated private func handleClientSocket(_ clientFD: Int32) {
        // A guest that disconnects mid-download must not kill the app with SIGPIPE
        var noSigPipe: Int32 = 1
        setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        // A silent or stalled guest must not park a thread forever
        var readTimeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &readTimeout, socklen_t(MemoryLayout<timeval>.size))
        var writeTimeout = timeval(tv_sec: 60, tv_usec: 0)
        setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &writeTimeout, socklen_t(MemoryLayout<timeval>.size))
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // Read until the end of the headers: clipboard text from Windows travels in the URL
            // and can be far larger than one read (up to 64 KB of text, base64 and percent-encoded)
            var request = [UInt8]()
            var chunk = [UInt8](repeating: 0, count: 16384)
            let terminator: [UInt8] = [13, 10, 13, 10]
            while request.count < 512 * 1024 {
                let n = read(clientFD, &chunk, chunk.count)
                if n <= 0 { break }
                request.append(contentsOf: chunk[0..<n])
                if request.firstRange(of: terminator) != nil { break }
            }
            // Decode only the headers: an upload's body (binary) may already be in the buffer
            let headerBytes = request.firstRange(of: terminator).map { request[..<$0.lowerBound] } ?? request[...]
            guard !request.isEmpty,
                  let reqStr = String(bytes: headerBytes, encoding: .utf8),
                  let firstLine = reqStr.components(separatedBy: "\r\n").first else {
                close(clientFD)
                return
            }
            let parts = firstLine.components(separatedBy: " ")
            let path = parts.count > 1 ? parts[1] : "/"
            
            if path.hasPrefix("/upload/") {
                // Windows -> Mac: stream the body straight to disk on this socket thread
                let headerEnd = request.firstRange(of: terminator).map { $0.upperBound } ?? request.count
                let alreadyRead = Array(request[headerEnd...])
                self?.receiveUpload(path: path, headers: reqStr, leftover: alreadyRead, from: clientFD)
                close(clientFD)
                return
            }
            if path.hasPrefix("/file/") {
                // Large files: stream from this socket thread, never through the main actor
                let token = String(path.dropFirst("/file/".count))
                self?.serveFile(token: token, to: clientFD)
                close(clientFD)
                return
            }
            
            Task { @MainActor in
                let body = self?.routeHTTPRequest(path: path) ?? "OK"
                let bodyData = body.data(using: .utf8) ?? Data()
                let header = "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
                var respData = header.data(using: .utf8) ?? Data()
                respData.append(bodyData)
                respData.withUnsafeBytes { rawBuf in
                    if let base = rawBuf.baseAddress {
                        _ = write(clientFD, base, respData.count)
                    }
                }
                close(clientFD)
            }
        }
    }
    
    private func routeHTTPRequest(path: String) -> String {
        if path.hasPrefix("/poll") {
            lastPollTimestamp = Date()
            isAgentConnected = true
            connectedAgentVersion = URLComponents(string: path)?.queryItems?.first(where: { $0.name == "v" })?.value.flatMap(Int.init) ?? 0
            refreshHelperState()
            if connectedAgentVersion > 0 && connectedAgentVersion < Self.agentVersion {
                return "UPDATE_AGENT"
            }
            if pendingCommand != "NONE" && Date().timeIntervalSince(pendingCommandQueuedAt) > 120 {
                // Don't surprise the user with a stale click from minutes ago
                pendingCommand = "NONE"
            }
            if pendingCommand != "NONE" {
                let cmd = pendingCommand
                pendingCommand = "NONE"
                return cmd
            } else if connectedAgentVersion >= Self.agentVersion,
                      let token = nextWaitingToken() {
                updateTransfer(token) { $0.state = .sending; $0.handedOutAt = Date() }
                return "SENDFILE \(token)"
            } else if hasPendingMacClipboardForGuest {
                hasPendingMacClipboardForGuest = false
                return "SYNC_MAC_CLIP"
            }
            return "NONE"
        } else if path.hasPrefix("/file-name/") {
            // Base64 so Korean and other non-ASCII names survive PowerShell 5's text decoding
            let token = String(path.dropFirst("/file-name/".count))
            guard let transfer = transfers.first(where: { $0.id == token }) else { return "" }
            return Data(transfer.name.utf8).base64EncodedString()
        } else if path.hasPrefix("/file-done/") {
            let rest = String(path.dropFirst("/file-done/".count))
            let token = rest.components(separatedBy: "?").first ?? rest
            let ok = rest.contains("ok=1")
            ServedFiles.shared.remove(token)
            fileQueue.removeAll { $0 == token }
            guard let transfer = transfers.first(where: { $0.id == token }) else { return "OK" }
            updateTransfer(token) { $0.state = ok ? .done : .failed("Windows에서 저장하지 못했습니다") }
            lastGuestStatusMessage = ok
                ? "'\(transfer.name)'을(를) Windows 바탕화면에 저장했습니다."
                : "'\(transfer.name)'을(를) Windows에 저장하지 못했습니다. Windows 바탕화면의 여유 공간을 확인해 주세요."
            return "OK"
        } else if path.hasPrefix("/clip-mac") {
            return clipboardSharingEnabled ? latestMacClipboard : ""
        } else if path.hasPrefix("/clip-win?b64="), clipboardSharingEnabled {
            let b64Part = String(path.dropFirst("/clip-win?b64=".count))
                .removingPercentEncoding ?? ""
            if let data = Data(base64Encoded: b64Part),
               let winText = String(data: data, encoding: .utf8),
               !winText.isEmpty,
               winText != latestMacClipboard {
                latestMacClipboard = winText
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(winText, forType: .string)
                lastPasteboardChangeCount = pb.changeCount
            }
            return "OK"
        } else if path.hasPrefix("/run") || path.hasPrefix("/r") {
            lastPollTimestamp = Date()
            isAgentConnected = true
            let cmdToRun = (pendingCommand != "NONE") ? pendingCommand : lastBootstrapCommand
            pendingCommand = "NONE"
            return Self.bootstrapScript(immediateCommand: cmdToRun)
        } else if path.hasPrefix("/agent.ps1") {
            return Self.persistentGuestAgentScript
        } else if path.hasPrefix("/turbo.ps1") {
            // BOM: PowerShell 5 reads BOM-less scripts as ANSI and would garble the Korean text
            return "\u{FEFF}" + Self.turboOptimizerGUIScript
        } else if path.hasPrefix("/mac?cmd=WINDOW_100") {
            backend?.exitFullscreenAndRestore100PercentWindow()
            return "OK"
        } else if path.hasPrefix("/mac?cmd=TOGGLE_FULLSCREEN") {
            backend?.toggleQemuFullscreen()
            return "OK"
        } else if path.hasPrefix("/ack") {
            if path.contains("TURBO_DONE") {
                lastGuestStatusMessage = String(localized: "Windows 11 초경량 다이어트 및 최적화가 완료되었습니다.")
            }
            return "OK"
        }
        return "WinOnMac Bridge Active"
    }
    
    // MARK: - Send Files to the Windows Desktop
    
    /// Queues files for the guest agent, which saves them to the Windows desktop. No size limit:
    /// the file is streamed from disk, unlike the shared folder drive (about 500 MB).
    func sendFilesToWindows(_ urls: [URL]) {
        var skippedFolders: [String] = []
        // Only real files on this Mac: drops can carry web links, and the notification can come from any process
        let urls = urls.filter { $0.isFileURL && FileManager.default.fileExists(atPath: $0.path) }
        guard !urls.isEmpty else { return }
        for url in urls {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            if values?.isDirectory == true {
                skippedFolders.append(url.lastPathComponent)
                continue
            }
            let size = Int64(values?.fileSize ?? 0)
            let token = UUID().uuidString
            ServedFiles.shared.add(token, url: url, size: size)
            transfers.append(FileTransfer(id: token, name: url.lastPathComponent, size: size))
            fileQueue.append(token)
        }
        if !skippedFolders.isEmpty {
            let queued = urls.count - skippedFolders.count
            lastGuestStatusMessage = "폴더는 보낼 수 없어 뺐습니다(\(skippedFolders.joined(separator: ", "))). 압축(zip)해서 보내 주세요."
                + (queued > 0 ? " 나머지 파일 \(queued)개는 보냅니다." : "")
            return
        }
        let agentFresh = Date().timeIntervalSince(lastPollTimestamp) < 4.0
        if agentFresh && connectedAgentVersion >= Self.agentVersion {
            lastGuestStatusMessage = "Windows 바탕화면으로 보내는 중..."
        } else if agentFresh {
            lastGuestStatusMessage = "Windows 도우미가 예전 버전이라 파일을 받을 수 없습니다. Windows의 MAC SHARED 드라이브의 WinOnMac 폴더에서 1_Click_Install_Network_And_Display.bat을 한 번 다시 실행해 주세요. 업데이트되면 자동으로 보내집니다."
        } else {
            lastGuestStatusMessage = "Windows 도우미가 연결되지 않았습니다. Windows가 켜지고 도우미가 연결되면 자동으로 보내집니다."
        }
    }
    
    func refreshHelperState() {
        requeueStalledTransfers()
        let state: HelperState
        if Date().timeIntervalSince(lastPollTimestamp) > 6 {
            state = .notConnected
        } else if connectedAgentVersion < Self.agentVersion {
            state = .needsUpdate
        } else {
            state = .ready
        }
        if state != helperState { helperState = state }
    }
    
    func clearFinishedTransfers() {
        let finished = transfers.filter { $0.state == .done || { if case .failed = $0.state { return true }; return false }($0) }
        for t in finished { ServedFiles.shared.remove(t.id) }
        let ids = Set(finished.map(\.id))
        fileQueue.removeAll { ids.contains($0) }
        transfers.removeAll { ids.contains($0.id) }
    }
    
    /// A file handed to the agent that it never started downloading (agent restarted, poll reply
    /// lost) goes back in the queue instead of showing "sending" forever.
    /// Pops queued tokens until one whose transfer is still waiting (finished or cleared ones are dropped)
    private func nextWaitingToken() -> String? {
        while !fileQueue.isEmpty {
            let token = fileQueue.removeFirst()
            if transfers.contains(where: { $0.id == token && $0.state == .waiting }) { return token }
        }
        return nil
    }
    
    private func requeueStalledTransfers() {
        // A paused Windows can't fetch anything; don't treat that as a lost hand-off
        guard backend?.vmStatuses.values.contains(.paused) != true else { return }
        for t in transfers where t.state == .sending && t.sent == 0 {
            guard let handed = t.handedOutAt, Date().timeIntervalSince(handed) > 30 else { continue }
            updateTransfer(t.id) { $0.state = .waiting; $0.handedOutAt = nil }
            if !fileQueue.contains(t.id) { fileQueue.append(t.id) }
        }
    }
    
    private func updateTransfer(_ token: String, _ change: (inout FileTransfer) -> Void) {
        guard let i = transfers.firstIndex(where: { $0.id == token }) else { return }
        change(&transfers[i])
    }
    
    // MARK: - Windows -> Mac uploads
    
    /// File names from Windows: base64url in the path. Path separators and leading dots are removed
    /// so a name can never point outside Downloads.
    nonisolated static func uploadFileName(fromPath path: String) -> String? {
        guard let encoded = path.dropFirst("/upload/".count).split(separator: "?").first else { return nil }
        var b64 = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64), var name = String(data: data, encoding: .utf8) else { return nil }
        name = name.components(separatedBy: CharacterSet(charactersIn: "/\\:\0")).joined(separator: "_")
        while name.hasPrefix(".") { name.removeFirst() }
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "file" : String(name.prefix(240))
    }
    
    /// "name.ext", then "name (2).ext", ... so nothing in Downloads is overwritten
    nonisolated static func uniqueURL(in dir: URL, name: String) -> URL {
        let fm = FileManager.default
        var url = dir.appendingPathComponent(name)
        let stem = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var i = 2
        while fm.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent(ext.isEmpty ? "\(stem) (\(i))" : "\(stem) (\(i)).\(ext)")
            i += 1
        }
        return url
    }
    
    nonisolated private func receiveUpload(path: String, headers: String, leftover: [UInt8], from fd: Int32) {
        func respond(_ status: String, _ body: String) {
            let resp = "HTTP/1.1 \(status)\r\nContent-Type: text/plain\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            _ = Self.writeAll(fd, Data(resp.utf8))
        }
        let lengthLine = headers.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
        guard let name = Self.uploadFileName(fromPath: path),
              let total = lengthLine.flatMap({ Int64($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) }),
              total >= 0 else {
            respond("400 Bad Request", "BAD")
            return
        }
        // Uploads can pause while Windows reads a slow disk; allow longer gaps than for polls
        var timeout = timeval(tv_sec: 60, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let token = UUID().uuidString
        let part = downloads.appendingPathComponent(".WinOnMac-\(token.prefix(8)).part")
        Task { @MainActor [weak self] in
            self?.transfers.append(FileTransfer(id: token, name: name, size: total, state: .sending, incoming: true))
        }
        guard FileManager.default.createFile(atPath: part.path, contents: nil),
              let out = try? FileHandle(forWritingTo: part) else {
            respond("500 Internal Server Error", "DISK")
            Task { @MainActor [weak self] in self?.updateTransfer(token) { $0.state = .failed(String(localized: "Mac의 다운로드 폴더에 쓸 수 없습니다")) } }
            return
        }
        var received: Int64 = 0
        var ok = true
        if !leftover.isEmpty {
            let first = leftover.prefix(Int(min(Int64(leftover.count), total)))
            do { try out.write(contentsOf: Data(first)) } catch { ok = false }
            received += Int64(first.count)
        }
        var buf = [UInt8](repeating: 0, count: 1 << 20)
        var lastReport = Date.distantPast
        while ok && received < total {
            let want = Int(min(Int64(buf.count), total - received))
            let n = read(fd, &buf, want)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { ok = false; break }
            do { try out.write(contentsOf: Data(buf[0..<n])) } catch { ok = false; break }
            received += Int64(n)
            if Date().timeIntervalSince(lastReport) > 0.25 {
                lastReport = Date()
                let sofar = received
                Task { @MainActor [weak self] in self?.updateTransfer(token) { $0.sent = sofar } }
            }
        }
        try? out.close()
        guard ok, received == total else {
            try? FileManager.default.removeItem(at: part)
            respond("500 Internal Server Error", "INCOMPLETE")
            Task { @MainActor [weak self] in
                self?.updateTransfer(token) { $0.state = .failed(String(localized: "전송이 중간에 끊겼습니다")) }
            }
            return
        }
        let dest = Self.uniqueURL(in: downloads, name: name)
        do {
            try FileManager.default.moveItem(at: part, to: dest)
        } catch {
            try? FileManager.default.removeItem(at: part)
            respond("500 Internal Server Error", "MOVE")
            Task { @MainActor [weak self] in self?.updateTransfer(token) { $0.state = .failed(String(localized: "Mac의 다운로드 폴더에 쓸 수 없습니다")) } }
            return
        }
        respond("200 OK", "OK")
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.updateTransfer(token) {
                $0.sent = total
                $0.state = .done
                $0.name = dest.lastPathComponent
                $0.savedURL = dest
            }
            self.lastGuestStatusMessage = String(localized: "'\(dest.lastPathComponent)'을(를) Mac의 다운로드 폴더에 저장했습니다.")
            NSWorkspace.shared.activateFileViewerSelecting([dest])
        }
    }
    
    nonisolated private func serveFile(token: String, to fd: Int32) {
        guard let file = ServedFiles.shared.get(token) else {
            _ = Self.writeAll(fd, Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            return
        }
        var lastReport = Date.distantPast
        let ok = Self.streamFile(file.url, size: file.size, to: fd) { sent in
            guard Date().timeIntervalSince(lastReport) > 0.25 || sent == file.size else { return }
            lastReport = Date()
            Task { @MainActor [weak self] in
                self?.updateTransfer(token) { $0.sent = sent }
            }
        }
        if !ok {
            Task { @MainActor [weak self] in
                self?.updateTransfer(token) { $0.state = .failed("전송이 중간에 끊겼습니다") }
            }
        }
    }
    
    /// Writes an HTTP response with the file body in 1 MB chunks, so memory stays flat for any size.
    nonisolated static func streamFile(_ url: URL, size: Int64, to fd: Int32, progress: (Int64) -> Void) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            _ = writeAll(fd, Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            return false
        }
        defer { try? handle.close() }
        let header = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: \(size)\r\nConnection: close\r\n\r\n"
        guard writeAll(fd, Data(header.utf8)) else { return false }
        var sent: Int64 = 0
        while sent < size {
            let chunk: Data? = autoreleasepool { try? handle.read(upToCount: 1 << 20) }
            guard let chunk, !chunk.isEmpty else { break }
            guard writeAll(fd, chunk) else { return false }
            sent += Int64(chunk.count)
            progress(sent)
        }
        return sent == size
    }
    
    nonisolated static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard var p = raw.baseAddress else { return true }
            var left = raw.count
            while left > 0 {
                let n = write(fd, p, left)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                p += n
                left -= n
            }
            return true
        }
    }
    
    // MARK: - PowerShell Payloads Served Over 10.0.2.2:18991
    
    static func bootstrapScript(immediateCommand: String) -> String {
        return """
        $ErrorActionPreference = 'SilentlyContinue'
        $agentPath = "$env:PUBLIC\\WinOnMac_GuestAgent.ps1"
        irm http://10.0.2.2:18991/agent.ps1 -OutFile $agentPath
        reg add "HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Run" /v WinOnMacGuestAgent /t REG_SZ /d "powershell.exe -WindowStyle Hidden -NoProfile -ExecutionPolicy Bypass -File `"$agentPath`"" /f | Out-Null
        # The new agent stops any older copies itself, so always start the freshly downloaded one
        Start-Process powershell.exe -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$agentPath`""
        $cmd = "\(immediateCommand)"
        if ($cmd -eq "RUN_OPTIMIZER") {
            $turboPath = "$env:TEMP\\WinOnMac_Turbo_GUI.ps1"
            irm http://10.0.2.2:18991/turbo.ps1 -OutFile $turboPath
            Start-Process powershell.exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$turboPath`""
        } elseif ($cmd -eq "OPEN_EXPLORER") {
            foreach ($d in 'E','D','F','G') {
                if ((Test-Path "${d}:\\WinOnMac\\1_Click_Install_Network_And_Display.bat") -or (Test-Path "${d}:\\1_Click_Install_Network_And_Display.bat")) {
                    Start-Process "explorer.exe" "${d}:\\"
                    break
                }
            }
        } elseif ($cmd -eq "OPEN_BROWSER") {
            Start-Process "msedge.exe"
        } elseif ($cmd -eq "DISPLAY_SETTINGS") {
            Start-Process "ms-settings:display"
        }
        """
    }
    
    static let persistentGuestAgentScript: String = """
    $ErrorActionPreference = 'SilentlyContinue'
    $AgentVersion = \(agentVersion)
    $Base = "http://10.0.2.2:18991"
    $lastWinClip = ""

    # Only one agent may poll, or two would race for the same command. Stop older copies.
    Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" |
        Where-Object { $_.ProcessId -ne $PID -and ($_.CommandLine -like "*_guest_cmd_watcher.ps1*" -or $_.CommandLine -like "*WinOnMac_GuestAgent.ps1*") } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force }

    # Runs in its own hidden process so a large download never blocks clipboard sync.
    $Receiver = @'
    $ErrorActionPreference = 'Stop'
    $t = '__TOKEN__'
    $base = 'http://10.0.2.2:18991'
    $desk = [Environment]::GetFolderPath('Desktop')
    $part = Join-Path $desk ("WinOnMac-" + $t.Substring(0, 8) + ".part")
    $saved = $false
    try {
        $b64 = ([string](Invoke-RestMethod -Uri "$base/file-name/$t" -TimeoutSec 10)).Trim()
        $name = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b64))
        foreach ($c in [IO.Path]::GetInvalidFileNameChars()) { $name = $name.Replace([string]$c, '_') }
        if (-not $name) { $name = "file" }
        $curl = Join-Path $env:SystemRoot 'System32\\curl.exe'
        if (Test-Path $curl) {
            & $curl -sS -f -o $part "$base/file/$t"
            if ($LASTEXITCODE -ne 0) { throw "download failed" }
        } else {
            (New-Object Net.WebClient).DownloadFile("$base/file/$t", $part)
        }
        $dest = Join-Path $desk $name
        $stem = [IO.Path]::GetFileNameWithoutExtension($name)
        $ext = [IO.Path]::GetExtension($name)
        $i = 2
        while (Test-Path -LiteralPath $dest) { $dest = Join-Path $desk "$stem ($i)$ext"; $i++ }
        Move-Item -LiteralPath $part -Destination $dest
        $saved = $true
        Start-Process explorer.exe -ArgumentList "/select,`"$dest`""
    } catch {
        Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue
    }
    # Report once, after the outcome is known, with retries so a busy Mac doesn't show a false failure
    $ok = if ($saved) { 1 } else { 0 }
    foreach ($attempt in 1..3) {
        try { Invoke-RestMethod -Uri "$base/file-done/$t`?ok=$ok" -TimeoutSec 10 | Out-Null; break } catch { Start-Sleep -Seconds 2 }
    }
    '@

    # Windows -> Mac: files dropped on the "Send to Mac" desktop icon (or Send to > Mac) are uploaded
    # to the Mac's Downloads folder. Folders are zipped first.
    $SendToMac = @'
    param([Parameter(ValueFromRemainingArguments = $true)] [string[]] $Paths)
    $ErrorActionPreference = 'Continue'
    Add-Type -AssemblyName System.Windows.Forms
    $curl = Join-Path $env:SystemRoot 'System32\\curl.exe'
    $failed = @()
    foreach ($p in $Paths) {
        if (-not (Test-Path -LiteralPath $p)) { continue }
        $item = Get-Item -LiteralPath $p
        $file = $item.FullName
        $name = $item.Name
        $temp = $null
        if ($item.PSIsContainer) {
            $temp = Join-Path $env:TEMP ("WinOnMac-" + [guid]::NewGuid().ToString('N').Substring(0, 8) + ".zip")
            Compress-Archive -LiteralPath $file -DestinationPath $temp -Force
            $file = $temp
            $name = $item.Name + ".zip"
        }
        $enc = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($name)).TrimEnd('=').Replace('+', '-').Replace('/', '_')
        $out = & $curl -sS -f -H "Expect:" -H "Content-Type: application/octet-stream" -T $file "http://10.0.2.2:18991/upload/$enc" 2>&1
        if ($LASTEXITCODE -ne 0) { $failed += $name }
        if ($temp) { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue }
    }
    if ($failed.Count -gt 0) {
        [System.Windows.Forms.MessageBox]::Show("Could not send to Mac:`n" + ($failed -join "`n"), "WinOnMac") | Out-Null
    }
    '@
    try {
        $sendScript = "$env:PUBLIC\\WinOnMac_SendToMac.ps1"
        Set-Content -LiteralPath $sendScript -Value $SendToMac -Encoding UTF8
        $shell = New-Object -ComObject WScript.Shell
        $targets = @(
            (Join-Path ([Environment]::GetFolderPath('Desktop')) 'Send to Mac.lnk'),
            (Join-Path ([Environment]::GetFolderPath('SendTo')) 'Mac (WinOnMac).lnk')
        )
        foreach ($lnkPath in $targets) {
            $lnk = $shell.CreateShortcut($lnkPath)
            $lnk.TargetPath = "$env:SystemRoot\\System32\\WindowsPowerShell\\v1.0\\powershell.exe"
            $lnk.Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$sendScript`""
            $lnk.IconLocation = "$env:SystemRoot\\System32\\imageres.dll,-1024"
            $lnk.Description = "Send files to the Mac's Downloads folder"
            $lnk.Save()
        }
    } catch {}

    while ($true) {
        try {
            $cmd = ([string](Invoke-RestMethod -Uri "$Base/poll?v=$AgentVersion" -TimeoutSec 2)).Trim()
            if ($cmd -eq "UPDATE_AGENT") {
                $self = "$env:PUBLIC\\WinOnMac_GuestAgent.ps1"
                Invoke-WebRequest -Uri "$Base/agent.ps1" -OutFile $self -UseBasicParsing
                Start-Process powershell.exe -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$self`""
                exit
            } elseif ($cmd -like "SENDFILE *") {
                $token = $cmd.Substring(9).Trim()
                $script = $Receiver.Replace('__TOKEN__', $token)
                $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script))
                Start-Process powershell.exe -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded"
            } elseif ($cmd -eq "SYNC_MAC_CLIP") {
                $macClip = Invoke-RestMethod -Uri "$Base/clip-mac" -TimeoutSec 2
                if ($macClip -and $macClip -ne $lastWinClip) {
                    $lastWinClip = [string]$macClip
                    Set-Clipboard -Value $lastWinClip
                }
            } elseif ($cmd -eq "RUN_OPTIMIZER") {
                $turboPath = "$env:TEMP\\WinOnMac_Turbo_GUI.ps1"
                Invoke-RestMethod -Uri "$Base/turbo.ps1" -OutFile $turboPath
                Start-Process powershell.exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$turboPath`""
            } elseif ($cmd -eq "OPEN_EXPLORER") {
                foreach ($d in 'E','D','F','G') {
                    if ((Test-Path "${d}:\\WinOnMac\\1_Click_Install_Network_And_Display.bat") -or (Test-Path "${d}:\\1_Click_Install_Network_And_Display.bat")) {
                        Start-Process "explorer.exe" "${d}:\\"
                        break
                    }
                }
            } elseif ($cmd -eq "OPEN_BROWSER") {
                Start-Process "msedge.exe"
            } elseif ($cmd -eq "DISPLAY_SETTINGS") {
                Start-Process "ms-settings:display"
            }

            $curClip = Get-Clipboard -Raw
            if ($curClip -and $curClip -ne $lastWinClip -and $curClip.Length -le 65536) {
                $lastWinClip = $curClip
                $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($curClip))
                $escaped = [Uri]::EscapeDataString($b64)
                Invoke-RestMethod -Uri "$Base/clip-win?b64=$escaped" -TimeoutSec 2 | Out-Null
            }
        } catch {}
        Start-Sleep -Milliseconds 1200
    }
    """
    
    static let turboOptimizerGUIScript: String = """
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) {
        # Services, power settings and restore points need admin; ask once via the normal UAC prompt
        try { Start-Process powershell.exe -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`"" } catch {}
        exit
    }
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    Add-Type -Name Win32Window -Namespace WinOnMacNative -MemberDefinition '[DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow(); [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);' -ErrorAction SilentlyContinue
    [WinOnMacNative.Win32Window]::ShowWindow([WinOnMacNative.Win32Window]::GetConsoleWindow(), 0) | Out-Null
    [System.Windows.Forms.Application]::EnableVisualStyles()

    # Korean UI on Korean Windows, English everywhere else
    $IsKo = (Get-UICulture).Name -like 'ko*'
    function T([string]$ko, [string]$en) { if ($IsKo) { $ko } else { $en } }
    $restoreName = (T "WinOnMac 다이어트 전" "Before WinOnMac Slim Down")

    $form = New-Object System.Windows.Forms.Form
    $form.Text = (T "WinOnMac — Windows 11 초경량 다이어트 & 가속 엔진" "WinOnMac — Windows 11 Slim Down & Speed Up")
    $form.Size = New-Object System.Drawing.Size(560, 420)
    $form.StartPosition = "CenterScreen"
    $form.FormBorderStyle = "FixedDialog"
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.TopMost = $true
    $form.BackColor = [System.Drawing.Color]::FromArgb(13, 17, 26)
    $form.ForeColor = [System.Drawing.Color]::White

    $titleLbl = New-Object System.Windows.Forms.Label
    $titleLbl.Text = (T "⚡ WinOnMac 초경량 다이어트 (Turbo Optimizer)" "⚡ WinOnMac Slim Down (Turbo Optimizer)")
    $titleLbl.Font = New-Object System.Drawing.Font("Malgun Gothic", 14, [System.Drawing.FontStyle]::Bold)
    $titleLbl.ForeColor = [System.Drawing.Color]::FromArgb(56, 189, 248)
    $titleLbl.Location = New-Object System.Drawing.Point(24, 18)
    $titleLbl.Size = New-Object System.Drawing.Size(510, 30)
    $form.Controls.Add($titleLbl)

    $subLbl = New-Object System.Windows.Forms.Label
    $subLbl.Text = (T "Apple Silicon Mac 환경에 맞춰 불필요한 기본 앱과 무거운 애니메이션을 제거합니다." "Removes unneeded built-in apps and heavy animations for Apple Silicon Macs.")
    $subLbl.Font = New-Object System.Drawing.Font("Malgun Gothic", 9.5)
    $subLbl.ForeColor = [System.Drawing.Color]::FromArgb(160, 174, 192)
    $subLbl.Location = New-Object System.Drawing.Point(26, 50)
    $subLbl.Size = New-Object System.Drawing.Size(500, 22)
    $form.Controls.Add($subLbl)

    $progBar = New-Object System.Windows.Forms.ProgressBar
    $progBar.Location = New-Object System.Drawing.Point(26, 82)
    $progBar.Size = New-Object System.Drawing.Size(492, 22)
    $progBar.Minimum = 0
    $progBar.Maximum = 100
    $progBar.Value = 5
    $form.Controls.Add($progBar)

    $logBox = New-Object System.Windows.Forms.RichTextBox
    $logBox.Location = New-Object System.Drawing.Point(26, 116)
    $logBox.Size = New-Object System.Drawing.Size(492, 195)
    $logBox.BackColor = [System.Drawing.Color]::FromArgb(20, 26, 40)
    $logBox.ForeColor = [System.Drawing.Color]::FromArgb(226, 232, 240)
    $logBox.Font = New-Object System.Drawing.Font("Malgun Gothic", 9.5)
    $logBox.ReadOnly = $true
    $logBox.BorderStyle = "None"
    $form.Controls.Add($logBox)

    $startBtn = New-Object System.Windows.Forms.Button
    $startBtn.Text = (T "다이어트 시작" "Start Slim Down")
    $startBtn.Font = New-Object System.Drawing.Font("Malgun Gothic", 10, [System.Drawing.FontStyle]::Bold)
    $startBtn.Location = New-Object System.Drawing.Point(26, 324)
    $startBtn.Size = New-Object System.Drawing.Size(300, 40)
    $startBtn.BackColor = [System.Drawing.Color]::FromArgb(14, 99, 211)
    $startBtn.ForeColor = [System.Drawing.Color]::White
    $startBtn.FlatStyle = "Flat"
    $form.Controls.Add($startBtn)

    $closeBtn = New-Object System.Windows.Forms.Button
    $closeBtn.Text = (T "취소" "Cancel")
    $closeBtn.Font = New-Object System.Drawing.Font("Malgun Gothic", 10, [System.Drawing.FontStyle]::Bold)
    $closeBtn.Location = New-Object System.Drawing.Point(336, 324)
    $closeBtn.Size = New-Object System.Drawing.Size(182, 40)
    $closeBtn.BackColor = [System.Drawing.Color]::FromArgb(30, 41, 59)
    $closeBtn.ForeColor = [System.Drawing.Color]::White
    $closeBtn.FlatStyle = "Flat"
    $closeBtn.Add_Click({ $form.Close() })
    $form.Controls.Add($closeBtn)

    function Append-Step($text) {
        $logBox.AppendText("$text`r`n")
        $logBox.ScrollToCaret()
        [System.Windows.Forms.Application]::DoEvents()
    }

    $logBox.Text = if ($IsKo) {
        "아래 작업을 진행합니다. 시작 전에 Windows 복원 지점을 만들어 언제든 되돌릴 수 있습니다.`r`n`r`n" +
            "1. 창 애니메이션 · 그림자 · 투명 효과 끄기 (선명한 글꼴은 유지)`r`n" +
            "2. 작업 표시줄 위젯 · Copilot 버튼 · Bing 검색 광고 끄기`r`n" +
            "3. 기본 앱 제거: 뉴스 · 날씨 · Xbox · 솔리테어 · Clipchamp · Copilot · Skype 등`r`n" +
            "    (카메라 · 시계 · 녹음기 · 미디어 플레이어 · Outlook · To Do는 그대로 둡니다)`r`n" +
            "4. 진단 데이터 전송 · SysMain · Xbox 백그라운드 서비스 끄기 (검색은 유지)`r`n" +
            "5. 고성능 전원 모드 켜기 · 최대 절전 끄기`r`n" +
            "6. 탐색기 다시 시작`r`n`r`n" +
            "되돌리기: 시작 메뉴에서 '복원 지점 만들기' → [시스템 복원] → '$restoreName'"
    } else {
        "The following steps will run. A Windows restore point is created first so you can undo everything.`r`n`r`n" +
            "1. Turn off window animations, shadows, and transparency (sharp fonts stay on)`r`n" +
            "2. Turn off taskbar widgets, the Copilot button, and Bing search ads`r`n" +
            "3. Remove built-in apps: News, Weather, Xbox, Solitaire, Clipchamp, Copilot, Skype, and more`r`n" +
            "    (Camera, Clock, Sound Recorder, Media Player, Outlook, and To Do are kept)`r`n" +
            "4. Turn off diagnostic data, SysMain, and Xbox background services (Search stays on)`r`n" +
            "5. Turn on the High Performance power plan and turn off hibernation`r`n" +
            "6. Restart File Explorer`r`n`r`n" +
            "To undo: Start menu > 'Create a restore point' > [System Restore] > '$restoreName'"
    }
    $form.Add_Shown({ $form.Activate() })

    $startBtn.Add_Click({
        $startBtn.Enabled = $false
        $closeBtn.Enabled = $false
        $closeBtn.Text = (T "진행 중..." "Working...")
        $logBox.Clear()
        $ErrorActionPreference = 'SilentlyContinue'

        Append-Step (T "▶ [0/6] 시스템 복원 지점 만드는 중 (되돌리기용)..." "▶ [0/6] Creating a system restore point (for undo)...")
        $progBar.Value = 8
        $restoreOk = $false
        try {
            Enable-ComputerRestore -Drive "$env:SystemDrive\\" -ErrorAction Stop
            New-ItemProperty -Path "HKLM:\\SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion\\SystemRestore" -Name "SystemRestorePointCreationFrequency" -PropertyType DWord -Value 0 -Force | Out-Null
            Checkpoint-Computer -Description $restoreName -RestorePointType "MODIFY_SETTINGS" -ErrorAction Stop
            $restoreOk = $true
            Append-Step (T "    복원 지점 생성 완료" "    Restore point created")
        } catch {
            Append-Step (T "    복원 지점을 만들지 못했습니다: $($_.Exception.Message)" "    Couldn't create a restore point: $($_.Exception.Message)")
        }
        if (-not $restoreOk) {
            $answer = [System.Windows.Forms.MessageBox]::Show($form, (T "복원 지점을 만들지 못했습니다.`r`n되돌릴 방법 없이 계속할까요?" "Couldn't create a restore point.`r`nContinue without a way to undo?"), "WinOnMac", "YesNo", "Warning")
            if ($answer -ne "Yes") { $form.Close(); return }
        }

        Append-Step (T "▶ [1/6] 창 애니메이션 · 그림자 · 투명 효과 해제 중 (ClearType 선명한 글꼴 유지)..." "▶ [1/6] Turning off window animations, shadows, and transparency (keeping ClearType fonts)...")
        $progBar.Value = 18
        Set-ItemProperty -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\VisualEffects" -Name "VisualFXSetting" -Type DWord -Value 3 -Force
        Set-ItemProperty -Path "HKCU:\\Control Panel\\Desktop" -Name "UserPreferencesMask" -Type Binary -Value ([byte[]](0x90,0x12,0x03,0x80,0x10,0x00,0x00,0x00)) -Force
        Set-ItemProperty -Path "HKCU:\\Control Panel\\Desktop" -Name "MenuShowDelay" -Type String -Value "0" -Force
        Set-ItemProperty -Path "HKCU:\\Control Panel\\Desktop" -Name "FontSmoothing" -Type String -Value "2" -Force
        Set-ItemProperty -Path "HKCU:\\Control Panel\\Desktop" -Name "FontSmoothingType" -Type DWord -Value 2 -Force
        Set-ItemProperty -Path "HKCU:\\Control Panel\\Desktop\\WindowMetrics" -Name "MinAnimate" -Type String -Value "0" -Force
        Set-ItemProperty -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize" -Name "EnableTransparency" -Type DWord -Value 0 -Force
        Set-ItemProperty -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced" -Name "TaskbarAnimations" -Type DWord -Value 0 -Force
        Set-ItemProperty -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced" -Name "ListviewAlphaSelect" -Type DWord -Value 0 -Force
        Set-ItemProperty -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced" -Name "ListviewShadow" -Type DWord -Value 0 -Force
        [System.Windows.Forms.Application]::DoEvents()

        Append-Step (T "▶ [2/6] 작업 표시줄 뉴스/날씨 위젯, Copilot, Bing 웹 검색 광고 비활성화 중..." "▶ [2/6] Turning off taskbar news/weather widgets, Copilot, and Bing web search ads...")
        $progBar.Value = 36
        New-Item -Path "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Dsh" -Force | Out-Null
        Set-ItemProperty -Path "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Dsh" -Name "AllowNewsAndInterests" -Type DWord -Value 0 -Force
        Set-ItemProperty -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced" -Name "TaskbarDa" -Type DWord -Value 0 -Force
        Set-ItemProperty -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced" -Name "TaskbarMn" -Type DWord -Value 0 -Force
        Set-ItemProperty -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced" -Name "ShowCopilotButton" -Type DWord -Value 0 -Force
        New-Item -Path "HKCU:\\Software\\Policies\\Microsoft\\Windows\\Explorer" -Force | Out-Null
        Set-ItemProperty -Path "HKCU:\\Software\\Policies\\Microsoft\\Windows\\Explorer" -Name "DisableSearchBoxSuggestions" -Type DWord -Value 1 -Force
        Set-ItemProperty -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Search" -Name "BingSearchEnabled" -Type DWord -Value 0 -Force
        [System.Windows.Forms.Application]::DoEvents()

        Append-Step (T "▶ [3/6] 불필요한 기본 앱 제거 중 (뉴스, 날씨, Xbox, 솔리테어, Copilot, Clipchamp 등)..." "▶ [3/6] Removing unneeded built-in apps (News, Weather, Xbox, Solitaire, Copilot, Clipchamp, and more)...")
        $progBar.Value = 58
        $bloatApps = @("*BingNews*","*BingWeather*","*BingFinance*","*BingSports*","*Microsoft.Xbox*","*XboxGamingOverlay*","*XboxGameOverlay*","*GamingApp*","*MicrosoftSolitaireCollection*","*Microsoft.People*","*WindowsFeedbackHub*","*GetHelp*","*Getstarted*","*WindowsMaps*","*PowerAutomateDesktop*","*Clipchamp*","*Copilot*","*MicrosoftFamily*","*SkypeApp*","*YourPhone*","*ZuneVideo*","*MicrosoftOfficeHub*")
        foreach ($app in $bloatApps) {
            Get-AppxPackage -Name $app | Remove-AppxPackage -ErrorAction SilentlyContinue
            [System.Windows.Forms.Application]::DoEvents()
        }
        Stop-Process -Name "OneDrive" -Force -ErrorAction SilentlyContinue
        Remove-ItemProperty -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Run" -Name "OneDrive" -ErrorAction SilentlyContinue

        Append-Step (T "▶ [4/6] 무거운 백그라운드 서비스 중지 (진단 데이터 전송, SysMain, Xbox)..." "▶ [4/6] Stopping heavy background services (diagnostic data, SysMain, Xbox)...")
        $progBar.Value = 78
        New-Item -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\BackgroundAccessApplications" -Force | Out-Null
        Set-ItemProperty -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\BackgroundAccessApplications" -Name "GlobalUserDisabled" -Type DWord -Value 1 -Force
        $heavyServices = @("DiagTrack","dmwappushservice","SysMain","MapsBroker","lfsvc","XblAuthManager","XblGameSave","XboxNetApiSvc","XboxGipSvc")
        foreach ($svc in $heavyServices) {
            Stop-Service -Name $svc -Force -ErrorAction SilentlyContinue
            Set-Service -Name $svc -StartupType Disabled -ErrorAction SilentlyContinue
            [System.Windows.Forms.Application]::DoEvents()
        }

        Append-Step (T "▶ [5/6] 최고 성능(High Performance) 전원 플랜 활성화 및 절전 공간 확보..." "▶ [5/6] Switching to the High Performance power plan and turning off hibernation...")
        $progBar.Value = 90
        powercfg -duplicatescheme 8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c | Out-Null
        powercfg -setactive 8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c
        powercfg -h off
        [System.Windows.Forms.Application]::DoEvents()

        Append-Step (T "▶ [6/6] Windows 탐색기(Explorer) 초경량 모드 적용 및 재시작..." "▶ [6/6] Applying lightweight settings and restarting File Explorer...")
        Stop-Process -Name "explorer" -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 1
        $progBar.Value = 100

        Append-Step ""
        Append-Step (T "✅ 모든 초경량 다이어트 및 속도 최적화가 완료되었습니다!" "✅ All slimming and speed optimizations are complete.")
        $titleLbl.Text = (T "✅ Windows 11 초경량 다이어트 완료!" "✅ Windows 11 Slim Down Complete")
        $titleLbl.ForeColor = [System.Drawing.Color]::FromArgb(16, 185, 129)
        $closeBtn.Text = (T "확인 (창 닫기)" "OK (Close)")
        $closeBtn.BackColor = [System.Drawing.Color]::FromArgb(16, 185, 129)
        $closeBtn.Enabled = $true
        $form.Activate()
        try { Invoke-RestMethod -Uri "http://10.0.2.2:18991/ack?status=TURBO_DONE" -TimeoutSec 2 | Out-Null } catch {}
    })

    [void]$form.ShowDialog()
    """
}

// MARK: - Native Swift QMP Unix Domain Socket Client

enum QMPClient {
    
    static func executeCommands(_ payloads: [String], socketPath: String) {
        guard FileManager.default.fileExists(atPath: socketPath) else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return }
            defer { close(fd) }
            
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let pathBytes = socketPath.utf8CString
            guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return }
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: pathBytes.count) { dst in
                    for i in 0..<pathBytes.count {
                        dst[i] = pathBytes[i]
                    }
                }
            }
            
            let connectRes = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard connectRes == 0 else { return }
            
            var buf = [UInt8](repeating: 0, count: 4096)
            _ = read(fd, &buf, buf.count) // Greeting
            
            let caps = #"{"execute":"qmp_capabilities"}"# + "\n"
            _ = caps.withCString { write(fd, $0, strlen($0)) }
            _ = read(fd, &buf, buf.count) // Capabilities ACK
            
            for cmd in payloads {
                let line = cmd.hasSuffix("\n") ? cmd : (cmd + "\n")
                _ = line.withCString { write(fd, $0, strlen($0)) }
                _ = read(fd, &buf, buf.count)
            }
        }
    }
    
    static func queryIsPaused(socketPath: String) -> Bool {
        guard FileManager.default.fileExists(atPath: socketPath) else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        
        var tv = timeval(tv_sec: 0, tv_usec: 300_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = socketPath.utf8CString
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return false }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: pathBytes.count) { dst in
                for i in 0..<pathBytes.count {
                    dst[i] = pathBytes[i]
                }
            }
        }
        
        let connectRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectRes == 0 else { return false }
        
        var buf = [UInt8](repeating: 0, count: 4096)
        _ = read(fd, &buf, buf.count)
        
        let caps = #"{"execute":"qmp_capabilities"}"# + "\n"
        _ = caps.withCString { write(fd, $0, strlen($0)) }
        _ = read(fd, &buf, buf.count)
        
        let q = #"{"execute":"query-status"}"# + "\n"
        _ = q.withCString { write(fd, $0, strlen($0)) }
        let n = read(fd, &buf, buf.count)
        guard n > 0 else { return false }
        let str = String(decoding: buf.prefix(n), as: UTF8.self)
        return str.contains("\"paused\"") || str.contains("\"running\": false")
    }
}
