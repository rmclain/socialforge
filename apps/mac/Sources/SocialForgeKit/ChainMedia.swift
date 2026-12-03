@preconcurrency import AVFoundation
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

// The chain steps done on this Mac: a video's first or last frame as a PNG, and clips joined into one MP4.

public enum ChainMedia {
    public enum Failure: Error, LocalizedError, Equatable {
        case noVideo(String), noFrame, exportFailed(String)

        public var errorDescription: String? {
            switch self {
            case .noVideo(let name): "\(name) has no video track."
            case .noFrame: "No frame could be read from the video."
            case .exportFailed(let why): "The clips could not be joined: \(why)"
            }
        }
    }

    /// The video's first or exact last frame, upright, at full size, written as a PNG.
    /// The last frame is read by decoding to the end, since seeking to the duration can land a frame short.
    public static func writeFrame(of video: URL, last: Bool, to png: URL) async throws {
        let image = try await (last ? lastFrame(video) : firstFrame(video))
        guard let dest = CGImageDestinationCreateWithURL(png as CFURL, UTType.png.identifier as CFString, 1, nil) else { throw Failure.noFrame }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw Failure.noFrame }
    }

    static func firstFrame(_ url: URL) async throws -> CGImage {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        do { return try await gen.image(at: .zero).image } catch { throw Failure.noFrame }
    }

    static func lastFrame(_ url: URL) async throws -> CGImage {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.noVideo(url.lastPathComponent) }
        let transform = try await track.load(.preferredTransform)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw Failure.noFrame }
        var last: CVPixelBuffer?
        while let sample = output.copyNextSampleBuffer() {
            if let buffer = CMSampleBufferGetImageBuffer(sample) { last = buffer }
        }
        guard let last else { throw Failure.noFrame }
        var image = CIImage(cvPixelBuffer: last)
        if transform != .identity {
            image = image.transformed(by: transform)
            image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        }
        guard let cg = CIContext().createCGImage(image, from: image.extent) else { throw Failure.noFrame }
        return cg
    }

    /// Clips one after another in an H.264/AAC MP4, at the first clip's size; other sizes are fitted inside it.
    /// Clips without sound are silent for their length, so the sound stays in step with the picture.
    public static func join(_ videos: [URL], to output: URL) async throws {
        let composition = AVMutableComposition()
        guard let videoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw Failure.exportFailed("no video track")
        }
        var audioTrack: AVMutableCompositionTrack?
        var instructions: [AVVideoCompositionInstruction] = []
        var renderSize = CGSize.zero
        var cursor = CMTime.zero
        var fps: Float = 24

        for url in videos {
            let asset = AVURLAsset(url: url)
            let duration = try await asset.load(.duration)
            guard let source = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.noVideo(url.lastPathComponent) }
            let (size, transform, rate) = try await source.load(.naturalSize, .preferredTransform, .nominalFrameRate)
            let upright = CGRect(origin: .zero, size: size).applying(transform)
            let clipSize = CGSize(width: abs(upright.width), height: abs(upright.height))
            if renderSize == .zero { renderSize = clipSize; fps = rate > 0 ? rate : 24 }
            let range = CMTimeRange(start: .zero, duration: duration)
            try videoTrack.insertTimeRange(range, of: source, at: cursor)

            if let sound = try await asset.loadTracks(withMediaType: .audio).first {
                if audioTrack == nil { audioTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) }
                try audioTrack?.insertTimeRange(range, of: sound, at: cursor)
            }

            // Upright, then scaled to fit and centered in the first clip's frame.
            let scale = min(renderSize.width / clipSize.width, renderSize.height / clipSize.height)
            let fitted = transform
                .concatenating(CGAffineTransform(translationX: -upright.minX, y: -upright.minY))
                .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(CGAffineTransform(translationX: (renderSize.width - clipSize.width * scale) / 2,
                                                 y: (renderSize.height - clipSize.height * scale) / 2))
            var layer = AVVideoCompositionLayerInstruction.Configuration(assetTrack: videoTrack)
            layer.setTransform(fitted, at: cursor)
            let instruction = AVVideoCompositionInstruction.Configuration(
                layerInstructions: [AVVideoCompositionLayerInstruction(configuration: layer)],
                timeRange: CMTimeRange(start: cursor, duration: duration))
            instructions.append(AVVideoCompositionInstruction(configuration: instruction))
            cursor = cursor + duration
        }
        guard !instructions.isEmpty else { throw Failure.exportFailed("no clips") }

        let video = AVVideoComposition(configuration: .init(
            frameDuration: CMTime(value: 1, timescale: CMTimeScale(max(1, fps.rounded()))),
            instructions: instructions,
            renderSize: CGSize(width: (renderSize.width / 2).rounded() * 2, height: (renderSize.height / 2).rounded() * 2)))

        try? FileManager.default.removeItem(at: output)
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw Failure.exportFailed("this Mac cannot export the clips")
        }
        export.videoComposition = video
        do { try await export.export(to: output, as: .mp4) } catch { throw Failure.exportFailed(error.localizedDescription) }
    }
}
