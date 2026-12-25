import SwiftUI
import CryptoKit

/// 轻量只读头像缓存（静态小图 <= 512 KB，SHA-256 去重，内存缓存避免重复读盘，提取失败时绝不删除旧缓存）。
enum SpaceAvatarCache {
    static let maxBytes = 512 * 1024
    private static let lock = NSLock()
    nonisolated(unsafe) private static var memory: [UUID: UIImage] = [:]

    private static var cacheDir: URL? {
        guard let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = base.appendingPathComponent("space_avatars", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private static func fileURL(for spaceID: UUID) -> URL? {
        cacheDir?.appendingPathComponent("\(spaceID.uuidString).img")
    }

    private static func hashURL(for spaceID: UUID) -> URL? {
        cacheDir?.appendingPathComponent("\(spaceID.uuidString).sha256")
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func load(for spaceID: UUID) -> UIImage? {
        lock.lock()
        if let hit = memory[spaceID] {
            lock.unlock()
            return hit
        }
        lock.unlock()
        guard let url = fileURL(for: spaceID),
              let data = try? Data(contentsOf: url),
              !data.isEmpty,
              data.count <= maxBytes,
              let img = UIImage(data: data) else { return nil }
        lock.lock()
        memory[spaceID] = img
        lock.unlock()
        return img
    }

    @discardableResult
    static func saveIfChanged(_ data: Data, for spaceID: UUID) -> Bool {
        guard !data.isEmpty, data.count <= maxBytes, let img = UIImage(data: data) else { return false }
        guard let imgURL = fileURL(for: spaceID), let hURL = hashURL(for: spaceID) else { return false }
        let digest = sha256Hex(data)
        if let existing = try? String(contentsOf: hURL, encoding: .utf8),
           existing.trimmingCharacters(in: .whitespacesAndNewlines) == digest,
           FileManager.default.fileExists(atPath: imgURL.path) {
            return false
        }
        do {
            try data.write(to: imgURL, options: .atomic)
            try digest.write(to: hURL, atomically: true, encoding: .utf8)
            lock.lock()
            memory[spaceID] = img
            lock.unlock()
            return true
        } catch {
            return false
        }
    }
}

/// 空间头像：用户手动导入的图片 > 站点只读缓存头像 > 笑脸 emoji。
struct SpaceAvatarView: View {
    let space: Space
    var size: CGFloat = 44

    var body: some View {
        Group {
            if let data = space.avatarImageData, let uiImage = UIImage(data: data) {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFill()
            } else if let cached = SpaceAvatarCache.load(for: space.id) {
                Image(uiImage: cached)
                    .resizable()
                    .scaledToFill()
            } else {
                Text(space.emoji)
                    .font(.system(size: size * 0.5))
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}
