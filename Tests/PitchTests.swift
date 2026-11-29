import XCTest
@testable import EasyTuner

final class PitchTests: XCTestCase {
    /// A string-like test signal: fundamental plus strong overtones and a little noise.
    func pluck(_ f: Double, rate: Double = 48000, n: Int = 4096, fundamental: Double = 0.4) -> [Float] {
        (0..<n).map { i in
            let t = Double(i) / rate
            let p = 2 * Double.pi * f * t
            let v = fundamental * sin(p) + 0.5 * sin(2 * p) + 0.3 * sin(3 * p) + 0.15 * sin(4 * p)
            return Float(v * 0.3 + Double.random(in: -0.005...0.005))
        }
    }

    func testEveryStringIsFoundWithinTwoCents() {
        for s in GuitarString.standard {
            for rate in [44100.0, 48000.0] {
                let f = YIN.pitch(pluck(s.frequency, rate: rate), sampleRate: rate)
                XCTAssertNotNil(f, "\(s.name)\(s.octave) at \(rate)")
                XCTAssertLessThan(abs(centsOff(f!, s.frequency)), 2, "\(s.name)\(s.octave) at \(rate): got \(f!)")
            }
        }
    }

    func testDetuneDirection() {
        let low = YIN.pitch(pluck(108), sampleRate: 48000)!
        XCTAssertLessThan(centsOff(low, 110), -20)
        let high = YIN.pitch(pluck(112), sampleRate: 48000)!
        XCTAssertGreaterThan(centsOff(high, 110), 20)
    }

    func testNearestString() {
        XCTAssertEqual(GuitarString.nearest(to: 80).number, 6)
        XCTAssertEqual(GuitarString.nearest(to: 150).number, 4)
        XCTAssertEqual(GuitarString.nearest(to: 240).number, 2)
        XCTAssertEqual(GuitarString.nearest(to: 335).number, 1)
    }

    func testDropD() {
        let low = Tuning.dropD.strings[0]
        XCTAssertEqual(low.name, "D")
        let f = YIN.pitch(pluck(low.frequency), sampleRate: 48000)!
        XCTAssertLessThan(abs(centsOff(f, 73.42)), 2, "got \(f)")
        XCTAssertEqual(GuitarString.nearest(to: 74, in: .dropD).name, "D")
        XCTAssertEqual(GuitarString.nearest(to: 74, in: .dropD).number, 6)
        XCTAssertEqual(GuitarString.nearest(to: 110, in: .dropD).number, 5)
        XCTAssertEqual(Tuning.dropD.notes, "D A D G B E")
        XCTAssertEqual(Tuning.doubleDropD.notes, "D A D G B D")
        XCTAssertEqual(Tuning.dropC.notes, "C G C F A D")
        XCTAssertEqual(Tuning.dropA.notes, "A E A D F# B")
        XCTAssertEqual(Tuning.dropA.strings[0].frequency, 55, accuracy: 0.01)
    }

    func testUkuleleAndBanjo() {
        XCTAssertEqual(Tuning.ukulele.notes, "G C E A")
        XCTAssertEqual(Tuning.banjo.notes, "G D G B D")
        for t in [Tuning.ukulele, .banjo] {
            for s in t.strings {
                let f = YIN.pitch(pluck(s.frequency), sampleRate: 48000)!
                XCTAssertLessThan(abs(centsOff(f, s.frequency)), 2, "\(t) \(s.name): got \(f)")
                XCTAssertEqual(GuitarString.nearest(to: s.frequency * 1.005, in: t).number, s.number)
            }
        }
        XCTAssertEqual(HeadstockStyle.peg(for: 5, tuning: .banjo, style: .threeAndThree).slot, -1)
        XCTAssertTrue(HeadstockStyle.peg(for: 4, tuning: .ukulele, style: .sixInLine).left)
        XCTAssertFalse(HeadstockStyle.peg(for: 1, tuning: .ukulele, style: .sixInLine).left)
    }

    func testSilenceGivesNothing() {
        let noise = (0..<4096).map { _ in Float.random(in: -0.01...0.01) }
        XCTAssertNil(YIN.pitch(noise, sampleRate: 48000))
    }

    /// A realistic pluck: weak fundamental, slightly sharp (inharmonic) overtones that die faster.
    func realPluck(_ f: Double, rate: Double = 48000, n: Int = 4096, t0: Double = 0.3) -> [Float] {
        let w = [0.35, 0.6, 0.4, 0.25, 0.15, 0.1]
        return (0..<n).map { i in
            let t = Double(i) / rate + t0
            var v = 0.0
            for (k, a) in w.enumerated() {
                let h = Double(k + 1)
                v += a * exp(-t * (1.5 + 0.6 * h)) * sin(2 * .pi * h * f * (1 + 1e-4 * h * h).squareRoot() * t + h)
            }
            return Float(v * 0.3 + Double.random(in: -0.003...0.003))
        }
    }

    func testRefinedPitchWithinOneAndAHalfCents() {
        for t in Tuning.allCases {
            for s in t.strings {
                for detune in [-6.0, 0, 6] {
                    let f = s.frequency * pow(2, detune / 1200)
                    let x = realPluck(f)
                    guard let y = YIN.pitch(x, sampleRate: 48000) else { XCTFail("no pitch \(s.name)"); continue }
                    let r = Refine.frequency(x, sampleRate: 48000, near: y)
                    XCTAssertLessThan(abs(centsOff(r, f)), 1.5, "\(t.rawValue) \(s.name)\(s.octave) \(detune)c: got \(r) want \(f)")
                }
            }
        }
    }
}
