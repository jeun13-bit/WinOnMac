import SwiftUI
import UniformTypeIdentifiers

struct CreateVMWizardView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: VMStore
    
    @State private var name: String = "Windows 11 Pro"
    @State private var osVersion: String = "Windows 11 ARM64"
    @State private var architecture: VMArchitecture = .arm64
    @State private var cpuCores: Int = 4
    @State private var memoryMB: Int = 8192
    @State private var diskSizeGB: Int = 64
    @State private var isoPath: String = ""
    @State private var virtioIsoPath: String = ""
    @State private var enableTPM: Bool = true
    @State private var shareDesktop: Bool = true
    
    let presetOSList = [
        "Windows 11 ARM64",
        "Windows 11 x64 (Intel 에뮬레이션)",
        "Windows 10 ARM64",
        "Windows 10 x64 (Intel 에뮬레이션)",
        "Windows Server 2022"
    ]
    
    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 14) {
                Image(systemName: "desktopcomputer.and.arrow.down")
                    .font(.system(size: 32))
                    .foregroundStyle(.blue.gradient)
                VStack(alignment: .leading, spacing: 4) {
                    Text("새 Windows 가상머신 만들기")
                        .font(.title2.bold())
                    Text("Parallels 스타일의 하드웨어 가속 Windows 가상머신을 구성합니다.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(20)
            .background(Color(NSColor.controlBackgroundColor))
            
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
                        if newValue.contains("x64") {
                            architecture = .x86_64
                        } else {
                            architecture = .arm64
                        }
                    }
                    
                    Picker("가상화 엔진 아키텍처", selection: $architecture) {
                        ForEach(VMArchitecture.allCases) { arch in
                            Text(arch.rawValue).tag(arch)
                        }
                    }
                }
                
                Section("설치 이미지 (ISO)") {
                    HStack {
                        TextField("Windows 설치 ISO 경로 (선택 사항)", text: $isoPath)
                            .textFieldStyle(.roundedBorder)
                        Button("파일 선택...") {
                            selectISOFile { path in isoPath = path }
                        }
                    }
                    
                    HStack {
                        TextField("VirtIO 드라이버 ISO 경로 (네트워크/스토리지 드라이버)", text: $virtioIsoPath)
                            .textFieldStyle(.roundedBorder)
                        Button("파일 선택...") {
                            selectISOFile { path in virtioIsoPath = path }
                        }
                    }
                    
                    HStack(spacing: 12) {
                        Link(destination: URL(string: "https://www.microsoft.com/ko-kr/software-download/windows11arm64")!) {
                            Label("Microsoft 공식 Windows 11 ARM64 ISO 다운로드", systemImage: "arrow.up.right.square")
                                .font(.caption)
                        }
                        Spacer()
                        Link(destination: URL(string: "https://github.com/Crystal-Fetch-ISO")!) {
                            Label("CrystalFetch 안내", systemImage: "info.circle")
                                .font(.caption)
                        }
                    }
                }
                
                Section("하드웨어 리소스 할당") {
                    Stepper("CPU 코어: \(cpuCores) 코어", value: $cpuCores, in: 2...16, step: 2)
                    
                    Picker("메모리 (RAM)", selection: $memoryMB) {
                        Text("4 GB (4096 MB)").tag(4096)
                        Text("8 GB (8192 MB) - 권장").tag(8192)
                        Text("12 GB (12288 MB)").tag(12288)
                        Text("16 GB (16384 MB)").tag(16384)
                    }
                    
                    Stepper("가상 NVMe 디스크 용량: \(diskSizeGB) GB (동적 할당)", value: $diskSizeGB, in: 32...512, step: 32)
                }
                
                Section("Parallels 통합 및 Windows 11 요구사항") {
                    Toggle("TPM 2.0 보안 칩 에뮬레이션 (Windows 11 필수)", isOn: $enableTPM)
                    Toggle("Mac 데스크톱 폴더를 Windows와 자동 공유", isOn: $shareDesktop)
                }
            }
            .formStyle(.grouped)
            
            Divider()
            
            // Footer
            HStack {
                Button("취소") {
                    dismiss()
                }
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
            .padding(16)
            .background(Color(NSColor.controlBackgroundColor))
        }
        .frame(width: 620, height: 620)
    }
    
    private func selectISOFile(completion: @escaping (String) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "iso") ?? .data]
        if panel.runModal() == .OK, let url = panel.url {
            completion(url.path)
        }
    }
    
    private func createVM() {
        let vmID = UUID()
        let vmDir = store.backend.baseStorageDir.appendingPathComponent(vmID.uuidString, isDirectory: true).path
        
        var shared: [SharedFolder] = []
        if shareDesktop, let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first?.path {
            shared.append(SharedFolder(name: "Mac Desktop", hostPath: desktop, readOnly: false))
        }
        
        let newVM = VMConfig(
            id: vmID,
            name: name,
            osVersion: osVersion,
            architecture: architecture,
            cpuCores: cpuCores,
            memoryMB: memoryMB,
            diskSizeGB: diskSizeGB,
            vmDirectoryPath: vmDir,
            isoPath: isoPath.isEmpty ? nil : isoPath,
            virtioIsoPath: virtioIsoPath.isEmpty ? nil : virtioIsoPath,
            enableTPM: enableTPM,
            enableUEFI: true,
            enableClipboardSharing: true,
            enableAudio: true,
            networkMode: .sharedNAT,
            sharedFolders: shared
        )
        store.addVM(newVM)
    }
}
