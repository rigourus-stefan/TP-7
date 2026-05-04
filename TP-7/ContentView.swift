import SwiftUI
import AVFoundation
import Combine
import Accelerate

// MARK: - EQ Band Model
struct EQBand: Identifiable {
    let id: Int
    var frequency: Float
    var gain: Float      // -24 to +24 dB
    var bandwidth: Float // Q width
    var filterType: AVAudioUnitEQFilterType
    var name: String
}

// MARK: - Player Model
@MainActor
class PlayerModel: ObservableObject {
    @Published var isPlaying = false
    @Published var playbackTime: Double = 0
    @Published var duration: Double = 1
    @Published var currentTrackName: String? = nil
    @Published var pitchValue: Double = 0
    @Published var rateValue: Double = 1.0
    @Published var eqBands: [EQBand] = [
        EQBand(id: 0, frequency: 80,   gain: 0, bandwidth: 1.0, filterType: .lowShelf,    name: "LOW"),
        EQBand(id: 1, frequency: 250,  gain: 0, bandwidth: 1.0, filterType: .parametric,  name: "LO-MID"),
        EQBand(id: 2, frequency: 1000, gain: 0, bandwidth: 1.0, filterType: .parametric,  name: "MID"),
        EQBand(id: 3, frequency: 4000, gain: 0, bandwidth: 1.0, filterType: .parametric,  name: "HI-MID"),
        EQBand(id: 4, frequency: 12000,gain: 0, bandwidth: 1.0, filterType: .highShelf,   name: "HIGH"),
    ]
    var isScrubbing = false

    private var engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    private var pitchNode = AVAudioUnitTimePitch()
    private var eqNode = AVAudioUnitEQ(numberOfBands: 5)
    private var sampleRate: Double = 44100
    private var totalFrames: Int = 0
    private var samples: [[Float]] = []
    private var channelCount: Int = 2
    private var playhead: Double = 0
    private var playbackRate: Double = 0
    private var targetRate: Double = 0
    private var timer: Timer?

    func loadFile(_ url: URL) {
        timer?.invalidate()
        engine.stop()
        sourceNode = nil
        isPlaying = false
        playhead = 0
        playbackRate = 0
        targetRate = 0
        pitchValue = 0
        rateValue = 1.0

        guard url.startAccessingSecurityScopedResource() else { return }

        do {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let dest = docs.appendingPathComponent(url.lastPathComponent)
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.copyItem(at: url, to: dest)
            url.stopAccessingSecurityScopedResource()

            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)

            let audioFile = try AVAudioFile(forReading: dest)
            sampleRate = audioFile.processingFormat.sampleRate
            totalFrames = Int(audioFile.length)
            channelCount = Int(audioFile.processingFormat.channelCount)
            duration = Double(totalFrames) / sampleRate
            currentTrackName = url.deletingPathExtension().lastPathComponent

            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: audioFile.processingFormat,
                frameCapacity: AVAudioFrameCount(totalFrames)
            ) else { return }
            try audioFile.read(into: buffer)
            buffer.frameLength = AVAudioFrameCount(totalFrames)

            samples = []
            for c in 0..<channelCount {
                var channelSamples = [Float](repeating: 0, count: totalFrames)
                if let src = buffer.floatChannelData?[c] {
                    channelSamples.withUnsafeMutableBufferPointer { ptr in
                        ptr.baseAddress?.initialize(from: src, count: totalFrames)
                    }
                }
                samples.append(channelSamples)
            }

            setupEngine()

            timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
                Task { @MainActor in
                    if !self.isScrubbing {
                        self.playbackTime = self.playhead / self.sampleRate
                    }
                }
            }

        } catch {
            url.stopAccessingSecurityScopedResource()
            print("Load error: \(error)")
        }
    }

    private func setupEngine() {
        engine = AVAudioEngine()
        pitchNode = AVAudioUnitTimePitch()
        pitchNode.pitch = Float(pitchValue)
        pitchNode.rate = Float(rateValue)
        pitchNode.overlap = 8.0

        eqNode = AVAudioUnitEQ(numberOfBands: 5)
        for (i, band) in eqBands.enumerated() {
            eqNode.bands[i].filterType = band.filterType
            eqNode.bands[i].frequency = band.frequency
            eqNode.bands[i].gain = band.gain
            eqNode.bands[i].bandwidth = band.bandwidth
            eqNode.bands[i].bypass = false
        }

        let format = AVAudioFormat(
            standardFormatWithSampleRate: sampleRate,
            channels: AVAudioChannelCount(channelCount)
        )!

        let samplesRef = samples
        let totalFramesRef = totalFrames
        let channelCountRef = channelCount

        sourceNode = AVAudioSourceNode(format: format) { [weak self] _, _, frameCount, audioBufferList -> OSStatus in
            guard let self = self else { return noErr }

            let ablPointer = UnsafeMutableAudioBufferListPointer(audioBufferList)
            let framesToRender = Int(frameCount)
            let currentRate = self.playbackRate
            let rate = currentRate + (self.targetRate - currentRate) * 0.3

            for i in 0..<framesToRender {
                let pos = self.playhead
                let intPos = Int(pos)
                let frac = pos - Double(intPos)

                for c in 0..<channelCountRef {
                    guard c < ablPointer.count,
                          let ptr = ablPointer[c].mData?.assumingMemoryBound(to: Float.self) else { continue }

                    let sample0: Float
                    let sample1: Float

                    if rate >= 0 {
                        let idx0 = max(0, min(totalFramesRef - 1, intPos))
                        let idx1 = max(0, min(totalFramesRef - 1, intPos + 1))
                        sample0 = c < samplesRef.count ? samplesRef[c][idx0] : 0
                        sample1 = c < samplesRef.count ? samplesRef[c][idx1] : 0
                    } else {
                        let idx0 = max(0, min(totalFramesRef - 1, intPos))
                        let idx1 = max(0, min(totalFramesRef - 1, intPos - 1))
                        sample0 = c < samplesRef.count ? samplesRef[c][idx0] : 0
                        sample1 = c < samplesRef.count ? samplesRef[c][idx1] : 0
                    }

                    ptr[i] = sample0 + Float(frac) * (sample1 - sample0)
                }

                self.playhead += rate
                self.playbackRate = rate

                if self.playhead >= Double(totalFramesRef) {
                    self.playhead = Double(totalFramesRef) - 1
                    self.targetRate = 0
                    self.playbackRate = 0
                }
                if self.playhead < 0 {
                    self.playhead = 0
                    self.targetRate = 0
                    self.playbackRate = 0
                }
            }

            return noErr
        }

        guard let sourceNode = sourceNode else { return }
        engine.attach(sourceNode)
        engine.attach(pitchNode)
        engine.attach(eqNode)
        engine.connect(sourceNode, to: eqNode, format: format)
        engine.connect(eqNode, to: pitchNode, format: format)
        engine.connect(pitchNode, to: engine.mainMixerNode, format: format)

        do {
            try engine.start()
        } catch {
            print("Engine error: \(error)")
        }
    }

    func setEQGain(_ gain: Float, for bandIndex: Int) {
        guard bandIndex < eqBands.count else { return }
        eqBands[bandIndex].gain = gain
        eqNode.bands[bandIndex].gain = gain
    }

    func setEQFrequency(_ freq: Float, for bandIndex: Int) {
        guard bandIndex < eqBands.count else { return }
        eqBands[bandIndex].frequency = freq
        eqNode.bands[bandIndex].frequency = freq
    }

    func setEQBandwidth(_ bw: Float, for bandIndex: Int) {
        guard bandIndex < eqBands.count else { return }
        eqBands[bandIndex].bandwidth = bw
        eqNode.bands[bandIndex].bandwidth = bw
    }

    func resetEQ() {
        for i in 0..<eqBands.count {
            eqBands[i].gain = 0
            eqNode.bands[i].gain = 0
        }
    }

    func resetAll() {
        resetEQ()
        setPitch(0)
        setRate(1.0)
    }

    func setPitch(_ cents: Double) {
        pitchValue = cents
        pitchNode.pitch = Float(cents)
    }

    func setRate(_ rate: Double) {
        rateValue = rate
        pitchNode.rate = Float(rate)
    }

    func scrub(delta: Double) {
        guard abs(delta) > 0.1 else {
            targetRate = 0
            return
        }
        let absDelta = abs(delta)
        let direction: Double = delta > 0 ? 1 : -1
        let speed = min(absDelta * 0.5, 16.0)
        targetRate = direction * speed
        playbackTime = playhead / sampleRate
    }

    func play(from time: Double? = nil) {
        let startTime = time ?? playbackTime
        playhead = startTime * sampleRate
        targetRate = 1.0
        isPlaying = true
    }

    func pause() {
        targetRate = 0
        playbackRate = 0
        isPlaying = false
    }

    func togglePlayback() {
        if isPlaying { pause() } else { play() }
    }

    func seek(to seconds: Double) {
        playhead = seconds * sampleRate
        playbackTime = seconds
        if isPlaying { play(from: seconds) }
    }

    func stop() {
        targetRate = 0
        playbackRate = 0
        playhead = 0
        playbackTime = 0
        isPlaying = false
    }

    func endScrub() {
        isScrubbing = false
        if isPlaying { targetRate = 1.0 } else { targetRate = 0; playbackRate = 0 }
    }
}

// MARK: - EQ Curve View
struct EQCurveView: View {
    let bands: [EQBand]
    var onBandDrag: ((Int, Float, Float?) -> Void)? = nil

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height

            ZStack {
                Canvas { ctx, size in
                    let gainLines: [Float] = [-24, -12, 0, 12, 24]
                    for gain in gainLines {
                        let y = gainToY(gain, height: size.height)
                        var path = Path()
                        path.move(to: CGPoint(x: 0, y: y))
                        path.addLine(to: CGPoint(x: size.width, y: y))
                        ctx.stroke(path, with: .color(gain == 0 ?
                            Color(white: 0.3) : Color(white: 0.15)), lineWidth: gain == 0 ? 1 : 0.5)
                    }

                    let curve = buildCurve(width: size.width, height: size.height)
                    ctx.stroke(curve, with: .color(Color(red: 0.4, green: 0.8, blue: 1.0).opacity(0.9)), lineWidth: 2)

                    var fill = curve
                    fill.addLine(to: CGPoint(x: size.width, y: size.height / 2))
                    fill.addLine(to: CGPoint(x: 0, y: size.height / 2))
                    fill.closeSubpath()
                    ctx.fill(fill, with: .color(Color(red: 0.4, green: 0.8, blue: 1.0).opacity(0.08)))

                    for band in bands {
                        let x = freqToX(band.frequency, width: size.width)
                        let y = gainToY(band.gain, height: size.height)
                        let dotPath = Path(ellipseIn: CGRect(x: x - 5, y: y - 5, width: 10, height: 10))
                        ctx.fill(dotPath, with: .color(Color(red: 0.4, green: 0.8, blue: 1.0)))
                        ctx.stroke(dotPath, with: .color(Color(white: 0.2)), lineWidth: 1)
                    }
                }

                ForEach(bands) { band in
                    Circle()
                        .fill(Color.white.opacity(0.001))
                        .frame(width: 36, height: 36)
                        .position(
                            x: freqToX(band.frequency, width: w),
                            y: gainToY(band.gain, height: h)
                        )
                        .gesture(
                            DragGesture(minimumDistance: 0, coordinateSpace: .named("eqCanvas"))
                                .onChanged { value in
                                    let newGain = max(-24, min(24, yToGain(value.location.y, height: h)))
                                    let newFreq: Float? = band.filterType == .parametric
                                        ? max(20, min(20000, xToFreq(value.location.x, width: w)))
                                        : nil
                                    onBandDrag?(band.id, newGain, newFreq)
                                }
                        )
                }
            }
            .coordinateSpace(name: "eqCanvas")
        }
    }

    private func freqToX(_ freq: Float, width: CGFloat) -> CGFloat {
        let minLog = log10(Float(20))
        let maxLog = log10(Float(20000))
        let normalized = (log10(freq) - minLog) / (maxLog - minLog)
        return CGFloat(normalized) * width
    }

    private func gainToY(_ gain: Float, height: CGFloat) -> CGFloat {
        let normalized = (gain + 24) / 48
        return height - CGFloat(normalized) * height
    }

    private func yToGain(_ y: CGFloat, height: CGFloat) -> Float {
        Float(1.0 - y / height) * 48 - 24
    }

    private func buildCurve(width: CGFloat, height: CGFloat) -> Path {
        var path = Path()
        let steps = Int(width)
        for i in 0...steps {
            let x = CGFloat(i)
            let freq = xToFreq(x, width: width)
            let totalGain = totalGainAt(freq: freq)
            let y = gainToY(totalGain, height: height)
            if i == 0 { path.move(to: CGPoint(x: x, y: y)) }
            else { path.addLine(to: CGPoint(x: x, y: y)) }
        }
        return path
    }

    private func xToFreq(_ x: CGFloat, width: CGFloat) -> Float {
        let minLog = log10(Float(20))
        let maxLog = log10(Float(20000))
        let normalized = Float(x / width)
        return pow(10, minLog + normalized * (maxLog - minLog))
    }

    private func totalGainAt(freq: Float) -> Float {
        var total: Float = 0
        for band in bands { total += gainAt(freq: freq, band: band) }
        return max(-24, min(24, total))
    }

    private func gainAt(freq: Float, band: EQBand) -> Float {
        let f0 = band.frequency
        let gain = band.gain
        let bw = max(0.1, band.bandwidth)
        switch band.filterType {
        case .lowShelf:
            return gain / (1 + pow(freq / f0, 4))
        case .highShelf:
            return gain / (1 + pow(f0 / freq, 4))
        case .parametric:
            return gain * exp(-0.5 * pow(log2(freq / f0) / bw, 2))
        default:
            return 0
        }
    }
}

// MARK: - EQ View
struct EQView: View {
    @ObservedObject var model: PlayerModel
    @Environment(\.dismiss) var dismiss
    @State private var selectedBand: Int = 2

    var body: some View {
        ZStack {
            Color(red: 0.08, green: 0.08, blue: 0.08).ignoresSafeArea()

            VStack(spacing: 0) {

                // Header
                HStack {
                    Text("EQ")
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundColor(Color(white: 0.5))
                    Spacer()
                    Button {
                        model.resetEQ()
                    } label: {
                        Text("FLAT")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Color(white: 0.3))
                    }
                    Button {
                        dismiss()
                    } label: {
                        Text("DONE")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Color(red: 0.4, green: 0.8, blue: 1.0))
                    }
                    .padding(.leading, 16)
                }
                .padding(.horizontal, 20)
                .padding(.top, 20)
                .padding(.bottom, 12)

                // EQ Curve
                ZStack {
                    Color(white: 0.04)
                    EQCurveView(bands: model.eqBands) { bandIndex, gain, freq in
                        model.setEQGain(gain, for: bandIndex)
                        if let freq { model.setEQFrequency(freq, for: bandIndex) }
                        selectedBand = bandIndex
                    }
                }
                .frame(height: 160)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(white: 0.12), lineWidth: 0.5))
                .padding(.horizontal, 20)

                // Frequency labels
                HStack {
                    ForEach(["20", "100", "500", "2k", "10k", "20k"], id: \.self) { label in
                        Text(label)
                            .font(.system(size: 7, design: .monospaced))
                            .foregroundColor(Color(white: 0.2))
                        if label != "20k" { Spacer() }
                    }
                }
                .padding(.horizontal, 22)
                .padding(.top, 4)

                // Band selector
                HStack(spacing: 0) {
                    ForEach(model.eqBands) { band in
                        Button {
                            selectedBand = band.id
                        } label: {
                            VStack(spacing: 2) {
                                Text(band.name)
                                    .font(.system(size: 8, weight: .medium, design: .monospaced))
                                    .foregroundColor(selectedBand == band.id ?
                                        Color(red: 0.4, green: 0.8, blue: 1.0) : Color(white: 0.3))
                                Text("\(Int(band.frequency)) Hz")
                                    .font(.system(size: 7, design: .monospaced))
                                    .foregroundColor(Color(white: 0.2))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(selectedBand == band.id ?
                                Color(white: 0.1) : Color.clear)
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .overlay(
                    Rectangle()
                        .fill(Color(white: 0.12))
                        .frame(height: 0.5),
                    alignment: .bottom
                )

                // Selected band controls
                if selectedBand < model.eqBands.count {
                    let band = model.eqBands[selectedBand]

                    VStack(spacing: 16) {

                        // Gain
                        VStack(spacing: 4) {
                            HStack {
                                Text("GAIN")
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundColor(Color(white: 0.3))
                                Spacer()
                                Text(String(format: "%+.1f dB", band.gain))
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundColor(Color(red: 0.4, green: 0.8, blue: 1.0))
                            }
                            Slider(value: Binding(
                                get: { Double(band.gain) },
                                set: { model.setEQGain(Float($0), for: selectedBand) }
                            ), in: -24...24)
                            .tint(Color(red: 0.4, green: 0.8, blue: 1.0))
                        }

                        // Frequency (only for parametric bands)
                        if band.filterType == .parametric {
                            VStack(spacing: 4) {
                                HStack {
                                    Text("FREQ")
                                        .font(.system(size: 9, design: .monospaced))
                                        .foregroundColor(Color(white: 0.3))
                                    Spacer()
                                    Text(freqLabel(band.frequency))
                                        .font(.system(size: 9, design: .monospaced))
                                        .foregroundColor(Color(red: 0.4, green: 0.8, blue: 1.0))
                                }
                                Slider(value: Binding(
                                    get: { Double(log10(band.frequency)) },
                                    set: { model.setEQFrequency(Float(pow(10, $0)), for: selectedBand) }
                                ), in: Double(log10(Float(20)))...Double(log10(Float(20000))))
                                .tint(Color(red: 0.4, green: 0.8, blue: 1.0))
                            }

                            // Q / Bandwidth
                            VStack(spacing: 4) {
                                HStack {
                                    Text("Q")
                                        .font(.system(size: 9, design: .monospaced))
                                        .foregroundColor(Color(white: 0.3))
                                    Spacer()
                                    Text(String(format: "%.2f", band.bandwidth))
                                        .font(.system(size: 9, design: .monospaced))
                                        .foregroundColor(Color(red: 0.4, green: 0.8, blue: 1.0))
                                }
                                Slider(value: Binding(
                                    get: { Double(band.bandwidth) },
                                    set: { model.setEQBandwidth(Float($0), for: selectedBand) }
                                ), in: 0.1...4.0)
                                .tint(Color(red: 0.4, green: 0.8, blue: 1.0))
                            }
                        }

                        // Reset band
                        Button {
                            model.setEQGain(0, for: selectedBand)
                        } label: {
                            Text("RESET BAND")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundColor(Color(white: 0.25))
                                .padding(.vertical, 6)
                                .padding(.horizontal, 12)
                                .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color(white: 0.15), lineWidth: 0.5))
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 20)
                }

                Spacer()
            }
        }
    }

    func freqLabel(_ freq: Float) -> String {
        if freq >= 1000 {
            return String(format: "%.1f kHz", freq / 1000)
        }
        return String(format: "%.0f Hz", freq)
    }
}

// MARK: - Content View
struct ContentView: View {
    @StateObject private var model = PlayerModel()
    @State private var showFilePicker = false
    @State private var showEQ = false
    @State private var rotation: Double = 0
    @State private var isScrubbing = false
    @State private var lastAngle: Double = 0

    var body: some View {
        ZStack {
            Color(red: 0.1, green: 0.1, blue: 0.1)
                .ignoresSafeArea()

            VStack(spacing: 0) {

                HStack(alignment: .top) {
                    Text("TP–7")
                        .font(.system(size: 13, weight: .medium, design: .monospaced))
                        .foregroundColor(Color(white: 0.55))

                    Spacer()

                    VStack(alignment: .trailing, spacing: 1) {
                        Text(model.currentTrackName?.prefix(10) ?? "––––––––")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundColor(.white)
                            .lineLimit(1)
                        Text(timeString(model.playbackTime))
                            .font(.system(size: 9, weight: .regular, design: .monospaced))
                            .foregroundColor(Color(white: 0.7))
                        Text(model.isPlaying ? "▶" : "■")
                            .font(.system(size: 7, design: .monospaced))
                            .foregroundColor(Color(white: 0.6))
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(Color(white: 0.04))
                    .cornerRadius(2)
                    .overlay(
                        RoundedRectangle(cornerRadius: 2)
                            .stroke(Color(white: 0.2), lineWidth: 0.5)
                    )
                    .onTapGesture {
                        showFilePicker = true
                    }
                }
                .padding(.horizontal, 24)
                .padding(.top, 56)
                .padding(.bottom, 8)

                ZStack {
                    Circle()
                        .fill(Color(red: 0.14, green: 0.14, blue: 0.14))
                        .frame(width: 290, height: 290)

                    Circle()
                        .stroke(Color(white: 0.22), lineWidth: 1)
                        .frame(width: 290, height: 290)

                    ForEach(0..<16) { i in
                        Rectangle()
                            .fill(Color(white: 0.28))
                            .frame(width: 0.8, height: 105)
                            .offset(y: -52)
                            .rotationEffect(.degrees(Double(i) * (360.0 / 16.0)))
                    }

                    Circle()
                        .stroke(Color(white: 0.18), lineWidth: 1)
                        .frame(width: 155, height: 155)

                    Circle()
                        .fill(Color(red: 0.11, green: 0.11, blue: 0.11))
                        .frame(width: 153, height: 153)

                    ForEach(0..<8) { i in
                        Rectangle()
                            .fill(Color(white: 0.25))
                            .frame(width: 0.8, height: 38)
                            .offset(y: -19)
                            .rotationEffect(.degrees(Double(i) * 45))
                    }

                    Circle()
                        .fill(Color(red: 0.08, green: 0.08, blue: 0.08))
                        .frame(width: 62, height: 62)

                    Circle()
                        .stroke(Color(white: 0.28), lineWidth: 1.5)
                        .frame(width: 62, height: 62)

                    ForEach(0..<3) { i in
                        Circle()
                            .fill(Color(white: 0.35))
                            .frame(width: 4, height: 4)
                            .offset(y: -12)
                            .rotationEffect(.degrees(Double(i) * 120))
                    }

                    Circle()
                        .fill(Color(white: 0.3))
                        .frame(width: 6, height: 6)

                    if model.currentTrackName == nil {
                        Text("tap display\nto load file")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Color(white: 0.2))
                            .multilineTextAlignment(.center)
                    }
                }
                .rotationEffect(.degrees(rotation))
                .gesture(
                    DragGesture()
                        .onChanged { value in
                            guard model.currentTrackName != nil else { return }
                            let center = CGPoint(x: 145, y: 145)
                            let vector = CGPoint(
                                x: value.location.x - center.x,
                                y: value.location.y - center.y
                            )
                            let angle = atan2(vector.y, vector.x) * 180 / .pi

                            if !isScrubbing {
                                lastAngle = angle
                                isScrubbing = true
                                model.isScrubbing = true
                            }

                            var delta = angle - lastAngle
                            if delta > 180 { delta -= 360 }
                            if delta < -180 { delta += 360 }
                            lastAngle = angle
                            rotation += delta

                            model.scrub(delta: delta)
                        }
                        .onEnded { _ in
                            isScrubbing = false
                            model.endScrub()
                        }
                )
                .onTapGesture {
                    model.togglePlayback()
                }

                Spacer()

                // Speed slider
                VStack(spacing: 4) {
                    HStack {
                        Text("SPEED")
                            .font(.system(size: 8, design: .monospaced))
                            .foregroundColor(Color(white: 0.3))
                        Spacer()
                        Text(String(format: "%.2fx", model.rateValue))
                            .font(.system(size: 8, design: .monospaced))
                            .foregroundColor(Color(white: 0.25))
                        Button {
                            model.setRate(1.0)
                        } label: {
                            Text("RESET")
                                .font(.system(size: 8, design: .monospaced))
                                .foregroundColor(Color(white: 0.25))
                        }
                        .padding(.leading, 8)
                    }
                    HStack(spacing: 8) {
                        Text("¼")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(Color(white: 0.3))
                        Slider(value: Binding(
                            get: { model.rateValue },
                            set: { model.setRate($0) }
                        ), in: 0.25...2.0)
                        .tint(Color(white: 0.35))
                        Text("2×")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(Color(white: 0.3))
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 8)

                // Pitch slider
                VStack(spacing: 4) {
                    HStack {
                        Text("PITCH")
                            .font(.system(size: 8, design: .monospaced))
                            .foregroundColor(Color(white: 0.3))
                        Spacer()
                        Text("\(Int(model.pitchValue)) ct")
                            .font(.system(size: 8, design: .monospaced))
                            .foregroundColor(Color(white: 0.25))
                        Button {
                            model.setPitch(0)
                        } label: {
                            Text("RESET")
                                .font(.system(size: 8, design: .monospaced))
                                .foregroundColor(Color(white: 0.25))
                        }
                        .padding(.leading, 8)
                    }
                    HStack(spacing: 8) {
                        Text("–")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(Color(white: 0.3))
                        Slider(value: Binding(
                            get: { model.pitchValue },
                            set: { model.setPitch($0) }
                        ), in: -1200...1200)
                        .tint(Color(white: 0.35))
                        Text("+")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(Color(white: 0.3))
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 12)

                // Bottom buttons
                HStack(alignment: .center, spacing: 0) {

                    Circle()
                        .fill(model.isPlaying ? Color.red : Color(white: 0.25))
                        .frame(width: 9, height: 9)
                        .shadow(color: model.isPlaying ? .red : .clear, radius: 5)
                        .padding(.leading, 20)

                    Spacer()

                    HStack(spacing: 0) {
                        Button {} label: {
                            ZStack {
                                Rectangle()
                                    .fill(Color(white: 0.13))
                                    .frame(width: 72, height: 44)
                                    .border(Color(white: 0.2), width: 0.5)
                                Circle()
                                    .fill(Color(white: 0.6))
                                    .frame(width: 10, height: 10)
                            }
                        }

                        Button {
                            model.togglePlayback()
                        } label: {
                            ZStack {
                                Rectangle()
                                    .fill(Color(white: 0.13))
                                    .frame(width: 72, height: 44)
                                    .border(Color(white: 0.2), width: 0.5)
                                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                                    .foregroundColor(Color(white: 0.7))
                                    .font(.system(size: 14))
                            }
                        }

                        Button {
                            model.stop()
                        } label: {
                            ZStack {
                                Rectangle()
                                    .fill(Color(white: 0.13))
                                    .frame(width: 72, height: 44)
                                    .border(Color(white: 0.2), width: 0.5)
                                Rectangle()
                                    .fill(Color(white: 0.6))
                                    .frame(width: 10, height: 10)
                            }
                        }
                    }

                    Spacer()

                    VStack(spacing: 4) {
                        Button {
                            showFilePicker = true
                        } label: {
                            ZStack {
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(Color(white: 0.15))
                                    .frame(width: 24, height: 20)
                                    .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color(white: 0.25), lineWidth: 0.5))
                                Text("+")
                                    .foregroundColor(Color(white: 0.6))
                                    .font(.system(size: 13, weight: .medium))
                            }
                        }
                        Button {
                            model.seek(to: max(0, model.playbackTime - 10))
                        } label: {
                            ZStack {
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(Color(white: 0.15))
                                    .frame(width: 24, height: 20)
                                    .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color(white: 0.25), lineWidth: 0.5))
                                Text("–")
                                    .foregroundColor(Color(white: 0.6))
                                    .font(.system(size: 13, weight: .medium))
                            }
                        }
                    }
                    .padding(.trailing, 16)
                }
                .padding(.bottom, 8)

                // Bottom bar
                HStack {
                    Button {
                        model.resetAll()
                    } label: {
                        Text("RESET")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Color(white: 0.3))
                    }
                    Spacer()
                    Button {
                        showEQ = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 10))
                            Text("EQ")
                                .font(.system(size: 10, design: .monospaced))
                        }
                        .foregroundColor(Color(white: 0.35))
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 40)
            }
        }
        .fileImporter(
            isPresented: $showFilePicker,
            allowedContentTypes: [.audio, .wav, .mp3],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    model.loadFile(url)
                }
            case .failure(let error):
                print("File picker error: \(error)")
            }
        }
        .sheet(isPresented: $showEQ) {
            EQView(model: model)
        }
        .onChange(of: model.playbackTime) { oldTime, newTime in
            if model.isPlaying && !isScrubbing {
                rotation += (newTime - oldTime) * 24
            }
        }
    }

    func timeString(_ seconds: Double) -> String {
        let mins = Int(seconds) / 60
        let secs = Int(seconds) % 60
        return String(format: "%d:%02d", mins, secs)
    }
}
