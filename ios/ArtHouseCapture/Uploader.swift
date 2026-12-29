import Foundation
import UIKit

/// Talks to server/intake.py. Same API the Pi client will use.
struct Uploader {
    var baseURL: URL
    var token: String = ""

    private func request(_ method: String, _ path: String,
                         body: Data? = nil, contentType: String = "application/json") async throws -> Data {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = method
        req.httpBody = body
        req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        if !token.isEmpty { req.setValue(token, forHTTPHeaderField: "X-Intake-Token") }
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    /// Uploads one item session. Photos are downscaled to max 2048px, JPEG 0.85 —
    /// plenty for eBay (1600px recommended) and fast on LAN.
    func uploadSession(photos: [String: UIImage], note: String, itemType: String = "memorabilia") async throws -> String {
        let create = try await request("POST", "sessions",
            body: JSONSerialization.data(withJSONObject: ["source": "iphone", "note": note, "item_type": itemType]))
        let id = (try JSONSerialization.jsonObject(with: create) as? [String: Any])?["id"] as? String ?? ""
        guard !id.isEmpty else { throw URLError(.cannotParseResponse) }

        for (slot, image) in photos {
            guard let jpeg = image.resized(maxDimension: 2048).jpegData(compressionQuality: 0.85) else { continue }
            _ = try await request("PUT", "sessions/\(id)/photos/\(slot)",
                                  body: jpeg, contentType: "image/jpeg")
        }
        _ = try await request("POST", "sessions/\(id)/complete", body: Data("{}".utf8))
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
