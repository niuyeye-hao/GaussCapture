import Foundation
import ARKit
import CoreVideo
import simd

/// 把 ARKit 的 LiDAR 深度图 + 彩色相机图反投影为世界坐标下的彩色点。
enum DepthFusion {

    /// 参数
    struct Config {
        var stride: Int = 2            // 深度图采样步长（1 最密，3 最省）
        var minDepth: Float = 0.15     // 米
        var maxDepth: Float = 8.0      // 米
        var minConfidence: UInt8 = 1   // 0=低 1=中 2=高
        var coverage: Float = 2.0      // 泼溅半径相对单像素足迹的倍数
    }

    /// 在当前帧上生成泼溅点（在主线程之外调用）。
    static func makeSplats(frame: ARFrame, depthData: ARDepthData, config: Config) -> [Splat] {
        let depthMap = depthData.depthMap
        let confidenceMap = depthData.confidenceMap
        let imageBuffer = frame.capturedImage

        CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }

        var confidenceLocked = false
        if let cm = confidenceMap {
            CVPixelBufferLockBaseAddress(cm, .readOnly)
            confidenceLocked = true
        }
        defer { if confidenceLocked, let cm = confidenceMap { CVPixelBufferUnlockBaseAddress(cm, .readOnly) } }

        CVPixelBufferLockBaseAddress(imageBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(imageBuffer, .readOnly) }

        let depthW = CVPixelBufferGetWidth(depthMap)
        let depthH = CVPixelBufferGetHeight(depthMap)
        guard depthW > 0, depthH > 0,
              let depthBase = CVPixelBufferGetBaseAddress(depthMap) else { return [] }
        let depthRowBytes = CVPixelBufferGetBytesPerRow(depthMap)

        let confBase = confidenceMap.flatMap { CVPixelBufferGetBaseAddress($0) }
        let confRowBytes = confidenceMap.map { CVPixelBufferGetBytesPerRow($0) } ?? 0

        // 彩色图（YUV 双平面）
        let imageW = CVPixelBufferGetWidth(imageBuffer)
        let imageH = CVPixelBufferGetHeight(imageBuffer)
        guard imageW > 0, imageH > 0 else { return [] }

        let isFullRange = CVPixelBufferGetPixelFormatType(imageBuffer)
            == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange

        guard CVPixelBufferIsPlanar(imageBuffer),
              CVPixelBufferGetPlaneCount(imageBuffer) >= 2,
              let yBase = CVPixelBufferGetBaseAddressOfPlane(imageBuffer, 0),
              let cbcrBase = CVPixelBufferGetBaseAddressOfPlane(imageBuffer, 1) else { return [] }
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(imageBuffer, 0)
        let cbcrRow = CVPixelBufferGetBytesPerRowOfPlane(imageBuffer, 1)
        let yPtr = yBase.assumingMemoryBound(to: UInt8.self)
        let cbcrPtr = cbcrBase.assumingMemoryBound(to: UInt8.self)

        @inline(__always)
        func sampleColor(_ nx: Float, _ ny: Float) -> SIMD4<Float> {
            let px = min(max(Int(nx * Float(imageW)), 0), imageW - 1)
            let py = min(max(Int(ny * Float(imageH)), 0), imageH - 1)
            let yv = Float(yPtr[py * yRow + px])
            let cb = Float(cbcrPtr[py / 2 * cbcrRow + (px / 2) * 2]) - 128.0
            let cr = Float(cbcrPtr[py / 2 * cbcrRow + (px / 2) * 2 + 1]) - 128.0

            var r: Float, g: Float, b: Float
            if isFullRange {
                r = yv + 1.402 * cr
                g = yv - 0.344136 * cb - 0.714136 * cr
                b = yv + 1.772 * cb
            } else {
                let yy = (yv - 16.0) * 1.164383
                r = yy + 1.596 * cr
                g = yy - 0.391 * cb - 0.813 * cr
                b = yy + 2.018 * cb
            }
            return SIMD4<Float>(min(max(r / 255.0, 0), 1),
                                min(max(g / 255.0, 0), 1),
                                min(max(b / 255.0, 0), 1),
                                1.0)
        }

        let transform = frame.camera.transform
        let intrinsics = frame.camera.intrinsics
        let fx = intrinsics[0][0]
        let invIntrinsics = simd_inverse(intrinsics)

        // 深度图坐标 -> 彩色图归一化坐标
        let display = frame.displayTransform(for: .portrait,
                                             viewportSize: CGSize(width: depthW, height: depthH))

        let depthPtr = depthBase.assumingMemoryBound(to: Float32.self)
        let confPtr = confBase?.assumingMemoryBound(to: UInt8.self)

        var result: [Splat] = []
        result.reserveCapacity((depthW / max(1, config.stride)) * (depthH / max(1, config.stride)))

        let step = max(1, config.stride)
        var y = 0
        while y < depthH {
            let depthRow = depthPtr + y * (depthRowBytes / MemoryLayout<Float32>.size)
            let confRow = confPtr.map { $0 + y * confRowBytes }
            var x = 0
            while x < depthW {
                let d = depthRow[x]
                if d.isFinite, d > config.minDepth, d < config.maxDepth {
                    let confident = confRow.map { $0[x] >= config.minConfidence } ?? true
                    if confident {
                        let nx = (Float(x) + 0.5) / Float(depthW)
                        let ny = (Float(y) + 0.5) / Float(depthH)

                        let imagePoint = CGPoint(x: CGFloat(nx), y: CGFloat(ny)).applying(display)
                        let iu = Float(imagePoint.x) * Float(imageW)
                        let iv = Float(imagePoint.y) * Float(imageH)

                        // 反投影：图像系 (x 右, y 下, z 前) -> ARKit 相机系 (x 右, y 上, z 后)
                        let ray = invIntrinsics * SIMD3<Float>(iu, iv, 1.0)
                        let camPoint = SIMD3<Float>(ray.x * d, -ray.y * d, -ray.z * d)
                        let world = transform * SIMD4<Float>(camPoint, 1.0)

                        if world.w > 0 {
                            let color = sampleColor(Float(imagePoint.x), Float(imagePoint.y))
                            // 半径约等于该深度下单个像素覆盖的物理尺寸，再做一点膨胀填洞
                            let radius = d / max(fx, 1.0) * config.coverage
                            result.append(Splat(position: SIMD3<Float>(world.x, world.y, world.z),
                                                radius: radius,
                                                color: color))
                        }
                    }
                }
                x += step
            }
            y += step
        }
        return result
    }
}
