import Foundation
import SwiftUI

@MainActor
class VMStore: ObservableObject {
    @Published var vms: [VMConfig] = []
    @Published var selectedVMID: UUID?
    
    let backend: QEMUBackendService
    private let configFileURL: URL
    
    init(backend: QEMUBackendService) {
        self.backend = backend
        self.configFileURL = backend.baseStorageDir.appendingPathComponent("vms_config.json")
        loadVMs()
        
        if vms.isEmpty {
            createDefaultWindows11VM()
        }
        if selectedVMID == nil {
            selectedVMID = vms.first?.id
        }
    }
    
    var selectedVM: VMConfig? {
        get {
            guard let id = selectedVMID else { return nil }
            return vms.first(where: { $0.id == id })
        }
        set {
            if let newValue = newValue, let idx = vms.firstIndex(where: { $0.id == newValue.id }) {
                vms[idx] = newValue
                saveVMs()
            }
        }
    }
    
    func loadVMs() {
        guard FileManager.default.fileExists(atPath: configFileURL.path) else { return }
        do {
            let data = try Data(contentsOf: configFileURL)
            var decoded = try JSONDecoder().decode([VMConfig].self, from: data)
            var migrated = false
            for i in decoded.indices {
                if decoded[i].vmDirectoryPath.contains("/Documents/WinOnMac VMs/") {
                    decoded[i].vmDirectoryPath = decoded[i].vmDirectoryPath.replacingOccurrences(of: "/Documents/WinOnMac VMs/", with: "/WinOnMac VMs/")
                    migrated = true
                }
                for sIdx in decoded[i].sharedFolders.indices {
                    if decoded[i].sharedFolders[sIdx].hostPath.contains("/Documents/WinOnMac VMs/") {
                        decoded[i].sharedFolders[sIdx].hostPath = decoded[i].sharedFolders[sIdx].hostPath.replacingOccurrences(of: "/Documents/WinOnMac VMs/", with: "/WinOnMac VMs/")
                        migrated = true
                    }
                }
                if let first = decoded[i].sharedFolders.first, first.name == "Mac Desktop" || first.hostPath.hasSuffix("/Desktop") {
                    let safeShareDir = (decoded[i].vmDirectoryPath as NSString).appendingPathComponent("SharedWithWindows")
                    try? FileManager.default.createDirectory(atPath: safeShareDir, withIntermediateDirectories: true)
                    decoded[i].sharedFolders = [SharedFolder(name: "WinOnMac 공유폴더", hostPath: safeShareDir, readOnly: false)]
                    migrated = true
                }
                if decoded[i].memoryMB > HostHardwareProfile.maxSafeMemoryMB {
                    decoded[i].memoryMB = HostHardwareProfile.recommendedMemoryMB
                    migrated = true
                }
                if decoded[i].cpuCores > HostHardwareProfile.maxSafeCores {
                    decoded[i].cpuCores = HostHardwareProfile.recommendedCores
                    migrated = true
                }
            }
            self.vms = decoded
            if migrated {
                saveVMs()
            }
        } catch {
            print("Failed to load VMs config: \(error)")
        }
    }
    
    func saveVMs() {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(vms)
            try data.write(to: configFileURL)
        } catch {
            print("Failed to save VMs config: \(error)")
        }
    }
    
    func createDefaultWindows11VM() {
        let vmID = UUID()
        let vmDir = backend.baseStorageDir.appendingPathComponent(vmID.uuidString, isDirectory: true).path
        let safeShareDir = (vmDir as NSString).appendingPathComponent("SharedWithWindows")
        try? FileManager.default.createDirectory(atPath: safeShareDir, withIntermediateDirectories: true)
        
        let isARM = HostHardwareProfile.isAppleSilicon
        let defaultVM = VMConfig(
            id: vmID,
            name: isARM ? "Windows 11 Pro (Apple Silicon)" : "Windows 11 Pro (Intel Mac)",
            osVersion: isARM ? "Windows 11 ARM64" : "Windows 11 x64",
            architecture: isARM ? .arm64 : .x86_64,
            cpuCores: HostHardwareProfile.recommendedCores,
            memoryMB: HostHardwareProfile.recommendedMemoryMB,
            diskSizeGB: 64,
            displayResolution: "1440x900",
            vmDirectoryPath: vmDir,
            sharedFolders: [SharedFolder(name: "WinOnMac 공유폴더", hostPath: safeShareDir, readOnly: false)]
        )
        
        vms.append(defaultVM)
        selectedVMID = defaultVM.id
        saveVMs()
    }
    
    func addVM(_ config: VMConfig) {
        vms.append(config)
        selectedVMID = config.id
        saveVMs()
    }
    
    func updateVM(_ config: VMConfig) {
        if let idx = vms.firstIndex(where: { $0.id == config.id }) {
            vms[idx] = config
            saveVMs()
        }
    }
    
    func deleteVM(_ id: UUID, removeFiles: Bool = true) {
        guard let idx = vms.firstIndex(where: { $0.id == id }) else { return }
        let vm = vms[idx]
        backend.stopVM(vm, force: true)
        if removeFiles {
            try? FileManager.default.removeItem(atPath: vm.vmDirectoryPath)
        }
        vms.remove(at: idx)
        if selectedVMID == id {
            selectedVMID = vms.first?.id
        }
        saveVMs()
    }
}
