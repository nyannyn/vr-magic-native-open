import CoreGraphics
import simd

/// The camera that took one picture: where it was and how it maps picture points to rays.
/// Taken from the same ARFrame as the picture, so a hand seen in that picture is placed with the camera
/// as it was at that moment, even if the head has moved since. Works on any thread. Pure math, so the Mac test checks it too.
struct CameraGeometry {
  let transform: simd_float4x4
  let intrinsics: simd_float3x3
  let size: CGSize // picture size in pixels (landscape, as the sensor gives it)

  var position: simd_float3 { simd_make_float3(transform.columns.3) }
  var forward: simd_float3 { -simd_normalize(simd_make_float3(transform.columns.2)) }

  /// the point `depth` meters from the camera along the ray through picture point `p` (0...1, top left)
  func world(_ p: CGPoint, depth: Float) -> simd_float3 {
    let fx = intrinsics[0][0], fy = intrinsics[1][1], cx = intrinsics[2][0], cy = intrinsics[2][1]
    let u = Float(p.x * size.width), v = Float(p.y * size.height)
    // camera space: x right, y up, looking down -z (the sensor's own landscape picture)
    let local = simd_normalize(simd_float3((u - cx) / fx, -(v - cy) / fy, -1))
    let dir = simd_normalize(simd_make_float3(transform * simd_float4(local, 0)))
    return position + dir * depth
  }

  /// a world point -> picture point (0...1, top left), or nil when it is behind the camera
  func picture(_ w: simd_float3) -> CGPoint? {
    let c = simd_make_float3(transform.inverse * simd_float4(w, 1))
    guard c.z < -0.01 else { return nil }
    let fx = intrinsics[0][0], fy = intrinsics[1][1], cx = intrinsics[2][0], cy = intrinsics[2][1]
    let u = cx + fx * (c.x / -c.z), v = cy - fy * (c.y / -c.z)
    return CGPoint(x: CGFloat(u) / size.width, y: CGFloat(v) / size.height)
  }
}

