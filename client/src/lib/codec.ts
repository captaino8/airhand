// WebCodecs 解码配置：根据码流生成 codec 字符串，并探测本机支持的硬件解码格式。
import type { Codec } from "./api";
import { rivBackend } from "./riv-module.ts";

/** 在 Annex-B 码流中找到第一个指定类型的 NAL，返回 NAL 头之后的字节 */
function findNal(data: Uint8Array, want: (header: number) => boolean): Uint8Array | null {
  for (let i = 0; i + 3 < data.length; i++) {
    if (data[i] === 0 && data[i + 1] === 0 && data[i + 2] === 1) {
      const h = data[i + 3];
      if (want(h)) return data.subarray(i + 3);
      i += 2;
    }
  }
  return null;
}

const hex2 = (v: number) => v.toString(16).padStart(2, "0");

let probedH265Codec = "hvc1.1.6.L183.B0";
let probedH265Main10Codec = "hvc1.2.4.L183.B0";
let probedH265Main444Codec = "hvc1.4.10.L183.90";

/** 从关键帧推导 codec 字符串（H.264/H.265 读取 SPS 的 profile，支持 Main / Main10 HDR / Main 4:4:4） */
export function codecString(codec: Codec, keyframe: Uint8Array): string {
  switch (codec) {
    case "h264": {
      const sps = findNal(keyframe, (h) => (h & 0x1f) === 7);
      if (sps && sps.length >= 4) return `avc1.${hex2(sps[1])}${hex2(sps[2])}${hex2(sps[3])}`;
      return "avc1.640033"; // High@5.1
    }
    case "h265": {
      // HEVC SPS NAL unit type = 33; byte 3 low 5 bits = general_profile_idc (1=Main, 2=Main10, 4=RExt/4:4:4)
      const sps = findNal(keyframe, (h) => ((h >> 1) & 0x3f) === 33);
      if (sps && sps.length >= 4) {
        const profileIdc = sps[3] & 0x1f;
        if (profileIdc === 4) return probedH265Main444Codec;
        if (profileIdc === 2) return probedH265Main10Codec;
      }
      return probedH265Codec;
    }
    case "av1":
      return "av01.0.13M.08"; // Main@5.1, 8bit
    case "av1High":
      return "av01.1.13M.08.0.000.01.01.01.0";
    case "riv":
      throw new Error("unwrap RIV before configuring WebCodecs");
  }
}

const PROBE_CANDIDATES: Record<Exclude<Codec, "riv">, readonly string[]> = {
  h264: ["avc1.640033", "avc1.64002a"],
  // 优先探测 HEVC Main@6.1 / 6.0（支持 6K/8K 原生点对点），再降级至 5.1 / 5.0 / 4.1
  h265: ["hvc1.1.6.L183.B0", "hvc1.1.6.L180.B0", "hvc1.1.6.L153.B0", "hvc1.1.6.L150.B0", "hvc1.1.6.L123.B0"],
  av1: ["av01.0.13M.08", "av01.0.08M.08"],
  av1High: ["av01.1.13M.08.0.000.01.01.01.0"],
};

const H265_MAIN10_CANDIDATES = ["hvc1.2.4.L183.B0", "hvc1.2.4.L180.B0", "hvc1.2.4.L153.B0", "hvc1.2.4.L150.B0"] as const;
const H265_MAIN444_CANDIDATES = [
  "hvc1.4.10.L183.90",
  "hev1.4.10.L183.90",
  "hvc1.4.10.L180.90",
  "hvc1.4.10.L153.90",
  "hev1.4.10.L153.90",
] as const;

// ───────────────────── Annex-B → AVC（长度前缀）─────────────────────
//
// WebCodecs 规定：H.264 不带 description 时按 Annex-B（起始码）解析。Chromium/WebView2 都支持，
// 但 WebKitGTK（GStreamer 后端）不支持，只认"AVC 格式 + avcC 描述"。
// 遇到这种 WebView 时，在控制端把码流转换成 AVC 格式再解码（只是重新打包，开销很小）。

/** 拆分 Annex-B 码流里的 NAL 单元（不含起始码） */
export function splitAnnexB(data: Uint8Array): Uint8Array[] {
  const nals: Uint8Array[] = [];
  let start = -1;
  let i = 0;
  while (i + 2 < data.length) {
    if (data[i] === 0 && data[i + 1] === 0 && data[i + 2] === 1) {
      if (start >= 0) {
        // 4 字节起始码前面多出来的 0 属于起始码，不属于上一个 NAL
        let end = i;
        while (end > start && data[end - 1] === 0) end--;
        if (end > start) nals.push(data.subarray(start, end));
      }
      i += 3;
      start = i;
    } else {
      i++;
    }
  }
  if (start >= 0 && start < data.length) nals.push(data.subarray(start));
  return nals;
}

/** 由 SPS/PPS 生成 avcC（AVCDecoderConfigurationRecord），NAL 长度字段 4 字节 */
export function avcC(sps: Uint8Array, pps: Uint8Array): Uint8Array {
  const out = new Uint8Array(11 + sps.length + pps.length);
  out.set([1, sps[1], sps[2], sps[3], 0xff, 0xe1, sps.length >> 8, sps.length & 0xff]);
  out.set(sps, 8);
  let o = 8 + sps.length;
  out.set([1, pps.length >> 8, pps.length & 0xff], o);
  out.set(pps, o + 3);
  return out;
}

/** Annex-B H.264 访问单元 → AVC 格式：参数集单独拿出来（用于 avcC），其余 NAL 改为 4 字节长度前缀 */
export function annexBToAvc(data: Uint8Array): { sps?: Uint8Array; pps?: Uint8Array; data: Uint8Array } {
  let sps: Uint8Array | undefined;
  let pps: Uint8Array | undefined;
  const keep: Uint8Array[] = [];
  for (const nal of splitAnnexB(data)) {
    const type = nal[0] & 0x1f;
    if (type === 7) sps ??= nal;
    else if (type === 8) pps ??= nal;
    // 访问单元分隔符在 AVC 格式里没有意义
    else if (type !== 9) keep.push(nal);
  }
  const out = new Uint8Array(keep.reduce((n, k) => n + 4 + k.length, 0));
  let o = 0;
  for (const k of keep) {
    out.set([k.length >>> 24, (k.length >> 16) & 0xff, (k.length >> 8) & 0xff, k.length & 0xff], o);
    out.set(k, o + 4);
    o += 4 + k.length;
  }
  return { sps, pps, data: out };
}

// Linux 上的 WebKitGTK：Annex-B 的 H.264 不能直接解码，一开始就用 AVC 格式。
// 其它 WebView 默认用 Annex-B；如果实际解码失败，会自动改用 AVC 格式（见 markH264NeedsAvc）。
const ua = typeof navigator === "undefined" ? "" : navigator.userAgent;
const isWebKitGtk = /Linux/.test(ua) && /AppleWebKit/.test(ua) && !/Chrome|Chromium|Edg\//.test(ua);
let needsAvc = isWebKitGtk;

/** H.264 是否需要转换为 AVC 格式再解码 */
export function h264NeedsAvc(): boolean {
  return needsAvc;
}

/** Annex-B 格式的 H.264 解码失败：之后都改用 AVC 格式 */
export function markH264NeedsAvc() {
  if (!needsAvc) console.info("Annex-B H.264 isn't supported here, decoding as AVC");
  needsAvc = true;
}

/** 常规格式按压缩率排序。都不可用时，RIV 仍然可以只传无损桌面。 */
export const CODEC_PRIORITY: readonly Codec[] = ["av1", "h265", "h264"];
export const CODEC_CHOICES: readonly Codec[] = [...CODEC_PRIORITY, "av1High", "riv"];

/**
 * 这种格式能不能用：本机能解码，并且被控端能编码。
 * 还没收到被控端的能力列表时，常规格式只看本机；手动格式必须对方明确支持。
 */
export function codecUsable(c: Codec, decoders: Codec[], hostCodecs?: Codec[]): boolean {
  if (!decoders.includes(c)) return false;
  return hostCodecs ? hostCodecs.includes(c) : CODEC_PRIORITY.includes(c);
}

/** 按 {@link CODEC_PRIORITY} 选出能用的格式里压缩率最高的一个 */
export function bestCodec(decoders: Codec[], hostCodecs?: Codec[]): Codec | null {
  return CODEC_PRIORITY.find((c) => codecUsable(c, decoders, hostCodecs))
    ?? (decoders.includes("riv") && (!hostCodecs || hostCodecs.includes("riv")) ? "riv" : null);
}

/** 选择偏好时看两条路径的并集，实际送帧时只看当前播放器。某一条路径失败不影响另一条。 */
export function decoderSupport(web: Codec[], native: unknown) {
  const webDecoders = CODEC_CHOICES.filter((c) => web.includes(c));
  // 目前 Metal 播放器固定输出 NV12，只支持常规格式。
  const nativeDecoders = CODEC_PRIORITY.filter((c) => Array.isArray(native) && native.includes(c));
  const decoders = CODEC_CHOICES.filter((c) => webDecoders.includes(c) || nativeDecoders.includes(c));
  return { webDecoders, nativeDecoders, decoders };
}

let probeCache: Promise<Codec[]> | null = null;

/** 只探测 Worker 的 WebCodecs 路径，VideoToolbox 能力由桌面版在建窗时注入。 */
export function supportedWebDecoders(): Promise<Codec[]> {
  probeCache ??= (async () => {
    const out: Codec[] = [];
    for (const c of ["h264", "h265", "av1", "av1High"] as Exclude<Codec, "riv">[]) {
      for (const candidate of PROBE_CANDIDATES[c]) {
        try {
          const r = await VideoDecoder.isConfigSupported({
            codec: candidate,
            codedWidth: 1920,
            codedHeight: 1080,
            hardwareAcceleration: c === "av1High" ? "prefer-software" : c === "h264" ? "no-preference" : "prefer-hardware",
            optimizeForLatency: true,
          });
          if (r.supported) {
            if (c === "h265") probedH265Codec = candidate;
            out.push(c);
            break;
          }
        } catch {
          /* 不支持当前 candidate，继续尝试下一级 */
        }
      }
    }
    if (out.includes("h265")) {
      for (const candidate of H265_MAIN10_CANDIDATES) {
        try {
          const r = await VideoDecoder.isConfigSupported({
            codec: candidate,
            codedWidth: 1920,
            codedHeight: 1080,
            hardwareAcceleration: "prefer-hardware",
            optimizeForLatency: true,
          });
          if (r.supported) {
            probedH265Main10Codec = candidate;
            break;
          }
        } catch {
          /* continue */
        }
      }
      for (const candidate of H265_MAIN444_CANDIDATES) {
        try {
          const r = await VideoDecoder.isConfigSupported({
            codec: candidate,
            codedWidth: 1920,
            codedHeight: 1080,
            hardwareAcceleration: "prefer-hardware",
            optimizeForLatency: true,
          });
          if (r.supported) {
            probedH265Main444Codec = candidate;
            break;
          }
        } catch {
          /* continue */
        }
      }
    }
    if (await rivBackend) out.push("riv");
    return out;
  })();
  return probeCache;
}
