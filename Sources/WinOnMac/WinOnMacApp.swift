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
            ZStack {
                ObsidianTheme.bgSidebar.ignoresSafeArea()
                
                VStack(alignment: .leading, spacing: 0) {
                    // Sidebar Brand Header
                    HStack(spacing: 10) {
                        PrismEmblemView(size: 30, isActive: true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("WinOnMac")
                                .font(.system(size: 15, weight: .bold, design: .rounded))
                                .foregroundStyle(.white)
                            Text("OBSIDIAN PRISM ENGINE")
                                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(ObsidianTheme.cyanAccent)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 16)
                    .padding(.bottom, 12)
                    
                    Divider().overlay(ObsidianTheme.glassBorder)
                    
                    Text("MACHINES")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.4))
                        .padding(.horizontal, 16)
                        .padding(.top, 14)
                        .padding(.bottom, 6)
                    
                    ScrollView {
                        VStack(spacing: 6) {
                            ForEach(store.vms) { vm in
                                vmSidebarCard(for: vm)
                                    .onTapGesture {
                                        store.selectedVMID = vm.id
                                    }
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
                        .padding(.horizontal, 12)
                    }
                    
                    Spacer()
                    
                    Divider().overlay(ObsidianTheme.glassBorder)
                    
                    // Bottom Sidebar Action Bar
                    HStack {
                        Button {
                            showCreateWizard = true
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "plus.circle.fill")
                                    .foregroundStyle(ObsidianTheme.cyanAccent)
                                Text("새 Windows 추가")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.9))
                            }
                        }
                        .buttonStyle(.plain)
                        
                        Spacer()
                        
                        if let selectedID = store.selectedVMID, store.vms.count > 1 {
                            Button(role: .destructive) {
                                store.deleteVM(selectedID)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.5))
                            }
                            .buttonStyle(.plain)
                            .help("선택한 가상머신 삭제")
                        }
                    }
                    .padding(14)
                }
            }
            .navigationSplitViewColumnWidth(min: 235, ideal: 250, max: 290)
        } detail: {
            if let selectedID = store.selectedVMID,
               let index = store.vms.firstIndex(where: { $0.id == selectedID }) {
                VMDetailView(
                    vm: $store.vms[index],
                    store: store,
                    backend: backend
                )
            } else {
                ZStack {
                    ObsidianTheme.bgCanvas.ignoresSafeArea()
                    ContentUnavailableView(
                        "선택된 Windows 가상머신이 없습니다",
                        systemImage: "square.stack.3d.up",
                        description: Text("왼쪽 사이드바에서 가상머신을 선택하거나 '새 Windows 추가' 버튼을 눌러 시작하세요.")
                    )
                }
            }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showCreateWizard) {
            CreateVMWizardView(store: store)
                .preferredColorScheme(.dark)
        }
    }
    
    private func vmSidebarCard(for vm: VMConfig) -> some View {
        let status = backend.vmStatuses[vm.id] ?? .stopped
        let isRunning = (status == .running || status == .starting)
        let installed = vm.isOSInstalled
        let isSelected = (store.selectedVMID == vm.id)
        
        return HStack(spacing: 11) {
            PrismEmblemView(size: 34, isActive: isRunning || isSelected)
            
            VStack(alignment: .leading, spacing: 3) {
                Text(vm.name)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                
                HStack(spacing: 5) {
                    Circle()
                        .fill(isRunning ? ObsidianTheme.emeraldStatus : (installed ? ObsidianTheme.cyanAccent : ObsidianTheme.amberStatus))
                        .frame(width: 6, height: 6)
                    Text(isRunning ? "실행 중 · \(vm.memoryMB / 1024)GB" : (installed ? "설치됨 (\(vm.diskUsageGBString))" : "OS 미설치"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.55))
                }
            }
            Spacer()
        }
        .padding(10)
        .background(isSelected ? ObsidianTheme.cardElevated : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(isSelected ? ObsidianTheme.cyanAccent.opacity(0.45) : Color.clear, lineWidth: 1)
        )
    }
}

@main
struct WinOnMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    
    var body: some Scene {
        WindowGroup("WinOnMac") {
            ContentView()
                .frame(minWidth: 980, minHeight: 650)
        }
        .windowStyle(.hiddenTitleBar)
        
        MenuBarExtra("WinOnMac", systemImage: "square.stack.3d.up.fill") {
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
            Button("WinOnMac 열기") {
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        NSApp.activate(ignoringOtherApps: true)
    }
    
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }
}
