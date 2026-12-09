import SwiftUI

@MainActor
struct ContentView: View {
    @ObservedObject var backend: QEMUBackendService
    @StateObject private var store: VMStore
    @State private var showCreateWizard = false
    @State private var pendingDeleteID: UUID?
    /// Most people run a single Windows, so the VM list starts hidden; it stays one click away
    @State private var columnVisibility: NavigationSplitViewVisibility = .detailOnly
    @State private var didSetInitialColumns = false

    init() {
        let b = QEMUBackendService.shared
        self.backend = b
        _store = StateObject(wrappedValue: VMStore(backend: b))
    }
    
    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            VStack(spacing: 0) {
                List(selection: $store.selectedVMID) {
                    Section("가상머신") {
                        ForEach(store.vms) { vm in
                            vmSidebarRow(for: vm)
                                .tag(vm.id)
                                .contextMenu {
                                    Button("Finder에서 폴더 열기") {
                                        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: vm.vmDirectoryPath)
                                    }
                                    Divider()
                                    Button("가상머신 삭제...", role: .destructive) {
                                        pendingDeleteID = vm.id
                                    }
                                    .disabled(!backend.isVMOff(vm))
                                }
                        }
                    }
                }
                .listStyle(.sidebar)
                
                Divider()
                
                HStack {
                    Button {
                        showCreateWizard = true
                    } label: {
                        Label("새 Windows 추가", systemImage: "plus")
                            .font(.system(size: 12))
                    }
                    .buttonStyle(.borderless)
                    
                    Spacer()
                    
                    if let selectedID = store.selectedVMID, store.vms.count > 1,
                       let selected = store.vms.first(where: { $0.id == selectedID }), backend.isVMOff(selected) {
                        Button(role: .destructive) {
                            pendingDeleteID = selectedID
                        } label: {
                            Image(systemName: "minus")
                                .font(.system(size: 12))
                        }
                        .buttonStyle(.borderless)
                        .help("선택한 가상머신 삭제")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
            }
            .navigationSplitViewColumnWidth(min: 210, ideal: 230, max: 270)
        } detail: {
            if let selectedID = store.selectedVMID,
               let index = store.vms.firstIndex(where: { $0.id == selectedID }) {
                VMDetailView(
                    vm: $store.vms[index],
                    store: store,
                    backend: backend
                )
            } else {
                ContentUnavailableView(
                    String(localized: "선택된 Windows 가상머신이 없습니다"),
                    systemImage: "desktopcomputer",
                    description: Text("오른쪽 위 메뉴에서 가상머신을 고르거나 '새 Windows 추가'를 눌러 시작하세요.")
                )
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                vmSwitcherMenu
            }
        }
        .onAppear {
            guard !didSetInitialColumns else { return }
            didSetInitialColumns = true
            columnVisibility = store.vms.count > 1 ? .all : .detailOnly
        }
        .sheet(isPresented: $showCreateWizard) {
            CreateVMWizardView(store: store)
        }
        .confirmationDialog(
            String(localized: "가상머신을 삭제할까요?"),
            isPresented: Binding(get: { pendingDeleteID != nil }, set: { if !$0 { pendingDeleteID = nil } }),
            titleVisibility: .visible
        ) {
            Button("삭제", role: .destructive) {
                if let id = pendingDeleteID { store.deleteVM(id) }
                pendingDeleteID = nil
            }
            Button("취소", role: .cancel) { pendingDeleteID = nil }
        } message: {
            Text("Windows 디스크, 스냅샷, 공유 폴더를 포함한 가상머신 폴더 전체가 삭제되며 되돌릴 수 없습니다.")
        }
    }
    
    /// Top-right menu: switch between Windows installs or add one without opening the sidebar
    private var vmSwitcherMenu: some View {
        Menu {
            if !store.vms.isEmpty {
                Picker(String(localized: "가상머신"), selection: $store.selectedVMID) {
                    ForEach(store.vms) { vm in
                        Text(vm.name).tag(Optional(vm.id))
                    }
                }
                .pickerStyle(.inline)
                Divider()
            }
            Button {
                showCreateWizard = true
            } label: {
                Label("새 Windows 추가", systemImage: "plus")
            }
            Button {
                withAnimation { columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly }
            } label: {
                Label(columnVisibility == .detailOnly ? String(localized: "가상머신 목록 보기") : String(localized: "가상머신 목록 숨기기"),
                      systemImage: "sidebar.left")
            }
        } label: {
            Label(String(localized: "가상머신"), systemImage: "square.stack")
        }
        .help(String(localized: "Windows 전환 · 추가"))
    }
    
    private func vmSidebarRow(for vm: VMConfig) -> some View {
        let status = backend.vmStatuses[vm.id] ?? .stopped
        let isRunning = (status == .running || status == .starting)
        let isPaused = (status == .paused)
        let installed = vm.isOSInstalled
        let dotColor: Color = isRunning ? Color(nsColor: .systemGreen) : (isPaused ? Color(nsColor: .systemOrange) : .secondary.opacity(0.5))
        let statusLabel: String = isRunning ? String(localized: "실행 중") : (isPaused ? String(localized: "일시정지됨") : (installed ? String(localized: "꺼짐 · \(vm.diskUsageGBString)") : String(localized: "설치 필요")))
        
        return HStack(spacing: 10) {
            VMTileIcon(isLive: isRunning || isPaused, size: 30)

            VStack(alignment: .leading, spacing: 2) {
                Text(vm.name)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                
                HStack(spacing: 5) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 6, height: 6)
                    Text(statusLabel)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 3)
    }
}

@main
struct WinOnMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    
    init() {
        // English unless the user picked a language in Settings (stored per app). Set before any text loads.
        let appDomain = UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "") ?? [:]
        if appDomain["AppleLanguages"] == nil {
            UserDefaults.standard.set(["en", "ko"], forKey: "AppleLanguages")
        }
    }
    
    var body: some Scene {
        WindowGroup("WinOnMac") {
            ContentView()
                .frame(minWidth: 760, minHeight: 520)
        }
        .windowToolbarStyle(.unified(showsTitle: true))
        
        MenuBarExtra("WinOnMac", systemImage: "square.stack.3d.up.fill") {
            Button("Windows 일시정지 (CPU 0% · 창 숨김)", systemImage: "pause.circle") {
                QEMUBackendService.shared.pauseAnyActiveVM()
            }
            Button("Windows 즉시 재개 (창 복원)", systemImage: "play.circle") {
                QEMUBackendService.shared.resumeAnyActiveVM()
            }
            Divider()
            Button("100% 창모드 정렬 (1:1 픽셀)", systemImage: "arrow.down.right.and.arrow.up.left") {
                QEMUBackendService.shared.exitFullscreenAndRestore100PercentWindow()
            }
            Button("전체화면 전환", systemImage: "arrow.up.left.and.arrow.down.right") {
                QEMUBackendService.shared.toggleQemuFullscreen()
            }
            Button("Windows 다이어트 실행 (RAM/프로세스 정리)", systemImage: "bolt") {
                QEMUBackendService.shared.activateQemuWindow()
                QEMUBackendService.shared.guestBridge.dispatchCommand("RUN_OPTIMIZER", qmpSocketPath: GuestBridgeServer.findAnyLiveQMPSocket())
            }
            Button("Mac ↔ Windows 공유 폴더 열기", systemImage: "folder") {
                // The folder Windows actually sees as MAC SHARED (the first VM's share), not a separate folder
                let backend = QEMUBackendService.shared
                let shareDirs = ((try? FileManager.default.contentsOfDirectory(at: backend.baseStorageDir, includingPropertiesForKeys: nil)) ?? [])
                    .map { $0.appendingPathComponent("SharedWithWindows") }
                    .filter { FileManager.default.fileExists(atPath: $0.path) }
                if let shareDir = shareDirs.first {
                    NSWorkspace.shared.open(shareDir)
                }
            }
            Divider()
            Button("WinOnMac 제어판 열기") {
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        _ = QEMUBackendService.shared
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
    
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Keep the manager (menu bar item, file transfer, clipboard) alive while Windows runs
        !QEMUBackendService.shared.hasActiveVM
    }
    
    @MainActor
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let backend = QEMUBackendService.shared
        guard backend.hasActiveVM else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = String(localized: "Windows가 아직 실행 중입니다")
        alert.informativeText = String(localized: "Windows를 안전하게 종료한 뒤 WinOnMac을 닫을까요? 저장하지 않은 Windows 작업은 먼저 저장해 주세요.")
        alert.addButton(withTitle: String(localized: "Windows 종료 후 닫기"))
        alert.addButton(withTitle: String(localized: "취소"))
        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        backend.shutDownAllForQuit()
        // Quit once every Windows has powered off (or after 2 minutes, leaving any holdout running)
        let deadline = Date().addingTimeInterval(120)
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { timer in
            MainActor.assumeIsolated {
                if !backend.hasActiveVM || Date() > deadline {
                    timer.invalidate()
                    NSApp.reply(toApplicationShouldTerminate: true)
                }
            }
        }
        return .terminateLater
    }
}
