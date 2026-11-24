@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import IOSurface
import os
import QuartzCore

/// Frames from a video capture device — an HDMI capture card with a console behind it — rather than from a window. The
/// frames go into the engine as a window's do (`CapturedFrame`), without a window, a viewer app or the compositor in
/// between; the card's sound, where it has a sound device of its own, is played as it comes in.
///
/// A console sends its frames at the signal's rate whatever the game draws: a game at 30 frames a second on a 60 Hz signal
/// sends each frame twice. The repeats are dropped here, as a window's are, so that the engine sees the game's own frames.
final class DeviceCaptureManager: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {

    /// A device that can be chosen, by the identifier that is stored.
    struct Device: Identifiable, Hashable, Sendable {
        let id: String
        let name: String
    }

    /// The external video devices connected now: capture cards, and any other camera that is not built in.
    static func availableDevices() -> [Device] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified)
            .devices.map { Device(id: $0.uniqueID, name: $0.localizedName) }
    }

    private let captureQueue = DispatchQueue(label: "com.metalgoose.device-capture", qos: .userInteractive)
    private let sessionQueue = DispatchQueue(label: "com.metalgoose.device-session", qos: .userInitiated)

    private struct State {
        var session: AVCaptureSession?
        var observers: [NSObjectProtocol] = []
        /// The clock the session stamps its frames on, which the engine's host clock is reached from.
        var clock: CMClock?
        var pixelSize: CGSize = .zero
        var frameRate = 60
        var deviceName = ""
        var playsAudio = false
        var lastError: MGError?
        var onFrame: (@Sendable (CapturedFrame) -> Void)?
        var onStop: (@Sendable (MGError?) -> Void)?
    }
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    /// Touched only from `captureQueue`, where every frame arrives.
    private var lastSignature: UInt64?
    private var lastLuma: [UInt8]?
    private var lastPixelBuffer: CVPixelBuffer?
    private var sceneCuts = SceneCutDetector()
    /// What came in over the last second, written to the log (`com.MetalGoose` / `card`) to tell where frames and time go.
    private var tally = (start: 0.0, delivered: 0, repeats: 0, dropped: 0, lateness: 0.0)
    private static let log = Logger(subsystem: "com.MetalGoose", category: "card")

    var lastError: MGError? { state.withLockUnchecked { $0.lastError } }

    /// The size the device delivers, which the pipeline works at.
    var pixelSize: CGSize { state.withLockUnchecked { $0.pixelSize } }

    var deviceName: String { state.withLockUnchecked { $0.deviceName } }

    /// Whether the device's sound is being played.
    var playsAudio: Bool { state.withLockUnchecked { $0.playsAudio } }

    /// Delivered for every frame that is not a repeat of the one before. Set before `start`.
    var onFrame: (@Sendable (CapturedFrame) -> Void)? {
        get { state.withLockUnchecked { $0.onFrame } }
        set { state.withLockUnchecked { $0.onFrame = newValue } }
    }

    /// Called when the device goes away or the session fails while running.
    var onStop: (@Sendable (MGError?) -> Void)? {
        get { state.withLockUnchecked { $0.onStop } }
        set { state.withLockUnchecked { $0.onStop = newValue } }
    }

    // MARK: - Starting and stopping

    /// Opens the device `deviceID` (the first external one where that is empty or not connected) at its best mode, and its
    /// sound where `playsAudio`. False, with `lastError` set, where it cannot be opened.
    func start(deviceID: String, playsAudio: Bool) async -> Bool {
        await stop()
        state.withLockUnchecked { $0.lastError = nil }

        guard await AVCaptureDevice.requestAccess(for: .video) else {
            return failed(MGError("MG-DEV-001", String(localized:
                "MetalGoose may not use the capture card. Allow it in System Settings → Privacy & Security → Camera.")))
        }
        let devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video,
                                                       position: .unspecified).devices
        guard let device = devices.first(where: { $0.uniqueID == deviceID }) ?? devices.first else {
            return failed(MGError("MG-DEV-002", String(localized:
                "No capture card was found. Connect it to the Mac and try again.")))
        }
        // The sound is a separate device, and a separate permission; without it the picture still comes.
        let audioDevice = playsAudio ? Self.audioDevice(of: device) : nil
        var audioAllowed = false
        if audioDevice != nil { audioAllowed = await AVCaptureDevice.requestAccess(for: .audio) }

        nonisolated(unsafe) let chosen = (video: device, audio: audioAllowed ? audioDevice : nil)
        return await withCheckedContinuation { continuation in
            sessionQueue.async { [self] in
                continuation.resume(returning: open(chosen.video, audio: chosen.audio))
            }
        }
    }

    /// Session queue only: `startRunning` blocks until the device is running.
    private func open(_ device: AVCaptureDevice, audio audioDevice: AVCaptureDevice?) -> Bool {
        let session = AVCaptureSession()
        session.beginConfiguration()

        guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
            session.commitConfiguration()
            return failed(MGError("MG-DEV-003", String(localized:
                "The capture card could not be opened. Another app may be using it: close it and try again.")))
        }
        session.addInput(input)

        let output = AVCaptureVideoDataOutput()
        // Late frames are dropped rather than queued: a frame that waits is a frame of delay.
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        output.setSampleBufferDelegate(self, queue: captureQueue)
        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            return failed(MGError("MG-DEV-003", String(localized:
                "The capture card could not be opened. Another app may be using it: close it and try again.")))
        }
        session.addOutput(output)

        var playsAudio = false
        if let audioDevice, let audioInput = try? AVCaptureDeviceInput(device: audioDevice), session.canAddInput(audioInput) {
            session.addInput(audioInput)
            let preview = AVCaptureAudioPreviewOutput()
            preview.volume = 1
            if session.canAddOutput(preview) {
                session.addOutput(preview)
                playsAudio = true
            }
        }

        // The mode is chosen once the input is in the session, which would otherwise put its own preset over it.
        for format in device.formats {
            let d = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard d.width >= 1280 else { continue }
            let rates = format.videoSupportedFrameRateRanges.map { "\($0.minFrameRate)-\($0.maxFrameRate)" }.joined(separator: ",")
            Self.log.notice("offers \(Self.code(of: format), privacy: .public) \(d.width)x\(d.height) at \(rates, privacy: .public)")
        }
        var size = CGSize.zero
        var rate = 60
        let chosen = Self.bestFormat(of: device)
        if let (format, range) = chosen, (try? device.lockForConfiguration()) != nil {
            device.activeFormat = format
            device.activeVideoMinFrameDuration = range.minFrameDuration
            device.unlockForConfiguration()
            let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            size = CGSize(width: Int(dimensions.width), height: Int(dimensions.height))
            rate = Int(range.maxFrameRate.rounded())
        }
        session.commitConfiguration()

        captureQueue.sync {
            lastSignature = nil
            lastLuma = nil
            lastPixelBuffer = nil
            sceneCuts.reset()
        }

        let center = NotificationCenter.default
        let runtimeError = center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session,
                                              queue: nil) { [weak self] note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error
            self?.ended(session, error: MGError("MG-DEV-004", String(localized:
                "The capture card stopped: \(error?.localizedDescription ?? "unknown error").")))
        }
        let disconnected = center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: device,
                                              queue: nil) { [weak self] _ in
            self?.ended(session, error: MGError("MG-DEV-005", String(localized: "The capture card was disconnected.")))
        }

        state.withLockUnchecked {
            $0.session = session
            $0.observers = [runtimeError, disconnected]
            $0.clock = session.synchronizationClock
            $0.pixelSize = size
            $0.frameRate = rate
            $0.deviceName = device.localizedName
            $0.playsAudio = playsAudio
        }
        session.startRunning()
        // Starting the session puts the device back to a frame rate of its own choosing (a card ran at 20 frames a second
        // after 60 had been asked for), so the mode is applied again once it runs.
        if let (format, range) = chosen, (try? device.lockForConfiguration()) != nil {
            if device.activeFormat != format { device.activeFormat = format }
            device.activeVideoMinFrameDuration = range.minFrameDuration
            device.activeVideoMaxFrameDuration = range.minFrameDuration
            device.unlockForConfiguration()
        }
        let active = device.activeFormat
        let d = CMVideoFormatDescriptionGetDimensions(active.formatDescription)
        let minimum = device.activeVideoMinFrameDuration, maximum = device.activeVideoMaxFrameDuration
        Self.log.notice("running \(Self.code(of: active), privacy: .public) \(d.width)x\(d.height), frame duration \(minimum.seconds * 1000, format: .fixed(precision: 2))-\(maximum.seconds * 1000, format: .fixed(precision: 2)) ms, \(device.localizedName, privacy: .public)")
        guard session.isRunning else {
            stopSession()
            return failed(MGError("MG-DEV-003", String(localized:
                "The capture card could not be opened. Another app may be using it: close it and try again.")))
        }
        return true
    }

    func stop() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            sessionQueue.async { [self] in
                stopSession()
                continuation.resume()
            }
        }
    }

    /// Session queue only.
    private func stopSession() {
        let (session, observers) = state.withLockUnchecked { state -> (AVCaptureSession?, [NSObjectProtocol]) in
            defer {
                state.session = nil
                state.observers = []
                state.clock = nil
                state.playsAudio = false
            }
            return (state.session, state.observers)
        }
        observers.forEach(NotificationCenter.default.removeObserver)
        session?.stopRunning()
        captureQueue.async { [self] in lastPixelBuffer = nil }
    }

    private func failed(_ error: MGError) -> Bool {
        state.withLockUnchecked { $0.lastError = error }
        return false
    }

    /// The device or the session failed while running: the session is closed, and whoever started it is told.
    private func ended(_ session: AVCaptureSession, error: MGError) {
        let callback = state.withLockUnchecked { state -> (@Sendable (MGError?) -> Void)? in
            guard state.session === session else { return nil }
            state.lastError = error
            return state.onStop
        }
        guard let callback else { return }
        sessionQueue.async { [self] in stopSession() }
        callback(error)
    }

    // MARK: - Choosing

    /// A format's pixel format as its four letters, for the log.
    private static func code(of format: AVCaptureDevice.Format) -> String {
        let subtype = CMFormatDescriptionGetMediaSubType(format.formatDescription)
        return String(bytes: [24, 16, 8, 0].map { UInt8((subtype >> $0) & 0xFF) }, encoding: .ascii) ?? "?"
    }

    /// The mode that keeps up with a 60 Hz signal, then is not compressed (a card on USB 2 sends JPEG, which costs a decode
    /// and smears the picture), then is the largest; with the frame-rate range that reaches its highest rate. A mode above
    /// 60 is not preferred for its rate: the console's picture is what is wanted, at its size.
    static func bestFormat(of device: AVCaptureDevice) -> (AVCaptureDevice.Format, AVFrameRateRange)? {
        var best: (format: AVCaptureDevice.Format, range: AVFrameRateRange, key: (Int, Int, Int))?
        for format in device.formats {
            guard let range = format.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }) else {
                continue
            }
            let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let subtype = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            let compressed = subtype == kCMVideoCodecType_JPEG || subtype == kCMVideoCodecType_JPEG_OpenDML
                || subtype == kCMVideoCodecType_H264 || subtype == kCMVideoCodecType_HEVC
            let key = (Int(min(range.maxFrameRate, 60).rounded()), compressed ? 0 : 1,
                       Int(dimensions.width) * Int(dimensions.height))
            if best.map({ key > $0.key }) ?? true { best = (format, range, key) }
        }
        return best.map { ($0.format, $0.range) }
    }

    /// The card's sound device: an audio device from the same maker, the one whose name begins as the video device's does
    /// where there are several ("USB3.0 UHD" and "USB3.0 Audio").
    static func audioDevice(of video: AVCaptureDevice) -> AVCaptureDevice? {
        let audio = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio,
                                                     position: .unspecified).devices
        let maker = video.manufacturer
        guard !maker.isEmpty else { return nil }
        let candidates = audio.filter { $0.manufacturer == maker }
        let prefix = video.localizedName.split(separator: " ").first.map(String.init) ?? ""
        return candidates.first { !prefix.isEmpty && $0.localizedName.hasPrefix(prefix) } ?? candidates.first
    }

    // MARK: - Frames

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() else { return }
        let size = CGSize(width: IOSurfaceGetWidth(surface), height: IOSurfaceGetHeight(surface))
        count(arrival: CACurrentMediaTime(), sampleBuffer: sampleBuffer)
        let (callback, clock, rate) = state.withLockUnchecked { state in
            state.pixelSize = size
            return (state.onFrame, state.clock, state.frameRate)
        }

        // A frame whose pixels match the one before is the console sending the game's frame again.
        var isSceneCut = false
        if let sample = FrameSampler.sample(surface) {
            if sample.signature == lastSignature, let previous = lastPixelBuffer,
               let previousSurface = CVPixelBufferGetIOSurface(previous)?.takeUnretainedValue(),
               FrameSampler.isIdentical(surface, to: previousSurface) {
                lastPixelBuffer = pixelBuffer
                tally.repeats += 1
                return
            }
            lastSignature = sample.signature
            isSceneCut = sceneCuts.isCut(previous: lastLuma, current: sample.luma,
                                         alpha: SceneCutDetector.alpha(forFrameRate: rate))
            lastLuma = sample.luma
        } else {
            lastSignature = nil
            lastLuma = nil
        }
        lastPixelBuffer = pixelBuffer

        // The session's stamp, on the host clock the engine reads time from.
        let stamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let host = clock.map { CMSyncConvertTime(stamp, from: $0, to: CMClockGetHostTimeClock()) } ?? stamp
        callback?(CapturedFrame(pixelBuffer: pixelBuffer, surface: surface,
                                captureTime: host.isValid ? CMTimeGetSeconds(host) : 0,
                                isSceneCut: isSceneCut, nativePixelSize: size, magnification: nil))
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        tally.dropped += 1
    }

    /// Capture queue only: counts a frame, and once a second writes what came in.
    private func count(arrival: CFTimeInterval, sampleBuffer: CMSampleBuffer) {
        if tally.start == 0 { tally.start = arrival }
        tally.delivered += 1
        let clock = state.withLockUnchecked { $0.clock }
        let stamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let host = clock.map { CMSyncConvertTime(stamp, from: $0, to: CMClockGetHostTimeClock()) } ?? stamp
        if host.isValid { tally.lateness += arrival - CMTimeGetSeconds(host) }
        let elapsed = arrival - tally.start
        guard elapsed >= 1 else { return }
        let late = tally.lateness / Double(tally.delivered) * 1000
        let (rate, repeats, dropped) = (Double(tally.delivered) / elapsed, tally.repeats, tally.dropped)
        Self.log.notice("card \(rate, format: .fixed(precision: 1)) fps in, \(repeats) repeats, \(dropped) dropped by AVFoundation, \(late, format: .fixed(precision: 1)) ms late")
        tally = (arrival, 0, 0, 0, 0)
    }
}
