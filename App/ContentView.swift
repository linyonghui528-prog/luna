import LunaMotionCore
import SwiftUI

struct ContentView: View {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase
    /// 导出日志用的分享面板开关
    @State private var isExportingLog = false

    var body: some View {
        NavigationStack {
            Form {
                versionSection
                monitorSection
                connectionSection
                recordingSection
                trackingSection
                tuningSection
                telemetrySection
                logSection
            }
            .navigationTitle("Luna 体感")
            .navigationBarTitleDisplayMode(.inline)
            .onChange(of: scenePhase) { phase in
                if phase != .active, model.isLiveOn {
                    model.stopMonitor(notifyCamera: true)
                }
            }
            .sheet(isPresented: $isExportingLog) {
                ShareSheet(items: [model.logFileURL])
            }
        }
    }

    // MARK: - 版本（一眼确认装的是不是新包）

    private var versionSection: some View {
        Section {
            row("App 版本", model.versionText)
            row("日志文件", "Documents/\(LunaLog.directoryName)/\(LunaLog.logFileName)")
        } header: {
            Text("本版包含：监视器画面 + 日志导出")
        } footer: {
            Text("如果「App 版本」不是 \(AppModel.buildTag)，说明手机上跑的还是旧包——请先删掉旧 App 再装这次给的 IPA。")
        }
    }

    // MARK: - 监视器

    private var monitorSection: some View {
        Section {
            // 固定高度：UIViewRepresentable 没有固有尺寸，只靠 aspectRatio 在某些 iOS 上会塌成 0 高
            LivePreviewView(surface: model.previewSurface)
                .frame(maxWidth: .infinity)
                .frame(height: 210)
                .background(Color.black)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(alignment: .topLeading) {
                    if !model.isLiveOn {
                        Text(model.linkState.isReady ? "监视器关闭" : "先连接相机")
                            .font(.caption)
                            .padding(6)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(8)
                    }
                }
                .listRowInsets(EdgeInsets())

            Button {
                model.toggleMonitor()
            } label: {
                Label(model.isLiveOn ? "关闭监视器" : "打开监视器",
                      systemImage: model.isLiveOn ? "video.slash" : "video")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(model.isLiveOn ? .red : .accentColor)
            .disabled(!model.canMonitor && !model.isLiveOn)

            row("状态", model.liveSummaryText)
            row("媒体包", "\(model.live.packets) 个 · \(model.liveBytesText)")
            row("子流", model.substreamText)
            row("编码 / 分辨率", "\(model.live.codec?.title ?? "未判定") · \(model.live.resolutionText)")
            row("解出帧数", "\(model.live.frames)（关键帧 \(model.live.keyFrames)）")

            HStack {
                Button("重开图传") { model.startMonitor(attempt: model.liveAttempt + 1) }
                    .disabled(!model.linkState.isReady)
                Spacer()
                Button("复制诊断") { model.copyDiagnostics() }
            }
            .buttonStyle(.bordered)

            Button {
                isExportingLog = true
            } label: {
                Label("导出日志文件", systemImage: "square.and.arrow.up")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
        } header: {
            Text("监视器")
        } footer: {
            Text("开流顺序：cmd 8 → cmd 15 → 等 2 s → cmd 118 → cmd 1；没画面会每 4 秒换一套编码参数自动重开，最多 4 次。若「媒体包」一直是 0，说明相机没推流；有包没帧，日志里会写清是等参数集还是解码失败。")
        }
    }

    // MARK: - 连接

    private var connectionSection: some View {
        Section {
            HStack {
                Text("链路")
                Spacer()
                Text(stateText)
                    .foregroundStyle(stateColor)
                    .monospacedDigit()
            }
            if model.linkState.isReady {
                Button("断开连接", role: .destructive) { model.disconnect() }
            } else {
                Button("连接相机") { model.connect() }
                    .disabled(model.linkState == .connecting || model.linkState == .handshaking)
            }
        } header: {
            Text("相机")
        } footer: {
            Text("先在系统设置里加入相机的 Wi-Fi（192.168.42.x），再回来点连接。BLE 配对那一步本原型不做，用官方 App 连过一次即可。")
        }
    }

    // MARK: - 录制

    private var recordingSection: some View {
        Section {
            Button {
                model.toggleRecording()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: model.capture.isRecording ? "stop.circle.fill" : "record.circle")
                        .font(.title3)
                    Text(model.capture.isRecording ? "停止录制" : "开始录制")
                    Spacer()
                    if let elapsed = model.capture.elapsedText {
                        Text(elapsed)
                            .monospacedDigit()
                            .font(.callout)
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(model.capture.isRecording ? .red : .accentColor)
            .disabled(!model.canRecord)

            HStack {
                Text("相机状态")
                Spacer()
                Text(model.capture.title)
                    .monospacedDigit()
                    .foregroundStyle(model.capture.isRecording ? .red : .secondary)
            }
            Button("刷新状态") { model.refreshCaptureStatus() }
                .disabled(!model.linkState.isReady)
        } header: {
            Text("录制")
        } footer: {
            Text("按钮跟的是相机回报的状态，不是本地开关：相机在拍照模式下按「开始」拍的是照片（状态会显示“拍照中”），想录像得先把相机切到录像模式。机身键起停也能同步上。")
        }
    }

    // MARK: - 体感开关

    private var trackingSection: some View {
        Section {
            Button {
                model.toggleTracking()
            } label: {
                Label(model.isTracking ? "停止体感" : "开启体感",
                      systemImage: model.isTracking ? "stop.circle.fill" : "gyroscope")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(model.isTracking ? .red : .accentColor)
            .disabled(!model.canTrack && !model.isTracking)

            HStack {
                Button("校准零位") { model.calibrate() }
                Spacer()
                Button("云台回中") { model.recenterGimbal() }
                    .disabled(!model.linkState.isReady)
            }
            .buttonStyle(.bordered)

            Picker("控制模式", selection: $model.mode) {
                ForEach(ControlMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
        } header: {
            Text("体感")
        } footer: {
            Text("速度闭环：摇杆速度 + 角度读数闭环，实测最平滑。绝对角度：直接下发云台角度，定位准，但固件会把每帧当成一次起步-停止，会按发送率轻微抖动。")
        }
    }

    // MARK: - 手感

    private var tuningSection: some View {
        Section("手感") {
            VStack(alignment: .leading) {
                Text("水平灵敏度  \(String(format: "%.2f", model.panDegPerSecondPerUnit)) °/s 每单位")
                    .font(.footnote)
                Slider(value: $model.panDegPerSecondPerUnit, in: 0.3...1.4)
            }
            VStack(alignment: .leading) {
                Text("垂直灵敏度  \(String(format: "%.2f", model.tiltDegPerSecondPerUnit)) °/s 每单位")
                    .font(.footnote)
                Slider(value: $model.tiltDegPerSecondPerUnit, in: 0.3...1.2)
            }
            VStack(alignment: .leading) {
                Text("死区  \(String(format: "%.1f", model.deadbandDeg))°")
                    .font(.footnote)
                Slider(value: $model.deadbandDeg, in: 0...3)
            }
            Toggle("反转水平方向", isOn: $model.invertPan)
            Toggle("反转垂直方向", isOn: $model.invertTilt)
        }
    }

    // MARK: - 遥测

    private var telemetrySection: some View {
        Section("实时数据") {
            row("手机 yaw", value(model.telemetry.poseYaw, unit: "°"))
            row("手机 pitch", value(model.telemetry.posePitch, unit: "°"))
            row("转头角速度", String(format: "%.0f °/s", model.telemetry.poseRate))
            row("云台 yaw", value(model.telemetry.cameraYaw, unit: "°"))
            row("云台 pitch", value(model.telemetry.cameraPitch, unit: "°"))
            row("已下发摇杆", "H \(model.telemetry.sentStick.horizontal) / V \(model.telemetry.sentStick.vertical)")
            if let angle = model.telemetry.sentAngle {
                row("已下发角度", String(format: "yaw %.1f° / pitch %.1f°", angle.yaw, angle.pitch))
            }
        }
    }

    // MARK: - 日志

    private var logSection: some View {
        Section {
            Button {
                isExportingLog = true
            } label: {
                Label("导出日志文件", systemImage: "square.and.arrow.up")
            }
            Button {
                model.copyDiagnostics()
            } label: {
                Label("复制诊断到剪贴板", systemImage: "doc.on.doc")
            }
            Button("清空日志", role: .destructive) { model.clearLog() }

            if model.logLines.isEmpty {
                Text("（空）").foregroundStyle(.secondary)
            } else {
                ForEach(Array(model.logLines.enumerated().reversed().prefix(40)), id: \.offset) { _, line in
                    Text(line)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("日志")
        } footer: {
            Text("日志同时写在 App 的 Documents/LunaMotion/luna-log.txt（也能从“文件”App 里取），点「导出日志文件」直接分享出去；码流前 1 MB 存在同目录的 media-sample.bin。")
        }
    }

    // MARK: - 小工具

    private func row(_ title: String, _ content: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(content).monospacedDigit().foregroundStyle(.secondary)
        }
    }

    private func value(_ number: Double?, unit: String) -> String {
        guard let number else { return "—" }
        return String(format: "%.1f\(unit)", number)
    }

    private var stateText: String {
        switch model.linkState {
        case .idle: return "未连接"
        case .connecting: return "连接中"
        case .handshaking: return "握手中"
        case .ready: return "就绪"
        case .failed(let reason): return "失败：\(reason)"
        case .closed: return "已断开"
        }
    }

    private var stateColor: Color {
        switch model.linkState {
        case .ready: return .green
        case .failed: return .red
        case .connecting, .handshaking: return .orange
        default: return .secondary
        }
    }
}

#Preview {
    ContentView()
}
