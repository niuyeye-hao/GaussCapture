import Foundation
import ARKit
import Metal
import MetalKit
import UIKit
import simd

/// 扫描控制器：管理 ARSession、LiDAR 深度融合、泼溅渲染与数据集导出。
final class ScanController: NSObject, ARSessionDelegate {

    let session = ARSession()
    let device: MTLDevice
    let store: PointCloudStore

    private let exporter = DatasetExporter()
    private let fusionQueue = DispatchQueue(label: "com.gausscapture.fusion", qos: .userInitiated)

    private(set) var renderer: SplatRenderer?
    private var frameCounter = 0
    private var lastKeyframeTime: TimeInterval = -1
    private var lastStatsTime: TimeInterval = 0

    /// 是否正在扫描（把深度融合进点云并录制关键帧）
    var isScanning = false {
        didSet {
            if isScanning, lastKeyframeTime < 0 {
                lastKeyframeTime = 0
            }
        }
    }

    var fusionConfig = DepthFusion.Config()

    /// 点数量 / 关键帧数量，回调在主线程
    var onStats: ((Int, Int) -> Void)?
    var onMessage: ((String) -> Void)?

    override init() {
        guard let device = MTLCreateSystemDefaultDevice() else {
            fatalError("此设备不支持 Metal")
        }
        self.device = device
        self.store = PointCloudStore(device: device)
        super.init()
        session.delegateQueue = fusionQueue
        session.delegate = self
        exporter.beginNewSession()
    }

    // MARK: - 生命周期

    func start() {
        guard ARWorldTrackingConfiguration.isSupported else {
            postMessage("此设备不支持 ARKit 世界追踪")
            return
        }

        let configuration = ARWorldTrackingConfiguration()
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) {
            configuration.frameSemantics = [.smoothedSceneDepth]
        } else if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            configuration.frameSemantics = [.sceneDepth]
        } else {
            postMessage("此设备没有 LiDAR 深度相机，无法扫描")
        }
        configuration.planeDetection = []
        configuration.environmentTexturing = .none
        configuration.worldAlignment = .gravity
        session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
    }

    func pause() {
        isScanning = false
        session.pause()
    }

    func reset() {
        store.clear()
        exporter.beginNewSession()
        lastKeyframeTime = -1
        reportStats(force: true)
    }

    func export() -> URL? {
        guard let url = exporter.finish(store: store) else {
            postMessage("还没有录制到关键帧，先扫描一段时间再导出")
            return nil
        }
        postMessage("已导出到 文件 App › 我的 iPhone › GaussCapture › \(url.lastPathComponent)")
        return url
    }

    // MARK: - 渲染挂载

    func attach(mtkView: MTKView) {
        guard renderer == nil else { return }
        renderer = SplatRenderer(mtkView: mtkView, store: store, session: session)
        mtkView.delegate = renderer
    }

    // MARK: - ARSessionDelegate

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard isScanning else { return }

        frameCounter += 1
        guard frameCounter % 3 == 0 else { return }
        guard case .normal = frame.camera.trackingState else { return }
        guard let depthData = frame.smoothedSceneDepth ?? frame.sceneDepth else { return }

        let splats = DepthFusion.makeSplats(frame: frame, depthData: depthData, config: fusionConfig)
        store.append(splats)

        // 关键帧：约每 0.45 秒一张，用于离线训练
        if lastKeyframeTime < 0 {
            lastKeyframeTime = frame.timestamp
        } else if frame.timestamp - lastKeyframeTime >= 0.45 {
            lastKeyframeTime = frame.timestamp
            exporter.addKeyframe(frame: frame)
        }

        if frame.timestamp - lastStatsTime > 0.4 {
            lastStatsTime = frame.timestamp
            reportStats(force: false)
        }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        postMessage("AR 会话出错：\(error.localizedDescription)")
    }

    // MARK: - 内部

    private func reportStats(force: Bool) {
        let points = store.pointCount
        let frames = exporter.keyframeCount
        DispatchQueue.main.async { [weak self] in
            self?.onStats?(points, frames)
        }
    }

    private func postMessage(_ text: String) {
        DispatchQueue.main.async { [weak self] in
            self?.onMessage?(text)
        }
    }
}

/// 把 ARSCNView（相机背景）与 MTKView（泼溅叠加层）叠在一起。
struct ARContainerView: UIViewRepresentable {

    let controller: ScanController

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .black

        let sceneView = ARSCNView(frame: .zero)
        sceneView.session = controller.session
        sceneView.automaticallyUpdatesLighting = false
        sceneView.autoenablesDefaultLighting = false
        sceneView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(sceneView)

        let mtkView = MTKView(frame: .zero, device: controller.device)
        mtkView.translatesAutoresizingMaskIntoConstraints = false
        mtkView.isOpaque = false
        mtkView.backgroundColor = .clear
        mtkView.layer.isOpaque = false
        mtkView.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        mtkView.colorPixelFormat = .bgra8Unorm
        mtkView.framebufferOnly = false
        mtkView.preferredFramesPerSecond = 60
        mtkView.enableSetNeedsDisplay = false
        mtkView.isPaused = false
        mtkView.isUserInteractionEnabled = false
        container.addSubview(mtkView)

        NSLayoutConstraint.activate([
            sceneView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            sceneView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            sceneView.topAnchor.constraint(equalTo: container.topAnchor),
            sceneView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            mtkView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            mtkView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            mtkView.topAnchor.constraint(equalTo: container.topAnchor),
            mtkView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])

        controller.attach(mtkView: mtkView)
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}
