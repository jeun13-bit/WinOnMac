import Foundation
import Combine
import AppKit

@MainActor
class QEMUBackendService: ObservableObject {
    static let shared = QEMUBackendService()
    
    @Published var isQemuInstalled: Bool = false
    @Published var isSwtpmInstalled: Bool = false
    @Published var qemuVersion: String = String(localized: "확인 중...")
    @Published var runningProcesses: [UUID: Process] = [:]
    @Published var tpmProcesses: [UUID: Process] = [:]
    @Published var vmStatuses: [UUID: VMStatus] = [:]
    @Published var vmLogs: [UUID: String] = [:]
    @Published var isInstallingEngine: Bool = false
    @Published var engineInstallLog: String = ""
    /// VMs that received an ACPI shutdown request and are waiting for Windows to power off
    @Published var shuttingDownVMs: Set<UUID> = []
    
    let baseStorageDir: URL
    let diagnostics: DiagnosticsService
    var guestBridge: GuestBridgeServer!
    private var bridgeChanges: AnyCancellable?
    /// VMs whose disk files are being snapshotted, restored or compacted; starting them must wait
    @Published private(set) var busyDisks: Set<UUID> = []
    /// Bumped on every start so a boot cancelled by stop can't continue after a newer start
    private var bootGeneration: [UUID: Int] = [:]
    
    private var commandWatcherTimer: Timer?
    private var cachedReattachedPIDs: [UUID: Int32] = [:]
    private var configuredMemoryByVM: [UUID: Int] = [:]
    
    init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        // WINONMAC_HOME lets a test build run against a scratch folder instead of the real VMs
        let override = ProcessInfo.processInfo.environment["WINONMAC_HOME"].flatMap { $0.isEmpty ? nil : $0 }
        let base = override.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? home.appendingPathComponent("WinOnMac VMs", isDirectory: true)
        self.baseStorageDir = base
        
        let diag = DiagnosticsService(baseDir: base)
        self.diagnostics = diag
        self.guestBridge = GuestBridgeServer(backend: self)
        // Views observe the backend; pass the bridge's status changes through so the status bar redraws
        bridgeChanges = guestBridge.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        diag.bind(backend: self)
        checkEnvironment()
        detectRunningQemuProcesses()
        startHostCommandBridge()
    }
    
    /// Debug switch: `WINONMAC_BUNDLED_ENGINE_ONLY=1` ignores Homebrew/MacPorts/Nix installs so the
    /// engine bundled in Contents/Resources can be tested on a Mac that also has `brew install qemu`.
    nonisolated static var bundledEngineOnly: Bool {
        ProcessInfo.processInfo.environment["WINONMAC_BUNDLED_ENGINE_ONLY"] == "1"
    }

    func findExecutable(_ name: String) -> String? {
        var searchPaths: [String] = []
        if let bundleBin = Bundle.main.resourceURL?.appendingPathComponent("bin/\(name)").path {
            searchPaths.append(bundleBin)
        }
        if !Self.bundledEngineOnly { searchPaths += [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "/opt/local/bin/\(name)",
            "/run/current-system/sw/bin/\(name)",
            "/usr/bin/\(name)"
        ] }
        for path in searchPaths where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }
    
    // MARK: - "Windows" Display Host
    
    nonisolated static let displayHostBundleID = "com.jjshim.WinOnMac.WindowsDisplay"
    
    /// Wraps the Homebrew QEMU binary in a small "Windows.app" bundle so the VM window shows up as
    /// "Windows" in the Dock, menu bar, ⌘-Tab and Activity Monitor instead of "qemu-system-aarch64".
    /// Rebuilt automatically when the source binary changes (e.g. after `brew upgrade`).
    /// Returns the original binary path if anything goes wrong, so booting never depends on it.
    nonisolated static func displayHostExecutable(for qemuExec: String) -> (path: String, error: String?) {
        let fm = FileManager.default
        let sourcePath = URL(fileURLWithPath: qemuExec).resolvingSymlinksInPath().path
        guard let attrs = try? fm.attributesOfItem(atPath: sourcePath),
              let size = attrs[.size] as? Int64,
              let mtime = attrs[.modificationDate] as? Date,
              let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return (qemuExec, nil)
        }
        
        let binaryName = URL(fileURLWithPath: qemuExec).lastPathComponent
        let bundleURL = support.appendingPathComponent("WinOnMac/Engine/\(binaryName)/Windows.app", isDirectory: true)
        let execURL = bundleURL.appendingPathComponent("Contents/MacOS/Windows")
        let stampURL = bundleURL.appendingPathComponent("Contents/Resources/source-stamp")
        let stamp = "\(sourcePath)|\(size)|\(Int(mtime.timeIntervalSince1970))"
        
        if fm.isExecutableFile(atPath: execURL.path),
           (try? String(contentsOf: stampURL, encoding: .utf8)) == stamp {
            return (execURL.path, nil)
        }
        
        do {
            try? fm.removeItem(at: bundleURL)
            try fm.createDirectory(at: execURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createDirectory(at: stampURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(atPath: sourcePath, toPath: execURL.path)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execURL.path)

            // The bundled engine (Contents/Resources/bin) loads its dylibs via @rpath, with
            // @executable_path/../Frameworks as one rpath. Give the copy its own Contents/Frameworks
            // (an APFS clone, so no extra disk space) so it keeps working outside the app bundle.
            let sourceFrameworks = URL(fileURLWithPath: sourcePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Frameworks")
            if URL(fileURLWithPath: sourcePath).deletingLastPathComponent().lastPathComponent == "bin",
               fm.fileExists(atPath: sourceFrameworks.path) {
                try fm.copyItem(at: sourceFrameworks, to: bundleURL.appendingPathComponent("Contents/Frameworks"))
            }
            
            let plist: [String: Any] = [
                "CFBundleExecutable": "Windows",
                "CFBundleIdentifier": Self.displayHostBundleID,
                "CFBundleName": "Windows",
                "CFBundleDisplayName": "Windows",
                "CFBundlePackageType": "APPL",
                "LSMinimumSystemVersion": "14.0",
                "NSHighResolutionCapable": true
            ]
            let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try plistData.write(to: bundleURL.appendingPathComponent("Contents/Info.plist"))
            
            // HVF needs the hypervisor entitlement; re-sign the bundle ad-hoc with it
            let entitlements = #"<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict><key>com.apple.security.hypervisor</key><true/></dict></plist>"#
            let entURL = fm.temporaryDirectory.appendingPathComponent("winonmac-hvf-\(UUID().uuidString).plist")
            try entitlements.write(to: entURL, atomically: true, encoding: .utf8)
            defer { try? fm.removeItem(at: entURL) }
            
            let sign = Process()
            sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            sign.arguments = ["--force", "--sign", "-", "--entitlements", entURL.path, bundleURL.path]
            sign.standardOutput = FileHandle.nullDevice
            sign.standardError = FileHandle.nullDevice
            try sign.run()
            sign.waitUntilExit()
            guard sign.terminationStatus == 0 else {
                throw NSError(domain: "WinOnMac", code: 30, userInfo: [NSLocalizedDescriptionKey: "codesign 실패 (\(sign.terminationStatus))"])
            }
            
            try stamp.write(to: stampURL, atomically: true, encoding: .utf8)
            return (execURL.path, nil)
        } catch {
            try? fm.removeItem(at: bundleURL)
            return (qemuExec, error.localizedDescription)
        }
    }
    
    /// QEMU looks for ROMs/keymaps relative to its own executable (`../share/qemu`), which moves inside
    /// the wrapper bundle; the bundled engine keeps them in Contents/Resources/qemu instead.
    nonisolated private static func qemuDataDir(for qemuExec: String) -> String? {
        let prefix = URL(fileURLWithPath: qemuExec).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent()
        for sub in ["share/qemu", "qemu"] {
            let dataDir = prefix.appendingPathComponent(sub).path
            if FileManager.default.fileExists(atPath: (dataDir as NSString).appendingPathComponent("keymaps")) {
                return dataDir
            }
        }
        return nil
    }
    
    private func isDisplayHost(_ app: NSRunningApplication) -> Bool {
        if app.bundleIdentifier == Self.displayHostBundleID { return true }
        let name = (app.localizedName ?? "").lowercased()
        let exec = (app.executableURL?.lastPathComponent ?? "").lowercased()
        return name.contains("qemu") || exec.contains("qemu")
    }
    
    func checkEnvironment() {
        let primaryBinary = HostHardwareProfile.isAppleSilicon ? "qemu-system-aarch64" : "qemu-system-x86_64"
        if let qemuPath = findExecutable(primaryBinary) ?? findExecutable("qemu-system-aarch64") ?? findExecutable("qemu-system-x86_64") {
            isQemuInstalled = true
            let task = Process()
            task.executableURL = URL(fileURLWithPath: qemuPath)
            task.arguments = ["--version"]
            let pipe = Pipe()
            task.standardOutput = pipe
            do {
                try task.run()
                task.waitUntilExit()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                if let out = String(data: data, encoding: .utf8)?.components(separatedBy: .newlines).first {
                    qemuVersion = out.replacingOccurrences(of: "QEMU emulator version", with: String(localized: "가상화 엔진"))
                }
            } catch {
                qemuVersion = String(localized: "가상화 엔진 설치됨")
            }
        } else {
            isQemuInstalled = false
            qemuVersion = String(localized: "미설치 (Homebrew로 원클릭 설치 가능)")
        }
        isSwtpmInstalled = (findExecutable("swtpm") != nil)
    }
    
    func installEngineViaHomebrew() {
        guard !isInstallingEngine else { return }
        let brewPath = findExecutable("brew") ?? (HostHardwareProfile.isAppleSilicon ? "/opt/homebrew/bin/brew" : "/usr/local/bin/brew")
        guard FileManager.default.isExecutableFile(atPath: brewPath) else {
            engineInstallLog = String(localized: "Homebrew가 설치되어 있지 않아 터미널(Terminal)을 통해 Homebrew 및 QEMU 엔진 설치 창을 열었습니다. 터미널에서 Mac 암호를 입력하면 설치가 완료됩니다.")
            let cmd = #"/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)" && (/opt/homebrew/bin/brew install qemu swtpm || /usr/local/bin/brew install qemu swtpm)"#
            let script = "tell application \"Terminal\"\nactivate\ndo script \(String(reflecting: cmd))\nend tell"
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", script]
            try? proc.run()
            return
        }
        
        isInstallingEngine = true
        engineInstallLog = String(localized: "Homebrew를 통해 QEMU 하이퍼바이저 및 TPM 2.0(swtpm) 엔진 자동 설치를 시작합니다...") + "\n"
        diagnostics.record(vm: nil, component: "Engine-Installer", severity: .info, message: "QEMU 및 swtpm 원클릭 자동 설치 시작")
        
        let service = self
        Task.detached {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: brewPath)
            var env = ProcessInfo.processInfo.environment
            env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
            env["NONINTERACTIVE"] = "1"
            proc.environment = env
            proc.arguments = ["install", "qemu", "swtpm"]
            
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            
            outPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if !data.isEmpty, let line = String(data: data, encoding: .utf8) {
                    Task { @MainActor in
                        service.engineInstallLog += line
                    }
                }
            }
            errPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if !data.isEmpty, let line = String(data: data, encoding: .utf8) {
                    Task { @MainActor in
                        service.engineInstallLog += line
                    }
                }
            }
            
            do {
                try proc.run()
                proc.waitUntilExit()
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                let status = proc.terminationStatus
                await MainActor.run {
                    service.isInstallingEngine = false
                    service.checkEnvironment()
                    if status == 0 {
                        service.engineInstallLog += "\n" + String(localized: "설치 완료! 이제 바로 [Windows 시작] 버튼을 누르실 수 있습니다.")
                        service.diagnostics.record(vm: nil, component: "Engine-Installer", severity: .info, message: "QEMU 및 swtpm 설치 완료")
                    } else {
                        service.engineInstallLog += "\n" + String(localized: "설치 중 오류 발생 (종료 코드: \(status))")
                        service.diagnostics.record(vm: nil, component: "Engine-Installer", severity: .error, message: "QEMU 자동 설치 실패 (코드: \(status))")
                    }
                }
            } catch {
                let errDesc = error.localizedDescription
                await MainActor.run {
                    service.isInstallingEngine = false
                    service.engineInstallLog += "\n" + String(localized: "오류: \(errDesc)")
                }
            }
        }
    }
    
    func appendLog(for vmID: UUID, _ message: String) {
        let timestamp = ISO8601DateFormatter().string(from: Date())
        var current = vmLogs[vmID, default: ""]
        current += "[\(timestamp)] \(message)\n"
        if current.count > 24_000 {
            current = String(current.suffix(18_000))
        }
        vmLogs[vmID] = current
    }
    
    // MARK: - Disk & Firmware Provisioning
    
    func provisionVMFiles(for config: VMConfig) throws {
        let fm = FileManager.default
        try fm.createDirectory(atPath: config.vmDirectoryPath, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: config.tpmDirPath, withIntermediateDirectories: true)
        
        if !fm.fileExists(atPath: config.diskImagePath) {
            guard let qemuImg = findExecutable("qemu-img") else {
                let errStr = String(localized: "qemu-img 실행 파일을 찾을 수 없습니다.")
                diagnostics.record(vm: config, component: "Disk", severity: .error, message: errStr)
                throw NSError(domain: "WinOnMac", code: 1, userInfo: [NSLocalizedDescriptionKey: errStr])
            }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: qemuImg)
            proc.arguments = ["create", "-f", "qcow2", "-o", "lazy_refcounts=on,cluster_size=65536", config.diskImagePath, "\(config.diskSizeGB)G"]
            let errPipe = Pipe()
            proc.standardError = errPipe
            try proc.run()
            proc.waitUntilExit()
            if proc.terminationStatus != 0 {
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                let errMsg = String(data: errData, encoding: .utf8) ?? "알 수 없는 디스크 생성 오류"
                diagnostics.record(vm: config, component: "Disk", severity: .error, message: "가상 디스크 생성 실패", rawDetail: errMsg)
                throw NSError(domain: "WinOnMac", code: 11, userInfo: [NSLocalizedDescriptionKey: errMsg])
            }
            appendLog(for: config.id, "가상 디스크 생성 완료: \(config.diskSizeGB)GB (\(config.diskImagePath))")
            diagnostics.record(vm: config, component: "Disk", severity: .info, message: "NVMe QCOW2 가상 디스크(\(config.diskSizeGB)GB) 생성 완료")
        }
        
        if config.enableUEFI {
            try prepareUEFIFirmware(for: config)
        }
        
        if let firstShare = config.sharedFolders.first {
            try fm.createDirectory(atPath: firstShare.hostPath, withIntermediateDirectories: true)
            try injectWindows11BypassFiles(into: firstShare.hostPath, arch: config.architecture, osInstalled: config.isOSInstalled)
        }
    }
    
    /// Folder on the MAC SHARED drive that holds the WinOnMac helper files, so the drive root stays tidy
    nonisolated static let shareToolsFolderName = "WinOnMac"
    
    /// Files earlier versions wrote to the drive root that nothing uses any more, plus old root copies
    /// of the helper files that now live in the tools folder. Only these exact names are removed.
    private static let obsoleteShareRootFiles = [
        "Mac_Screen_Controller_Widget.bat", "Mac_Toggle_Fullscreen.bat", "Mac_Window_Mode_100%.bat",
        "BypassWin11Check.reg", "_win_cmd.txt", ".DS_Store",
        "1_Click_Install_Network_And_Display.bat", "2_Click_Windows_Diet_Turbo_Optimizer.bat",
        "WinOnMac_Turbo_Optimizer.ps1", "_guest_cmd_watcher.ps1",
    ]
    
    private func tidyShareRoot(_ folderPath: String) {
        let fm = FileManager.default
        for name in Self.obsoleteShareRootFiles {
            try? fm.removeItem(atPath: (folderPath as NSString).appendingPathComponent(name))
        }
        // Empty "MSI*.tmp" folders that Windows installers leave behind on the drive
        for name in (try? fm.contentsOfDirectory(atPath: folderPath)) ?? [] where name.hasPrefix("MSI") && name.hasSuffix(".tmp") {
            let path = (folderPath as NSString).appendingPathComponent(name)
            if ((try? fm.contentsOfDirectory(atPath: path)) ?? ["x"]).isEmpty { try? fm.removeItem(atPath: path) }
        }
    }
    
    private func injectWindows11BypassFiles(into folderPath: String, arch: VMArchitecture, osInstalled: Bool) throws {
        tidyShareRoot(folderPath)
        let toolsPath = (folderPath as NSString).appendingPathComponent(Self.shareToolsFolderName)
        try FileManager.default.createDirectory(atPath: toolsPath, withIntermediateDirectories: true)
        let efiBootRel = (arch == .arm64) ? "bootaa64.efi" : "bootx64.efi"
        let winArchStr = (arch == .arm64) ? "arm64" : "amd64"
        let drvArchFolder = (arch == .arm64) ? "ARM64" : "amd64"
        
        let startupNsh = """
        @echo -off
        echo ==========================================================
        echo   WinOnMac: Auto-Booting Guest OS...
        echo ==========================================================
        for %i in 0 1 2 3 4 5 6
            if exist FS%i:\\EFI\\Microsoft\\Boot\\bootmgfw.efi then
                FS%i:\\EFI\\Microsoft\\Boot\\bootmgfw.efi
            endif
        endfor
        for %i in 0 1 2 3 4 5 6
            if exist FS%i:\\efi\\boot\\\(efiBootRel) then
                FS%i:\\efi\\boot\\\(efiBootRel)
            endif
        endfor
        """
        let nshPath = (folderPath as NSString).appendingPathComponent("startup.nsh")
        try startupNsh.replacingOccurrences(of: "\n", with: "\r\n").write(toFile: nshPath, atomically: true, encoding: .utf8)
        
        let autounattendXML = """
        <?xml version="1.0" encoding="utf-8"?>
        <unattend xmlns="urn:schemas-microsoft-com:unattend">
            <settings pass="windowsPE">
                <component name="Microsoft-Windows-PnpCustomizationsWinPE" processorArchitecture="\(winArchStr)" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
                    <DriverPaths>
                        <PathAndCredentials wcm:action="add" wcm:keyValue="1"><Path>D:\\Drivers\\NetKVM\\w10\\\(drvArchFolder)</Path></PathAndCredentials>
                        <PathAndCredentials wcm:action="add" wcm:keyValue="2"><Path>E:\\Drivers\\NetKVM\\w10\\\(drvArchFolder)</Path></PathAndCredentials>
                        <PathAndCredentials wcm:action="add" wcm:keyValue="3"><Path>F:\\Drivers\\NetKVM\\w10\\\(drvArchFolder)</Path></PathAndCredentials>
                        <PathAndCredentials wcm:action="add" wcm:keyValue="4"><Path>D:\\Drivers\\viogpu\\w10\\\(drvArchFolder)</Path></PathAndCredentials>
                        <PathAndCredentials wcm:action="add" wcm:keyValue="5"><Path>E:\\Drivers\\viogpu\\w10\\\(drvArchFolder)</Path></PathAndCredentials>
                        <PathAndCredentials wcm:action="add" wcm:keyValue="6"><Path>F:\\Drivers\\viogpu\\w10\\\(drvArchFolder)</Path></PathAndCredentials>
                        <PathAndCredentials wcm:action="add" wcm:keyValue="7"><Path>D:\\Drivers\\Balloon\\w10\\\(drvArchFolder)</Path></PathAndCredentials>
                        <PathAndCredentials wcm:action="add" wcm:keyValue="8"><Path>E:\\Drivers\\Balloon\\w10\\\(drvArchFolder)</Path></PathAndCredentials>
                    </DriverPaths>
                </component>
                <component name="Microsoft-Windows-Setup" processorArchitecture="\(winArchStr)" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
                    <RunSynchronous>
                        <RunSynchronousCommand wcm:action="add">
                            <Order>1</Order>
                            <Path>reg add HKLM\\SYSTEM\\Setup\\LabConfig /v BypassTPMCheck /t REG_DWORD /d 1 /f</Path>
                        </RunSynchronousCommand>
                        <RunSynchronousCommand wcm:action="add">
                            <Order>2</Order>
                            <Path>reg add HKLM\\SYSTEM\\Setup\\LabConfig /v BypassSecureBootCheck /t REG_DWORD /d 1 /f</Path>
                        </RunSynchronousCommand>
                        <RunSynchronousCommand wcm:action="add">
                            <Order>3</Order>
                            <Path>reg add HKLM\\SYSTEM\\Setup\\LabConfig /v BypassRAMCheck /t REG_DWORD /d 1 /f</Path>
                        </RunSynchronousCommand>
                        <RunSynchronousCommand wcm:action="add">
                            <Order>4</Order>
                            <Path>reg add HKLM\\SYSTEM\\Setup\\LabConfig /v BypassCPUCheck /t REG_DWORD /d 1 /f</Path>
                        </RunSynchronousCommand>
                    </RunSynchronous>
                </component>
            </settings>
        </unattend>
        """
        // Windows Setup only reads this from a drive root, and only while installing
        let xmlPath = (folderPath as NSString).appendingPathComponent("autounattend.xml")
        if osInstalled {
            try? FileManager.default.removeItem(atPath: xmlPath)
        } else {
            try autounattendXML.write(toFile: xmlPath, atomically: true, encoding: .utf8)
        }
        
        let setupBat = """
        @echo off
        net session >nul 2>&1
        if %errorLevel% neq 0 (
            powershell -Command "Start-Process '%~f0' -Verb RunAs"
            exit /b
        )
        echo ========================================================
        echo   WinOnMac: Network & High-Resolution Display Installer
        echo ========================================================
        for %%D in (D E F G H) do (
            if exist "%%D:\\Drivers\\NetKVM\\w10\\\(drvArchFolder)\\netkvm.inf" (
                pnputil /add-driver "%%D:\\Drivers\\NetKVM\\w10\\\(drvArchFolder)\\*.inf" /install
                pnputil /add-driver "%%D:\\Drivers\\viogpu\\w10\\\(drvArchFolder)\\*.inf" /install
                pnputil /add-driver "%%D:\\Drivers\\vioserial\\w10\\\(drvArchFolder)\\*.inf" /install
                pnputil /add-driver "%%D:\\Drivers\\Balloon\\w10\\\(drvArchFolder)\\*.inf" /install
            )
        )
        reg add "HKLM\\SYSTEM\\CurrentControlSet\\Control\\Terminal Server" /v fDenyTSConnections /t REG_DWORD /d 0 /f >nul 2>&1
        netsh advfirewall firewall set rule group="remote desktop" new enable=Yes >nul 2>&1
        copy /Y "%~dp0_guest_cmd_watcher.ps1" "%PUBLIC%\\WinOnMac_GuestAgent.ps1" >nul 2>&1
        reg add "HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Run" /v WinOnMacGuestAgent /t REG_SZ /d "powershell.exe -WindowStyle Hidden -NoProfile -ExecutionPolicy Bypass -File \"%PUBLIC%\\WinOnMac_GuestAgent.ps1\"" /f >nul 2>&1
        start "" powershell.exe -WindowStyle Hidden -NoProfile -ExecutionPolicy Bypass -File "%PUBLIC%\\WinOnMac_GuestAgent.ps1"
        if exist "%~dp0WinOnMac_Turbo_Optimizer.ps1" (
            powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0WinOnMac_Turbo_Optimizer.ps1"
        )
        """
        let batPath = (toolsPath as NSString).appendingPathComponent("1_Click_Install_Network_And_Display.bat")
        try setupBat.replacingOccurrences(of: "\n", with: "\r\n").write(toFile: batPath, atomically: true, encoding: .utf8)
        
        // BOM: PowerShell 5 reads BOM-less scripts as ANSI and would garble the Korean text
        let turboPs1 = "\u{FEFF}" + GuestBridgeServer.turboOptimizerGUIScript
        let ps1Path = (toolsPath as NSString).appendingPathComponent("WinOnMac_Turbo_Optimizer.ps1")
        try turboPs1.replacingOccurrences(of: "\n", with: "\r\n").write(toFile: ps1Path, atomically: true, encoding: .utf8)
        
        let dietBat = """
        @echo off
        powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0WinOnMac_Turbo_Optimizer.ps1"
        """
        let dietPath = (toolsPath as NSString).appendingPathComponent("2_Click_Windows_Diet_Turbo_Optimizer.bat")
        try dietBat.replacingOccurrences(of: "\n", with: "\r\n").write(toFile: dietPath, atomically: true, encoding: .utf8)
        
        let guestWatcherPs1 = GuestBridgeServer.persistentGuestAgentScript
        let watcherPath = (toolsPath as NSString).appendingPathComponent("_guest_cmd_watcher.ps1")
        try guestWatcherPs1.replacingOccurrences(of: "\n", with: "\r\n").write(toFile: watcherPath, atomically: true, encoding: .utf8)
    }
    
    func prepareUEFIFirmware(for config: VMConfig, forceRecreate: Bool = false) throws {
        let fm = FileManager.default
        var shareDirs: [String] = []
        if let bundleShare = Bundle.main.resourceURL?.appendingPathComponent("qemu").path {
            shareDirs.append(bundleShare)
        }
        if !Self.bundledEngineOnly { shareDirs += [
            "/opt/homebrew/share/qemu",
            "/usr/local/share/qemu",
            "/opt/local/share/qemu"
        ] }
        
        guard let shareDir = shareDirs.first(where: { fm.fileExists(atPath: $0) }) else {
            let errStr = "QEMU UEFI 펌웨어 디렉토리를 찾을 수 없습니다."
            diagnostics.record(vm: config, component: "UEFI", severity: .error, message: errStr)
            throw NSError(domain: "WinOnMac", code: 2, userInfo: [NSLocalizedDescriptionKey: errStr])
        }
        
        if forceRecreate {
            try? fm.removeItem(atPath: config.efiCodePath)
            try? fm.removeItem(atPath: config.nvramPath)
        }
        
        if config.architecture == .arm64 {
            let srcCode = "\(shareDir)/edk2-aarch64-code.fd"
            let srcVars = "\(shareDir)/edk2-arm-vars.fd"
            if !fm.fileExists(atPath: config.efiCodePath) && fm.fileExists(atPath: srcCode) {
                try fm.copyItem(atPath: srcCode, toPath: config.efiCodePath)
                try padFileTo64MB(path: config.efiCodePath)
            }
            if !fm.fileExists(atPath: config.nvramPath) {
                if fm.fileExists(atPath: srcVars) {
                    try fm.copyItem(atPath: srcVars, toPath: config.nvramPath)
                } else {
                    fm.createFile(atPath: config.nvramPath, contents: nil)
                }
                try padFileTo64MB(path: config.nvramPath)
            }
            diagnostics.record(vm: config, component: "UEFI", severity: .info, message: "ARM64 UEFI 펌웨어 및 64MB NVRAM 준비 완료")
        } else {
            let srcCode = "\(shareDir)/edk2-x86_64-code.fd"
            let srcVars = "\(shareDir)/edk2-i386-vars.fd"
            if !fm.fileExists(atPath: config.efiCodePath) && fm.fileExists(atPath: srcCode) {
                try fm.copyItem(atPath: srcCode, toPath: config.efiCodePath)
            }
            if !fm.fileExists(atPath: config.nvramPath) && fm.fileExists(atPath: srcVars) {
                try fm.copyItem(atPath: srcVars, toPath: config.nvramPath)
            }
        }
    }
    
    private func padFileTo64MB(path: String) throws {
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        try handle.truncate(atOffset: 64 * 1024 * 1024)
    }
    
    // MARK: - Build Universal Optimized QEMU Command Line
    
    /// QEMU's virtual FAT drive has a fixed size: measured with qemu-img 11.1, about 503 MiB of
    /// data fits, and every file and folder takes at least one 16 KiB cluster. Past that QEMU refuses
    /// to start at all, so we keep a small margin.
    nonisolated static let sharedFolderLimitMB = 500
    
    /// Space the folder would take on the virtual FAT drive, in MiB. Stops counting once over `limitMB`.
    nonisolated static func sharedFolderUsageMB(path: String, limitMB: Int = sharedFolderLimitMB) -> Int {
        let cluster: Int64 = 16 * 1024
        let limitBytes = Int64(limitMB) * 1024 * 1024
        let keys: [URLResourceKey] = [.fileSizeKey, .isDirectoryKey, .isSymbolicLinkKey]
        var total: Int64 = 0
        var pending = [URL(fileURLWithPath: path)]
        var visited = Set<String>()
        // vvfat follows symlinks, so linked folders and files count at their real size
        while let dir = pending.popLast() {
            let real = dir.resolvingSymlinksInPath().path
            guard visited.insert(real).inserted,
                  let walker = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: keys) else { continue }
            for case let url as URL in walker {
                var values = try? url.resourceValues(forKeys: Set(keys))
                if values?.isSymbolicLink == true {
                    let target = url.resolvingSymlinksInPath()
                    values = try? target.resourceValues(forKeys: Set(keys))
                    if values?.isDirectory == true { pending.append(target); total += cluster; continue }
                }
                let size = values?.isDirectory == true ? 0 : Int64(values?.fileSize ?? 0)
                total += max(cluster, (size + cluster - 1) / cluster * cluster)
                // Stop early, but report "over" rather than a truncated number that would pass the check
                if total > limitBytes { return limitMB + 1 }
            }
        }
        return Int((total + 1024 * 1024 - 1) / (1024 * 1024))
    }
    
    /// When the shared folder is too big for the virtual drive, QEMU won't boot at all. Boot without
    /// the drive instead and tell the user why it is missing.
    private func shareFitsOrReport(_ path: String, config: VMConfig) -> Bool {
        let usageMB = Self.sharedFolderUsageMB(path: path)
        guard usageMB > Self.sharedFolderLimitMB else { return true }
        let msg = String(localized: "공유 폴더에 파일이 너무 많아(약 \(usageMB)MB, 최대 \(Self.sharedFolderLimitMB)MB) 이번에는 MAC SHARED 드라이브 없이 Windows를 켭니다. 큰 파일을 폴더 밖으로 옮기면 다음 부팅부터 다시 보입니다.")
        guestBridge.lastGuestStatusMessage = msg
        appendLog(for: config.id, msg)
        diagnostics.record(vm: config, component: "Shared Folder", severity: .warning, message: msg)
        return false
    }
    
    func buildQemuArguments(for config: VMConfig) -> [String] {
        var args: [String] = []
        let useHVF = config.architecture.usesNativeHVF
        
        if config.architecture == .arm64 {
            args += [
                "-machine", "virt,highmem=on",
                "-accel", useHVF ? "hvf" : "tcg,thread=multi,tb-size=1024",
                "-cpu", useHVF ? "host" : "max"
            ]
        } else {
            args += [
                "-machine", "q35",
                "-accel", useHVF ? "hvf" : "tcg,thread=multi,tb-size=1024",
                "-cpu", useHVF ? "host" : "max"
            ]
        }
        
        args += [
            "-smp", "\(config.cpuCores),sockets=1,dies=1,clusters=1,cores=\(config.cpuCores),threads=1",
            "-m", "\(config.memoryMB)"
        ]
        
        if config.enableUEFI && FileManager.default.fileExists(atPath: config.efiCodePath) {
            args += [
                "-drive", "if=pflash,format=raw,file=\(config.efiCodePath),readonly=on",
                "-drive", "if=pflash,format=raw,file=\(config.nvramPath)"
            ]
        }
        
        if config.enableTPM && isSwtpmInstalled && config.architecture == .x86_64 {
            args += [
                "-chardev", "socket,id=chrtpm,path=\(config.tpmSocketPath)",
                "-tpmdev", "emulator,id=tpm0,chardev=chrtpm",
                "-device", "tpm-tis,tpmdev=tpm0"
            ]
        }
        
        let dims = config.displayDimensions
        if config.architecture == .arm64 {
            if let iso = config.isoPath, !iso.isEmpty, FileManager.default.fileExists(atPath: iso) {
                args += [
                    "-device", "ramfb",
                    "-device", "virtio-gpu-pci,xres=\(dims.width),yres=\(dims.height)"
                ]
            } else {
                args += [
                    "-device", "virtio-gpu-pci,xres=\(dims.width),yres=\(dims.height)"
                ]
            }
        } else {
            args += ["-vga", "std"]
        }
        
        args += [
            "-display", "cocoa,show-cursor=off,zoom-to-fit=on,full-screen=off,swap-opt-cmd=off",
            "-device", "qemu-xhci,id=xhci",
            "-device", "usb-kbd",
            "-device", "usb-tablet"
        ]
        
        if config.enableAudio {
            args += [
                "-audiodev", "coreaudio,id=audio0,out.buffer-count=4",
                "-device", "ich9-intel-hda",
                "-device", "hda-output,audiodev=audio0"
            ]
        }
        
        args += [
            "-drive", "file=\(config.diskImagePath),format=qcow2,if=none,id=nvme0,cache=writeback,aio=threads,l2-cache-size=32M,detect-zeroes=unmap,discard=unmap",
            "-device", "nvme,drive=nvme0,serial=winonmac-nvme0,model=WinOnMac NVMe,bootindex=1",
            "-device", "virtio-rng-pci"
        ]
        if Self.balloonSupported {
            args += ["-device", "virtio-balloon-pci,deflate-on-oom=on,free-page-reporting=on"]
        }
        
        if let iso = config.isoPath, !iso.isEmpty, FileManager.default.fileExists(atPath: iso) {
            args += [
                "-drive", "file=\(iso),media=cdrom,readonly=on,if=none,id=cdrom0",
                "-device", "usb-storage,drive=cdrom0,bootindex=0"
            ]
        }
        
        let effectiveVirtioPath = config.virtioIsoPath ?? (config.vmDirectoryPath as NSString).appendingPathComponent("virtio-win.iso")
        if !effectiveVirtioPath.isEmpty, FileManager.default.fileExists(atPath: effectiveVirtioPath) {
            args += [
                "-drive", "file=\(effectiveVirtioPath),media=cdrom,readonly=on,if=none,id=cdrom1",
                "-device", "usb-storage,drive=cdrom1,bootindex=2"
            ]
        }
        
        if config.networkMode == .sharedNAT {
            var netdevStr = "user,id=net0"
            for rule in config.portForwards {
                netdevStr += ",hostfwd=\(rule.protocol)::\(rule.hostPort)-:\(rule.guestPort)"
            }
            if let firstShare = config.sharedFolders.first, FileManager.default.fileExists(atPath: firstShare.hostPath),
               shareFitsOrReport(firstShare.hostPath, config: config) {
                let rwFlag = firstShare.readOnly ? "ro" : "rw"
                args += [
                    "-drive", "file=fat:\(rwFlag):\(firstShare.hostPath),format=raw,if=none,id=share0,file.label=MAC SHARED",
                    "-device", "usb-storage,drive=share0"
                ]
            }
            args += [
                "-netdev", netdevStr,
                "-device", "virtio-net-pci,netdev=net0"
            ]
        } else {
            args += ["-nic", "none"]
        }
        
        args += [
            "-qmp", "unix:\(config.qmpSocketPath),server,nowait"
        ]
        
        if !config.customQemuArgs.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let extra = config.customQemuArgs.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
            args += extra
        }
        
        return args
    }
    
    // MARK: - Start / Stop / Pause / Resume VM
    
    func startVM(_ config: VMConfig) {
        // Only from a fully stopped VM: startup kills leftover QEMU processes for this disk
        guard isVMOff(config), !shuttingDownVMs.contains(config.id) else { return }
        guard !busyDisks.contains(config.id) else {
            guestBridge.lastGuestStatusMessage = String(localized: "스냅샷·복원·디스크 정리가 끝난 뒤에 Windows를 켤 수 있습니다.")
            return
        }
        checkEnvironment()
        configuredMemoryByVM[config.id] = config.memoryMB
        
        let checks = diagnostics.runPreFlightChecks(for: config, backend: self)
        for failed in checks where !failed.passed {
            diagnostics.record(
                vm: config,
                component: "Pre-Flight",
                severity: .warning,
                message: "사전 점검 주의 항목: \(failed.title)",
                rawDetail: failed.detail,
                suggestedFix: failed.fixTitle
            )
        }
        
        guard let qemuExec = findExecutable(config.architecture.qemuBinaryName) else {
            vmStatuses[config.id] = .error
            let msg = "\(config.architecture.qemuBinaryName) 실행 파일을 찾을 수 없습니다."
            appendLog(for: config.id, "오류: \(msg)")
            diagnostics.record(vm: config, component: "QEMU", severity: .critical, message: msg)
            return
        }
        
        vmStatuses[config.id] = .starting
        let generation = (bootGeneration[config.id] ?? 0) + 1
        bootGeneration[config.id] = generation
        appendLog(for: config.id, "=== [\(config.name)] 가상머신 부팅 준비 중 ===")
        
        // Everything slow (process cleanup, TPM wait, driver download, wrapper build) runs off the
        // main thread so the window stays responsive while Windows is being prepared.
        Task { await bootVM(config, qemuExec: qemuExec, generation: generation) }
    }
    
    /// True while a start is still wanted; stopVM flips the status to cancel a boot in progress.
    private func isStillStarting(_ config: VMConfig, generation: Int) -> Bool {
        if vmStatuses[config.id] == .starting && bootGeneration[config.id] == generation { return true }
        // A newer start owns the TPM now; only clean up when this boot was simply cancelled
        guard bootGeneration[config.id] == generation else { return false }
        if let tpm = tpmProcesses.removeValue(forKey: config.id), tpm.isRunning {
            tpm.terminate()
        }
        appendLog(for: config.id, "가상머신 시작이 취소되었습니다.")
        return false
    }
    
    private func bootVM(_ config: VMConfig, qemuExec: String, generation: Int) async {
        let diskPath = config.diskImagePath
        await Task.detached {
            Self.killOrphanedQemu(diskPath: diskPath)
        }.value
        guard isStillStarting(config, generation: generation) else { return }
        
        do {
            try provisionVMFiles(for: config)
        } catch {
            vmStatuses[config.id] = .error
            appendLog(for: config.id, "파일 준비 실패: \(error.localizedDescription)")
            diagnostics.record(vm: config, component: "Provisioning", severity: .error, message: "파일 프로비저닝 실패", rawDetail: error.localizedDescription)
            return
        }
        
        try? FileManager.default.removeItem(atPath: config.tpmSocketPath)
        try? FileManager.default.removeItem(atPath: (config.tpmDirPath as NSString).appendingPathComponent(".lock"))
        try? FileManager.default.removeItem(atPath: config.qmpSocketPath)
        
        var startedTpmPID: Int32? = nil
        let service = self
        
        if config.enableTPM && config.architecture == .x86_64, let swtpmExec = findExecutable("swtpm") {
            let tpmProc = Process()
            tpmProc.executableURL = URL(fileURLWithPath: swtpmExec)
            tpmProc.arguments = [
                "socket",
                "--tpmstate", "dir=\(config.tpmDirPath)",
                "--ctrl", "type=unixio,path=\(config.tpmSocketPath)",
                "--tpm2",
                "--log", "level=1"
            ]
            let tpmErrPipe = Pipe()
            tpmProc.standardError = tpmErrPipe
            let vmCopy = config
            tpmErrPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if !data.isEmpty, let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                    Task { @MainActor in
                        service.appendLog(for: vmCopy.id, "[SWTPM] \(text)")
                    }
                }
            }
            
            do {
                try tpmProc.run()
                tpmProcesses[config.id] = tpmProc
                startedTpmPID = tpmProc.processIdentifier
                let tpmSocket = config.tpmSocketPath
                await Task.detached {
                    var waited = 0.0
                    while !FileManager.default.fileExists(atPath: tpmSocket) && waited < 2.5 {
                        try? await Task.sleep(for: .milliseconds(80))
                        waited += 0.08
                    }
                }.value
            } catch {
                appendLog(for: config.id, "경고: swtpm 실행 실패 (\(error.localizedDescription))")
            }
            guard isStillStarting(config, generation: generation) else { return }
        }
        
        if config.virtioIsoPath == nil || !FileManager.default.fileExists(atPath: config.virtioIsoPath ?? "") {
            let autoVirtioPath = (config.vmDirectoryPath as NSString).appendingPathComponent("virtio-win.iso")
            if !FileManager.default.fileExists(atPath: autoVirtioPath) {
                appendLog(for: config.id, "VirtIO 드라이버 ISO 자동 다운로드 중...")
                guestBridge.lastGuestStatusMessage = String(localized: "Windows 드라이버를 내려받고 있습니다... (처음 한 번만)")
                let ok = await Task.detached {
                    Self.downloadFile(
                        from: "https://github.com/utmapp/qemu/releases/download/v7.0.0-utm/spice-guest-tools-0.164.4.iso",
                        to: autoVirtioPath
                    )
                }.value
                appendLog(for: config.id, ok ? "VirtIO 드라이버 ISO 다운로드 완료" : "경고: VirtIO 드라이버 ISO 다운로드 실패 (드라이버 없이 부팅합니다)")
                guard isStillStarting(config, generation: generation) else { return }
            }
        }
        
        var args = buildQemuArguments(for: config)
        let host = await Task.detached {
            Self.displayHostExecutable(for: qemuExec)
        }.value
        if let err = host.error {
            diagnostics.record(vm: config, component: "Engine", severity: .warning, message: "Windows 표시용 앱 번들 생성 실패 · 기본 엔진으로 실행합니다", rawDetail: err)
        }
        let hostExec = host.path
        // Always pass the data dir: the bundled engine's compiled-in fallback is a Homebrew path
        if let dataDir = Self.qemuDataDir(for: qemuExec) {
            args = ["-L", dataDir] + args
        }
        guard isStillStarting(config, generation: generation) else { return }
        
        let qemuProc = Process()
        qemuProc.executableURL = URL(fileURLWithPath: hostExec)
        qemuProc.arguments = args
        
        var env = ProcessInfo.processInfo.environment
        let candidateDylibPaths: [String?] = [
            Bundle.main.resourceURL?.appendingPathComponent("libWinOnMacBridge.dylib").path,
            (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent("WinOnMac.app/Contents/Resources/libWinOnMacBridge.dylib"),
            "/Applications/WinOnMac.app/Contents/Resources/libWinOnMacBridge.dylib"
        ]
        if let dylibPath = candidateDylibPaths.compactMap({ $0 }).first(where: { FileManager.default.fileExists(atPath: $0) }) {
            env["DYLD_INSERT_LIBRARIES"] = dylibPath
            env["WINONMAC_DROP_TOKEN"] = GuestBridgeServer.dropToken
        }
        let dims = config.displayDimensions
        env["WINONMAC_TARGET_WIDTH"] = "\(dims.width)"
        env["WINONMAC_TARGET_HEIGHT"] = "\(dims.height)"
        // The injected titlebar bridge follows the language this app is actually showing
        env["WINONMAC_LANG"] = Bundle.main.preferredLocalizations.first ?? "ko"
        qemuProc.environment = env
        
        let outPipe = Pipe()
        let errPipe = Pipe()
        qemuProc.standardOutput = outPipe
        qemuProc.standardError = errPipe
        
        let vmID = config.id
        let vmSnapshot = config
        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty, let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                Task { @MainActor in
                    service.appendLog(for: vmID, text)
                }
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty, let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                Task { @MainActor in
                    service.appendLog(for: vmID, "[STDERR] " + text)
                    let sev: DiagnosticSeverity = text.lowercased().contains("warning") ? .warning : .error
                    service.diagnostics.record(vm: vmSnapshot, component: "QEMU-STDERR", severity: sev, message: "QEMU 런타임 메시지", rawDetail: text)
                }
            }
        }
        
        qemuProc.terminationHandler = { proc in
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            let exitCode = proc.terminationStatus
            Task { @MainActor in
                // A newer QEMU for this VM may already be running; leave its state alone
                if let current = service.runningProcesses[vmID], current !== proc { return }
                service.runningProcesses.removeValue(forKey: vmID)
                service.cachedReattachedPIDs.removeValue(forKey: vmID)
                service.shuttingDownVMs.remove(vmID)
                if let tpm = service.tpmProcesses.removeValue(forKey: vmID), tpm.isRunning {
                    tpm.terminate()
                }
                service.diagnostics.notifyVMStopped(vmID: vmID)
                let lastLog = (service.vmLogs[vmID] ?? "")
                let isShutdownTeardownSegv = (exitCode == 11 && !lastLog.contains("Error:") && !lastLog.contains("Failed to"))
                if exitCode == 0 || exitCode == 2 || exitCode == 15 || isShutdownTeardownSegv {
                    service.vmStatuses[vmID] = .stopped
                    service.appendLog(for: vmID, "가상머신이 종료되었습니다.")
                } else {
                    service.vmStatuses[vmID] = .error
                    service.appendLog(for: vmID, "오류: 가상머신 비정상 종료 (종료 코드: \(exitCode))")
                    service.diagnostics.record(
                        vm: vmSnapshot,
                        component: "Lifecycle",
                        severity: .critical,
                        message: "QEMU 비정상 종료 감지 (Exit Code: \(exitCode))",
                        rawDetail: String(lastLog.suffix(400))
                    )
                }
            }
        }
        
        do {
            try qemuProc.run()
            runningProcesses[config.id] = qemuProc
            vmStatuses[config.id] = .running
            diagnostics.notifyVMStarted(vmID: config.id, qemuPID: qemuProc.processIdentifier, tpmPID: startedTpmPID)
            appendLog(for: config.id, "가상머신 실행 시작 (PID: \(qemuProc.processIdentifier))")
        } catch {
            vmStatuses[config.id] = .error
            if let tpm = tpmProcesses.removeValue(forKey: config.id), tpm.isRunning {
                tpm.terminate()
            }
            appendLog(for: config.id, "QEMU 실행 실패: \(error.localizedDescription)")
            diagnostics.record(vm: config, component: "QEMU", severity: .critical, message: "QEMU 시작 실패", rawDetail: error.localizedDescription)
        }
    }
    
    func stopVM(_ config: VMConfig, force: Bool = false) {
        if vmStatuses[config.id] == .starting && runningProcesses[config.id] == nil {
            // Still preparing (download, TPM, wrapper): bootVM sees this and stops before launching
            vmStatuses[config.id] = .stopped
            return
        }
        if force {
            appendLog(for: config.id, "강제 종료 요청...")
            if let proc = runningProcesses[config.id] {
                // Status flips to .stopped in the termination handler, once the disk is really closed,
                // so snapshot/restore/start stay locked until then
                shuttingDownVMs.insert(config.id)
                if let tpm = tpmProcesses[config.id] { tpm.terminate() }
                proc.terminate()
                return
            } else {
                let diskPath = config.diskImagePath
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
                    let task = Process()
                    task.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
                    task.arguments = ["-f", diskPath]
                    try? task.run()
                }
            }
            if let tpm = tpmProcesses[config.id] {
                tpm.terminate()
            }
            shuttingDownVMs.remove(config.id)
            cachedReattachedPIDs.removeValue(forKey: config.id)
            diagnostics.notifyVMStopped(vmID: config.id)
            vmStatuses[config.id] = .stopped
            return
        }
        
        // Graceful path: ask Windows to shut itself down via ACPI. QEMU exits on its own once the
        // guest powers off, and the termination handler / process monitor flips the status to .stopped.
        appendLog(for: config.id, "안전 종료 요청 (ACPI 전원 버튼)...")
        let wasPaused = (vmStatuses[config.id] == .paused)
        if wasPaused {
            // A paused guest cannot react to the power button, so resume it first
            resumeVM(config)
        }
        sendQMPPowerdown(socketPath: config.qmpSocketPath)
        shuttingDownVMs.insert(config.id)
        
        let vmID = config.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) { [weak self] in
            guard let self = self, self.shuttingDownVMs.contains(vmID) else { return }
            self.appendLog(for: vmID, "Windows가 90초 안에 종료되지 않았습니다. 저장하지 않은 작업이 있는지 확인하거나 [강제 종료]를 사용하세요.")
            self.guestBridge.lastGuestStatusMessage = String(localized: "Windows가 아직 종료 중입니다. 응답이 없으면 [강제 종료]를 사용하세요.")
        }
    }
    
    /// virtio-balloon is unreliable with 16 KB host pages (QEMU warns on every boot on Apple Silicon),
    /// so memory hand-back during pause is only attempted on Intel Macs.
    nonisolated static let balloonSupported = !HostHardwareProfile.isAppleSilicon
    
    func pauseVM(_ config: VMConfig) {
        guard vmStatuses[config.id] == .running else { return }
        configuredMemoryByVM[config.id] = config.memoryMB
        vmStatuses[config.id] = .paused
        appendLog(for: config.id, "가상머신 일시정지: CPU 동결(0%) 및 창 숨김")
        guestBridge.lastGuestStatusMessage = String(localized: "Windows를 일시정지했습니다. CPU 사용이 0%가 되어 Mac이 가벼워지고 배터리가 오래갑니다. [재개]를 누르면 바로 이어집니다.")
        
        hideQemuWindow()
        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name("com.jjshim.WinOnMac.WindowCommand"),
            object: nil,
            userInfo: ["command": "PAUSE_VM"],
            deliverImmediately: true
        )
        
        let minBalloonBytes: Int64 = 1024 * 1024 * 1024
        let sockPath = config.qmpSocketPath
        let vmID = config.id
        if Self.balloonSupported {
            QMPClient.executeCommands([
                "{\"execute\":\"balloon\",\"arguments\":{\"value\":\(minBalloonBytes)}}"
            ], socketPath: sockPath)
        }
        
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self = self, self.vmStatuses[vmID] == .paused else { return }
            QMPClient.executeCommands([#"{"execute":"stop"}"#], socketPath: sockPath)
            if let pid = self.findRunningQemuPID(for: vmID) {
                setpriority(PRIO_DARWIN_PROCESS, id_t(pid), PRIO_DARWIN_BG)
            }
        }
    }
    
    func resumeVM(_ config: VMConfig) {
        configuredMemoryByVM[config.id] = config.memoryMB
        vmStatuses[config.id] = .running
        appendLog(for: config.id, "▶ 가상머신 재개: CPU 재가동 및 창 다시 열기 완료")
        guestBridge.lastGuestStatusMessage = String(localized: "▶ Windows 창이 다시 열리며 일시정지 상태에서 즉시 복귀했습니다!")
        
        if let pid = findRunningQemuPID(for: config.id) {
            setpriority(PRIO_DARWIN_PROCESS, id_t(pid), 0)
        }
        
        var resumeCommands = [#"{"execute":"cont"}"#]
        if Self.balloonSupported {
            let fullBytes = Int64(config.memoryMB) * 1024 * 1024
            resumeCommands.append("{\"execute\":\"balloon\",\"arguments\":{\"value\":\(fullBytes)}}")
        }
        QMPClient.executeCommands(resumeCommands, socketPath: config.qmpSocketPath)
        
        activateQemuWindow()
        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name("com.jjshim.WinOnMac.WindowCommand"),
            object: nil,
            userInfo: ["command": "RESUME_VM"],
            deliverImmediately: true
        )
    }
    
    func pauseAnyActiveVM() {
        for (vmID, status) in vmStatuses where status == .running {
            let qmpSock = "/tmp/winonmac-\(vmID.uuidString.prefix(8))-qmp.sock"
            vmStatuses[vmID] = .paused
            guestBridge.lastGuestStatusMessage = String(localized: "Windows를 일시정지했습니다. CPU 사용이 0%가 되어 Mac이 가벼워지고 배터리가 오래갑니다. [재개]를 누르면 바로 이어집니다.")
            hideQemuWindow()
            DistributedNotificationCenter.default().postNotificationName(
                NSNotification.Name("com.jjshim.WinOnMac.WindowCommand"),
                object: nil,
                userInfo: ["command": "PAUSE_VM"],
                deliverImmediately: true
            )
            if Self.balloonSupported {
                QMPClient.executeCommands([
                    #"{"execute":"balloon","arguments":{"value":1073741824}}"#
                ], socketPath: qmpSock)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self = self, self.vmStatuses[vmID] == .paused else { return }
                QMPClient.executeCommands([#"{"execute":"stop"}"#], socketPath: qmpSock)
                if let pid = self.findRunningQemuPID(for: vmID) {
                    setpriority(PRIO_DARWIN_PROCESS, id_t(pid), PRIO_DARWIN_BG)
                }
            }
        }
    }
    
    func resumeAnyActiveVM() {
        for (vmID, status) in vmStatuses where status == .paused || status == .running {
            let qmpSock = "/tmp/winonmac-\(vmID.uuidString.prefix(8))-qmp.sock"
            vmStatuses[vmID] = .running
            guestBridge.lastGuestStatusMessage = String(localized: "▶ Windows 창이 다시 열리며 일시정지 상태에서 즉시 복귀했습니다!")
            if let pid = findRunningQemuPID(for: vmID) {
                setpriority(PRIO_DARWIN_PROCESS, id_t(pid), 0)
            }
            var resumeCommands = [#"{"execute":"cont"}"#]
            if Self.balloonSupported {
                let targetMB = configuredMemoryByVM[vmID] ?? HostHardwareProfile.recommendedMemoryMB
                let fullBytes = Int64(targetMB) * 1024 * 1024
                resumeCommands.append("{\"execute\":\"balloon\",\"arguments\":{\"value\":\(fullBytes)}}")
            }
            QMPClient.executeCommands(resumeCommands, socketPath: qmpSock)
        }
        activateQemuWindow()
        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name("com.jjshim.WinOnMac.WindowCommand"),
            object: nil,
            userInfo: ["command": "RESUME_VM"],
            deliverImmediately: true
        )
    }
    
    private func findRunningQemuPID(for vmID: UUID) -> Int32? {
        if let proc = runningProcesses[vmID], proc.isRunning {
            return proc.processIdentifier
        }
        if let cached = cachedReattachedPIDs[vmID], kill(cached, 0) == 0 {
            return cached
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        proc.arguments = ["-f", vmID.uuidString]
        let pipe = Pipe()
        proc.standardOutput = pipe
        try? proc.run()
        proc.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let pidStr = out.components(separatedBy: .newlines).first, let pid = Int32(pidStr), pid > 0 {
            cachedReattachedPIDs[vmID] = pid
            return pid
        }
        cachedReattachedPIDs.removeValue(forKey: vmID)
        return nil
    }
    
    var hasActiveVM: Bool {
        vmStatuses.values.contains { $0 == .running || $0 == .paused || $0 == .starting }
    }
    
    /// Asks every running Windows to shut down (paused ones are resumed first so they can react)
    func shutDownAllForQuit() {
        for (vmID, status) in vmStatuses where status == .running || status == .paused || status == .starting {
            if status == .starting && runningProcesses[vmID] == nil {
                vmStatuses[vmID] = .stopped
                continue
            }
            let qmp = "/tmp/winonmac-\(vmID.uuidString.prefix(8))-qmp.sock"
            if status == .paused {
                QMPClient.executeCommands([#"{"execute":"cont"}"#], socketPath: qmp)
            }
            shuttingDownVMs.insert(vmID)
            sendQMPPowerdown(socketPath: qmp)
        }
    }
    
    func sendQMPPowerdown(socketPath: String) {
        QMPClient.executeCommands([#"{"execute":"system_powerdown"}"#], socketPath: socketPath)
    }
    
    nonisolated static func killOrphanedQemu(diskPath: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        task.arguments = ["-f", diskPath]
        try? task.run()
        task.waitUntilExit()
        if task.terminationStatus == 0 {
            // Something was killed; give it a moment to release the disk image lock
            Thread.sleep(forTimeInterval: 0.25)
        }
    }
    
    /// Downloads to a temporary file first so an interrupted download never looks like a finished ISO.
    nonisolated static func downloadFile(from url: String, to destination: String) -> Bool {
        let partial = destination + ".part"
        try? FileManager.default.removeItem(atPath: partial)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        proc.arguments = ["-L", "--fail", "--retry", "2", "--connect-timeout", "10", "-o", partial, url]
        do {
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else {
                try? FileManager.default.removeItem(atPath: partial)
                return false
            }
            try FileManager.default.moveItem(atPath: partial, toPath: destination)
            return true
        } catch {
            try? FileManager.default.removeItem(atPath: partial)
            return false
        }
    }
    
    // MARK: - Lightweight Process Monitor & Native Window Bridge
    
    func startHostCommandBridge() {
        let service = self
        commandWatcherTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { _ in
            Task { @MainActor in
                service.detectRunningQemuProcesses()
            }
        }
    }
    
    func detectRunningQemuProcesses() {
        let fm = FileManager.default
        guard let vmDirs = try? fm.contentsOfDirectory(at: baseStorageDir, includingPropertiesForKeys: nil) else { return }
        for dir in vmDirs {
            guard let vmID = UUID(uuidString: dir.lastPathComponent) else { continue }
            if let proc = runningProcesses[vmID], proc.isRunning { continue }
            if vmStatuses[vmID] == .starting { continue }
            
            let qmpSock = "/tmp/winonmac-\(vmID.uuidString.prefix(8))-qmp.sock"
            guard fm.fileExists(atPath: qmpSock) else {
                shuttingDownVMs.remove(vmID)
                if vmStatuses[vmID] == .running || vmStatuses[vmID] == .paused {
                    vmStatuses[vmID] = .stopped
                    diagnostics.notifyVMStopped(vmID: vmID)
                }
                continue
            }
            
            if let pid = findRunningQemuPID(for: vmID) {
                if vmStatuses[vmID] != .running && vmStatuses[vmID] != .paused {
                    let isPausedInQMP = QMPClient.queryIsPaused(socketPath: qmpSock)
                    vmStatuses[vmID] = isPausedInQMP ? .paused : .running
                    diagnostics.notifyVMStarted(vmID: vmID, qemuPID: pid, tpmPID: nil)
                }
            } else if vmStatuses[vmID] == .running || vmStatuses[vmID] == .paused {
                shuttingDownVMs.remove(vmID)
                vmStatuses[vmID] = .stopped
                diagnostics.notifyVMStopped(vmID: vmID)
            }
        }
    }
    
    func activateQemuWindow() {
        for app in NSWorkspace.shared.runningApplications where isDisplayHost(app) {
            app.unhide()
            app.activate(options: [.activateAllWindows])
        }
    }
    
    func hideQemuWindow() {
        for app in NSWorkspace.shared.runningApplications where isDisplayHost(app) {
            app.hide()
        }
    }
    
    func exitFullscreenAndRestore100PercentWindow() {
        activateQemuWindow()
        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name("com.jjshim.WinOnMac.WindowCommand"),
            object: nil,
            userInfo: ["command": "WINDOW_100"],
            deliverImmediately: true
        )
    }
    
    func toggleQemuFullscreen() {
        activateQemuWindow()
        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name("com.jjshim.WinOnMac.WindowCommand"),
            object: nil,
            userInfo: ["command": "TOGGLE_FULLSCREEN"],
            deliverImmediately: true
        )
    }
    
    func sendCommandToWindowsGuest(for config: VMConfig, command: String) {
        activateQemuWindow()
        guestBridge.dispatchCommand(command, qmpSocketPath: config.qmpSocketPath)
        diagnostics.record(vm: config, component: "Guest-Bridge", severity: .info, message: "Windows 내부로 실시간 명령 전송: \(command)")
    }
    
    func compactVirtualDisk(for config: VMConfig, completion: @escaping @MainActor @Sendable (String) -> Void) {
        guard isVMOff(config), runningProcesses[config.id] == nil, !busyDisks.contains(config.id) else {
            completion(String(localized: "가상머신이 꺼져 있을 때만 디스크 압축 최적화를 실행할 수 있습니다."))
            return
        }
        guard let qemuImg = findExecutable("qemu-img") else {
            completion(String(localized: "qemu-img 실행 파일을 찾을 수 없습니다."))
            return
        }
        let diskPath = config.diskImagePath
        let tempPath = diskPath + ".compact.qcow2"
        busyDisks.insert(config.id)
        let finish: @MainActor @Sendable (String) -> Void = { [weak self] message in
            self?.busyDisks.remove(config.id)
            completion(message)
        }
        Task.detached {
            let beforeBytes = (try? FileManager.default.attributesOfItem(atPath: diskPath)[.size] as? Int64) ?? 0
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: qemuImg)
            proc.arguments = ["convert", "-O", "qcow2", "-c", diskPath, tempPath]
            do {
                try proc.run()
                proc.waitUntilExit()
                if proc.terminationStatus == 0 && FileManager.default.fileExists(atPath: tempPath) {
                    // Atomic swap: the original disk stays in place until the compacted copy replaces it,
                    // so a failure here leaves the VM bootable instead of deleting its only disk image.
                    do {
                        _ = try FileManager.default.replaceItemAt(
                            URL(fileURLWithPath: diskPath),
                            withItemAt: URL(fileURLWithPath: tempPath)
                        )
                    } catch {
                        try? FileManager.default.removeItem(atPath: tempPath)
                        throw error
                    }
                    let afterBytes = (try? FileManager.default.attributesOfItem(atPath: diskPath)[.size] as? Int64) ?? 0
                    let bGB = Double(beforeBytes) / (1024*1024*1024)
                    let aGB = Double(afterBytes) / (1024*1024*1024)
                    await MainActor.run {
                        finish(String(format: String(localized: "디스크 다이어트 완료! (%.1f GB → %.1f GB)"), bGB, aGB))
                    }
                } else {
                    try? FileManager.default.removeItem(atPath: tempPath)
                    await MainActor.run {
                        finish(String(localized: "디스크 압축 중 오류가 발생했습니다."))
                    }
                }
            } catch {
                let errDesc = error.localizedDescription
                await MainActor.run {
                    finish(String(localized: "오류: \(errDesc)"))
                }
            }
        }
    }
    
    // MARK: - APFS Zero-Copy Instant Snapshot (0.01s CoW Time Machine Checkpoint)
    
    func snapshotDiskPath(for config: VMConfig) -> String {
        (config.vmDirectoryPath as NSString).appendingPathComponent("disk.snapshot.qcow2")
    }
    
    func hasSnapshot(for config: VMConfig) -> Bool {
        FileManager.default.fileExists(atPath: snapshotDiskPath(for: config))
    }
    
    func snapshotInfoString(for config: VMConfig) -> String {
        let path = snapshotDiskPath(for: config)
        guard FileManager.default.fileExists(atPath: path),
              let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let modDate = attrs[.modificationDate] as? Date else {
            return String(localized: "Windows를 끈 상태에서 저장하면 문제가 생겼을 때 이 시점으로 되돌릴 수 있습니다")
        }
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm"
        return String(localized: "\(df.string(from: modDate)) 저장됨 · 저장 칸은 1개이며 새로 저장하면 덮어씁니다")
    }
    
    /// Snapshots and restores copy the raw disk files, which is only consistent while QEMU is not running.
    func isVMOff(_ config: VMConfig) -> Bool {
        let status = vmStatuses[config.id] ?? .stopped
        return status == .stopped || status == .error
    }
    
    /// APFS clone (`cp -c`) into a temporary file, then an atomic swap into place: the destination is
    /// never deleted before a complete copy exists. Falls back to a regular copy off APFS.
    nonisolated private static func cloneAndSwap(from source: String, to destination: String) throws {
        let fm = FileManager.default
        let temp = destination + ".tmp-\(UUID().uuidString.prefix(8))"
        defer { try? fm.removeItem(atPath: temp) }
        
        let cp = Process()
        cp.executableURL = URL(fileURLWithPath: "/bin/cp")
        cp.arguments = ["-c", source, temp]
        try cp.run()
        cp.waitUntilExit()
        if cp.terminationStatus != 0 {
            try? fm.removeItem(atPath: temp)
            try fm.copyItem(atPath: source, toPath: temp)
        }
        try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: temp)
        
        if fm.fileExists(atPath: destination) {
            _ = try fm.replaceItemAt(URL(fileURLWithPath: destination), withItemAt: URL(fileURLWithPath: temp))
        } else {
            try fm.moveItem(atPath: temp, toPath: destination)
        }
    }
    
    func createAPFSSnapshot(for config: VMConfig, completion: @escaping @MainActor @Sendable (String) -> Void) {
        guard isVMOff(config), !busyDisks.contains(config.id) else {
            completion(String(localized: "스냅샷은 Windows를 종료한 뒤에 저장할 수 있습니다. 켜진 상태에서는 디스크 내용이 완전히 기록되지 않아 복원 시 문제가 생길 수 있습니다."))
            return
        }
        let srcDisk = config.diskImagePath
        let dstDisk = snapshotDiskPath(for: config)
        let srcNvram = config.nvramPath
        let dstNvram = (config.vmDirectoryPath as NSString).appendingPathComponent("nvram.snapshot.fd")
        let service = self
        busyDisks.insert(config.id)
        let finish: @MainActor @Sendable (String) -> Void = { [weak self] message in
            self?.busyDisks.remove(config.id)
            completion(message)
        }
        
        Task.detached(priority: .userInitiated) {
            var failure: String?
            do {
                try Self.cloneAndSwap(from: srcDisk, to: dstDisk)
                if FileManager.default.fileExists(atPath: srcNvram) {
                    try Self.cloneAndSwap(from: srcNvram, to: dstNvram)
                } else {
                    // Never pair this disk snapshot with firmware settings from an older one
                    try? FileManager.default.removeItem(atPath: dstNvram)
                }
            } catch {
                failure = error.localizedDescription
            }
            let failureMessage = failure
            await MainActor.run {
                let msg = failureMessage.map { String(localized: "스냅샷 저장 실패: \($0)") } ?? String(localized: "스냅샷을 저장했습니다. 언제든 이 시점으로 되돌릴 수 있습니다.")
                service.guestBridge.lastGuestStatusMessage = msg
                service.diagnostics.record(vm: config, component: "Snapshot", severity: failureMessage == nil ? .info : .error, message: msg)
                finish(msg)
            }
        }
    }
    
    func restoreAPFSSnapshot(for config: VMConfig, completion: @escaping @MainActor @Sendable (String) -> Void) {
        let srcSnap = snapshotDiskPath(for: config)
        let dstDisk = config.diskImagePath
        let srcNvramSnap = (config.vmDirectoryPath as NSString).appendingPathComponent("nvram.snapshot.fd")
        let dstNvram = config.nvramPath
        
        guard FileManager.default.fileExists(atPath: srcSnap) else {
            completion(String(localized: "저장된 스냅샷이 없습니다. 먼저 [지금 저장]을 눌러 주세요."))
            return
        }
        guard isVMOff(config), !busyDisks.contains(config.id) else {
            completion(String(localized: "복원은 Windows를 종료한 뒤에 할 수 있습니다. 다른 디스크 작업이 진행 중이면 끝난 뒤 다시 시도해 주세요."))
            return
        }
        let service = self
        busyDisks.insert(config.id)
        let finish: @MainActor @Sendable (String) -> Void = { [weak self] message in
            self?.busyDisks.remove(config.id)
            completion(message)
        }
        
        Task.detached(priority: .userInitiated) {
            var failure: String?
            var diskReplaced = false
            do {
                try Self.cloneAndSwap(from: srcSnap, to: dstDisk)
                diskReplaced = true
                if FileManager.default.fileExists(atPath: srcNvramSnap) {
                    try Self.cloneAndSwap(from: srcNvramSnap, to: dstNvram)
                }
            } catch {
                failure = diskReplaced
                    ? String(localized: "디스크는 복원했지만 펌웨어 설정(NVRAM) 복원에 실패했습니다: \(error.localizedDescription)")
                    : String(localized: "현재 디스크는 그대로입니다. \(error.localizedDescription)")
            }
            let failureMessage = failure
            await MainActor.run {
                let msg = failureMessage.map { String(localized: "복원 실패: \($0)") } ?? String(localized: "스냅샷 시점으로 Windows 디스크를 복원했습니다.")
                service.guestBridge.lastGuestStatusMessage = msg
                service.diagnostics.record(vm: config, component: "Snapshot", severity: failureMessage == nil ? .info : .error, message: msg)
                finish(msg)
            }
        }
    }
    
    // MARK: - Auto-Fix Actions
    
    func executeAutoFix(actionID: String, for config: inout VMConfig, store: VMStore) {
        // Fixes rewrite firmware, TPM and settings files that a running QEMU is using
        guard isVMOff(config), !busyDisks.contains(config.id) else {
            guestBridge.lastGuestStatusMessage = String(localized: "자동 복구는 Windows를 종료한 뒤에 실행할 수 있습니다.")
            return
        }
        switch actionID {
        case "disable_shared_folders", "shared_folder_vvfat":
            let safeShareDir = (config.vmDirectoryPath as NSString).appendingPathComponent("SharedWithWindows")
            try? FileManager.default.createDirectory(atPath: safeShareDir, withIntermediateDirectories: true)
            config.sharedFolders = [SharedFolder(name: "WinOnMac 공유폴더", hostPath: safeShareDir, readOnly: false)]
            store.updateVM(config)
            diagnostics.record(vm: config, component: "Auto-Fix", severity: .info, message: "전용 공유 폴더로 자동 전환 완료")
            
        case "recreate_firmware", "uefi_pflash":
            try? FileManager.default.createDirectory(atPath: config.vmDirectoryPath, withIntermediateDirectories: true)
            try? prepareUEFIFirmware(for: config, forceRecreate: true)
            diagnostics.record(vm: config, component: "Auto-Fix", severity: .info, message: "64MB UEFI 펌웨어 재생성 완료")
            
        case "reset_tpm_socket":
            if let tpm = tpmProcesses[config.id], tpm.isRunning {
                tpm.terminate()
            }
            try? FileManager.default.removeItem(atPath: config.tpmSocketPath)
            try? FileManager.default.removeItem(atPath: (config.tpmDirPath as NSString).appendingPathComponent(".lock"))
            diagnostics.record(vm: config, component: "Auto-Fix", severity: .info, message: "TPM 2.0 소켓 초기화 완료")
            
        case "host_ram":
            config.memoryMB = HostHardwareProfile.recommendedMemoryMB
            store.updateVM(config)
            diagnostics.record(vm: config, component: "Auto-Fix", severity: .info, message: "메모리 할당량을 권장 용량(\(config.memoryMB)MB)으로 조정 완료")
            
        case "port_check", "cleanup_stale_processes":
            for i in config.portForwards.indices {
                config.portForwards[i].hostPort += 10
            }
            store.updateVM(config)
            diagnostics.record(vm: config, component: "Auto-Fix", severity: .info, message: "충돌 포트를 대체 포트로 자동 변경 완료")
            
        default:
            break
        }
        diagnostics.runPreFlightChecks(for: config, backend: self)
    }
}
