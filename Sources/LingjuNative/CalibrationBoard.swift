import CoreText
import CoreVideo
import Foundation

/// In-app test pattern. Only committed text from the dedicated field is shown.
struct CalibrationBoard: Sendable {
    let dimensions: CGSize
    private(set) var target: CGPoint
    private(set) var text = ""
    private(set) var dragging = false

    init(dimensions: CGSize = CGSize(width: 1280, height: 720)) {
        self.dimensions = dimensions
        self.target = CGPoint(x: dimensions.width * 0.68, y: dimensions.height * 0.52)
    }

    mutating func release() { dragging = false }

    mutating func receive(_ input: DeskPacket, enabled: Bool) throws {
        guard enabled else { release(); return }
        for event in try DeskPacket.unpack(input.encoded()) {
            switch event {
            case let .pointer(mask, x, y):
                if mask == 9 { dragging = true }
                if dragging && [0, 9, 10].contains(mask) {
                    target.x = min(dimensions.width - 1, max(0, CGFloat(x)))
                    target.y = min(dimensions.height - 1, max(0, CGFloat(y)))
                }
                if mask == 10 { release() }
            case .text(let value): text = String((text + value).suffix(34))
            case .backspace: if !text.isEmpty { text.removeLast() }
            case .enter: text = ""
            case .video: throw MediaFailure.invalidPacket
            }
        }
    }

    enum NetworkTest: Sendable { case address, directory }
    func paint(_ buffer: CVPixelBuffer, time: Double, networkTest: NetworkTest? = nil) throws {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
            throw MediaFailure.invalidDimensions
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let space = CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let address = CVPixelBufferGetBaseAddress(buffer),
              let ctx = CGContext(data: address, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: space, bitmapInfo: info)
        else { throw MediaFailure.invalidDimensions }
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: CGFloat(width) / 1280, y: -CGFloat(height) / 720)
        func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
            CGColor(red: r, green: g, blue: b, alpha: a)
        }
        let white = color(0.97, 0.99, 1), muted = color(0.61, 0.72, 0.87)
        let cyan = color(0.2, 0.92, 0.88)
        func label(_ string: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat,
                   _ ink: CGColor, _ font: String = "PingFangSC-Medium") {
            let attrs: [NSAttributedString.Key: Any] = [
                .init(kCTFontAttributeName as String): CTFontCreateWithName(font as CFString, size, nil),
                .init(kCTForegroundColorAttributeName as String): ink
            ]
            ctx.saveGState()
            ctx.translateBy(x: x, y: y)
            ctx.scaleBy(x: 1, y: -1)
            ctx.textMatrix = .identity
            ctx.textPosition = .zero
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attrs)), ctx)
            ctx.restoreGState()
        }
        ctx.setFillColor(color(0.035, 0.075, 0.15))
        ctx.fill(CGRect(x: 0, y: 0, width: 1280, height: 720))
        ctx.setStrokeColor(color(0.45, 0.67, 1, 0.12))
        ctx.setLineWidth(1)
        for x in stride(from: 0, through: 1280, by: 64) {
            ctx.move(to: CGPoint(x: x, y: 0)); ctx.addLine(to: CGPoint(x: x, y: 720))
        }
        for y in stride(from: 0, through: 720, by: 64) {
            ctx.move(to: CGPoint(x: 0, y: y)); ctx.addLine(to: CGPoint(x: 1280, y: y))
        }
        ctx.strokePath()
        if let networkTest {
            label(networkTest == .directory ? "NEARWING   /   ID TEST" : "NEARWING   /   DIRECT", 62, 66, 18, cyan, "Menlo-Bold")
            label("已收到加密测试图", 60, 134, 46, white, "PingFangSC-Semibold")
            label("对方 Mac 只发送了这张静态图片，没有共享桌面或开放键鼠。", 62, 180, 23, muted)
        } else {
            label("NEARWING   /   LOCAL", 62, 66, 18, cyan, "Menlo-Bold")
            label("画面与输入测试", 60, 134, 46, white, "PingFangSC-Semibold")
            label("拖动画面中的光点，检查移动是否跟手", 62, 180, 23, muted)
        }
        let swatches = [color(0.98,0.32,0.39), color(1,0.71,0.31), color(0.55,0.89,0.37),
                        cyan, color(0.28,0.59,1), color(0.65,0.51,1), white]
        for (index, shade) in swatches.enumerated() {
            ctx.setFillColor(shade)
            ctx.fill(CGRect(x: 951 + 39 * index, y: 57, width: 34, height: 48))
        }
        for index in 0..<53 {
            ctx.setFillColor(index % 2 == 0 ? white : color(0,0,0))
            ctx.fill(CGRect(x: 951 + index * 5, y: 116, width: 5, height: 18))
        }
        let center = CGPoint(x: target.x * 1280 / dimensions.width, y: target.y * 720 / dimensions.height)
        for i in 0..<14 {
            let offset = Double(i) / 13
            ctx.setLineWidth(i == 0 ? 3.5 : 1.35)
            ctx.setStrokeColor(color(0.16 + 0.33 * offset, 0.94 - 0.55 * offset, 1, i == 0 ? 1 : 0.66))
            for x in stride(from: 0, through: 1280, by: 5) {
                let delta = Double(x) - center.x
                let wave = sin(delta / 116 + time * 1.6 + offset * 2.7)
                let taper = 1 - exp(-abs(delta) / 150)
                let y = center.y * (1 - taper) + (380 + wave * 105 + offset * 52) * taper
                let point = CGPoint(x: Double(x), y: y)
                if x == 0 { ctx.move(to: point) } else { ctx.addLine(to: point) }
            }
            ctx.strokePath()
        }
        for radius in [CGFloat(25 + 8 * sin(time * 4)), 14, 7] {
            ctx.setFillColor(radius > 15 ? color(0.2, 0.92, 0.88, 0.22) : (radius > 8 ? cyan : white))
            ctx.fillEllipse(in: CGRect(x: center.x - radius, y: center.y - radius,
                                        width: radius * 2, height: radius * 2))
        }
        if let networkTest {
            label(networkTest == .directory ? "临时 ID  ·  仅本次连接" : "主机身份与直连密码均已验证", 62, 620, 25, white)
            label("点击「断开」结束验证，对方将停止本次监听。", 62, 664, 20, muted)
            label("\(width) × \(height)", 998, 646, 29, white, "Menlo")
            return
        }
        label(text.isEmpty ? "中文清晰度  ·  AaBb 0123  { } [ ]" : text, 62, 620, 25, white)
        label("X \(Int(target.x))   Y \(Int(target.y))", 62, 667, 19, muted, "Menlo")
        label(String(format: "%05.1f s", time), 1064, 655, 30, white, "Menlo")
    }
}
