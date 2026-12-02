import Accelerate
import Foundation

/// How loud a track is, in 30 ms frames (dB relative to full scale), and what to do about
/// it. A raw microphone is often far below a call's level: the input volume is low, the
/// speaker sits away from the laptop, and the calling app's own gain control is not in
/// what we record. Whisper reads such a track badly, so it is brought up first.
enum Levels {
    static let frame = 0.03

    /// Appends the level of every whole frame in `samples`.
    static func append(_ samples: UnsafePointer<Float>, count: Int, frameSize: Int, to levels: inout [Float]) {
        var offset = 0
        while offset + frameSize <= count {
            var rms: Float = 0
            vDSP_rmsqv(samples + offset, 1, &rms, vDSP_Length(frameSize))
            levels.append(20 * log10(rms + 1e-9))
            offset += frameSize
        }
    }

    /// The gain, 0...30 dB, that brings quiet speech to an ordinary level: the loud frames
    /// (the 90th percentile) of `speech`, the levels of the frames that are speech, to
    /// -20 dB. Speech that is already there, or louder, gets 0.
    static func gain(_ speech: [Float]) -> Float {
        guard speech.count >= 20 else { return 0 }
        let loud = speech.sorted()[speech.count * 90 / 100]
        return min(max(-20 - loud, 0), 30)
    }

    /// A gain smaller than this changes nothing for Whisper and is not applied.
    static let least: Float = 3

    /// Multiplies by `gain` dB and clips to full scale.
    static func apply(_ gain: Float, to samples: UnsafeMutablePointer<Float>, count: Int) {
        guard gain >= least, count > 0 else { return }
        var factor = powf(10, gain / 20)
        vDSP_vsmul(samples, 1, &factor, samples, 1, vDSP_Length(count))
        var (low, high): (Float, Float) = (-1, 1)
        vDSP_vclip(samples, 1, &low, &high, samples, 1, vDSP_Length(count))
    }
}

/// A band-pass for the band a voice lives in, 300-3400 Hz. A room's noise is mostly below
/// it (fans, hum), so in this band quiet speech stands 15-20 dB above the noise where over
/// the whole spectrum it stands 5-8 dB above: this is what speech is looked for in.
final class VoiceBand {
    private let setup: vDSP_biquad_SetupD?
    private var delay = [Double](repeating: 0, count: 2 * 2 + 2)
    private var input: [Double] = []
    private var output: [Double] = []

    init(sampleRate: Double) {
        func section(_ frequency: Double, highPass: Bool) -> [Double] {
            let w = 2 * Double.pi * frequency / sampleRate
            let alpha = sin(w) / (2 * 0.7071)
            let c = cos(w)
            let a0 = 1 + alpha
            let b: [Double] = highPass ? [(1 + c) / 2, -(1 + c), (1 + c) / 2] : [(1 - c) / 2, 1 - c, (1 - c) / 2]
            return [b[0] / a0, b[1] / a0, b[2] / a0, -2 * c / a0, (1 - alpha) / a0]
        }
        let coefficients = section(300, highPass: true) + section(min(3400, sampleRate * 0.45), highPass: false)
        setup = vDSP_biquad_CreateSetupD(coefficients, 2)
    }

    deinit {
        if let setup { vDSP_biquad_DestroySetupD(setup) }
    }

    /// Filters `count` samples into `result` (which must hold as many); state carries over
    /// from call to call.
    func filter(_ samples: UnsafePointer<Float>, count: Int, into result: UnsafeMutablePointer<Float>) {
        guard let setup, count > 0 else { return }
        if input.count < count {
            input = [Double](repeating: 0, count: count)
            output = [Double](repeating: 0, count: count)
        }
        vDSP_vspdp(samples, 1, &input, 1, vDSP_Length(count))
        vDSP_biquadD(setup, &delay, input, 1, &output, 1, vDSP_Length(count))
        vDSP_vdpsp(output, 1, result, 1, vDSP_Length(count))
    }
}
