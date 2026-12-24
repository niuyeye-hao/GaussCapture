import SwiftUI
import UIKit

final class AppModel: ObservableObject {
    @Published var isScanning = false
    @Published var pointCount = 0
    @Published var keyframeCount = 0
    @Published var message: String?
    @Published var splatScale: Double = 1.0 {
        didSet { controller.renderer?.splatScale = Float(splatScale) }
    }
    @Published var shareURL: URL?

    let controller = ScanController()

    init() {
        controller.onStats = { [weak self] points, frames in
            guard let self else { return }
            self.pointCount = points
            self.keyframeCount = frames
        }
        controller.onMessage = { [weak self] text in
            self?.message = text
        }
    }

    func startIfNeeded() {
        controller.start()
    }

    func toggleScanning() {
        isScanning.toggle()
        controller.isScanning = isScanning
    }

    func reset() {
        isScanning = false
        controller.isScanning = false
        controller.reset()
    }

    func export() {
        if let url = controller.export() {
            shareURL = url
        }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

struct ContentView: View {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack(alignment: .bottom) {
            ARContainerView(controller: model.controller)
                .ignoresSafeArea()

            VStack(spacing: 14) {
                statsBar
                Spacer(minLength: 0)
                splatSlider
                controlBar
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 24)
            .padding(.top, 56)
        }
        .onAppear { model.startIfNeeded() }
        .onChange(of: scenePhase) { phase in
            if phase == .background { model.controller.pause() }
        }
        .alert("提示", isPresented: Binding(
            get: { model.message != nil },
            set: { if !$0 { model.message = nil } }
        )) {
            Button("好", role: .cancel) { model.message = nil }
        } message: {
            Text(model.message ?? "")
        }
        .sheet(isPresented: Binding(
            get: { model.shareURL != nil },
            set: { if !$0 { model.shareURL = nil } }
        )) {
            if let url = model.shareURL {
                ShareSheet(url: url)
            }
        }
    }

    private var statsBar: some View {
        HStack(spacing: 18) {
            statItem(title: "泼溅点", value: format(model.pointCount))
            statItem(title: "关键帧", value: "\(model.keyframeCount)")
            statItem(title: "状态", value: model.isScanning ? "扫描中" : "就绪")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial, in: Capsule())
    }

    private func statItem(title: String, value: String) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.system(.subheadline, design: .rounded).weight(.semibold))
                .monospacedDigit()
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
    }

    private var splatSlider: some View {
        HStack(spacing: 10) {
            Image(systemName: "circle.grid.3x3.fill")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Slider(value: $model.splatScale, in: 0.4...3.0)
                .tint(.white)
            Text(String(format: "%.1f×", model.splatScale))
                .font(.system(size: 11, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 34)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: Capsule())
    }

    private var controlBar: some View {
        HStack(spacing: 12) {
            Button(action: model.reset) {
                Label("重置", systemImage: "arrow.counterclockwise")
                    .font(.system(.subheadline).weight(.medium))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            }
            .background(.ultraThinMaterial, in: Capsule())

            Button(action: model.toggleScanning) {
                Label(model.isScanning ? "暂停" : "扫描",
                      systemImage: model.isScanning ? "pause.fill" : "dot.scope")
                    .font(.system(.headline).weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            }
            .background(model.isScanning ? Color.white : Color.accentColor, in: Capsule())
            .foregroundStyle(model.isScanning ? Color.black : Color.white)

            Button(action: model.export) {
                Label("导出", systemImage: "square.and.arrow.up")
                    .font(.system(.subheadline).weight(.medium))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            }
            .background(.ultraThinMaterial, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func format(_ value: Int) -> String {
        if value >= 10_000 {
            return String(format: "%.1f万", Double(value) / 10_000.0)
        }
        return "\(value)"
    }
}
