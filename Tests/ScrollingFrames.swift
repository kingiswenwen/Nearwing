import CoreVideo
import Darwin
import Foundation

/// Synthetic content only. Reuse one fully rendered page, scrolling four
/// physical rows per frame in the native capture layout. This separates the
/// cost of redrawing the test chart and converting it from real video work.
final class ScrollingFrames {
    private let page: CVPixelBuffer
    private let pool: CVPixelBufferPool
    private let height: Int

    init(width: Int, height: Int, fps: Int, format: OSType) throws {
        guard height >= 4, height.isMultiple(of: 2), width >= 2, width.isMultiple(of: 2) else {
            throw HostIssue.noFrames
        }
        page = try ChartFactory(width: width, height: height, fps: fps, format: format).paint(0)
        self.height = height
        let attributes: [CFString: Any] = [
            kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
            kCVPixelBufferPixelFormatTypeKey: format,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
        ]
        var output: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &output) == kCVReturnSuccess, let output
        else { throw HostIssue.noFrames }
        pool = output
    }
    func paint(_ frame: Int) throws -> CVPixelBuffer {
        var scratch: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &scratch) == kCVReturnSuccess, let image = scratch
        else { throw HostIssue.noFrames }
        CVBufferPropagateAttachments(page, image)
        guard CVPixelBufferLockBaseAddress(page, .readOnly) == kCVReturnSuccess else { throw HostIssue.noFrames }
        defer { CVPixelBufferUnlockBaseAddress(page, .readOnly) }
        guard CVPixelBufferLockBaseAddress(image, []) == kCVReturnSuccess else { throw HostIssue.noFrames }
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        let planes = CVPixelBufferGetPlaneCount(page)
        guard planes == CVPixelBufferGetPlaneCount(image), [0, 2].contains(planes) else { throw HostIssue.noFrames }
        let shift = (frame % height) * 4 % height
        for plane in 0..<max(1, planes) {
            let src =
                planes == 0 ? CVPixelBufferGetBaseAddress(page) : CVPixelBufferGetBaseAddressOfPlane(page, plane)
            let dst =
                planes == 0 ? CVPixelBufferGetBaseAddress(image) : CVPixelBufferGetBaseAddressOfPlane(image, plane)
            let bytes =
                planes == 0 ? CVPixelBufferGetBytesPerRow(page) : CVPixelBufferGetBytesPerRowOfPlane(page, plane)
            let target =
                planes == 0 ? CVPixelBufferGetBytesPerRow(image) : CVPixelBufferGetBytesPerRowOfPlane(image, plane)
            let rows = planes == 0 ? height : CVPixelBufferGetHeightOfPlane(page, plane)
            let offset = plane == 0 ? shift : shift / 2
            guard let src, let dst, bytes == target, offset >= 0, offset < rows else { throw HostIssue.noFrames }
            let body = (rows - offset) * bytes
            memcpy(dst, src.advanced(by: offset * bytes), body)
            if offset > 0 { memcpy(dst.advanced(by: body), src, offset * bytes) }
        }
        return image
    }
}
