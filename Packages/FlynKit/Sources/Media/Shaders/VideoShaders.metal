#include <metal_stdlib>
using namespace metal;

struct VideoVertexOut {
    float4 position [[position]];
    float2 texCoord;
};

struct VideoUniforms {
    // 有效画面内容在视口中的归一化矩形（x, y, width, height，左上原点，[0, 1]）。
    float4 viewportRect;
    // 原始帧内已知有效区域 activeCrop（x, y, width, height）。
    float4 activeCrop;
    // 顺时针旋转步数：0=0°, 1=90°, 2=180°, 3=270°。
    int rotationSteps;
    // 0 = BT.709 video range, 1 = BT.709 full range, 2 = BT.601 video range, 3 = BT.601 full range
    int colorSpaceMode;
    float cornerRadiusNorm;
    float aspectRatio;
};

inline float2 rotateDisplayUVToSource(float2 uv, int steps) {
    switch (steps) {
        case 1:
            return float2(uv.y, 1.0 - uv.x);
        case 2:
            return float2(1.0 - uv.x, 1.0 - uv.y);
        case 3:
            return float2(1.0 - uv.y, uv.x);
        default:
            return uv;
    }
}

vertex VideoVertexOut flynVideoVertex(
    uint vertexID [[vertex_id]],
    constant VideoUniforms &u [[buffer(0)]]
) {
    // 三角形条带：左上、右上、左下、右下。
    const float2 localUV[4] = {
        float2(0.0, 0.0),
        float2(1.0, 0.0),
        float2(0.0, 1.0),
        float2(1.0, 1.0)
    };

    float2 uv = localUV[vertexID];
    float2 normPos = u.viewportRect.xy + uv * u.viewportRect.zw;

    // 转换到 Metal NDC（x: -1..1, y: +1..-1 上到下）。
    float2 ndc = float2(normPos.x * 2.0 - 1.0, 1.0 - normPos.y * 2.0);

    float2 rotatedUV = rotateDisplayUVToSource(uv, u.rotationSteps);
    float2 sourceUV = u.activeCrop.xy + rotatedUV * u.activeCrop.zw;

    VideoVertexOut out;
    out.position = float4(ndc, 0.0, 1.0);
    out.texCoord = sourceUV;
    return out;
}

fragment float4 flynBGRAFragment(
    VideoVertexOut in [[stage_in]],
    texture2d<float> bgraTexture [[texture(0)]]
) {
    constexpr sampler linearSampler(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    return bgraTexture.sample(linearSampler, in.texCoord);
}

fragment float4 flynNV12Fragment(
    VideoVertexOut in [[stage_in]],
    constant VideoUniforms &u [[buffer(0)]],
    texture2d<float> yTexture [[texture(0)]],
    texture2d<float> cbcrTexture [[texture(1)]]
) {
    constexpr sampler linearSampler(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float yRaw = yTexture.sample(linearSampler, in.texCoord).r;
    float2 cbcrRaw = cbcrTexture.sample(linearSampler, in.texCoord).rg;

    float y;
    float2 cbcr = cbcrRaw - float2(0.5, 0.5);

    bool isFullRange = (u.colorSpaceMode == 1 || u.colorSpaceMode == 3);
    bool isBT601 = (u.colorSpaceMode == 2 || u.colorSpaceMode == 3);

    if (isFullRange) {
        y = yRaw;
    } else {
        y = (yRaw - (16.0 / 255.0)) * (255.0 / 219.0);
        cbcr *= (255.0 / 224.0);
    }

    float3 rgb;
    if (isBT601) {
        rgb.r = y + 1.402 * cbcr.y;
        rgb.g = y - 0.344136 * cbcr.x - 0.714136 * cbcr.y;
        rgb.b = y + 1.772 * cbcr.x;
    } else {
        // BT.709
        rgb.r = y + 1.5748 * cbcr.y;
        rgb.g = y - 0.187324 * cbcr.x - 0.468124 * cbcr.y;
        rgb.b = y + 1.8556 * cbcr.x;
    }

    return float4(saturate(rgb), 1.0);
}
