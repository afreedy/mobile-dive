import MetalKit
import SwiftUI

/// The sky, the bird, its trail and the meadow. One surface draws all of it, and
/// nothing on it makes SwiftUI lay anything out again.
struct KestrelSky: View {
    var mood = BirdMood.ready
    /// How loud the voice is, from 0 to 1.
    var level = 0.0
    /// Goes up with every step that was done.
    var steps = 0
    var paused = false
    /// Darker, for more words on it.
    var reading = false
    @Environment(\.accessibilityReduceMotion) private var reduced
    /// With Reduce Motion the page's own movement goes, but the bird is a moving
    /// picture, so it follows the setting for those.
    @Environment(\.accessibilityPlayAnimatedImages) private var plays
    @Environment(\.dynamicTypeSize) private var type
    var body: some View {
        ZStack {
            Color(red: 0.36, green: 0.48, blue: 0.67)
            SkySurface(mood: mood, level: level, steps: steps, paused: paused, still: reduced && !plays)
            LinearGradient(colors: [FlightPalette.ink.opacity(reading ? 0.55 : 0.34), FlightPalette.ink.opacity(type.isAccessibilitySize ? 0.55 : 0)], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: reading ? 0.72 : 0.5))
                .animation(reduced ? nil : .smooth(duration: 0.5), value: reading)
        }
        .ignoresSafeArea().allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct SkySurface: UIViewRepresentable {
    let mood: BirdMood
    let level: Double
    let steps: Int
    let paused: Bool
    let still: Bool
    func makeCoordinator() -> SkyArtist? { SkyArtist(device: MTLCreateSystemDefaultDevice()) }
    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: context.coordinator?.device)
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0.36, green: 0.48, blue: 0.67, alpha: 1)
        view.framebufferOnly = true
        let policy = ThermalEnvelope.shared.policy
        let targetFPS = mood == .ready ? min(30, policy.metalFPS) : policy.metalFPS
        view.preferredFramesPerSecond = targetFPS
        (view.layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        view.isUserInteractionEnabled = false
        view.delegate = context.coordinator
        context.coordinator?.watchThermal(view: view)
        context.coordinator?.load { [weak view] in view?.setNeedsDisplay() }
        return view
    }
    func updateUIView(_ view: MTKView, context: Context) {
        guard let artist = context.coordinator else { view.isPaused = true; return }
        let policy = ThermalEnvelope.shared.policy
        let changed = artist.flight.mood != mood || artist.still != still
        artist.flight.mood = mood
        artist.level = level
        artist.still = still || policy.pauseMetal
        artist.externalPaused = paused
        if steps > artist.steps { artist.flight.step() }
        artist.steps = steps
        let targetFPS = mood == .ready ? min(30, policy.metalFPS) : policy.metalFPS
        if view.preferredFramesPerSecond != targetFPS {
            view.preferredFramesPerSecond = targetFPS
        }
        let rests = paused || still || policy.pauseMetal
        if view.isPaused != rests || view.enableSetNeedsDisplay != rests {
            view.enableSetNeedsDisplay = rests
            view.isPaused = rests
            artist.last = 0
        }
        if rests, changed { view.setNeedsDisplay() }
    }
}

/// Draws a frame. Main thread only, apart from reading the pictures.
private final class SkyArtist: NSObject, MTKViewDelegate {
    let device: MTLDevice
    var flight = BirdFlight(), level = 0.0, steps = 0, still = false, externalPaused = false, last = 0.0
    private var thermalToken: UUID?
    private let queue: MTLCommandQueue, pictures: MTLRenderPipelineState, dots: MTLRenderPipelineState
    private let indices: MTLBuffer, buffers: [MTLBuffer]
    private let free = DispatchSemaphore(value: 3)
    private var turn = 0
    private var sky: MTLTexture?, bird: MTLTexture?, grass: MTLTexture?

    deinit {
        if let token = thermalToken { ThermalEnvelope.shared.removeObserver(token) }
    }

    func watchThermal(view: MTKView) {
        if let token = thermalToken { ThermalEnvelope.shared.removeObserver(token) }
        thermalToken = ThermalEnvelope.shared.observe { [weak self, weak view] policy in
            Task { @MainActor in
                guard let self, let view else { return }
                let targetFPS = self.flight.mood == .ready ? min(30, policy.metalFPS) : policy.metalFPS
                if view.preferredFramesPerSecond != targetFPS {
                    view.preferredFramesPerSecond = targetFPS
                }
                let rests = self.externalPaused || self.still || policy.pauseMetal
                if view.isPaused != rests || view.enableSetNeedsDisplay != rests {
                    view.enableSetNeedsDisplay = rests
                    view.isPaused = rests
                    self.last = 0
                    if rests { view.setNeedsDisplay() }
                }
            }
        }
    }
    /// Two pictures of two triangles, the bird, then the dots.
    private static let flat = 12, most = 46 * 11

    init?(device: MTLDevice?) {
        guard let device, let queue = device.makeCommandQueue(), let library = device.makeDefaultLibrary() else { return nil }
        func pipeline(_ vertex: String, _ fragment: String) -> MTLRenderPipelineState? {
            let plan = MTLRenderPipelineDescriptor()
            plan.vertexFunction = library.makeFunction(name: vertex)
            plan.fragmentFunction = library.makeFunction(name: fragment)
            let color = plan.colorAttachments[0]!
            color.pixelFormat = .bgra8Unorm
            color.isBlendingEnabled = true
            color.sourceRGBBlendFactor = .one; color.sourceAlphaBlendFactor = .one
            color.destinationRGBBlendFactor = .oneMinusSourceAlpha; color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try? device.makeRenderPipelineState(descriptor: plan)
        }
        let size = (Self.flat + BirdRig.vertexCount + Self.most) * MemoryLayout<SkyVertex>.stride
        let buffers = (0..<3).compactMap { _ in device.makeBuffer(length: size, options: .storageModeShared) }
        guard let pictures = pipeline("skyPicture", "skyPictureColor"), let dots = pipeline("skyDot", "skyDotColor"), buffers.count == 3,
              let indices = BirdRig.indices.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count) }) else { return nil }
        (self.device, self.queue, self.pictures, self.dots, self.indices, self.buffers) = (device, queue, pictures, dots, indices, buffers)
        super.init()
    }

    func load(_ ready: @escaping @MainActor () -> Void) {
        let device = device, queue = queue
        Task.detached(priority: .userInitiated) { [weak self] in
            let (sky, bird, grass) = (Self.picture("sky", "jpg", device, queue), Self.picture("bird", "webp", device, queue), Self.picture("grass", "webp", device, queue))
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.sky = sky; self.bird = bird; self.grass = grass
                ready()
            }
        }
    }
    private static func picture(_ name: String, _ kind: String, _ device: MTLDevice, _ queue: MTLCommandQueue) -> MTLTexture? {
        guard let url = Bundle.main.url(forResource: name, withExtension: kind), let image = UIImage(contentsOfFile: url.path)?.cgImage,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let page = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        page.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let plan = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: image.width, height: image.height, mipmapped: true)
        plan.usage = .shaderRead
        guard let data = page.data, let texture = device.makeTexture(descriptor: plan) else { return nil }
        texture.replace(region: MTLRegionMake2D(0, 0, image.width, image.height), mipmapLevel: 0, withBytes: data, bytesPerRow: page.bytesPerRow)
        if let work = queue.makeCommandBuffer(), let blit = work.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: texture)
            blit.endEncoding()
            work.commit()
        }
        return texture
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { if view.isPaused { view.setNeedsDisplay() } }
    func draw(in view: MTKView) {
        let size = view.bounds.size
        guard size.width > 0, size.height > 0, let sky, let bird, let grass else { return }
        let time = CACurrentMediaTime()
        let frame = still ? flight.still() : flight.advance(last == 0 ? 1 / 60 : time - last, level: level)
        last = time
        guard free.wait(timeout: .now()) == .success else { return }
        guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable, let work = queue.makeCommandBuffer(),
              let pen = work.makeRenderCommandEncoder(descriptor: pass) else { free.signal(); return }
        work.addCompletedHandler { [free] _ in free.signal() }
        turn = (turn + 1) % 3
        let buffer = buffers[turn], all = buffer.contents().assumingMemoryBound(to: SkyVertex.self)
        let scale = size.width / 393, wide = Double(size.width), high = Double(size.height)
        func quad(_ start: Int, _ x: Double, _ y: Double, _ w: Double, _ h: Double, _ lean: Double) {
            for (n, corner) in [(0.0, 0.0), (1, 0), (0, 1), (1, 0), (1, 1), (0, 1)].enumerated() {
                all[start + n] = SkyVertex(place: SIMD2(Float(x + corner.0 * w + (1 - corner.1) * lean), Float(y + corner.1 * h)), from: SIMD2(Float(corner.0), Float(corner.1)), light: 1)
            }
        }
        let cover = max(wide / Double(sky.width), high / Double(sky.height)), sw = Double(sky.width) * cover, sh = Double(sky.height) * cover
        quad(0, (wide - sw) / 2, (high - sh) / 2, sw, sh, 0)
        // Wider than the screen, so its edges stay out of sight as it sways.
        let gw = 444 * scale, gh = gw * Double(grass.height) / Double(grass.width)
        quad(6, (wide - gw) / 2, high - gh, gw, gh, still ? 0 : -tan(frame.grass * .pi / 180) * gh)
        // Taller phones get more sky above and below the bird.
        var placed = frame
        placed.pose.y = frame.pose.y * high / (852 * scale)
        BirdRig.write(placed, scale: scale, to: all + Self.flat)
        let dotted = still ? 0 : trail(placed, scale: scale, density: Float(view.contentScaleFactor), to: all + Self.flat + BirdRig.vertexCount)

        var room = SIMD2(Float(wide), Float(high))
        pen.setVertexBuffer(buffer, offset: 0, index: 0)
        pen.setVertexBytes(&room, length: MemoryLayout<SIMD2<Float>>.stride, index: 1)
        pen.setRenderPipelineState(pictures)
        pen.setFragmentTexture(sky, index: 0)
        pen.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        if dotted > 0 {
            pen.setRenderPipelineState(dots)
            pen.drawPrimitives(type: .point, vertexStart: Self.flat + BirdRig.vertexCount, vertexCount: dotted)
            pen.setRenderPipelineState(pictures)
        }
        pen.setFragmentTexture(bird, index: 0)
        pen.drawIndexedPrimitives(type: .triangle, indexCount: BirdRig.indices.count, indexType: .uint16, indexBuffer: indices, indexBufferOffset: 0, instanceCount: 1, baseVertex: Self.flat, baseInstance: 0)
        pen.setFragmentTexture(grass, index: 0)
        pen.drawPrimitives(type: .triangle, vertexStart: 6, vertexCount: 6)
        pen.endEncoding()
        work.present(drawable)
        work.commit()
    }
    /// The dots of the logo, left where the bird has been.
    private func trail(_ frame: BirdFlight.Frame, scale: Double, density: Float, to out: UnsafeMutablePointer<SkyVertex>) -> Int {
        guard flight.trail > 0.02 else { return 0 }
        let angle = frame.pose.angle - 1.31, ahead = SIMD2(cos(angle), sin(angle)), aside = SIMD2(-ahead.y, ahead.x)
        var count = 0
        for i in 0..<46 {
            let back = 40 + Double(i) * 9 + flight.run.truncatingRemainder(dividingBy: 9)
            for j in -5...5 {
                let shown = flight.trail * 0.8 * max(0, 1 - back / 430) * (1 - abs(Double(j)) / 8)
                guard shown > 0.03 else { continue }
                let place = (SIMD2(frame.pose.x, frame.pose.y) - ahead * back + aside * Double(j) * 8) * scale
                out[count] = SkyVertex(place: SIMD2<Float>(place), from: SIMD2(Float(3.4 * (1 - back / 620) * scale) * density, 0), light: Float(shown))
                count += 1
            }
        }
        return count
    }
}
