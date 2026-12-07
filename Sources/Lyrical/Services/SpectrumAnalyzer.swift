import Accelerate
import AVFoundation
import ScreenCaptureKit

/// Spectrum of whatever the Mac is playing, for the full-screen visualizer and
/// for browsers showing it. System audio comes from ScreenCaptureKit (the same
/// permission Shazam recognition uses); it's analysed ~60 times a second into
/// `bands` log-spaced levels (0–255), matching the Windows & Linux version.
///
/// Capture runs only while something shows the visualizer.
final class SpectrumAnalyzer: NSObject, @unchecked Sendable {
    static let shared = SpectrumAnalyzer()

    static let bands = 48
    private static let log2n: vDSP_Length = 12
    private static let fftSize = 1 << 12
    private static let lowHz: Float = 40
    private static let highHz: Float = 16_000
    /// Levels below this are silence; this much above it is full height.
    private static let floorDB: Float = -72
    private static let rangeDB: Float = 58

    /// Called on a background queue with each new set of levels.
    var onLevels: (([UInt8]) -> Void)?

    private let lock = NSLock()
    private var ring = [Float](repeating: 0, count: SpectrumAnalyzer.fftSize)
    private var writeIndex = 0
    private var sampleRate: Float = 48_000
    private var lastData = Date.distantPast
    private var latest = [UInt8](repeating: 0, count: SpectrumAnalyzer.bands)

    private var stream: SCStream?
    private var timer: DispatchSourceTimer?
    private let audioQueue = DispatchQueue(label: "app.lyrical.spectrum.audio", qos: .userInitiated)
    private let screenQueue = DispatchQueue(label: "app.lyrical.spectrum.screen", qos: .background)
    private let analysisQueue = DispatchQueue(label: "app.lyrical.spectrum", qos: .userInitiated)

    private let fftSetup = vDSP_create_fftsetup(SpectrumAnalyzer.log2n, FFTRadix(kFFTRadix2))!
    private var window = [Float](repeating: 0, count: SpectrumAnalyzer.fftSize)
    private var silentFrames = 0

    var isRunning: Bool { stream != nil }

    override init() {
        super.init()
        vDSP_hann_window(&window, vDSP_Length(Self.fftSize), Int32(vDSP_HANN_NORM))
    }

    /// The most recent levels and whether audio arrived in the last moment.
    func currentLevels() -> (levels: [UInt8], live: Bool) {
        lock.withLock { (latest, Date().timeIntervalSince(lastData) < 0.3) }
    }

    /// Starts capturing; returns a message if system audio can't be captured.
    @MainActor
    func start() async -> String? {
        guard stream == nil else { return nil }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first else { return "No display to capture audio from" }
            let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
            let config = SCStreamConfiguration()
            config.capturesAudio = true
            config.excludesCurrentProcessAudio = true
            config.sampleRate = 48_000
            config.channelCount = 2
            // Audio only; keep the mandatory video stream as cheap as possible.
            config.width = 2
            config.height = 2
            config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            config.showsCursor = false

            let stream = SCStream(filter: filter, configuration: config, delegate: self)
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
            // Without a screen output ScreenCaptureKit logs every dropped video frame.
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: screenQueue)
            try await stream.startCapture()
            self.stream = stream
            startTimer()
            return nil
        } catch {
            return "The visualizer needs the Screen & System Audio Recording permission"
        }
    }

    @MainActor
    func stop() {
        let stream = self.stream
        self.stream = nil
        timer?.cancel()
        timer = nil
        Task { try? await stream?.stopCapture() }
        lock.withLock {
            latest = [UInt8](repeating: 0, count: Self.bands)
            lastData = .distantPast
        }
    }

    // MARK: - Analysis

    private func startTimer() {
        let timer = DispatchSource.makeTimerSource(queue: analysisQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.analyse() }
        timer.resume()
        self.timer = timer
    }

    private func analyse() {
        let n = Self.fftSize
        var samples = [Float](repeating: 0, count: n)
        let (fresh, rate): (Bool, Float) = lock.withLock {
            // Oldest sample first.
            for i in 0..<n { samples[i] = ring[(writeIndex + i) % n] }
            return (Date().timeIntervalSince(lastData) < 0.15, sampleRate)
        }

        let levels: [UInt8]
        if fresh {
            silentFrames = 0
            var windowed = [Float](repeating: 0, count: n)
            vDSP_vmul(samples, 1, window, 1, &windowed, 1, vDSP_Length(n))
            levels = Self.levels(magnitudes: magnitudes(of: windowed), sampleRate: rate)
        } else {
            silentFrames += 1
            levels = [UInt8](repeating: 0, count: Self.bands)
        }
        lock.withLock { latest = levels }
        // Keep sending zeros briefly so the bars settle, then stay quiet.
        if silentFrames < 30 { onLevels?(levels) }
    }

    /// Amplitude of each frequency bin (bin 0 is unused).
    private func magnitudes(of samples: [Float]) -> [Float] {
        let half = Self.fftSize / 2
        var real = [Float](repeating: 0, count: half)
        var imag = [Float](repeating: 0, count: half)
        var squared = [Float](repeating: 0, count: half)
        real.withUnsafeMutableBufferPointer { realPointer in
            imag.withUnsafeMutableBufferPointer { imagPointer in
                var split = DSPSplitComplex(realp: realPointer.baseAddress!, imagp: imagPointer.baseAddress!)
                samples.withUnsafeBufferPointer { input in
                    input.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { complex in
                        vDSP_ctoz(complex, 2, &split, 1, vDSP_Length(half))
                    }
                }
                vDSP_fft_zrip(fftSetup, &split, 1, Self.log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &squared, 1, vDSP_Length(half))
            }
        }
        // zrip results are twice the usual DFT; with the 2/N amplitude
        // normalisation that leaves sqrt(|X|²) / N.
        let scale = 1 / Float(Self.fftSize)
        return squared.map { $0.squareRoot() * scale }
    }

    private static func levels(magnitudes: [Float], sampleRate: Float) -> [UInt8] {
        let binHz = sampleRate / Float(fftSize)
        let high = min(highHz, sampleRate / 2 - binHz)
        let ratio = pow(high / lowHz, 1 / Float(bands))
        return (0..<bands).map { band in
            let from = lowHz * pow(ratio, Float(band))
            let to = from * ratio
            let start = max(Int((from / binHz).rounded(.down)), 1)
            let end = min(max(Int((to / binHz).rounded(.up)), start + 1), magnitudes.count)
            let peak = start < end ? magnitudes[start..<end].max() ?? 0 : 0
            // Music has less energy up high; tilt so the treble isn't flat.
            let tilt = 9 * Float(band) / Float(bands)
            let db = 20 * log10(max(peak, 1e-9)) + tilt
            let level = min(max((db - floorDB) / rangeDB, 0), 1)
            return UInt8((level * 255).rounded())
        }
    }

    private func append(_ sampleBuffer: CMSampleBuffer) {
        guard sampleBuffer.isValid,
              let description = sampleBuffer.formatDescription,
              var asbd = description.audioStreamBasicDescription,
              let format = AVAudioFormat(streamDescription: &asbd) else { return }
        let frames = AVAudioFrameCount(sampleBuffer.numSamples)
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
        buffer.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer, at: 0, frameCount: Int32(frames), into: buffer.mutableAudioBufferList) == noErr,
            let channels = buffer.floatChannelData else { return }

        let channelCount = Int(format.channelCount)
        let stride = format.isInterleaved ? channelCount : 1
        let n = Self.fftSize
        lock.withLock {
            sampleRate = Float(format.sampleRate)
            for frame in 0..<Int(frames) {
                var sum: Float = 0
                if format.isInterleaved {
                    for c in 0..<channelCount { sum += channels[0][frame * stride + c] }
                } else {
                    for c in 0..<channelCount { sum += channels[c][frame] }
                }
                ring[writeIndex] = sum / Float(channelCount)
                writeIndex = (writeIndex + 1) % n
            }
            lastData = Date()
        }
    }
}

extension SpectrumAnalyzer: SCStreamOutput, SCStreamDelegate {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return }
        append(sampleBuffer)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in
            self.stop()
            WindowManager.shared.visualizerStopped()
        }
    }
}
