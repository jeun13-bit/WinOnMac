import SwiftUI

@MainActor
struct ContentView: View {
    @ObservedObject var backend: QEMUBackendService
    @StateObject private var store: VMStore
    @State private var showCreateWizard = false
    @State private var pendingDeleteID: UUID?

    init() {
        let b = QEMUBackendService.shared
        self.backend = b
        _store = StateObject(wrappedValue: VMStore(backend: b))
    }
    
    var body: some View {
        NavigationSplitView {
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
                    
                    if let selectedID = store.selectedVMID, store.vms.count > 1 {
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
                    description: Text("왼쪽 사이드바에서 가상머신을 선택하거나 '새 Windows 추가' 버튼을 눌러 시작하세요.")
                )
            }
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
    
    var body: some Scene {
        WindowGroup("WinOnMac") {
            ContentView()
                .frame(minWidth: 760, minHeight: 520)
        }
        .windowToolbarStyle(.unified(showsTitle: true))
        
        MenuBarExtra("WinOnMac", systemImage: "square.stack.3d.up.fill") {
            Button("⏸ Windows 일시정지 (CPU 0% · 창 숨김)") {
                QEMUBackendService.shared.pauseAnyActiveVM()
            }
            Button("▶ Windows 즉시 재개 (창 복원)") {
                QEMUBackendService.shared.resumeAnyActiveVM()
            }
            Divider()
            Button("100% 창모드 정렬 (1:1 픽셀)") {
                QEMUBackendService.shared.exitFullscreenAndRestore100PercentWindow()
            }
            Button("전체화면 전환") {
                QEMUBackendService.shared.toggleQemuFullscreen()
            }
            Button("⚡ Windows 다이어트 실행 (RAM/프로세스 정리)") {
                QEMUBackendService.shared.activateQemuWindow()
                QEMUBackendService.shared.guestBridge.dispatchCommand("RUN_OPTIMIZER", qmpSocketPath: GuestBridgeServer.findAnyLiveQMPSocket())
            }
            Button("📂 Mac ↔ Windows 공유 폴더 열기") {
                let sharedURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("WinOnMac Shared")
                try? FileManager.default.createDirectory(at: sharedURL, withIntermediateDirectories: true)
                NSWorkspace.shared.open(sharedURL)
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
        return true
    }
}
