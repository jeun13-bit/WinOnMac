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
        case overview = "Workspace"
        case monitoring = "Diagnostics"
        case hardware = "Hardware"
        case integration = "Sharing & Net"
        case console = "Terminal"
        
        var id: String { rawValue }
        var koreanSubtitle: String {
            switch self {
            case .overview: return "런처 & 빠른 제어"
            case .monitoring: return "모니터링 & 진단"
            case .hardware: return "CPU · RAM · 디스크"
            case .integration: return "폴더 공유 & 포트"
            case .console: return "엔진 콘솔"
            }
        }
        var icon: String {
            switch self {
            case .overview: return "square.grid.2x2"
            case .monitoring: return "waveform.path.ecg"
            case .hardware: return "cpu"
            case .integration: return "arrow.left.arrow.right.square"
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
        ZStack {
            ObsidianTheme.bgCanvas.ignoresSafeArea()
            
            VStack(spacing: 0) {
                // 1. Obsidian Prism Hero Card
                heroCard
                    .padding(.horizontal, 24)
                    .padding(.top, 20)
                    .padding(.bottom, 14)
                
                // 2. Custom Minimal Pill Navigation Bar
                navigationBar
                    .padding(.horizontal, 24)
                    .padding(.bottom, 14)
                
                Divider()
                    .overlay(ObsidianTheme.glassBorder)
                
                // 3. Main Content Scroll
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        switch selectedTab {
                        case .overview:
                            if isOSInstalled {
                                postInstallBentoGrid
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
        }
        .sheet(isPresented: $showSetupAssistantSheet) {
            ZStack {
                ObsidianTheme.bgCanvas.ignoresSafeArea()
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        PrismEmblemView(size: 28, isActive: true)
                        Text("Windows ISO 마운트 & 재설치 마법사")
                            .font(.title3.bold())
                        Spacer()
                        Button("닫기") { showSetupAssistantSheet = false }
                            .buttonStyle(.bordered)
                    }
                    Divider().overlay(ObsidianTheme.glassBorder)
                    preInstallWizardSection
                    Spacer()
                }
                .padding(24)
            }
            .frame(width: 680, height: 480)
            .preferredColorScheme(.dark)
        }
        .alert("WinOnMac 알림", isPresented: $showAlert) {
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
    
    // MARK: - 1. Obsidian Prism Hero Card
    
    private var heroCard: some View {
        HStack(spacing: 20) {
            // Left: Signature Prism Emblem & Live Pulse
            ZStack(alignment: .bottomTrailing) {
                PrismEmblemView(size: 68, isActive: isRunning || isOSInstalled)
                
                Circle()
                    .fill(isRunning ? ObsidianTheme.emeraldStatus : (isOSInstalled ? ObsidianTheme.cyanAccent : ObsidianTheme.amberStatus))
                    .frame(width: 14, height: 14)
                    .overlay(Circle().stroke(ObsidianTheme.bgCanvas, lineWidth: 2.5))
                    .offset(x: 3, y: 3)
            }
            
            // Middle: Title, Specs & Mode Badge
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Text(vm.name)
                        .font(.system(size: 21, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                    
                    // Mode Pill
                    HStack(spacing: 5) {
                        Circle()
                            .fill(isRunning ? ObsidianTheme.emeraldStatus : (isOSInstalled ? ObsidianTheme.cyanAccent : ObsidianTheme.amberStatus))
                            .frame(width: 6, height: 6)
                        Text(isRunning ? "RUNNING" : (isOSInstalled ? "READY · \(vm.diskUsageGBString)" : "SETUP REQUIRED"))
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background((isRunning ? ObsidianTheme.emeraldStatus : (isOSInstalled ? ObsidianTheme.cyanAccent : ObsidianTheme.amberStatus)).opacity(0.15))
                    .foregroundStyle(isRunning ? ObsidianTheme.emeraldStatus : (isOSInstalled ? ObsidianTheme.cyanAccent : ObsidianTheme.amberStatus))
                    .clipShape(Capsule())
                }
                
                // Clean Spec Pills Row
                HStack(spacing: 8) {
                    specPill(icon: "cpu", text: "\(vm.cpuCores) Cores (HVF)")
                    specPill(icon: "memorychip", text: "\(vm.memoryMB / 1024) GB RAM")
                    specPill(icon: "internaldrive", text: "NVMe \(vm.diskSizeGB) GB")
                    specPill(icon: "sparkles.tv", text: "1440×900 Smooth")
                }
            }
            
            Spacer()
            
            // Right: Primary Controls
            HStack(spacing: 10) {
                if isRunning {
                    glassIconButton(icon: "macwindow", label: "100% 창모드") {
                        backend.exitFullscreenAndRestore100PercentWindow()
                    }
                    
                    glassIconButton(icon: "arrow.up.left.and.arrow.down.right", label: "전체화면") {
                        backend.toggleQemuFullscreen()
                    }
                    
                    Button {
                        backend.stopVM(vm, force: false)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "power")
                            Text("안전 종료")
                                .fontWeight(.semibold)
                        }
                        .font(.subheadline)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(ObsidianTheme.roseDanger.opacity(0.85))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        backend.startVM(vm)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "play.fill")
                                .font(.system(size: 13, weight: .bold))
                            Text(isOSInstalled ? "Windows 부팅" : "Windows 설치 시작")
                                .font(.system(size: 14, weight: .bold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 22)
                        .padding(.vertical, 11)
                        .background(ObsidianTheme.prismGradient)
                        .clipShape(Capsule())
                        .shadow(color: ObsidianTheme.cyanAccent.opacity(0.35), radius: 10, y: 3)
                    }
                    .buttonStyle(.plain)
                    .disabled(!backend.isQemuInstalled)
                }
            }
        }
        .padding(20)
        .background(ObsidianTheme.subtleHeroGlow)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(ObsidianTheme.glassHighlight, lineWidth: 1)
        )
    }
    
    private func specPill(icon: String, text: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 10))
                .foregroundStyle(ObsidianTheme.cyanAccent)
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.8))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
    
    private func glassIconButton(icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                Text(label)
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(.white.opacity(0.9))
            .padding(.horizontal, 13)
            .padding(.vertical, 9)
            .background(ObsidianTheme.cardElevated)
            .clipShape(Capsule())
            .overlay(Capsule().strokeBorder(ObsidianTheme.glassHighlight, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }
    
    // MARK: - 2. Minimal Pill Navigation Bar
    
    private var navigationBar: some View {
        HStack(spacing: 8) {
            ForEach(DetailTab.allCases) { tab in
                let isSelected = (selectedTab == tab)
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        selectedTab = tab
                    }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: tab.icon)
                            .font(.system(size: 12, weight: .semibold))
                        Text(tab.koreanSubtitle)
                            .font(.system(size: 12, weight: isSelected ? .bold : .medium))
                    }
                    .foregroundStyle(isSelected ? .white : .white.opacity(0.55))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(
                        isSelected
                            ? AnyShapeStyle(ObsidianTheme.cardElevated)
                            : AnyShapeStyle(Color.clear)
                    )
                    .clipShape(Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(isSelected ? ObsidianTheme.cyanAccent.opacity(0.5) : Color.clear, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
    }
    
    // MARK: - MODE A: Post-Install Bento Grid (When OS is Installed)
    
    private var postInstallBentoGrid: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("QUICK WORKSPACE CONTROLS")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(ObsidianTheme.cyanAccent)
                Spacer()
                if !backend.guestBridge.lastGuestStatusMessage.isEmpty {
                    Text(backend.guestBridge.lastGuestStatusMessage)
                        .font(.caption.bold())
                        .foregroundStyle(ObsidianTheme.emeraldStatus)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(ObsidianTheme.emeraldStatus.opacity(0.14))
                        .clipShape(Capsule())
                } else {
                    Text("OS 설치 완료 모드 · 원클릭 실시간 제어")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.45))
                }
            }
            
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)], spacing: 14) {
                bentoCard(
                    title: "Mac ↔ Windows 공유 폴더",
                    subtitle: "Finder와 Windows 탐색기 양쪽에서 공유 폴더를 즉시 엽니다",
                    badge: "SHARED DRIVE",
                    icon: "folder.badge.person.crop",
                    accent: ObsidianTheme.cyanAccent
                ) {
                    if let share = vm.sharedFolders.first {
                        try? FileManager.default.createDirectory(atPath: share.hostPath, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(URL(fileURLWithPath: share.hostPath))
                    }
                    if isRunning {
                        backend.sendCommandToWindowsGuest(for: vm, command: "OPEN_EXPLORER")
                    }
                }
                
                bentoCard(
                    title: "100% 원래 창모드 복귀",
                    subtitle: "전체화면 해제 및 1440×900 1:1 창 크기로 즉시 정렬합니다",
                    badge: "WINDOW 1:1",
                    icon: "macwindow.on.rectangle",
                    accent: ObsidianTheme.indigoAccent
                ) {
                    backend.exitFullscreenAndRestore100PercentWindow()
                }
                
                bentoCard(
                    title: "전체화면 전환",
                    subtitle: "Mac 화면 전체를 Windows 화면으로 가득 채웁니다",
                    badge: "FULLSCREEN",
                    icon: "arrow.up.left.and.arrow.down.right",
                    accent: ObsidianTheme.emeraldStatus
                ) {
                    backend.toggleQemuFullscreen()
                }
                
                bentoCard(
                    title: "Windows 초경량 다이어트",
                    subtitle: "Windows 화면 중앙에 다이어트 엔진을 띄워 앱 30종·효과를 제거합니다",
                    badge: "LIVE TURBO",
                    icon: "bolt.shield.fill",
                    accent: ObsidianTheme.amberStatus
                ) {
                    if isRunning {
                        backend.sendCommandToWindowsGuest(for: vm, command: "RUN_OPTIMIZER")
                    } else if let share = vm.sharedFolders.first {
                        NSWorkspace.shared.selectFile(
                            (share.hostPath as NSString).appendingPathComponent("2_Click_Windows_Diet_Turbo_Optimizer.bat"),
                            inFileViewerRootedAtPath: share.hostPath
                        )
                    }
                }
                
                bentoCard(
                    title: isCompactingDisk ? "SSD 압축 진행 중..." : "가상 SSD 용량 회수",
                    subtitle: "현재 \(vm.diskUsageGBString) 사용 중 · 빈 블록을 압축해 Mac 용량을 확보합니다",
                    badge: "DISK SLIM",
                    icon: "internaldrive.fill",
                    accent: ObsidianTheme.cyanAccent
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
                
                bentoCard(
                    title: "OS 재설치 & ISO 마운트",
                    subtitle: "설치 마법사를 열거나 다른 ISO 이미지를 연결합니다",
                    badge: "ISO WIZARD",
                    icon: "opticaldisc.fill",
                    accent: Color.white.opacity(0.6)
                ) {
                    showSetupAssistantSheet = true
                }
            }
            
            // Bottom Sleek Status Strip
            HStack(spacing: 20) {
                Image(systemName: "Checkmark.shield.fill")
                    .foregroundStyle(ObsidianTheme.emeraldStatus)
                Text("활성화된 자동 최적화: Apple Silicon HVF 가속 · 4GB Memory Ballooning · Zoom Interpolation 안티앨리어싱 · UEFI 64MB PFlash")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.6))
                Spacer()
                Button("리소스 변경 →") {
                    selectedTab = .hardware
                }
                .font(.caption.bold())
                .foregroundStyle(ObsidianTheme.cyanAccent)
                .buttonStyle(.plain)
            }
            .padding(16)
            .background(ObsidianTheme.cardSurface)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(ObsidianTheme.glassBorder, lineWidth: 1))
        }
    }
    
    private func bentoCard(
        title: String,
        subtitle: String,
        badge: String,
        icon: String,
        accent: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(accent.opacity(0.14))
                            .frame(width: 38, height: 38)
                        Image(systemName: icon)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(accent)
                    }
                    Spacer()
                    Text(badge)
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(accent.opacity(0.12))
                        .foregroundStyle(accent)
                        .clipShape(Capsule())
                }
                
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.white)
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, minHeight: 122, alignment: .topLeading)
            .background(ObsidianTheme.cardSurface)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(ObsidianTheme.glassBorder, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
    
    // MARK: - MODE B: Pre-Install Onboarding Wizard
    
    private var preInstallWizardSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Step 1: Engine
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 14) {
                    Image(systemName: backend.isQemuInstalled ? "checkmark.circle.fill" : "bolt.trianglebadge.exclamationmark.fill")
                        .font(.title2)
                        .foregroundStyle(backend.isQemuInstalled ? ObsidianTheme.emeraldStatus : ObsidianTheme.amberStatus)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(backend.isQemuInstalled ? "1단계 완료: QEMU & Apple HVF 엔진 준비됨" : "1단계: 가상화 엔진 원클릭 설치 필요")
                            .font(.headline)
                            .foregroundStyle(.white)
                        Text(backend.qemuVersion)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    Spacer()
                    if !backend.isQemuInstalled || !backend.isSwtpmInstalled {
                        Button {
                            backend.installEngineViaHomebrew()
                        } label: {
                            Text(backend.isInstallingEngine ? "설치 중..." : "⚡ 엔진 1분 자동 설치")
                                .font(.caption.bold())
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(ObsidianTheme.amberStatus)
                                .foregroundStyle(.black)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(16)
            .background(ObsidianTheme.cardSurface)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(ObsidianTheme.glassBorder, lineWidth: 1))
            
            // Step 2: ISO Mount
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Image(systemName: (vm.isoPath?.isEmpty == false) ? "checkmark.circle.fill" : "2.circle.fill")
                        .font(.title2)
                        .foregroundStyle((vm.isoPath?.isEmpty == false) ? ObsidianTheme.emeraldStatus : ObsidianTheme.cyanAccent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("2단계: Windows 11 ARM64 설치 ISO 선택")
                            .font(.headline)
                            .foregroundStyle(.white)
                        Text(vm.isoPath ?? "ISO 파일을 연결하고 상단의 [Windows 설치 시작]만 누르면 TPM 우회와 드라이버 설치가 모두 자동으로 진행됩니다.")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.55))
                            .lineLimit(1)
                    }
                    Spacer()
                    Link("MS 공식 ISO 받기", destination: URL(string: "https://www.microsoft.com/ko-kr/software-download/windows11arm64")!)
                        .font(.caption.bold())
                        .foregroundStyle(ObsidianTheme.cyanAccent)
                    Button("ISO 파일 선택...") {
                        pickISO { path in
                            vm.isoPath = path
                            store.updateVM(vm)
                        }
                    }
                    .buttonStyle(.bordered)
                    if vm.isoPath != nil {
                        Button("해제") {
                            vm.isoPath = nil
                            store.updateVM(vm)
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
            .padding(16)
            .background(ObsidianTheme.cardSurface)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(ObsidianTheme.glassBorder, lineWidth: 1))
        }
    }
    
    // MARK: - Hardware Section
    
    private var hardwareSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("가상머신 이름")
                        .frame(width: 150, alignment: .leading)
                        .foregroundStyle(.white.opacity(0.8))
                    TextField("이름", text: $vm.name)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: vm.name) { _, _ in store.updateVM(vm) }
                }
                
                HStack {
                    Text("CPU 코어 할당")
                        .frame(width: 150, alignment: .leading)
                        .foregroundStyle(.white.opacity(0.8))
                    Stepper("\(vm.cpuCores) 코어 (Apple Silicon HVF 가속)", value: $vm.cpuCores, in: 2...16, step: 2)
                        .onChange(of: vm.cpuCores) { _, _ in store.updateVM(vm) }
                }
                
                HStack {
                    Text("메모리 (RAM)")
                        .frame(width: 150, alignment: .leading)
                        .foregroundStyle(.white.opacity(0.8))
                    Picker("", selection: $vm.memoryMB) {
                        Text("4 GB (4096 MB) - 16GB Mac 최적").tag(4096)
                        Text("8 GB (8192 MB)").tag(8192)
                        Text("12 GB (12288 MB)").tag(12288)
                        Text("16 GB (16384 MB)").tag(16384)
                    }
                    .frame(width: 260)
                    .onChange(of: vm.memoryMB) { _, _ in store.updateVM(vm) }
                }
                
                Divider().overlay(ObsidianTheme.glassBorder)
                
                Toggle("TPM 2.0 보안 우회 및 무인 응답 활성화", isOn: $vm.enableTPM)
                    .onChange(of: vm.enableTPM) { _, _ in store.updateVM(vm) }
                
                Toggle("UEFI 부트 펌웨어 및 64MB NVRAM 활성화", isOn: $vm.enableUEFI)
                    .onChange(of: vm.enableUEFI) { _, _ in store.updateVM(vm) }
                
                Toggle("macOS CoreAudio 사운드 출력 연동", isOn: $vm.enableAudio)
                    .onChange(of: vm.enableAudio) { _, _ in store.updateVM(vm) }
            }
            .padding(20)
            .background(ObsidianTheme.cardSurface)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(ObsidianTheme.glassBorder, lineWidth: 1))
            .disabled(isRunning)
        }
    }
    
    // MARK: - Integration Section
    
    private var integrationSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Mac ↔ Windows 공유 폴더")
                    .font(.headline)
                    .foregroundStyle(.white)
                
                ForEach(vm.sharedFolders) { folder in
                    HStack {
                        Image(systemName: "folder.fill")
                            .foregroundStyle(ObsidianTheme.cyanAccent)
                        VStack(alignment: .leading) {
                            Text(folder.name)
                                .font(.subheadline.bold())
                            Text(folder.hostPath)
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.5))
                        }
                        Spacer()
                        Button("열기") {
                            NSWorkspace.shared.open(URL(fileURLWithPath: folder.hostPath))
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(12)
                    .background(ObsidianTheme.cardElevated)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
            .padding(20)
            .background(ObsidianTheme.cardSurface)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(ObsidianTheme.glassBorder, lineWidth: 1))
        }
    }
    
    // MARK: - Console Section
    
    private var consoleSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            let fullCmd = ([vm.architecture.qemuBinaryName] + backend.buildQemuArguments(for: vm)).joined(separator: " \\\n  ")
            ScrollView(.horizontal) {
                Text(fullCmd)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(12)
            }
            .background(Color.black.opacity(0.6))
            .foregroundStyle(ObsidianTheme.cyanAccent)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(ObsidianTheme.glassBorder, lineWidth: 1))
            
            ScrollView {
                Text(backend.vmLogs[vm.id] ?? "실행 로그 대기 중...")
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(12)
            }
            .frame(height: 260)
            .background(Color.black.opacity(0.6))
            .foregroundStyle(.white.opacity(0.85))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(ObsidianTheme.glassBorder, lineWidth: 1))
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
