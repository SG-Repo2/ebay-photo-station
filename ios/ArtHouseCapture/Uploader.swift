import Foundation
import UIKit

/// Talks to server/intake.py. Same API the Pi client will use.
struct Uploader {
    let settings: IntakeSettings

    /// Uploads one item session. Photos are downscaled to max 2048px, JPEG 0.85 —
    /// plenty for eBay (1600px recommended) and fast on LAN.
    func uploadSession(photos: [String: UIImage], note: String, itemType: String = "memorabilia") async throws -> String {
        let api = StationAPI(settings: settings)
        let create = try await api.request("POST", "sessions",
            body: JSONSerialization.data(withJSONObject: ["source": "iphone", "note": note, "item_type": itemType]))
        let id = (try JSONSerialization.jsonObject(with: create) as? [String: Any])?["id"] as? String ?? ""
        guard !id.isEmpty else { throw URLError(.cannotParseResponse) }

        for (slot, image) in photos {
            guard let jpeg = image.resized(maxDimension: 2048).jpegData(compressionQuality: 0.85) else { continue }
            _ = try await api.request("PUT", "sessions/\(id)/photos/\(slot)",
                                  body: jpeg, contentType: "image/jpeg")
        }
        _ = try await api.request("POST", "sessions/\(id)/complete", body: Data("{}".utf8))
        return id
    }
}

extension UIImage {
    func resized(maxDimension: CGFloat) -> UIImage {
        let longest = max(size.width, size.height)
        guard longest > maxDimension else { return self }
        let scale = maxDimension / longest
        let newSize = CGSize(width: size.width * scale, height: size.height * scale)
        return UIGraphicsImageRenderer(size: newSize).image { _ in
            draw(in: CGRect(origin: .zero, size: newSize))
        }
    }
}
