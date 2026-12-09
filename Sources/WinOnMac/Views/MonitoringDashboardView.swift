import SwiftUI
import AppKit

struct MonitoringDashboardView: View {
    @Binding var vm: VMConfig
    @ObservedObject var store: VMStore
    @ObservedObject var backend: QEMUBackendService
    @ObservedObject var diagnostics: DiagnosticsService
    
    @State private var severityFilter: DiagnosticSeverity? = nil
    @State private var copyFeedback: Bool = false
    
    var currentMetrics: RuntimeMetrics {
        diagnostics.metrics[vm.id] ?? RuntimeMetrics()
    }
    
    var currentChecks: [PreFlightCheckItem] {
        diagnostics.preFlightResults[vm.id] ?? []
    }
    
    var filteredEvents: [DiagnosticEvent] {
        diagnostics.events.filter { ev in
            let matchVM = (ev.vmID == nil || ev.vmID == vm.id)
            let matchSev = (severityFilter == nil || ev.severity == severityFilter)
            return matchVM && matchSev
        }
    }
    
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            // 1. Live Telemetry Cards
            telemetryHeader
            
            // 2. Pre-Flight 8-Point Health Check & Auto-Fix
            preFlightBox
            
            // 3. Structured Error & Event Stream with Known-Issue Auto-Healer
            eventStreamBox
        }
        .onAppear {
            diagnostics.unreadErrorCount = 0
            diagnostics.runPreFlightChecks(for: vm, backend: backend)
        }
    }
    
    // MARK: - 1. Live Telemetry Header
    
    private var telemetryHeader: some View {
        HStack(spacing: 14) {
            metricCard(
                title: String(localized: "QEMU 하이퍼바이저"),
                value: currentMetrics.qemuPID != nil ? "PID \(currentMetrics.qemuPID!)" : String(localized: "대기 중"),
                subtitle: String(localized: "상태: \(currentMetrics.vmState.uppercased())"),
                icon: "cpu.fill",
                color: currentMetrics.qemuPID != nil ? .green : .secondary
            )
            
            metricCard(
                title: String(localized: "TPM 2.0 에뮬레이터"),
                value: currentMetrics.tpmPID != nil ? "PID \(currentMetrics.tpmPID!)" : String(localized: "대기 중"),
                subtitle: backend.isSwtpmInstalled ? String(localized: "swtpm 준비됨") : String(localized: "미설치"),
                icon: "checkmark.shield.fill",
                color: currentMetrics.tpmPID != nil ? .blue : .secondary
            )
            
            metricCard(
                title: String(localized: "실시간 CPU 점유율"),
                value: String(format: "%.1f%%", currentMetrics.cpuPercent),
                subtitle: String(localized: "할당: \(vm.cpuCores) 코어 (HVF 가속)"),
                icon: "gauge.with.dots.needle.67percent",
                color: currentMetrics.cpuPercent > 250 ? .orange : .indigo
            )
            
            metricCard(
                title: String(localized: "실시간 메모리(RSS)"),
                value: String(format: "%.0f MB", currentMetrics.memoryMB),
                subtitle: String(localized: "할당 한도: \(vm.memoryMB) MB"),
                icon: "memorychip.fill",
                color: .teal
            )
        }
    }
    
    private func metricCard(title: String, value: String, subtitle: String, icon: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: icon)
                    .foregroundStyle(color)
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            Text(value)
                .font(.title3.bold().monospacedDigit())
            Text(subtitle)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(NSColor.controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(color.opacity(0.25), lineWidth: 1)
        )
    }
    
    // MARK: - 2. Pre-Flight Check Box
    
    private var preFlightBox: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("부팅 전 8대 핵심 장애 요인(ISO 무결성, 64MB NVRAM, VVFAT 용량 초과, 포트 충돌 등)을 자동 점검합니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        diagnostics.runPreFlightChecks(for: vm, backend: backend)
                    } label: {
                        Label("점검 다시 실행", systemImage: "arrow.clockwise")
                            .font(.caption)
                    }
                    .controlSize(.small)
                }
                
                Divider()
                
                ForEach(currentChecks) { item in
                    HStack(spacing: 10) {
                        Image(systemName: item.passed ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(item.passed ? .green : .orange)
                            .font(.body)
                        
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.subheadline.weight(.medium))
                            Text(item.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        
                        Spacer()
                        
                        if item.canAutoFix, let fixTitle = item.fixTitle {
                            Button(fixTitle) {
                                backend.executeAutoFix(actionID: item.id, for: &vm, store: store)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 3)
                }
            }
            .padding(8)
        } label: {
            Label("사전 부팅 정밀 진단 & 원클릭 자동 복구 (Pre-Flight Health Check)", systemImage: "stethoscope")
                .font(.headline)
        }
    }
    
    // MARK: - 3. Real-Time Event & Error Stream
    
    private var eventStreamBox: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Picker("필터", selection: $severityFilter) {
                        Text("전체 (\(diagnostics.events.count))").tag(DiagnosticSeverity?.none)
                        Text("에러/치명적").tag(DiagnosticSeverity?.some(.error))
                        Text("경고").tag(DiagnosticSeverity?.some(.warning))
                        Text("정보").tag(DiagnosticSeverity?.some(.info))
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 340)
                    
                    Spacer()
                    
                    Button {
                        copyDiagnosticReportToClipboard()
                    } label: {
                        Label(copyFeedback ? String(localized: "클립보드에 복사됨!") : String(localized: "AI 분석용 진단 리포트 복사"), systemImage: copyFeedback ? "checkmark" : "doc.on.doc")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    
                    Button {
                        NSWorkspace.shared.selectFile(diagnostics.globalLogFileURL.path, inFileViewerRootedAtPath: diagnostics.logDirURL.path)
                    } label: {
                        Label("로그 폴더 열기", systemImage: "folder")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    
                    Button("비우기") {
                        diagnostics.clearEvents()
                    }
                    .font(.caption)
                    .buttonStyle(.borderless)
                }
                
                Text("영구 로그 파일 위치: \(diagnostics.logDirURL.path)/latest_report.md (에러 발생 시 저에게 '에러 났어'라고만 말씀하셔도 제가 이 파일을 직접 읽어서 즉시 고쳐드립니다!)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                
                if filteredEvents.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "checkmark.shield")
                            .font(.largeTitle)
                            .foregroundStyle(.green)
                        Text("기록된 에러나 이벤트가 없습니다.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(28)
                    .background(Color(NSColor.controlBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(filteredEvents) { ev in
                                eventRow(ev)
                            }
                        }
                        .padding(6)
                    }
                    .frame(minHeight: 240, maxHeight: 360)
                    .background(Color(NSColor.controlBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
            .padding(8)
        } label: {
            Label("실시간 에러 캡처 & 원인 자동 분석 스트림", systemImage: "waveform.path.ecg.rectangle")
                .font(.headline)
        }
    }
    
    private func eventRow(_ ev: DiagnosticEvent) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(ev.severity.rawValue)
                    .font(.caption2.bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(badgeColor(for: ev.severity).opacity(0.2))
                    .foregroundStyle(badgeColor(for: ev.severity))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                
                Text(ev.component)
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                
                Text(ev.timestamp.formatted(date: .omitted, time: .standard))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                
                Spacer()
                
                if let actionID = ev.autoFixActionID {
                    Button("자동 복구 실행") {
                        backend.executeAutoFix(actionID: actionID, for: &vm, store: store)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .controlSize(.mini)
                }
            }
            
            Text(ev.message)
                .font(.subheadline.weight(.medium))
                .textSelection(.enabled)
            
            if let raw = ev.rawDetail, !raw.isEmpty {
                Text(raw)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.black.opacity(0.06))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            
            if let fix = ev.suggestedFix {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "lightbulb.fill")
                        .foregroundStyle(.yellow)
                    Text("자동 원인 분석: \(fix)")
                        .font(.caption)
                        .foregroundStyle(.primary)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
        }
        .padding(10)
        .background(Color(NSColor.windowBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(badgeColor(for: ev.severity).opacity(0.3), lineWidth: 1)
        )
    }
    
    private func badgeColor(for severity: DiagnosticSeverity) -> Color {
        switch severity {
        case .info: return .blue
        case .warning: return .orange
        case .error: return .red
        case .critical: return .purple
        }
    }
    
    private func copyDiagnosticReportToClipboard() {
        diagnostics.writeLatestReportMarkdown()
        let reportURL = diagnostics.logDirURL.appendingPathComponent("latest_report.md")
        if let text = try? String(contentsOf: reportURL, encoding: .utf8) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copyFeedback = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                copyFeedback = false
            }
        }
    }
}
