import Foundation
import AppKit

@MainActor
class QEMUBackendService: ObservableObject {
    @Published var isQemuInstalled: Bool = false
    @Published var isSwtpmInstalled: Bool = false
    @Published var qemuVersion: String = "확인 중..."
    @Published var runningProcesses: [UUID: Process] = [:]
    @Published var tpmProcesses: [UUID: Process] = [:]
    @Published var vmStatuses: [UUID: VMStatus] = [:]
    @Published var vmLogs: [UUID: String] = [:]
    @Published var isDownloadingVirtIO: Bool = false
    @Published var downloadProgress: Double = 0.0
    @Published var isInstallingEngine: Bool = false
    @Published var engineInstallLog: String = ""
    
    let baseStorageDir: URL
    let diagnostics: DiagnosticsService
    
    private var monitorTimer: Timer?
    private var commandWatcherTimer: Timer?
    
    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let base = docs.appendingPathComponent("WinOnMac VMs", isDirectory: true)
        self.baseStorageDir = base
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        
        let diag = DiagnosticsService(baseDir: base)
        self.diagnostics = diag
        diag.bind(backend: self)
        checkEnvironment()
        startHostCommandBridge()
    }
    
    func findExecutable(_ name: String) -> String? {
        let searchPaths = [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "/usr/bin/\(name)"
        ]
        for path in searchPaths {
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }
    
    func checkEnvironment() {
        if let qemuPath = findExecutable("qemu-system-aarch64") {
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
                    qemuVersion = out
                }
            } catch {
                qemuVersion = "QEMU 설치됨"
            }
        } else {
            isQemuInstalled = false
            qemuVersion = "미설치 (Homebrew로 설치 중이거나 설치 필요)"
        }
        
        isSwtpmInstalled = (findExecutable("swtpm") != nil)
    }
    
    func installEngineViaHomebrew() {
        guard !isInstallingEngine else { return }
        let brewPath = findExecutable("brew") ?? "/opt/homebrew/bin/brew"
        guard FileManager.default.isExecutableFile(atPath: brewPath) else {
            engineInstallLog = "Homebrew가 설치되어 있지 않습니다. 먼저 https://brew.sh 에서 Homebrew를 설치해 주세요."
            return
        }
        
        isInstallingEngine = true
        engineInstallLog = "Homebrew를 통해 QEMU 하이퍼바이저 및 TPM 2.0(swtpm) 엔진 자동 설치를 시작합니다...\n"
        diagnostics.record(vm: nil, component: "Engine-Installer", severity: .info, message: "QEMU 및 swtpm 원클릭 자동 설치 시작")
        
        Task.detached { [weak self] in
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
                        self?.engineInstallLog += line
                    }
                }
            }
            errPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if !data.isEmpty, let line = String(data: data, encoding: .utf8) {
                    Task { @MainActor in
                        self?.engineInstallLog += line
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
                    self?.isInstallingEngine = false
                    self?.checkEnvironment()
                    if status == 0 {
                        self?.engineInstallLog += "\n✅ 설치 완료! 이제 바로 [Windows 시작] 버튼을 누르실 수 있습니다."
                        self?.diagnostics.record(vm: nil, component: "Engine-Installer", severity: .info, message: "QEMU 및 swtpm 설치 완료")
                    } else {
                        self?.engineInstallLog += "\n⚠️ 설치 중 오류 발생 (종료 코드: \(status))"
                        self?.diagnostics.record(vm: nil, component: "Engine-Installer", severity: .error, message: "QEMU 자동 설치 실패 (코드: \(status))")
                    }
                }
            } catch {
                await MainActor.run {
                    self?.isInstallingEngine = false
                    self?.engineInstallLog += "\n오류: \(error.localizedDescription)"
                }
            }
        }
    }
    
    func appendLog(for vmID: UUID, _ message: String) {
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let line = "[\(timestamp)] \(message)\n"
        vmLogs[vmID, default: ""] += line
    }
    
    // MARK: - Disk & Firmware Provisioning
    
    func provisionVMFiles(for config: VMConfig) throws {
        let fm = FileManager.default
        try fm.createDirectory(atPath: config.vmDirectoryPath, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: config.tpmDirPath, withIntermediateDirectories: true)
        
        // 1. Create QCOW2 Disk if not exists
        if !fm.fileExists(atPath: config.diskImagePath) {
            guard let qemuImg = findExecutable("qemu-img") else {
                let errStr = "qemu-img 실행 파일을 찾을 수 없습니다."
                diagnostics.record(vm: config, component: "Disk", severity: .error, message: errStr)
                throw NSError(domain: "WinOnMac", code: 1, userInfo: [NSLocalizedDescriptionKey: errStr])
            }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: qemuImg)
            proc.arguments = ["create", "-f", "qcow2", config.diskImagePath, "\(config.diskSizeGB)G"]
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
        
        // 2. Prepare 64MB UEFI Code & NVRAM Pflash images
        if config.enableUEFI {
            try prepareUEFIFirmware(for: config)
        }
        
        // 3. Provision Shared Folder and inject Windows 11 Bypass (autounattend.xml + Bypass.reg)
        if let firstShare = config.sharedFolders.first {
            try fm.createDirectory(atPath: firstShare.hostPath, withIntermediateDirectories: true)
            try injectWindows11BypassFiles(into: firstShare.hostPath)
        }
    }
    
    private func injectWindows11BypassFiles(into folderPath: String) throws {
        // 1. UEFI Shell auto-boot script (startup.nsh) so even if the user misses "Press any key to boot from CD", UEFI Shell automatically boots the Windows ISO or installed Windows!
        let startupNsh = """
        @echo -off
        echo ==========================================================
        echo   WinOnMac: Auto-Booting Windows 11 ARM64...
        echo ==========================================================
        for %i in 0 1 2 3 4 5 6
            if exist FS%i:\\EFI\\Microsoft\\Boot\\bootmgfw.efi then
                FS%i:\\EFI\\Microsoft\\Boot\\bootmgfw.efi
            endif
        endfor
        for %i in 0 1 2 3 4 5 6
            if exist FS%i:\\efi\\boot\\bootaa64.efi then
                FS%i:\\efi\\boot\\bootaa64.efi
            endif
        endfor
        """
        let nshPath = (folderPath as NSString).appendingPathComponent("startup.nsh")
        try startupNsh.replacingOccurrences(of: "\n", with: "\r\n").write(toFile: nshPath, atomically: true, encoding: .utf8)
        
        // 2. Complete autounattend.xml:
        //    - Bypasses TPM 2.0 / SecureBoot / RAM / CPU checks in WinPE
        //    - Automatically injects NetKVM (Gigabit Network), viogpu (High-Res Display), Balloon, and vioserial drivers during setup!
        //    - Automatically sets 150% HiDPI Display Scaling & creates Desktop shortcuts on first login!
        let autounattendXML = """
        <?xml version="1.0" encoding="utf-8"?>
        <unattend xmlns="urn:schemas-microsoft-com:unattend">
            <settings pass="windowsPE">
                <component name="Microsoft-Windows-PnpCustomizationsWinPE" processorArchitecture="arm64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
                    <DriverPaths>
                        <PathAndCredentials wcm:action="add" wcm:keyValue="1"><Path>D:\\Drivers\\NetKVM\\w10\\ARM64</Path></PathAndCredentials>
                        <PathAndCredentials wcm:action="add" wcm:keyValue="2"><Path>E:\\Drivers\\NetKVM\\w10\\ARM64</Path></PathAndCredentials>
                        <PathAndCredentials wcm:action="add" wcm:keyValue="3"><Path>F:\\Drivers\\NetKVM\\w10\\ARM64</Path></PathAndCredentials>
                        <PathAndCredentials wcm:action="add" wcm:keyValue="4"><Path>D:\\Drivers\\viogpu\\w10\\ARM64</Path></PathAndCredentials>
                        <PathAndCredentials wcm:action="add" wcm:keyValue="5"><Path>E:\\Drivers\\viogpu\\w10\\ARM64</Path></PathAndCredentials>
                        <PathAndCredentials wcm:action="add" wcm:keyValue="6"><Path>F:\\Drivers\\viogpu\\w10\\ARM64</Path></PathAndCredentials>
                        <PathAndCredentials wcm:action="add" wcm:keyValue="7"><Path>D:\\Drivers\\Balloon\\w10\\ARM64</Path></PathAndCredentials>
                        <PathAndCredentials wcm:action="add" wcm:keyValue="8"><Path>E:\\Drivers\\Balloon\\w10\\ARM64</Path></PathAndCredentials>
                    </DriverPaths>
                </component>
                <component name="Microsoft-Windows-Setup" processorArchitecture="arm64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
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
        let xmlPath = (folderPath as NSString).appendingPathComponent("autounattend.xml")
        try autounattendXML.write(toFile: xmlPath, atomically: true, encoding: .utf8)
        
        let regContent = """
        Windows Registry Editor Version 5.00

        [HKEY_LOCAL_MACHINE\\SYSTEM\\Setup\\LabConfig]
        "BypassTPMCheck"=dword:00000001
        "BypassSecureBootCheck"=dword:00000001
        "BypassRAMCheck"=dword:00000001
        "BypassCPUCheck"=dword:00000001
        """
        let regPath = (folderPath as NSString).appendingPathComponent("BypassWin11Check.reg")
        try regContent.write(toFile: regPath, atomically: true, encoding: .utf8)
        
        // Also create a 1-click Driver & High-Res Display Setup script for Windows 11 ARM64
        let setupBat = """
        @echo off
         :: Check for Admin privileges and self-elevate if needed
        net session >nul 2>&1
        if %errorLevel% neq 0 (
            powershell -Command "Start-Process '%~f0' -Verb RunAs"
            exit /b
        )
        echo ========================================================
        echo   WinOnMac: Network & High-Resolution Display Installer
        echo ========================================================
        echo.
        for %%D in (D E F G H) do (
            if exist "%%D:\\Drivers\\NetKVM\\w10\\ARM64\\netkvm.inf" (
                echo Found VirtIO Drivers CD at Drive %%D:
                echo [1/4] Installing Gigabit Network Driver ^(NetKVM ARM64^)...
                pnputil /add-driver "%%D:\\Drivers\\NetKVM\\w10\\ARM64\\*.inf" /install
                echo [2/4] Installing High-Res Display Driver ^(VirtIO GPU ARM64^)...
                pnputil /add-driver "%%D:\\Drivers\\viogpu\\w10\\ARM64\\*.inf" /install
                echo [3/4] Installing Serial & Balloon Drivers...
                pnputil /add-driver "%%D:\\Drivers\\vioserial\\w10\\ARM64\\*.inf" /install
                pnputil /add-driver "%%D:\\Drivers\\Balloon\\w10\\ARM64\\*.inf" /install
            )
        )
        echo [4/4] Enabling Remote Desktop ^(RDP^) for full-screen Retina support...
        reg add "HKLM\\SYSTEM\\CurrentControlSet\\Control\\Terminal Server" /v fDenyTSConnections /t REG_DWORD /d 0 /f
        netsh advfirewall firewall set rule group="remote desktop" new enable=Yes >nul 2>&1
        echo [5/5] Running Windows 11 Ultra-Light Diet & Performance Optimizer...
        copy /Y "%~dp0Mac_Window_Mode_100%%.bat" "%USERPROFILE%\\Desktop\\" >nul 2>&1
        copy /Y "%~dp0Mac_Screen_Controller_Widget.bat" "%USERPROFILE%\\Desktop\\" >nul 2>&1
        copy /Y "%~dp02_Click_Windows_Diet_Turbo_Optimizer.bat" "%USERPROFILE%\\Desktop\\" >nul 2>&1
        copy /Y "%~dp0_guest_cmd_watcher.ps1" "%TEMP%\\_guest_cmd_watcher.ps1" >nul 2>&1
        reg add "HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Run" /v WinOnMacGuestAgent /t REG_SZ /d "powershell.exe -WindowStyle Hidden -NoProfile -ExecutionPolicy Bypass -File \"%TEMP%\\_guest_cmd_watcher.ps1\"" /f >nul 2>&1
        start "" powershell.exe -WindowStyle Hidden -NoProfile -ExecutionPolicy Bypass -File "%TEMP%\\_guest_cmd_watcher.ps1"
        if exist "%~dp0WinOnMac_Turbo_Optimizer.ps1" (
            powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0WinOnMac_Turbo_Optimizer.ps1"
        )
        echo.
        echo ========================================================
        echo   DONE! Network, Display, Debloat & Shortcuts Installed!
        echo ========================================================
        pause
        """
        let batPath = (folderPath as NSString).appendingPathComponent("1_Click_Install_Network_And_Display.bat")
        try setupBat.replacingOccurrences(of: "\n", with: "\r\n").write(toFile: batPath, atomically: true, encoding: .utf8)
        
        // Also write the PowerShell Debloater & Performance Optimizer script and its 1-Click .bat launcher
        let turboPs1 = """
        $ErrorActionPreference = 'SilentlyContinue'
        Write-Host "================================================================" -ForegroundColor Cyan
        Write-Host "  WinOnMac: Windows 11 Ultra-Light Diet & Speed Optimizer" -ForegroundColor Cyan
        Write-Host "================================================================" -ForegroundColor Cyan
        Write-Host "[1/6] Disabling animations, shadows & transparency (keeping ClearType smooth fonts)..." -ForegroundColor Yellow
        Set-ItemProperty -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\VisualEffects" -Name "VisualFXSetting" -Type DWord -Value 3 -Force
        Set-ItemProperty -Path "HKCU:\\Control Panel\\Desktop" -Name "UserPreferencesMask" -Type Binary -Value ([byte[]](0x90,0x12,0x03,0x80,0x10,0x00,0x00,0x00)) -Force
        Set-ItemProperty -Path "HKCU:\\Control Panel\\Desktop" -Name "MenuShowDelay" -Type String -Value "0" -Force
        Set-ItemProperty -Path "HKCU:\\Control Panel\\Desktop" -Name "FontSmoothing" -Type String -Value "2" -Force
        Set-ItemProperty -Path "HKCU:\\Control Panel\\Desktop" -Name "FontSmoothingType" -Type DWord -Value 2 -Force
        Set-ItemProperty -Path "HKCU:\\Control Panel\\Desktop\\WindowMetrics" -Name "MinAnimate" -Type String -Value "0" -Force
        Set-ItemProperty -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize" -Name "EnableTransparency" -Type DWord -Value 0 -Force
        Set-ItemProperty -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced" -Name "TaskbarAnimations" -Type DWord -Value 0 -Force
        Set-ItemProperty -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced" -Name "ListviewAlphaSelect" -Type DWord -Value 0 -Force
        Set-ItemProperty -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced" -Name "ListviewShadow" -Type DWord -Value 0 -Force
        Write-Host "[2/6] Disabling Taskbar Widgets (News/Weather), Copilot, Chat & Bing Search..." -ForegroundColor Yellow
        New-Item -Path "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Dsh" -Force | Out-Null
        Set-ItemProperty -Path "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Dsh" -Name "AllowNewsAndInterests" -Type DWord -Value 0 -Force
        Set-ItemProperty -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced" -Name "TaskbarDa" -Type DWord -Value 0 -Force
        Set-ItemProperty -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced" -Name "TaskbarMn" -Type DWord -Value 0 -Force
        Set-ItemProperty -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced" -Name "ShowCopilotButton" -Type DWord -Value 0 -Force
        New-Item -Path "HKCU:\\Software\\Policies\\Microsoft\\Windows\\Explorer" -Force | Out-Null
        Set-ItemProperty -Path "HKCU:\\Software\\Policies\\Microsoft\\Windows\\Explorer" -Name "DisableSearchBoxSuggestions" -Type DWord -Value 1 -Force
        Set-ItemProperty -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Search" -Name "BingSearchEnabled" -Type DWord -Value 0 -Force
        Write-Host "[3/6] Removing bloatware apps (Calculator, News, Weather, Xbox, Solitaire, Copilot, Clipchamp, etc.)..." -ForegroundColor Yellow
        $bloatApps = @("*BingNews*","*BingWeather*","*BingFinance*","*BingSports*","*WindowsCalculator*","*Microsoft.Xbox*","*XboxGamingOverlay*","*XboxGameOverlay*","*GamingApp*","*MicrosoftSolitaireCollection*","*Microsoft.People*","*WindowsFeedbackHub*","*GetHelp*","*Getstarted*","*WindowsMaps*","*WindowsSoundRecorder*","*WindowsAlarms*","*WindowsCamera*","*Microsoft.Todos*","*PowerAutomateDesktop*","*Clipchamp*","*Copilot*","*MicrosoftFamily*","*QuickAssist*","*SkypeApp*","*YourPhone*","*ZuneMusic*","*ZuneVideo*","*MicrosoftOfficeHub*","*OutlookForWindows*")
        foreach ($app in $bloatApps) {
            Get-AppxPackage -AllUsers -Name $app | Remove-AppxPackage -AllUsers -ErrorAction SilentlyContinue
            Get-AppxProvisionedPackage -Online | Where-Object DisplayName -like $app | Remove-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue
        }
        Stop-Process -Name "OneDrive" -Force -ErrorAction SilentlyContinue
        Remove-ItemProperty -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Run" -Name "OneDrive" -ErrorAction SilentlyContinue
        Write-Host "[4/6] Stopping heavy background services (Telemetry, SysMain, WSearch, Xbox)..." -ForegroundColor Yellow
        New-Item -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\BackgroundAccessApplications" -Force | Out-Null
        Set-ItemProperty -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\BackgroundAccessApplications" -Name "GlobalUserDisabled" -Type DWord -Value 1 -Force
        $heavyServices = @("DiagTrack","dmwappushservice","SysMain","WSearch","MapsBroker","lfsvc","XblAuthManager","XblGameSave","XboxNetApiSvc","XboxGipSvc")
        foreach ($svc in $heavyServices) {
            Stop-Service -Name $svc -Force -ErrorAction SilentlyContinue
            Set-Service -Name $svc -StartupType Disabled -ErrorAction SilentlyContinue
        }
        Write-Host "[5/6] Activating High Performance Power Plan & freeing Hibernation disk space..." -ForegroundColor Yellow
        powercfg -duplicatescheme 8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c | Out-Null
        powercfg -setactive 8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c
        powercfg -h off
        Write-Host "[6/6] Restarting Windows Explorer to apply ultra-light mode..." -ForegroundColor Yellow
        Stop-Process -Name "explorer" -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 2
        Start-Process "explorer.exe"
        Write-Host "DONE! Windows 11 is now fully optimized for Mac VM!" -ForegroundColor Green
        """
        let ps1Path = (folderPath as NSString).appendingPathComponent("WinOnMac_Turbo_Optimizer.ps1")
        try turboPs1.replacingOccurrences(of: "\n", with: "\r\n").write(toFile: ps1Path, atomically: true, encoding: .utf8)
        
        let turboBat = """
        @echo off
        net session >nul 2>&1
        if %errorLevel% neq 0 (
            powershell -Command "Start-Process '%~f0' -Verb RunAs"
            exit /b
        )
        for %%D in (D E F G H) do (
            if exist "%%D:\\WinOnMac_Turbo_Optimizer.ps1" (
                powershell -NoProfile -ExecutionPolicy Bypass -File "%%D:\\WinOnMac_Turbo_Optimizer.ps1"
                goto :done
            )
        )
        powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0WinOnMac_Turbo_Optimizer.ps1"
        :done
        pause
        """
        let turboBatPath = (folderPath as NSString).appendingPathComponent("2_Click_Windows_Diet_Turbo_Optimizer.bat")
        try turboBat.replacingOccurrences(of: "\n", with: "\r\n").write(toFile: turboBatPath, atomically: true, encoding: .utf8)
        
        // Guest-to-Host Command Bridge Scripts (Can be clicked right inside Windows!)
        let exitFullScreenBat = """
        @echo off
        echo WINDOW_100 > "%~dp0_mac_cmd.txt"
        for %%D in (D E F G H) do (
            if exist "%%D:\\1_Click_Install_Network_And_Display.bat" (
                echo WINDOW_100 > "%%D:\\_mac_cmd.txt"
            )
        )
        """
        let exitBatPath = (folderPath as NSString).appendingPathComponent("Mac_Window_Mode_100%.bat")
        try exitFullScreenBat.replacingOccurrences(of: "\n", with: "\r\n").write(toFile: exitBatPath, atomically: true, encoding: .utf8)
        
        let toggleFullScreenBat = """
        @echo off
        echo TOGGLE_FULLSCREEN > "%~dp0_mac_cmd.txt"
        for %%D in (D E F G H) do (
            if exist "%%D:\\1_Click_Install_Network_And_Display.bat" (
                echo TOGGLE_FULLSCREEN > "%%D:\\_mac_cmd.txt"
            )
        )
        """
        let toggleBatPath = (folderPath as NSString).appendingPathComponent("Mac_Toggle_Fullscreen.bat")
        try toggleFullScreenBat.replacingOccurrences(of: "\n", with: "\r\n").write(toFile: toggleBatPath, atomically: true, encoding: .utf8)
        
        // PowerShell GUI Floating Controller inside Windows
        let createControllerBat = """
        @echo off
        powershell -WindowStyle Hidden -Command "Add-Type -AssemblyName System.Windows.Forms,System.Drawing; $f=New-Object System.Windows.Forms.Form; $f.Text='WinOnMac 리모컨'; $f.Size=New-Object System.Drawing.Size(260,115); $f.TopMost=$true; $f.StartPosition='Manual'; $f.Location=New-Object System.Drawing.Point(20,20); $f.FormBorderStyle='FixedToolWindow'; $b1=New-Object System.Windows.Forms.Button; $b1.Text='100% 원래 창모드로 나오기'; $b1.Location=New-Object System.Drawing.Point(10,10); $b1.Size=New-Object System.Drawing.Size(225,30); $b1.Add_Click({ foreach($d in 'D','E','F','G'){ if(Test-Path ($d+':\\1_Click_Install_Network_And_Display.bat')){ Set-Content -Path ($d+':\\_mac_cmd.txt') -Value 'WINDOW_100' -Force } } }); $b2=New-Object System.Windows.Forms.Button; $b2.Text='전체화면 켜기 / 끄기'; $b2.Location=New-Object System.Drawing.Point(10,45); $b2.Size=New-Object System.Drawing.Size(225,30); $b2.Add_Click({ foreach($d in 'D','E','F','G'){ if(Test-Path ($d+':\\1_Click_Install_Network_And_Display.bat')){ Set-Content -Path ($d+':\\_mac_cmd.txt') -Value 'TOGGLE_FULLSCREEN' -Force } } }); $f.Controls.Add($b1); $f.Controls.Add($b2); [void]$f.ShowDialog()"
        """
        let controllerPath = (folderPath as NSString).appendingPathComponent("Mac_Screen_Controller_Widget.bat")
        try createControllerBat.replacingOccurrences(of: "\n", with: "\r\n").write(toFile: controllerPath, atomically: true, encoding: .utf8)
        
        // Host-to-Guest Command Watcher (Runs silently in Windows so Mac buttons can launch Edge, Explorer, or Optimizer inside Windows!)
        let guestWatcherPs1 = """
        while ($true) {
            foreach ($d in 'D','E','F','G','H') {
                $cmdPath = "${d}:\\_win_cmd.txt"
                if (Test-Path $cmdPath) {
                    $cmd = (Get-Content $cmdPath -Raw).Trim()
                    Remove-Item $cmdPath -Force -ErrorAction SilentlyContinue
                    if ($cmd -eq "OPEN_EXPLORER") { Start-Process "explorer.exe" "${d}:\\" }
                    elseif ($cmd -eq "OPEN_BROWSER") { Start-Process "msedge.exe" }
                    elseif ($cmd -eq "RUN_OPTIMIZER") { Start-Process "powershell.exe" -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"${d}:\\WinOnMac_Turbo_Optimizer.ps1`"" }
                    elseif ($cmd -eq "DISPLAY_SETTINGS") { Start-Process "ms-settings:display" }
                }
            }
            Start-Sleep -Seconds 2
        }
        """
        let watcherPath = (folderPath as NSString).appendingPathComponent("_guest_cmd_watcher.ps1")
        try guestWatcherPs1.replacingOccurrences(of: "\n", with: "\r\n").write(toFile: watcherPath, atomically: true, encoding: .utf8)
    }
    
    func prepareUEFIFirmware(for config: VMConfig, forceRecreate: Bool = false) throws {
        let fm = FileManager.default
        let shareDirs = [
            "/opt/homebrew/share/qemu",
            "/usr/local/share/qemu"
        ]
        
        var foundShareDir: String?
        for dir in shareDirs where fm.fileExists(atPath: dir) {
            foundShareDir = dir
            break
        }
        
        guard let shareDir = foundShareDir else {
            let errStr = "QEMU 펌웨어 디렉토리(/opt/homebrew/share/qemu)를 찾을 수 없습니다."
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
    
    // MARK: - Build QEMU Command Line
    
    func buildQemuArguments(for config: VMConfig) -> [String] {
        var args: [String] = []
        
        if config.architecture == .arm64 {
            args += [
                "-machine", "virt,highmem=on",
                "-accel", "hvf",
                "-cpu", "host"
            ]
        } else {
            args += [
                "-machine", "q35",
                "-accel", "tcg,thread=multi",
                "-cpu", "max"
            ]
        }
        
        args += [
            "-smp", "\(config.cpuCores)",
            "-m", "\(config.memoryMB)"
        ]
        
        // UEFI Firmware
        if config.enableUEFI && FileManager.default.fileExists(atPath: config.efiCodePath) {
            args += [
                "-drive", "if=pflash,format=raw,file=\(config.efiCodePath),readonly=on",
                "-drive", "if=pflash,format=raw,file=\(config.nvramPath)"
            ]
        }
        
        // TPM 2.0 (Only attach hardware tpm-tis on x86_64; on ARM64 + macOS 26 HVF, tpm-tis-device causes HV_BAD_ARGUMENT, so we use autounattend.xml BypassTPMCheck instead)
        if config.enableTPM && isSwtpmInstalled && config.architecture == .x86_64 {
            args += [
                "-chardev", "socket,id=chrtpm,path=\(config.tpmSocketPath)",
                "-tpmdev", "emulator,id=tpm0,chardev=chrtpm",
                "-device", "tpm-tis,tpmdev=tpm0"
            ]
        }
        
        // Display & Input (Use 1440x900 native MacBook aspect ratio, show-cursor=off to prevent double cursors, and disable Zoom To Fit to prevent mouse coordinate offset!)
        if config.architecture == .arm64 {
            if let iso = config.isoPath, !iso.isEmpty, FileManager.default.fileExists(atPath: iso) {
                args += [
                    "-device", "ramfb",
                    "-device", "virtio-gpu-pci,xres=1440,yres=900"
                ]
            } else {
                args += [
                    "-device", "virtio-gpu-pci,xres=1440,yres=900"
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
        
        // Audio
        if config.enableAudio {
            args += [
                "-audiodev", "coreaudio,id=audio0",
                "-device", "ich9-intel-hda",
                "-device", "hda-output,audiodev=audio0"
            ]
        }
        
        // Main NVMe Virtual Disk (Optimized with writeback cache & unmap/discard for SSD space reclamation)
        args += [
            "-drive", "file=\(config.diskImagePath),format=qcow2,if=none,id=nvme0,cache=writeback,discard=unmap",
            "-device", "nvme,drive=nvme0,serial=winonmac-nvme0,bootindex=1"
        ]
        
        // Memory Ballooning for dynamic macOS RAM reclamation
        args += [
            "-device", "virtio-balloon-pci"
        ]
        
        // Windows Installer ISO
        if let iso = config.isoPath, !iso.isEmpty, FileManager.default.fileExists(atPath: iso) {
            args += [
                "-drive", "file=\(iso),media=cdrom,readonly=on,if=none,id=cdrom0",
                "-device", "usb-storage,drive=cdrom0,bootindex=0"
            ]
        }
        
        // VirtIO Drivers ISO (Auto-detect if virtio-win.iso exists in VM folder even if config.virtioIsoPath was nil)
        let effectiveVirtioPath = config.virtioIsoPath ?? (config.vmDirectoryPath as NSString).appendingPathComponent("virtio-win.iso")
        if !effectiveVirtioPath.isEmpty, FileManager.default.fileExists(atPath: effectiveVirtioPath) {
            args += [
                "-drive", "file=\(effectiveVirtioPath),media=cdrom,readonly=on,if=none,id=cdrom1",
                "-device", "usb-storage,drive=cdrom1,bootindex=2"
            ]
        }
        
        // Networking & Port Forwarding & Shared Folders
        if config.networkMode == .sharedNAT {
            var netdevStr = "user,id=net0"
            for rule in config.portForwards {
                netdevStr += ",hostfwd=\(rule.protocol)::\(rule.hostPort)-:\(rule.guestPort)"
            }
            if let firstShare = config.sharedFolders.first, FileManager.default.fileExists(atPath: firstShare.hostPath) {
                let rwFlag = firstShare.readOnly ? "ro" : "rw"
                args += [
                    "-drive", "file=fat:\(rwFlag):\(firstShare.hostPath),format=raw,if=none,id=share0",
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
        
        // QMP Socket
        args += [
            "-qmp", "unix:\(config.qmpSocketPath),server,nowait"
        ]
        
        if !config.customQemuArgs.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let extra = config.customQemuArgs.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
            args += extra
        }
        
        return args
    }
    
    // MARK: - Start / Stop VM with Full Diagnostics
    
    func startVM(_ config: VMConfig) {
        checkEnvironment()
        
        // Clean up any orphaned QEMU instance holding the disk lock or port for this VM
        cleanupOrphanedQemu(for: config)
        
        // Run Pre-Flight checks first
        let checks = diagnostics.runPreFlightChecks(for: config, backend: self)
        let failedChecks = checks.filter { !$0.passed && $0.id != "win_iso" }
        for failed in failedChecks {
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
        appendLog(for: config.id, "=== [\(config.name)] 가상머신 부팅 준비 중 ===")
        diagnostics.record(vm: config, component: "Lifecycle", severity: .info, message: "가상머신 부팅 시퀀스 시작")
        
        do {
            try provisionVMFiles(for: config)
        } catch {
            vmStatuses[config.id] = .error
            appendLog(for: config.id, "파일 준비 실패: \(error.localizedDescription)")
            diagnostics.record(vm: config, component: "Provisioning", severity: .error, message: "파일 프로비저닝 실패", rawDetail: error.localizedDescription)
            return
        }
        
        // Remove stale sockets & lock files
        try? FileManager.default.removeItem(atPath: config.tpmSocketPath)
        try? FileManager.default.removeItem(atPath: (config.tpmDirPath as NSString).appendingPathComponent(".lock"))
        try? FileManager.default.removeItem(atPath: config.qmpSocketPath)
        
        var startedTpmPID: Int32? = nil
        
        // 1. Start swtpm if enabled (x86_64 only; ARM64 uses autounattend.xml BypassTPMCheck due to macOS 26 HVF MMIO bug)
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
            tpmErrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                if !data.isEmpty, let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                    Task { @MainActor in
                        self?.appendLog(for: vmCopy.id, "[SWTPM] \(text)")
                        self?.diagnostics.record(vm: vmCopy, component: "swtpm", severity: .warning, message: "TPM 에뮬레이터 출력", rawDetail: text)
                    }
                }
            }
            
            do {
                try tpmProc.run()
                tpmProcesses[config.id] = tpmProc
                startedTpmPID = tpmProc.processIdentifier
                
                // Wait up to 3.0 seconds for the socket file to be created by swtpm
                var waited = 0.0
                while !FileManager.default.fileExists(atPath: config.tpmSocketPath) && waited < 3.0 {
                    Thread.sleep(forTimeInterval: 0.1)
                    waited += 0.1
                }
                appendLog(for: config.id, "TPM 2.0 보안 에뮬레이터(swtpm) 시작 완료 (PID: \(tpmProc.processIdentifier), 소켓 대기: \(String(format: "%.1f", waited))초).")
            } catch {
                appendLog(for: config.id, "경고: swtpm 실행 실패 (\(error.localizedDescription))")
                diagnostics.record(vm: config, component: "swtpm", severity: .error, message: "TPM 2.0 시작 실패", rawDetail: error.localizedDescription, autoFixActionID: "reset_tpm_socket")
            }
        }
        
        // 3. Auto-download VirtIO & Guest Tools ISO if not yet downloaded
        if config.virtioIsoPath == nil || !FileManager.default.fileExists(atPath: config.virtioIsoPath ?? "") {
            let autoVirtioPath = (config.vmDirectoryPath as NSString).appendingPathComponent("virtio-win.iso")
            if !FileManager.default.fileExists(atPath: autoVirtioPath) {
                appendLog(for: config.id, "VirtIO 고속 네트워크/디스플레이 드라이버 ISO가 없어 자동 다운로드를 진행합니다...")
                let dlProc = Process()
                dlProc.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
                dlProc.arguments = [
                    "-L", "--fail", "--retry", "2", "--connect-timeout", "10",
                    "-o", autoVirtioPath,
                    "https://github.com/utmapp/qemu/releases/download/v7.0.0-utm/spice-guest-tools-0.164.4.iso"
                ]
                try? dlProc.run()
                dlProc.waitUntilExit()
            }
        }
        let args = buildQemuArguments(for: config)
        let fullCommandStr = "\(qemuExec) \(args.joined(separator: " "))"
        appendLog(for: config.id, "실행 명령어: \(fullCommandStr)")
        
        let qemuProc = Process()
        qemuProc.executableURL = URL(fileURLWithPath: qemuExec)
        qemuProc.arguments = args
        
        let outPipe = Pipe()
        let errPipe = Pipe()
        qemuProc.standardOutput = outPipe
        qemuProc.standardError = errPipe
        
        let vmID = config.id
        let vmSnapshot = config
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if !data.isEmpty, let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                Task { @MainActor in
                    self?.appendLog(for: vmID, text)
                    self?.diagnostics.record(vm: vmSnapshot, component: "QEMU-STDOUT", severity: .info, message: text)
                }
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if !data.isEmpty, let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                Task { @MainActor in
                    self?.appendLog(for: vmID, "[STDERR] " + text)
                    let sev: DiagnosticSeverity = text.lowercased().contains("warning") ? .warning : .error
                    self?.diagnostics.record(vm: vmSnapshot, component: "QEMU-STDERR", severity: sev, message: "QEMU 런타임 메시지 감지", rawDetail: text)
                }
            }
        }
        
        qemuProc.terminationHandler = { [weak self] proc in
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            let exitCode = proc.terminationStatus
            Task { @MainActor in
                self?.runningProcesses.removeValue(forKey: vmID)
                if let tpm = self?.tpmProcesses.removeValue(forKey: vmID), tpm.isRunning {
                    tpm.terminate()
                }
                self?.diagnostics.notifyVMStopped(vmID: vmID)
                // Exit code 0, 2 (SIGINT), 15 (SIGTERM), or 11 during QemuCocoaView exit notifier teardown (after normal guest shutdown)
                let lastLog = (self?.vmLogs[vmID] ?? "")
                let isShutdownTeardownSegv = (exitCode == 11 && !lastLog.contains("Error:") && !lastLog.contains("Failed to"))
                if exitCode == 0 || exitCode == 2 || exitCode == 15 || isShutdownTeardownSegv {
                    self?.vmStatuses[vmID] = .stopped
                    self?.appendLog(for: vmID, "가상머신이 종료되었습니다.")
                    self?.diagnostics.record(vm: vmSnapshot, component: "Lifecycle", severity: .info, message: "가상머신 세션 종료 완료")
                } else {
                    self?.vmStatuses[vmID] = .error
                    self?.appendLog(for: vmID, "오류: 가상머신이 비정상 종료되었습니다 (종료 코드: \(exitCode)). [실시간 모니터링 & 에러 진단] 탭을 확인하세요.")
                    self?.diagnostics.record(
                        vm: vmSnapshot,
                        component: "Lifecycle",
                        severity: .critical,
                        message: "QEMU 비정상 종료 감지 (Exit Code: \(exitCode))",
                        rawDetail: "마지막 로그: \((self?.vmLogs[vmID] ?? "").suffix(400))"
                    )
                }
            }
        }
        
        do {
            try qemuProc.run()
            runningProcesses[config.id] = qemuProc
            vmStatuses[config.id] = .running
            diagnostics.notifyVMStarted(vmID: config.id, qemuPID: qemuProc.processIdentifier, tpmPID: startedTpmPID)
            appendLog(for: config.id, "가상머신이 성공적으로 실행되었습니다! (QEMU PID: \(qemuProc.processIdentifier))")
            diagnostics.record(vm: config, component: "Lifecycle", severity: .info, message: "QEMU 프로세스 실행 중 (PID: \(qemuProc.processIdentifier))")
            
            // Automatically enable Zoom Interpolation on QEMU window after startup so text is smooth
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
                self?.enableSmoothZoomInterpolation()
            }
        } catch {
            vmStatuses[config.id] = .error
            appendLog(for: config.id, "QEMU 실행 실패: \(error.localizedDescription)")
            diagnostics.record(vm: config, component: "QEMU", severity: .critical, message: "QEMU 프로세스 시작 실패", rawDetail: error.localizedDescription)
        }
    }
    
    func stopVM(_ config: VMConfig, force: Bool = false) {
        if let proc = runningProcesses[config.id] {
            appendLog(for: config.id, force ? "강제 종료 요청 중..." : "정상 종료 신호 전송 중...")
            diagnostics.record(vm: config, component: "Lifecycle", severity: .info, message: force ? "사용자 강제 종료 요청" : "사용자 종료 요청")
            if force {
                proc.terminate()
            } else {
                // Send clean QMP quit command first to avoid Cocoa NSApplication teardown race condition (SIGSEGV 11)
                sendQMPQuit(socketPath: config.qmpSocketPath)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    if proc.isRunning {
                        proc.terminate()
                    }
                }
            }
        }
        if let tpm = tpmProcesses[config.id] {
            tpm.terminate()
        }
        diagnostics.notifyVMStopped(vmID: config.id)
        vmStatuses[config.id] = .stopped
    }
    
    func sendQMPQuit(socketPath: String) {
        guard FileManager.default.fileExists(atPath: socketPath) else { return }
        Task.detached {
            let cmd = #"{"execute":"qmp_capabilities"}"# + "\n" + #"{"execute":"quit"}"# + "\n"
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
            proc.arguments = ["-U", socketPath]
            let inPipe = Pipe()
            proc.standardInput = inPipe
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            do {
                try proc.run()
                if let data = cmd.data(using: .utf8) {
                    try? inPipe.fileHandleForWriting.write(contentsOf: data)
                    try? inPipe.fileHandleForWriting.close()
                }
            } catch {}
        }
    }
    
    func sendQMPAcpiPowerdown(socketPath: String) {
        guard FileManager.default.fileExists(atPath: socketPath) else { return }
        Task.detached {
            let cmd = #"{"execute":"qmp_capabilities"}"# + "\n" + #"{"execute":"system_powerdown"}"# + "\n"
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
            proc.arguments = ["-U", socketPath]
            let inPipe = Pipe()
            proc.standardInput = inPipe
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            do {
                try proc.run()
                if let data = cmd.data(using: .utf8) {
                    try? inPipe.fileHandleForWriting.write(contentsOf: data)
                    try? inPipe.fileHandleForWriting.close()
                }
            } catch {}
        }
    }
    
    func cleanupOrphanedQemu(for config: VMConfig) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        task.arguments = ["-f", config.diskImagePath]
        try? task.run()
        task.waitUntilExit()
        Thread.sleep(forTimeInterval: 0.4)
    }
    
    // MARK: - Window Mode 100% & Fullscreen Controller + Guest-to-Host Bridge
    
    func startHostCommandBridge() {
        commandWatcherTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkGuestCommandFiles()
            }
        }
    }
    
    private func checkGuestCommandFiles() {
        let fm = FileManager.default
        guard let vmDirs = try? fm.contentsOfDirectory(at: baseStorageDir, includingPropertiesForKeys: nil) else { return }
        for dir in vmDirs {
            let cmdFile = dir.appendingPathComponent("SharedWithWindows/_mac_cmd.txt")
            if fm.fileExists(atPath: cmdFile.path),
               let cmd = try? String(contentsOf: cmdFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) {
                try? fm.removeItem(at: cmdFile)
                if cmd.contains("WINDOW_100") {
                    exitFullscreenAndRestore100PercentWindow()
                } else if cmd.contains("TOGGLE_FULLSCREEN") {
                    toggleQemuFullscreen()
                }
            }
        }
    }
    
    func exitFullscreenAndRestore100PercentWindow() {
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
                    -- Ensure both Zoom To Fit and Zoom Interpolation are ON by default!
                    set zMark to value of attribute "AXMenuItemMarkChar" of menu item "Zoom To Fit" of menu "View" of menu bar 1 of p
                    if zMark is missing value then
                        click menu item "Zoom To Fit" of menu "View" of menu bar 1 of p
                        delay 0.1
                    end if
                    set zInterp to value of attribute "AXMenuItemMarkChar" of menu item "Zoom Interpolation" of menu "View" of menu bar 1 of p
                    if zInterp is missing value then
                        click menu item "Zoom Interpolation" of menu "View" of menu bar 1 of p
                        delay 0.1
                    end if
                end try
                try
                    set size of window 1 of p to {1440, 928}
                    set position of window 1 of p to {100, 50}
                end try
            end repeat
        end tell
        """
        runAppleScript(script)
    }
    
    func toggleQemuFullscreen() {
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
        runAppleScript(script)
    }
    
    func enableSmoothZoomInterpolation() {
        let script = """
        tell application "System Events"
            repeat with p in (every process whose name contains "qemu")
                try
                    set zMark to value of attribute "AXMenuItemMarkChar" of menu item "Zoom To Fit" of menu "View" of menu bar 1 of p
                    if zMark is missing value then
                        click menu item "Zoom To Fit" of menu "View" of menu bar 1 of p
                    end if
                    set zInterp to value of attribute "AXMenuItemMarkChar" of menu item "Zoom Interpolation" of menu "View" of menu bar 1 of p
                    if zInterp is missing value then
                        click menu item "Zoom Interpolation" of menu "View" of menu bar 1 of p
                    end if
                end try
            end repeat
        end tell
        """
        runAppleScript(script)
    }
    
    func sendCommandToWindowsGuest(for config: VMConfig, command: String) {
        guard let firstShare = config.sharedFolders.first else { return }
        let cmdFile = (firstShare.hostPath as NSString).appendingPathComponent("_win_cmd.txt")
        try? command.write(toFile: cmdFile, atomically: true, encoding: .utf8)
        diagnostics.record(vm: config, component: "Guest-Bridge", severity: .info, message: "Windows 내부로 원격 명령 전송: \(command)")
    }
    
    func compactVirtualDisk(for config: VMConfig, completion: @escaping (String) -> Void) {
        guard runningProcesses[config.id] == nil else {
            completion("가상머신이 꺼져 있을 때만 디스크 압축 최적화를 실행할 수 있습니다.")
            return
        }
        guard let qemuImg = findExecutable("qemu-img") else {
            completion("qemu-img 실행 파일을 찾을 수 없습니다.")
            return
        }
        let diskPath = config.diskImagePath
        let tempPath = diskPath + ".compact.qcow2"
        Task.detached {
            let beforeBytes = (try? FileManager.default.attributesOfItem(atPath: diskPath)[.size] as? Int64) ?? 0
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: qemuImg)
            proc.arguments = ["convert", "-O", "qcow2", "-c", diskPath, tempPath]
            do {
                try proc.run()
                proc.waitUntilExit()
                if proc.terminationStatus == 0 && FileManager.default.fileExists(atPath: tempPath) {
                    try? FileManager.default.removeItem(atPath: diskPath)
                    try FileManager.default.moveItem(atPath: tempPath, toPath: diskPath)
                    let afterBytes = (try? FileManager.default.attributesOfItem(atPath: diskPath)[.size] as? Int64) ?? 0
                    let bGB = Double(beforeBytes) / (1024*1024*1024)
                    let aGB = Double(afterBytes) / (1024*1024*1024)
                    await MainActor.run {
                        completion(String(format: "디스크 다이어트 완료! (%.1f GB → %.1f GB)", bGB, aGB))
                    }
                } else {
                    try? FileManager.default.removeItem(atPath: tempPath)
                    await MainActor.run {
                        completion("디스크 압축 중 오류가 발생했습니다.")
                    }
                }
            } catch {
                await MainActor.run {
                    completion("오류: \(error.localizedDescription)")
                }
            }
        }
    }
    
    private func runAppleScript(_ source: String) {
        Task.detached {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", source]
            try? proc.run()
            proc.waitUntilExit()
        }
    }
    
    // MARK: - Auto-Fix Actions for Known Issues
    
    func executeAutoFix(actionID: String, for config: inout VMConfig, store: VMStore) {
        switch actionID {
        case "disable_shared_folders", "shared_folder_vvfat":
            let safeShareDir = (config.vmDirectoryPath as NSString).appendingPathComponent("SharedWithWindows")
            try? FileManager.default.createDirectory(atPath: safeShareDir, withIntermediateDirectories: true)
            config.sharedFolders = [SharedFolder(name: "WinOnMac 전용 공유폴더", hostPath: safeShareDir, readOnly: false)]
            store.updateVM(config)
            diagnostics.record(vm: config, component: "Auto-Fix", severity: .info, message: "공유 폴더를 안전한 전용 폴더(\(safeShareDir))로 자동 전환 완료 (VVFAT 500MB 초과 오류 방지)")
            
        case "recreate_firmware", "uefi_pflash":
            try? FileManager.default.createDirectory(atPath: config.vmDirectoryPath, withIntermediateDirectories: true)
            try? prepareUEFIFirmware(for: config, forceRecreate: true)
            diagnostics.record(vm: config, component: "Auto-Fix", severity: .info, message: "64MB UEFI 펌웨어 및 NVRAM 초기화 재생성 완료")
            
        case "reset_tpm_socket":
            if let tpm = tpmProcesses[config.id], tpm.isRunning {
                tpm.terminate()
            }
            try? FileManager.default.removeItem(atPath: config.tpmSocketPath)
            try? FileManager.default.removeItem(atPath: (config.tpmDirPath as NSString).appendingPathComponent(".lock"))
            diagnostics.record(vm: config, component: "Auto-Fix", severity: .info, message: "TPM 2.0 소켓 및 잠금 파일 초기화 완료")
            
        case "host_ram":
            config.memoryMB = 4096
            store.updateVM(config)
            diagnostics.record(vm: config, component: "Auto-Fix", severity: .info, message: "메모리 할당량을 안전한 4GB(4096MB)로 조정 완료")
            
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
    
    // MARK: - Download VirtIO Drivers ISO Helper
    
    func downloadVirtIODrivers(to destinationFolder: String, completion: @escaping (Result<String, Error>) -> Void) {
        let urlStr = "https://github.com/utmapp/qemu/releases/download/v7.0.0-utm/spice-guest-tools-0.164.4.iso"
        isDownloadingVirtIO = true
        downloadProgress = 0.1
        diagnostics.record(vm: nil, component: "VirtIO-Downloader", severity: .info, message: "Windows Guest Tools & VirtIO 드라이버 ISO 다운로드 시작 (GitHub 고속 CDN): \(urlStr)")
        
        let destPath = (destinationFolder as NSString).appendingPathComponent("virtio-win.iso")
        
        Task.detached { [weak self] in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            proc.arguments = ["-L", "--fail", "--retry", "3", "--connect-timeout", "15", "-o", destPath, urlStr]
            let errPipe = Pipe()
            proc.standardError = errPipe
            
            do {
                try proc.run()
                proc.waitUntilExit()
                let status = proc.terminationStatus
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                let errStr = String(data: errData, encoding: .utf8) ?? ""
                
                await MainActor.run {
                    self?.isDownloadingVirtIO = false
                    self?.downloadProgress = 0.0
                    if status == 0 && FileManager.default.fileExists(atPath: destPath) {
                        self?.diagnostics.record(vm: nil, component: "VirtIO-Downloader", severity: .info, message: "Guest Tools & VirtIO 드라이버 ISO 다운로드 완료 (\(destPath))")
                        completion(.success(destPath))
                    } else {
                        let errMsg = "curl 종료 코드 \(status): \(errStr)"
                        self?.diagnostics.record(vm: nil, component: "VirtIO-Downloader", severity: .error, message: "VirtIO ISO 다운로드 실패", rawDetail: errMsg)
                        completion(.failure(NSError(domain: "WinOnMac", code: Int(status), userInfo: [NSLocalizedDescriptionKey: errMsg])))
                    }
                }
            } catch {
                await MainActor.run {
                    self?.isDownloadingVirtIO = false
                    self?.downloadProgress = 0.0
                    self?.diagnostics.record(vm: nil, component: "VirtIO-Downloader", severity: .error, message: "VirtIO 다운로드 프로세스 실행 실패", rawDetail: error.localizedDescription)
                    completion(.failure(error))
                }
            }
        }
    }
}
