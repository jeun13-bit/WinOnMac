import SwiftUI
import UniformTypeIdentifiers

struct CreateVMWizardView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: VMStore
    
    @State private var name: String = "Windows 11 Pro"
    @State private var osVersion: String = HostHardwareProfile.isAppleSilicon ? "Windows 11 ARM64" : "Windows 11 x64"
    @State private var architecture: VMArchitecture = HostHardwareProfile.isAppleSilicon ? .arm64 : .x86_64
    @State private var cpuCores: Int = HostHardwareProfile.recommendedCores
    @State private var memoryMB: Int = HostHardwareProfile.recommendedMemoryMB
    @State private var diskSizeGB: Int = 64
    @State private var displayResolution: String = "1440x900"
    @State private var isoPath: String = ""
    @State private var existingDiskPath: String = ""
    @State private var enableTPM: Bool = true
    
    let presetOSList = [
        "Windows 11 ARM64",
        "Windows 11 x64",
        "Windows 10 ARM64",
        "Windows 10 x64",
        "Windows Server 2022 / 2025",
        "Linux (Ubuntu / Debian / Fedora)"
    ]
    
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Image(systemName: "desktopcomputer.and.arrow.down")
                    .font(.system(size: 28))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 3) {
                    Text("새 가상머신 만들기")
                        .font(.title3.bold())
                    Text("현재 Mac 사양(\(HostHardwareProfile.totalCPUCores)코어 · \(HostHardwareProfile.totalMemoryMB / 1024)GB RAM)에 맞춰 최적의 설정이 자동 선택되었습니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(18)
            .background(Color(nsColor: .controlBackgroundColor))
            
            Divider()
            
            Form {
                Section("기본 정보 및 아키텍처") {
                    TextField("가상머신 이름", text: $name)
                    Picker("운영체제 프리셋", selection: $osVersion) {
                        ForEach(presetOSList, id: \.self) { os in
                            Text(os).tag(os)
                        }
                    }
                    .onChange(of: osVersion) { _, newValue in
                        architecture = newValue.contains("x64") ? .x86_64 : (HostHardwareProfile.isAppleSilicon ? .arm64 : .x86_64)
                    }
                    
                    Picker("가상화 아키텍처", selection: $architecture) {
                        ForEach(VMArchitecture.allCases) { arch in
                            Text(arch.displayName).tag(arch)
                        }
                    }
                }
                
                Section("설치 이미지 (ISO) 또는 기존 디스크 가져오기") {
                    HStack {
                        TextField("설치 ISO 경로 (선택 사항)", text: $isoPath)
                            .textFieldStyle(.roundedBorder)
                        Button("ISO 선택...") {
                            selectFile(extensions: ["iso"]) { path in isoPath = path }
                        }
                    }
                    
                    HStack {
                        TextField("기존 디스크(.qcow2/.img) 복제 가져오기 (선택 사항)", text: $existingDiskPath)
                            .textFieldStyle(.roundedBorder)
                        Button("디스크 선택...") {
                            selectFile(extensions: ["qcow2", "img", "raw"]) { path in existingDiskPath = path }
                        }
                    }
                }
                
                Section("하드웨어 및 해상도 할당") {
                    Stepper("CPU 코어: \(cpuCores) 코어 (최대 \(HostHardwareProfile.maxSafeCores) 코어)", value: $cpuCores, in: 2...HostHardwareProfile.maxSafeCores, step: 2)
                    
                    Picker("메모리 (RAM)", selection: $memoryMB) {
                        ForEach(HostHardwareProfile.memoryOptionsMB, id: \.self) { mb in
                            let gb = Double(mb) / 1024.0
                            let label = (mb == HostHardwareProfile.recommendedMemoryMB)
                                ? String(format: String(localized: "%.0f GB (%d MB) - 현재 Mac 권장"), gb, mb)
                                : String(format: "%.0f GB (%d MB)", gb, mb)
                            Text(label).tag(mb)
                        }
                    }
                    
                    Picker("기본 화면 해상도", selection: $displayResolution) {
                        ForEach(HostHardwareProfile.resolutionPresets, id: \.id) { preset in
                            Text(preset.label).tag(preset.id)
                        }
                    }
                    
                    if existingDiskPath.isEmpty {
                        Stepper("가상 NVMe 디스크: \(diskSizeGB) GB (동적 할당)", value: $diskSizeGB, in: 32...512, step: 32)
                    }
                }
                
                Section("시스템 통합") {
                    Toggle("TPM 2.0 보안 우회 및 무인 자동 설치 구성", isOn: $enableTPM)
                }
            }
            .formStyle(.grouped)
            
            Divider()
            
            HStack {
                Button("취소") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("가상머신 생성") {
                    createVM()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(14)
            .background(Color(nsColor: .controlBackgroundColor))
        }
        .frame(width: 580, height: 560)
    }
    
    private func selectFile(extensions: [String], completion: @escaping (String) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = extensions.compactMap { UTType(filenameExtension: $0) }
        if panel.runModal() == .OK, let url = panel.url {
            completion(url.path)
        }
    }
    
    private func createVM() {
        let vmID = UUID()
        let vmDir = store.backend.baseStorageDir.appendingPathComponent(vmID.uuidString, isDirectory: true).path
        let safeShareDir = (vmDir as NSString).appendingPathComponent("SharedWithWindows")
        try? FileManager.default.createDirectory(atPath: safeShareDir, withIntermediateDirectories: true)
        
        let newVM = VMConfig(
            id: vmID,
            name: name,
            osVersion: osVersion,
            architecture: architecture,
            cpuCores: cpuCores,
            memoryMB: memoryMB,
            diskSizeGB: diskSizeGB,
            displayResolution: displayResolution,
            vmDirectoryPath: vmDir,
            isoPath: isoPath.isEmpty ? nil : isoPath,
            enableTPM: enableTPM,
            sharedFolders: [SharedFolder(name: "WinOnMac 공유폴더", hostPath: safeShareDir, readOnly: false)]
        )
        
        guard !existingDiskPath.isEmpty && FileManager.default.fileExists(atPath: existingDiskPath) else {
            store.addVM(newVM)
            return
        }
        // Importing a disk can take minutes when it can't be cloned (another volume): copy off the
        // main thread and only list the VM once its disk is in place, so it can't boot a blank disk
        let source = existingDiskPath
        let dstDisk = (vmDir as NSString).appendingPathComponent("disk.qcow2")
        let store = self.store
        Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/cp")
            p.arguments = ["-c", source, dstDisk]
            try? p.run()
            p.waitUntilExit()
            if p.terminationStatus != 0 {
                try? FileManager.default.copyItem(atPath: source, toPath: dstDisk)
            }
            await MainActor.run { store.addVM(newVM) }
        }
    }
}
