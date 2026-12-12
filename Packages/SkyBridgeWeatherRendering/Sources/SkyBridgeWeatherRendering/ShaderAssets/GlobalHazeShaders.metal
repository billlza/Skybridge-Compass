#include <metal_stdlib>
using namespace metal;

struct VertexIn {
    float2 position [[attribute(0)]];
    float2 texCoord [[attribute(1)]];
};

struct VertexOut {
    float4 position [[position]];
    float2 texCoord;
};

struct GlobalHazeUniforms {
    float2 resolution;
    float2 mousePosition;
    int isMouseActive;
    float hazeIntensity;
    float disperseRadius;
    float disperseStrength;
    float time;
    //新增全局透明度（0=完全透明，1=完全不透明），由交互驱散系统控制
    float globalOpacity;
};

// 顶点着色器
vertex VertexOut globalHazeVertexShader(uint vertexID [[vertex_id]]) {
    VertexOut out;
    
    // 全屏四边形的顶点和纹理坐标
    float2 positions[4] = {
        float2(-1.0, -1.0),  // 左下
        float2( 1.0, -1.0),  // 右下
        float2(-1.0,  1.0),  // 左上
        float2( 1.0,  1.0)   // 右上
    };
    
    float2 texCoords[4] = {
        float2(0.0, 1.0),    // 左下
        float2(1.0, 1.0),    // 右下
        float2(0.0, 0.0),    // 左上
        float2(1.0, 0.0)     // 右上
    };
    
    out.position = float4(positions[vertexID], 0.0, 1.0);
    out.texCoord = texCoords[vertexID];
    
    return out;
}

// 噪声函数
float hash(float2 p) {
    return fract(sin(dot(p, float2(127.1, 311.7))) * 43758.5453);
}

float noise(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    
    float a = hash(i);
    float b = hash(i + float2(1.0, 0.0));
    float c = hash(i + float2(0.0, 1.0));
    float d = hash(i + float2(1.0, 1.0));
    
    float2 u = f * f * (3.0 - 2.0 * f);
    
    return mix(a, b, u.x) + (c - a) * u.y * (1.0 - u.x) + (d - b) * u.x * u.y;
}

// 分形噪声
float fbm(float2 p) {
    float value = 0.0;
    float amplitude = 0.5;
    float frequency = 1.0;
    
    for (int i = 0; i < 5; i++) {
        value += amplitude * noise(p * frequency);
        amplitude *= 0.5;
        frequency *= 2.0;
    }
    
    return value;
}

// 片段着色器
fragment float4 globalHazeFragmentShader(VertexOut in [[stage_in]],
                                        constant GlobalHazeUniforms& uniforms [[buffer(0)]]) {
    float2 uv = in.texCoord;
    float2 mousePos = uniforms.mousePosition;
    bool isMouseActive = uniforms.isMouseActive != 0;
    float time = uniforms.time;
    
    // 创建动态雾霾效果
    float2 p = uv * 8.0 + time * 0.1;
    float haze = fbm(p) * 0.7 + fbm(p * 2.0) * 0.3;
    
    // 添加缓慢的流动效果
    float2 flow = float2(sin(time * 0.2), cos(time * 0.15)) * 0.5;
    haze += fbm(uv * 6.0 + flow) * 0.4;
    
    // 基础雾霾强度
    float hazeAlpha = haze * uniforms.hazeIntensity;
    
    if (isMouseActive && uniforms.disperseRadius > 0.0) {
        // Match a circle in the view's coordinate space on wide and portrait surfaces.
        float2 offset = (uv - mousePos) * uniforms.resolution / max(uniforms.resolution.x, uniforms.resolution.y);
        float falloff = 1.0 - smoothstep(0.0, uniforms.disperseRadius, length(offset));
        hazeAlpha *= 1.0 - saturate(falloff * uniforms.disperseStrength);
    }

    // 中文注释：应用全局驱散透明度，整体降低雾霾不透明度，从而露出底层背景
    hazeAlpha *= uniforms.globalOpacity;

    // 确保透明度在合理范围内
    hazeAlpha = clamp(hazeAlpha, 0.0, 0.9);
    
    // 雾霾颜色 - 灰白色带一点蓝色调
    float3 hazeColor = float3(0.8, 0.85, 0.9);
    
    // 添加一些颜色变化
    hazeColor += float3(haze * 0.1, haze * 0.05, haze * 0.15);
    
    return float4(hazeColor, hazeAlpha);
}