import Foundation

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
    case x86_64 = "x86_64 (Intel 에뮬레이션 - TCG)"
    
    var id: String { rawValue }
    
    var qemuBinaryName: String {
        switch self {
        case .arm64: return "qemu-system-aarch64"
        case .x86_64: return "qemu-system-x86_64"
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
    var `protocol`: String = "tcp" // tcp or udp
    var hostPort: Int
    var guestPort: Int
}

struct VMConfig: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var name: String
    var osVersion: String // e.g. "Windows 11 Pro", "Windows 10"
    var architecture: VMArchitecture = .arm64
    var cpuCores: Int = 4
    var memoryMB: Int = 4096
    var diskSizeGB: Int = 64
    
    // Paths
    var vmDirectoryPath: String
    var isoPath: String?
    var virtioIsoPath: String?
    
    // Features (Parallels-like)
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
    
    /// Automatically detects whether Windows is already installed on the virtual NVMe disk (> 1.5 GB allocated)
    var isOSInstalled: Bool {
        diskUsageBytes > 1_500_000_000
    }
}
