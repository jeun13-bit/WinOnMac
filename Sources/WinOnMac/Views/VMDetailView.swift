import SwiftUI
import UniformTypeIdentifiers

struct VMDetailView: View {
    @Binding var vm: VMConfig
    @ObservedObject var store: VMStore
    @ObservedObject var backend: QEMUBackendService
    
    @State private var activeSheet: InspectorSheet? = nil
    @State private var isCompactingDisk: Bool = false
    @State private var localStatusMessage: String = String(localized: "준비 완료")
    @State private var alertMessage: String?
    @State private var showAlert: Bool = false
    @State private var confirmRestore: Bool = false
    @State private var confirmOverwriteSnapshot: Bool = false
    @State private var confirmForceStop: Bool = false
    
    enum InspectorSheet: String, Identifiable {
        case hardware
        case integration
        case isoWizard
        case monitoring
        case console
        
        var id: String { rawValue }
        
        var title: String {
            switch self {
            case .hardware: return String(localized: "하드웨어 리소스 설정 (CPU · RAM · 오디오)")
            case .integration: return String(localized: "Mac ↔ Windows 공유 폴더 & 네트워크")
            case .isoWizard: return String(localized: "Windows ISO 마운트 & OS 재설치 마법사")
            case .monitoring: return String(localized: "시스템 진단 & 실시간 텔레메트리")
            case .console: return String(localized: "가상화 엔진 로그")
            }
        }
        
        var icon: String {
            switch self {
            case .hardware: return "cpu"
            case .integration: return "folder.badge.person.crop"
            case .isoWizard: return "opticaldisc.fill"
            case .monitoring: return "waveform.path.ecg"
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
    
    var isPaused: Bool {
        status == .paused
    }
    
    var isOSInstalled: Bool {
        vm.isOSInstalled
    }
    
    var effectiveStatusMessage: String {
        if !backend.guestBridge.lastGuestStatusMessage.isEmpty {
            return backend.guestBridge.lastGuestStatusMessage
        }
        return localStatusMessage
    }
    
    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    heroScreen
                    specStrip
                    
                    if isOSInstalled {
                        FileTransferList(bridge: backend.guestBridge)
                        quickActionsSection
                        snapshotSection
                    } else {
                        VStack(alignment: .leading, spacing: 10) {
                            SectionHeader(title: String(localized: "Windows 설치 준비"))
                            preInstallWizardSection
                        }
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 20)
                .frame(maxWidth: 980)
                .frame(maxWidth: .infinity)
            }
            
            statusBar
        }
        .background(ObsidianTheme.bgCanvas)
        .dropDestination(for: URL.self) { dropped, _ in
            let urls = dropped.filter(\.isFileURL)
            guard isRunning, !urls.isEmpty else {
                localStatusMessage = String(localized: "Windows가 켜져 있을 때 파일을 끌어다 놓으면 Windows 바탕화면으로 보냅니다.")
                return false
            }
            backend.guestBridge.sendFilesToWindows(urls)
            return true
        }
        .navigationTitle(vm.name)
        .navigationSubtitle(statusText)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                settingsMenu
            }
        }
        .sheet(item: $activeSheet) { sheet in
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    Image(systemName: sheet.icon)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    Text(sheet.title)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    Button("완료") {
                        activeSheet = nil
                    }
                    .keyboardShortcut(.defaultAction)
                }
                Divider()
                
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        switch sheet {
                        case .hardware:
                            hardwareSection
                        case .integration:
                            integrationSection
                        case .isoWizard:
                            preInstallWizardSection
                        case .monitoring:
                            MonitoringDashboardView(
                                vm: $vm,
                                store: store,
                                backend: backend,
                                diagnostics: backend.diagnostics
                            )
                        case .console:
                            consoleSection
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
            .padding(24)
            .frame(minWidth: 700, idealWidth: 760, minHeight: 480, idealHeight: 540)
            .background(ObsidianTheme.bgCanvas)
        }
        .alert("WinOnMac 알림", isPresented: $showAlert) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(alertMessage ?? "")
        }
        .confirmationDialog("Windows를 강제 종료할까요?", isPresented: $confirmForceStop, titleVisibility: .visible) {
            Button("강제 종료", role: .destructive) {
                backend.guestBridge.lastGuestStatusMessage = ""
                localStatusMessage = String(localized: "Windows를 강제 종료했습니다.")
                backend.stopVM(vm, force: true)
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("전원 코드를 뽑는 것과 같습니다. 저장하지 않은 작업이 사라지고 Windows 파일이 손상될 수 있습니다.")
        }
        .confirmationDialog("저장된 스냅샷을 덮어쓸까요?", isPresented: $confirmOverwriteSnapshot, titleVisibility: .visible) {
            Button("덮어쓰기", role: .destructive) { saveSnapshot() }
            Button("취소", role: .cancel) {}
        } message: {
            Text("스냅샷 저장 칸은 1개입니다. 지금 상태로 저장하면 이전 스냅샷은 사라집니다.")
        }
        .onAppear { backend.guestBridge.clipboardSharingEnabled = vm.enableClipboardSharing }
        .onChange(of: vm.enableClipboardSharing) { _, enabled in
            backend.guestBridge.clipboardSharingEnabled = enabled
        }
        .confirmationDialog("스냅샷 시점으로 복원할까요?", isPresented: $confirmRestore, titleVisibility: .visible) {
            Button("복원", role: .destructive) {
                backend.restoreAPFSSnapshot(for: vm) { msg in
                    localStatusMessage = msg
                }
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("지금의 Windows 디스크가 스냅샷 시점 상태로 바뀝니다. 스냅샷 이후에 저장한 파일과 설치한 프로그램은 사라집니다.")
        }
        .onChange(of: status) { _, newStatus in
            if newStatus == .error {
                localStatusMessage = String(localized: "가상머신 실행 중 오류가 감지되었습니다. 툴바의 [설정 › 시스템 진단]을 확인하세요.")
            } else if newStatus == .paused {
                localStatusMessage = String(localized: "Windows를 일시정지했습니다. CPU 사용이 0%가 됩니다.")
            } else if newStatus == .running {
                localStatusMessage = String(localized: "Windows 11 가상머신이 실행 중입니다.")
            } else if newStatus == .stopped {
                localStatusMessage = String(localized: "가상머신이 안전하게 종료되었습니다.")
            }
        }
    }
    
    private var isShuttingDown: Bool {
        backend.shuttingDownVMs.contains(vm.id)
    }
    
    private var statusText: String {
        if isShuttingDown { return String(localized: "종료 중") }
        if isRunning { return status == .starting ? String(localized: "시작 중") : String(localized: "실행 중") }
        if isPaused { return String(localized: "일시정지됨") }
        if status == .error { return String(localized: "오류") }
        return isOSInstalled ? String(localized: "꺼짐") : String(localized: "설치 필요")
    }
    
    private var statusColor: Color {
        if isRunning { return ObsidianTheme.emeraldStatus }
        if isPaused { return ObsidianTheme.amberStatus }
        if status == .error { return ObsidianTheme.roseDanger }
        return Color(white: 0.6)
    }
    
    // MARK: - 1. Hero Screen (VM display preview + primary controls)
    
    private var heroScreen: some View {
        VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top) {
                    HStack(spacing: 12) {
                        WindowsGlyph(size: 22, color: .white.opacity(0.95))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(vm.name)
                                .font(.system(size: 19, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(vm.osVersion)
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.7))
                        }
                    }
                    Spacer()
                    HStack(spacing: 6) {
                        Circle().fill(statusColor).frame(width: 7, height: 7)
                        Text(statusText)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.black.opacity(0.25), in: Capsule())
                }
                
                Spacer(minLength: 16)
                heroCenterContent
                Spacer(minLength: 16)
                
                if isRunning || isPaused {
                    heroControlBar
                }
        }
        .padding(20)
        .frame(maxWidth: .infinity)
        .frame(height: 260)
        .background {
            ZStack {
                Rectangle()
                    .fill(isRunning || isPaused ? ObsidianTheme.heroLive : ObsidianTheme.heroIdle)
                // Soft "bloom" highlight
                Circle()
                    .fill(.white.opacity(isRunning ? 0.16 : 0.06))
                    .frame(width: 320, height: 320)
                    .blur(radius: 70)
                    .offset(x: 160, y: -90)
            }
            .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.white.opacity(0.08), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
        .animation(.easeInOut(duration: 0.25), value: status)
    }
    
    @ViewBuilder
    private var heroCenterContent: some View {
        HStack {
            Spacer()
            if isRunning {
                VStack(spacing: 6) {
                    Image(systemName: "macwindow.on.rectangle")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(.white.opacity(0.9))
                    Text("Windows가 별도 창에서 실행 중입니다")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.white.opacity(0.75))
                    Button("Windows 창 보기") {
                        backend.activateQemuWindow()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .underline()
                }
            } else {
                let isInstall = !isOSInstalled && !isPaused
                let title = isPaused ? String(localized: "재개") : (isInstall ? String(localized: "설치 시작") : String(localized: "Windows 시작"))
                let enabled = isPaused || backend.isQemuInstalled
                Button {
                    backend.guestBridge.lastGuestStatusMessage = ""
                    if isPaused {
                        backend.resumeVM(vm)
                        localStatusMessage = String(localized: "Windows 창이 다시 열리며 일시정지 상태에서 복귀했습니다.")
                    } else {
                        localStatusMessage = String(localized: "Windows 11 가상머신을 부팅하고 있습니다...")
                        backend.startVM(vm)
                    }
                } label: {
                    VStack(spacing: 10) {
                        Circle()
                            .fill(.white)
                            .frame(width: 64, height: 64)
                            .overlay(
                                Image(systemName: "play.fill")
                                    .font(.system(size: 24, weight: .bold))
                                    .foregroundStyle(Color(red: 0.07, green: 0.36, blue: 0.82))
                                    .offset(x: 2)
                            )
                            .shadow(color: .black.opacity(0.3), radius: 10, y: 4)
                        Text(title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!enabled)
                .opacity(enabled ? 1 : 0.45)
                .help(enabled ? title : String(localized: "먼저 가상화 엔진을 설치하세요"))
                .keyboardShortcut("r", modifiers: .command)
            }
            Spacer()
        }
    }
    
    private var heroControlBar: some View {
        HStack(spacing: 8) {
            if isRunning {
                HeroControlButton(title: String(localized: "100% 창모드"), systemImage: "macwindow") {
                    backend.guestBridge.lastGuestStatusMessage = ""
                    localStatusMessage = String(localized: "Windows 창을 \(vm.displayResolution) (100% 원래 크기)로 정렬했습니다.")
                    backend.exitFullscreenAndRestore100PercentWindow()
                }
                HeroControlButton(title: String(localized: "전체화면"), systemImage: "arrow.up.left.and.arrow.down.right") {
                    backend.guestBridge.lastGuestStatusMessage = ""
                    localStatusMessage = String(localized: "Windows 전체화면 모드를 전환했습니다.")
                    backend.toggleQemuFullscreen()
                }
                if status == .running {
                    HeroControlButton(title: String(localized: "일시정지"), systemImage: "pause.fill") {
                        backend.pauseVM(vm)
                        localStatusMessage = String(localized: "Windows 창을 숨기고 일시정지했습니다. CPU 사용이 0%가 됩니다.")
                    }
                }
            }
            Spacer()
            if isShuttingDown {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small).tint(.white)
                    Text("Windows 종료 중...")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.85))
                }
                HeroControlButton(title: String(localized: "강제 종료"), systemImage: "bolt.slash", role: .destructive) {
                    confirmForceStop = true
                }
            } else {
                HeroControlButton(title: String(localized: "종료"), systemImage: "power", role: .destructive) {
                    backend.guestBridge.lastGuestStatusMessage = ""
                    localStatusMessage = String(localized: "Windows에 종료 신호를 보냈습니다. Windows가 스스로 종료되면 창이 닫힙니다.")
                    backend.stopVM(vm, force: false)
                }
            }
        }
    }
    
    // MARK: - 2. Spec Strip
    
    private var specStrip: some View {
        let usedGB = Double(vm.diskUsageBytes) / (1024 * 1024 * 1024)
        let ratio = min(1, usedGB / Double(max(1, vm.diskSizeGB)))
        return HStack(spacing: 10) {
            SpecTile(icon: "cpu", label: String(localized: "프로세서"), value: String(localized: "\(vm.cpuCores)코어"))
            SpecTile(icon: "memorychip", label: String(localized: "메모리"), value: "\(vm.memoryMB / 1024) GB")
            SpecTile(icon: "internaldrive", label: String(localized: "디스크"), value: String(format: "%.1f / %d GB", usedGB, vm.diskSizeGB)) {
                ProgressView(value: ratio)
                    .progressViewStyle(.linear)
                    .controlSize(.mini)
                    .tint(ratio > 0.85 ? ObsidianTheme.amberStatus : Color.accentColor)
            }
            SpecTile(icon: "display", label: String(localized: "해상도"), value: vm.displayResolution.replacingOccurrences(of: "x", with: " × "))
        }
        .fixedSize(horizontal: false, vertical: true)
        .contextMenu {
            Button("하드웨어 설정...") { activeSheet = .hardware }
        }
    }
    
    // MARK: - 3. Quick Actions Grid
    
    private var quickActionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: String(localized: "빠른 작업"))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 270), spacing: 10)], spacing: 10) {
                ActionTile(
                    icon: "folder.fill",
                    tint: .blue,
                    title: String(localized: "공유 폴더 열기"),
                    subtitle: isRunning ? String(localized: "Finder와 Windows 탐색기에서 함께 엽니다") : String(localized: "Mac Finder에서 Windows 공유 폴더를 엽니다")
                ) {
                    if let share = vm.sharedFolders.first {
                        try? FileManager.default.createDirectory(atPath: share.hostPath, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(URL(fileURLWithPath: share.hostPath))
                    }
                    if isRunning {
                        backend.sendCommandToWindowsGuest(for: vm, command: "OPEN_EXPLORER")
                        localStatusMessage = String(localized: "Mac Finder와 Windows 탐색기에서 공유 폴더를 열었습니다.")
                    } else {
                        localStatusMessage = String(localized: "Mac Finder에서 Windows 공유 폴더를 열었습니다.")
                    }
                }
                
                ActionTile(
                    icon: "arrow.up.doc.fill",
                    tint: .green,
                    title: String(localized: "Windows로 파일 보내기"),
                    subtitle: isRunning ? String(localized: "Windows 바탕화면에 저장합니다 · 이 창이나 Windows 화면에 끌어다 놓아도 됩니다") : String(localized: "Windows가 켜져 있을 때 사용할 수 있습니다"),
                    isEnabled: isRunning
                ) {
                    let panel = NSOpenPanel()
                    panel.allowsMultipleSelection = true
                    panel.canChooseDirectories = false
                    panel.prompt = String(localized: "Windows로 보내기")
                    // begin (not runModal) keeps the app's timers and the guest bridge running while the panel is open
                    panel.begin { response in
                        if response == .OK, !panel.urls.isEmpty {
                            backend.guestBridge.sendFilesToWindows(panel.urls)
                        }
                    }
                }
                
                ActionTile(
                    icon: "doc.on.clipboard.fill",
                    tint: .purple,
                    title: String(localized: "클립보드 공유"),
                    subtitle: String(localized: "Mac과 Windows에서 복사한 텍스트를 자동 동기화합니다"),
                    action: toggleClipboard
                ) {
                    Toggle("", isOn: Binding(
                        get: { vm.enableClipboardSharing },
                        set: { _ in toggleClipboard() }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                }
                
                ActionTile(
                    icon: "bolt.fill",
                    tint: .orange,
                    title: String(localized: "Windows 다이어트"),
                    subtitle: isRunning ? String(localized: "Windows에서 내용 확인 후 시작 · 복원 지점 자동 생성") : String(localized: "실행 중에 누르면 Windows에서 바로 실행됩니다")
                ) {
                    if isRunning {
                        localStatusMessage = String(localized: "Windows 화면 중앙에 초경량 다이어트 도구를 실행합니다...")
                        backend.sendCommandToWindowsGuest(for: vm, command: "RUN_OPTIMIZER")
                    } else if let share = vm.sharedFolders.first {
                        localStatusMessage = String(localized: "Windows 실행 중에 누르시면 화면에서 바로 실행됩니다.")
                        NSWorkspace.shared.selectFile(
                            ((share.hostPath as NSString).appendingPathComponent(QEMUBackendService.shareToolsFolderName) as NSString)
                                .appendingPathComponent("2_Click_Windows_Diet_Turbo_Optimizer.bat"),
                            inFileViewerRootedAtPath: share.hostPath
                        )
                    }
                }
                
                ActionTile(
                    icon: "arrow.down.right.and.arrow.up.left",
                    tint: .teal,
                    title: isCompactingDisk ? String(localized: "디스크 압축 중...") : String(localized: "디스크 용량 회수"),
                    subtitle: (isRunning || isPaused) ? String(localized: "Windows를 종료한 뒤 사용할 수 있습니다") : String(localized: "빈 블록을 압축해 Mac 저장공간을 확보합니다"),
                    isEnabled: !isRunning && !isPaused && !isCompactingDisk
                ) {
                    guard !isRunning && !isPaused && !isCompactingDisk else {
                        backend.guestBridge.lastGuestStatusMessage = ""
                        localStatusMessage = String(localized: "가상머신이 완전히 종료된 상태에서 디스크 용량 회수를 실행할 수 있습니다.")
                        return
                    }
                    isCompactingDisk = true
                    localStatusMessage = String(localized: "가상 디스크 빈 공간 압축을 진행하고 있습니다...")
                    backend.compactVirtualDisk(for: vm) { msg in
                        isCompactingDisk = false
                        localStatusMessage = msg
                    }
                } accessory: {
                    if isCompactingDisk {
                        ProgressView().controlSize(.small)
                    }
                }
            }
        }
    }
    
    private func toggleClipboard() {
        vm.enableClipboardSharing.toggle()
        store.updateVM(vm)
        localStatusMessage = vm.enableClipboardSharing ? String(localized: "양방향 클립보드 공유가 켜졌습니다.") : String(localized: "양방향 클립보드 공유가 꺼졌습니다.")
    }
    
    // MARK: - 4. Snapshot
    
    private var snapshotSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: String(localized: "스냅샷"))
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.green.gradient)
                    .frame(width: 32, height: 32)
                    .overlay(
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                    )
                VStack(alignment: .leading, spacing: 3) {
                    Text(backend.hasSnapshot(for: vm) ? String(localized: "복원 지점 있음") : String(localized: "복원 지점 없음"))
                        .font(.system(size: 13, weight: .semibold))
                    Text(backend.isVMOff(vm) ? backend.snapshotInfoString(for: vm) : String(localized: "Windows를 종료하면 저장하거나 복원할 수 있습니다"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 12)
                if backend.hasSnapshot(for: vm) {
                    Button("복원...") {
                        confirmRestore = true
                    }
                    .controlSize(.regular)
                    .disabled(!backend.isVMOff(vm) || backend.busyDisks.contains(vm.id))
                }
                Button("지금 저장") {
                    if backend.hasSnapshot(for: vm) {
                        confirmOverwriteSnapshot = true
                    } else {
                        saveSnapshot()
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(!backend.isVMOff(vm) || backend.busyDisks.contains(vm.id))
            }
            .padding(14)
            .background(ObsidianTheme.cardSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(ObsidianTheme.glassBorder.opacity(0.7), lineWidth: 1)
            )
        }
    }
    
    // MARK: - 5. Status Bar & Toolbar Menu
    
    private var statusBar: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                Circle().fill(statusColor).frame(width: 6, height: 6)
                Text(effectiveStatusMessage)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .textSelection(.enabled)
                Spacer()
                if backend.guestBridge.isAgentConnected && isRunning {
                    Label("게스트 에이전트 연결됨", systemImage: "link")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
        }
        .background(.bar)
    }
    
    private var settingsMenu: some View {
        Menu {
            Section("가상머신 설정") {
                Button {
                    activeSheet = .hardware
                } label: {
                    Label("하드웨어 (CPU · RAM · 해상도)", systemImage: "cpu")
                }
                Button {
                    activeSheet = .integration
                } label: {
                    Label("공유 폴더 & 네트워크", systemImage: "folder.badge.person.crop")
                }
                Button {
                    activeSheet = .isoWizard
                } label: {
                    Label("ISO 마운트 & 재설치", systemImage: "opticaldisc")
                }
            }
            Section("언어 · Language") {
                ForEach([("ko", "한국어"), ("en", "English")], id: \.0) { code, name in
                    Button {
                        switchAppLanguage(to: code)
                    } label: {
                        if currentAppLanguage == code {
                            Label(name, systemImage: "checkmark")
                        } else {
                            Text(name)
                        }
                    }
                }
            }
            Section("진단") {
                Button {
                    activeSheet = .monitoring
                } label: {
                    Label("시스템 진단 & 모니터링", systemImage: "waveform.path.ecg")
                }
                Button {
                    activeSheet = .console
                } label: {
                    Label("엔진 로그", systemImage: "terminal")
                }
            }
        } label: {
            Label("설정", systemImage: "slider.horizontal.3")
        }
        .help("가상머신 설정 및 진단 도구")
    }
    
    private func saveSnapshot() {
        backend.createAPFSSnapshot(for: vm) { msg in
            localStatusMessage = msg
        }
    }
    
    private var currentAppLanguage: String {
        (Bundle.main.preferredLocalizations.first ?? "ko").hasPrefix("en") ? "en" : "ko"
    }
    
    /// Stores the choice for this app only. The text is loaded at launch, so the app reopens itself,
    /// but only while every Windows is off: quitting the manager stops a running Windows.
    private func switchAppLanguage(to code: String) {
        guard code != currentAppLanguage else { return }
        UserDefaults.standard.set([code, code == "ko" ? "en" : "ko"], forKey: "AppleLanguages")
        let anyRunning = backend.vmStatuses.values.contains { $0 != .stopped && $0 != .error }
        if anyRunning || !backend.busyDisks.isEmpty {
            localStatusMessage = code == "en"
                ? "Language set to English. It applies the next time WinOnMac opens (after Windows is shut down)."
                : "한국어로 설정했습니다. Windows를 끈 뒤 WinOnMac을 다시 열면 적용됩니다."
            return
        }
        let appURL = Bundle.main.bundleURL
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: appURL, configuration: config) { _, error in
            // Only quit once the new copy is up; otherwise stay open (the language applies next launch)
            guard error == nil else { return }
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }
    
    // MARK: - Pre-Install Onboarding Wizard
    
    private var preInstallWizardSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 14) {
                    Image(systemName: backend.isQemuInstalled ? "checkmark.circle.fill" : "bolt.trianglebadge.exclamationmark.fill")
                        .font(.title2)
                        .foregroundStyle(backend.isQemuInstalled ? .green : .orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(backend.isQemuInstalled ? String(localized: "1단계 완료: 가상화 엔진 준비됨") : String(localized: "1단계: 가상화 엔진 원클릭 설치 필요"))
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Text(backend.qemuVersion)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !backend.isQemuInstalled {
                        Button(backend.isInstallingEngine ? String(localized: "설치 중...") : String(localized: "엔진 자동 설치")) {
                            backend.installEngineViaHomebrew()
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .disabled(backend.isInstallingEngine)
                    }
                }
                
                if !backend.engineInstallLog.isEmpty {
                    ScrollView {
                        Text(backend.engineInstallLog)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 110)
                    .padding(8)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }
            .padding(14)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 1))
            
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Image(systemName: (vm.isoPath?.isEmpty == false) ? "checkmark.circle.fill" : "2.circle.fill")
                        .font(.title2)
                        .foregroundStyle((vm.isoPath?.isEmpty == false) ? .green : Color.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("2단계: Windows 11 ARM64 설치 ISO 선택")
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Text(vm.isoPath ?? String(localized: "ISO 파일을 연결하고 상단의 [Windows 설치 시작]만 누르면 TPM 우회와 드라이버 설치가 모두 자동으로 진행됩니다."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Link("MS 공식 ISO 받기", destination: URL(string: "https://www.microsoft.com/software-download/windows11arm64")!)
                        .font(.caption.weight(.medium))
                    Button("ISO 파일 선택...") {
                        pickISO { path in
                            vm.isoPath = path
                            store.updateVM(vm)
                        }
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    if vm.isoPath != nil {
                        Button("해제") {
                            vm.isoPath = nil
                            store.updateVM(vm)
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderless)
                    }
                }
            }
            .padding(14)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 1))
        }
    }
    
    // MARK: - Sheet Sections (Hardware, Integration, Console)
    
    private var hardwareSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            if isRunning {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(.orange)
                    Text("가상머신이 실행 중일 때는 하드웨어 사양을 변경할 수 없습니다. [안전 종료] 후 변경해 주세요.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("가상머신 이름")
                        .frame(width: 150, alignment: .leading)
                        .foregroundStyle(.primary)
                    TextField("이름", text: $vm.name)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: vm.name) { _, _ in store.updateVM(vm) }
                }
                
                HStack {
                    Text("CPU 코어 할당")
                        .frame(width: 150, alignment: .leading)
                        .foregroundStyle(.primary)
                    Stepper("\(vm.cpuCores) 코어 (최대 \(HostHardwareProfile.maxSafeCores) 코어)", value: $vm.cpuCores, in: 2...HostHardwareProfile.maxSafeCores, step: 2)
                        .onChange(of: vm.cpuCores) { _, _ in store.updateVM(vm) }
                }
                
                HStack {
                    Text("메모리 (RAM)")
                        .frame(width: 150, alignment: .leading)
                        .foregroundStyle(.primary)
                    Picker("", selection: $vm.memoryMB) {
                        ForEach(HostHardwareProfile.memoryOptionsMB, id: \.self) { mb in
                            let gb = Double(mb) / 1024.0
                            let label = (mb == HostHardwareProfile.recommendedMemoryMB)
                                ? String(format: String(localized: "%.0f GB (%d MB) - 현재 Mac 권장"), gb, mb)
                                : String(format: "%.0f GB (%d MB)", gb, mb)
                            Text(label).tag(mb)
                        }
                    }
                    .frame(width: 280)
                    .onChange(of: vm.memoryMB) { _, _ in store.updateVM(vm) }
                }
                
                HStack {
                    Text("기본 화면 해상도")
                        .frame(width: 150, alignment: .leading)
                        .foregroundStyle(.primary)
                    Picker("", selection: $vm.displayResolution) {
                        ForEach(HostHardwareProfile.resolutionPresets, id: \.id) { preset in
                            Text(preset.label).tag(preset.id)
                        }
                    }
                    .frame(width: 280)
                    .onChange(of: vm.displayResolution) { _, _ in store.updateVM(vm) }
                }
                
                Divider()
                
                Toggle("TPM 2.0 보안 우회 및 무인 응답 활성화", isOn: $vm.enableTPM)
                    .onChange(of: vm.enableTPM) { _, _ in store.updateVM(vm) }
                
                Toggle("UEFI 부트 펌웨어 및 64MB NVRAM 활성화", isOn: $vm.enableUEFI)
                    .onChange(of: vm.enableUEFI) { _, _ in store.updateVM(vm) }
                
                Toggle("macOS CoreAudio 사운드 출력 연동", isOn: $vm.enableAudio)
                    .onChange(of: vm.enableAudio) { _, _ in store.updateVM(vm) }
            }
            .padding(16)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 1))
            .disabled(!backend.isVMOff(vm))
        }
    }
    
    private var integrationSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Mac ↔ Windows 공유 폴더")
                    .font(.headline)
                    .foregroundStyle(.primary)
                
                ForEach(vm.sharedFolders) { folder in
                    HStack {
                        Image(systemName: "folder.fill")
                            .foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading) {
                            Text(folder.name)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                            Text(folder.hostPath)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("열기") {
                            NSWorkspace.shared.open(URL(fileURLWithPath: folder.hostPath))
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                    }
                    .padding(10)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
            .padding(16)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 1))
        }
    }
    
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
                Text(backend.vmLogs[vm.id] ?? String(localized: "실행 로그 대기 중..."))
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(12)
            }
            .frame(height: 280)
            .background(Color.black.opacity(0.6))
            .foregroundStyle(Color(white: 0.88))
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

/// Files on their way to the Windows desktop. Observes the bridge directly so progress updates redraw.
struct FileTransferList: View {
    @ObservedObject var bridge: GuestBridgeServer
    
    var body: some View {
        if !bridge.transfers.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    SectionHeader(title: String(localized: "파일 전송"))
                    Spacer()
                    if bridge.transfers.contains(where: { $0.state != .waiting && $0.state != .sending }) {
                        Button("완료 항목 지우기") { bridge.clearFinishedTransfers() }
                            .buttonStyle(.link)
                            .font(.system(size: 11.5))
                    }
                }
                VStack(spacing: 8) {
                    ForEach(bridge.transfers) { t in
                        row(t)
                    }
                    if let hint = waitingHint {
                        Divider()
                        Label(hint, systemImage: "info.circle")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.04)))
            }
        }
    }
    
    private func row(_ t: FileTransfer) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon(t.state))
                .foregroundStyle(color(t.state))
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                Text(t.name).font(.system(size: 12.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
                if t.state == .sending && t.size > 0 {
                    ProgressView(value: Double(t.sent), total: Double(t.size))
                        .controlSize(.small)
                }
            }
            Spacer(minLength: 8)
            Text(detail(t))
                .font(.system(size: 11.5).monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
    
    /// Why waiting files are not moving, with the one step that unblocks them.
    private var waitingHint: String? {
        guard bridge.transfers.contains(where: { $0.state == .waiting }) else { return nil }
        switch bridge.helperState {
        case .ready: return nil
        case .needsUpdate:
            return String(localized: "Windows 도우미가 예전 버전이라 파일을 받지 못합니다. Windows의 MAC SHARED 드라이브의 WinOnMac 폴더에서 1_Click_Install_Network_And_Display.bat을 한 번 실행해 주세요. 업데이트되면 바로 전송이 시작됩니다.")
        case .notConnected:
            return String(localized: "Windows 도우미가 연결되지 않았습니다. Windows가 다 켜지면 자동으로 전송됩니다. 계속 이 상태라면 MAC SHARED 드라이브 WinOnMac 폴더의 1_Click_Install_Network_And_Display.bat을 실행해 주세요.")
        }
    }
    
    private func detail(_ t: FileTransfer) -> String {
        let total = ByteCountFormatter.string(fromByteCount: t.size, countStyle: .file)
        switch t.state {
        case .waiting:
            switch bridge.helperState {
            case .needsUpdate: return String(localized: "도우미 업데이트 필요 · \(total)")
            case .notConnected: return String(localized: "도우미 연결 대기 · \(total)")
            case .ready: return String(localized: "대기 중 · \(total)")
            }
        case .sending:
            let sent = ByteCountFormatter.string(fromByteCount: t.sent, countStyle: .file)
            return t.sent >= t.size && t.size > 0 ? String(localized: "저장 중...") : "\(sent) / \(total)"
        case .done: return t.incoming ? String(localized: "Mac 다운로드 폴더에 저장됨") : String(localized: "바탕화면에 저장됨")
        case .failed(let why): return why
        }
    }
    
    private func icon(_ s: FileTransfer.State) -> String {
        switch s {
        case .waiting: return "clock"
        case .sending: return "arrow.left.arrow.right.circle"
        case .done: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }
    
    private func color(_ s: FileTransfer.State) -> Color {
        switch s {
        case .waiting: return .secondary
        case .sending: return .blue
        case .done: return .green
        case .failed: return .orange
        }
    }
}
