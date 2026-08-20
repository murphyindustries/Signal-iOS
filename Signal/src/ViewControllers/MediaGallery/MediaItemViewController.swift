//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import CoreMedia
import SDWebImage
import SignalServiceKit
import SignalUI

protocol MediaItemViewControllerDelegate: AnyObject {
    func mediaItemViewControllerDidTapMedia(_ viewController: MediaItemViewController)
    func mediaItemViewControllerWillBeginZooming(_ viewController: MediaItemViewController)
    func mediaItemViewControllerFullyZoomedOut(_ viewController: MediaItemViewController)
}

protocol VideoPlaybackStatusProvider: AnyObject {
    var videoPlaybackStatusObserver: VideoPlaybackStatusObserver? { get set }
}

protocol VideoPlaybackStatusObserver: AnyObject {
    func videoPlayerStatusChanged(_ videoPlayer: VideoPlayer)
}

class MediaItemViewController: OWSViewController, VideoPlaybackStatusProvider {

    weak var delegate: MediaItemViewControllerDelegate?

    private(set) var galleryItem: MediaGalleryItem

    init(galleryItem: MediaGalleryItem) {
        self.galleryItem = galleryItem

        super.init()
    }

    deinit {
        stopVideoIfPlaying()
    }

    // MARK: - Layout

    private var scrollView: ZoomableMediaView!

    private var progressView: CVAttachmentProgressView?
    private(set) var mediaView: UIView!
    private var mediaViewBottomConstraint: NSLayoutConstraint?
    private var mediaViewLeadingConstraint: NSLayoutConstraint?
    private var mediaViewTopConstraint: NSLayoutConstraint?
    private var mediaViewTrailingConstraint: NSLayoutConstraint?

    var videoPlayerView: VideoPlayerView? { mediaView as? VideoPlayerView }
    var videoPlayer: VideoPlayer? { videoPlayerView?.videoPlayer }
    private var buttonPlayVideo: UIButton?

    private var downloadTask: Task<Void, Never>?

    func zoomOut(animated: Bool) {
        scrollView.zoomOut(animated: animated)
    }

    private func configureVideoPlaybackControls() {
        guard isVideo else {
            return
        }

        if galleryItem.isVideoReadyToPlay {
            let buttonConfiguration = UIButton.Configuration.roundMedia(
                image: UIImage(imageLiteralResourceName: "play-fill-48"),
                size: 92,
            )
            let button = UIButton(
                configuration: buttonConfiguration,
                primaryAction: UIAction { [weak self] _ in
                    self?.playVideo()
                },
            )
            button.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(button)
            NSLayoutConstraint.activate([
                button.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                button.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            ])
            self.buttonPlayVideo = button
        }
    }

    // MARK: - Media Views

    func replaceGalleryItem(item: MediaGalleryItem) {
        zoomOut(animated: false)
        stopVideoIfPlaying()

        mediaView.removeFromSuperview()
        mediaView = nil
        scrollView.removeFromSuperview()
        scrollView.delegate = nil
        scrollView = nil

        galleryItem = item
        configureMediaView()

        view.addSubview(scrollView)
        scrollView.autoPinEdgesToSuperviewEdges()
        scrollView.layoutIfNeeded()

        // Video Playback controls
        if isVideo {
            configureVideoPlaybackControls()
            if shouldAutoPlayVideo, !hasAutoPlayedVideo {
                playVideo()
                hasAutoPlayedVideo = true
            }
            layoutMediaView()
        }
    }

    private func addProgressViewIfNeeded() {
        guard progressView == nil else {
            return
        }
        guard let attachmentPointer = galleryItem.referencedAttachment.attachment.asAnyPointer() else {
            return
        }
        self.progressView = MediaGallery.addDownloadProgressView(
            attachmentPointer: attachmentPointer,
            toView: view,
        )
        let tapGesture = UITapGestureRecognizer(target: self, action: #selector(didTapProgressView))
        progressView?.addGestureRecognizer(tapGesture)
    }

    @objc
    private func didTapProgressView() {
        if
            let downloadTask,
            !downloadTask.isCancelled
        {
            downloadTask.cancel()
        } else if galleryItem.referencedAttachment.asReferencedStream == nil {
            downloadFullsizeIfNeeded(userInitiated: true)
        }
    }

    private func configureMediaView() {
        buildMediaView()
        mediaView.contentMode = .scaleAspectFit
        mediaView.isUserInteractionEnabled = true
        mediaView.clipsToBounds = true
        mediaView.layer.allowsEdgeAntialiasing = true
        // Use trilinear filters for better scaling quality at
        // some performance cost.
        mediaView.layer.minificationFilter = .trilinear
        mediaView.layer.magnificationFilter = .trilinear

        scrollView = ZoomableMediaView(mediaView: mediaView, onSingleTap: { [weak self] in
            guard let self else { return }
            delegate?.mediaItemViewControllerDidTapMedia(self)
        })
        scrollView.delegate = self
    }

    private func buildMediaView() {
        guard mediaView == nil else { return }

        hdrImageView = nil

        /// The `.large` thumbnail is downscaled and re-encoded as a plain JPEG,
        /// which drops any gain map, so an UltraHDR photo is shown from the
        /// original file instead. We still generate the thumbnail either way:
        /// it's what an HDR page falls back to while off screen, and generating
        /// it here keeps that work off the swipe that takes us off screen.
        sdrImage = galleryItem.referencedAttachment.getThumbnailImageSync(quality: .large)
        image = Self.hdrImage(for: attachmentStreamForHdr) ?? sdrImage

        let view: UIView
        let referencedAttachmentStream = galleryItem.referencedAttachment.asReferencedStream
        if
            let referencedAttachmentStream,
            referencedAttachmentStream.attachmentStream.contentType.isVideo,
            galleryItem.renderingFlag == .shouldLoop
        {
            if let loopingVideoPlayerView = buildLoopingVideoPlayerView(attachmentStream: referencedAttachmentStream.attachmentStream) {
                loopingVideoPlayerView.delegate = self
                view = loopingVideoPlayerView
            } else {
                view = buildPlaceholderView()
            }
        } else if
            let referencedAttachmentStream,
            let imageMetadata = referencedAttachmentStream.attachmentStream.imageMetadata(),
            imageMetadata.isAnimated
        {
            if let animatedGif = try? referencedAttachmentStream.attachmentStream.decryptedSDAnimatedImage() {
                view = SDAnimatedImageView(image: animatedGif)
            } else {
                view = buildPlaceholderView()
            }
        } else if
            let referencedAttachmentStream,
            isVideo, // TODO: Separate isVideo from isVideoPlayable
            let videoPlayerView = buildVideoPlayerView(referencedAttachmentStream: referencedAttachmentStream)
        {
            videoPlayerView.delegate = self
            videoPlayerView.videoPlayer?.delegate = self

            view = videoPlayerView
        } else if let image {
            // Present the static image using standard UIImageView
            let imageView = UIImageView(image: image)
            configureDynamicRange(of: imageView)
            view = imageView
        } else {
            // Still loading thumbnail.
            view = buildPlaceholderView()
        }

        mediaView = view
    }

    // MARK: - HDR

    /// The image view showing a full-size HDR decode, if that's what this page
    /// is showing.
    ///
    /// Unlike the thumbnails every other page holds, this is a full-resolution
    /// decode, and `MediaPageViewController` keeps a page for every item the
    /// user has visited — so once drawn, these buffers accumulate for as long as
    /// the viewer stays open. We drop ours whenever we go off screen and rebuild
    /// it on the way back in.
    private weak var hdrImageView: UIImageView?

    /// The `.large` thumbnail, kept so ``releaseHdrImage()`` has something to
    /// put back without doing any work.
    private var sdrImage: UIImage?

    private var attachmentStreamForHdr: AttachmentStream? {
        galleryItem.referencedAttachment.asReferencedStream?.attachmentStream
    }

    /// The full-size image, in HDR, if this is an UltraHDR photo and the feature
    /// is turned on. `nil` means "use the normal SDR path".
    private static func hdrImage(for attachmentStream: AttachmentStream?) -> UIImage? {
        guard let attachmentStream else { return nil }
        guard UltraHdrConfig.isEnabled(with: .current) else { return nil }
        guard #available(iOS 17, *) else { return nil }
        guard
            let (image, signaling) = UIImage.hdrImage(
                for: attachmentStream,
                maxPixelCount: RemoteConfig.current.mediaPreviewUltraHdrMaxPixelCount,
            )
        else {
            return nil
        }
        Logger.info("Showing attachment in HDR; gain map signaling: \(signaling).")
        return image
    }

    /// If `imageView` is showing an HDR image, cap the headroom we ask the
    /// compositor for and record it as ``hdrImageView``.
    ///
    /// `.constrainedHigh` rather than `.high`: with `.high` the compositor takes
    /// as much of the display's headroom as the image asks for, which visibly
    /// dims the SDR chrome sharing this window — navigation bar, caption, and
    /// album rail.
    private func configureDynamicRange(of imageView: UIImageView) {
        guard #available(iOS 17, *) else { return }
        guard imageView.image?.isHighDynamicRange == true else { return }
        imageView.preferredImageDynamicRange = .constrainedHigh
        hdrImageView = imageView
    }

    private func loadHdrImageIfNeeded() {
        guard #available(iOS 17, *) else { return }
        guard let hdrImageView, hdrImageView.image?.isHighDynamicRange != true else { return }
        guard let hdrImage = Self.hdrImage(for: attachmentStreamForHdr) else { return }
        image = hdrImage
        hdrImageView.image = hdrImage
    }

    private func releaseHdrImage() {
        guard #available(iOS 17, *) else { return }
        guard let hdrImageView, hdrImageView.image?.isHighDynamicRange == true else { return }
        guard let sdrImage else { return }
        image = sdrImage
        hdrImageView.image = sdrImage
    }

    private func buildPlaceholderView() -> UIView {
        let view = UIView()
        view.backgroundColor = Theme.washColor
        return view
    }

    private func buildLoopingVideoPlayerView(attachmentStream: AttachmentStream) -> LoopingVideoView? {
        guard let loopingVideo = LoopingVideo(attachmentStream) else {
            owsFailBeta("Invalid looping video")
            return nil
        }
        let videoView = LoopingVideoView()
        videoView.video = loopingVideo
        return videoView
    }

    private func buildVideoPlayerView(referencedAttachmentStream: ReferencedAttachmentStream) -> VideoPlayerView? {
        guard let videoPlayer = try? VideoPlayer(attachment: referencedAttachmentStream) else {
            owsFailBeta("Invalid attachment")
            return nil
        }

        videoPlayer.seek(to: .zero)

        let videoPlayerView = VideoPlayerView()
        videoPlayerView.videoPlayer = videoPlayer

        return videoPlayerView
    }

    private func layoutMediaView() {
        // HACK: Setting the frame to itself *seems* like it should be a no-op, but
        // it ensures the content is drawn at the right frame. In particular I was
        // reproducibly seeing some images squished (they were EXIF rotated, maybe
        // related). similar to this report:
        // https://stackoverflow.com/questions/27961884/swift-uiimageview-stretched-aspect
        view.layoutIfNeeded()
        mediaView.frame = mediaView.frame

        scrollView.updateZoomScaleForLayout()
        scrollView.zoomScale = scrollView.minimumZoomScale
    }

    private func downloadFullsizeIfNeeded(userInitiated: Bool) {
        guard galleryItem.referencedAttachment.asReferencedStream == nil else { return }

        addProgressViewIfNeeded()

        downloadTask?.cancel()

        downloadTask = MediaGallery.createGalleryItemDownloadTask(
            item: galleryItem,
            priority: userInitiated ? .userInitiated : .default,
        )
        Task {
            await downloadTask?.value
            downloadTask = nil
        }
    }

    // MARK: - UIViewController

    override func viewDidLoad() {
        super.viewDidLoad()

        view.backgroundColor = .clear

        configureMediaView()

        view.addSubview(scrollView)
        scrollView.autoPinEdgesToSuperviewEdges()

        // Video Playback controls
        if isVideo {
            configureVideoPlaybackControls()
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // Before laying out: this changes the image's size, and therefore the
        // zoom scale that fits it.
        loadHdrImageIfNeeded()
        layoutMediaView()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)

        if isVideo, shouldAutoPlayVideo, !hasAutoPlayedVideo {
            playVideo()
            hasAutoPlayedVideo = true
        }

        let timestamp = Date().ows_millisecondsSince1970
        let attachmentId = galleryItem.referencedAttachment.attachment.id

        Task {
            await DependenciesBridge.shared.db.awaitableWrite { tx in
                DependenciesBridge.shared.attachmentStore.markViewedFullscreen(
                    attachmentId: attachmentId,
                    timestamp: timestamp,
                    tx: tx,
                )
            }
        }

        downloadFullsizeIfNeeded(userInitiated: false)
    }

    override func viewDidDisappear(_ animated: Bool) {
        if isVideo {
            downloadTask?.cancel()
        }
        releaseHdrImage()
        super.viewDidDisappear(animated)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()

        scrollView.updateZoomScaleForLayout()
    }

    // MARK: - Helpers

    private var image: UIImage?

    // MARK: - Video Playback

    var shouldAutoPlayVideo: Bool = false

    private var hasAutoPlayedVideo = false

    private var isVideo: Bool {
        galleryItem.isVideo
    }

    private func playVideo() {
        guard let videoPlayerView else {
            owsFailBeta("videoPlayer is nil")
            return
        }

        videoPlayerView.play()
    }

    func stopVideoIfPlaying() {
        if let videoPlayerView {
            videoPlayerView.stop()
        }
    }

    // MARK: - VideoPlaybackStatusProvider

    weak var videoPlaybackStatusObserver: VideoPlaybackStatusObserver?
}

extension MediaItemViewController: UIScrollViewDelegate {
    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        return mediaView
    }

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        delegate?.mediaItemViewControllerWillBeginZooming(self)
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        if scale <= scrollView.minimumZoomScale {
            delegate?.mediaItemViewControllerFullyZoomedOut(self)
        }
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        (scrollView as? ZoomableMediaView)?.updateZoomScaleForLayout()
        view.layoutIfNeeded()
    }
}

extension MediaItemViewController: LoopingVideoViewDelegate {
    func loopingVideoViewChangedPlayerItem() {
        scrollView.updateZoomScaleForLayout()
        scrollView.zoomScale = scrollView.minimumZoomScale
    }
}

extension MediaItemViewController: VideoPlayerDelegate {

    func videoPlayerDidPlayToCompletion(_ videoPlayer: VideoPlayer) {
        guard isVideo, let videoPlayerView else { return }

        videoPlayerView.stop()
        buttonPlayVideo?.isHidden = false
    }
}

extension MediaItemViewController: VideoPlayerViewDelegate {

    func videoPlayerViewStatusDidChange(_ view: VideoPlayerView) {
        if let buttonPlayVideo, view.isPlaying {
            buttonPlayVideo.isHidden = true
        }
        if let videoPlaybackStatusObserver, let videoPlayer = view.videoPlayer {
            videoPlaybackStatusObserver.videoPlayerStatusChanged(videoPlayer)
        }
        scrollView.updateZoomScaleForLayout()
    }

    func videoPlayerViewPlaybackTimeDidChange(_ view: VideoPlayerView) {
    }
}
