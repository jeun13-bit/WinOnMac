import Foundation
import AppKit
import Darwin

enum DiagnosticSeverity: String, Codable, CaseIterable {
    case info = "INFO"
    case warning = "WARN"
    case error = "ERROR"
    case critical = "CRITICAL"
}

struct DiagnosticEvent: Identifiable, Codable {
    var id: UUID = UUID()
    var timestamp: Date = Date()
    var vmID: UUID?
    var vmName: String
    var component: String
    var severity: DiagnosticSeverity
    var message: String
    var rawDetail: String?
    var suggestedFix: String?
    var autoFixActionID: String?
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
    var vmState: String = "stopped"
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
    private var prevCPUSamples: [Int32: (wallTime: TimeInterval, cpuNs: UInt64)] = [:]
    
    private static let timebaseNumer: UInt64 = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return UInt64(max(1, info.numer))
    }()
    private static let timebaseDenom: UInt64 = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return UInt64(max(1, info.denom))
    }()
    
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
        
        let combined = (message + " " + (rawDetail ?? "")).lowercased()
        if finalFix == nil {
            if combined.contains("vvfat") || (combined.contains("fat:") && combined.contains("too many")) {
                finalSeverity = .error
                finalFix = String(localized: "공유 폴더에 파일이 너무 많거나 용량이 커서 QEMU 가상 FAT 드라이브 한계(약 500MB)를 초과했습니다. 전용 공유 폴더로 전환하면 해결됩니다.")
                finalAutoFix = "disable_shared_folders"
            } else if combined.contains("pflash") && (combined.contains("67108864") || combined.contains("size")) {
                finalSeverity = .error
                finalFix = String(localized: "ARM64 UEFI 펌웨어/NVRAM 이미지 크기가 정확히 64MB가 아닙니다. NVRAM 초기화 및 64MB 패딩 재생성으로 해결할 수 있습니다.")
                finalAutoFix = "recreate_firmware"
            } else if combined.contains("address already in use") || combined.contains("failed to bind") {
                finalSeverity = .error
                finalFix = String(localized: "포트 포워딩 포트가 이미 다른 프로세스에서 사용 중입니다. 대체 포트로 자동 변경할 수 있습니다.")
                finalAutoFix = "cleanup_stale_processes"
            } else if combined.contains("swtpm") && (combined.contains("socket") || combined.contains("ctrl") || combined.contains("lock")) {
                finalSeverity = .error
                finalFix = String(localized: "TPM 2.0 소켓 충돌 또는 잠금 파일이 남아 있습니다. 소켓 초기화로 해결됩니다.")
                finalAutoFix = "reset_tpm_socket"
            } else if combined.contains("permission denied") || combined.contains("operation not permitted") {
                finalSeverity = .error
                finalFix = String(localized: "macOS 파일 접근 권한이 거부되었습니다. 시스템 설정 > 개인정보 보호 및 보안 > 파일 및 폴더에서 권한을 허용해 주세요.")
            } else if combined.contains("hvf") && combined.contains("error") {
                finalSeverity = .critical
                finalFix = String(localized: "Apple Hypervisor.framework 가속 초기화 오류입니다. CPU 코어 수나 RAM 할당량을 권장 범위로 조정하세요.")
                finalAutoFix = "host_ram"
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
        if events.count > 250 {
            events.removeLast(events.count - 250)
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
        if event.severity == .error || event.severity == .critical {
            writeLatestReportMarkdown()
        }
    }
    
    func writeLatestReportMarkdown() {
        let reportURL = logDirURL.appendingPathComponent("latest_report.md")
        let fmt = ISO8601DateFormatter()
        var md = "# WinOnMac 실시간 진단 리포트\n생성 시각: \(fmt.string(from: Date()))\n\n## 최근 이벤트 (최대 30건)\n"
        for ev in events.prefix(30) {
            md += "- **[\(ev.severity.rawValue)]** `\(fmt.string(from: ev.timestamp))` [\(ev.vmName) / \(ev.component)]: \(ev.message)\n"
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
        for line in lines.suffix(150) {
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
    
    // MARK: - Universal Pre-Flight Verification
    
    @discardableResult
    func runPreFlightChecks(for config: VMConfig, backend: QEMUBackendService) -> [PreFlightCheckItem] {
        var checks: [PreFlightCheckItem] = []
        let fm = FileManager.default
        
        let qemuBin = backend.findExecutable(config.architecture.qemuBinaryName)
        checks.append(PreFlightCheckItem(
            id: "qemu_bin",
            title: String(localized: "QEMU 하이퍼바이저 실행 파일 (\(config.architecture.qemuBinaryName))"),
            passed: qemuBin != nil,
            detail: qemuBin ?? String(localized: "찾을 수 없음 (Homebrew 또는 번들 경로 확인 필요)")
        ))
        
        if config.enableTPM && config.architecture == .x86_64 {
            let swtpmBin = backend.findExecutable("swtpm")
            checks.append(PreFlightCheckItem(
                id: "swtpm_bin",
                title: String(localized: "TPM 2.0 에뮬레이터 (swtpm)"),
                passed: swtpmBin != nil,
                detail: swtpmBin ?? String(localized: "swtpm 미설치")
            ))
        }
        
        let totalHostRAMMB = HostHardwareProfile.totalMemoryMB
        let maxRecommendedMB = HostHardwareProfile.maxSafeMemoryMB
        let ramSafe = config.memoryMB <= maxRecommendedMB
        checks.append(PreFlightCheckItem(
            id: "host_ram",
            title: String(localized: "메모리(RAM) 할당 안정성 검사 (\(totalHostRAMMB / 1024)GB Mac 보호)"),
            passed: ramSafe,
            detail: String(localized: "할당: \(config.memoryMB)MB / 안전 상한: \(maxRecommendedMB)MB (호스트 전체: \(totalHostRAMMB)MB)"),
            canAutoFix: !ramSafe,
            fixTitle: String(localized: "권장 용량(\(HostHardwareProfile.recommendedMemoryMB)MB)으로 자동 조정")
        ))
        
        let freeGB = getFreeDiskSpaceGB(path: config.vmDirectoryPath)
        checks.append(PreFlightCheckItem(
            id: "host_disk",
            title: String(localized: "Mac 여유 저장공간 검사"),
            passed: freeGB >= 15,
            detail: String(localized: "현재 여유 공간: 약 \(freeGB) GB (최소 15GB 권장)")
        ))
        
        if config.enableUEFI && config.architecture == .arm64 {
            let codeSize = (try? fm.attributesOfItem(atPath: config.efiCodePath)[.size] as? Int) ?? 0
            let nvramSize = (try? fm.attributesOfItem(atPath: config.nvramPath)[.size] as? Int) ?? 0
            let expectedSize = 67_108_864
            let firmwareReady = (codeSize == expectedSize && nvramSize == expectedSize)
            checks.append(PreFlightCheckItem(
                id: "uefi_pflash",
                title: String(localized: "UEFI 펌웨어 및 NVRAM 규격 (64MB PFlash)"),
                passed: firmwareReady,
                detail: firmwareReady ? String(localized: "정상 (64MB 검증 완료)") : String(localized: "부팅 시 자동 생성 예정"),
                canAutoFix: !firmwareReady,
                fixTitle: String(localized: "지금 즉시 64MB 펌웨어 생성")
            ))
        }
        
        if let firstShare = config.sharedFolders.first {
            let folderSizeMB = estimateDirectorySizeMB(path: firstShare.hostPath, maxLimitMB: 480)
            let vvfatSafe = folderSizeMB < 480
            checks.append(PreFlightCheckItem(
                id: "shared_folder_vvfat",
                title: String(localized: "공유 폴더(VVFAT) 용량 초과 방지 검사"),
                passed: vvfatSafe,
                detail: vvfatSafe
                    ? String(localized: "안전 (\(firstShare.name): 약 \(folderSizeMB)MB < 500MB 한계)")
                    : String(localized: "경고: '\(firstShare.name)' 폴더가 480MB를 초과하여 VVFAT 부팅 에러를 유발할 수 있습니다."),
                canAutoFix: !vvfatSafe,
                fixTitle: String(localized: "전용 빈 공유 폴더로 전환")
            ))
        }
        
        var portConflicts: [Int] = []
        for rule in config.portForwards {
            if isTCPPortInUse(port: UInt16(rule.hostPort)) && backend.runningProcesses[config.id] == nil {
                portConflicts.append(rule.hostPort)
            }
        }
        checks.append(PreFlightCheckItem(
            id: "port_check",
            title: String(localized: "네트워크 포트 포워딩 충돌 검사"),
            passed: portConflicts.isEmpty,
            detail: portConflicts.isEmpty
                ? String(localized: "정상 (모든 포트 사용 가능)")
                : String(localized: "충돌 감지됨: 포트 \(portConflicts.map(String.init).joined(separator: ", "))"),
            canAutoFix: !portConflicts.isEmpty,
            fixTitle: String(localized: "대체 포트로 자동 변경")
        ))
        
        preFlightResults[config.id] = checks
        return checks
    }
    
    // MARK: - Zero-Fork Kernel Telemetry (Darwin proc_pidinfo)
    
    func notifyVMStarted(vmID: UUID, qemuPID: Int32?, tpmPID: Int32?) {
        startTimes[vmID] = Date()
        metrics[vmID] = RuntimeMetrics(
            qemuPID: qemuPID,
            tpmPID: tpmPID,
            cpuPercent: 0.0,
            memoryMB: 0.0,
            qmpConnected: true,
            vmState: "running",
            uptimeSeconds: 0
        )
    }
    
    func notifyVMStopped(vmID: UUID) {
        if let pid = metrics[vmID]?.qemuPID {
            prevCPUSamples.removeValue(forKey: pid)
        }
        startTimes.removeValue(forKey: vmID)
        metrics[vmID] = RuntimeMetrics()
    }
    
    private func startMetricsLoop() {
        monitorTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pollMetrics()
            }
        }
    }
    
    private func pollMetrics() {
        guard let backend = backend else { return }
        for (vmID, status) in backend.vmStatuses where status == .running || status == .paused {
            let pid = backend.runningProcesses[vmID]?.processIdentifier ?? metrics[vmID]?.qemuPID
            guard let validPID = pid, kill(validPID, 0) == 0 else { continue }
            
            let (cpu, rssMB) = sampleKernelTaskInfo(pid: validPID)
            let uptime = Int(Date().timeIntervalSince(startTimes[vmID] ?? Date()))
            
            var current = metrics[vmID] ?? RuntimeMetrics()
            current.qemuPID = validPID
            current.tpmPID = backend.tpmProcesses[vmID]?.processIdentifier
            current.cpuPercent = status == .paused ? 0.0 : cpu
            current.memoryMB = rssMB
            current.uptimeSeconds = uptime
            current.vmState = status == .paused ? "paused" : "running"
            metrics[vmID] = current
        }
    }
    
    /// Direct XNU kernel call via proc_pidinfo — 0 process forks, 0 pipes, ~10µs execution time
    private func sampleKernelTaskInfo(pid: Int32) -> (Double, Double) {
        var taskInfo = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.stride)
        let ret = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &taskInfo, size)
        guard ret == size else { return (0.0, 0.0) }
        
        let rssMB = Double(taskInfo.pti_resident_size) / (1024.0 * 1024.0)
        let totalMachTime = taskInfo.pti_total_user &+ taskInfo.pti_total_system
        let totalNs = (totalMachTime &* Self.timebaseNumer) / Self.timebaseDenom
        let now = ProcessInfo.processInfo.systemUptime
        
        var cpuPercent = 0.0
        if let prev = prevCPUSamples[pid] {
            let dt = now - prev.wallTime
            if dt > 0.1 && totalNs >= prev.cpuNs {
                let dCpuSec = Double(totalNs - prev.cpuNs) / 1_000_000_000.0
                cpuPercent = (dCpuSec / dt) * 100.0
            }
        }
        prevCPUSamples[pid] = (wallTime: now, cpuNs: totalNs)
        return (cpuPercent, rssMB)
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
                return maxLimitMB + 10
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
