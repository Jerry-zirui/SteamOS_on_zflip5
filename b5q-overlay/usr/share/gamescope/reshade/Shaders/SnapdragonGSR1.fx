// SPDX-License-Identifier: BSD-3-Clause
// Snapdragon GSR 1.0 (Single-Pass Edge-Directed Spatial Upscaler & Sharpener)
// Self-contained ReShade .fx shader for Gamescope on Qualcomm Adreno 740 (SM8550).
//
// Install path: /usr/share/gamescope/reshade/Shaders/SnapdragonGSR1.fx
//   (or ~/.local/share/gamescope/reshade/Shaders/SnapdragonGSR1.fx)

#include "ReShade.fxh"

uniform float EdgeThreshold <
    ui_type = "slider";
    ui_min = 0.0;
    ui_max = 16.0;
    ui_step = 0.25;
    ui_label = "Edge Threshold";
    ui_tooltip = "Minimum local contrast required before directional edge reconstruction activates (default: 4.0).";
> = 4.0;

uniform float EdgeSharpness <
    ui_type = "slider";
    ui_min = 0.5;
    ui_max = 4.0;
    ui_step = 0.1;
    ui_label = "Edge Sharpness";
    ui_tooltip = "Directional Lanczos2 sharpness factor (default: 2.0; 1.5-2.5 recommended on 6.7-inch 425 PPI).";
> = 2.0;

uniform bool ShowBadge <
    ui_label = "Show 'GSR ON' Badge";
    ui_tooltip = "Display a semi-transparent 'GSR ON' watermark in the top-left corner.";
> = true;

uniform float BadgeOpacity <
    ui_type = "slider";
    ui_min = 0.1;
    ui_max = 1.0;
    ui_step = 0.05;
    ui_label = "Badge Opacity";
> = 0.65;

// Fast rational approximation of Lanczos2 kernel (from Qualcomm SGSR1)
// Positive lobe on [0, 1), negative sharpening lobe on (1, 4), zero at 1 and 4.
float fastLanczos2(float x)
{
    float wA = x - 4.0;
    float wB = x * wA - wA;
    wA *= wA;
    return wB * wA;
}

// Fast green-dominant luma approximation (matches SGSR1 mobile path)
float luma(float3 c)
{
    return dot(c, float3(0.25, 0.50, 0.25));
}

float2 weightY(float dx, float dy, float c, float3 data)
{
    float std = data.x;
    float2 dir = data.yz;

    float x = ((dx * dir.x) + (dy * dir.y));
    float y = ((dx * (-dir.y)) + (dy * dir.x));
    x *= x;
    y *= y;

    float d = clamp(x * std + y, 0.0, 4.0);
    float w = fastLanczos2(d);
    return float2(w * c, w);
}

float2 edgeDirection(float4 left, float4 right)
{
    float2 dir;
    float RxLz = (right.x + (-left.z));
    float RwLy = (right.w + (-left.y));
    float2 delta;
    delta.x = (RxLz + RwLy);
    delta.y = (RxLz + (-RwLy));
    float lengthInv = rsqrt(delta.x * delta.x + delta.y * delta.y + 3.075740e-05);
    dir.x = (delta.x * lengthInv);
    dir.y = (delta.y * lengthInv);
    return dir;
}

// 5x7 bitmap font for "GSR ON" (idx: 0='G', 1='S', 2='R', 3=' ', 4='O', 5='N')
int gsrGlyphRow(int ch, int r)
{
    if (ch == 0) { // 'G'
        if (r == 0 || r == 6) return 14;
        if (r == 2) return 16;
        if (r == 3) return 23;
        return 17;
    }
    if (ch == 1) { // 'S'
        if (r == 0) return 15;
        if (r == 1 || r == 2) return 16;
        if (r == 3) return 14;
        if (r == 4 || r == 5) return 1;
        return 30;
    }
    if (ch == 2) { // 'R'
        if (r == 0 || r == 3) return 30;
        if (r == 1 || r == 2 || r == 6) return 17;
        if (r == 4) return 20;
        return 18;
    }
    if (ch == 4) { // 'O'
        if (r == 0 || r == 6) return 14;
        return 17;
    }
    if (ch == 5) { // 'N'
        if (r == 1) return 25;
        if (r == 2) return 21;
        if (r == 3) return 19;
        return 17;
    }
    return 0; // ' '
}

// Draw a compact semi-transparent "GSR ON" badge at top-left (early-out for >99% of pixels)
float3 drawGsrBadge(float3 rgb, float2 pos)
{
    int2 boxMin = int2(16, 16);
    int2 boxMax = int2(104, 42);
    int2 p = int2(pos);

    if (p.x < boxMin.x || p.x >= boxMax.x || p.y < boxMin.y || p.y >= boxMax.y)
        return rgb;

    // Subtle dark semi-transparent pill background
    float3 bg = lerp(rgb, float3(0.05, 0.08, 0.06), BadgeOpacity * 0.65);

    int dx = p.x - (boxMin.x + 8);
    int dy = p.y - (boxMin.y + 6);
    if (dx >= 0 && dx < 72 && dy >= 0 && dy < 14)
    {
        int lx = dx / 2;
        int ly = dy / 2;
        int ch = lx / 6;
        int col = lx - ch * 6;
        if (col < 5)
        {
            int bits = gsrGlyphRow(ch, ly);
            int bit = (bits >> (4 - col)) & 1;
            if (bit != 0)
            {
                // Crisp mint-green semi-transparent text
                return lerp(bg, float3(0.35, 1.0, 0.55), BadgeOpacity);
            }
        }
    }
    return bg;
}

float4 PS_SnapdragonGSR1(float4 vpos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
{
    float2 rcp = float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
    float2 imgCoord = uv * float2(BUFFER_WIDTH, BUFFER_HEIGHT) - 0.5;
    float2 base = floor(imgCoord);
    float2 pl = imgCoord - base;
    float2 p0 = (base + 0.5) * rcp;

    // 1-Pass center RGB sample (chroma carrier)
    float4 center = tex2D(ReShade::BackBuffer, uv);
    float3 outRGB = center.rgb;

    // Sample 12-tap SGSR1 neighborhood luma (4 center + 8 outer cross taps)
    float l_00  = luma(tex2D(ReShade::BackBuffer, p0).rgb);
    float l_10  = luma(tex2D(ReShade::BackBuffer, p0 + float2( rcp.x,  0.0  )).rgb);
    float l_01  = luma(tex2D(ReShade::BackBuffer, p0 + float2( 0.0,    rcp.y)).rgb);
    float l_11  = luma(tex2D(ReShade::BackBuffer, p0 + float2( rcp.x,  rcp.y)).rgb);

    float l_m10 = luma(tex2D(ReShade::BackBuffer, p0 + float2(-rcp.x,  0.0  )).rgb);
    float l_m11 = luma(tex2D(ReShade::BackBuffer, p0 + float2(-rcp.x,  rcp.y)).rgb);
    float l_0m1 = luma(tex2D(ReShade::BackBuffer, p0 + float2( 0.0,   -rcp.y)).rgb);
    float l_1m1 = luma(tex2D(ReShade::BackBuffer, p0 + float2( rcp.x, -rcp.y)).rgb);

    float l_20  = luma(tex2D(ReShade::BackBuffer, p0 + float2( 2.0 * rcp.x,  0.0  )).rgb);
    float l_21  = luma(tex2D(ReShade::BackBuffer, p0 + float2( 2.0 * rcp.x,  rcp.y)).rgb);
    float l_02  = luma(tex2D(ReShade::BackBuffer, p0 + float2( 0.0,    2.0 * rcp.y)).rgb);
    float l_12  = luma(tex2D(ReShade::BackBuffer, p0 + float2( rcp.x,  2.0 * rcp.y)).rgb);

    // Pack into SGSR1 left/right quads around the 2x2 center
    float4 left  = float4(l_m11, l_01, l_00, l_m10);
    float4 right = float4(l_11,  l_21, l_20, l_10);

    float edgeVote = abs(left.z - left.y) + abs(right.x - left.z) + abs(right.w - left.z);
    if (edgeVote > (EdgeThreshold / 255.0))
    {
        // Anti-ringing clamp bounds from 2x2 center neighborhood
        float minL = min(min(l_00, l_10), min(l_01, l_11));
        float maxL = max(max(l_00, l_10), max(l_01, l_11));

        // Directional edge vector + anisotropy strength
        float2 dir = edgeDirection(left, right);
        float std = lerp(1.0, EdgeSharpness, saturate(edgeVote * 4.0));
        float3 data = float3(std, dir);

        // Accumulate 12-tap directional Lanczos2 weights
        float2 aWY = float2(0.0, 0.0);
        aWY += weightY(pl.x,       pl.y,       l_00,  data);
        aWY += weightY(pl.x - 1.0, pl.y,       l_10,  data);
        aWY += weightY(pl.x,       pl.y - 1.0, l_01,  data);
        aWY += weightY(pl.x - 1.0, pl.y - 1.0, l_11,  data);

        aWY += weightY(pl.x + 1.0, pl.y,       l_m10, data);
        aWY += weightY(pl.x + 1.0, pl.y - 1.0, l_m11, data);
        aWY += weightY(pl.x,       pl.y + 1.0, l_0m1, data);
        aWY += weightY(pl.x - 1.0, pl.y + 1.0, l_1m1, data);

        aWY += weightY(pl.x - 2.0, pl.y,       l_20,  data);
        aWY += weightY(pl.x - 2.0, pl.y - 1.0, l_21,  data);
        aWY += weightY(pl.x,       pl.y - 2.0, l_02,  data);
        aWY += weightY(pl.x - 1.0, pl.y - 2.0, l_12,  data);

        float finalY = clamp(aWY.x / max(aWY.y, 1e-5), minL, maxL);
        float deltaY = finalY - luma(center.rgb);

        // Preserve chroma, apply reconstructed luma delta
        outRGB = saturate(center.rgb + deltaY);
    }

    if (ShowBadge)
        outRGB = drawGsrBadge(outRGB, vpos.xy);

    return float4(outRGB, center.a);
}

technique SnapdragonGSR1
{
    pass
    {
        VertexShader = PostProcessVS;
        PixelShader = PS_SnapdragonGSR1;
    }
}
