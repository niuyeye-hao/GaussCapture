import Foundation
import ARKit
import CoreImage
import UIKit
import simd

/// 导出 3DGS 训练数据集：
///   images/*.jpg          原始彩色帧（与 transforms.json 的位姿严格对应）
///   transforms.json       nerfstudio / gsplat 可直接读取的位姿与内参
///   sparse/points.ply     LiDAR 融合出的彩色点云（可作为初始化点）
final class DatasetExporter {

    struct FrameRecord {
        var file: String
        var transform: simd_float4x4
        var intrinsics: simd_float3x3
        var width: Int
        var height: Int
    }

    private let queue = DispatchQueue(label: "com.gausscapture.export", qos: .utility)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let lock = NSLock()

    private(set) var sessionURL: URL = FileManager.default.temporaryDirectory
    private var records: [FrameRecord] = []
    private var counter = 0

    var keyframeCount: Int {
        lock.lock(); defer { lock.unlock() }
        return records.count
    }

    // MARK: - 会话

    @discardableResult
    func beginNewSession() -> URL {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let root = docs.appendingPathComponent("GaussCapture", isDirectory: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let url = root.appendingPathComponent(formatter.string(from: Date()), isDirectory: true)
        try? fm.createDirectory(at: url.appendingPathComponent("images", isDirectory: true),
                                withIntermediateDirectories: true)
        try? fm.createDirectory(at: url.appendingPathComponent("sparse", isDirectory: true),
                                withIntermediateDirectories: true)

        lock.lock()
        sessionURL = url
        records.removeAll()
        counter = 0
        lock.unlock()
        return url
    }

    // MARK: - 采集

    /// 记录一帧关键帧（在 ARKit 回调线程调用，编码放到后台队列）。
    func addKeyframe(frame: ARFrame) {
        let pixelBuffer = frame.capturedImage   // 闭包持有会 retain，ARKit 会分配新缓冲
        let camera = frame.camera
        let transform = camera.transform
        let intrinsics = camera.intrinsics
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)

        lock.lock()
        counter += 1
        let index = counter
        lock.unlock()
        let fileName = String(format: "images/%05d.jpg", index)

        let record = FrameRecord(file: fileName,
                                 transform: transform,
                                 intrinsics: intrinsics,
                                 width: width,
                                 height: height)

        queue.async { [weak self] in
            guard let self else { return }
            let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
            guard let data = self.ciContext.jpegRepresentation(of: ciImage,
                                                               colorSpace: CGColorSpaceCreateDeviceRGB(),
                                                               options: [.compressionQuality: 0.9]) else { return }
            let fileURL = self.sessionURL.appendingPathComponent(fileName)
            guard (try? data.write(to: fileURL)) != nil else { return }
            self.lock.lock()
            self.records.append(record)
            self.lock.unlock()
        }
    }

    // MARK: - 收尾导出

    /// 写出 transforms.json 与 sparse/points.ply，返回数据集目录。
    @discardableResult
    func finish(store: PointCloudStore) -> URL? {
        queue.sync {}

        lock.lock()
        let snapshotRecords = records
        let url = sessionURL
        lock.unlock()

        guard !snapshotRecords.isEmpty else { return nil }

        writeTransforms(snapshotRecords, to: url.appendingPathComponent("transforms.json"))
        writePLY(store: store, to: url.appendingPathComponent("sparse/points.ply"))
        return url
    }

    private func writeTransforms(_ records: [FrameRecord], to url: URL) {
        guard let first = records.first else { return }

        let fx = Double(first.intrinsics[0][0])
        let fy = Double(first.intrinsics[1][1])
        let cx = Double(first.intrinsics[0][2])
        let cy = Double(first.intrinsics[1][2])

        var frames: [[String: Any]] = []
        for record in records {
            let m = record.transform
            // simd_float4x4 是列主序，JSON 需要行主序
            let rows: [[Double]] = (0..<4).map { row in
                (0..<4).map { column in Double(m[column][row]) }
            }
            frames.append([
                "file_path": record.file,
                "transform_matrix": rows,
                "fl_x": Double(record.intrinsics[0][0]),
                "fl_y": Double(record.intrinsics[1][1]),
                "cx": Double(record.intrinsics[0][2]),
                "cy": Double(record.intrinsics[1][2]),
                "w": record.width,
                "h": record.height
            ])
        }

        let root: [String: Any] = [
            "camera_model": "PINHOLE",
            "fl_x": fx,
            "fl_y": fy,
            "cx": cx,
            "cy": cy,
            "w": first.width,
            "h": first.height,
            "frames": frames
        ]

        if let data = try? JSONSerialization.data(withJSONObject: root,
                                                  options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: url)
        }
    }

    private func writePLY(store: PointCloudStore, to url: URL) {
        let (buffer, count) = store.snapshot()
        guard count > 0 else { return }

        let header = """
        ply
        format binary_little_endian 1.0
        element vertex \(count)
        property float x
        property float y
        property float z
        property uchar red
        property uchar green
        property uchar blue
        end_header\n

        """

        var data = Data(header.utf8)
        data.reserveCapacity(header.utf8.count + count * 15)

        let ptr = buffer.contents().bindMemory(to: Splat.self, capacity: count)
        var px = [UInt8](repeating: 0, count: 15)
        for i in 0..<count {
            let splat = ptr[i]
            withUnsafeBytes(of: splat.position) { raw in
                px.replaceSubrange(0..<12, with: raw.prefix(12))
            }
            px[12] = UInt8(min(max(splat.color.x, 0), 1) * 255)
            px[13] = UInt8(min(max(splat.color.y, 0), 1) * 255)
            px[14] = UInt8(min(max(splat.color.z, 0), 1) * 255)
            data.append(contentsOf: px)
        }

        try? data.write(to: url)
    }
}
