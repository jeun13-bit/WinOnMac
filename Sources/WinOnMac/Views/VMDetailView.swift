import SwiftUI
import UniformTypeIdentifiers

struct VMDetailView: View {
    @Binding var vm: VMConfig
    @ObservedObject var store: VMStore
    @ObservedObject var backend: QEMUBackendService
    
    @State private var selectedTab: DetailTab = .overview
    @State private var newShareName: String = ""
    @State private var newSharePath: String = ""
    @State private var newPortName: String = ""
    @State private var newHostPort: String = ""
    @State private var newGuestPort: String = ""
    @State private var alertMessage: String?
    @State private var showAlert: Bool = false
    
    enum DetailTab: String, CaseIterable, Identifiable {
        case overview = "개요 및 빠른 실행"
        case monitoring = "실시간 모니터링 & 에러 진단"
        case hardware = "하드웨어 (CPU/RAM/디스크)"
        case integration = "공유 및 네트워크"
        case console = "원시 콘솔 & 명령어"
        
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .overview: return "desktopcomputer"
            case .monitoring: return "waveform.path.ecg.rectangle"
            case .hardware: return "cpu"
            case .integration: return "folder.badge.gearshape"
            case .console: return "terminal"
            }
        }
    }
    
    var status: VMStatus {
        backend.vmStatuses[vm.id] ?? .stopped
    }
    
    var isRunning: Bool {
        status == .running || status == .starting
    }
    
    var body: some View {
        VStack(spacing: 0) {
            // Top Hero Banner (Parallels Control Center Style)
            headerBanner
            
            Divider()
            
            // Tab Bar
            Picker("", selection: $selectedTab) {
                ForEach(DetailTab.allCases) { tab in
                    Label(tab.rawValue, systemImage: tab.icon).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            .background(Color(NSColor.windowBackgroundColor))
            
            Divider()
            
            // Content
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    switch selectedTab {
                    case .overview:
                        overviewSection
                    case .monitoring:
                        MonitoringDashboardView(
                            vm: $vm,
                            store: store,
                            backend: backend,
                            diagnostics: backend.diagnostics
                        )
                    case .hardware:
                        hardwareSection
                    case .integration:
                        integrationSection
                    case .console:
                        consoleSection
                    }
                }
                .padding(24)
            }
        }
        .alert("알림", isPresented: $showAlert) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(alertMessage ?? "")
        }
        .onChange(of: status) { _, newStatus in
            if newStatus == .error {
                selectedTab = .monitoring
            }
        }
    }
    
    // MARK: - Header Banner
    
    private var headerBanner: some View {
        HStack(spacing: 20) {
            // Windows Screen Preview Box
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(
                        LinearGradient(
                            colors: isRunning
                                ? [Color.blue.opacity(0.85), Color.indigo.opacity(0.95)]
                                : [Color.gray.opacity(0.25), Color.gray.opacity(0.4)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 140, height: 92)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(Color.white.opacity(0.2), lineWidth: 1)
                    )
                
                VStack(spacing: 6) {
                    Image(systemName: isRunning ? "window.ceiling" : "power")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(status.rawValue)
                        .font(.caption.bold())
                        .foregroundStyle(.white.opacity(0.9))
                }
            }
            
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Text(vm.name)
                        .font(.title2.bold())
                    
                    Text(vm.osVersion)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.blue.opacity(0.15))
                        .foregroundStyle(.blue)
                        .clipShape(Capsule())
                }
                
                Text("\(vm.architecture.rawValue) · \(vm.cpuCores) 코어 · \(vm.memoryMB / 1024) GB RAM · \(vm.diskSizeGB) GB NVMe")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                
                HStack(spacing: 12) {
                    Label(vm.enableTPM ? "TPM 2.0 활성" : "TPM 비활성", systemImage: "checkmark.shield.fill")
                        .font(.caption)
                        .foregroundStyle(vm.enableTPM ? .green : .secondary)
                    
                    Label("공유 폴더 \(vm.sharedFolders.count)개", systemImage: "folder.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    
                    if let iso = vm.isoPath, !iso.isEmpty {
                        Label((iso as NSString).lastPathComponent, systemImage: "opticaldisc.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                    } else {
                        Label("설치 ISO 미지정", systemImage: "exclamationmark.circle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }
            
            Spacer()
            
            // Action Buttons
            HStack(spacing: 10) {
                if isRunning {
                    Button {
                        backend.exitFullscreenAndRestore100PercentWindow()
                    } label: {
                        Label("100% 원래 창모드", systemImage: "macwindow")
                            .padding(.horizontal, 6)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.bordered)
                    .help("전체화면을 해제하고 100% 원본 비율 창 크기로 복원합니다")
                    
                    Button {
                        backend.toggleQemuFullscreen()
                    } label: {
                        Label("전체화면 전환", systemImage: "arrow.up.left.and.arrow.down.right")
                            .padding(.horizontal, 6)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.bordered)
                    
                    Button {
                        backend.stopVM(vm, force: false)
                    } label: {
                        Label("시스템 종료", systemImage: "stop.fill")
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                } else {
                    Button {
                        backend.startVM(vm)
                    } label: {
                        Label("Windows 시작", systemImage: "play.fill")
                            .font(.headline)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.blue)
                    .disabled(!backend.isQemuInstalled)
                }
                
                Button {
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: vm.vmDirectoryPath)
                } label: {
                    Image(systemName: "folder")
                        .help("Finder에서 가상머신 폴더 열기")
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(20)
        .background(Color(NSColor.controlBackgroundColor))
    }
    
    // MARK: - 1. Overview Section
    
    private var overviewSection: some View {
        VStack(alignment: .leading, spacing: 20) {
            // Engine Status Banner
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 16) {
                        Image(systemName: backend.isQemuInstalled ? "checkmark.seal.fill" : "arrow.triangle.2.circlepath.circle.fill")
                            .font(.system(size: 28))
                            .foregroundStyle(backend.isQemuInstalled ? .green : .orange)
                        
                        VStack(alignment: .leading, spacing: 4) {
                            Text(backend.isQemuInstalled ? "Apple Hypervisor.framework & QEMU 엔진 준비 완료" : "가상화 엔진(QEMU & swtpm) 미설치 — 원클릭 자동 설치 지원")
                                .font(.headline)
                            Text("버전: \(backend.qemuVersion) | TPM 2.0(swtpm): \(backend.isSwtpmInstalled ? "설치됨" : "미설치")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !backend.isQemuInstalled || !backend.isSwtpmInstalled {
                            Button {
                                backend.installEngineViaHomebrew()
                            } label: {
                                Label(backend.isInstallingEngine ? "엔진 설치 중..." : "⚡ 엔진 1분 자동 설치", systemImage: "arrow.down.circle.fill")
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                            .disabled(backend.isInstallingEngine)
                        }
                        Button("상태 새로고침") {
                            backend.checkEnvironment()
                        }
                        .buttonStyle(.bordered)
                    }
                    
                    if backend.isInstallingEngine || !backend.engineInstallLog.isEmpty {
                        ScrollView {
                            Text(backend.engineInstallLog)
                                .font(.system(.caption2, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(6)
                        }
                        .frame(height: 90)
                        .background(Color.black.opacity(0.85))
                        .foregroundStyle(.green)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                }
                .padding(8)
            } label: {
                Label("하이퍼바이저 엔진 상태", systemImage: "bolt.shield")
                    .font(.headline)
            }
            
            // Quick ISO Setup Box (Parallels Installation Assistant style)
            GroupBox {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Windows를 처음 설치하시나요? 아래 3단계를 순서대로 진행하면 페러럴즈처럼 바로 부팅됩니다.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    
                    // Step 1: Windows 11 ARM64 ISO
                    HStack {
                        Image(systemName: (vm.isoPath?.isEmpty == false) ? "1.circle.fill" : "1.circle")
                            .font(.title3)
                            .foregroundStyle((vm.isoPath?.isEmpty == false) ? .green : .blue)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Windows 11 ARM64 설치 ISO 마운트")
                                .font(.subheadline.bold())
                            Text(vm.isoPath ?? "선택된 ISO 파일 없음 (Microsoft 공식 사이트에서 무료 다운로드 가능)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Link("MS 공식 ISO 다운로드", destination: URL(string: "https://www.microsoft.com/ko-kr/software-download/windows11arm64")!)
                            .font(.caption)
                        Button("ISO 파일 선택...") {
                            pickISO { path in
                                vm.isoPath = path
                                store.updateVM(vm)
                            }
                        }
                        if vm.isoPath != nil {
                            Button("제거") {
                                vm.isoPath = nil
                                store.updateVM(vm)
                            }
                        }
                    }
                    
                    Divider()
                    
                    // Step 2: VirtIO Drivers ISO
                    HStack {
                        Image(systemName: (vm.virtioIsoPath?.isEmpty == false) ? "2.circle.fill" : "2.circle")
                            .font(.title3)
                            .foregroundStyle((vm.virtioIsoPath?.isEmpty == false) ? .green : .blue)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("VirtIO 고속 네트워크/스토리지 드라이버 ISO (권장)")
                                .font(.subheadline.bold())
                            Text(vm.virtioIsoPath ?? "Windows 설치 중 네트워크 및 고속 디스크 인식에 사용됩니다.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        if backend.isDownloadingVirtIO {
                            ProgressView()
                                .controlSize(.small)
                            Text("다운로드 중...")
                                .font(.caption)
                        } else {
                            Button("자동 다운로드 및 연결") {
                                try? FileManager.default.createDirectory(atPath: vm.vmDirectoryPath, withIntermediateDirectories: true)
                                backend.downloadVirtIODrivers(to: vm.vmDirectoryPath) { result in
                                    switch result {
                                    case .success(let path):
                                        vm.virtioIsoPath = path
                                        store.updateVM(vm)
                                        alertMessage = "VirtIO 드라이버 ISO 다운로드 및 마운트가 완료되었습니다!"
                                        showAlert = true
                                    case .failure(let err):
                                        alertMessage = "다운로드 실패: \(err.localizedDescription)"
                                        showAlert = true
                                    }
                                }
                            }
                        }
                        Button("직접 선택...") {
                            pickISO { path in
                                vm.virtioIsoPath = path
                                store.updateVM(vm)
                            }
                        }
                    }
                    
                    Divider()
                    
                    // Step 3: Start VM (Zero-Touch Automation Summary)
                    HStack(alignment: .top) {
                        Image(systemName: "3.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.blue)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("상단의 [Windows 시작] 클릭 — 8대 최적화 자동 주입 완료!")
                                .font(.subheadline.bold())
                            Text("• UEFI Shell 자동 부팅(startup.nsh) · TPM/RAM/SecureBoot 무인 우회(autounattend.xml)\n• 기가비트 인터넷(NetKVM) & 고해상도 GPU(viogpu) 드라이버 설치 단계 자동 주입\n• Zoom To Fit + Zoom Interpolation(안티앨리어싱) 기본 활성화 · 4GB RAM + Memory Ballooning")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                }
                .padding(8)
            } label: {
                Label("빠른 설치 및 부팅 가이드 (Installation Assistant)", systemImage: "sparkles")
                    .font(.headline)
            }
        }
    }
    
    // MARK: - 2. Hardware Section
    
    private var hardwareSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            GroupBox {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text("가상머신 이름")
                            .frame(width: 150, alignment: .leading)
                        TextField("이름", text: $vm.name)
                            .textFieldStyle(.roundedBorder)
                            .onChange(of: vm.name) { _, _ in store.updateVM(vm) }
                    }
                    
                    HStack {
                        Text("CPU 코어 할당")
                            .frame(width: 150, alignment: .leading)
                        Stepper("\(vm.cpuCores) 코어 (Apple Silicon 고성능 코어 연동)", value: $vm.cpuCores, in: 2...16, step: 2)
                            .onChange(of: vm.cpuCores) { _, _ in store.updateVM(vm) }
                    }
                    
                    HStack {
                        Text("메모리 (RAM)")
                            .frame(width: 150, alignment: .leading)
                        Picker("", selection: $vm.memoryMB) {
                            Text("4 GB (4096 MB)").tag(4096)
                            Text("8 GB (8192 MB) - 권장").tag(8192)
                            Text("12 GB (12288 MB)").tag(12288)
                            Text("16 GB (16384 MB)").tag(16384)
                        }
                        .frame(width: 240)
                        .onChange(of: vm.memoryMB) { _, _ in store.updateVM(vm) }
                    }
                    
                    HStack {
                        Text("NVMe 가상 디스크")
                            .frame(width: 150, alignment: .leading)
                        Text("\(vm.diskSizeGB) GB (QCOW2 동적 확장 포맷)")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(vm.diskImagePath)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    
                    Divider()
                    
                    Toggle("TPM 2.0 보안 칩 활성화 (Windows 11 필수 요구사항)", isOn: $vm.enableTPM)
                        .onChange(of: vm.enableTPM) { _, _ in store.updateVM(vm) }
                    
                    Toggle("UEFI 부트 펌웨어 및 영구 NVRAM 활성화", isOn: $vm.enableUEFI)
                        .onChange(of: vm.enableUEFI) { _, _ in store.updateVM(vm) }
                    
                    Toggle("macOS CoreAudio 사운드 출력 연동 (Intel HDA)", isOn: $vm.enableAudio)
                        .onChange(of: vm.enableAudio) { _, _ in store.updateVM(vm) }
                }
                .padding(10)
            } label: {
                Label("프로세서, 메모리 및 칩셋 설정", systemImage: "memorychip")
                    .font(.headline)
            }
            .disabled(isRunning)
        }
    }
    
    // MARK: - 3. Parallels Integration Section (Shared Folders & Network)
    
    private var integrationSection: some View {
        VStack(alignment: .leading, spacing: 20) {
            // Shared Folders
            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Mac의 폴더를 Windows 내부에 USB/FAT 드라이브로 즉시 연결하여 양방향으로 파일을 주고받습니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    
                    ForEach(vm.sharedFolders) { folder in
                        HStack {
                            Image(systemName: "folder.fill.badge.person.crop")
                                .foregroundStyle(.blue)
                            VStack(alignment: .leading) {
                                Text(folder.name)
                                    .font(.subheadline.bold())
                                Text(folder.hostPath)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                vm.sharedFolders.removeAll { $0.id == folder.id }
                                store.updateVM(vm)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                        .padding(8)
                        .background(Color(NSColor.controlBackgroundColor))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    
                    HStack {
                        Button("Mac 폴더 추가...") {
                            let panel = NSOpenPanel()
                            panel.canChooseDirectories = true
                            panel.canChooseFiles = false
                            if panel.runModal() == .OK, let url = panel.url {
                                let folder = SharedFolder(name: url.lastPathComponent, hostPath: url.path, readOnly: false)
                                vm.sharedFolders.append(folder)
                                store.updateVM(vm)
                            }
                        }
                        Spacer()
                    }
                }
                .padding(8)
            } label: {
                Label("Mac ↔ Windows 공유 폴더 (Shared Folders)", systemImage: "folder.badge.gearshape")
                    .font(.headline)
            }
            
            // Network & Port Forwarding / RDP Coherence
            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    Picker("네트워크 모드", selection: $vm.networkMode) {
                        ForEach(NetworkMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .onChange(of: vm.networkMode) { _, _ in store.updateVM(vm) }
                    
                    Divider()
                    
                    Text("포트 포워딩 및 원격 데스크톱(RDP Coherence 모드 연동)")
                        .font(.subheadline.bold())
                    Text("기본으로 Mac의 localhost:33890 포트가 Windows의 3389(RDP) 포트로 연결되어 있어, Windows App(Microsoft Remote Desktop)으로 접속하면 해상도 자동 조절 및 클립보드/오디오 완벽 동기화가 가능합니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    
                    ForEach(vm.portForwards) { rule in
                        HStack {
                            Text(rule.name)
                                .font(.subheadline.weight(.medium))
                            Spacer()
                            Text("Mac 포트 \(rule.hostPort) → Windows 포트 \(rule.guestPort) (\(rule.protocol.uppercased()))")
                                .font(.caption.monospaced())
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.secondary.opacity(0.15))
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                            
                            Button(role: .destructive) {
                                vm.portForwards.removeAll { $0.id == rule.id }
                                store.updateVM(vm)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    
                    HStack {
                        TextField("규칙 이름 (예: 웹 서버)", text: $newPortName)
                            .frame(width: 140)
                        TextField("Mac 포트 (예: 8080)", text: $newHostPort)
                            .frame(width: 130)
                        TextField("Win 포트 (예: 80)", text: $newGuestPort)
                            .frame(width: 130)
                        Button("추가") {
                            if let hp = Int(newHostPort), let gp = Int(newGuestPort), !newPortName.isEmpty {
                                vm.portForwards.append(PortForwardRule(name: newPortName, hostPort: hp, guestPort: gp))
                                store.updateVM(vm)
                                newPortName = ""
                                newHostPort = ""
                                newGuestPort = ""
                            }
                        }
                        .disabled(Int(newHostPort) == nil || Int(newGuestPort) == nil || newPortName.isEmpty)
                    }
                }
                .padding(8)
            } label: {
                Label("네트워크 및 포트 포워딩", systemImage: "network")
                    .font(.headline)
            }
        }
    }
    
    // MARK: - 4. Console & Command Line Section
    
    private var consoleSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    let fullCmd = ([vm.architecture.qemuBinaryName] + backend.buildQemuArguments(for: vm)).joined(separator: " \\\n  ")
                    ScrollView(.horizontal) {
                        Text(fullCmd)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(8)
                    }
                    .background(Color.black.opacity(0.85))
                    .foregroundStyle(.green)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    
                    HStack {
                        Text("추가 QEMU 인자:")
                            .font(.caption)
                        TextField("예: -usb -device usb-host,vendorid=0x1234", text: $vm.customQemuArgs)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption.monospaced())
                            .onChange(of: vm.customQemuArgs) { _, _ in store.updateVM(vm) }
                    }
                }
                .padding(6)
            } label: {
                Label("실시간 생성된 QEMU 하이퍼바이저 실행 인자", systemImage: "chevron.left.forwardslash.chevron.right")
                    .font(.headline)
            }
            
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Spacer()
                        Button("로그 지우기") {
                            backend.vmLogs[vm.id] = ""
                        }
                        .controlSize(.small)
                    }
                    
                    ScrollView {
                        Text(backend.vmLogs[vm.id] ?? "아직 실행 로그가 없습니다. [Windows 시작] 버튼을 누르면 부팅 및 TPM 로그가 이곳에 표시됩니다.")
                            .font(.system(.caption, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                            .padding(8)
                    }
                    .frame(height: 240)
                    .background(Color.black.opacity(0.9))
                    .foregroundStyle(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .padding(6)
            } label: {
                Label("하이퍼바이저 & TPM 2.0 콘솔 로그", systemImage: "terminal.fill")
                    .font(.headline)
            }
        }
    }
    
    private func pickISO(completion: @escaping (String) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "iso") ?? .data]
        if panel.runModal() == .OK, let url = panel.url {
            completion(url.path)
        }
    }
}
