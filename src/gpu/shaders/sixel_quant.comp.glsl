#version 450
#extension GL_EXT_samplerless_texture_functions : require

layout(local_size_x = 256, local_size_y = 1, local_size_z = 1) in;

// SDL3 GPU SPIR-V compute ABI:
//   set 0 = readonly storage textures, set 1 = readwrite storage buffers,
//   set 2 = uniform buffers.
// SDL3 GPU Metal compute ABI:
//   [[texture(0)]] = readonly storage texture, [[buffer(0)]] = uniforms,
//   [[buffer(1)]] = readwrite storage buffer.
#ifdef TARGET_MSL
#define OUT_BUF_SET 0
#define OUT_BUF_BINDING 1
#define PARAMS_SET 0
#define PARAMS_BINDING 0
#else
#define OUT_BUF_SET 1
#define OUT_BUF_BINDING 0
#define PARAMS_SET 2
#define PARAMS_BINDING 0
#endif

// SDL3 GPU binds readonly compute storage textures as SAMPLED_IMAGE (SRV).
layout(set = 0, binding = 0) uniform texture2D srcImage;

layout(std430, set = OUT_BUF_SET, binding = OUT_BUF_BINDING) buffer OutBuffer {
    uint data[];
}
out_buf;

layout(std140, set = PARAMS_SET, binding = PARAMS_BINDING) uniform Params {
    uint reg_x;
    uint reg_y;
    uint width;
    uint total_pixels; // width * height
    uint hist_offset;  // uint offset of trailing 32768-bin RGB555 histogram
    uint subsample;    // 1 = balanced 1/4 Bayer phase subsample, 0 = all
    uint _pad0;
    uint _pad1;
}
params;

// Exact 4x4 Bayer ordered dither offsets matching `src/termgfx/sixel.zig`,
// packed as 4 signed int8 lanes per row to avoid Function-scoped stack arrays:
//   row 0: (-12,  0,  -9,  3) -> 0x03F700F4
//   row 1: (  6, -6,   9, -3) -> 0xFD09FA06
//   row 2: ( -7,  4, -10,  1) -> 0x01F604F9
//   row 3: ( 10, -1,   7, -4) -> 0xFC07FF0A
int bayerOffset(uint x, uint y) {
    bool y1 = (y & 1u) != 0u;
    uint r01 = y1 ? 0xFD09FA06u : 0x03F700F4u;
    uint r23 = y1 ? 0xFC07FF0Au : 0x01F604F9u;
    uint row = ((y & 2u) != 0u) ? r23 : r01;
    return bitfieldExtract(int(row), int((x & 3u) << 3u), 8);
}

// Exact branchless `(c * a + 127) / 255` for all 8-bit `c, a in [0, 255]`.
uint premul255(uint c, uint a) {
    uint t = c * a + 127u;
    return (t + 1u + (t >> 8u)) >> 8u;
}

uint quantizePixel(uint x, uint y) {
    ivec2 coord = ivec2(int(params.reg_x + x), int(params.reg_y + y));
    uint px = packUnorm4x8(texelFetch(srcImage, coord, 0));
    uint a = px >> 24u;
    uint r = premul255(px & 0xFFu, a);
    uint g = premul255((px >> 8u) & 0xFFu, a);
    uint b = premul255((px >> 16u) & 0xFFu, a);

    int d = bayerOffset(x, y);
    uint rc = uint(clamp(int(r) + d, 0, 255));
    uint gc = uint(clamp(int(g) + d, 0, 255));
    uint bc = uint(clamp(int(b) + d, 0, 255));
    return ((rc >> 3u) << 10u) | ((gc >> 3u) << 5u) | (bc >> 3u);
}

// Matches `src/termgfx/sixel.zig` balanced 1/4 Bayer-phase subsampling
// (`y += 1, x = (y >> 1) & 1, x += 4`) so histogramming visits (-12,+6,+4,-1).
bool shouldSampleHist(uint x, uint y) {
    uint mask = (params.subsample != 0u) ? 3u : 0u;
    return (((x & 3u) ^ ((y >> 1u) & 1u)) & mask) == 0u;
}

void main() {
    uint gid = gl_GlobalInvocationID.x;
    uint p0 = gid * 2u;
    if (p0 >= params.total_pixels) {
        return;
    }

    uint y0 = p0 / params.width;
    uint x0 = p0 - y0 * params.width;
    uint hist_off = params.hist_offset;
    uint k0 = quantizePixel(x0, y0);
    if (shouldSampleHist(x0, y0)) {
        atomicAdd(out_buf.data[hist_off + k0], 1u);
    }

    uint k1 = 0u;
    if (p0 + 1u < params.total_pixels) {
        uint x1 = x0 + 1u;
        uint wrap = uint(x1 == params.width);
        x1 = (wrap != 0u) ? 0u : x1;
        uint y1 = y0 + wrap;
        k1 = quantizePixel(x1, y1);
        if (shouldSampleHist(x1, y1)) {
            atomicAdd(out_buf.data[hist_off + k1], 1u);
        }
    }

    out_buf.data[gid] = bitfieldInsert(k0, k1, 16, 16);
}
