import Foundation

/// Universal macOS Host Hardware Profiler (Apple Silicon & Intel, 8GB to 128GB+ RAM)
enum HostHardwareProfile {
    static var isAppleSilicon: Bool {
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }
    
    static var totalMemoryMB: Int {
        Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024))
    }
    
    static var totalCPUCores: Int {
        max(2, ProcessInfo.processInfo.activeProcessorCount)
    }
    
    /// Recommended default VM CPU cores (50% of host cores, clamped between 2 and 8)
    static var recommendedCores: Int {
        let half = max(2, (totalCPUCores / 2) & ~1)
        return min(8, half)
    }
    
    /// Maximum safe CPU cores selectable for a VM
    static var maxSafeCores: Int {
        max(2, totalCPUCores)
    }
    
    /// Recommended default VM RAM based on host physical memory
    static var recommendedMemoryMB: Int {
        if totalMemoryMB <= 8192 {
            return 3072
        } else if totalMemoryMB <= 16384 {
            return 4096
        } else if totalMemoryMB <= 24576 {
            return 6144
        } else {
            return 8192
        }
    }
    
    /// Maximum safe VM RAM that avoids macOS swap thrashing
    static var maxSafeMemoryMB: Int {
        if totalMemoryMB <= 8192 {
            return 4096
        } else if totalMemoryMB <= 16384 {
            return 8192
        } else {
            return max(8192, totalMemoryMB - 6144)
        }
    }
    
    /// Selectable RAM options tailored to the host Mac
    static var memoryOptionsMB: [Int] {
        let candidates = [3072, 4096, 6144, 8192, 12288, 16384, 24576, 32768]
        let filtered = candidates.filter { $0 <= maxSafeMemoryMB }
        return filtered.isEmpty ? [4096] : filtered
    }
    
    static var resolutionPresets: [(id: String, label: String, width: Int, height: Int)] { [
        ("1280x800", String(localized: "1280 × 800 (16:10 경량·고속)"), 1280, 800),
        ("1440x900", String(localized: "1440 × 900 (MacBook 16:10 표준)"), 1440, 900),
        ("1680x1050", String(localized: "1680 × 1050 (대화면 16:10)"), 1680, 1050),
        ("1920x1080", String(localized: "1920 × 1080 (Full HD 16:9 모니터)"), 1920, 1080)
    ] }
}

enum VMStatus: String, Codable, CaseIterable {
    case stopped = "정지됨"
    case starting = "시작 중..."
    case running = "실행 중"
    case paused = "일시 정지됨"
    case error = "오류"
    
    var iconName: String {
        switch self {
        case .stopped: return "stop.circle.fill"
        case .starting: return "hourglass.circle.fill"
        case .running: return "play.circle.fill"
        case .paused: return "pause.circle.fill"
        case .error: return "exclamationmark.triangle.fill"
        }
    }
}

enum VMArchitecture: String, Codable, CaseIterable, Identifiable {
    case arm64 = "ARM64 (Apple Silicon 가속 - HVF)"
    case x86_64 = "x86_64 (Intel 호환 / 멀티코어 에뮬레이션)"
    
    var id: String { rawValue }

    /// rawValue is persisted in vms.json, so the on-screen name lives here instead
    var displayName: String {
        switch self {
        case .arm64: return String(localized: "ARM64 (Apple Silicon 가속 - HVF)")
        case .x86_64: return String(localized: "x86_64 (Intel 호환 / 멀티코어 에뮬레이션)")
        }
    }
    
    var qemuBinaryName: String {
        switch self {
        case .arm64: return "qemu-system-aarch64"
        case .x86_64: return "qemu-system-x86_64"
        }
    }
    
    /// Uses native Apple Hypervisor.framework (HVF) whenever guest architecture matches host Mac architecture
    var usesNativeHVF: Bool {
        switch self {
        case .arm64: return HostHardwareProfile.isAppleSilicon
        case .x86_64: return !HostHardwareProfile.isAppleSilicon
        }
    }
}

enum NetworkMode: String, Codable, CaseIterable, Identifiable {
    case sharedNAT = "공유 네트워크 (NAT)"
    case isolated = "호스트 전용 / 격리됨"
    
    var id: String { rawValue }
}

struct SharedFolder: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var name: String
    var hostPath: String
    var readOnly: Bool = false
}

struct PortForwardRule: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var name: String
    var `protocol`: String = "tcp"
    var hostPort: Int
    var guestPort: Int
}

struct VMConfig: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var name: String
    var osVersion: String
    var architecture: VMArchitecture = HostHardwareProfile.isAppleSilicon ? .arm64 : .x86_64
    var cpuCores: Int = HostHardwareProfile.recommendedCores
    var memoryMB: Int = HostHardwareProfile.recommendedMemoryMB
    var diskSizeGB: Int = 64
    var displayResolution: String = "1440x900"
    
    // Paths
    var vmDirectoryPath: String
    var isoPath: String?
    var virtioIsoPath: String?
    
    // Features
    var enableTPM: Bool = true
    var enableUEFI: Bool = true
    var enableClipboardSharing: Bool = true
    var enableAudio: Bool = true
    var networkMode: NetworkMode = .sharedNAT
    var sharedFolders: [SharedFolder] = []
    var portForwards: [PortForwardRule] = [
        PortForwardRule(name: "RDP (원격 데스크톱)", protocol: "tcp", hostPort: 33890, guestPort: 3389)
    ]
    var customQemuArgs: String = ""
    var createdAt: Date = Date()
    var lastRunAt: Date?
    
    var displayDimensions: (width: Int, height: Int) {
        let parts = displayResolution.lowercased().split(separator: "x").compactMap { Int($0) }
        if parts.count == 2, parts[0] >= 800, parts[1] >= 600 {
            return (parts[0], parts[1])
        }
        return (1440, 900)
    }
    
    var diskImagePath: String {
        (vmDirectoryPath as NSString).appendingPathComponent("disk.qcow2")
    }
    
    var efiCodePath: String {
        (vmDirectoryPath as NSString).appendingPathComponent("efi_code.fd")
    }
    
    var nvramPath: String {
        (vmDirectoryPath as NSString).appendingPathComponent("nvram.fd")
    }
    
    var tpmDirPath: String {
        (vmDirectoryPath as NSString).appendingPathComponent("tpm")
    }
    
    var tpmSocketPath: String {
        "/tmp/winonmac-\(id.uuidString.prefix(8))-swtpm.sock"
    }
    
    var qmpSocketPath: String {
        "/tmp/winonmac-\(id.uuidString.prefix(8))-qmp.sock"
    }
    
    var diskUsageBytes: Int64 {
        (try? FileManager.default.attributesOfItem(atPath: diskImagePath)[.size] as? Int64) ?? 0
    }
    
    var diskUsageGBString: String {
        let gb = Double(diskUsageBytes) / (1024 * 1024 * 1024)
        return String(format: "%.1f GB", gb)
    }
    
    var isOSInstalled: Bool {
        diskUsageBytes > 1_500_000_000
    }
    
    enum CodingKeys: String, CodingKey {
        case id, name, osVersion, architecture, cpuCores, memoryMB, diskSizeGB, displayResolution
        case vmDirectoryPath, isoPath, virtioIsoPath
        case enableTPM, enableUEFI, enableClipboardSharing, enableAudio, networkMode
        case sharedFolders, portForwards, customQemuArgs, createdAt, lastRunAt
    }
    
    init(
        id: UUID = UUID(),
        name: String,
        osVersion: String,
        architecture: VMArchitecture = HostHardwareProfile.isAppleSilicon ? .arm64 : .x86_64,
        cpuCores: Int = HostHardwareProfile.recommendedCores,
        memoryMB: Int = HostHardwareProfile.recommendedMemoryMB,
        diskSizeGB: Int = 64,
        displayResolution: String = "1440x900",
        vmDirectoryPath: String,
        isoPath: String? = nil,
        virtioIsoPath: String? = nil,
        enableTPM: Bool = true,
        enableUEFI: Bool = true,
        enableClipboardSharing: Bool = true,
        enableAudio: Bool = true,
        networkMode: NetworkMode = .sharedNAT,
        sharedFolders: [SharedFolder] = [],
        portForwards: [PortForwardRule] = [PortForwardRule(name: "RDP (원격 데스크톱)", protocol: "tcp", hostPort: 33890, guestPort: 3389)],
        customQemuArgs: String = "",
        createdAt: Date = Date(),
        lastRunAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.osVersion = osVersion
        self.architecture = architecture
        self.cpuCores = cpuCores
        self.memoryMB = memoryMB
        self.diskSizeGB = diskSizeGB
        self.displayResolution = displayResolution
        self.vmDirectoryPath = vmDirectoryPath
        self.isoPath = isoPath
        self.virtioIsoPath = virtioIsoPath
        self.enableTPM = enableTPM
        self.enableUEFI = enableUEFI
        self.enableClipboardSharing = enableClipboardSharing
        self.enableAudio = enableAudio
        self.networkMode = networkMode
        self.sharedFolders = sharedFolders
        self.portForwards = portForwards
        self.customQemuArgs = customQemuArgs
        self.createdAt = createdAt
        self.lastRunAt = lastRunAt
    }
    
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        osVersion = try c.decode(String.self, forKey: .osVersion)
        // Backward-compatible architecture decode
        if let rawArch = try? c.decode(String.self, forKey: .architecture) {
            architecture = rawArch.contains("x86_64") ? .x86_64 : .arm64
        } else {
            architecture = HostHardwareProfile.isAppleSilicon ? .arm64 : .x86_64
        }
        cpuCores = try c.decodeIfPresent(Int.self, forKey: .cpuCores) ?? HostHardwareProfile.recommendedCores
        memoryMB = try c.decodeIfPresent(Int.self, forKey: .memoryMB) ?? HostHardwareProfile.recommendedMemoryMB
        diskSizeGB = try c.decodeIfPresent(Int.self, forKey: .diskSizeGB) ?? 64
        displayResolution = try c.decodeIfPresent(String.self, forKey: .displayResolution) ?? "1440x900"
        vmDirectoryPath = try c.decode(String.self, forKey: .vmDirectoryPath)
        isoPath = try c.decodeIfPresent(String.self, forKey: .isoPath)
        virtioIsoPath = try c.decodeIfPresent(String.self, forKey: .virtioIsoPath)
        enableTPM = try c.decodeIfPresent(Bool.self, forKey: .enableTPM) ?? true
        enableUEFI = try c.decodeIfPresent(Bool.self, forKey: .enableUEFI) ?? true
        enableClipboardSharing = try c.decodeIfPresent(Bool.self, forKey: .enableClipboardSharing) ?? true
        enableAudio = try c.decodeIfPresent(Bool.self, forKey: .enableAudio) ?? true
        networkMode = try c.decodeIfPresent(NetworkMode.self, forKey: .networkMode) ?? .sharedNAT
        sharedFolders = try c.decodeIfPresent([SharedFolder].self, forKey: .sharedFolders) ?? []
        portForwards = try c.decodeIfPresent([PortForwardRule].self, forKey: .portForwards) ?? [
            PortForwardRule(name: "RDP (원격 데스크톱)", protocol: "tcp", hostPort: 33890, guestPort: 3389)
        ]
        customQemuArgs = try c.decodeIfPresent(String.self, forKey: .customQemuArgs) ?? ""
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        lastRunAt = try c.decodeIfPresent(Date.self, forKey: .lastRunAt)
    }
}
