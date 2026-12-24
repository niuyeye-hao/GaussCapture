import Foundation
import Metal
import simd

/// 单个泼溅点（GPU 实例）。
/// 内存布局必须与 Shaders.metal 中的 SplatGPU 完全一致：48 字节。
///   offset 0  : position (float3, 16 字节对齐)
///   offset 16 : radius   (float)
///   offset 32 : color    (float4, 16 字节对齐)
struct Splat {
    var position: SIMD3<Float>
    var radius: Float
    var color: SIMD4<Float>
}

/// 点云容器：用一块 MTLBuffer 连续存放泼溅点，带体素去重与容量上限。
/// 写入在后台队列，读取（渲染/导出）在主线程，用锁保护。
final class PointCloudStore {

    private let device: MTLDevice
    private let capacity: Int
    private let voxelSize: Float

    private(set) var buffer: MTLBuffer
    private(set) var count: Int = 0

    private let lock = NSLock()
    private var occupied: Set<Int64> = []

    init(device: MTLDevice, capacity: Int = 400_000, voxelSize: Float = 0.01) {
        self.device = device
        self.capacity = capacity
        self.voxelSize = voxelSize
        let length = capacity * MemoryLayout<Splat>.stride
        self.buffer = device.makeBuffer(length: length, options: .storageModeShared)!
    }

    /// 追加点。会先做体素去重，避免同一位置反复堆叠。
    func append(_ newPoints: [Splat]) {
        guard !newPoints.isEmpty else { return }

        var filtered: [Splat] = []
        filtered.reserveCapacity(newPoints.count)
        for p in newPoints where occupied.insert(voxelKey(p.position)).inserted {
            filtered.append(p)
        }
        guard !filtered.isEmpty else { return }

        lock.lock()
        if count + filtered.count > capacity {
            compactLocked(keepFraction: 0.7)
        }
        let ptr = buffer.contents().bindMemory(to: Splat.self, capacity: capacity)
        let start = count
        let n = min(filtered.count, capacity - count)
        if n > 0 {
            filtered.withUnsafeBufferPointer { src in
                (ptr + start).update(from: src.baseAddress!, count: n)
            }
            count += n
            buffer.didModifyRange((start * MemoryLayout<Splat>.stride)
                                  ..< ((start + n) * MemoryLayout<Splat>.stride))
        }
        lock.unlock()
    }

    /// 渲染用：拿到当前缓冲与有效点数。
    func snapshot() -> (MTLBuffer, Int) {
        lock.lock(); defer { lock.unlock() }
        return (buffer, count)
    }

    var pointCount: Int {
        lock.lock(); defer { lock.unlock() }
        return count
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        count = 0
        occupied.removeAll(keepingCapacity: true)
    }

    // MARK: - 内部

    /// 容量满时丢弃最旧的一部分点：分配新缓冲拷贝尾部，避免 GPU 正在读的旧缓冲被就地覆盖。
    private func compactLocked(keepFraction: Float) {
        let keep = Int(Float(count) * keepFraction)
        let drop = count - keep
        guard drop > 0, keep > 0 else { return }

        let length = capacity * MemoryLayout<Splat>.stride
        guard let newBuffer = device.makeBuffer(length: length, options: .storageModeShared) else { return }

        let oldPtr = buffer.contents().bindMemory(to: Splat.self, capacity: capacity)
        let newPtr = newBuffer.contents().bindMemory(to: Splat.self, capacity: capacity)
        newPtr.update(from: oldPtr + drop, count: keep)

        buffer = newBuffer
        count = keep

        occupied.removeAll(keepingCapacity: true)
        for i in 0..<keep {
            occupied.insert(voxelKey(newPtr[i].position))
        }
    }

    private func voxelKey(_ p: SIMD3<Float>) -> Int64 {
        let x = Int64(floorf(p.x / voxelSize))
        let y = Int64(floorf(p.y / voxelSize))
        let z = Int64(floorf(p.z / voxelSize))
        // 各 21 bit 有符号网格坐标
        return ((x & 0x1FFFFF) << 42) | ((y & 0x1FFFFF) << 21) | (z & 0x1FFFFF)
    }
}
