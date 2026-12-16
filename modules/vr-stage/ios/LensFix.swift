import Foundation
import SceneKit
import Metal
import simd

/// How the cardboard box is set up, saved on the phone. Changed on the 眼鏡設定 screen.
struct LensSettings: Equatable {
  /// distance between the two lens centres, in mm. The picture of each eye is centred under its lens.
  var gapMm: Float = 63
  /// how much the picture is bent inward to undo the lens bending it outward (0 = off)
  var distort: Float = 0.5
  /// how much red and blue are pulled apart to undo the colour fringes at the lens edge (0 = off)
  var chroma: Float = 0.5
  /// size of the picture inside each lens
  var zoom: Float = 1.0
  /// draw at the screen's full resolution (otherwise 2x, which saves power)
  var native = true
  /// move the picture by the head turn measured since the camera took it
  var predict = true

  static let key = "vrstage.lens"
  static let changed = Notification.Name("VrStageLensChanged")
  static let gapRange: ClosedRange<Float> = 50...75
  static let distortRange: ClosedRange<Float> = 0...1.5
  static let chromaRange: ClosedRange<Float> = 0...2
  static let zoomRange: ClosedRange<Float> = 0.6...1.5

  init() {}

  init(dict d: [String: Any]) {
    func f(_ k: String, _ fallback: Float, _ r: ClosedRange<Float>) -> Float {
      let v = (d[k] as? NSNumber)?.floatValue ?? fallback
      return v.isFinite ? min(r.upperBound, max(r.lowerBound, v)) : fallback
    }
    let base = LensSettings()
    gapMm = f("gapMm", base.gapMm, LensSettings.gapRange)
    distort = f("distort", base.distort, LensSettings.distortRange)
    chroma = f("chroma", base.chroma, LensSettings.chromaRange)
    zoom = f("zoom", base.zoom, LensSettings.zoomRange)
    native = (d["native"] as? Bool) ?? base.native
    predict = (d["predict"] as? Bool) ?? base.predict
  }

  var dict: [String: Any] {
    ["gapMm": gapMm, "distort": distort, "chroma": chroma, "zoom": zoom, "native": native, "predict": predict]
  }

  static func load() -> LensSettings {
    LensSettings(dict: UserDefaults.standard.dictionary(forKey: key) ?? [:])
  }

  func save() {
    UserDefaults.standard.set(dict, forKey: LensSettings.key)
    NotificationCenter.default.post(name: LensSettings.changed, object: nil)
  }

  /// barrel bend for the radius in half eye heights: 1 + k1 r² + k2 r⁴
  var k1: Float { 0.36 * distort }
  var k2: Float { 0.12 * distort }
  /// red is drawn this much closer to the lens centre and blue this much further out
  var colorSpread: Float { 0.01 * chroma }
}

/// The numbers the lens shader gets for one eye.
struct LensUniforms {
  /// lens centre (x, y in the eye picture, 0...1 from the top left), k1, k2
  var a: simd_float4
  /// picture units per half eye height (x, y), colour spread, 1 / zoom
  var b: simd_float4

  /// eye 0 = left half of the screen, 1 = right half, -1 = one picture over the whole screen.
  /// viewSize is one eye's view in points; screenWidth is both eyes together; pointsPerMm from the screen density.
  static func make(_ s: LensSettings, eye: Int, viewSize: CGSize, screenWidth: CGFloat, pointsPerMm: CGFloat) -> LensUniforms {
    let w = Float(max(1, viewSize.width)), h = Float(max(1, viewSize.height))
    let sw = Float(max(1, screenWidth))
    let gap = Float(pointsPerMm) * s.gapMm
    var cx: Float = 0.5
    if eye == 0 { cx = 1 - gap / sw } else if eye == 1 { cx = gap / sw }
    cx = min(0.85, max(0.15, cx))
    return LensUniforms(a: simd_float4(cx, 0.5, s.k1, s.k2),
                        b: simd_float4(0.5 * h / w, 0.5, s.colorSpread, 1 / s.zoom))
  }

  /// Where in the drawn eye picture the given screen point of that eye is read from, for red, green and blue
  /// (same math as the shader, before the head turn). nil when it falls outside the picture (black).
  func source(_ uv: SIMD2<Float>) -> [SIMD2<Float>?] {
    let per = SIMD2<Float>(b.x, b.y)
    let q = (uv - SIMD2<Float>(a.x, a.y)) / per
    let r2 = simd_dot(q, q)
    let f = (1 + a.z * r2 + a.w * r2 * r2) * b.w
    return [f * (1 - 0.4 * b.z), f, f * (1 + b.z)].map { s in
      let p = SIMD2<Float>(0.5, 0.5) + q * s * per
      return (p.x < 0 || p.y < 0 || p.x > 1 || p.y > 1) ? nil : p
    }
  }

  /// the same head turn the shader applies: a point of the picture as it should look now -> the drawn picture
  static func turn(_ p: SIMD2<Float>, _ r: simd_float3x3, tan: SIMD2<Float>) -> SIMD2<Float>? {
    let v = simd_float3((2 * p.x - 1) * tan.x, (1 - 2 * p.y) * tan.y, -1)
    let s = r * v
    if s.z > -0.01 { return nil }
    return SIMD2<Float>(0.5 + 0.5 * (s.x / -s.z) / tan.x, 0.5 - 0.5 * (s.y / -s.z) / tan.y)
  }
}

/// A SceneKit post pass for each eye: the scene is drawn as usual into a picture, then one full screen pass
/// bends it for the lens, moves it under the lens centre, spreads red and blue apart and turns it by the head
/// turn since the camera took the picture. Optional grid and red cross for lining the box up.
enum LensFix {
  static let source = """
  #include <metal_stdlib>
  using namespace metal;

  struct LensVertexIn { float4 position [[attribute(0)]]; };
  struct LensVertexOut { float4 position [[position]]; float2 uv; };

  vertex LensVertexOut lens_vertex(LensVertexIn in [[stage_in]]) {
    LensVertexOut out;
    out.position = in.position;
    out.uv = float2((in.position.x + 1.0) * 0.5, 1.0 - (in.position.y + 1.0) * 0.5);
    return out;
  }

  static float2 lens_turn(float2 p, float4 wx, float4 wy, float4 wz, float4 wt, thread bool &ok) {
    if (wt.z < 0.5) return p;
    float3 v = float3((2.0 * p.x - 1.0) * wt.x, (1.0 - 2.0 * p.y) * wt.y, -1.0);
    float3 s = float3(dot(wx.xyz, v), dot(wy.xyz, v), dot(wz.xyz, v));
    if (s.z > -0.01) { ok = false; return p; }
    return float2(0.5 + 0.5 * (s.x / -s.z) / wt.x, 0.5 - 0.5 * (s.y / -s.z) / wt.y);
  }

  static bool lens_inside(float2 p) {
    return p.x >= 0.0 && p.y >= 0.0 && p.x <= 1.0 && p.y <= 1.0;
  }

  // SceneKit fills this from the technique's symbols by the names of the fields
  struct LensSymbols { float4 lensA; float4 lensB; float4 warpX; float4 warpY; float4 warpZ; float4 warpT; };

  fragment half4 lens_fragment(LensVertexOut in [[stage_in]],
                               constant LensSymbols &symbols [[buffer(0)]],
                               texture2d<float, access::sample> colorSampler [[texture(0)]]) {
    constexpr sampler sm(coord::normalized, filter::linear, address::clamp_to_edge);
    float4 lensA = symbols.lensA, lensB = symbols.lensB;
    float4 warpX = symbols.warpX, warpY = symbols.warpY, warpZ = symbols.warpZ, warpT = symbols.warpT;
    float2 per = lensB.xy;
    float2 q = (in.uv - lensA.xy) / per;
    float r2 = dot(q, q);
    float f = (1.0 + lensA.z * r2 + lensA.w * r2 * r2) * lensB.w;
    float2 pr = 0.5 + q * (f * (1.0 - 0.4 * lensB.z)) * per;
    float2 pg = 0.5 + q * f * per;
    float2 pb = 0.5 + q * (f * (1.0 + lensB.z)) * per;
    float4 wx = warpX, wy = warpY, wz = warpZ, wt = warpT;
    bool okr = lens_inside(pr), okg = lens_inside(pg), okb = lens_inside(pb);
    float2 tr = lens_turn(pr, wx, wy, wz, wt, okr);
    float2 tg = lens_turn(pg, wx, wy, wz, wt, okg);
    float2 tb = lens_turn(pb, wx, wy, wz, wt, okb);
    okr = okr && lens_inside(tr); okg = okg && lens_inside(tg); okb = okb && lens_inside(tb);
    float4 cg = okg ? colorSampler.sample(sm, tg) : float4(0.0);
    float red = okr ? colorSampler.sample(sm, tr).r : 0.0;
    float blue = okb ? colorSampler.sample(sm, tb).b : 0.0;
    float3 c = float3(red, cg.g, blue);
    float alpha = okg ? cg.a : 1.0;
    if (wt.w > 0.5 && okg) {
      // lining up: grid every 0.2 half eye heights and a red cross in the middle, drawn straight before the lens bend
      float2 gq = (pg - 0.5) / per;
      float2 cell = abs(fract(gq * 5.0 + 0.5) - 0.5) / max(fwidth(gq * 5.0), float2(1e-4));
      float line = 1.0 - min(min(cell.x, cell.y), 1.0);
      c = mix(c, float3(1.0), line * 0.8);
      float2 xs = abs(gq) / max(fwidth(gq), float2(1e-4));
      bool arm = (abs(gq.x) < 0.25 && xs.y < 2.5) || (abs(gq.y) < 0.25 && xs.x < 2.5);
      if (arm) { c = float3(1.0, 0.1, 0.1); alpha = 1.0; }
    }
    return half4(half3(c), half(alpha));
  }
  """

  private static let libraryLock = NSLock()
  private static var cachedLibrary: MTLLibrary?
  private static var cachedDevice: MTLDevice?

  static let symbols = ["lensA", "lensB", "warpX", "warpY", "warpZ", "warpT"]

  /// nil when Metal or the shader is not available; the eyes are then drawn without the lens pass
  static func makeTechnique(device: MTLDevice?) -> (SCNTechnique?, String?) {
    guard let device = device else { return (nil, "no Metal device") }
    // the shader is compiled once and shared by both eyes (compiling it took the main thread at the start)
    libraryLock.lock()
    if cachedLibrary == nil || cachedDevice !== device {
      do { cachedLibrary = try device.makeLibrary(source: source, options: nil); cachedDevice = device }
      catch { libraryLock.unlock(); return (nil, "shader: \(error.localizedDescription)") }
    }
    let library = cachedLibrary!
    libraryLock.unlock()
    var inputs: [String: Any] = ["colorSampler": "lensScene"]
    var syms: [String: Any] = [:]
    for s in symbols { inputs[s] = s; syms[s] = ["type": "vec4"] }
    let def: [String: Any] = [
      "passes": [
        "scene": [
          "draw": "DRAW_SCENE",
          // no depth target of our own: with one, SceneKit drew the camera picture but none of the 3D things
          // (0.1.0 (13): no target or spells in the eyes; the visual test shows the same on a Mac)
          "outputs": ["color": "lensScene"],
          "colorStates": ["clear": true, "clearColor": "sceneBackground"],
          "depthStates": ["clear": true],
        ],
        "lens": [
          "draw": "DRAW_QUAD",
          "metalVertexShader": "lens_vertex",
          "metalFragmentShader": "lens_fragment",
          "inputs": inputs,
          "outputs": ["color": "COLOR"],
        ],
      ],
      "sequence": ["scene", "lens"],
      "targets": ["lensScene": ["type": "color"]],
      "symbols": syms,
    ]
    guard let t = SCNTechnique(dictionary: def) else { return (nil, "technique definition refused") }
    t.library = library
    set(t, LensUniforms(a: simd_float4(0.5, 0.5, 0, 0), b: simd_float4(0.5, 0.5, 0, 1)))
    turn(t, nil, tan: SIMD2<Float>(1, 1), grid: false)
    return (t, nil)
  }

  static func set(_ t: SCNTechnique, _ u: LensUniforms) {
    t.setValue(NSValue(scnVector4: SCNVector4(u.a.x, u.a.y, u.a.z, u.a.w)), forKey: "lensA")
    t.setValue(NSValue(scnVector4: SCNVector4(u.b.x, u.b.y, u.b.z, u.b.w)), forKey: "lensB")
  }

  /// the head turn (rows of the rotation from the picture as it should look now to the drawn one), or nil for none
  static func turn(_ t: SCNTechnique, _ r: simd_float3x3?, tan: SIMD2<Float>, grid: Bool) {
    let m = r ?? matrix_identity_float3x3
    // row i of m: (m[0][i], m[1][i], m[2][i]) since simd matrices are stored by column
    for (i, k) in ["warpX", "warpY", "warpZ"].enumerated() {
      t.setValue(NSValue(scnVector4: SCNVector4(m[0][i], m[1][i], m[2][i], 0)), forKey: k)
    }
    t.setValue(NSValue(scnVector4: SCNVector4(tan.x, tan.y, r == nil ? 0 : 1, grid ? 1 : 0)), forKey: "warpT")
  }
}
