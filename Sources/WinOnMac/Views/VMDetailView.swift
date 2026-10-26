import SwiftUI
import UniformTypeIdentifiers

struct VMDetailView: View {
    @Binding var vm: VMConfig
    @ObservedObject var store: VMStore
    @ObservedObject var backend: QEMUBackendService
    
    @State private var activeSheet: InspectorSheet? = nil
    @State private var isCompactingDisk: Bool = false
    @State private var localStatusMessage: String = "준비 완료 · 원클릭으로 Windows 창 크기, 전체화면, 초경량 다이어트를 제어하세요."
    @State private var alertMessage: String?
    @State private var showAlert: Bool = false
    
    enum InspectorSheet: String, Identifiable {
        case hardware
        case integration
        case isoWizard
        case monitoring
        case console
        
        var id: String { rawValue }
        
        var title: String {
            switch self {
            case .hardware: return "하드웨어 리소스 설정 (CPU · RAM · 오디오)"
            case .integration: return "Mac ↔ Windows 공유 폴더 & 네트워크"
            case .isoWizard: return "Windows ISO 마운트 & OS 재설치 마법사"
            case .monitoring: return "시스템 진단 & 실시간 텔레메트리"
            case .console: return "QEMU 하이퍼바이저 엔진 콘솔 로그"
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
        ZStack {
            ObsidianTheme.bgCanvas.ignoresSafeArea()
            
            VStack(spacing: 0) {
                // 1. Responsive Obsidian Prism Hero Card
                heroCard
                    .padding(.horizontal, 22)
                    .padding(.top, 18)
                    .padding(.bottom, 12)
                
                // 2. Dedicated Live Message Box (실시간 상태 메시지창)
                liveMessageBar
                    .padding(.horizontal, 22)
                    .padding(.bottom, 14)
                
                Divider()
                    .overlay(ObsidianTheme.glassBorder)
                
                // 3. Main Clean Workspace Scroll (No cluttered tabs!)
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if isOSInstalled {
                            postInstallBentoGrid
                        } else {
                            preInstallWizardSection
                        }
                    }
                    .padding(22)
                }
            }
        }
        .sheet(item: $activeSheet) { sheet in
            ZStack {
                ObsidianTheme.bgCanvas.ignoresSafeArea()
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 12) {
                        Image(systemName: sheet.icon)
                            .font(.title3.bold())
                            .foregroundStyle(ObsidianTheme.cyanAccent)
                        Text(sheet.title)
                            .font(.title3.bold())
                            .foregroundStyle(.white)
                        Spacer()
                        Button("닫기") {
                            activeSheet = nil
                        }
                        .buttonStyle(.bordered)
                    }
                    Divider().overlay(ObsidianTheme.glassBorder)
                    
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
            }
            .frame(minWidth: 700, idealWidth: 760, minHeight: 480, idealHeight: 540)
            .preferredColorScheme(.dark)
        }
        .alert("WinOnMac 알림", isPresented: $showAlert) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(alertMessage ?? "")
        }
        .onChange(of: status) { _, newStatus in
            if newStatus == .error {
                localStatusMessage = "⚠️ 가상머신 실행 중 오류가 감지되었습니다. 우측 [설정 · 진단 도구 → 시스템 진단]을 확인하세요."
            } else if newStatus == .paused {
                localStatusMessage = "⏸ Windows가 일시정지되어 CPU(0%)와 메모리를 Mac에 반환했습니다. [▶ Windows 재개] 버튼이나 Dock 아이콘을 누르면 즉시 복귀합니다."
            } else if newStatus == .running {
                localStatusMessage = "🟢 Windows 11 가상머신이 실행 중입니다."
            } else if newStatus == .stopped {
                localStatusMessage = "가상머신이 안전하게 종료되었습니다."
            }
        }
    }
    
    // MARK: - 1. Native macOS System Settings Header Card
    
    private var heroCard: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) {
                heroIdentityBlock
                Spacer(minLength: 12)
                heroActionButtons
            }
            
            VStack(alignment: .leading, spacing: 12) {
                heroIdentityBlock
                HStack(spacing: 8) {
                    Spacer()
                    heroActionButtons
                }
            }
        }
        .padding(16)
        .background(ObsidianTheme.cardSurface)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(ObsidianTheme.glassBorder, lineWidth: 1)
        )
    }
    
    private var heroIdentityBlock: some View {
        let badgeColor: Color = isRunning ? ObsidianTheme.emeraldStatus : (isPaused ? ObsidianTheme.amberStatus : .secondary)
        let badgeText: String = isRunning ? "실행 중" : (isPaused ? "일시정지됨 (리소스 반환)" : (isOSInstalled ? "정지됨 · \(vm.diskUsageGBString)" : "설치 필요"))
        
        return HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.accentColor.opacity(0.12))
                    .frame(width: 44, height: 44)
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Color.accentColor)
            }
            
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(vm.name)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    
                    HStack(spacing: 5) {
                        Circle()
                            .fill(badgeColor)
                            .frame(width: 6, height: 6)
                        Text(badgeText)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.05))
                    .clipShape(Capsule())
                    .fixedSize(horizontal: true, vertical: false)
                }
                
                Text(isPaused ? "CPU 0% 동결 · 메모리 Mac 반환됨 · NVMe \(vm.diskSizeGB)GB" : "\(vm.cpuCores)코어 Apple Silicon (HVF) · \(vm.memoryMB / 1024)GB 메모리 · NVMe \(vm.diskSizeGB)GB · 1440×900")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
    
    private var heroActionButtons: some View {
        HStack(spacing: 8) {
            if isRunning {
                Button("100% 창모드") {
                    backend.guestBridge.lastGuestStatusMessage = ""
                    localStatusMessage = "Windows 창을 1440×900 (100% 원래 크기)로 정렬했습니다."
                    backend.exitFullscreenAndRestore100PercentWindow()
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                
                Button("전체화면") {
                    backend.guestBridge.lastGuestStatusMessage = ""
                    localStatusMessage = "Windows 전체화면 모드를 전환했습니다."
                    backend.toggleQemuFullscreen()
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                
                Button("일시정지") {
                    backend.pauseVM(vm)
                    localStatusMessage = "Windows 창을 닫고 CPU(0%)와 메모리를 Mac에 반환했습니다."
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                
                Button("종료", role: .destructive) {
                    backend.guestBridge.lastGuestStatusMessage = ""
                    localStatusMessage = "안전 종료 신호를 전송하고 있습니다..."
                    backend.stopVM(vm, force: false)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(nsColor: .systemRed))
                .controlSize(.regular)
            } else if isPaused {
                Button("Windows 재개") {
                    backend.resumeVM(vm)
                    localStatusMessage = "Windows 창이 다시 열리며 일시정지 상태에서 즉시 복귀했습니다."
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                
                Button("종료", role: .destructive) {
                    backend.guestBridge.lastGuestStatusMessage = ""
                    localStatusMessage = "안전 종료 신호를 전송하고 있습니다..."
                    backend.stopVM(vm, force: false)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
            } else {
                Button(isOSInstalled ? "Windows 시작" : "Windows 설치 시작") {
                    backend.guestBridge.lastGuestStatusMessage = ""
                    localStatusMessage = "Windows 11 가상머신을 부팅하고 있습니다..."
                    backend.startVM(vm)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(!backend.isQemuInstalled)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }
    
    // MARK: - 2. Dedicated Live Message Box (실시간 상태 메시지창)
    
    private var liveMessageBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            
            Text(effectiveStatusMessage)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            
            Spacer()
            
            Menu {
                Section("가상머신 설정") {
                    Button {
                        activeSheet = .hardware
                    } label: {
                        Label("CPU · RAM · 하드웨어 설정", systemImage: "cpu")
                    }
                    
                    Button {
                        activeSheet = .integration
                    } label: {
                        Label("공유 폴더 & 포트포워딩 설정", systemImage: "folder.badge.person.crop")
                    }
                    
                    Button {
                        activeSheet = .isoWizard
                    } label: {
                        Label("Windows ISO 마운트 & 재설치 마법사", systemImage: "opticaldisc.fill")
                    }
                }
                
                Divider()
                
                Section("엔진 진단 & 개발자 도구") {
                    Button {
                        activeSheet = .monitoring
                    } label: {
                        Label("시스템 진단 & 실시간 모니터링", systemImage: "waveform.path.ecg")
                    }
                    
                    Button {
                        activeSheet = .console
                    } label: {
                        Label("QEMU 엔진 콘솔 로그", systemImage: "terminal")
                    }
                }
            } label: {
                Text("설정 · 진단 도구")
                    .font(.system(size: 12))
            }
            .menuStyle(.borderedButton)
            .controlSize(.small)
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(ObsidianTheme.cardSurface)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(ObsidianTheme.glassBorder, lineWidth: 1)
        )
    }
    
    // MARK: - 3. Post-Install Native macOS System Settings Grouped Rows
    
    private var postInstallBentoGrid: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text("화면 및 전원 제어")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
                
                VStack(spacing: 0) {
                    settingsRow(
                        icon: isPaused ? "play.circle" : "pause.circle",
                        title: isPaused ? "Windows 재개 (Resume)" : "Windows 일시정지 (Mac 리소스 반환)",
                        subtitle: isPaused ? "닫혀 있는 Windows 창을 다시 열고 작업을 즉시 이어갑니다" : "Windows 창을 닫고 CPU(0%)와 메모리를 Mac으로 반환합니다",
                        buttonTitle: isPaused ? "재개" : "일시정지",
                        isProminent: isPaused
                    ) {
                        if isPaused {
                            backend.resumeVM(vm)
                            localStatusMessage = "Windows 창이 다시 열리며 일시정지 상태에서 즉시 복귀했습니다."
                        } else if isRunning {
                            backend.pauseVM(vm)
                            localStatusMessage = "Windows 창을 닫고 CPU(0%)와 메모리를 Mac에 반환했습니다."
                        } else {
                            localStatusMessage = "Windows가 실행 중일 때 일시정지 기능을 사용할 수 있습니다."
                        }
                    }
                    
                    Divider().padding(.leading, 44)
                    
                    settingsRow(
                        icon: "macwindow",
                        title: "100% 원래 창모드 복귀",
                        subtitle: "전체화면을 해제하고 \(vm.displayResolution) 기본 창 크기로 화면 중앙에 정렬합니다",
                        buttonTitle: "창모드 정렬"
                    ) {
                        backend.guestBridge.lastGuestStatusMessage = ""
                        localStatusMessage = "Windows 창을 \(vm.displayResolution) (100% 원래 크기)로 정렬했습니다."
                        backend.exitFullscreenAndRestore100PercentWindow()
                    }
                    
                    Divider().padding(.leading, 44)
                    
                    settingsRow(
                        icon: "arrow.up.left.and.arrow.down.right",
                        title: "전체화면 전환",
                        subtitle: "Mac 화면 전체를 Windows 화면으로 전환하거나 해제합니다",
                        buttonTitle: "전체화면 전환"
                    ) {
                        backend.guestBridge.lastGuestStatusMessage = ""
                        localStatusMessage = "Windows 전체화면 모드를 전환했습니다."
                        backend.toggleQemuFullscreen()
                    }
                }
                .background(ObsidianTheme.cardSurface)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(ObsidianTheme.glassBorder, lineWidth: 1)
                )
            }
            
            VStack(alignment: .leading, spacing: 6) {
                Text("파일 공유 및 시스템 최적화")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
                
                VStack(spacing: 0) {
                    settingsRow(
                        icon: "folder",
                        title: "Mac ↔ Windows 공유 폴더",
                        subtitle: "Mac Finder와 Windows 탐색기 양쪽에서 공유 폴더를 엽니다",
                        buttonTitle: "폴더 열기"
                    ) {
                        if let share = vm.sharedFolders.first {
                            try? FileManager.default.createDirectory(atPath: share.hostPath, withIntermediateDirectories: true)
                            NSWorkspace.shared.open(URL(fileURLWithPath: share.hostPath))
                        }
                        if isRunning {
                            backend.sendCommandToWindowsGuest(for: vm, command: "OPEN_EXPLORER")
                            localStatusMessage = "Mac Finder와 Windows 탐색기에서 공유 폴더를 열었습니다."
                        } else {
                            localStatusMessage = "Mac Finder에서 Windows 공유 폴더를 열었습니다."
                        }
                    }
                    
                    Divider().padding(.leading, 44)
                    
                    settingsRow(
                        icon: "doc.on.clipboard",
                        title: "Mac ↔ Windows 양방향 클립보드 자동 공유",
                        subtitle: "Mac(⌘C)과 Windows(Ctrl+C)에서 복사한 텍스트가 양쪽 OS에 자동 동기화됩니다",
                        buttonTitle: vm.enableClipboardSharing ? "활성화됨" : "켜기"
                    ) {
                        vm.enableClipboardSharing.toggle()
                        store.updateVM(vm)
                        localStatusMessage = vm.enableClipboardSharing ? "양방향 클립보드 자동 공유가 활성화되었습니다." : "양방향 클립보드 자동 공유가 해제되었습니다."
                    }
                    
                    Divider().padding(.leading, 44)
                    
                    settingsRow(
                        icon: "bolt",
                        title: "Windows 초경량 다이어트",
                        subtitle: "Windows 내 불필요한 백그라운드 앱 30종과 시각 효과를 정리합니다",
                        buttonTitle: "다이어트 실행"
                    ) {
                        if isRunning {
                            localStatusMessage = "Windows 화면 중앙에 초경량 다이어트 도구를 실행합니다..."
                            backend.sendCommandToWindowsGuest(for: vm, command: "RUN_OPTIMIZER")
                        } else if let share = vm.sharedFolders.first {
                            localStatusMessage = "Windows 실행 중에 누르시면 화면에서 바로 실행됩니다."
                            NSWorkspace.shared.selectFile(
                                (share.hostPath as NSString).appendingPathComponent("2_Click_Windows_Diet_Turbo_Optimizer.bat"),
                                inFileViewerRootedAtPath: share.hostPath
                            )
                        }
                    }
                    
                    Divider().padding(.leading, 44)
                    
                    settingsRow(
                        icon: "internaldrive",
                        title: isCompactingDisk ? "가상 SSD 압축 진행 중..." : "가상 SSD 용량 회수",
                        subtitle: "현재 \(vm.diskUsageGBString) 사용 중 · 빈 블록을 압축해 Mac 저장공간을 확보합니다",
                        buttonTitle: isCompactingDisk ? "진행 중..." : "용량 회수"
                    ) {
                        guard !isRunning && !isPaused && !isCompactingDisk else {
                            backend.guestBridge.lastGuestStatusMessage = ""
                            localStatusMessage = "가상머신이 완전히 종료된 상태에서 SSD 용량 회수를 실행할 수 있습니다."
                            return
                        }
                        isCompactingDisk = true
                        localStatusMessage = "가상 SSD 빈 공간 압축을 진행하고 있습니다..."
                        backend.compactVirtualDisk(for: vm) { msg in
                            isCompactingDisk = false
                            localStatusMessage = msg
                        }
                    }
                }
                .background(ObsidianTheme.cardSurface)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(ObsidianTheme.glassBorder, lineWidth: 1)
                )
            }
            
            VStack(alignment: .leading, spacing: 6) {
                Text("타임머신 스냅샷 및 복구")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
                
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, alignment: .center)
                        
                        VStack(alignment: .leading, spacing: 2) {
                            Text("APFS 무용량 즉시 스냅샷 (0.01초 체크포인트)")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(backend.snapshotInfoString(for: vm))
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        
                        Spacer(minLength: 12)
                        
                        HStack(spacing: 8) {
                            Button("스냅샷 저장") {
                                backend.createAPFSSnapshot(for: vm) { msg in
                                    localStatusMessage = msg
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            
                            if backend.hasSnapshot(for: vm) {
                                Button("스냅샷 복원") {
                                    backend.restoreAPFSSnapshot(for: vm) { msg in
                                        localStatusMessage = msg
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                        .fixedSize()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                }
                .background(ObsidianTheme.cardSurface)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(ObsidianTheme.glassBorder, lineWidth: 1)
                )
            }
        }
    }
    
    private func settingsRow(
        icon: String,
        title: String,
        subtitle: String,
        buttonTitle: String,
        isProminent: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 24, alignment: .center)
            
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            
            Spacer(minLength: 12)
            
            if isProminent {
                Button(buttonTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .fixedSize()
            } else {
                Button(buttonTitle, action: action)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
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
                        Text(backend.isQemuInstalled ? "1단계 완료: QEMU & Apple HVF 엔진 준비됨" : "1단계: 가상화 엔진 원클릭 설치 필요")
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Text(backend.qemuVersion)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !backend.isQemuInstalled {
                        Button(backend.isInstallingEngine ? "설치 중..." : "엔진 자동 설치") {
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
                        Text(vm.isoPath ?? "ISO 파일을 연결하고 상단의 [Windows 설치 시작]만 누르면 TPM 우회와 드라이버 설치가 모두 자동으로 진행됩니다.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Link("MS 공식 ISO 받기", destination: URL(string: "https://www.microsoft.com/ko-kr/software-download/windows11arm64")!)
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
                                ? String(format: "%.0f GB (%d MB) - 현재 Mac 권장", gb, mb)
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
            .disabled(isRunning)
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
                Text(backend.vmLogs[vm.id] ?? "실행 로그 대기 중...")
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(12)
            }
            .frame(height: 280)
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
