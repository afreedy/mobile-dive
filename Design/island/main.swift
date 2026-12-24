// Draws one wingbeat, or one moment of a dive, of the app's own bird, frame by frame, for the Dynamic Island:
//   swiftc -O ../../iOS/App/KestrelBird.swift main.swift -o /tmp/beat && /tmp/beat <folder> [dive]
// `frames.py` runs it and makes the pictures.
import AppKit
import Metal
import MetalKit

let out = CommandLine.arguments[1], diving = CommandLine.arguments.contains("dive"), count = 24 * 5, wide = 1056, tall = 1056
let device = MTLCreateSystemDefaultDevice()!, queue = device.makeCommandQueue()!
let library = try device.makeLibrary(source: String(contentsOfFile: "../../iOS/App/KestrelSky.metal", encoding: .utf8), options: nil)
let plan = MTLRenderPipelineDescriptor()
plan.vertexFunction = library.makeFunction(name: "skyPicture"); plan.fragmentFunction = library.makeFunction(name: "skyPictureColor")
let color = plan.colorAttachments[0]!
color.pixelFormat = .rgba8Unorm; color.isBlendingEnabled = true
color.sourceRGBBlendFactor = .one; color.sourceAlphaBlendFactor = .one
color.destinationRGBBlendFactor = .oneMinusSourceAlpha; color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
let pipeline = try device.makeRenderPipelineState(descriptor: plan)
let space = CGColorSpace(name: CGColorSpace.sRGB)!, info = CGImageAlphaInfo.premultipliedLast.rawValue
let photo = NSImage(contentsOfFile: "../../iOS/App/Art/bird.webp")!.cgImage(forProposedRect: nil, context: nil, hints: nil)!
let page = CGContext(data: nil, width: photo.width, height: photo.height, bitsPerComponent: 8, bytesPerRow: photo.width * 4, space: space, bitmapInfo: info)!
page.draw(photo, in: CGRect(x: 0, y: 0, width: photo.width, height: photo.height))
let sheet = device.makeTexture(descriptor: .texture2DDescriptor(pixelFormat: .rgba8Unorm, width: photo.width, height: photo.height, mipmapped: false))!
sheet.replace(region: MTLRegionMake2D(0, 0, photo.width, photo.height), mipmapLevel: 0, withBytes: page.data!, bytesPerRow: photo.width * 4)
let target = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: wide, height: tall, mipmapped: false)
target.usage = [.renderTarget, .shaderRead]; target.storageMode = .shared
let indices = device.makeBuffer(bytes: BirdRig.indices, length: BirdRig.indices.count * 2)!
for i in 0..<count {
    let phase = Double(i) / Double(count) * 2 * .pi
    let pose: BirdPose, bob: Double
    if diving {
        // Wings tucked and head down, as in the app. Once a round they open for a flick, and close again.
        let t = Double(i) / Double(count), flick = t < 0.42 ? pow(sin(t / 0.42 * .pi), 2) : 0
        let along = sin(phase) * 16, heading = 0.895
        pose = BirdPose(x: Double(wide) / 2 + along * cos(heading), y: Double(tall) / 2 + along * sin(heading), width: 1000, angle: 2.2 + sin(phase) * 0.035,
                        fold: 1.02 - flick * 0.62, lift: flick * 0.25, tail: -0.28 + flick * 0.3)
        bob = 0
    } else {
        pose = BirdPose(x: Double(wide) / 2, y: Double(tall) / 2, width: 1000, angle: -0.04, fold: 0.1, lift: 0.12, tail: 0.35, head: 0.1, flap: 0.95)
        bob = -sin(phase - 0.5) * 26
    }
    let frame = BirdFlight.Frame(pose: pose, phase: phase, bob: bob)
    let points = device.makeBuffer(length: BirdRig.vertexCount * MemoryLayout<SkyVertex>.stride)!
    BirdRig.write(frame, scale: 1, to: points.contents().assumingMemoryBound(to: SkyVertex.self))
    let picture = device.makeTexture(descriptor: target)!, pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = picture; pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0); pass.colorAttachments[0].storeAction = .store
    let work = queue.makeCommandBuffer()!, pen = work.makeRenderCommandEncoder(descriptor: pass)!
    var room = SIMD2<Float>(Float(wide), Float(tall))
    pen.setRenderPipelineState(pipeline); pen.setVertexBuffer(points, offset: 0, index: 0); pen.setVertexBytes(&room, length: 8, index: 1)
    pen.setFragmentTexture(sheet, index: 0)
    pen.drawIndexedPrimitives(type: .triangle, indexCount: BirdRig.indices.count, indexType: .uint16, indexBuffer: indices, indexBufferOffset: 0)
    pen.endEncoding(); work.commit(); work.waitUntilCompleted()
    var bytes = [UInt8](repeating: 0, count: wide * tall * 4)
    picture.getBytes(&bytes, bytesPerRow: wide * 4, from: MTLRegionMake2D(0, 0, wide, tall), mipmapLevel: 0)
    let image = CGContext(data: &bytes, width: wide, height: tall, bitsPerComponent: 8, bytesPerRow: wide * 4, space: space, bitmapInfo: info)!.makeImage()!
    try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: String(format: "%@/%03d.png", out, i)))
}
