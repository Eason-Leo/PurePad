import AppKit
import CoreGraphics
import Foundation

/// Pre-rasterizes app icons into Retina CGImages so CALayer grid tiles render at 120Hz with zero AppKit overhead.
final class IconCache: @unchecked Sendable {
    private let lock = NSLock()
    private var cache: [String: CGImage] = [:]
    private let pixelSize: Int

    init(pixelSize: Int = 256) {
        self.pixelSize = pixelSize
    }

    func cachedIcon(for item: AppItem) -> CGImage? {
        lock.withLock {
            cache[item.id]
        }
    }

    /// Synchronously returns a cached CGImage, rendering on-demand if not yet cached.
    func icon(for item: AppItem) -> CGImage? {
        if let existing = cachedIcon(for: item) {
            return existing
        }
        guard let rendered = Self.renderIcon(atPath: item.path, pixelSize: pixelSize) else {
            return nil
        }
        lock.withLock {
            cache[item.id] = rendered
        }
        return rendered
    }

    /// Removes cached icons for apps that are no longer installed.
    func evict(keepingValidIDs validIDs: Set<String>) {
        lock.withLock {
            cache = cache.filter { validIDs.contains($0.key) }
        }
    }

    /// Preloads missing icons in the background WITHOUT evicting already-cached icons.
    func preload(items: [AppItem]) async {
        let missing: [AppItem] = lock.withLock {
            items.filter { cache[$0.id] == nil }
        }

        guard !missing.isEmpty else { return }

        let targetSize = pixelSize
        let renderedPairs: [(String, CGImage)] = await Task.detached(priority: .userInitiated) {
            var pairs: [(String, CGImage)] = []
            pairs.reserveCapacity(missing.count)
            for item in missing {
                if let img = Self.renderIcon(atPath: item.path, pixelSize: targetSize) {
                    pairs.append((item.id, img))
                }
            }
            return pairs
        }.value

        lock.withLock {
            for (id, img) in renderedPairs {
                cache[id] = img
            }
        }
    }

    private static func resolveIconTargetPath(for path: String) -> String {
        let url = URL(fileURLWithPath: path)
        // Resolve Finder Aliases first (removes the bottom-left curved alias arrow badge), then POSIX symlinks.
        if let aliasResolved = try? URL(resolvingAliasFileAt: url, options: [.withoutUI, .withoutMounting]) {
            return aliasResolved.resolvingSymlinksInPath().path
        }
        return url.resolvingSymlinksInPath().path
    }

    private static func renderIcon(atPath path: String, pixelSize: Int) -> CGImage? {
        let targetPath = resolveIconTargetPath(for: path)
        let nsIcon = NSWorkspace.shared.icon(forFile: targetPath)
        nsIcon.size = NSSize(width: pixelSize, height: pixelSize)

        var proposedRect = NSRect(x: 0, y: 0, width: pixelSize, height: pixelSize)
        guard let sourceCG = nsIcon.cgImage(forProposedRect: &proposedRect, context: nil, hints: [
            .interpolation: NSImageInterpolation.high.rawValue
        ]) else {
            return nil
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

        guard let ctx = CGContext(
            data: nil,
            width: pixelSize,
            height: pixelSize,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return sourceCG
        }

        ctx.interpolationQuality = .high
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.draw(sourceCG, in: CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize))

        return ctx.makeImage() ?? sourceCG
    }
}
