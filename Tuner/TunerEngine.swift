import AVFoundation
import SwiftUI
import UIKit

/// Listens to the microphone, finds the pitch, and decides what the beginner should do.
@MainActor
final class TunerEngine: ObservableObject {
    enum Mic { case unknown, granted, denied }

    @Published var mic: Mic = .unknown
    @Published var hearing = false            // a clear note is coming in
    @Published var frequency: Double = 0
    @Published var cents: Double = 0          // smoothed, clamped to +-50
    @Published var target: GuitarString = GuitarString.standard[0]
    @Published var lockedString: GuitarString?  // nil = auto-detect
    @Published var tuned: Set<Int> = []       // strings that have been held in tune
    @Published var isPlayingTone = false
    @Published var tuning: Tuning = .standard {
        didSet {
            guard tuning != oldValue else { return }
            tuned = []
            lockedString = nil
            target = tuning.strings[0]
            recent.removeAll()
        }
    }

    static let inTuneCents = 5.0

    private let engine = AVAudioEngine()
    private let tone = ToneSource()
    private var toneNode: AVAudioSourceNode?
    private var samples: [Float] = []
    private var recent: [Double] = []
    private var lastHeard = Date.distantPast
    private var silenceTimer: Timer?
    private let haptic = UINotificationFeedbackGenerator()

    var isInTune: Bool { hearing && abs(cents) <= Self.inTuneCents }

    func start() {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return }  // unit tests: no mic
        AVAudioApplication.requestRecordPermission { ok in
            Task { @MainActor in
                self.mic = ok ? .granted : .denied
                if ok { self.startEngine() }
            }
        }
    }

    func stop() {
        engine.stop()
    }

    private var didSetUp = false

    func select(_ string: GuitarString?) {
        lockedString = string
        if let string {
            target = string
            playTone(string)
        }
    }

    func resetProgress() { tuned = [] }

    // MARK: Audio

    private func startEngine() {
        guard !engine.isRunning else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .measurement,
                                    options: [.defaultToSpeaker, .allowBluetoothA2DP])
            try session.setPreferredIOBufferDuration(0.005)   // small hardware buffers = quick taps
            try session.setActive(true)
        } catch { print("session:", error) }

        if didSetUp {   // coming back from the background: nodes are already wired
            do { try engine.start() } catch { print("engine:", error) }
            return
        }
        didSetUp = true

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        let rate = format.sampleRate
        guard rate > 0 else { return }

        // Reference tone player
        let outFormat = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        let src = tone
        src.sampleRate = rate
        let node = AVAudioSourceNode(format: outFormat) { _, _, frames, abl in
            src.render(frames: Int(frames), into: abl)
            return noErr
        }
        toneNode = node
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: outFormat)

        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            guard let ch = buffer.floatChannelData?[0] else { return }
            let chunk = Array(UnsafeBufferPointer(start: ch, count: Int(buffer.frameLength)))
            Task { @MainActor in self?.ingest(chunk, rate: rate) }
        }

        do { try engine.start() } catch { print("engine:", error) }

        silenceTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkSilence() }
        }
    }

    private var windowSize: Int { target.frequency < 130 ? 8192 : 4096 }   // low strings need a longer look
    private var lastRMS: Float = 0
    private var noiseFloor: Float = 0
    private var lastLoud = Date.distantPast
    private var onsetTime = Date.distantPast

    private func ingest(_ chunk: [Float], rate: Double) {
        samples.append(contentsOf: chunk)
        guard samples.count >= windowSize else { return }
        let window = Array(samples.suffix(windowSize))
        samples.removeFirst(samples.count - (windowSize - 1024))   // new reading every 1024 samples (~20 ms)

        // Ignore our own reference tone and anything too quiet to be a plucked string
        let level = YIN.rms(window)
        // Adaptive gate: measurement mode switches off the phone's auto-gain, so a soft pluck is very
        // quiet. Instead of a fixed volume, listen for anything clearly above the room's own noise.
        if level < noiseFloor * 1.5 || noiseFloor == 0 { noiseFloor = noiseFloor == 0 ? level : noiseFloor * 0.9 + level * 0.1 }
        let gate = max(0.0008, noiseFloor * 3)
        guard !tone.isSounding, level > gate else { lastRMS = level; return }

        // A new pluck (sudden jump in loudness, or first sound after quiet) starts a settling period:
        // the attack is noisy and a hard pluck sounds sharp for a moment, so skip the first 150 ms.
        let now = Date()
        if (level > lastRMS * 2.2 && level > gate * 2) || now.timeIntervalSince(lastLoud) > 0.4 { onsetTime = now }
        lastLoud = now
        lastRMS = level
        guard now.timeIntervalSince(onsetTime) > 0.1 else { return }

        Task.detached(priority: .userInitiated) {
            let f = YIN.pitch(window, sampleRate: rate).map { Refine.frequency(window, sampleRate: rate, near: $0) }
            await MainActor.run { if let f { self.heard(f) } }
        }
    }

    private func heard(_ f: Double) {
        let string = lockedString ?? GuitarString.nearest(to: f, in: tuning)
        // Guitar strings ring with strong overtones; fold an octave error back toward the target.
        var f = f
        while centsOff(f, string.frequency) > 700 { f /= 2 }
        while centsOff(f, string.frequency) < -700 { f *= 2 }

        if string != target { recent.removeAll() }
        target = string

        // Median of the last 3 readings drops a stray octave jump; a light running average then
        // steadies the needle without the lag a long median had.
        recent.append(f)
        if recent.count > 3 { recent.removeFirst() }
        let median = recent.sorted()[recent.count / 2]
        let raw = centsOff(median, string.frequency)
        let smoothed = hearing && abs(raw - cents) < 30 ? cents + (raw - cents) * 0.45 : raw

        frequency = median
        let c = max(-50, min(50, smoothed))
        withAnimation(.linear(duration: 0.06)) {
            cents = c
            hearing = true
        }
        lastHeard = Date()

        // Add up in-tune time instead of demanding one unbroken stretch: thin strings fade fast
        // and wobble, so a single stray reading used to reset the clock and the tick never came.
        // Only a clearly-off reading (outside +-12 cents) or a different string starts over.
        let now = Date()
        let step = min(now.timeIntervalSince(lastReading), 0.1)
        lastReading = now
        if string.number != inTuneString { inTuneTime = 0; inTuneString = string.number }
        if abs(c) <= Self.inTuneCents {
            inTuneTime += step
            if inTuneTime >= 0.3, !tuned.contains(string.number) {
                tuned.insert(string.number)
                haptic.notificationOccurred(.success)
            }
        } else if abs(c) > 12 {
            inTuneTime = 0
        }
    }

    private var lastReading = Date.distantPast
    private var inTuneTime: TimeInterval = 0
    private var inTuneString = 0

    private func checkSilence() {
        if hearing && Date().timeIntervalSince(lastHeard) > 1.5 {
            withAnimation(.easeOut(duration: 0.3)) { hearing = false }
            recent.removeAll()
            inTuneTime = 0
        }
        isPlayingTone = tone.isSounding
    }

    private func playTone(_ string: GuitarString) {
        if !engine.isRunning { startEngine() }
        tone.play(frequency: string.frequency)
        isPlayingTone = true
    }
}

/// A soft plucked-string sound so beginners can hear the note they are aiming for.
/// Written from the main thread, read from the audio thread; small races here are harmless.
final class ToneSource {
    var sampleRate: Double = 48000
    private var frequency: Double = 110
    private var phase: Double = 0
    private var age: Double = 10
    private let length: Double = 2.0

    var isSounding: Bool { age < length + 0.3 }   // +0.3 s so the room echo is ignored too

    func play(frequency: Double) {
        self.frequency = frequency
        phase = 0
        age = 0
    }

    func render(frames: Int, into abl: UnsafeMutablePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(abl)
        let step = 1.0 / sampleRate
        for i in 0..<frames {
            var v: Float = 0
            if age < length {
                let attack = min(1, age / 0.01)
                let env = attack * exp(-age * 2.2)
                let p = phase * 2 * .pi
                v = Float(env * (0.6 * sin(p) + 0.25 * sin(2 * p) + 0.12 * sin(3 * p)) * 0.5)
                phase += frequency * step
                if phase > 1 { phase -= 1 }
            }
            age += step
            for b in buffers {
                b.mData?.assumingMemoryBound(to: Float.self)[i] = v
            }
        }
    }
}
