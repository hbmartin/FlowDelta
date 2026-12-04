import AppKit
import SnapshotTesting
import XCTest

/// Compares the rendered PNGs without asking AppKit to encode a lazy difference image.
enum ReviewSnapshotPNG {
    @MainActor
    static let strategy = Snapshotting<Data, Data>(
        pathExtension: "png",
        diffing: .diff(toData: { $0 }, fromData: { $0 }, diffV2: { old, new in
            guard let mismatch = mismatch(old, new) else { return nil }
            return (mismatch, [.data(old, name: "reference.png"), .data(new, name: "failure.png")])
        }),
        snapshot: { $0 }
    )

    /// The reference was recorded at two pixels per point, independent of the local display.
    @MainActor
    static func render(_ view: NSView) -> Data? {
        let size = view.bounds.size
        let scale: CGFloat = 2
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width * scale),
            pixelsHigh: Int(size.height * scale),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        bitmap.size = size
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap.representation(using: .png, properties: [:])
    }

    static func mismatch(_ old: Data, _ new: Data) -> String? {
        guard let reference = NSBitmapImageRep(data: old)?.cgImage,
              let snapshot = NSBitmapImageRep(data: new)?.cgImage
        else {
            return "Could not decode one of the review PNGs."
        }
        guard reference.width == snapshot.width, reference.height == snapshot.height else {
            return "Review snapshot size \(snapshot.width)×\(snapshot.height) differs from "
                + "\(reference.width)×\(reference.height)."
        }
        if old == new {
            return nil
        }
        guard let first = pixels(reference), let second = pixels(snapshot) else {
            return "Could not read the review bitmap pixels."
        }
        // The previous snapshot matched when at least 99% of pixels had a Lab color difference of 2 or less.
        let differing = stride(from: 0, to: first.count, by: 4).count { index in
            guard first[index ..< index + 4] != second[index ..< index + 4] else { return false }
            let delta = lab(first, at: index) - lab(second, at: index)
            return delta.x * delta.x + delta.y * delta.y + delta.z * delta.z > 4
        }
        let precision = 1.0 - Double(differing) / Double(reference.width * reference.height)
        return precision >= 0.99 ? nil : "Review snapshot pixel precision is \(precision), expected at least 0.99."
    }

    private static func pixels(_ image: CGImage) -> [UInt8]? {
        let width = image.width
        let height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drew = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drew ? bytes : nil
    }

    private static let linearRGB = (0 ... 255).map { sample in
        let channel = Double(sample) / 255
        return channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
    }

    /// Converts sRGB to CIE Lab (D65) so the difference is measured in perceptual color units.
    private static func lab(_ pixel: [UInt8], at index: Int) -> SIMD3<Double> {
        let red = linearRGB[Int(pixel[index])]
        let green = linearRGB[Int(pixel[index + 1])]
        let blue = linearRGB[Int(pixel[index + 2])]
        func curve(_ value: Double) -> Double {
            value > 216.0 / 24389.0 ? cbrt(value) : (24389.0 / 27.0 * value + 16) / 116
        }
        let lightX = curve((0.4124 * red + 0.3576 * green + 0.1805 * blue) / 0.95047)
        let lightY = curve(0.2126 * red + 0.7152 * green + 0.0722 * blue)
        let lightZ = curve((0.0193 * red + 0.1192 * green + 0.9505 * blue) / 1.08883)
        return SIMD3(116 * lightY - 16, 500 * (lightX - lightY), 200 * (lightY - lightZ))
    }
}

@MainActor
final class ReviewSnapshotPNGTests: XCTestCase {
    func testSnapshotMismatchReturnsADiagnosticWithoutRenderingADifferenceImage() throws {
        let black = try image(red: 0)
        let red = try image(red: 1)
        XCTAssertNil(ReviewSnapshotPNG.mismatch(black, black))
        let failure = try XCTUnwrap(ReviewSnapshotPNG.strategy.diffing.diffV2(black, red))
        XCTAssertTrue(failure.0.contains("pixel precision"))
        XCTAssertEqual(failure.1.count, 2)
    }

    private func image(red: CGFloat) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: 8,
            height: 8,
            bitsPerComponent: 8,
            bytesPerRow: 32,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: red, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let bitmap = try NSBitmapImageRep(cgImage: XCTUnwrap(context.makeImage()))
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }
}
