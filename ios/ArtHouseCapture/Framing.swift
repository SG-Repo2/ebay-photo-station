import Foundation
import ImageIO
import UniformTypeIdentifiers

enum FramingProfile: String, Codable, CaseIterable {
    case card
    case portrait = "memorabilia_portrait"
    case landscape = "memorabilia_landscape"

    var title: String {
        switch self {
        case .card: return "Card"
        case .portrait: return "Memorabilia Portrait"
        case .landscape: return "Memorabilia Landscape"
        }
    }

    static func preferred(for type: String, defaults: UserDefaults = .standard) -> Self {
        if type == "baseball_card" { return .card }
        return defaults.string(forKey: "lastMediaProfile") == landscape.rawValue ? .landscape : .portrait
    }
}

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

    static func preset(_ kind: FramingProfile) -> Self {
        switch kind {
        case .card: return Self(left: 0.16, right: 0.84, top: 0.14, bottom: 0.86, zoom: 1.5)
        case .portrait: return Self()
        case .landscape: return Self(left: 0.10, right: 0.90, top: 0.23, bottom: 0.67, edge: .bottom, exclusion: 0.30)
        }
    }

    static func load(_ kind: FramingProfile, from defaults: UserDefaults = .standard) -> Self {
        let key = "framing.v2." + kind.rawValue
        if let data = defaults.data(forKey: key),
           let value = try? JSONDecoder().decode(Self.self, from: data) { return value.normalized }
        let legacy = kind == .card ? "baseball_card" : "memorabilia"
        guard kind != .landscape, let data = defaults.data(forKey: "framing.v1." + legacy),
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return preset(kind) }
        defaults.set(data, forKey: key)
        return value.normalized
    }

    func save(_ kind: FramingProfile, to defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(normalized), forKey: "framing.v2." + kind.rawValue)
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

// Desktop coordinates are fractions of the upright preview. The back camera's
// point of interest stays in native landscape coordinates.
struct CameraPatch: Codable, Equatable {
    var mode: String?
    var framing_profile: FramingProfile?
    var zoom_factor: CGFloat?
    var guide_rect: [CGFloat]?
    var inset: CGFloat?
    var exclusion_edge: Framing.Edge?
    var exclusion_width: CGFloat?
    var focus_point: [CGFloat]?
    var lock_focus_exposure: Bool?
    var action: String?

    static func sensorPoint(_ point: CGPoint, angle: CGFloat) -> CGPoint {
        switch angle {
        case 90: return CGPoint(x: point.y, y: 1-point.x)
        case 180: return CGPoint(x: 1-point.x, y: 1-point.y)
        case 270: return CGPoint(x: 1-point.y, y: point.x)
        default: return point
        }
    }

    func updated(_ current: Framing, kind: FramingProfile, angle: CGFloat,
                 range: ClosedRange<CGFloat>) throws -> Framing {
        if action == "reset" { return .preset(kind) }
        var p = current
        if let zoom_factor { p.zoom = zoom_factor; p.zoom = p.zoom(in: range) }
        if let guide_rect {
            guard guide_rect.count == 4 else { throw StationError.invalid }
            (p.left,p.top,p.right,p.bottom) = (guide_rect[0],guide_rect[1],guide_rect[2],guide_rect[3])
        }
        if let inset { p.margin = inset }
        if let exclusion_edge { p.edge = exclusion_edge }
        if let exclusion_width { p.exclusion = exclusion_width }
        if let focus_point {
            guard focus_point.count == 2 else { throw StationError.invalid }
            p.focus = Self.sensorPoint(CGPoint(x: focus_point[0], y: focus_point[1]), angle: angle)
        }
        if p != current { p.calibratedAngle = nil }
        return p.normalized
    }
}
