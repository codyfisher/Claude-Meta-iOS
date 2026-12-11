import UIKit

enum ImageUtil {
  /// Shrinks a glasses photo so its long edge is at most `maxEdge` points and re-encodes it
  /// as JPEG. Drawing through UIImage applies the EXIF orientation, so the result is upright.
  /// Smaller images upload faster and cost fewer tokens; 1568 px is where Claude stops
  /// benefiting from extra resolution.
  static func prepareForClaude(_ data: Data, maxEdge: CGFloat = 1568) -> Data {
    guard let image = UIImage(data: data) else { return data }
    let size = image.size
    let scale = min(1, maxEdge / max(size.width, size.height))
    let target = CGSize(width: floor(size.width * scale), height: floor(size.height * scale))
    let format = UIGraphicsImageRendererFormat.default()
    format.scale = 1
    let rendered = UIGraphicsImageRenderer(size: target, format: format).image { _ in
      image.draw(in: CGRect(origin: .zero, size: target))
    }
    return rendered.jpegData(compressionQuality: 0.8) ?? data
  }
}
