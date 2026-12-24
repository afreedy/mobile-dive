import Foundation
import simd

/// One place the bird can be, on a phone 393 points wide and 852 high.
/// The numbers move together on springs, so any pose leads into any other.
struct BirdPose {
    var all: SIMD16<Double>
    init(x: Double, y: Double, width: Double, angle: Double = 0, fold: Double = 0, lift: Double = 0, tail: Double = 0, head: Double = 0, flap: Double = 0) {
        all = SIMD16(x, y, width, angle, fold, lift, tail, head, flap, 0, 0, 0, 0, 0, 0, 0)
    }
    var x: Double { get { all[0] } set { all[0] = newValue } }
    var y: Double { get { all[1] } set { all[1] = newValue } }
    var width: Double { all[2] }
    var angle: Double { get { all[3] } set { all[3] = newValue } }
    var fold: Double { get { all[4] } set { all[4] = newValue } }
    var lift: Double { get { all[5] } set { all[5] = newValue } }
    var tail: Double { all[6] }
    var head: Double { get { all[7] } set { all[7] = newValue } }
    var flap: Double { get { all[8] } set { all[8] = newValue } }
}

/// What the bird is doing. It is how the app says what it is doing.
enum BirdMood: Equatable {
    /// Gliding.
    case ready
    /// Hovering, with the head still. The voice drives the wings.
    case listening
    /// Diving. The wings flick at every step.
    case working
    /// Braking, with the tail spread.
    case done
    /// Gliding small and low, under something to read.
    case low

    var pose: BirdPose {
        switch self {
        case .ready: BirdPose(x: 197, y: 372, width: 610, lift: 0.1)
        case .listening: BirdPose(x: 197, y: 440, width: 500, angle: -0.04, fold: 0.12, lift: 0.1, tail: 0.4, head: 0.16, flap: 0.66)
        case .working: BirdPose(x: 214, y: 340, width: 470, angle: 2.2, fold: 1.02, tail: -0.28)
        case .done: BirdPose(x: 197, y: 420, width: 570, angle: -0.1, lift: 0.62, tail: 0.6, flap: 0.25)
        case .low: BirdPose(x: 197, y: 560, width: 400, lift: 0.1)
        }
    }
    var stiffness: Double { switch self { case .ready, .low: 26; case .listening, .done: 60; case .working: 95 } }
    var beat: Double { switch self { case .listening, .done: 13; default: 11.5 } }
    var glides: Bool { self == .ready || self == .low }
}

/// Moves the bird from what it was doing to what it does now.
struct BirdFlight {
    private(set) var now = BirdMood.ready.pose
    private var speed = SIMD16<Double>.zero
    private var phase = 0.0, time = 0.0, kick = 0.0, voice = 0.0
    private(set) var trail = 0.0, run = 0.0
    var mood = BirdMood.ready

    struct Frame { var pose: BirdPose; var phase = 0.0, bob = 0.0, twist = 0.0, grass = 0.0 }

    /// A step was done.
    mutating func step() { kick = 1 }
    /// Without motion there is only the pose.
    func still() -> Frame { var pose = mood.pose; pose.flap = 0; return Frame(pose: pose) }

    /// `level` is how loud the voice is, from 0 to 1.
    mutating func advance(_ passed: Double, level: Double) -> Frame {
        let dt = min(0.1, max(0, passed)), dive = mood == .working
        time += dt
        kick = max(0, kick - dt * 3.2)
        voice += ((mood == .listening ? level : 0) - voice) * min(1, dt * 12)
        var goal = mood.pose
        if dive { goal.fold -= kick * 0.75 }
        let stiff = mood.stiffness, damp = 2 * stiff.squareRoot() * (mood == .done ? 0.72 : 0.9)
        // Small steps, so a slow frame can't throw the spring.
        for _ in 0..<8 {
            speed += ((goal.all - now.all) * stiff - speed * damp) * (dt / 8)
            now.all += speed * (dt / 8)
        }
        // Now and then a gliding kestrel beats its wings a few times.
        let spell = time.truncatingRemainder(dividingBy: 5.2)
        let burst = mood.glides && spell > 3.2 && spell < 4.7 ? max(0, sin((spell - 3.2) / 1.5 * .pi)) : 0
        phase += dt * (mood.beat + voice * 5)
        trail += ((dive ? 1 : 0) - trail) * min(1, dt * 7)
        run += dt * 420
        let breeze = dive ? 0.0 : 1.0
        var frame = Frame(pose: now, phase: phase)
        frame.pose.flap = now.flap * (mood == .listening ? 0.8 + voice * 0.8 : 1) + burst * 0.75
        frame.bob = -sin(phase - 0.5) * frame.pose.flap * 26
        frame.pose.lift += breeze * sin(time * 0.9) * 0.07 + (dive ? sin(time * 34) * 0.02 : 0)
        frame.pose.angle += breeze * sin(time * 0.55) * 0.03
        frame.pose.x += breeze * sin(time * 0.43) * 5
        frame.pose.y += breeze * sin(time * 0.7) * 5
        if mood.glides { frame.pose.head += sin(time * 0.6) * 0.07 }
        frame.twist = breeze * sin(time * 0.8 + 1) * 0.1
        frame.grass = sin(time * 1.1) * 0.9 + sin(time * 2.7) * 0.35
        return frame
    }
}

struct SkyVertex {
    var place: SIMD2<Float>
    /// Where on the picture. For a dot, its size and nothing.
    var from: SIMD2<Float>
    /// Brighter or darker than the photo. For a dot, how much of it shows.
    var light: Float
    var spare: Float = 0
}

/// One real photo of a kestrel, bent the way a wing bends. The points are read
/// off the photo, 1500 across. A wing's stations go from the shoulder to the tip,
/// each with a place on the front edge and one on the back edge.
enum BirdRig {
    typealias P = SIMD2<Double>
    private typealias Rail = [(front: P, back: P)]
    private static func rail(_ n: [Double]) -> Rail { stride(from: 0, to: n.count, by: 4).map { (P(n[$0], n[$0 + 1]), P(n[$0 + 2], n[$0 + 3])) } }
    private static let left = rail([742,128,690,330, 705,104,648,316, 655,86,575,298, 604,46,500,290, 540,58,430,290, 440,106,358,302, 340,168,286,328, 240,230,214,350, 150,284,112,394, 70,316,44,430, -6,340,-2,436])
    private static let right = rail([868,150,820,340, 905,136,856,354, 975,138,930,358, 1075,128,1030,378, 1140,158,1080,398, 1230,226,1136,436, 1312,316,1196,466, 1384,398,1280,520, 1446,470,1356,566, 1494,528,1424,612, 1516,574,1474,620])
    private static let neck = P(820, 128), hip = P(735, 440), middle = P(790, 250)
    /// Along the body, tail to head.
    private static let spine = simd_normalize(neck - hip), across = P(-spine.y, spine.x)
    private static let stations = 44, chord = 8, wide = 26, tall = 40
    private static let wingCount = (stations + 1) * (chord + 1)
    static let vertexCount = wingCount * 2 + (tall + 1) * (wide + 1)
    /// The photo cut out, 1638 by 720, twice: the body alone, then all of it.
    private static let photo = P(1500, 1500 * 720 / 1638)

    /// Wings go tip first, so nearer feathers lie over farther ones when folded.
    static let indices: [UInt16] = {
        var list = [UInt16]()
        func grid(_ start: Int, _ rows: Int, _ columns: Int) {
            for i in 0..<rows { for j in 0..<columns {
                let a = UInt16(start + i * (columns + 1) + j), b = a + UInt16(columns + 1)
                list += [a, a + 1, b, a + 1, b + 1, b]
            } }
        }
        grid(0, stations, chord); grid(wingCount, stations, chord); grid(wingCount * 2, tall, wide)
        return list
    }()

    private static func smooth(_ a: Double, _ b: Double, _ x: Double) -> Double { let t = min(1, max(0, (x - a) / (b - a))); return t * t * (3 - 2 * t) }
    private static func turned(_ p: P, _ angle: Double) -> P { let c = cos(angle), s = sin(angle); return P(p.x * c - p.y * s, p.x * s + p.y * c) }
    private static func spline(_ a: P, _ b: P, _ c: P, _ d: P, _ t: Double) -> P {
        let one = b * 2 + (c - a) * t, two = (a * 2 - b * 5 + c * 4 - d) * (t * t), three = (b * 3 - a - c * 3 + d) * (t * t * t)
        return (one + two + three) * 0.5
    }
    /// The stations between the ones that were read off never change.
    private static func fine(_ rail: Rail) -> Rail {
        (0...stations).map { i in
            let f = Double(i) / Double(stations) * Double(rail.count - 1), n = min(rail.count - 2, Int(f)), t = f - Double(n)
            func at(_ i: Int) -> (front: P, back: P) { rail[min(rail.count - 1, max(0, i))] }
            return (spline(at(n - 1).front, at(n).front, at(n + 1).front, at(n + 2).front, t), spline(at(n - 1).back, at(n).back, at(n + 1).back, at(n + 2).back, t))
        }
    }
    private static let leftFine = fine(left), rightFine = fine(right)

    /// `scale` is the phone's width over 393.
    static func write(_ frame: BirdFlight.Frame, scale: Double, to out: UnsafeMutablePointer<SkyVertex>) {
        let q = frame.pose, size = q.width / 1500, c = cos(q.angle), s = sin(q.angle), bob = P(0, frame.bob)
        func put(_ n: Int, _ at: P, _ from: P, _ light: Double, whole: Bool) {
            let d = (at - middle) * size
            let place = P(q.x + d.x * c - d.y * s, q.y + d.x * s + d.y * c) * scale
            let v = min(0.998, max(0.001, from.y / photo.y)) * 0.5 + (whole ? 0.5 : 0)
            out[n] = SkyVertex(place: SIMD2<Float>(place), from: SIMD2(Float(from.x / photo.x), Float(v)), light: Float(light))
        }
        func wing(_ rail: Rail, _ side: Double, _ start: Int) {
            var at = P.zero, before = P.zero
            for i in 0...stations {
                let w = min(1, max(0, (Double(i) / Double(stations) - 0.09) / 0.91))
                let (front, back) = rail[i], center = (front + back) / 2
                // The tip follows the shoulder a little late, which is what makes it a wing.
                let raised = (q.flap * sin(frame.phase - w * 1.15) + q.lift) * smooth(0, 0.75, w)
                let arm = smooth(0, 0.12, w) * (1 - smooth(0.32, 0.5, w)), hand = smooth(0.3, 0.62, w)
                let turn = side * (q.fold * (arm * 0.62 - hand * (side > 0 ? 0.98 : 0.72)) - max(0, raised) * 0.16 * hand)
                if i == 0 { at = center } else {
                    let d = turned(center - before, turn)
                    // Seen from below, a raised or lowered wing gets shorter and shifts up or down.
                    let along = simd_dot(d, spine), out = d - spine * along
                    at += out * (cos(raised * 1.05) * (1 - q.fold * 0.2 * arm))
                    at += spine * (along * (1 - 0.55 * max(0, sin(raised))) + simd_length(out) * sin(raised) * 0.8)
                }
                before = center
                let half = (back - front) / 2, k = 1 - q.fold * 0.3 * hand + sin(raised) * 0.1 * w
                let light = 1 + min(1, max(-1, -raised)) * 0.24 * w - q.fold * 0.1 * hand
                for j in 0...chord {
                    let v = Double(j) / Double(chord) * 2 - 1
                    put(start + (stations - i) * (chord + 1) + j, at + turned(half * (v * k), turn * 0.8) + bob, center + half * v, light, whole: true)
                }
            }
        }
        wing(leftFine, 1, 0)
        wing(rightFine, -1, wingCount)
        for i in 0...tall { for j in 0...wide {
            let from = P(565 + Double(j) / Double(wide) * 410, -4 + Double(i) / Double(tall) * 663)
            var at = from
            let d = simd_dot(from - hip, spine), side = simd_dot(from - hip, across)
            let tail = smooth(0, 190, -d), head = smooth(265, 345, d)
            if tail > 0 { at = hip + turned(at + across * (side * q.tail * tail) - hip, frame.twist * tail) }
            if head > 0 { at = neck + turned(at - neck, q.head * head) }
            // The body bobs with each beat and the head doesn't. That is how a kestrel hovers.
            put(wingCount * 2 + i * (wide + 1) + j, at + bob * (1 - head), from, 1, whole: false)
        } }
    }
}
