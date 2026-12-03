import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum DemoJPEG {
    static func bytes(seed: UInt8, count: Int) throws -> Data {
        guard let context = CGContext(data: nil, width: 900, height: 600, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw CameraError.simulatedFailure
        }
        let offset = CGFloat(seed % 3) * 0.045
        context.setFillColor(red: 0.10, green: 0.25 + offset, blue: 0.40, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 900, height: 600))
        context.setFillColor(red: 0.98, green: 0.75, blue: 0.39, alpha: 1)
        context.fillEllipse(in: CGRect(x: 600, y: 320, width: 140, height: 140))
        context.setFillColor(red: 0.26, green: 0.51, blue: 0.49, alpha: 1)
        context.move(to: CGPoint(x: 0, y: 70))
        context.addLines(between: [CGPoint(x: 250, y: 455), CGPoint(x: 540, y: 130),
                                   CGPoint(x: 670, y: 286), CGPoint(x: 900, y: 83), CGPoint(x: 900, y: 0), .zero])
        context.closePath()
        context.fillPath()
        guard let image = context.makeImage() else { throw CameraError.simulatedFailure }
        let storage = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(storage, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw CameraError.simulatedFailure
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination), count - storage.length >= 4 else {
            throw CameraError.simulatedFailure
        }

        // Standard JPEG comment segments make the fixture exercise several progress callbacks.
        let jpeg = storage as Data
        var result = Data(jpeg.prefix(2))
        var slack = count - jpeg.count
        while slack > 0 {
            var segment = min(slack, 65_536)
            if (1...3).contains(slack - segment) { segment -= 4 }
            let length = segment - 2
            result.append(contentsOf: [0xff, 0xfe, UInt8(length >> 8), UInt8(length & 255)])
            result.append(Data(repeating: seed, count: segment - 4))
            slack -= segment
        }
        result.append(jpeg.dropFirst(2))
        return result
    }
}
