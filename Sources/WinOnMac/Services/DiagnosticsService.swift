import Foundation
import AppKit

enum DiagnosticSeverity: String, Codable, CaseIterable {
    case info = "INFO"
    case warning = "WARN"
    case error = "ERROR"
    case critical = "CRITICAL"
    
    var badgeColorName: String {
        switch self {
        case .info: return "blue"
        case .warning: return "orange"
        case .error: return "red"
        case .critical: return "purple"
        }
    }
}

struct DiagnosticEvent: Identifiable, Codable {
    var id: UUID = UUID()
    var timestamp: Date = Date()
    var vmID: UUID?
    var vmName: String
    var component: String // e.g. "Pre-Flight", "swtpm", "QEMU", "QMP", "Disk", "ISO"
    var severity: DiagnosticSeverity
    var message: String
    var rawDetail: String?
    var suggestedFix: String?
    var autoFixActionID: String? // e.g. "remove_share", "recreate_nvram", "kill_stale_tpm"
}

struct PreFlightCheckItem: Identifiable {
    var id: String
    var title: String
    var passed: Bool
    var detail: String
    var canAutoFix: Bool = false
    var fixTitle: String? = nil
}

struct RuntimeMetrics {
    var qemuPID: Int32?
    var tpmPID: Int32?
    var cpuPercent: Double = 0.0
    var memoryMB: Double = 0.0
    var qmpConnected: Bool = false
    var vmState: String = "stopped" // running, paused, internal-error, io-error, etc.
    var uptimeSeconds: Int = 0
}

@MainActor
class DiagnosticsService: ObservableObject {
    @Published var events: [DiagnosticEvent] = []
    @Published var preFlightResults: [UUID: [PreFlightCheckItem]] = [:]
    @Published var metrics: [UUID: RuntimeMetrics] = [:]
    @Published var unreadErrorCount: Int = 0
    
    let logDirURL: URL
    let globalLogFileURL: URL
    private var monitorTimer: Timer?
    private weak var backend: QEMUBackendService?
    private var startTimes: [UUID: Date] = [:]
    
    init(baseDir: URL) {
        self.logDirURL = baseDir.appendingPathComponent("diagnostics", isDirectory: true)
        self.globalLogFileURL = logDirURL.appendingPathComponent("diagnostics_events.jsonl")
        try? FileManager.default.createDirectory(at: logDirURL, withIntermediateDirectories: true)
        loadSavedEvents()
        startMetricsLoop()
    }
    
    func bind(backend: QEMUBackendService) {
        self.backend = backend
    }
    
    // MARK: - Event Logging & Known Error Pattern Analyzer
    
    func record(
        vm: VMConfig?,
        component: String,
        severity: DiagnosticSeverity,
        message: String,
        rawDetail: String? = nil,
        suggestedFix: String? = nil,
        autoFixActionID: String? = nil
    ) {
        var finalFix = suggestedFix
        var finalAutoFix = autoFixActionID
        var finalSeverity = severity
        
        // Automatic Known-Error Pattern Matching on QEMU / swtpm output
        let combined = (message + " " + (rawDetail ?? "")).lowercased()
        if finalFix == nil {
            if combined.contains("vvfat") || (combined.contains("fat:") && combined.contains("too many")) {
                finalSeverity = .error
                finalFix = "공유 폴더(Desktop 등)에 파일이 너무 많거나 용량이 커서 QEMU 가상 FAT 드라이브 한계(약 500MB)를 초과했습니다. 공유 폴더를 전용 빈 폴더로 변경하거나 제거하면 즉시 해결됩니다."
                finalAutoFix = "disable_shared_folders"
            } else if combined.contains("pflash") && (combined.contains("67108864") || combined.contains("size")) {
                finalSeverity = .error
                finalFix = "ARM64 UEFI 펌웨어/NVRAM 이미지 크기가 정확히 64MB가 아닙니다. NVRAM 초기화 및 64MB 패딩 재생성으로 해결할 수 있습니다."
                finalAutoFix = "recreate_firmware"
            } else if combined.contains("address already in use") || combined.contains("failed to bind") {
                finalSeverity = .error
                finalFix = "포트 포워딩(예: 33890) 포트가 이미 다른 프로세스에서 사용 중입니다. 이전 QEMU 프로세스를 정리하거나 포트를 변경하세요."
                finalAutoFix = "cleanup_stale_processes"
            } else if combined.contains("swtpm") && (combined.contains("socket") || combined.contains("ctrl") || combined.contains("lock")) {
                finalSeverity = .error
                finalFix = "TPM 2.0 소켓 충돌 또는 이전 swtpm 잠금 파일이 남아 있습니다. 소켓 초기화로 해결됩니다."
                finalAutoFix = "reset_tpm_socket"
            } else if combined.contains("permission denied") || combined.contains("operation not permitted") {
                finalSeverity = .error
                finalFix = "macOS 파일 접근 권한(데스크톱/다운로드 폴더 또는 ISO 파일)이 거부되었습니다. 시스템 설정 > 개인정보 보호 및 보안 > 파일 및 폴더에서 권한을 허용해 주세요."
            } else if combined.contains("hvf") && combined.contains("error") {
                finalSeverity = .critical
                finalFix = "Apple Hypervisor.framework 가속 초기화 오류입니다. CPU 코어 수나 RAM 할당량이 호스트 한계를 넘지 않았는지 확인하세요."
            }
        }
        
        let event = DiagnosticEvent(
            vmID: vm?.id,
            vmName: vm?.name ?? "System",
            component: component,
            severity: finalSeverity,
            message: message,
            rawDetail: rawDetail,
            suggestedFix: finalFix,
            autoFixActionID: finalAutoFix
        )
        
        events.insert(event, at: 0)
        if events.count > 500 {
            events.removeLast(events.count - 500)
        }
        if finalSeverity == .error || finalSeverity == .critical {
            unreadErrorCount += 1
        }
        
        persistEvent(event)
    }
    
    private func persistEvent(_ event: DiagnosticEvent) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(event),
           var line = String(data: data, encoding: .utf8) {
            line += "\n"
            if let lineData = line.data(using: .utf8) {
                if FileManager.default.fileExists(atPath: globalLogFileURL.path) {
                    if let handle = try? FileHandle(forWritingTo: globalLogFileURL) {
                        handle.seekToEndOfFile()
                        try? handle.write(contentsOf: lineData)
                        try? handle.close()
                    }
                } else {
                    try? lineData.write(to: globalLogFileURL)
                }
            }
        }
        
        // Also write human-readable latest report so AI agent or user can inspect easily
        writeLatestReportMarkdown()
    }
    
    func writeLatestReportMarkdown() {
        let reportURL = logDirURL.appendingPathComponent("latest_report.md")
        var md = "# WinOnMac 실시간 진단 리포트 (Diagnostics Report)\n"
        md += "생성 시각: \(ISO8601DateFormatter().string(from: Date()))\n\n"
        
        md += "## 최근 이벤트 (최대 30건)\n"
        for ev in events.prefix(30) {
            let ts = ISO8601DateFormatter().string(from: ev.timestamp)
            md += "- **[\(ev.severity.rawValue)]** `\(ts)` [\(ev.vmName) / \(ev.component)]: \(ev.message)\n"
            if let detail = ev.rawDetail, !detail.isEmpty {
                md += "  - 상세: `\(detail)`\n"
            }
            if let fix = ev.suggestedFix {
                md += "  - 해결 제안: \(fix)\n"
            }
        }
        try? md.write(to: reportURL, atomically: true, encoding: .utf8)
    }
    
    private func loadSavedEvents() {
        guard FileManager.default.fileExists(atPath: globalLogFileURL.path),
              let content = try? String(contentsOf: globalLogFileURL, encoding: .utf8) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let lines = content.components(separatedBy: .newlines).filter { !$0.isEmpty }
        var loaded: [DiagnosticEvent] = []
        for line in lines.suffix(200) {
            if let data = line.data(using: .utf8),
               let ev = try? decoder.decode(DiagnosticEvent.self, from: data) {
                loaded.insert(ev, at: 0)
            }
        }
        self.events = loaded
    }
    
    func clearEvents() {
        events.removeAll()
        unreadErrorCount = 0
        try? FileManager.default.removeItem(at: globalLogFileURL)
        writeLatestReportMarkdown()
    }
    
    // MARK: - 10-Point Pre-Flight Verification
    
    @discardableResult
    func runPreFlightChecks(for config: VMConfig, backend: QEMUBackendService) -> [PreFlightCheckItem] {
        var checks: [PreFlightCheckItem] = []
        let fm = FileManager.default
        
        // 1. QEMU Binary check
        let qemuBin = backend.findExecutable(config.architecture.qemuBinaryName)
        checks.append(PreFlightCheckItem(
            id: "qemu_bin",
            title: "QEMU 하이퍼바이저 실행 파일 (\(config.architecture.qemuBinaryName))",
            passed: qemuBin != nil,
            detail: qemuBin ?? "찾을 수 없음 (/opt/homebrew/bin 확인 필요)"
        ))
        
        // 2. swtpm Binary check
        if config.enableTPM {
            let swtpmBin = backend.findExecutable("swtpm")
            checks.append(PreFlightCheckItem(
                id: "swtpm_bin",
                title: "TPM 2.0 에뮬레이터 (swtpm)",
                passed: swtpmBin != nil,
                detail: swtpmBin ?? "swtpm 미설치 (Windows 11 설치에 필수)"
            ))
        }
        
        // 3. Host RAM availability check (Safe cap: 50% of host RAM when host has <= 16GB)
        let totalHostRAMMB = Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024))
        let maxRecommendedMB = totalHostRAMMB <= 16384 ? 4096 : (totalHostRAMMB - 6144)
        let ramSafe = config.memoryMB <= maxRecommendedMB
        checks.append(PreFlightCheckItem(
            id: "host_ram",
            title: "메모리(RAM) 할당 안정성 검사 (16GB Mac 보호)",
            passed: ramSafe,
            detail: "할당: \(config.memoryMB)MB / 권장 최대: \(maxRecommendedMB)MB (맥 전체: \(totalHostRAMMB)MB)",
            canAutoFix: !ramSafe,
            fixTitle: "안전한 용량(4GB)으로 자동 조정"
        ))
        
        // 4. Host Free Disk Space check
        let freeGB = getFreeDiskSpaceGB(path: config.vmDirectoryPath)
        let diskSafe = freeGB >= 15
        checks.append(PreFlightCheckItem(
            id: "host_disk",
            title: "Mac 여유 저장공간 검사",
            passed: diskSafe,
            detail: "현재 여유 공간: 약 \(freeGB) GB (최소 15GB 권장)"
        ))
        
        // 5. UEFI Firmware & NVRAM 64MB exact size check
        if config.enableUEFI {
            let codeSize = (try? fm.attributesOfItem(atPath: config.efiCodePath)[.size] as? Int) ?? 0
            let nvramSize = (try? fm.attributesOfItem(atPath: config.nvramPath)[.size] as? Int) ?? 0
            let expectedSize = 67_108_864 // 64MB
            let firmwareReady = (codeSize == expectedSize && nvramSize == expectedSize)
            checks.append(PreFlightCheckItem(
                id: "uefi_pflash",
                title: "UEFI 펌웨어 및 NVRAM 규격 (64MB PFlash)",
                passed: firmwareReady,
                detail: firmwareReady ? "정상 (64MB 검증 완료)" : "부팅 시 자동 생성/패딩 예정 (현재: \(codeSize / (1024*1024))MB / \(nvramSize / (1024*1024))MB)",
                canAutoFix: !firmwareReady,
                fixTitle: "지금 즉시 64MB 펌웨어 생성 및 검증"
            ))
        }
        
        // 6. Windows ISO Verification (existence, size, unreadable/incomplete download check)
        if let iso = config.isoPath, !iso.isEmpty {
            let exists = fm.fileExists(atPath: iso)
            let readable = fm.isReadableFile(atPath: iso)
            let sizeBytes = (try? fm.attributesOfItem(atPath: iso)[.size] as? Int64) ?? 0
            let sizeGB = Double(sizeBytes) / (1024 * 1024 * 1024)
            let isCompleteISO = exists && readable && sizeBytes > 500_000_000 // > 500MB
            checks.append(PreFlightCheckItem(
                id: "win_iso",
                title: "Windows 설치 ISO 파일 무결성 검사",
                passed: isCompleteISO,
                detail: exists
                    ? String(format: "%@ (크기: %.2f GB, 읽기 권한: %@)", (iso as NSString).lastPathComponent, sizeGB, readable ? "정상" : "거부됨")
                    : "지정된 ISO 파일을 찾을 수 없습니다: \(iso)"
            ))
        } else {
            let hasDisk = fm.fileExists(atPath: config.diskImagePath)
            checks.append(PreFlightCheckItem(
                id: "win_iso",
                title: "Windows 설치 ISO 상태",
                passed: false,
                detail: hasDisk ? "ISO 미지정 (이미 Windows가 설치된 경우 정상 부팅, 미설치 시 UEFI 셸 진입)" : "설치 ISO 파일이 아직 연결되지 않았습니다 (다운로드 완료 후 연결 필요)"
            ))
        }
        
        // 7. Shared Folder VVFAT Overflow Check (Critical QEMU trap!)
        if let firstShare = config.sharedFolders.first {
            let folderSizeMB = estimateDirectorySizeMB(path: firstShare.hostPath, maxLimitMB: 480)
            let vvfatSafe = folderSizeMB < 480
            checks.append(PreFlightCheckItem(
                id: "shared_folder_vvfat",
                title: "공유 폴더(VVFAT) 용량 초과 방지 검사",
                passed: vvfatSafe,
                detail: vvfatSafe
                    ? "안전 (\(firstShare.name): 약 \(folderSizeMB)MB < 500MB 한계)"
                    : "경고: '\(firstShare.name)' 폴더가 480MB를 초과하여 QEMU VVFAT 부팅 에러를 유발할 수 있습니다!",
                canAutoFix: !vvfatSafe,
                fixTitle: "전용 빈 공유 폴더(WinOnMac Share)로 안전하게 전환"
            ))
        }
        
        // 8. Port Forwarding Conflict Check
        var portConflicts: [Int] = []
        for rule in config.portForwards {
            if isTCPPortInUse(port: UInt16(rule.hostPort)) && backend.runningProcesses[config.id] == nil {
                portConflicts.append(rule.hostPort)
            }
        }
        checks.append(PreFlightCheckItem(
            id: "port_check",
            title: "네트워크 포트 포워딩 충돌 검사",
            passed: portConflicts.isEmpty,
            detail: portConflicts.isEmpty
                ? "정상 (모든 포트 사용 가능)"
                : "충돌 감지됨: 포트 \(portConflicts.map(String.init).joined(separator: ", ")) 이미 사용 중",
            canAutoFix: !portConflicts.isEmpty,
            fixTitle: "충돌하는 포트를 대체 포트로 자동 변경"
        ))
        
        preFlightResults[config.id] = checks
        return checks
    }
    
    // MARK: - Live Process & QMP Telemetry Loop
    
    func notifyVMStarted(vmID: UUID, qemuPID: Int32?, tpmPID: Int32?) {
        startTimes[vmID] = Date()
        metrics[vmID] = RuntimeMetrics(
            qemuPID: qemuPID,
            tpmPID: tpmPID,
            cpuPercent: 0.0,
            memoryMB: 0.0,
            qmpConnected: false,
            vmState: "running",
            uptimeSeconds: 0
        )
    }
    
    func notifyVMStopped(vmID: UUID) {
        startTimes.removeValue(forKey: vmID)
        metrics[vmID] = RuntimeMetrics()
    }
    
    private func startMetricsLoop() {
        monitorTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pollMetrics()
            }
        }
    }
    
    private func pollMetrics() {
        guard let backend = backend else { return }
        for (vmID, proc) in backend.runningProcesses {
            guard proc.isRunning else { continue }
            let pid = proc.processIdentifier
            let tpmPid = backend.tpmProcesses[vmID]?.processIdentifier
            let (cpu, rssMB) = sampleProcessStats(pid: pid)
            let uptime = Int(Date().timeIntervalSince(startTimes[vmID] ?? Date()))
            
            var current = metrics[vmID] ?? RuntimeMetrics()
            current.qemuPID = pid
            current.tpmPID = tpmPid
            current.cpuPercent = cpu
            current.memoryMB = rssMB
            current.uptimeSeconds = uptime
            current.vmState = "running"
            metrics[vmID] = current
        }
    }
    
    private func sampleProcessStats(pid: Int32) -> (Double, Double) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-p", "\(pid)", "-o", "%cpu=,rss="]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()
        do {
            try task.run()
            task.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            if let str = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) {
                let parts = str.split(whereSeparator: { $0.isWhitespace })
                if parts.count >= 2 {
                    let cpu = Double(parts[0]) ?? 0.0
                    let rssKB = Double(parts[1]) ?? 0.0
                    return (cpu, rssKB / 1024.0)
                }
            }
        } catch {}
        return (0.0, 0.0)
    }
    
    // MARK: - Helpers
    
    private func getFreeDiskSpaceGB(path: String) -> Int {
        let checkPath = FileManager.default.fileExists(atPath: path) ? path : NSHomeDirectory()
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: checkPath),
           let freeBytes = attrs[.systemFreeSize] as? Int64 {
            return Int(freeBytes / (1024 * 1024 * 1024))
        }
        return 50
    }
    
    private func estimateDirectorySizeMB(path: String, maxLimitMB: Int) -> Int {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: URL(fileURLWithPath: path), includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) else {
            return 0
        }
        var totalBytes: Int64 = 0
        let maxBytes = Int64(maxLimitMB) * 1024 * 1024
        var fileCount = 0
        for case let fileURL as URL in enumerator {
            fileCount += 1
            if fileCount > 2500 {
                return maxLimitMB + 10 // Too many files for VVFAT
            }
            if let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey]),
               let sz = vals.fileSize {
                totalBytes += Int64(sz)
                if totalBytes > maxBytes {
                    return Int(totalBytes / (1024 * 1024))
                }
            }
        }
        return Int(totalBytes / (1024 * 1024))
    }
    
    private func isTCPPortInUse(port: UInt16) -> Bool {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return false }
        defer { close(sock) }
        
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return bindResult != 0
    }
}
