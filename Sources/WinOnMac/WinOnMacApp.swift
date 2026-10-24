import SwiftUI

struct ContentView: View {
    @StateObject private var backend = QEMUBackendService()
    @StateObject private var store: VMStore
    @State private var showCreateWizard = false
    
    init() {
        let be = QEMUBackendService()
        _backend = StateObject(wrappedValue: be)
        _store = StateObject(wrappedValue: VMStore(backend: be))
    }
    
    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                List(selection: $store.selectedVMID) {
                    Section("가상머신 목록 (Control Center)") {
                        ForEach(store.vms) { vm in
                            vmRow(for: vm)
                                .tag(vm.id)
                                .contextMenu {
                                    Button("Finder에서 폴더 열기") {
                                        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: vm.vmDirectoryPath)
                                    }
                                    Divider()
                                    Button("가상머신 삭제", role: .destructive) {
                                        store.deleteVM(vm.id)
                                    }
                                }
                        }
                    }
                }
                .listStyle(.sidebar)
                
                Divider()
                
                // Bottom Sidebar Bar
                HStack {
                    Button {
                        showCreateWizard = true
                    } label: {
                        Label("새 Windows 추가", systemImage: "plus.circle.fill")
                            .font(.subheadline.weight(.medium))
                    }
                    .buttonStyle(.borderless)
                    
                    Spacer()
                    
                    if let selectedID = store.selectedVMID, store.vms.count > 1 {
                        Button(role: .destructive) {
                            store.deleteVM(selectedID)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .help("선택한 가상머신 삭제")
                    }
                }
                .padding(12)
                .background(Color(NSColor.controlBackgroundColor))
            }
            .navigationSplitViewColumnWidth(min: 240, ideal: 260, max: 320)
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
                    "선택된 Windows 가상머신이 없습니다",
                    systemImage: "desktopcomputer",
                    description: Text("왼쪽 사이드바에서 가상머신을 선택하거나 '새 Windows 추가' 버튼을 눌러 시작하세요.")
                )
            }
        }
        .sheet(isPresented: $showCreateWizard) {
            CreateVMWizardView(store: store)
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    showCreateWizard = true
                } label: {
                    Label("새 가상머신", systemImage: "plus")
                }
                .help("새 Windows 가상머신 생성")
            }
        }
    }
    
    private func vmRow(for vm: VMConfig) -> some View {
        let status = backend.vmStatuses[vm.id] ?? .stopped
        let isRunning = (status == .running || status == .starting)
        let installed = vm.isOSInstalled
        
        return HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(isRunning ? Color.blue : (installed ? Color.indigo.opacity(0.18) : Color.orange.opacity(0.2)))
                    .frame(width: 34, height: 34)
                Image(systemName: isRunning ? "window.ceiling" : (installed ? "desktopcomputer" : "opticaldisc"))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(isRunning ? .white : (installed ? .blue : .orange))
            }
            
            VStack(alignment: .leading, spacing: 2) {
                Text(vm.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                HStack(spacing: 4) {
                    Circle()
                        .fill(isRunning ? Color.green : (installed ? Color.blue.opacity(0.7) : Color.orange))
                        .frame(width: 7, height: 7)
                    Text(isRunning ? "실행 중 · \(vm.memoryMB / 1024)GB" : (installed ? "설치됨 (\(vm.diskUsageGBString))" : "OS 미설치"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

@main
struct WinOnMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    
    var body: some Scene {
        WindowGroup("WinOnMac — Parallels Style Windows Manager") {
            ContentView()
                .frame(minWidth: 960, minHeight: 640)
        }
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified)
        
        MenuBarExtra("WinOnMac", systemImage: "window.ceiling") {
            Button("100% 원래 창모드로 나오기 (마우스 좌표 1:1 정렬)") {
                let script = """
                tell application "System Events"
                    repeat with p in (every process whose name contains "qemu")
                        set frontmost of p to true
                        delay 0.1
                        try
                            set isFull to value of attribute "AXFullScreen" of window 1 of p
                            if isFull is true then
                                click menu item "Enter Fullscreen" of menu "View" of menu bar 1 of p
                                delay 0.5
                            end if
                        end try
                        try
                            set zMark to value of attribute "AXMenuItemMarkChar" of menu item "Zoom To Fit" of menu "View" of menu bar 1 of p
                            if zMark is not missing value then
                                click menu item "Zoom To Fit" of menu "View" of menu bar 1 of p
                                delay 0.2
                            end if
                        end try
                        try
                            set position of window 1 of p to {100, 50}
                        end try
                    end repeat
                end tell
                """
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                proc.arguments = ["-e", script]
                try? proc.run()
            }
            Button("전체화면 켜기 / 끄기") {
                let script = """
                tell application "System Events"
                    repeat with p in (every process whose name contains "qemu")
                        set frontmost of p to true
                        delay 0.1
                        try
                            click menu item "Enter Fullscreen" of menu "View" of menu bar 1 of p
                        end try
                    end repeat
                end tell
                """
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                proc.arguments = ["-e", script]
                try? proc.run()
            }
            Divider()
            Button("WinOnMac 제어 센터 열기") {
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
    
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }
}
