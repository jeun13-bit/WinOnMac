import Foundation
import AppKit

@MainActor
final class GuestBridgeServer: ObservableObject {
    static let port: UInt16 = 18991
    
    @Published var isAgentConnected: Bool = false
    @Published var lastGuestStatusMessage: String = ""
    
    private var serverFD: Int32 = -1
    private var pendingCommand: String = "NONE"
    private var lastBootstrapCommand: String = "RUN_OPTIMIZER"
    private var lastPollTimestamp: Date = .distantPast
    
    // Bidirectional Clipboard Sync State
    private var clipboardTimer: Timer?
    private var lastPasteboardChangeCount: Int = NSPasteboard.general.changeCount
    private var latestMacClipboard: String = ""
    private var hasPendingMacClipboardForGuest: Bool = false
    
    weak var backend: QEMUBackendService?
    
    init(backend: QEMUBackendService) {
        self.backend = backend
        startHTTPListener()
        setupTitlebarNotificationListener()
        startClipboardSyncMonitor()
    }
    
    private func startClipboardSyncMonitor() {
        let server = self
        clipboardTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { _ in
            Task { @MainActor in
                server.checkMacPasteboardChanges()
            }
        }
    }
    
    private func checkMacPasteboardChanges() {
        // Skip pasteboard polling completely when no VM is actively running
        guard backend?.vmStatuses.values.contains(.running) == true else { return }
        let pb = NSPasteboard.general
        guard pb.changeCount != lastPasteboardChangeCount else { return }
        lastPasteboardChangeCount = pb.changeCount
        guard let str = pb.string(forType: .string), !str.isEmpty, str != latestMacClipboard else { return }
        guard str.utf8.count <= 65536 else { return }
        latestMacClipboard = str
        hasPendingMacClipboardForGuest = true
    }
    
    deinit {
        if serverFD >= 0 {
            close(serverFD)
        }
    }
    
    private func setupTitlebarNotificationListener() {
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.jjshim.WinOnMac.GuestAction"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let action = note.userInfo?["action"] as? String else { return }
            Task { @MainActor in
                self?.handleTitlebarGuestAction(action)
            }
        }
    }
    
    private func handleTitlebarGuestAction(_ action: String) {
        guard let backend = backend else { return }
        if action == "PAUSE_VM" {
            backend.pauseAnyActiveVM()
        } else if action == "RESUME_VM" {
            backend.resumeAnyActiveVM()
        } else if action == "RUN_OPTIMIZER" {
            if let activeVMID = backend.runningProcesses.keys.first {
                let qmpPath = "/tmp/winonmac-\(activeVMID.uuidString.prefix(8))-qmp.sock"
                dispatchCommand("RUN_OPTIMIZER", qmpSocketPath: qmpPath)
            } else {
                dispatchCommand("RUN_OPTIMIZER", qmpSocketPath: Self.findAnyLiveQMPSocket())
            }
        } else if action == "OPEN_SHARED_FOLDER" {
            if let vmDirs = try? FileManager.default.contentsOfDirectory(at: backend.baseStorageDir, includingPropertiesForKeys: nil) {
                for dir in vmDirs {
                    let shareDir = dir.appendingPathComponent("SharedWithWindows")
                    if FileManager.default.fileExists(atPath: shareDir.path) {
                        NSWorkspace.shared.open(shareDir)
                        break
                    }
                }
            }
            dispatchCommand("OPEN_EXPLORER", qmpSocketPath: Self.findAnyLiveQMPSocket())
        }
    }
    
    static func findAnyLiveQMPSocket() -> String? {
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: "/tmp") else { return nil }
        for f in files where f.hasPrefix("winonmac-") && f.hasSuffix("-qmp.sock") {
            return "/tmp/\(f)"
        }
        return nil
    }
    
    func dispatchCommand(_ command: String, qmpSocketPath: String?) {
        self.pendingCommand = command
        self.lastBootstrapCommand = command
        
        let agentRecentlyPolled = Date().timeIntervalSince(lastPollTimestamp) < 4.0
        if agentRecentlyPolled {
            isAgentConnected = true
            lastGuestStatusMessage = "Windows 에이전트가 명령(\(command))을 즉시 수신했습니다."
        } else if let sock = qmpSocketPath ?? Self.findAnyLiveQMPSocket(),
                  FileManager.default.fileExists(atPath: sock) {
            lastGuestStatusMessage = "QMP 고속 브릿지를 통해 Windows 내부에서 즉시 실행 중..."
            QMPClient.triggerGuestBootstrapViaQMP(socketPath: sock)
        }
    }
    
    // MARK: - Lightweight POSIX TCP/HTTP Server (127.0.0.1:18991 <- Guest 10.0.2.2:18991)
    
    private func startHTTPListener() {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &reuse, socklen_t(MemoryLayout<Int32>.size))
        
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = Self.port.bigEndian
        // Loopback only: QEMU user-mode networking maps the guest's 10.0.2.2 to the host's 127.0.0.1,
        // so the guest still reaches us while other machines on the LAN cannot read or write the clipboard.
        addr.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
        
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0, listen(fd, 16) == 0 else {
            close(fd)
            return
        }
        self.serverFD = fd
        
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            while true {
                var clientAddr = sockaddr_in()
                var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        accept(fd, $0, &clientLen)
                    }
                }
                if clientFD < 0 { break }
                self?.handleClientSocket(clientFD)
            }
        }
    }
    
    nonisolated private func handleClientSocket(_ clientFD: Int32) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var buf = [UInt8](repeating: 0, count: 4096)
            let n = read(clientFD, &buf, buf.count - 1)
            guard n > 0,
                  let reqStr = String(bytes: buf[0..<n], encoding: .utf8),
                  let firstLine = reqStr.components(separatedBy: "\r\n").first else {
                close(clientFD)
                return
            }
            let parts = firstLine.components(separatedBy: " ")
            let path = parts.count > 1 ? parts[1] : "/"
            
            Task { @MainActor in
                let body = self?.routeHTTPRequest(path: path) ?? "OK"
                let bodyData = body.data(using: .utf8) ?? Data()
                let header = "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
                var respData = header.data(using: .utf8) ?? Data()
                respData.append(bodyData)
                respData.withUnsafeBytes { rawBuf in
                    if let base = rawBuf.baseAddress {
                        _ = write(clientFD, base, respData.count)
                    }
                }
                close(clientFD)
            }
        }
    }
    
    private func routeHTTPRequest(path: String) -> String {
        if path.hasPrefix("/poll") {
            lastPollTimestamp = Date()
            isAgentConnected = true
            if pendingCommand != "NONE" {
                let cmd = pendingCommand
                pendingCommand = "NONE"
                return cmd
            } else if hasPendingMacClipboardForGuest {
                hasPendingMacClipboardForGuest = false
                return "SYNC_MAC_CLIP"
            }
            return "NONE"
        } else if path.hasPrefix("/clip-mac") {
            return latestMacClipboard
        } else if path.hasPrefix("/clip-win?b64=") {
            let b64Part = String(path.dropFirst("/clip-win?b64=".count))
                .removingPercentEncoding ?? ""
            if let data = Data(base64Encoded: b64Part),
               let winText = String(data: data, encoding: .utf8),
               !winText.isEmpty,
               winText != latestMacClipboard {
                latestMacClipboard = winText
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(winText, forType: .string)
                lastPasteboardChangeCount = pb.changeCount
            }
            return "OK"
        } else if path.hasPrefix("/run") || path.hasPrefix("/r") {
            lastPollTimestamp = Date()
            isAgentConnected = true
            let cmdToRun = (pendingCommand != "NONE") ? pendingCommand : lastBootstrapCommand
            pendingCommand = "NONE"
            return Self.bootstrapScript(immediateCommand: cmdToRun)
        } else if path.hasPrefix("/agent.ps1") {
            return Self.persistentGuestAgentScript
        } else if path.hasPrefix("/turbo.ps1") {
            return Self.turboOptimizerGUIScript
        } else if path.hasPrefix("/mac?cmd=WINDOW_100") {
            backend?.exitFullscreenAndRestore100PercentWindow()
            return "OK"
        } else if path.hasPrefix("/mac?cmd=TOGGLE_FULLSCREEN") {
            backend?.toggleQemuFullscreen()
            return "OK"
        } else if path.hasPrefix("/ack") {
            if path.contains("TURBO_DONE") {
                lastGuestStatusMessage = "Windows 11 초경량 다이어트 및 최적화가 완료되었습니다."
            }
            return "OK"
        }
        return "WinOnMac Bridge Active"
    }
    
    // MARK: - PowerShell Payloads Served Over 10.0.2.2:18991
    
    static func bootstrapScript(immediateCommand: String) -> String {
        return """
        $ErrorActionPreference = 'SilentlyContinue'
        $agentPath = "$env:PUBLIC\\WinOnMac_GuestAgent.ps1"
        irm http://10.0.2.2:18991/agent.ps1 -OutFile $agentPath
        reg add "HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Run" /v WinOnMacGuestAgent /t REG_SZ /d "powershell.exe -WindowStyle Hidden -NoProfile -ExecutionPolicy Bypass -File `"$agentPath`"" /f | Out-Null
        $running = Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" | Where-Object { $_.CommandLine -like "*WinOnMac_GuestAgent.ps1*" }
        if (-not $running) {
            Start-Process powershell.exe -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$agentPath`""
        }
        $cmd = "\(immediateCommand)"
        if ($cmd -eq "RUN_OPTIMIZER") {
            $turboPath = "$env:TEMP\\WinOnMac_Turbo_GUI.ps1"
            irm http://10.0.2.2:18991/turbo.ps1 -OutFile $turboPath
            Start-Process powershell.exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$turboPath`""
        } elseif ($cmd -eq "OPEN_EXPLORER") {
            foreach ($d in 'E','D','F','G') {
                if (Test-Path "${d}:\\1_Click_Install_Network_And_Display.bat") {
                    Start-Process "explorer.exe" "${d}:\\"
                    break
                }
            }
        } elseif ($cmd -eq "OPEN_BROWSER") {
            Start-Process "msedge.exe"
        } elseif ($cmd -eq "DISPLAY_SETTINGS") {
            Start-Process "ms-settings:display"
        }
        """
    }
    
    static let persistentGuestAgentScript: String = """
    $ErrorActionPreference = 'SilentlyContinue'
    $lastWinClip = ""
    while ($true) {
        try {
            $cmd = (Invoke-RestMethod -Uri "http://10.0.2.2:18991/poll" -TimeoutSec 2).Trim()
            if ($cmd -eq "SYNC_MAC_CLIP") {
                $macClip = Invoke-RestMethod -Uri "http://10.0.2.2:18991/clip-mac" -TimeoutSec 2
                if ($macClip -and $macClip -ne $lastWinClip) {
                    $lastWinClip = [string]$macClip
                    Set-Clipboard -Value $lastWinClip
                }
            } elseif ($cmd -eq "RUN_OPTIMIZER") {
                $turboPath = "$env:TEMP\\WinOnMac_Turbo_GUI.ps1"
                Invoke-RestMethod -Uri "http://10.0.2.2:18991/turbo.ps1" -OutFile $turboPath
                Start-Process powershell.exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$turboPath`""
            } elseif ($cmd -eq "OPEN_EXPLORER") {
                foreach ($d in 'E','D','F','G') {
                    if (Test-Path "${d}:\\1_Click_Install_Network_And_Display.bat") {
                        Start-Process "explorer.exe" "${d}:\\"
                        break
                    }
                }
            } elseif ($cmd -eq "OPEN_BROWSER") {
                Start-Process "msedge.exe"
            } elseif ($cmd -eq "DISPLAY_SETTINGS") {
                Start-Process "ms-settings:display"
            }
            
            $curClip = Get-Clipboard -Raw
            if ($curClip -and $curClip -ne $lastWinClip -and $curClip.Length -le 65536) {
                $lastWinClip = $curClip
                $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($curClip))
                $escaped = [Uri]::EscapeDataString($b64)
                Invoke-RestMethod -Uri "http://10.0.2.2:18991/clip-win?b64=$escaped" -TimeoutSec 2 | Out-Null
            }
        } catch {}
        Start-Sleep -Milliseconds 1200
    }
    """
    
    static let turboOptimizerGUIScript: String = """
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    Add-Type -Name Win32Window -Namespace WinOnMacNative -MemberDefinition '[DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow(); [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);' -ErrorAction SilentlyContinue
    [WinOnMacNative.Win32Window]::ShowWindow([WinOnMacNative.Win32Window]::GetConsoleWindow(), 0) | Out-Null
    [System.Windows.Forms.Application]::EnableVisualStyles()

    $form = New-Object System.Windows.Forms.Form
    $form.Text = "WinOnMac — Windows 11 초경량 다이어트 & 가속 엔진"
    $form.Size = New-Object System.Drawing.Size(560, 420)
    $form.StartPosition = "CenterScreen"
    $form.FormBorderStyle = "FixedDialog"
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.TopMost = $true
    $form.BackColor = [System.Drawing.Color]::FromArgb(13, 17, 26)
    $form.ForeColor = [System.Drawing.Color]::White

    $titleLbl = New-Object System.Windows.Forms.Label
    $titleLbl.Text = "⚡ WinOnMac 초경량 다이어트 (Turbo Optimizer)"
    $titleLbl.Font = New-Object System.Drawing.Font("Malgun Gothic", 14, [System.Drawing.FontStyle]::Bold)
    $titleLbl.ForeColor = [System.Drawing.Color]::FromArgb(56, 189, 248)
    $titleLbl.Location = New-Object System.Drawing.Point(24, 18)
    $titleLbl.Size = New-Object System.Drawing.Size(510, 30)
    $form.Controls.Add($titleLbl)

    $subLbl = New-Object System.Windows.Forms.Label
    $subLbl.Text = "Apple Silicon Mac 환경에 맞춰 불필요한 기본 앱과 무거운 애니메이션을 제거합니다."
    $subLbl.Font = New-Object System.Drawing.Font("Malgun Gothic", 9.5)
    $subLbl.ForeColor = [System.Drawing.Color]::FromArgb(160, 174, 192)
    $subLbl.Location = New-Object System.Drawing.Point(26, 50)
    $subLbl.Size = New-Object System.Drawing.Size(500, 22)
    $form.Controls.Add($subLbl)

    $progBar = New-Object System.Windows.Forms.ProgressBar
    $progBar.Location = New-Object System.Drawing.Point(26, 82)
    $progBar.Size = New-Object System.Drawing.Size(492, 22)
    $progBar.Minimum = 0
    $progBar.Maximum = 100
    $progBar.Value = 5
    $form.Controls.Add($progBar)

    $logBox = New-Object System.Windows.Forms.RichTextBox
    $logBox.Location = New-Object System.Drawing.Point(26, 116)
    $logBox.Size = New-Object System.Drawing.Size(492, 195)
    $logBox.BackColor = [System.Drawing.Color]::FromArgb(20, 26, 40)
    $logBox.ForeColor = [System.Drawing.Color]::FromArgb(226, 232, 240)
    $logBox.Font = New-Object System.Drawing.Font("Malgun Gothic", 9.5)
    $logBox.ReadOnly = $true
    $logBox.BorderStyle = "None"
    $form.Controls.Add($logBox)

    $closeBtn = New-Object System.Windows.Forms.Button
    $closeBtn.Text = "최적화 진행 중..."
    $closeBtn.Font = New-Object System.Drawing.Font("Malgun Gothic", 10, [System.Drawing.FontStyle]::Bold)
    $closeBtn.Location = New-Object System.Drawing.Point(26, 324)
    $closeBtn.Size = New-Object System.Drawing.Size(492, 40)
    $closeBtn.BackColor = [System.Drawing.Color]::FromArgb(30, 41, 59)
    $closeBtn.ForeColor = [System.Drawing.Color]::White
    $closeBtn.FlatStyle = "Flat"
    $closeBtn.Enabled = $false
    $closeBtn.Add_Click({ $form.Close() })
    $form.Controls.Add($closeBtn)

    function Append-Step($text) {
        $logBox.AppendText("$text`r`n")
        $logBox.ScrollToCaret()
        [System.Windows.Forms.Application]::DoEvents()
    }

    $form.Add_Shown({
        $form.Activate()
        [System.Windows.Forms.Application]::DoEvents()
        $ErrorActionPreference = 'SilentlyContinue'

        Append-Step "▶ [1/6] 창 애니메이션 · 그림자 · 투명 효과 해제 중 (ClearType 선명한 글꼴 유지)..."
        $progBar.Value = 18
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
        [System.Windows.Forms.Application]::DoEvents()

        Append-Step "▶ [2/6] 작업 표시줄 뉴스/날씨 위젯, Copilot, Bing 웹 검색 광고 비활성화 중..."
        $progBar.Value = 36
        New-Item -Path "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Dsh" -Force | Out-Null
        Set-ItemProperty -Path "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Dsh" -Name "AllowNewsAndInterests" -Type DWord -Value 0 -Force
        Set-ItemProperty -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced" -Name "TaskbarDa" -Type DWord -Value 0 -Force
        Set-ItemProperty -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced" -Name "TaskbarMn" -Type DWord -Value 0 -Force
        Set-ItemProperty -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced" -Name "ShowCopilotButton" -Type DWord -Value 0 -Force
        New-Item -Path "HKCU:\\Software\\Policies\\Microsoft\\Windows\\Explorer" -Force | Out-Null
        Set-ItemProperty -Path "HKCU:\\Software\\Policies\\Microsoft\\Windows\\Explorer" -Name "DisableSearchBoxSuggestions" -Type DWord -Value 1 -Force
        Set-ItemProperty -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Search" -Name "BingSearchEnabled" -Type DWord -Value 0 -Force
        [System.Windows.Forms.Application]::DoEvents()

        Append-Step "▶ [3/6] 불필요한 기본 앱 30여 종 제거 중 (뉴스, 날씨, Xbox, 솔리테어, Copilot, Clipchamp 등)..."
        $progBar.Value = 58
        $bloatApps = @("*BingNews*","*BingWeather*","*BingFinance*","*BingSports*","*Microsoft.Xbox*","*XboxGamingOverlay*","*XboxGameOverlay*","*GamingApp*","*MicrosoftSolitaireCollection*","*Microsoft.People*","*WindowsFeedbackHub*","*GetHelp*","*Getstarted*","*WindowsMaps*","*WindowsSoundRecorder*","*WindowsAlarms*","*WindowsCamera*","*Microsoft.Todos*","*PowerAutomateDesktop*","*Clipchamp*","*Copilot*","*MicrosoftFamily*","*QuickAssist*","*SkypeApp*","*YourPhone*","*ZuneMusic*","*ZuneVideo*","*MicrosoftOfficeHub*","*OutlookForWindows*")
        foreach ($app in $bloatApps) {
            Get-AppxPackage -Name $app | Remove-AppxPackage -ErrorAction SilentlyContinue
            [System.Windows.Forms.Application]::DoEvents()
        }
        Stop-Process -Name "OneDrive" -Force -ErrorAction SilentlyContinue
        Remove-ItemProperty -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Run" -Name "OneDrive" -ErrorAction SilentlyContinue

        Append-Step "▶ [4/6] 무거운 백그라운드 서비스 중지 (Telemetry 진단 추적, SysMain, 검색 인덱서)..."
        $progBar.Value = 78
        New-Item -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\BackgroundAccessApplications" -Force | Out-Null
        Set-ItemProperty -Path "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\BackgroundAccessApplications" -Name "GlobalUserDisabled" -Type DWord -Value 1 -Force
        $heavyServices = @("DiagTrack","dmwappushservice","SysMain","WSearch","MapsBroker","lfsvc","XblAuthManager","XblGameSave","XboxNetApiSvc","XboxGipSvc")
        foreach ($svc in $heavyServices) {
            Stop-Service -Name $svc -Force -ErrorAction SilentlyContinue
            Set-Service -Name $svc -StartupType Disabled -ErrorAction SilentlyContinue
            [System.Windows.Forms.Application]::DoEvents()
        }

        Append-Step "▶ [5/6] 최고 성능(High Performance) 전원 플랜 활성화 및 절전 공간 확보..."
        $progBar.Value = 90
        powercfg -duplicatescheme 8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c | Out-Null
        powercfg -setactive 8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c
        powercfg -h off
        [System.Windows.Forms.Application]::DoEvents()

        Append-Step "▶ [6/6] Windows 탐색기(Explorer) 초경량 모드 적용 및 재시작..."
        Stop-Process -Name "explorer" -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 1
        $progBar.Value = 100

        Append-Step ""
        Append-Step "✅ 모든 초경량 다이어트 및 속도 최적화가 완료되었습니다!"
        $titleLbl.Text = "✅ Windows 11 초경량 다이어트 완료!"
        $titleLbl.ForeColor = [System.Drawing.Color]::FromArgb(16, 185, 129)
        $closeBtn.Text = "확인 (창 닫기)"
        $closeBtn.BackColor = [System.Drawing.Color]::FromArgb(16, 185, 129)
        $closeBtn.Enabled = $true
        $form.Activate()
        try { Invoke-RestMethod -Uri "http://10.0.2.2:18991/ack?status=TURBO_DONE" -TimeoutSec 2 | Out-Null } catch {}
    })

    [void]$form.ShowDialog()
    """
}

// MARK: - Native Swift QMP Unix Domain Socket Client

enum QMPClient {
    private static let charKeyMap: [Character: String] = [
        " ": "spc",
        "-": "minus",
        ".": "dot",
        "/": "slash",
        ":": "shift-semicolon",
        ";": "semicolon",
        "(": "shift-9",
        ")": "shift-0"
    ]
    
    static func executeCommands(_ payloads: [String], socketPath: String) {
        guard FileManager.default.fileExists(atPath: socketPath) else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return }
            defer { close(fd) }
            
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let pathBytes = socketPath.utf8CString
            guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return }
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: pathBytes.count) { dst in
                    for i in 0..<pathBytes.count {
                        dst[i] = pathBytes[i]
                    }
                }
            }
            
            let connectRes = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard connectRes == 0 else { return }
            
            var buf = [UInt8](repeating: 0, count: 4096)
            _ = read(fd, &buf, buf.count) // Greeting
            
            let caps = #"{"execute":"qmp_capabilities"}"# + "\n"
            _ = caps.withCString { write(fd, $0, strlen($0)) }
            _ = read(fd, &buf, buf.count) // Capabilities ACK
            
            for cmd in payloads {
                let line = cmd.hasSuffix("\n") ? cmd : (cmd + "\n")
                _ = line.withCString { write(fd, $0, strlen($0)) }
                _ = read(fd, &buf, buf.count)
            }
        }
    }
    
    static func queryIsPaused(socketPath: String) -> Bool {
        guard FileManager.default.fileExists(atPath: socketPath) else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        
        var tv = timeval(tv_sec: 0, tv_usec: 300_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = socketPath.utf8CString
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return false }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: pathBytes.count) { dst in
                for i in 0..<pathBytes.count {
                    dst[i] = pathBytes[i]
                }
            }
        }
        
        let connectRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectRes == 0 else { return false }
        
        var buf = [UInt8](repeating: 0, count: 4096)
        _ = read(fd, &buf, buf.count)
        
        let caps = #"{"execute":"qmp_capabilities"}"# + "\n"
        _ = caps.withCString { write(fd, $0, strlen($0)) }
        _ = read(fd, &buf, buf.count)
        
        let q = #"{"execute":"query-status"}"# + "\n"
        _ = q.withCString { write(fd, $0, strlen($0)) }
        let n = read(fd, &buf, buf.count)
        guard n > 0 else { return false }
        let str = String(decoding: buf.prefix(n), as: UTF8.self)
        return str.contains("\"paused\"") || str.contains("\"running\": false")
    }
    
    static func triggerGuestBootstrapViaQMP(socketPath: String) {
        guard FileManager.default.fileExists(atPath: socketPath) else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return }
            defer { close(fd) }
            
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let pathBytes = socketPath.utf8CString
            guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return }
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: pathBytes.count) { dst in
                    for i in 0..<pathBytes.count {
                        dst[i] = pathBytes[i]
                    }
                }
            }
            
            let connectRes = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard connectRes == 0 else { return }
            
            var buf = [UInt8](repeating: 0, count: 4096)
            _ = read(fd, &buf, buf.count)
            
            let caps = #"{"execute":"qmp_capabilities"}"# + "\n"
            _ = caps.withCString { write(fd, $0, strlen($0)) }
            _ = read(fd, &buf, buf.count)
            
            func sendKey(_ key: String) {
                let msg = "{\"execute\":\"human-monitor-command\",\"arguments\":{\"command-line\":\"sendkey \(key) 15\"}}\n"
                _ = msg.withCString { write(fd, $0, strlen($0)) }
                _ = read(fd, &buf, buf.count)
            }
            
            // 1. Open Windows Run Dialog (Win+R) and launch PowerShell cleanly (avoids ShellExecuteEx URL block)
            sendKey("meta_l-r")
            Thread.sleep(forTimeInterval: 0.75)
            sendKey("backspace")
            Thread.sleep(forTimeInterval: 0.08)
            
            for ch in "powershell" {
                sendKey(String(ch))
                Thread.sleep(forTimeInterval: 0.035)
            }
            sendKey("ret")
            Thread.sleep(forTimeInterval: 1.7)
            
            // 2. Inside PowerShell, fetch and execute the live bootstrap script from Host 10.0.2.2:18991
            let psCmd = "iex(irm http://10.0.2.2:18991/r);exit"
            for ch in psCmd {
                let key = charKeyMap[ch] ?? String(ch)
                sendKey(key)
                Thread.sleep(forTimeInterval: 0.035)
            }
            Thread.sleep(forTimeInterval: 0.15)
            sendKey("ret")
        }
    }
}
