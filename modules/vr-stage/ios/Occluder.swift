import SceneKit
import Metal
import CoreVideo
import simd

/// Her own hand in front of the game. The camera picture is drawn again on a sheet that fills the camera's view
/// far away, but only where ARKit's person mask says a person (her hand, her arm) is closer than `maxDepth`.
/// It is drawn after the target and the effects and over them, so her hand hides the target behind it; the shield
/// is drawn after it, so the shield stays in front of her hand. The sheet is far away (`far`) so both eyes see it
/// on the camera picture, which is the same picture in both eyes.
/// No ARKit here, so the Mac test runs the same code.
final class HandOccluder {
  let node = SCNNode()
  private let material = SCNMaterial()
  static let far: Float = 10
  static let order = 55 // after the target and effects (0...50), before the shield (60)
  /// people further than this (meters) do not hide anything; her hand is within arm's length
  static let maxDepth: Float = 1.2
  private var cache: CVMetalTextureCache?
  private var held: [CVMetalTexture] = [] // kept until the next picture replaces them, while the GPU may still read them
  private var shape: (fx: Float, fy: Float, cx: Float, cy: Float, w: Float, h: Float)?

  init(device: MTLDevice?) {
    if let d = device { CVMetalTextureCacheCreate(nil, nil, d, nil, &cache) }
    material.lightingModel = .constant
    material.isDoubleSided = true
    material.blendMode = .alpha
    // a little short of fully opaque, or SceneKit draws it without blending and the parts outside her hand go black
    material.transparency = 0.999
    material.readsFromDepthBuffer = false
    material.writesToDepthBuffer = false
    // a 1x1 picture makes SceneKit hand the sheet's picture coordinates to the shader
    material.diffuse.contents = HandOccluder.dot()
    material.shaderModifiers = [.fragment: HandOccluder.shader]
    material.setValue(NSNumber(value: HandOccluder.maxDepth), forKey: "maxDepth")
    material.setValue(NSValue(scnVector4: SCNVector4(0, 0, 0, 0)), forKey: "keepOut")
    node.renderingOrder = HandOccluder.order
    node.isHidden = true
    node.name = "handOccluder"
  }

  /// The camera that took the pictures: `intrinsics` in pixels for a picture `size` pixels big (landscape, as the
  /// sensor gives it). The sheet is the camera's view, `far` meters out, in the camera's own space: put `node`
  /// where the camera is (`node.simdWorldTransform = camera transform`).
  func setCamera(intrinsics k: simd_float3x3, size: CGSize) {
    let s = (fx: k[0][0], fy: k[1][1], cx: k[2][0], cy: k[2][1], w: Float(size.width), h: Float(size.height))
    if let o = shape, o == s { return }
    shape = s
    let d = HandOccluder.far
    func at(_ u: Float, _ v: Float) -> SCNVector3 {
      SCNVector3((u - s.cx) / s.fx * d, -(v - s.cy) / s.fy * d, -d)
    }
    let verts = [at(0, 0), at(s.w, 0), at(0, s.h), at(s.w, s.h)]
    let uvs = [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: 0, y: 1), CGPoint(x: 1, y: 1)]
    let idx: [Int16] = [0, 2, 1, 1, 2, 3]
    let g = SCNGeometry(sources: [SCNGeometrySource(vertices: verts), SCNGeometrySource(textureCoordinates: uvs)],
                        elements: [SCNGeometryElement(indices: idx, primitiveType: .triangles)])
    g.materials = [material]
    node.geometry = g
  }

  /// Where the shield is, so her hand never hides it: the shield is held in front of the palm, and the hand
  /// sheet must not cover it (her 0.1.0 (22) screenshots: the circle behind her hand). `center` and `edge` are
  /// world points of the shield's middle and rim; nil when it is down. Call after placing `node`.
  /// whether a keep-out circle is set now (for the play log)
  private(set) var keepOutOn = false
  func keepOut(center: simd_float3?, edge: simd_float3?) {
    var v = SCNVector4(0, 0, 0, 0)
    defer { keepOutOn = v.z > 0 }
    if let s = shape, let c = center, let e = edge {
      let inv = node.simdWorldTransform.inverse
      func pic(_ p: simd_float3) -> simd_float2? {
        let q = inv * simd_float4(p, 1)
        guard q.z < -0.01 else { return nil }
        return simd_float2(s.cx + s.fx * q.x / -q.z, s.cy - s.fy * q.y / -q.z)
      }
      if let pc = pic(c), let pe = pic(e) {
        let r = simd_distance(pc, pe) * 1.08
        v = SCNVector4(pc.x / s.w, pc.y / s.h, r / s.w, r / s.h)
      }
    }
    material.setValue(NSValue(scnVector4: v), forKey: "keepOut")
  }

  /// textures for one camera picture: the picture (420f, two planes), the person mask (one byte) and the person
  /// depth (one float, meters); nil when any is missing, and the sheet hides
  func show(picture: CVPixelBuffer?, mask: CVPixelBuffer?, depth: CVPixelBuffer?) {
    guard let p = picture, let m = mask, let d = depth,
          let y = texture(p, plane: 0, .r8Unorm), let c = texture(p, plane: 1, .rg8Unorm),
          let mt = texture(m, plane: nil, .r8Unorm), let dt = texture(d, plane: nil, .r32Float) else {
      node.isHidden = true
      return
    }
    show(luma: y.1, chroma: c.1, mask: mt.1, depth: dt.1)
    held = [y.0, c.0, mt.0, dt.0]
  }

  /// the same with Metal textures (the Mac test makes its own)
  func show(luma: MTLTexture, chroma: MTLTexture, mask: MTLTexture, depth: MTLTexture) {
    material.setValue(SCNMaterialProperty(contents: luma), forKey: "lumaTex")
    material.setValue(SCNMaterialProperty(contents: chroma), forKey: "chromaTex")
    material.setValue(SCNMaterialProperty(contents: mask), forKey: "maskTex")
    material.setValue(SCNMaterialProperty(contents: depth), forKey: "depthTex")
    node.isHidden = shape == nil
  }

  private func texture(_ b: CVPixelBuffer, plane: Int?, _ f: MTLPixelFormat) -> (CVMetalTexture, MTLTexture)? {
    guard let cache = cache else { return nil }
    let pl = plane ?? 0
    let w = plane == nil ? CVPixelBufferGetWidth(b) : CVPixelBufferGetWidthOfPlane(b, pl)
    let h = plane == nil ? CVPixelBufferGetHeight(b) : CVPixelBufferGetHeightOfPlane(b, pl)
    var out: CVMetalTexture?
    guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, b, nil, f, w, h, pl, &out) == kCVReturnSuccess,
          let cv = out, let t = CVMetalTextureGetTexture(cv) else { return nil }
    return (cv, t)
  }

  private static func dot() -> CGImage? {
    let cs = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: cs,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
    return ctx.makeImage()
  }

  /// camera picture (full range YCbCr, as ARKit gives it) to colour; the colour is sRGB, SceneKit works in
  /// linear light, so it is turned linear first. Seen only where the mask says a near person.
  static let shader = """
  #pragma arguments
  texture2d<float> lumaTex;
  texture2d<float> chromaTex;
  texture2d<float> maskTex;
  texture2d<float> depthTex;
  float maxDepth;
  float4 keepOut;
  #pragma body
  constexpr sampler s(filter::linear, address::clamp_to_edge);
  float2 uv = _surface.diffuseTexcoord;
  float yy = lumaTex.sample(s, uv).r;
  float2 cbcr = chromaTex.sample(s, uv).rg - float2(0.5, 0.5);
  float3 rgb = float3(yy + 1.402 * cbcr.y, yy - 0.3441 * cbcr.x - 0.7141 * cbcr.y, yy + 1.772 * cbcr.x);
  rgb = clamp(rgb, 0.0, 1.0);
  rgb = select(pow((rgb + 0.055) / 1.055, 2.4), rgb / 12.92, rgb <= 0.04045);
  float m = smoothstep(0.35, 0.65, maskTex.sample(s, uv).r);
  float d = depthTex.sample(s, uv).r;
  float a = (d > 0.0 && d < maxDepth) ? m : 0.0;
  // Outside her hand the sheet must leave the scene alone. Blending on this
  // sheet is not reliable in SceneKit, so drop those pixels outright.
  if (keepOut.z > 0.0) {
    float2 k = (uv - keepOut.xy) / keepOut.zw;
    if (dot(k, k) < 1.0) { a = 0.0; } // the shield is there: it stays in front of her hand
  }
  if (a < 0.5) { discard_fragment(); }
  _output.color = float4(rgb, 1.0);
  """
}
