import Foundation
import ARKit
import MetalKit
import UIKit
import simd

/// 与 Metal `Uniforms` 布局一致：80 字节
struct SplatUniforms {
    var viewProj: simd_float4x4
    var viewportSize: SIMD2<Float>
    var focalPx: Float
    var splatScale: Float
}

/// Metal 高斯泼溅渲染器：以 ARKit 当前相机视角，把点云渲染成软边圆斑，
/// 叠加在 ARSCNView 的相机画面上。
final class SplatRenderer: NSObject, MTKViewDelegate {

    private let commandQueue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let store: PointCloudStore
    private weak var session: ARSession?

    /// 泼溅尺寸倍率（1.0 为默认）
    var splatScale: Float = 1.0

    init?(mtkView: MTKView, store: PointCloudStore, session: ARSession) {
        guard let device = mtkView.device ?? MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary(),
              let vertexFn = library.makeFunction(name: "splatVertex"),
              let fragmentFn = library.makeFunction(name: "splatFragment") else { return nil }

        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertexFn
        descriptor.fragmentFunction = fragmentFn
        descriptor.colorAttachments[0].pixelFormat = mtkView.colorPixelFormat

        if let attachment = descriptor.colorAttachments[0] {
            attachment.isBlendingEnabled = true
            attachment.rgbBlendOperation = .add
            attachment.alphaBlendOperation = .add
            // 预乘 alpha
            attachment.sourceRGBBlendFactor = .one
            attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
            attachment.sourceAlphaBlendFactor = .one
            attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        }

        guard let state = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }

        self.commandQueue = queue
        self.pipeline = state
        self.store = store
        self.session = session
        super.init()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let frame = session?.currentFrame,
              let descriptor = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let commandBuffer = commandQueue.makeCommandBuffer() else { return }

        descriptor.colorAttachments[0].loadAction = .clear
        descriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else { return }

        let (buffer, count) = store.snapshot()
        let size = view.drawableSize

        if count > 0, size.width > 0, size.height > 0 {
            let orientation: UIInterfaceOrientation = .portrait
            let projection = frame.camera.projectionMatrix(for: orientation,
                                                           viewportSize: size,
                                                           zNear: 0.01,
                                                           zFar: 100.0)
            let viewMatrix = frame.camera.viewMatrix(for: orientation)

            var uniforms = SplatUniforms(
                viewProj: projection * viewMatrix,
                viewportSize: SIMD2<Float>(Float(size.width), Float(size.height)),
                focalPx: projection.columns.1.y * Float(size.height) * 0.5,
                splatScale: splatScale
            )

            encoder.setRenderPipelineState(pipeline)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<SplatUniforms>.stride, index: 0)
            encoder.setVertexBuffer(buffer, offset: 0, index: 1)
            encoder.drawPrimitives(type: .triangleStrip,
                                   vertexStart: 0,
                                   vertexCount: 4,
                                   instanceCount: count)
        }

        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}
