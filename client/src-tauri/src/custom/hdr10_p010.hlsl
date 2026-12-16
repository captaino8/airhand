// Windows DXGI FP16 linear scRGB (1.0 = 80 nits, BT.709 primaries) ->
// ITU-R BT.2020 + SMPTE ST 2084 PQ (10-bit HDR10) pixel shader for Media Foundation HEVC Main10.

Texture2D<float4> SrcTex : register(t0);

struct VSOut {
    float4 pos : SV_Position;
    float2 uv  : TEXCOORD0;
};

VSOut vertex(uint id : SV_VertexID) {
    VSOut o;
    float2 p = float2((id << 1) & 2, id & 2);
    o.pos = float4(p * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
    o.uv = p;
    return o;
}

// ITU-R BT.709 linear RGB -> ITU-R BT.2020 linear RGB matrix
static const float3x3 BT709_TO_BT2020 = float3x3(
    0.6274040, 0.3292820, 0.0433136,
    0.0690970, 0.9195400, 0.0113612,
    0.0163916, 0.0880132, 0.8955950
);

// SMPTE ST 2084 (PQ) inverse EOTF: linear nits normalized to [0, 1] (where 1.0 = 10,000 nits)
float3 linear_to_pq(float3 nits_norm) {
    const float m1 = 2610.0 / 16384.0;
    const float m2 = (2523.0 / 4096.0) * 128.0;
    const float c1 = 3424.0 / 4096.0;
    const float c2 = (2413.0 / 4096.0) * 32.0;
    const float c3 = (2392.0 / 4096.0) * 32.0;
    float3 y = saturate(nits_norm);
    float3 ym1 = pow(y, m1);
    return pow((c1 + c2 * ym1) / (1.0 + c3 * ym1), m2);
}

float4 pixel(VSOut input) : SV_Target {
    uint w, h;
    SrcTex.GetDimensions(w, h);
    int2 coord = int2(input.pos.xy);
    coord = clamp(coord, int2(0, 0), int2(w - 1, h - 1));
    float3 scrgb = max(SrcTex.Load(int3(coord, 0)).rgb, 0.0);
    // scRGB 1.0 = 80 nits; PQ 1.0 = 10,000 nits -> scale by 80 / 10000 = 0.008.
    float3 bt2020 = mul(BT709_TO_BT2020, scrgb);
    float3 pq = linear_to_pq(bt2020 * 0.008);
    return float4(pq, 1.0);
}
