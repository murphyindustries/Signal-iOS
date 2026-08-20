//
// Copyright 2024 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import ImageIO
import SDWebImage
public import UIKit

extension UIImage {

    public static func from(
        _ attachment: AttachmentStream,
    ) throws -> UIImage {
        return try .fromEncryptedFile(
            at: attachment.fileURL,
            attachmentKey: AttachmentKey(combinedKey: attachment.attachment.encryptionKey),
            plaintextLength: attachment.unencryptedByteCount,
            mimeType: attachment.mimeType,
        )
    }

    public static func from(
        _ attachmentThumbnail: AttachmentBackupThumbnail,
    ) throws -> UIImage {
        return try .fromEncryptedFile(
            at: attachmentThumbnail.fileURL,
            attachmentKey: AttachmentKey(combinedKey: attachmentThumbnail.attachment.encryptionKey),
            plaintextLength: nil,
            mimeType: MimeType.imageWebp.rawValue,
        )
    }

    /// If no plaintext length is provided, the file is assumed to only use pkcs7 padding.
    static func fromEncryptedFile(
        at fileURL: URL,
        attachmentKey: AttachmentKey,
        plaintextLength: UInt32?,
        mimeType: String,
    ) throws -> UIImage {
        if
            mimeType.caseInsensitiveCompare(MimeType.imageJpeg.rawValue) == .orderedSame,
            /// We can use a CGDataProvider. UIImage tends to load the whole thing into memory _anyway_,
            /// but this at least makes it possible for it to choose not to.
            let jpegImage = try? CGDataProvider.loadFromEncryptedFile(
                at: fileURL,
                attachmentKey: attachmentKey,
                plaintextLength: plaintextLength,
                block: { dataProvider in
                    let (cgImage, orientation) = try dataProvider.toJpegCGImage()
                    return UIImage(cgImage: cgImage, scale: 1, orientation: orientation)
                },
            )
        {
            return jpegImage
        }
        if
            mimeType.caseInsensitiveCompare(MimeType.imagePng.rawValue) == .orderedSame,
            /// We can use a CGDataProvider. UIImage tends to load the whole thing into memory _anyway_,
            /// but this at least makes it possible for it to choose not to.
            let pngImage = try? CGDataProvider.loadFromEncryptedFile(
                at: fileURL,
                attachmentKey: attachmentKey,
                plaintextLength: plaintextLength,
                block: { dataProvider in
                    return UIImage(cgImage: try dataProvider.toPngCGImage())
                },
            )
        {
            return pngImage
        }

        // hmac and digest are validated at download time; no need to revalidate every read.
        let data = try Cryptography.decryptFileWithoutValidating(
            at: fileURL,
            metadata: DecryptionMetadata(
                key: attachmentKey,
                plaintextLength: plaintextLength.map(UInt64.init(safeCast:)),
            ),
        )
        let image: UIImage?
        if mimeType.caseInsensitiveCompare(MimeType.imageWebp.rawValue) == .orderedSame {
            /// Use SDAnimatedImage for webp.
            image = SDAnimatedImage(data: data)
        } else {
            image = UIImage(data: data)
        }

        guard let image else {
            throw OWSAssertionError("Failed to load image")
        }
        return image
    }
}

// MARK: - HDR (gain map) images

extension UIImage {

    /// How a JPEG signals that it carries an HDR gain map.
    ///
    /// Android's UltraHDR encoder dual-signals its output, so a photo received
    /// from Signal Android is normally reported as both. We record which one(s)
    /// ImageIO actually recognized so it's possible to tell from logs whether a
    /// given OS version found the file via one path, the other, or both.
    public struct GainMapSignaling: OptionSet, CustomStringConvertible {
        public let rawValue: Int

        public init(rawValue: Int) {
            self.rawValue = rawValue
        }

        /// ISO 21496-1, which Android writes as an APP2 segment.
        public static let iso = GainMapSignaling(rawValue: 1 << 0)
        /// The older Adobe/Google gain map, which Android signals with
        /// GContainer XMP (`hdrgm:Version`).
        public static let adobeOrGoogle = GainMapSignaling(rawValue: 1 << 1)

        public var description: String {
            var names = [String]()
            if contains(.iso) { names.append("iso21496-1") }
            if contains(.adobeOrGoogle) { names.append("adobe/google") }
            return names.isEmpty ? "none" : names.joined(separator: "+")
        }
    }

    /// Loads `attachment` as an HDR image, if it carries a gain map ("UltraHDR")
    /// and this OS can assemble one.
    ///
    /// ``from(_:)`` decodes only the primary image, which is the SDR base of a
    /// gain map JPEG. `UIImageReader` is the only supported API that assembles
    /// the base and its gain map into a `UIImage` that `UIImageView` will render
    /// with extended dynamic range, and it takes `Data`, so unlike the SDR paths
    /// this one has to decrypt the whole file up front. That's why callers pass
    /// a `maxPixelCount` budget.
    ///
    /// Returns `nil` when the attachment isn't a gain map JPEG, is over budget,
    /// or turned out to assemble to an SDR image anyway; callers should fall
    /// back to ``from(_:)`` or a thumbnail in that case.
    ///
    /// If the full-size decode proves too expensive, the next thing to try is
    /// `UIImageReader.Configuration.preferredThumbnailSize`, which decodes to an
    /// approximate pixel size. Whether it carries the gain map through has to be
    /// checked on a device before relying on it.
    @available(iOS 17, *)
    public static func hdrImage(
        for attachment: AttachmentStream,
        maxPixelCount: UInt64,
    ) -> (image: UIImage, signaling: GainMapSignaling)? {
        guard attachment.mimeType.caseInsensitiveCompare(MimeType.imageJpeg.rawValue) == .orderedSame else {
            return nil
        }

        /// Check the budget before touching the file at all. This is the
        /// *source* pixel count; the decoded extended-range buffer is several
        /// bytes per pixel, and the media viewer caches a page per item it has
        /// visited, so this is the main thing keeping the feature's memory use
        /// bounded. If we don't know the size we can't promise to stay in
        /// budget, so decline.
        guard let pixelSize = attachment.cachedMediaSizePixels else {
            return nil
        }
        let pixelCount = pixelSize.width * pixelSize.height
        guard pixelCount > 0, pixelCount <= CGFloat(maxPixelCount) else {
            return nil
        }

        guard let attachmentKey = try? AttachmentKey(combinedKey: attachment.attachment.encryptionKey) else {
            return nil
        }

        /// Looking for the gain map only reads metadata and the (tiny)
        /// auxiliary image, so do it over the streaming provider before
        /// committing to decrypting the whole file into memory.
        let signaling: GainMapSignaling = (try? CGDataProvider.loadFromEncryptedFile(
            at: attachment.fileURL,
            attachmentKey: attachmentKey,
            plaintextLength: attachment.unencryptedByteCount,
            block: { dataProvider -> GainMapSignaling in
                guard let imageSource = CGImageSourceCreateWithDataProvider(dataProvider, nil) else {
                    return []
                }
                return Self.gainMapSignaling(in: imageSource)
            },
        )) ?? []

        guard !signaling.isEmpty else {
            return nil
        }

        // hmac and digest are validated at download time; no need to revalidate every read.
        guard
            let data = try? Cryptography.decryptFileWithoutValidating(
                at: attachment.fileURL,
                metadata: DecryptionMetadata(
                    key: attachmentKey,
                    plaintextLength: UInt64(safeCast: attachment.unencryptedByteCount),
                ),
            )
        else {
            return nil
        }

        var configuration = UIImageReader.Configuration()
        configuration.prefersHighDynamicRange = true
        guard let image = UIImageReader(configuration: configuration).image(data: data) else {
            owsFailDebug("Failed to read image that ImageIO said had a gain map.")
            return nil
        }
        guard image.isHighDynamicRange else {
            /// ImageIO found a gain map but `UIImageReader` didn't produce an
            /// HDR image from it. Decline rather than hold a full-size decode
            /// that would look identical to the thumbnail we'd otherwise use.
            return nil
        }
        return (image, signaling)
    }

    @available(iOS 17, *)
    private static func gainMapSignaling(in imageSource: CGImageSource) -> GainMapSignaling {
        var result: GainMapSignaling = []
        if
            CGImageSourceCopyAuxiliaryDataInfoAtIndex(
                imageSource,
                0,
                kCGImageAuxiliaryDataTypeHDRGainMap,
            ) != nil
        {
            result.insert(.adobeOrGoogle)
        }
        if #available(iOS 18, *) {
            if
                CGImageSourceCopyAuxiliaryDataInfoAtIndex(
                    imageSource,
                    0,
                    kCGImageAuxiliaryDataTypeISOGainMap,
                ) != nil
            {
                result.insert(.iso)
            }
        }
        return result
    }
}

extension CGDataProvider {
    /// If no plaintext length is provided, the file is assumed to only use pkcs7 padding.
    fileprivate static func loadFromEncryptedFile<T>(
        at fileURL: URL,
        attachmentKey: AttachmentKey,
        plaintextLength: UInt32?,
        block: (CGDataProvider) throws -> T,
    ) throws -> T {
        let fileHandle: EncryptedFileHandle
        if let plaintextLength {
            fileHandle = try Cryptography.encryptedAttachmentFileHandle(
                at: fileURL,
                plaintextLength: UInt64(safeCast: plaintextLength),
                attachmentKey: attachmentKey,
            )
        } else {
            fileHandle = try Cryptography.encryptedFileHandle(
                at: fileURL,
                attachmentKey: attachmentKey,
            )
        }
        let dataProvider = CGDataProvider.from(fileHandle: fileHandle, fileSize: Int64(fileHandle.plaintextLength))
        guard let dataProvider else {
            throw OWSAssertionError("couldn't initialize encrypted data provider")
        }
        return try block(dataProvider)
    }
}

extension CGDataProvider {

    enum ParsingError: Error {
        case failedToParsePng
        case failedToParseJpg
    }

    fileprivate func toPngCGImage() throws -> CGImage {
        guard
            let cgImage = CGImage(
                pngDataProviderSource: self,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent,
            )
        else {
            throw ParsingError.failedToParsePng
        }
        return cgImage
    }

    fileprivate func toJpegCGImage() throws -> (CGImage, UIImage.Orientation) {
        let orientation: UIImage.Orientation = {
            guard let imageSource = CGImageSourceCreateWithDataProvider(self, nil) else {
                return nil
            }
            // Get image orientation
            let options: [CFString: Any] = [
                kCGImageSourceShouldAllowFloat: true,
            ]
            let properties = CGImageSourceCopyPropertiesAtIndex(
                imageSource,
                0,
                options as CFDictionary,
            ) as? [CFString: Any]
            guard
                let raw = properties?[kCGImagePropertyOrientation] as? Int,
                let raw = UInt32(exactly: raw)
            else {
                return nil
            }
            return CGImagePropertyOrientation(rawValue: raw)?.uiImageOrientation
        }() ?? .up

        guard
            let cgImage = CGImage(
                jpegDataProviderSource: self,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent,
            )
        else {
            throw ParsingError.failedToParseJpg
        }
        return (cgImage, orientation)
    }
}

extension CGImagePropertyOrientation {

    var uiImageOrientation: UIImage.Orientation {
        switch self {
        case .up:
            return .up
        case .down:
            return .down
        case .left:
            return .left
        case .right:
            return .right
        case .upMirrored:
            return .upMirrored
        case .downMirrored:
            return .downMirrored
        case .leftMirrored:
            return .leftMirrored
        case .rightMirrored:
            return .rightMirrored
        }
    }
}
