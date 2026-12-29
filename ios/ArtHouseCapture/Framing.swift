import Foundation
import ImageIO
import UniformTypeIdentifiers

// Coordinates are fractions of the upright photo, independent of screen letterboxing.
struct Framing: Codable, Equatable {
    enum Edge: String, Codable, CaseIterable { case left, right, top, bottom }
    var left: CGFloat = 0.12
    var right: CGFloat = 0.88
    var top: CGFloat = 0.10
    var bottom: CGFloat = 0.90
    var margin: CGFloat = 0.02
    var edge = Edge.right
    var exclusion: CGFloat = 0.09
    var zoom: CGFloat = 1
    var focus = CGPoint(x: 0.5, y: 0.5)
    var calibratedAngle: CGFloat?

    static func preset(_ kind: String) -> Self {
        kind == "baseball_card" ? Self(left: 0.16, right: 0.84, top: 0.14, bottom: 0.86, zoom: 1.5) : Self()
    }

    static func load(_ kind: String, from defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: "framing.v1." + kind),
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return preset(kind) }
        return value.normalized
    }

    func save(_ kind: String, to defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(normalized), forKey: "framing.v1." + kind)
    }

    var normalized: Self {
        var f = self
        f.left = min(0.85, max(0, left))
        f.top = min(0.85, max(0, top))
        f.right = min(1, max(f.left + 0.15, right))
        f.bottom = min(1, max(f.top + 0.15, bottom))
        f.margin = min(0.1, max(0, margin))
        f.exclusion = min(0.85, max(0, exclusion))
        f.focus = CGPoint(x: min(1, max(0, focus.x)), y: min(1, max(0, focus.y)))
        return f
    }

    func zoom(in range: ClosedRange<CGFloat>) -> CGFloat {
        max(range.lowerBound, min(zoom, range.upperBound))
    }

    var guide: CGRect { CGRect(x: left, y: top, width: right-left, height: bottom-top) }
    var crop: CGRect { guide.insetBy(dx: guide.width * margin, dy: guide.height * margin) }
    var excluded: CGRect {
        switch edge {
        case .left: return CGRect(x: 0, y: 0, width: exclusion, height: 1)
        case .right: return CGRect(x: 1-exclusion, y: 0, width: exclusion, height: 1)
        case .top: return CGRect(x: 0, y: 0, width: 1, height: exclusion)
        case .bottom: return CGRect(x: 0, y: 1-exclusion, width: 1, height: exclusion)
        }
    }
    var overlap: Bool { exclusion > 0 && !crop.intersection(excluded).isEmpty }

    func pixels(width: Int, height: Int) -> CGRect {
        let rect = normalized.crop
        let x = ceil(rect.minX * CGFloat(width)), y = ceil(rect.minY * CGFloat(height))
        return CGRect(x: x, y: y, width: floor(rect.maxX * CGFloat(width)) - x,
                      height: floor(rect.maxY * CGFloat(height)) - y)
    }

    // Apply EXIF rotation before cropping. Encode only the pixels, with no source metadata.
    func listing(_ original: Data) throws -> Data {
        guard let source = CGImageSourceCreateWithData(original as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int else { throw FramingError.crop }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: max(width, height)]
        let output = NSMutableData()
        guard let upright = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let image = upright.cropping(to: pixels(width: upright.width, height: upright.height)),
              let dest = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw FramingError.crop }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw FramingError.crop }
        return output as Data
    }
}

enum FramingError: LocalizedError {
    case crop
    var errorDescription: String? { "Crop failed. Original retained. Cancel the command or select another slot, then retake." }
}
