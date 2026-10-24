import SwiftUI
import UniformTypeIdentifiers

struct VMDetailView: View {
    @Binding var vm: VMConfig
    @ObservedObject var store: VMStore
    @ObservedObject var backend: QEMUBackendService
    
    @State private var selectedTab: DetailTab = .overview
    @State private var showSetupAssistantSheet: Bool = false
    @State private var isCompactingDisk: Bool = false
    @State private var newPortName: String = ""
    @State private var newHostPort: String = ""
    @State private var newGuestPort: String = ""
    @State private var alertMessage: String?
    @State private var showAlert: Bool = false
    
    enum DetailTab: String, CaseIterable, Identifiable {
        case overview = "대시보드"
        case monitoring = "모니터링 & 진단"
        case hardware = "하드웨어"
        case integration = "공유 & 네트워크"
        case console = "콘솔 & 인자"
        
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .overview: return "sparkles.rectangle.stack"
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
    
    var isOSInstalled: Bool {
        vm.isOSInstalled
    }
    
    var body: some View {
        VStack(spacing: 0) {
            // 1. Sleek Top Hero Header (Adapts to OS Installed vs Pre-Install State)
            headerBanner
            
            Divider()
            
            // 2. Modern Segmented Tab Bar with Mode Pill
            HStack {
                Picker("", selection: $selectedTab) {
                    ForEach(DetailTab.allCases) { tab in
                        Label(tab.rawValue, systemImage: tab.icon).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 640)
                
                Spacer()
                
                // Dynamic Mode Indicator Badge
                HStack(spacing: 6) {
                    Circle()
                        .fill(isOSInstalled ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                    Text(isOSInstalled ? "OS 설치 완료 모드 (일상 런처)" : "OS 설치 준비 모드 (Setup Wizard)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isOSInstalled ? .green : .orange)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background((isOSInstalled ? Color.green : Color.orange).opacity(0.12))
                .clipShape(Capsule())
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 10)
            .background(Color(NSColor.windowBackgroundColor))
            
            Divider()
            
            // 3. Main Content Area
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    switch selectedTab {
                    case .overview:
                        if isOSInstalled {
                            postInstallDashboardSection
                        } else {
                            preInstallWizardSection
                        }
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
        .sheet(isPresented: $showSetupAssistantSheet) {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Label("Windows 재설치 및 ISO 마운트 마법사", systemImage: "opticaldisc.fill")
                        .font(.title3.bold())
                    Spacer()
                    Button("닫기") { showSetupAssistantSheet = false }
                }
                Divider()
                preInstallWizardSection
                Spacer()
            }
            .padding(24)
            .frame(width: 680, height: 480)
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
    
    // MARK: - Top Hero Banner
    
    private var headerBanner: some View {
        HStack(spacing: 20) {
            // Dynamic Windows Preview Card
            ZStack {
                RoundedRectangle(cornerRadius: 14)
                    .fill(
                        LinearGradient(
                            colors: isRunning
                                ? [Color(red: 0.08, green: 0.42, blue: 0.95), Color(red: 0.25, green: 0.15, blue: 0.75)]
                                : (isOSInstalled
                                   ? [Color(red: 0.14, green: 0.22, blue: 0.38), Color(red: 0.08, green: 0.12, blue: 0.22)]
                                   : [Color.orange.opacity(0.7), Color.red.opacity(0.6)]),
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 148, height: 96)
                    .shadow(color: .black.opacity(0.18), radius: 6, y: 3)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .strokeBorder(Color.white.opacity(0.22), lineWidth: 1)
                    )
                
                VStack(spacing: 6) {
                    Image(systemName: isRunning ? "window.ceiling" : (isOSInstalled ? "play.desktopcomputer" : "opticaldisc"))
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(isRunning ? "Windows 실행 중" : (isOSInstalled ? "준비 완료 (설치됨)" : "OS 미설치"))
                        .font(.caption.bold())
                        .foregroundStyle(.white.opacity(0.95))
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
                    
                    if isOSInstalled {
                        Text("사용 용량 \(vm.diskUsageGBString)")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.secondary.opacity(0.12))
                            .foregroundStyle(.secondary)
                            .clipShape(Capsule())
                    }
                }
                
                Text("\(vm.architecture.rawValue) · \(vm.cpuCores) 코어 · \(vm.memoryMB / 1024) GB RAM · 최대 \(vm.diskSizeGB) GB NVMe")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                
                HStack(spacing: 14) {
                    Label("Apple HVF 가속", systemImage: "bolt.shield.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                    
                    Label("Zoom Interpolation 화질 보정", systemImage: "sparkles.tv")
                        .font(.caption)
                        .foregroundStyle(.blue)
                    
                    Label("공유 폴더 연결됨", systemImage: "folder.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            
            Spacer()
            
            // Primary Action Toolbar
            HStack(spacing: 10) {
                if isRunning {
                    Button {
                        backend.exitFullscreenAndRestore100PercentWindow()
                    } label: {
                        Label("100% 창모드", systemImage: "macwindow")
                            .padding(.horizontal, 6)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.bordered)
                    .help("전체화면을 해제하고 100% 원본 비율 창 크기로 복원합니다")
                    
                    Button {
                        backend.toggleQemuFullscreen()
                    } label: {
                        Label("전체화면", systemImage: "arrow.up.left.and.arrow.down.right")
                            .padding(.horizontal, 6)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.bordered)
                    
                    Button {
                        backend.stopVM(vm, force: false)
                    } label: {
                        Label("안전 종료", systemImage: "power")
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                } else {
                    Button {
                        backend.startVM(vm)
                    } label: {
                        Label(isOSInstalled ? "Windows 부팅" : "Windows 설치 시작", systemImage: "play.fill")
                            .font(.headline)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.blue)
                    .disabled(!backend.isQemuInstalled)
                }
            }
        }
        .padding(20)
        .background(Color(NSColor.controlBackgroundColor))
    }
    
    // MARK: - MODE A: Post-Install Daily Driver Dashboard (Shown when OS IS installed)
    
    private var postInstallDashboardSection: some View {
        VStack(alignment: .leading, spacing: 22) {
            // 1. Quick Action Launcher Grid (Parallels Coherence / Toolbox style)
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("빠른 작업 & 디스플레이 제어 (Quick Actions)", systemImage: "square.grid.2x2.fill")
                        .font(.headline)
                    Spacer()
                    Text("Windows가 설치되어 바로 사용할 수 있는 일상 런처 모드입니다")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 14) {
                    quickActionCard(
                        title: "Mac ↔ Windows 공유 폴더 열기",
                        subtitle: "이 폴더에 파일을 넣으면 Windows 내 공유 드라이브(D:/E:)에 즉시 나타납니다.",
                        icon: "folder.fill.badge.person.crop",
                        color: .blue
                    ) {
                        if let share = vm.sharedFolders.first {
                            try? FileManager.default.createDirectory(atPath: share.hostPath, withIntermediateDirectories: true)
                            NSWorkspace.shared.open(URL(fileURLWithPath: share.hostPath))
                        }
                    }
                    
                    quickActionCard(
                        title: "100% 원래 창모드 복귀",
                        subtitle: "전체화면에 갇혔거나 창 비율이 어긋났을 때 즉시 1440×900 창모드로 복원합니다.",
                        icon: "macwindow.on.rectangle",
                        color: .indigo
                    ) {
                        backend.exitFullscreenAndRestore100PercentWindow()
                    }
                    
                    quickActionCard(
                        title: "전체화면 모드 전환",
                        subtitle: "Mac 화면 전체를 Windows 11 화면으로 가득 채우거나 다시 창모드로 나옵니다.",
                        icon: "arrow.up.left.and.arrow.down.right.circle.fill",
                        color: .teal
                    ) {
                        backend.toggleQemuFullscreen()
                    }
                    
                    quickActionCard(
                        title: "Windows 초경량 다이어트 실행",
                        subtitle: "불필요한 기본 앱 30종 삭제 및 애니메이션/투명 효과 제거 스크립트를 전송합니다.",
                        icon: "bolt.circle.fill",
                        color: .orange
                    ) {
                        if isRunning {
                            backend.sendCommandToWindowsGuest(for: vm, command: "RUN_OPTIMIZER")
                            alertMessage = "Windows 내부로 초경량 다이어트 실행 신호를 보냈습니다! (처음 1회는 공유 드라이브의 2_Click_Windows_Diet_Turbo_Optimizer.bat을 직접 실행해 주세요.)"
                            showAlert = true
                        } else if let share = vm.sharedFolders.first {
                            NSWorkspace.shared.selectFile(
                                (share.hostPath as NSString).appendingPathComponent("2_Click_Windows_Diet_Turbo_Optimizer.bat"),
                                inFileViewerRootedAtPath: share.hostPath
                            )
                        }
                    }
                    
                    quickActionCard(
                        title: isCompactingDisk ? "디스크 다이어트 압축 중..." : "가상 SSD 용량 회수 (현재 \(vm.diskUsageGBString))",
                        subtitle: "Windows가 꺼져 있을 때 빈 블록을 압축하여 Mac SSD 여유 공간을 되찾습니다.",
                        icon: "internaldrive.fill",
                        color: .purple
                    ) {
                        guard !isRunning && !isCompactingDisk else {
                            alertMessage = "가상머신이 꺼져 있을 때만 디스크 용량 압축을 실행할 수 있습니다."
                            showAlert = true
                            return
                        }
                        isCompactingDisk = true
                        backend.compactVirtualDisk(for: vm) { msg in
                            isCompactingDisk = false
                            alertMessage = msg
                            showAlert = true
                        }
                    }
                    
                    quickActionCard(
                        title: "ISO 마운트 / OS 재설치 마법사",
                        subtitle: "처음 설치 가이드를 다시 열거나 다른 설치 ISO 디스크를 마운트합니다.",
                        icon: "opticaldisc.fill",
                        color: .secondary
                    ) {
                        showSetupAssistantSheet = true
                    }
                }
            }
            
            // 2. Resource & Optimization Status Summary Card
            GroupBox {
                HStack(spacing: 24) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("메모리 보호 모드")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("\(vm.memoryMB / 1024) GB RAM + Ballooning")
                            .font(.subheadline.bold())
                    }
                    Divider().frame(height: 32)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("디스플레이 엔진")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("VirtIO GPU (Zoom To Fit + Interpolation)")
                            .font(.subheadline.bold())
                    }
                    Divider().frame(height: 32)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("네트워크 어댑터")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("VirtIO 기가비트 NAT (RDP 33890)")
                            .font(.subheadline.bold())
                    }
                    Spacer()
                    Button("하드웨어 설정 변경") {
                        selectedTab = .hardware
                    }
                    .buttonStyle(.bordered)
                }
                .padding(10)
            } label: {
                Label("현재 적용된 최적 구성 요약", systemImage: "checkmark.seal.fill")
                    .font(.headline)
            }
        }
    }
    
    private func quickActionCard(
        title: String,
        subtitle: String,
        icon: String,
        color: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(color.opacity(0.15))
                            .frame(width: 36, height: 36)
                        Image(systemName: icon)
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(color)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                
                Text(title)
                    .font(.subheadline.bold())
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 118, alignment: .topLeading)
            .background(Color(NSColor.controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
    
    // MARK: - MODE B: Pre-Install Onboarding Wizard (Shown when OS is NOT yet installed)
    
    private var preInstallWizardSection: some View {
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
                Label("1단계: 하이퍼바이저 엔진 준비", systemImage: "bolt.shield")
                    .font(.headline)
            }
            
            // Step-by-Step ISO Installation Assistant
            GroupBox {
                VStack(alignment: .leading, spacing: 14) {
                    Text("아직 Windows가 설치되지 않은 새 가상머신입니다. 아래에서 ISO 파일만 연결하고 시작 버튼을 누르면 설치가 완료된 후 자동으로 '일상 런처 모드'로 전환됩니다.")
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
                            Text("VirtIO 고속 네트워크/디스플레이 드라이버 ISO (부팅 시 자동 다운로드 지원)")
                                .font(.subheadline.bold())
                            Text(vm.virtioIsoPath ?? "직접 누르지 않아도 [Windows 설치 시작] 시 자동으로 다운로드하여 연결합니다.")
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
                            Button("미리 다운로드 및 연결") {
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
                    }
                    
                    Divider()
                    
                    // Step 3: Start VM (Zero-Touch Automation Summary)
                    HStack(alignment: .top) {
                        Image(systemName: "3.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.blue)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("상단의 [Windows 설치 시작] 클릭 — 8대 최적화 자동 주입!")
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
                Label("2단계: 빠른 설치 및 무인 부팅 마법사 (Zero-Touch Setup Assistant)", systemImage: "sparkles")
                    .font(.headline)
            }
        }
    }
    
    // MARK: - Hardware Section
    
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
                            Text("4 GB (4096 MB) - 16GB Mac 최적").tag(4096)
                            Text("8 GB (8192 MB)").tag(8192)
                            Text("12 GB (12288 MB)").tag(12288)
                            Text("16 GB (16384 MB)").tag(16384)
                        }
                        .frame(width: 260)
                        .onChange(of: vm.memoryMB) { _, _ in store.updateVM(vm) }
                    }
                    
                    HStack {
                        Text("NVMe 가상 디스크")
                            .frame(width: 150, alignment: .leading)
                        Text("실제 사용량 \(vm.diskUsageGBString) / 최대 \(vm.diskSizeGB) GB (QCOW2 동적 확장)")
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    
                    Divider()
                    
                    Toggle("TPM 2.0 보안 우회 및 에뮬레이션 활성화", isOn: $vm.enableTPM)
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
    
    // MARK: - Integration Section
    
    private var integrationSection: some View {
        VStack(alignment: .leading, spacing: 20) {
            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Mac의 폴더를 Windows 내부에 가상 드라이브로 즉시 연결하여 양방향으로 파일을 주고받습니다.")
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
                            Button("Finder에서 열기") {
                                NSWorkspace.shared.open(URL(fileURLWithPath: folder.hostPath))
                            }
                            .controlSize(.small)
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
    
    // MARK: - Console Section
    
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
                        Text(backend.vmLogs[vm.id] ?? "아직 실행 로그가 없습니다.")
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
                Label("하이퍼바이저 콘솔 로그", systemImage: "terminal.fill")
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
