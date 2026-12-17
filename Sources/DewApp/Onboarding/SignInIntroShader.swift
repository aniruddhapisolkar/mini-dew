// Multi-pass Metal source and uniform builder for the sign-in card's intro (10.5 s). Its generator isn't part of this
// repository: edit the shader and uniform math here.
// Design exception P4 (X22): multi-pass light LUT (and pre-baked fields off Apple GPUs) rather than byte-identical single-pass (2026-12-10).
import Foundation
import simd

/// The sign-in card's intro Metal source and uniform math (`GlassIntro`, `SignInIntro`), compiled when it plays.
enum SignInIntroShader {
  /// When the screen starts to darken (seconds since the first frame).
  static let asideAt: Double = 0.15
  /// When the glow behind the window is gone (seconds); 0: it goes with the sheet.
  static let glowEnd: Double = 0
  /// The ring from the glass's middle that wipes the dew: when it starts (seconds), how fast it grows (screen heights a
  /// second) and its wipe's soft edge (screen heights). 0 speed: no wipe.
  static let ringStart: Double = 3.8
  static let ringSpeed: Double = 0.22
  static let ringSoft: Double = 0.06

  /// Byte size of `TreeData` in the Metal shader (`16 + 32*32 + 160*32 + 128*48 = 12304`, rounded up to 16 KB).
  static let treeBufferBytes = 16384

  /// Parameters for the one-time static bake passes (`bakeWave`, `bakeDew`, `bakeGrain`): the shader's `BakeParams`.
  struct BakeParams {
    var paneHalf: SIMD2<Float>
    var paneCenter: SIMD2<Float>
    var screenSize: SIMD2<Float>   // W, H
    var dewOrigin: SIMD2<Float>    // pixel offset (ix0, iy0) of dewTex (0,0) in screen pixels
  }

  /// Per-frame constants computed on the CPU and passed in buffer(2).
  struct Uniforms {
    var paneGeom: SIMD4<Float>     // center.xy, half.xy
    var paneState: SIMD4<Float>    // scale, invScale, alpha, radius
    var screenAlpha: SIMD4<Float>  // sheet, dark, deskDark, keepOutAlpha
    var spillDawn: SIMD4<Float>    // keepInAlpha, spillFactor, dawn, settled
    var sunPos: SIMD4<Float>       // sun.xy, t, H
    var sunCol: SIMD4<Float>       // sunCol.rgb, ditherSeed ((frame % 977) * 17)
    var rippleA: SIMD4<Float>      // tau, ringR, rippleK, rippleInvFollow
    var rippleB: SIMD4<Float>      // rippleAmp, rippleMaxFront, rippleMaxBack, domeK
    var glintA: SIMD4<Float>       // hv.xyz, gl0
    var glintB: SIMD4<Float>       // toSun.xy, W, winTake
    var spans: SIMD4<Float>        // lutInvSpan.xy, paneInvSpan.xy
    var dewUV: SIMD4<Float>        // dewScale.xy, dewBias.xy
    var outerNDC: SIMD4<Float>     // outerMinNDC.xy, outerMaxNDC.xy
    var innerNDC: SIMD4<Float>     // innerMinNDC.xy, innerMaxNDC.xy
    var winA: SIMD4<Float>         // winRise, winTilt, winFit, winWallScale
    var winB: SIMD4<Float>         // winC.xy, winHalf.xy
    var winC: SIMD4<Float>         // winStartPos.xy, clock, 0
    var winPatchCol: SIMD4<Float>  // rgb, 0
    var winAurCol: SIMD4<Float>    // rgb, 0
    var winOwn: SIMD4<Float>       // rgb, 0
  }

  static func uniforms(t: Float, clock: Float, sheet: Float, width W: Float, height H: Float, frame: Int,
                       paneHalf pHalf: SIMD2<Float>, paneCenter pCenter0: SIMD2<Float>, paneRadius: Float,
                       dewOrigin: SIMD2<Float>, dewSize: SIMD2<Float>) -> Uniforms {
    let aspect = W / max(H, 1)
    let spk = spring(t - 0.6, omega: 7.0, zeta: 0.75)
    let paneScale = mix(0.94, 1.0, spk)
    let paneCenter = pCenter0 + SIMD2<Float>(0, mix(-0.04, 0, spk))
    let paneAlpha = ease((t - 0.6) / 0.9)

    let aL = sat((t - 7.9) / max(0.01, 8.22 - 7.9)) * 0.45
    let bL = ease((t - 8.22) / max(0.01, 9.07 - 8.22)) * (1 - 0.45)
    let dk = ease((t - 0.15) / 1.3) * (1 - (aL + bL))
    let deskDark = mix(1, 1 - 0.99999, dk)
    let keepOutAlpha = 1 - pow(max(deskDark, 1e-6), 1 / 2.2)
    let keepInAlpha = 1 - pow(max(deskDark * (1 - paneAlpha), 1e-6), 1 / 2.2)
    let spillFactor = 0.06 * paneAlpha * (1 - 0.99999) / deskDark

    let dawn = ease((t - 1.0) / 2.6)
    var sk = sat((t - 1.2) / 5.0)
    sk = 1 - (1 - sk) * (1 - sk)
    let sun = mix2(SIMD2<Float>(0, -0.45), SIMD2<Float>(0, -0.317), sk)
    let elev = sat((sun.y - (-0.305)) / 0.25)
    let sunCol = mix3(SIMD3<Float>(1.0, 0.6858, 0.0616), SIMD3<Float>(1.0, 0.9, 0.72), elev)

    let tau = t - 3.8
    var ringR: Float = 0, rippleK: Float = 0, rippleInvFollow: Float = 0, rippleAmp: Float = 0
    var rippleMaxFront: Float = 0, rippleMaxBack: Float = 0, domeK: Float = 0
    if tau > 0 {
      ringR = 0.22 * tau
      let len = 0.095 * (1 + 0.15 * tau)
      rippleK = 6.2831853 / len
      let followLen = 0.7 * len
      rippleInvFollow = 1 / followLen
      rippleAmp = 0.0006 * exp(-tau / 2.2) / sqrt(1 + ringR / 0.12) * smoothstep(0, 0.12, tau)
      rippleMaxFront = 4.6 * 0.022 + 0.004
      rippleMaxBack = 4.6 * followLen + 0.004
      domeK = 0.0045 * smoothstep(0, 0.12, tau) * exp(-tau / 0.35)
    }

    let toSun = simd_normalize(SIMD2<Float>(-0.6, 0.8))
    let hv = simd_normalize(SIMD3<Float>(toSun.x * 0.06, toSun.y * 0.06, 1))
    let gl0 = pow(sat(hv.z), 3000)
    let settled = ease((t - 5.4) / 1.2)
    let lutInvSpan = 0.5 / SIMD2<Float>(0.5 * aspect + 0.22, 0.5 + 0.22)
    let paneInvSpan = 0.5 / (pHalf + SIMD2<Float>(repeating: 0.015))
    let dewScale = SIMD2<Float>(H / max(dewSize.x, 1), -H / max(dewSize.y, 1))
    let dewBias = SIMD2<Float>((pCenter0.x * H + 0.5 * W - dewOrigin.x) / max(dewSize.x, 1),
                               (0.5 * H - pCenter0.y * H - dewOrigin.y) / max(dewSize.y, 1))

    let ga = ease((t - 5.8) / 2.6)
    let winTake = ga > 0 ? ease(ga) : 0

    let padQ = SIMD2<Float>(2.0 / max(H, 1), 2.0 / max(H, 1))
    let outerMinQ = paneCenter - pHalf * paneScale - padQ
    let outerMaxQ = paneCenter + pHalf * paneScale + padQ
    let outerMinNDC = simd_clamp(SIMD2<Float>(outerMinQ.x / (0.5 * aspect), outerMinQ.y / 0.5),
                                 SIMD2<Float>(repeating: -1), SIMD2<Float>(repeating: 1))
    let outerMaxNDC = simd_clamp(SIMD2<Float>(outerMaxQ.x / (0.5 * aspect), outerMaxQ.y / 0.5),
                                 SIMD2<Float>(repeating: -1), SIMD2<Float>(repeating: 1))

    let inset: Float = max(paneRadius + 0.004, winTake > 0 ? 0.065 : 0.048)
    let innerHalf = simd_max(pHalf - SIMD2<Float>(repeating: inset), SIMD2<Float>(repeating: 0)) * paneScale
    let innerMinQ = paneCenter - innerHalf
    let innerMaxQ = paneCenter + innerHalf
    let innerMinNDC = simd_clamp(SIMD2<Float>(innerMinQ.x / (0.5 * aspect), innerMinQ.y / 0.5), outerMinNDC, outerMaxNDC)
    let innerMaxNDC = simd_clamp(SIMD2<Float>(innerMaxQ.x / (0.5 * aspect), innerMaxQ.y / 0.5), outerMinNDC, outerMaxNDC)

    let rise = ease((t - 1.4) / 4.6)
    let come = rise > 0 ? pow(rise, 1.8) : 0
    let side = ease((t - 1.4 - 1.8) / 3.2)
    let down = ease((t - 1.4) / 2.2)
    let tiltNow = mix(0.02, 0.16, side)
    let fit = pHalf.y / 0.26
    var path = pCenter0 + SIMD2<Float>(0, mix(0.151, 0.096, down)) * fit
    var halfW = SIMD2<Float>(0.58, 0.46) * fit
    path.y -= (tiltNow - 0.02) * halfW.x
    halfW.y += 0.03 * fit * side * 0.5
    path.y -= 0.03 * fit * side * 0.5
    let winStartPos = pCenter0 + SIMD2<Float>(0, 0.151) * fit
    let wall: Float = ga > 0 ? (1 - ease((ga - 0.7) / 0.3)) : 1
    let scale = 0.95 * come * wall
    let winPatchCol = mix3(SIMD3<Float>(1.0, 0.42, 0.12), SIMD3<Float>(1.0, 0.88, 0.76), rise) * (mix(0.25, 1.0, rise) * scale)
    let winAurCol = SIMD3<Float>(1.0, 0.32, 0.03) * (2.1 * mix(1.0, 0.6, rise) * scale)
    let winOwn = SIMD3<Float>(1.0, 0.68, 0.39) * (0.95 * come * 0.52)

    return Uniforms(
      paneGeom: SIMD4(paneCenter.x, paneCenter.y, pHalf.x, pHalf.y),
      paneState: SIMD4(paneScale, 1 / paneScale, paneAlpha, paneRadius),
      screenAlpha: SIMD4(sheet, dk, deskDark, keepOutAlpha),
      spillDawn: SIMD4(keepInAlpha, spillFactor, dawn, settled),
      sunPos: SIMD4(sun.x, sun.y, t, H),
      sunCol: SIMD4(sunCol.x, sunCol.y, sunCol.z, Float((frame % 977) * 17)),
      rippleA: SIMD4(tau, ringR, rippleK, rippleInvFollow),
      rippleB: SIMD4(rippleAmp, rippleMaxFront, rippleMaxBack, domeK),
      glintA: SIMD4(hv.x, hv.y, hv.z, gl0),
      glintB: SIMD4(toSun.x, toSun.y, W, winTake),
      spans: SIMD4(lutInvSpan.x, lutInvSpan.y, paneInvSpan.x, paneInvSpan.y),
      dewUV: SIMD4(dewScale.x, dewScale.y, dewBias.x, dewBias.y),
      outerNDC: SIMD4(outerMinNDC.x, outerMinNDC.y, outerMaxNDC.x, outerMaxNDC.y),
      innerNDC: SIMD4(innerMinNDC.x, innerMinNDC.y, innerMaxNDC.x, innerMaxNDC.y),
      winA: SIMD4(rise, tiltNow, fit, scale),
      winB: SIMD4(path.x, path.y, halfW.x, halfW.y),
      winC: SIMD4(winStartPos.x, winStartPos.y, clock, 0),
      winPatchCol: SIMD4(winPatchCol.x, winPatchCol.y, winPatchCol.z, 0),
      winAurCol: SIMD4(winAurCol.x, winAurCol.y, winAurCol.z, 0),
      winOwn: SIMD4(winOwn.x, winOwn.y, winOwn.z, 0)
    )
  }

  private static func sat(_ x: Float) -> Float { min(max(x, 0), 1) }
  private static func ease(_ x: Float) -> Float { let c = sat(x); return c * c * (3 - 2 * c) }
  private static func smoothstep(_ a: Float, _ b: Float, _ x: Float) -> Float { ease((x - a) / (b - a)) }
  private static func mix(_ a: Float, _ b: Float, _ t: Float) -> Float { a + (b - a) * t }
  private static func mix2(_ a: SIMD2<Float>, _ b: SIMD2<Float>, _ t: Float) -> SIMD2<Float> { a + (b - a) * t }
  private static func mix3(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ t: Float) -> SIMD3<Float> { a + (b - a) * t }
  private static func spring(_ t: Float, omega: Float, zeta: Float) -> Float {
    if t <= 0 { return 0 }
    let wd = omega * sqrt(max(1 - zeta * zeta, 1e-4))
    return 1 - exp(-zeta * omega * t) * (cos(wd * t) + zeta * omega / wd * sin(wd * t))
  }

  static let source = #"""
// Sign-in intro look: static bakes (wave + corner glow, dew, wall grain, dither), per-frame tree/leaves + window light
// LUTs + ripple field, and a three-region zero-overdraw render pass (outside, bevel, interior).

#include <metal_stdlib>
using namespace metal;

#define P_exposure 0.7381f
#define P_waviness 0.005f
#define P_wavinessScale 20.0f
#define P_transmit 0.38f
#define P_glassTintR 0.86f
#define P_glassTintG 0.8f
#define P_glassTintB 0.74f
#define P_glassBaseR 0.006f
#define P_glassBaseG 0.006f
#define P_glassBaseB 0.008f
#define P_haze 0.25f
#define P_hazeTintR 0.85f
#define P_hazeTintG 0.74f
#define P_hazeTintB 0.62f
#define P_refract 0.9f
#define P_dispersion 0.28f
#define P_caustic 0.05f
#define P_glint 1.2f
#define P_glintTilt 0.06f
#define P_glintPower 3000.0f
#define P_glintReach 0.25f
#define P_glintFloor 0.02f
#define P_reflDistort 0.6f
#define P_reflColorR 0.75f
#define P_reflColorG 0.85f
#define P_reflColorB 1.0f
#define P_topBox 0.02f
#define P_topBoxLow 0.15f
#define P_topBoxHigh 0.5f
#define P_rim 0.2f
#define P_rimWidth 0.0018f
#define P_rimColorR 1.0f
#define P_rimColorG 0.85f
#define P_rimColorB 0.65f
#define P_bevelWidth 0.008f
#define P_bevelSlope 0.08f
#define P_edgeFade 0.006f
#define P_spillWidth 0.05f
#define P_winRimQuiet 0.15f
#define P_winCatch 2.0f
#define P_winCatchReach 0.13f
#define P_winCatchColR 1.0f
#define P_winCatchColG 0.86f
#define P_winCatchColB 0.66f
#define P_winCatchGlow 0.45f
#define P_winCatchGlowReach 0.22f
#define P_winPrism 0.9f
#define P_winPrismWidth 0.008f
#define P_dropX 0.0f
#define P_dropY 0.0f
#define P_domeR 0.05f
#define P_ringFront 0.022f
#define P_reflect 0.12f
#define P_dewCell 0.0055f
#define P_dewCellGrow 1.8f
#define P_dewDensity 0.2f
#define P_dewDensityBig 0.035f
#define P_dewSize 0.42f
#define P_dewSizeMin 0.25f
#define P_dewSag 0.08f
#define P_dewSteep 0.6f
#define P_dewEdge 0.6f
#define P_dewPatch 0.5f
#define P_dewPatchScale 9.0f
#define P_dewLens 0.35f
#define P_dewClear 0.5f
#define P_dewTransmit 0.6f
#define P_dewSparkle 0.25f
#define P_dewGlintTilt 0.15f
#define P_dewShake 0.05f
#define P_dewStart 2.0f
#define P_dewGrow 1.2f
#define P_dewSpread 1.8f
#define P_dewWipeSoft 0.06f
#define P_dewWipeClear 0.5f
#define P_winSoftNear 0.004f
#define P_winSoftFar 0.05f
#define P_winWarp 0.004f
#define P_winAurSoft 0.26f
#define P_winPale 0.8f
#define P_winLeaves 0.92f
#define P_winDeskAdd 0.6f
#define P_winAmbientR 0.02f
#define P_winAmbientG 0.015f
#define P_winAmbientB 0.012f
#define P_winGrain 0.08f
#define P_winWallR 0.06f
#define P_winWallG 0.04f
#define P_winWallB 0.03f
#define P_winLeafSoft 1.0f
#define P_winLeafFollow 2.4f
#define P_winLeafGone 0.42f
#define P_winShadowOffX 0.019f
#define P_winShadowOffY -0.025f
#define P_winShadowSoft 0.006f
#define P_winShadowColR 0.55f
#define P_winShadowColG 0.43f
#define P_winShadowColB 0.3f
#define P_tonemapHue 0.6468f

constant float LUT_MARGIN = 0.22f;
constant float PANE_MARGIN = 0.015f;
constant float2 leafSpaceLo = float2(-0.8f, -0.2f);
constant float2 leafSpaceSize = float2(1.7f, 1.2f);
constant float TREE_NEAR = 0.06f;

struct BakeParams {
  float2 paneHalf;
  float2 paneCenter;
  float2 screenSize;
  float2 dewOrigin;
};

struct FrameUniforms {
  float4 paneGeom;      // center.xy, half.xy
  float4 paneState;     // scale, invScale, alpha, radius
  float4 screenAlpha;   // sheet, dark, deskDark, keepOutAlpha
  float4 spillDawn;     // keepInAlpha, spillFactor, dawn, settled
  float4 sunPos;        // sun.xy, t, H
  float4 sunCol;        // sunCol.rgb, ditherSeed
  float4 rippleA;       // tau, ringR, rippleK, rippleInvFollow
  float4 rippleB;       // rippleAmp, rippleMaxFront, rippleMaxBack, domeK
  float4 glintA;        // hv.xyz, gl0
  float4 glintB;        // toSun.xy, W, winTake
  float4 spans;         // lutInvSpan.xy, paneInvSpan.xy
  float4 dewUV;         // dewScale.xy, dewBias.xy
  float4 outerNDC;      // outerMinNDC.xy, outerMaxNDC.xy
  float4 innerNDC;      // innerMinNDC.xy, innerMaxNDC.xy
  float4 winA;          // winRise, winTilt, winFit, winWallScale
  float4 winB;          // winC.xy, winHalf.xy
  float4 winC;          // winStartPos.xy, clock, 0
  float4 winPatchCol;   // rgb, 0
  float4 winAurCol;     // rgb, 0
  float4 winOwn;        // rgb, 0
};

struct LimbHeader {
  float2 bmin;
  float2 bmax;
  uint segStart;
  uint segCount;
  float sminK;
  float pad;
};

struct SegPiece {
  float2 a;
  float2 ba;
  float invBa2;
  float r0;
  float dr;
  float pad;
};

struct LeafPiece {
  float2 at;
  float2 dir;
  float len;
  float invHalfLen;
  float2 center;
  float reach;
  float pad0, pad1, pad2;
};

struct TreeData {
  uint limbCount;
  uint leafCount;
  uint pad0, pad1;
  LimbHeader limbs[32];
  SegPiece segs[160];
  LeafPiece leaves[128];
};

static inline float ease(float x) { x = saturate(x); return x * x * (3.0f - 2.0f * x); }

static inline float sdRoundRect(float2 p, float2 b, float r) {
  float2 q = abs(p) - b + r;
  return length(max(q, 0.0f)) + min(max(q.x, q.y), 0.0f) - r;
}

static inline float2 sdRoundRectGrad(float2 p, float2 b, float r) {
  float2 s = select(float2(1.0f), float2(-1.0f), p < 0.0f);
  float2 q = abs(p) - b + r;
  if (q.x > 0.0f && q.y > 0.0f) return normalize(q) * s;
  return q.x > q.y ? float2(s.x, 0.0f) : float2(0.0f, s.y);
}

static inline float hash12(float2 p) {
  float3 p3 = fract(float3(p.xyx) * 0.1031f);
  p3 += dot(p3, p3.yzx + 33.33f);
  return fract((p3.x + p3.y) * p3.z);
}


static float valueNoise(float2 p) {
  float2 i = floor(p);
  float2 f = p - i;
  f = f * f * (3.0f - 2.0f * f);
  return mix(mix(hash12(i), hash12(i + float2(1.0f, 0.0f)), f.x),
             mix(hash12(i + float2(0.0f, 1.0f)), hash12(i + float2(1.0f, 1.0f)), f.x), f.y);
}

static inline float3 acesF(float3 x) {
  return saturate((x * (2.51f * x + 0.03f)) / (x * (2.43f * x + 0.59f) + 0.14f));
}

static inline float3 toneMapF(float3 x) {
  float3 a = acesF(x);
  float L = dot(x, float3(0.2126f, 0.7152f, 0.0722f));
  float acL = saturate((L * (2.51f * L + 0.03f)) / (L * (2.43f * L + 0.59f) + 0.14f));
  float3 h = x * (acL / max(L, 1e-6f));
  float m = max(h.r, max(h.g, h.b));
  h /= max(1.0f, m);
  return mix(a, h, P_tonemapHue);
}

// MARK: Static bake (once per drawable size)

kernel void bakeWave(texture2d<half, access::write> out [[texture(0)]],
                     constant BakeParams& B [[buffer(0)]],
                     uint2 gid [[thread_position_in_grid]]) {
  uint W = out.get_width(), H = out.get_height();
  if (gid.x >= W || gid.y >= H) return;
  float2 uv = (float2(gid) + 0.5f) / float2(W, H);
  float2 pl = (uv * 2.0f - 1.0f) * (B.paneHalf + PANE_MARGIN);
  const float2 dirs[6] = {float2(0.96f, 0.28f), float2(-0.42f, 0.91f), float2(0.71f, -0.70f),
                          float2(-0.88f, -0.47f), float2(0.17f, 0.99f), float2(0.55f, 0.83f)};
  const float freqs[6] = {1.0f, 1.37f, 1.91f, 2.63f, 3.71f, 5.17f};
  const float phases[6] = {0.3f, 1.7f, 4.1f, 2.2f, 5.3f, 0.9f};
  float2 g = 0.0f;
  for (int i = 0; i < 6; i++) {
    float k = P_wavinessScale * freqs[i];
    g += dirs[i] * cos(dot(dirs[i], pl) * k + phases[i]) / freqs[i];
  }
  g *= P_waviness;
  float2 corner = float2(-B.paneHalf.x, B.paneHalf.y);
  float catchGlow = exp(-length(pl - corner) / P_winCatchGlowReach);
  out.write(half4(half(g.x), half(g.y), half(catchGlow), 0.0h), gid);
}

kernel void bakeGrain(texture2d<half, access::write> out [[texture(0)]],
                      uint2 gid [[thread_position_in_grid]]) {
  uint W = out.get_width(), H = out.get_height();
  if (gid.x >= W || gid.y >= H) return;
  float2 q = float2(float(gid.x) + 0.5f - 0.5f * float(W), 0.5f * float(H) - float(gid.y) - 0.5f) / float(H);
  float g = (valueNoise(q * 700.0f) + 0.5f * valueNoise(q * 1500.0f + 4.1f)) / 1.5f;
  out.write(half4(half(g), 0.0h, 0.0h, 0.0h), gid);
}

kernel void bakeDither(texture2d<half, access::write> out [[texture(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
  float2 s = float2(gid);
  float n = hash12(s) + hash12(s + 71.3f) - 1.0f;
  out.write(half4(half(n), 0.0h, 0.0h, 0.0h), gid);
}

// out0 (.rgba8Snorm): (v.x, v.y, when) with when = -1 on empty pixels.
// out1 (.rg8Unorm): (winA / 4, winB / 4) for the wipe ramp (winA, winB <= 2.5).
kernel void bakeDew(texture2d<half, access::write> out0 [[texture(0)]],
                    texture2d<half, access::write> out1 [[texture(1)]],
                    constant BakeParams& B [[buffer(0)]],
                    uint2 gid [[thread_position_in_grid]]) {
  uint DW = out0.get_width(), DH = out0.get_height();
  if (gid.x >= DW || gid.y >= DH) return;
  float screenH = B.screenSize.y;
  float2 pix = B.dewOrigin + float2(gid) + 0.5f;
  float2 p = float2(pix.x - 0.5f * B.screenSize.x, 0.5f * screenH - pix.y) / screenH - B.paneCenter;

  float2 winV = 0.0f;
  float winWhen = -1.0f;
  float winA = 0.0f, winB = 0.0f;
  float cell = P_dewCell;
  float amount = mix(1.0f - P_dewPatch, 1.0f, valueNoise(p * P_dewPatchScale + 17.0f));
  const float angles[3] = {0.0f, 0.61f, 1.27f};
  for (int layer = 0; layer < 3; layer++) {
    float cs = cos(angles[layer]), sn = sin(angles[layer]);
    float2 pp = float2(cs * p.x - sn * p.y, sn * p.x + cs * p.y) / cell;
    float2 first = floor(pp - 0.5f);
    float salt = float(layer) * 41.7f;
    float density = mix(P_dewDensity, P_dewDensityBig, float(layer) * 0.5f) * amount;
    float best = 1.0f;
    for (int k = 0; k < 4; k++) {
      float2 id = first + float2(k & 1, k >> 1);
      float h = hash12(id + salt);
      float present = saturate((density - h) / 0.08f);
      if (present <= 0.0f) continue;
      float size = mix(P_dewSizeMin, P_dewSize, hash12(id * 1.37f + salt + 3.1f));
      float when = hash12(id * 2.13f + salt + 1.3f);
      float2 c = id + float2(hash12(id * 0.71f + salt + 7.7f), hash12(id * 1.91f + salt + 5.3f));
      float2 d = pp - c;
      float2 v = float2(cs * d.x + sn * d.y, -sn * d.x + cs * d.y) / size;
      v.y *= v.y > 0.0f ? (1.0f + P_dewSag) : (1.0f - P_dewSag);
      float r = length(v);
      if (r >= best) continue;
      best = r;
      winV = v;
      winWhen = when;
      winA = (density - h) / 0.08f;
      winB = density / 0.08f;
    }
    cell *= P_dewCellGrow;
  }
  out0.write(half4(half(winV.x), half(winV.y), half(winWhen), 0.0h), gid);
  out1.write(half4(half(saturate(winA * 0.25f)), half(saturate(winB * 0.25f)), 0.0h, 0.0h), gid);
}

// MARK: Autumn tree layout + tile-culled distance field

struct Limb { float2 a, b, c; float r0, r1; float crook, seed; };
static float2 bezier(float2 a, float2 b, float2 c, float s) { return mix(mix(a, b, s), mix(b, c, s), s); }
static float2 rotate2(float2 v, float a) { float c = cos(a), s = sin(a); return float2(c * v.x - s * v.y, s * v.x + c * v.y); }
static float droop(float2 dir, float amount) { return amount * clamp(-dir.x * 2.5f, -1.0f, 1.0f); }
static Limb makeLimb(float2 a, float2 dir, float len, float bend, float r0, float r1, float crook = 0.0f, float seed = 0.0f) {
  Limb l; l.a = a; l.b = a + dir * len * 0.5f; l.c = l.b + rotate2(dir, bend) * len * 0.5f;
  l.r0 = r0; l.r1 = r1; l.crook = crook * len; l.seed = seed; return l;
}
static float2 limbAt(Limb l, float s) {
  float2 at = bezier(l.a, l.b, l.c, s);
  if (l.crook == 0.0f) return at;
  float2 dir = normalize(l.c - l.a);
  float w = (sin(s * 9.4f + l.seed) * 0.6f + sin(s * 17.0f + l.seed * 2.3f) * 0.4f) * 4.0f * s * (1.0f - s);
  return at + float2(-dir.y, dir.x) * w * l.crook;
}
static float2 limbDir(Limb l, float s) { return normalize(mix(l.b - l.a, l.c - l.b, s)); }
static float limbR(Limb l, float s) { return mix(l.r0, l.r1, s); }

static void emitLimbRange(device TreeData* td, thread uint& nLimb, thread uint& nSeg, Limb l, int totalPieces, int k0, int k1, float sminK) {
  if (nLimb >= 32 || nSeg + uint(k1 - k0 + 1) > 160) return;
  uint start = nSeg;
  float2 bmin = float2(1e9f), bmax = float2(-1e9f);
  float maxR = max(l.r0, l.r1) + TREE_NEAR + 0.006f;
  float2 prev = k0 == 1 ? l.a : limbAt(l, float(k0 - 1) / float(totalPieces));
  bmin = min(bmin, prev); bmax = max(bmax, prev);
  for (int k = k0; k <= k1; k++) {
    float s0 = float(k - 1) / float(totalPieces), s1 = float(k) / float(totalPieces);
    float2 cur = limbAt(l, s1);
    bmin = min(bmin, cur); bmax = max(bmax, cur);
    float2 ba = cur - prev;
    float r0 = limbR(l, s0), r1 = limbR(l, s1);
    td->segs[nSeg].a = prev;
    td->segs[nSeg].ba = ba;
    td->segs[nSeg].invBa2 = 1.0f / max(dot(ba, ba), 1e-8f);
    td->segs[nSeg].r0 = r0;
    td->segs[nSeg].dr = r1 - r0;
    nSeg++;
    prev = cur;
  }
  td->limbs[nLimb].bmin = bmin - maxR;
  td->limbs[nLimb].bmax = bmax + maxR;
  td->limbs[nLimb].segStart = start;
  td->limbs[nLimb].segCount = uint(k1 - k0 + 1);
  td->limbs[nLimb].sminK = sminK;
  nLimb++;
}

static void emitLeafFlat(device TreeData* td, thread uint& nLeaf, float2 at, float2 dir, float len) {
  if (nLeaf >= 128) return;
  td->leaves[nLeaf].at = at;
  td->leaves[nLeaf].dir = dir;
  td->leaves[nLeaf].len = len;
  td->leaves[nLeaf].invHalfLen = 2.0f / len;
  td->leaves[nLeaf].center = at + dir * (len * 0.78f);
  td->leaves[nLeaf].reach = len * 0.8f + 1.5f * TREE_NEAR;
  nLeaf++;
}

kernel void autumnTreeBuild(device TreeData* td [[buffer(3)]],
                            constant FrameUniforms& U [[buffer(2)]],
                            uint gid [[thread_position_in_grid]]) {
  if (gid != 0) return;
  float t = U.winC.z > 0.0f ? U.winC.z : U.sunPos.z;
  uint nLimb = 0, nSeg = 0, nLeaf = 0;
  float sway = sin(t * 0.55f) * 0.01f;
  Limb trunk = makeLimb(float2(1.05f, 0.73f), normalize(float2(-1.0f, -0.12f)), 1.8f, 0.22f + sway, 0.04f, 0.009f, 0.022f, 1.3f);
  emitLimbRange(td, nLimb, nSeg, trunk, 18, 1, 6, -1.0f);
  emitLimbRange(td, nLimb, nSeg, trunk, 18, 7, 12, -1.0f);
  emitLimbRange(td, nLimb, nSeg, trunk, 18, 13, 18, -1.0f);
  const float at[7] = {0.12f, 0.29f, 0.36f, 0.54f, 0.63f, 0.79f, 0.9f};
  const float side[7] = {1.0f, -1.0f, 1.0f, 1.0f, -1.0f, 1.0f, -1.0f};
  const float len[7] = {0.66f, 0.2f, 0.3f, 0.2f, 0.16f, 0.26f, 0.17f};
  const float turn[7] = {0.95f, 0.6f, 0.7f, 1.15f, 0.5f, 0.85f, 0.6f};
  for (int i = 0; i < 7; i++) {
    float2 a = limbAt(trunk, at[i]);
    float rp = limbR(trunk, at[i]);
    float wind = sin(t * 0.8f + float(i) * 1.7f) * 0.025f;
    float2 dir = rotate2(limbDir(trunk, at[i]), side[i] * turn[i] + wind);
    Limb br = makeLimb(a, dir, len[i], droop(dir, 0.35f), rp * 0.6f, 0.004f, 0.05f, float(i) * 2.7f);
    emitLimbRange(td, nLimb, nSeg, br, 6, 1, 6, 0.004f);
    int count = min(1 + int(len[i] * 6.0f), 5);
    for (int k = 0; k < count; k++) {
      float h = hash12(float2(float(i) * 3.1f, float(k) * 7.7f));
      float s = 0.3f + 0.62f * (float(k) + 0.4f * h) / float(count);
      float2 ta = limbAt(br, s);
      float tside = (k % 2 == 0) ? 1.0f : -1.0f;
      float tw = sin(t * 1.1f + float(i * 7 + k) * 1.3f) * 0.05f;
      float2 tdir = rotate2(limbDir(br, s), tside * mix(0.6f, 0.85f, h) + tw);
      float tl = mix(0.1f, 0.16f, hash12(float2(h, 2.3f))) * mix(1.0f, 0.7f, s);
      Limb tg = makeLimb(ta, tdir, tl, droop(tdir, 0.3f), limbR(br, s) * 0.7f, 0.0014f);
      emitLimbRange(td, nLimb, nSeg, tg, 3, 1, 3, 0.002f);
      for (int l = 0; l < 4; l++) {
        float hl = hash12(float2(h * 17.0f + float(l), float(i) + 0.3f));
        if (l < 3 && hl < P_winLeafGone) continue;
        float ls = l < 3 ? 0.3f + 0.25f * float(l) : 1.0f;
        float2 la = limbAt(tg, ls);
        float lside = l < 3 ? ((l % 2 == 0) ? 1.0f : -1.0f) : 0.0f;
        float flutter = sin(t * 1.6f + hl * 30.0f) * 0.08f;
        float spread = (hash12(float2(hl, 9.7f)) - 0.5f) * 0.9f;
        float2 ld = normalize(rotate2(limbDir(tg, ls), lside * 0.8f + spread + flutter) + float2(0.0f, -0.35f));
        emitLeafFlat(td, nLeaf, la, ld, mix(0.048f, 0.066f, hash12(float2(hl, 5.1f))));
      }
    }
    float2 be = limbAt(br, 1.0f), bd = limbDir(br, 1.0f);
    emitLeafFlat(td, nLeaf, be, normalize(rotate2(bd, 0.5f) + float2(0.0f, -0.5f)), 0.06f);
    emitLeafFlat(td, nLeaf, be, normalize(rotate2(bd, -0.5f) + float2(0.0f, -0.5f)), 0.052f);
  }
  float2 te = limbAt(trunk, 1.0f), tdDir = limbDir(trunk, 1.0f);
  emitLeafFlat(td, nLeaf, te, normalize(rotate2(tdDir, 0.4f) + float2(0.0f, -0.4f)), 0.06f);
  emitLeafFlat(td, nLeaf, te, normalize(rotate2(tdDir, -0.5f) + float2(0.0f, -0.3f)), 0.055f);
  td->limbCount = nLimb;
  td->leafCount = nLeaf;
}

static inline float smin(float a, float b, float k) {
  float h = saturate(0.5f + 0.5f * (b - a) / k);
  return mix(b, a, h) - k * h * (1.0f - h);
}

static inline float sdHangingLeafFast(float2 p, LeafPiece lf) {
  float stalk = lf.len * 0.28f;
  float2 pa = p - lf.at;
  float2 ba = lf.dir * stalk;
  float hs = saturate(dot(pa, ba) / max(dot(ba, ba), 1e-8f));
  float d = length(pa - ba * hs) - mix(0.0016f, 0.0012f, hs);
  float2 q = p - lf.center;
  float u = dot(q, lf.dir) * lf.invHalfLen;
  float v = dot(q, float2(-lf.dir.y, lf.dir.x));
  float w = lf.len * 0.27f * sqrt(saturate(1.0f - u * u)) * (1.0f - 0.3f * u) * (1.0f - 0.45f * max(u, 0.0f) * max(u, 0.0f));
  return min(d, max((abs(u) - 1.0f) * lf.len * 0.5f, abs(v) - w));
}

kernel void autumnLeaves(texture2d<half, access::write> out [[texture(0)]],
                         device const TreeData* td [[buffer(3)]],
                         uint2 gid [[thread_position_in_grid]],
                         uint2 tid [[thread_position_in_threadgroup]],
                         uint2 tgid [[threadgroup_position_in_grid]]) {
  uint LW = out.get_width(), LH = out.get_height();
  uint flatTid = tid.y * 16 + tid.x;

  threadgroup atomic_uint limbMask;
  threadgroup atomic_uint leafMask[4];
  if (flatTid == 0) atomic_store_explicit(&limbMask, 0u, memory_order_relaxed);
  if (flatTid < 4) atomic_store_explicit(&leafMask[flatTid], 0u, memory_order_relaxed);
  threadgroup_barrier(mem_flags::mem_threadgroup);

  float2 invSize = 1.0f / float2(LW, LH);
  float2 tileMin = leafSpaceLo + float2(tgid * 16) * invSize * leafSpaceSize;
  float2 tileMax = leafSpaceLo + float2((tgid + 1) * 16) * invSize * leafSpaceSize;
  float2 tileCenter = (tileMin + tileMax) * 0.5f;
  float tileRad = length((tileMax - tileMin) * 0.5f);

  uint nLimb = td->limbCount;
  if (flatTid < nLimb) {
    LimbHeader lh = td->limbs[flatTid];
    if (tileMax.x >= lh.bmin.x && tileMin.x <= lh.bmax.x && tileMax.y >= lh.bmin.y && tileMin.y <= lh.bmax.y) {
      atomic_fetch_or_explicit(&limbMask, 1u << flatTid, memory_order_relaxed);
    }
  }
  uint nLeaf = td->leafCount;
  if (flatTid < nLeaf) {
    LeafPiece lf = td->leaves[flatTid];
    if (length(tileCenter - lf.center) <= tileRad + lf.reach) {
      atomic_fetch_or_explicit(&leafMask[flatTid >> 5], 1u << (flatTid & 31), memory_order_relaxed);
    }
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);

  if (gid.x >= LW || gid.y >= LH) return;

  uint lm = atomic_load_explicit(&limbMask, memory_order_relaxed);
  uint lf0 = atomic_load_explicit(&leafMask[0], memory_order_relaxed);
  uint lf1 = atomic_load_explicit(&leafMask[1], memory_order_relaxed);
  uint lf2 = atomic_load_explicit(&leafMask[2], memory_order_relaxed);
  uint lf3 = atomic_load_explicit(&leafMask[3], memory_order_relaxed);

  if ((lm | lf0 | lf1 | lf2 | lf3) == 0u) {
    out.write(half4(1.0h), gid);
    return;
  }

  float2 p = leafSpaceLo + (float2(gid) + 0.5f) * invSize * leafSpaceSize;
  float d = 1.0f;
  while (lm != 0u) {
    uint idx = ctz(lm);
    lm &= lm - 1u;
    LimbHeader lh = td->limbs[idx];
    float m = 1.0f;
    for (uint s = 0; s < lh.segCount; s++) {
      SegPiece sp = td->segs[lh.segStart + s];
      float2 pa = p - sp.a;
      float h = saturate(dot(pa, sp.ba) * sp.invBa2);
      m = min(m, length(pa - sp.ba * h) - (sp.r0 + sp.dr * h));
    }
    d = (lh.sminK < 0.0f) ? min(d, m) : ((lh.sminK == 0.0f) ? m : smin(d, m, lh.sminK));
  }
  uint masks[4] = {lf0, lf1, lf2, lf3};
  for (uint w = 0; w < 4; w++) {
    uint m = masks[w];
    while (m != 0u) {
      uint bit = ctz(m);
      m &= m - 1u;
      LeafPiece lf = td->leaves[(w << 5) + bit];
      if (length(p - lf.center) <= lf.reach) {
        d = min(d, sdHangingLeafFast(p, lf));
      }
    }
  }
  out.write(half4(half(d)), gid);
}

// MARK: Per-frame windowLight LUTs

static inline float3 applyWinPale(float3 col) {
  float lum = dot(col, float3(0.2126f, 0.7152f, 0.0722f));
  return mix(col, lum * float3(1.0f, 0.96f, 0.9f), P_winPale * smoothstep(0.35f, 1.4f, lum));
}

kernel void buildWinLightLUT(texture2d<half, access::write> outWall [[texture(0)]],
                             texture2d<half, access::write> outGlass [[texture(1)]],
                             texture2d<half> leaves [[texture(2)]],
                             constant FrameUniforms& U [[buffer(2)]],
                             uint2 gid [[thread_position_in_grid]]) {
  uint LW = outWall.get_width(), LH = outWall.get_height();
  if (gid.x >= LW || gid.y >= LH) return;
  if (U.winA.x <= 0.0f) {
    outWall.write(half4(0.0h), gid);
    outGlass.write(half4(half3(P_winAmbientR, P_winAmbientG, P_winAmbientB), 0.0h), gid);
    return;
  }
  float3 raw = 0.0f;
  if (U.winA.w > 0.0f) {
    float aspect = U.glintB.z / U.sunPos.w;
    float2 halfSpan = float2(0.5f * aspect + LUT_MARGIN, 0.5f + LUT_MARGIN);
    float2 uv = (float2(gid) + 0.5f) / float2(LW, LH);
    float2 q = (uv * 2.0f - 1.0f) * halfSpan;

    float2 p = q - U.winB.xy;
    float s = p.x / U.winB.z;
    float r = (p.y + U.winA.y * p.x) / U.winB.w;
    float edgeX0 = (1.0f - abs(s)) * U.winB.z;
    float edgeY0 = (r > 0.0f ? 1.0f - r : 1.0f + r) * U.winB.w;

    if (edgeX0 >= -(P_winAurSoft + 0.008f) && edgeY0 >= -(P_winAurSoft + 0.008f)) {
      float far = saturate(0.5f + 0.5f * s);
      float wobble = P_winWarp * (valueNoise(q * 7.0f + 3.7f) + 0.5f * valueNoise(q * 19.0f + 1.1f) - 0.75f);
      float softS = mix(P_winSoftNear, P_winSoftFar, far);
      float softX = s > 0.0f ? P_winSoftFar : P_winSoftNear;
      float edgeX = edgeX0 + wobble;
      float edgeY = edgeY0 + wobble;
      float patch = smoothstep(-softX, softX, edgeX) * smoothstep(-softS, softS, edgeY);
      float aur = smoothstep(-P_winAurSoft, P_winAurSoft, edgeX) * smoothstep(-P_winAurSoft, P_winAurSoft, edgeY);

      if (patch > 0.0f) {
        float2 tp = (q - U.winC.xy - (U.winB.xy - U.winC.xy) * P_winLeafFollow) / U.winA.z;
        tp.y += U.winA.y * tp.x;
        float2 luv = (tp - leafSpaceLo) / leafSpaceSize;
        float ld = 1.0f;
        if (all(luv >= 0.0f) && all(luv <= 1.0f)) {
          constexpr sampler lin(filter::linear, address::clamp_to_edge);
          ld = float(leaves.sample(lin, luv).r);
        }
        float soft = mix(0.006f, 0.022f, far) * P_winLeafSoft;
        patch *= 1.0f - P_winLeaves * smoothstep(soft, -soft, ld);
      }
      raw = U.winPatchCol.rgb * patch + U.winAurCol.rgb * aur;
    }
  }
  float3 wallCol = applyWinPale(raw);
  outWall.write(half4(half3(wallCol), 0.0h), gid);
  float3 glassCol = U.glintB.w > 0.0f ? applyWinPale(mix(raw, U.winOwn.rgb, U.glintB.w)) : wallCol;
  outGlass.write(half4(half3(glassCol + float3(P_winAmbientR, P_winAmbientG, P_winAmbientB)), 0.0h), gid);
}

// MARK: Per-frame rippleTex

static float pulseFast(float r, float R, float k, float invFollowLen, float amp) {
  float x = r - R;
  float h;
  if (x > 0.0f) { float u = x / P_ringFront; h = exp(-u * u); }
  else { float u = x * invFollowLen; h = cos(k * x) * exp(-u * u); }
  return amp * h;
}

kernel void buildRippleTex(texture2d<half, access::write> out [[texture(0)]],
                           constant FrameUniforms& U [[buffer(2)]],
                           uint2 gid [[thread_position_in_grid]]) {
  uint RW = out.get_width(), RH = out.get_height();
  if (gid.x >= RW || gid.y >= RH) return;
  if (U.rippleA.x <= 0.0f) { out.write(half4(0.0h), gid); return; }
  float2 uv = (float2(gid) + 0.5f) / float2(RW, RH);
  float2 size = U.paneGeom.zw;
  float2 pl = (uv * 2.0f - 1.0f) * (size + PANE_MARGIN);
  float2 c = float2(P_dropX, P_dropY);
  const float e = 0.0016f;
  float R = U.rippleA.y;
  float lo = R - U.rippleB.z, hi = R + U.rippleB.y;
  float2 srcs[5] = {
    c,
    float2(2.0f * size.x - c.x, c.y), float2(-2.0f * size.x - c.x, c.y),
    float2(c.x, 2.0f * size.y - c.y), float2(c.x, -2.0f * size.y - c.y),
  };
  float gains[5] = {1.0f, P_reflect, P_reflect, P_reflect, P_reflect};
  float2 g = 0.0f; float lap = 0.0f;
  for (int i = 0; i < 5; i++) {
    float2 v = pl - srcs[i];
    float r2 = dot(v, v);
    if (r2 > hi * hi) continue;
    float r = max(sqrt(r2), 2.0f * e);
    if (r < lo) continue;
    float f0 = pulseFast(r - e, R, U.rippleA.z, U.rippleA.w, U.rippleB.x);
    float f1 = pulseFast(r, R, U.rippleA.z, U.rippleA.w, U.rippleB.x);
    float f2 = pulseFast(r + e, R, U.rippleA.z, U.rippleA.w, U.rippleB.x);
    float df = (f2 - f0) * (0.5f / e);
    float d2f = (f2 - 2.0f * f1 + f0) * (1.0f / (e * e));
    g += gains[i] * df * (v / r);
    lap += gains[i] * (d2f + df / r);
  }
  if (U.rippleB.w > 1e-7f) {
    float2 v = pl - c; float r2 = dot(v, v); float s2 = P_domeR * P_domeR;
    if (r2 < 20.0f * s2) {
      float gd = exp(-r2 / s2);
      g += -U.rippleB.w * gd * 2.0f * v / s2;
      lap += U.rippleB.w * gd * (4.0f * r2 / (s2 * s2) - 4.0f / s2);
    }
  }
  out.write(half4(half(g.x), half(g.y), half(lap), 0.0h), gid);
}

// MARK: 3-region zero-overdraw render pass

struct VOut {
  float4 pos [[position]];
  float2 q;
};

static inline VOut makeV(float2 ndc, constant FrameUniforms& U) {
  VOut o;
  o.pos = float4(ndc, 0.0f, 1.0f);
  o.q = float2(ndc.x * 0.5f * (U.glintB.z / U.sunPos.w), ndc.y * 0.5f);
  return o;
}

static inline float2 quadCorner(float2 b0, float2 b1, uint v) {
  const bool2 hi[6] = {bool2(false, false), bool2(true, false), bool2(true, true),
                       bool2(false, false), bool2(true, true), bool2(false, true)};
  return select(b0, b1, hi[v]);
}

vertex VOut outerStripsVert(uint vid [[vertex_id]], constant FrameUniforms& U [[buffer(2)]]) {
  uint quad = vid / 6, v = vid % 6;
  float2 mn = U.outerNDC.xy, mx = U.outerNDC.zw;
  float2 b0, b1;
  if (quad == 0) { b0 = float2(-1.0f, mx.y); b1 = float2(1.0f, 1.0f); }
  else if (quad == 1) { b0 = float2(-1.0f, -1.0f); b1 = float2(1.0f, mn.y); }
  else if (quad == 2) { b0 = float2(-1.0f, mn.y); b1 = float2(mn.x, mx.y); }
  else { b0 = float2(mx.x, mn.y); b1 = float2(1.0f, mx.y); }
  return makeV(quadCorner(b0, b1, v), U);
}

vertex VOut bevelStripsVert(uint vid [[vertex_id]], constant FrameUniforms& U [[buffer(2)]]) {
  uint quad = vid / 6, v = vid % 6;
  float2 omn = U.outerNDC.xy, omx = U.outerNDC.zw;
  float2 imn = U.innerNDC.xy, imx = U.innerNDC.zw;
  float2 b0, b1;
  if (quad == 0) { b0 = float2(omn.x, imx.y); b1 = float2(omx.x, omx.y); }
  else if (quad == 1) { b0 = float2(omn.x, omn.y); b1 = float2(omx.x, imn.y); }
  else if (quad == 2) { b0 = float2(omn.x, imn.y); b1 = float2(imn.x, imx.y); }
  else { b0 = float2(imx.x, imn.y); b1 = float2(omx.x, imx.y); }
  return makeV(quadCorner(b0, b1, v), U);
}

vertex VOut interiorRectVert(uint vid [[vertex_id]], constant FrameUniforms& U [[buffer(2)]]) {
  return makeV(quadCorner(U.innerNDC.xy, U.innerNDC.zw, vid), U);
}

static inline float sampleDither(
#ifndef DEW_APPLE_TIER
    texture2d<half> ditherTex,
#endif
    float2 pos, float seed) {
#ifdef DEW_APPLE_TIER
  float2 s = floor(pos) + seed;
  return (hash12(s) + hash12(s + 71.3f) - 1.0f) * (1.0f / 255.0f);
#else
  uint s = uint(seed);
  uint2 p = (uint2(pos) + uint2(s, s * 3u)) & 127u;
  return float(ditherTex.read(p).r) * (1.0f / 255.0f);
#endif
}

#ifdef DEW_APPLE_TIER
static inline float2 glassWavinessLive(float2 pl) {
  const float2 dirs[6] = {float2(0.96f, 0.28f), float2(-0.42f, 0.91f), float2(0.71f, -0.70f),
                          float2(-0.88f, -0.47f), float2(0.17f, 0.99f), float2(0.55f, 0.83f)};
  const float freqs[6] = {1.0f, 1.37f, 1.91f, 2.63f, 3.71f, 5.17f};
  const float phases[6] = {0.3f, 1.7f, 4.1f, 2.2f, 5.3f, 0.9f};
  float2 g = 0.0f;
  for (int i = 0; i < 6; i++) {
    float k = P_wavinessScale * freqs[i];
    g += dirs[i] * cos(dot(dirs[i], pl) * k + phases[i]) / freqs[i];
  }
  return g * P_waviness;
}

static inline void rippleFieldLive(float2 pl, constant FrameUniforms& U, thread float2& grad, thread float& lap) {
  grad = 0.0f;
  lap = 0.0f;
  if (U.rippleA.x <= 0.0f) return;
  float2 size = U.paneGeom.zw;
  float2 c = float2(P_dropX, P_dropY);
  const float e = 0.0016f;
  float R = U.rippleA.y;
  float lo = R - U.rippleB.z, hi = R + U.rippleB.y;
  float hi2 = hi * hi;
  int nSrc = (hi > min(size.x, size.y)) ? 5 : 1;
  float2 srcs[5] = {
    c,
    float2(2.0f * size.x - c.x, c.y), float2(-2.0f * size.x - c.x, c.y),
    float2(c.x, 2.0f * size.y - c.y), float2(c.x, -2.0f * size.y - c.y),
  };
  float gains[5] = {1.0f, P_reflect, P_reflect, P_reflect, P_reflect};
  for (int i = 0; i < nSrc; i++) {
    float2 v = pl - srcs[i];
    float r2 = dot(v, v);
    if (r2 > hi2) continue;
    float r = max(sqrt(r2), 2.0f * e);
    if (r < lo) continue;
    float f0 = pulseFast(r - e, R, U.rippleA.z, U.rippleA.w, U.rippleB.x);
    float f1 = pulseFast(r, R, U.rippleA.z, U.rippleA.w, U.rippleB.x);
    float f2 = pulseFast(r + e, R, U.rippleA.z, U.rippleA.w, U.rippleB.x);
    float df = (f2 - f0) * (0.5f / e);
    float d2f = (f2 - 2.0f * f1 + f0) * (1.0f / (e * e));
    grad += gains[i] * df * (v / r);
    lap += gains[i] * (d2f + df / r);
  }
  if (U.rippleB.w > 1e-7f) {
    float2 v = pl - c; float r2 = dot(v, v); float s2 = P_domeR * P_domeR;
    if (r2 < 20.0f * s2) {
      float gd = exp(-r2 / s2);
      grad += -U.rippleB.w * gd * 2.0f * v / s2;
      lap += U.rippleB.w * gd * (4.0f * r2 / (s2 * s2) - 4.0f / s2);
    }
  }
}

static inline float dewBeadsLive(float2 p, float t, float px, float wipe, thread float2& n, thread float2& w) {
  n = 0.0f;
  w = 0.0f;
  float cover = 0.0f;
  float cell = P_dewCell;
  float amount = mix(1.0f - P_dewPatch, 1.0f, valueNoise(p * P_dewPatchScale + 17.0f));
  float keep = 1.0f - wipe;
  if (amount * keep <= 0.0f) return 0.0f;
  const float angles[3] = {0.0f, 0.61f, 1.27f};
  constexpr float maxReach = P_dewSize / (1.0f - P_dewSag) + 1e-4f;
  constexpr float maxReach2 = maxReach * maxReach;
  constexpr float invMinSag = 1.0f / (1.0f - P_dewSag);
  for (int layer = 0; layer < 3; layer++) {
    float cs = cos(angles[layer]), sn = sin(angles[layer]);
    float2 pp = float2(cs * p.x - sn * p.y, sn * p.x + cs * p.y) / cell;
    float2 first = floor(pp - 0.5f);
    float salt = float(layer) * 41.7f;
    float density = mix(P_dewDensity, P_dewDensityBig, float(layer) * 0.5f) * amount * keep;
    float best = 1.0f;
    for (int k = 0; k < 4; k++) {
      float2 id = first + float2(k & 1, k >> 1);
      float present = saturate((density - hash12(id + salt)) / 0.08f);
      if (present <= 0.0f) continue;
      float dx = pp.x - (id.x + hash12(id * 0.71f + salt + 7.7f));
      if (abs(dx) >= maxReach) continue;
      float dy = pp.y - (id.y + hash12(id * 1.91f + salt + 5.3f));
      float d2 = dx * dx + dy * dy;
      if (d2 >= maxReach2) continue;
      float when = hash12(id * 2.13f + salt + 1.3f);
      float grow = ease((t - P_dewStart - when * P_dewSpread) / P_dewGrow);
      if (grow <= 0.0f) continue;
      float size = mix(P_dewSizeMin, P_dewSize, hash12(id * 1.37f + salt + 3.1f));
      float R = size * mix(0.25f, 1.0f, grow);
      float boundR = R * invMinSag * best;
      if (d2 >= boundR * boundR + 1e-6f) continue;
      float2 v = float2(cs * dx + sn * dy, -sn * dx + cs * dy) / R;
      v.y *= v.y > 0.0f ? (1.0f + P_dewSag) : (1.0f - P_dewSag);
      float r = length(v);
      if (r >= best) continue;
      float cov = smoothstep(1.0f, 1.0f - P_dewEdge, r) * saturate(cell * R / px) * present * grow;
      if (cov <= 0.0f) continue;
      best = r;
      cover = max(cover, cov);
      w = v;
      n = v * (1.0f - r * r) * P_dewSteep;
    }
    cell *= P_dewCellGrow;
  }
  return cover;
}
#endif

// MARK: Wall light and glass shading, written once for both tiers and every region
// These helpers are always_inline so each region compiles them as if written out in place: optimized on their own
// first, fast math reorders their arithmetic differently and moves pixels.

// The wall outside the glass: the light spilling from the pane's edge, and the window's patch of light with its grain
// and the pane's shadow on it. The outside region (`Outside`) casts the shadow only near the pane; the bevel (signed
// distance d) takes the patch as the glass's light, less its ambient, where it's over the glass. A template flag, so
// each region compiles only its own case.
template <bool Outside>
static inline __attribute__((always_inline)) float3 wallLight(float2 q, float2 pl, float d, float dScaled,
                               constant FrameUniforms& U, texture2d<half> winWallLUT, texture2d<half> winGlassLUT,
#ifndef DEW_APPLE_TIER
                               texture2d<half> grainTex,
#endif
                               float2 pos) {
  constexpr sampler lin(filter::linear, address::clamp_to_edge);
  float3 outside = 0.0f;
  if (U.spillDawn.y > 0.0f && dScaled < 0.32f) {
    float2 inset = U.paneGeom.zw - (U.paneState.w + 0.01f);
    float2 edge = clamp(pl, -inset, inset) * U.paneState.x + U.paneGeom.xy;
    float3 edgeLight = float3(winGlassLUT.sample(lin, edge * U.spans.xy + 0.5f).rgb);
    outside += edgeLight * (U.spillDawn.y * exp(-dScaled / P_spillWidth));
  }
  if (U.screenAlpha.y > 0.0f) {
    float3 wl = U.winA.x > 0.0f ? ((!Outside && d <= 0.0f && U.glintB.w > 0.0f)
                 ? (float3(winGlassLUT.sample(lin, q * U.spans.xy + 0.5f).rgb) - float3(P_winAmbientR, P_winAmbientG, P_winAmbientB))
                 : float3(winWallLUT.sample(lin, q * U.spans.xy + 0.5f).rgb)) : float3(0.0f);
    if (any(wl > 1e-4f)) {
      if (U.paneState.z > 0.0f && (!Outside || dScaled < 0.042f)) {
        float2 sp = (q - U.paneGeom.xy - float2(P_winShadowOffX, P_winShadowOffY)) * U.paneState.y;
        float sd = sdRoundRect(sp, U.paneGeom.zw, U.paneState.w) * U.paneState.x;
        if (sd < P_winShadowSoft) {
          wl *= mix(float3(1.0f), float3(P_winShadowColR, P_winShadowColG, P_winShadowColB),
                    U.paneState.z * smoothstep(P_winShadowSoft, -P_winShadowSoft, sd));
        }
      }
#ifdef DEW_APPLE_TIER
      float grain = 1.0f + P_winGrain * (valueNoise(q * 700.0f) + 0.5f * valueNoise(q * 1500.0f + 4.1f) - 0.75f);
#else
      float grain = 1.0f + P_winGrain * (float(grainTex.read(uint2(pos)).r) * 1.5f - 0.75f);
#endif
      outside += (wl * (P_winDeskAdd * grain) + float3(P_winWallR, P_winWallG, P_winWallB)) * U.screenAlpha.y;
    } else {
      outside += float3(P_winWallR, P_winWallG, P_winWallB) * U.screenAlpha.y;
    }
  }
  return outside;
}

// What the dew does where it sits: its cover, the slope its lens bends the light by, and `focus` (its sparkle is
// focus² × cover). Apple GPUs grow it live in float; other GPUs read the pre-baked dew in half.
#ifdef DEW_APPLE_TIER
typedef float DewValue;
#else
typedef half DewValue;
#endif

struct GlassDew {
  DewValue cover;
  float2 lens;
  float focus;
};

static inline __attribute__((always_inline)) GlassDew glassDew(float2 dp, float wiped, constant FrameUniforms& U
#ifndef DEW_APPLE_TIER
                                , texture2d<half> dewTex0, texture2d<half> dewTex1
#endif
                                ) {
  GlassDew d;
  d.cover = 0.0f;
  d.lens = 0.0f;
  d.focus = 0.0f;
#ifdef DEW_APPLE_TIER
  float2 nDew = 0.0f, wDew = 0.0f;
  d.cover = dewBeadsLive(dp, U.sunPos.z, 1.0f / (U.sunPos.w * U.paneState.x), wiped, nDew, wDew);
  d.lens = nDew * d.cover;
  d.focus = 1.0f - dot(wDew, wDew);
#else
  constexpr sampler nr(filter::nearest, address::clamp_to_edge);
  float2 duv = dp * U.dewUV.xy + U.dewUV.zw;
  half4 dd = dewTex0.sample(nr, duv);
  if (dd.z >= 0.0h) {
    float grow = ease((U.sunPos.z - P_dewStart - float(dd.z) * P_dewSpread) / P_dewGrow);
    if (grow > 0.0f) {
      float2 v = float2(dd.xy) / mix(0.25f, 1.0f, grow);
      float r2 = dot(v, v);
      if (r2 < 1.0f) {
        half2 ab = dewTex1.sample(nr, duv).rg * 4.0h;
        half present = saturate(ab.x - ab.y * half(wiped));
        if (present > 0.0h) {
          d.cover = half(smoothstep(1.0f, 1.0f - P_dewEdge, sqrt(r2)) * grow) * present;
          d.focus = 1.0f - r2;
          d.lens = v * (d.focus * P_dewSteep * float(d.cover));
        }
      }
    }
  }
#endif
  return d;
}

// The glass at q (pane point pl), given its slope and the ripple's gradient g and laplacian lap: the light through it
// (bent by the slope and the dew's lens, split by dispersion), haze, the dew's sparkle, the window's catch glow (by
// `catchGlow × catchIn`), the sun's glint and the front reflection. T is the precision it adds up in: half inside the
// pane off Apple GPUs, float everywhere else. `Edge` (the bevel, at signed distance d): light bent past the pane's
// edge, and light at a point outside it, comes off the wall. `here` is the unbent light at q, which the bevel's rim and
// prism light with.
template <typename T, bool Edge>
static inline __attribute__((always_inline)) vec<T, 3> shadeGlass(float2 q, float2 pl, float2 g, float lap, float2 slope, T catchGlow, float catchIn,
                                   float d, constant FrameUniforms& U,
                                   texture2d<half> winWallLUT, texture2d<half> winGlassLUT,
#ifndef DEW_APPLE_TIER
                                   texture2d<half> dewTex0, texture2d<half> dewTex1,
#endif
                                   thread vec<T, 3>& here) {
  constexpr sampler lin(filter::linear, address::clamp_to_edge);
  T dew = 0.0f;
  float2 dnDew = 0.0f;
  T dewSparkle = 0.0f;
  float wiped = U.rippleA.x > 0.0f ? smoothstep(U.rippleA.y, U.rippleA.y - P_dewWipeSoft, length(pl)) : 0.0f;
  if (U.sunPos.z > P_dewStart && wiped < 1.0f) {
#ifdef DEW_APPLE_TIER
    GlassDew gd = glassDew(pl + g * P_dewShake, wiped, U);
#else
    GlassDew gd = glassDew(pl + g * P_dewShake, wiped, U, dewTex0, dewTex1);
#endif
    dew = T(gd.cover);
    dnDew = gd.lens;
    dewSparkle = T(gd.focus * gd.focus) * dew;
  }

  T clear = max(T(P_dewClear) * dew, T(P_dewWipeClear * wiped));
  float2 off = slope * P_refract - dnDew * P_dewLens;
  float3 amb = float3(P_winAmbientR, P_winAmbientG, P_winAmbientB);
  float2 qBase = q * U.spans.xy + 0.5f;
  float2 oUv = off * U.spans.xy;
  vec<T, 3> through;
  if (Edge && U.glintB.w > 0.0f) {
    float2 qR = q + off * (1.0f - P_dispersion);
    float2 qG = q + off;
    float2 qB = q + off * (1.0f + P_dispersion);
    bool inR = sdRoundRect((qR - U.paneGeom.xy) * U.paneState.y, U.paneGeom.zw, U.paneState.w) <= 0.0f;
    bool inG = sdRoundRect((qG - U.paneGeom.xy) * U.paneState.y, U.paneGeom.zw, U.paneState.w) <= 0.0f;
    bool inB = sdRoundRect((qB - U.paneGeom.xy) * U.paneState.y, U.paneGeom.zw, U.paneState.w) <= 0.0f;
    through.r = T(inR ? float(winGlassLUT.sample(lin, qBase + oUv * (1.0f - P_dispersion)).r)
                      : (float(winWallLUT.sample(lin, qBase + oUv * (1.0f - P_dispersion)).r) + amb.r));
    through.g = T(inG ? float(winGlassLUT.sample(lin, qBase + oUv).g)
                      : (float(winWallLUT.sample(lin, qBase + oUv).g) + amb.g));
    through.b = T(inB ? float(winGlassLUT.sample(lin, qBase + oUv * (1.0f + P_dispersion)).b)
                      : (float(winWallLUT.sample(lin, qBase + oUv * (1.0f + P_dispersion)).b) + amb.b));
  } else {
    through = vec<T, 3>(winGlassLUT.sample(lin, qBase + oUv * (1.0f - P_dispersion)).r,
                        winGlassLUT.sample(lin, qBase + oUv).g,
                        winGlassLUT.sample(lin, qBase + oUv * (1.0f + P_dispersion)).b);
  }
  here = (!Edge || d <= 0.0f || U.glintB.w <= 0.0f) ? vec<T, 3>(winGlassLUT.sample(lin, qBase).rgb)
                                                    : vec<T, 3>(float3(winWallLUT.sample(lin, qBase).rgb) + amb);
  through *= T(clamp(1.0f - P_caustic * lap, 0.25f, 3.0f));
  vec<T, 3> glass = through * vec<T, 3>(P_glassTintR, P_glassTintG, P_glassTintB) * mix(T(P_transmit), T(P_dewTransmit), clear)
                    + vec<T, 3>(P_glassBaseR, P_glassBaseG, P_glassBaseB);

  vec<T, 3> hereWeight = vec<T, 3>(P_hazeTintR, P_hazeTintG, P_hazeTintB) * (T(P_haze) * (T(1.0f) - clear))
                         + T(P_dewSparkle) * dewSparkle
                         + vec<T, 3>(P_winCatchColR, P_winCatchColG, P_winCatchColB)
                           * (T(P_winCatchGlow * U.spillDawn.w) * catchGlow * T(catchIn));
  glass += here * hereWeight;

  if (U.spillDawn.z > 0.0f) {
    float2 s = slope + dnDew * P_dewGlintTilt;
    float proj = dot(s, U.glintB.xy);
    if (proj < 0.0f) {
      float s2 = dot(s, s);
      if (s2 < (-2.0f * P_glintTilt * proj + P_glintTilt * P_glintTilt * proj * proj)) {
        float ndh = (1.0f - P_glintTilt * proj) * rsqrt(s2 + 1.0f) * U.glintA.z;
        float gl = pow(ndh, P_glintPower);
        float sunNear = exp(-length(U.sunPos.xy - q) / P_glintReach);
        glass += vec<T, 3>(U.sunCol.rgb) * T(P_glint * (gl - U.glintA.w) * (sunNear + P_glintFloor) * U.spillDawn.z);
      }
    }
  }

  float top = smoothstep(P_topBoxLow, P_topBoxHigh, q.y - slope.y * P_reflDistort);
  glass += vec<T, 3>(P_reflColorR, P_reflColorG, P_reflColorB) * T(P_topBox * top);
  return glass;
}

fragment float4 signInOutsideFrag(VOut in [[stage_in]],
                                  constant FrameUniforms& U [[buffer(2)]],
                                  texture2d<half> winWallLUT [[texture(0)]],
                                  texture2d<half> winGlassLUT [[texture(1)]]
#ifndef DEW_APPLE_TIER
                                  , texture2d<half> grainTex [[texture(5)]],
                                  texture2d<half> ditherTex [[texture(7)]]
#endif
                                  ) {
  if (U.screenAlpha.x <= 0.0f) return float4(0.0f);

#ifdef DEW_APPLE_TIER
  float2 q = float2(in.pos.x - 0.5f * U.glintB.z, 0.5f * U.sunPos.w - in.pos.y) / U.sunPos.w;
  float2 pl = (q - U.paneGeom.xy) / U.paneState.x;
#else
  float2 q = in.q;
  float2 pl = (q - U.paneGeom.xy) * U.paneState.y;
#endif
  float dScaled = max(sdRoundRect(pl, U.paneGeom.zw, U.paneState.w), 0.0f) * U.paneState.x;
#ifdef DEW_APPLE_TIER
  float3 outside = wallLight<true>(q, pl, 0.0f, dScaled, U, winWallLUT, winGlassLUT, in.pos.xy);
  float dither = sampleDither(in.pos.xy, U.sunCol.w);
#else
  float3 outside = wallLight<true>(q, pl, 0.0f, dScaled, U, winWallLUT, winGlassLUT, grainTex, in.pos.xy);
  float dither = sampleDither(ditherTex, in.pos.xy, U.sunCol.w);
#endif
  float3 c = pow(toneMapF(outside * P_exposure), float3(1.0f / 2.2f)) + dither;
  return float4(saturate(c) * U.screenAlpha.x, U.screenAlpha.w * U.screenAlpha.x);
}

fragment float4 signInInteriorFrag(VOut in [[stage_in]],
                                   constant FrameUniforms& U [[buffer(2)]],
                                   texture2d<half> winWallLUT [[texture(0)]],
                                   texture2d<half> winGlassLUT [[texture(1)]]
#ifndef DEW_APPLE_TIER
                                   , texture2d<half> waveTex [[texture(2)]],
                                   texture2d<half> dewTex0 [[texture(3)]],
                                   texture2d<half> dewTex1 [[texture(4)]],
                                   texture2d<half> rippleTex [[texture(6)]],
                                   texture2d<half> ditherTex [[texture(7)]]
#endif
                                   ) {
  if (U.screenAlpha.x <= 0.0f) return float4(0.0f);

#ifdef DEW_APPLE_TIER
  float dither = sampleDither(in.pos.xy, U.sunCol.w);
  if (U.paneState.z <= 0.0f) {
    return float4(saturate(float3(dither)) * U.screenAlpha.x, U.spillDawn.x * U.screenAlpha.x);
  }
  float2 q = float2(in.pos.x - 0.5f * U.glintB.z, 0.5f * U.sunPos.w - in.pos.y) / U.sunPos.w;
  float2 pl = (q - U.paneGeom.xy) / U.paneState.x;
  float2 g = 0.0f;
  float lap = 0.0f;
  rippleFieldLive(pl, U, g, lap);
  float2 slope = g + glassWavinessLive(pl);
  float catchGlow = exp(-length(pl - float2(-U.paneGeom.z, U.paneGeom.w)) / P_winCatchGlowReach);
  float3 here;
  float3 insideCol = shadeGlass<float, false>(q, pl, g, lap, slope, catchGlow, 1.0f, 0.0f, U,
                                       winWallLUT, winGlassLUT, here) * U.paneState.z;
#else
  constexpr sampler lin(filter::linear, address::clamp_to_edge);
  float dither = sampleDither(ditherTex, in.pos.xy, U.sunCol.w);
  if (U.paneState.z <= 0.0f) {
    return float4(saturate(float3(dither)) * U.screenAlpha.x, U.spillDawn.x * U.screenAlpha.x);
  }
  float2 q = in.q;
  float2 pl = (q - U.paneGeom.xy) * U.paneState.y;
  float2 puv = pl * U.spans.zw + 0.5f;
  float2 g = 0.0f;
  float lap = 0.0f;
  if (U.rippleA.x > 0.0f) {
    half3 rp = rippleTex.sample(lin, puv).rgb;
    g = float2(rp.xy);
    lap = float(rp.z);
  }
  half3 wSample = waveTex.sample(lin, puv).rgb;
  float2 slope = g + float2(wSample.rg);
  half3 here;
  float3 insideCol = float3(shadeGlass<half, false>(q, pl, g, lap, slope, wSample.b, 1.0f, 0.0f, U,
                                             winWallLUT, winGlassLUT, dewTex0, dewTex1, here)) * U.paneState.z;
#endif
  float3 c = pow(toneMapF(insideCol * P_exposure), float3(1.0f / 2.2f)) + dither;
  return float4(saturate(c) * U.screenAlpha.x, U.spillDawn.x * U.screenAlpha.x);
}

fragment float4 signInBevelFrag(VOut in [[stage_in]],
                                constant FrameUniforms& U [[buffer(2)]],
                                texture2d<half> winWallLUT [[texture(0)]],
                                texture2d<half> winGlassLUT [[texture(1)]]
#ifndef DEW_APPLE_TIER
                                , texture2d<half> waveTex [[texture(2)]],
                                texture2d<half> dewTex0 [[texture(3)]],
                                texture2d<half> dewTex1 [[texture(4)]],
                                texture2d<half> grainTex [[texture(5)]],
                                texture2d<half> rippleTex [[texture(6)]],
                                texture2d<half> ditherTex [[texture(7)]]
#endif
                                ) {
  if (U.screenAlpha.x <= 0.0f) return float4(0.0f);

#ifdef DEW_APPLE_TIER
  float2 q = float2(in.pos.x - 0.5f * U.glintB.z, 0.5f * U.sunPos.w - in.pos.y) / U.sunPos.w;
  float2 pl = (q - U.paneGeom.xy) / U.paneState.x;
#else
  constexpr sampler lin(filter::linear, address::clamp_to_edge);
  float2 q = in.q;
  float2 pl = (q - U.paneGeom.xy) * U.paneState.y;
#endif
  float d = sdRoundRect(pl, U.paneGeom.zw, U.paneState.w);
  float cover = saturate(0.5f - d * U.paneState.x * U.sunPos.w);
  bool hidden = cover >= 1.0f;

  float3 outside = 0.0f;
  if (!hidden) {
    float dScaled = max(d, 0.0f) * U.paneState.x;
#ifdef DEW_APPLE_TIER
    outside = wallLight<false>(q, pl, d, dScaled, U, winWallLUT, winGlassLUT, in.pos.xy);
#else
    outside = wallLight<false>(q, pl, d, dScaled, U, winWallLUT, winGlassLUT, grainTex, in.pos.xy);
#endif
  }

#ifdef DEW_APPLE_TIER
  float dither = sampleDither(in.pos.xy, U.sunCol.w);
#else
  float dither = sampleDither(ditherTex, in.pos.xy, U.sunCol.w);
#endif
  if (cover <= 0.0f || U.paneState.z <= 0.0f) {
    float3 acc = outside * (1.0f - cover);
    float3 c = pow(toneMapF(acc * P_exposure), float3(1.0f / 2.2f)) + dither;
    return float4(saturate(c) * U.screenAlpha.x, U.screenAlpha.w * U.screenAlpha.x);
  }

  float dIn = min(d, 0.0f);
  float2 g = 0.0f;
  float lap = 0.0f;
#ifdef DEW_APPLE_TIER
  if (U.rippleA.x > 0.0f) {
    rippleFieldLive(pl, U, g, lap);
    float edgeIn = smoothstep(0.0f, P_edgeFade, -dIn);
    g *= edgeIn;
    lap *= edgeIn;
  }
  float2 waveSlope = glassWavinessLive(pl);
  float catchGlow = exp(-length(pl - float2(-U.paneGeom.z, U.paneGeom.w)) / P_winCatchGlowReach);
#else
  float2 puv = pl * U.spans.zw + 0.5f;
  if (U.rippleA.x > 0.0f) {
    half3 rp = rippleTex.sample(lin, puv).rgb;
    float edgeIn = smoothstep(0.0f, P_edgeFade, -dIn);
    g = float2(rp.xy) * edgeIn;
    lap = float(rp.z) * edgeIn;
  }
  half3 wSample = waveTex.sample(lin, puv).rgb;
  float2 waveSlope = float2(wSample.rg);
  float catchGlow = float(wSample.b);
#endif

  float2 outward = (dIn > -0.045f) ? sdRoundRectGrad(pl, U.paneGeom.zw, U.paneState.w) : float2(0.0f);
  float bt = saturate(1.0f + dIn / P_bevelWidth);
  float2 slope = g - outward * (P_bevelSlope * bt * bt) + waveSlope;
  float inside = smoothstep(0.0f, 0.003f, -dIn);

  float3 here;
#ifdef DEW_APPLE_TIER
  float3 glass = shadeGlass<float, true>(q, pl, g, lap, slope, catchGlow, inside, d, U, winWallLUT, winGlassLUT, here);
#else
  float3 glass = shadeGlass<float, true>(q, pl, g, lap, slope, catchGlow, inside, d, U, winWallLUT, winGlassLUT,
                                   dewTex0, dewTex1, here);
#endif

  if (dIn > -0.045f) {
    float2 corner = float2(-U.paneGeom.z, U.paneGeom.w);
    float cornerDist = length(pl - corner);
    float facing = saturate(dot(outward, U.glintB.xy) * 0.5f + 0.5f);
    float near = exp(-cornerDist / P_winCatchReach);
    float lit = near * facing * mix(0.45f, 1.0f, U.spillDawn.w);
    if (dIn > -0.012f) {
      float rd = dIn / P_rimWidth;
      glass += float3(P_rimColorR, P_rimColorG, P_rimColorB)
               * (exp(-rd * rd) * (P_rim * P_winRimQuiet * (0.3f + here.r) + P_winCatch * lit * here.r));
    }
    lit *= U.spillDawn.w;
    if (lit > 1e-4f) {
      float x = -dIn / P_winPrismWidth;
      float xr = (x - 0.6f) / 0.45f, xg = (x - 1.2f) / 0.5f, xb = (x - 1.8f) / 0.55f;
      float3 band = float3(exp(-xr * xr), exp(-xg * xg), exp(-xb * xb));
      glass += band * (P_winPrism * lit * inside) * here;
    }
  }

  float3 insideCol = glass * U.paneState.z;
  float3 acc;
  float outAlpha;
  if (cover >= 1.0f) {
    acc = insideCol;
    outAlpha = U.spillDawn.x;
  } else {
    acc = mix(outside, insideCol, cover);
    float keep = mix(U.screenAlpha.z, U.screenAlpha.z * (1.0f - U.paneState.z), cover);
    outAlpha = 1.0f - pow(max(keep, 1e-6f), 1.0f / 2.2f);
  }

  float3 c = pow(toneMapF(acc * P_exposure), float3(1.0f / 2.2f)) + dither;
  return float4(saturate(c) * U.screenAlpha.x, outAlpha * U.screenAlpha.x);
}
"""#
}
