import AppKit
import AVFoundation
import CoreImage
import Foundation
import ImageIO

/// Reads the current desktop wallpaper, renders a high-quality Core Image Gaussian blur once,
/// and caches the resulting CGImage so opening Launchpad and scrolling cost zero GPU blur overhead.
final class WallpaperManager: @unchecked Sendable {
    private struct CacheKey: Hashable {
        let displayID: CGDirectDisplayID
        let urlPath: String
        let aspectBucket: Int
    }

    private let lock = NSLock()
    private var cache: [CacheKey: CGImage] = [:]
    private let ciContext: CIContext

    init() {
        self.ciContext = CIContext(options: [
            .workingColorSpace: CGColorSpaceCreateDeviceRGB(),
            .useSoftwareRenderer: false
        ])
    }

    @MainActor
    func currentScreenCacheInfo(for screen: NSScreen) -> (displayID: CGDirectDisplayID, url: URL?, size: CGSize) {
        let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) } ?? CGMainDisplayID()
        let url = NSWorkspace.shared.desktopImageURL(for: screen)
        return (displayID, url, screen.frame.size)
    }

    func cachedWallpaper(displayID: CGDirectDisplayID, url: URL?, size: CGSize) -> CGImage? {
        guard let url, !Self.isSystemPlaceholderURL(url) else { return nil }
        let key = makeKey(displayID: displayID, url: url, size: size)
        return lock.withLock {
            cache[key]
        }
    }

    func invalidateAll() {
        lock.withLock {
            cache.removeAll()
        }
    }

    /// Loads, blurs, and caches the wallpaper image on a background task.
    /// Returns `nil` when macOS reports its generic dynamic-wallpaper placeholder (`DefaultDesktop.heic`),
    /// signaling the UI to fall back to live `.fullScreenUI` behind-window blur of the real desktop.
    func blurredWallpaper(displayID: CGDirectDisplayID, url: URL?, size: CGSize) async -> CGImage? {
        guard let url, !Self.isSystemPlaceholderURL(url) else { return nil }
        let key = makeKey(displayID: displayID, url: url, size: size)

        if let existing = cachedWallpaper(displayID: displayID, url: url, size: size) {
            return existing
        }

        let targetSize = size
        let context = self.ciContext
        let rendered: CGImage? = await Task.detached(priority: .userInitiated) {
            await Self.renderBlurredImage(from: url, targetAspectSize: targetSize, ciContext: context)
        }.value

        if let rendered {
            lock.withLock {
                cache[key] = rendered
            }
        }
        return rendered
    }

    /// On macOS 14/15/26/27, `desktopImageURL(for:)` returns `DefaultDesktop.heic` whenever a built-in
    /// dynamic/aerial wallpaper extension is active instead of a static user image.
    private static func isSystemPlaceholderURL(_ url: URL) -> Bool {
        if url.path == "/System/Library/CoreServices/DefaultDesktop.heic" {
            return true
        }
        let resolved = url.resolvingSymlinksInPath().path
        return resolved.hasPrefix("/System/Library/Wallpapers/.default/")
    }

    private func makeKey(displayID: CGDirectDisplayID, url: URL, size: CGSize) -> CacheKey {
        let ratio = size.height > 0 ? Int((size.width / size.height) * 100) : 160
        return CacheKey(displayID: displayID, urlPath: url.path, aspectBucket: ratio)
    }

    private static func renderBlurredImage(
        from url: URL,
        targetAspectSize: CGSize,
        ciContext: CIContext
    ) async -> CGImage? {
        guard let resolvedURL = resolveMediaURL(from: url) else { return nil }
        guard let sourceCG = await loadDownscaledCGImage(from: resolvedURL, maxDimension: 1280) else {
            return nil
        }

        let sourceCI = CIImage(cgImage: sourceCG)
        let sourceExtent = sourceCI.extent
        guard sourceExtent.width > 1, sourceExtent.height > 1 else { return nil }

        // Aspect-fill crop to match screen proportions before blurring for consistent edge framing
        let croppedCI: CIImage
        if targetAspectSize.width > 0 && targetAspectSize.height > 0 {
            let screenAspect = targetAspectSize.width / targetAspectSize.height
            let imageAspect = sourceExtent.width / sourceExtent.height
            var cropRect = sourceExtent
            if imageAspect > screenAspect {
                let newWidth = sourceExtent.height * screenAspect
                cropRect.origin.x += (sourceExtent.width - newWidth) * 0.5
                cropRect.size.width = newWidth
            } else {
                let newHeight = sourceExtent.width / screenAspect
                cropRect.origin.y += (sourceExtent.height - newHeight) * 0.5
                cropRect.size.height = newHeight
            }
            croppedCI = sourceCI.cropped(to: cropRect)
        } else {
            croppedCI = sourceCI
        }

        let finalExtent = croppedCI.extent
        // Classic macOS 15 Sequoia Launchpad blur: lush Gaussian blur with clamped edges + subtle vibrancy
        let blurRadius = max(24.0, min(44.0, finalExtent.width * 0.032))

        let clamped = croppedCI.clampedToExtent()
        guard let blurFilter = CIFilter(name: "CIGaussianBlur") else { return nil }
        blurFilter.setValue(clamped, forKey: kCIInputImageKey)
        blurFilter.setValue(blurRadius, forKey: kCIInputRadiusKey)

        guard let blurred = blurFilter.outputImage?.cropped(to: finalExtent) else { return nil }

        let adjusted: CIImage
        if let colorFilter = CIFilter(name: "CIColorControls") {
            colorFilter.setValue(blurred, forKey: kCIInputImageKey)
            colorFilter.setValue(1.18, forKey: kCIInputSaturationKey)
            colorFilter.setValue(-0.04, forKey: kCIInputBrightnessKey)
            colorFilter.setValue(1.02, forKey: kCIInputContrastKey)
            adjusted = colorFilter.outputImage?.cropped(to: finalExtent) ?? blurred
        } else {
            adjusted = blurred
        }

        return ciContext.createCGImage(adjusted, from: finalExtent)
    }

    private static func resolveMediaURL(from url: URL) -> URL? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return nil
        }
        if !isDir.boolValue {
            return url
        }
        // If desktop wallpaper is set to a folder, pick the first valid image inside
        let allowedExts: Set<String> = ["heic", "jpg", "jpeg", "png", "tiff", "tif", "webp"]
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        return contents.first { allowedExts.contains($0.pathExtension.lowercased()) }
    }

    private static func loadDownscaledCGImage(from url: URL, maxDimension: Int) async -> CGImage? {
        let ext = url.pathExtension.lowercased()
        if ["mov", "m4v", "mp4"].contains(ext) {
            return await extractVideoFrame(from: url, maxDimension: maxDimension)
        }

        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        if let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
            return thumb
        }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private static func extractVideoFrame(from url: URL, maxDimension: Int) async -> CGImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxDimension, height: maxDimension)
        let time = CMTime(seconds: 0.5, preferredTimescale: 600)
        return try? await generator.image(at: time).image
    }
}
