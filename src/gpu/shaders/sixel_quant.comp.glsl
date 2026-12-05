#version 450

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

layout(set = 0, binding = 0, rgba8) readonly uniform image2D srcImage;

layout(std430, set = OUT_BUF_SET,
       binding = OUT_BUF_BINDING) writeonly buffer OutBuffer {
    uint data[];
}
out_buf;

layout(std140, set = PARAMS_SET, binding = PARAMS_BINDING) uniform Params {
    uint reg_x;
    uint reg_y;
    uint width;
    uint total_pixels; // width * height
}
params;

// Exact 4x4 Bayer ordered dither offsets matching `src/termgfx/sixel.zig`,
// packed as 4 signed int8 lanes per row to avoid Function-scoped stack arrays:
//   row 0: (-12,  0,  -9,  3) -> 0x03F700F4
//   row 1: (  6, -6,   9, -3) -> 0xFD09FA06
//   row 2: ( -7,  4, -10,  1) -> 0x01F604F9
//   row 3: ( 10, -1,   7, -4) -> 0xFC07FF0A
int bayerOffset(uint x, uint y) {
    uint row = ((y & 2u) != 0u)
                   ? (((y & 1u) != 0u) ? 0xFC07FF0Au : 0x01F604F9u)
                   : (((y & 1u) != 0u) ? 0xFD09FA06u : 0x03F700F4u);
    return bitfieldExtract(int(row), int((x & 3u) << 3u), 8);
}

// Exact branchless `(c * a + 127) / 255` for all 8-bit `c, a in [0, 255]`.
uint premul255(uint c, uint a) {
    uint t = c * a + 127u;
    return (t + 1u + (t >> 8u)) >> 8u;
}

uint quantizePixel(uint x, uint y) {
    ivec2 coord = ivec2(int(params.reg_x + x), int(params.reg_y + y));
    uint px = packUnorm4x8(imageLoad(srcImage, coord));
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

void main() {
    uint gid = gl_GlobalInvocationID.x;
    uint p0 = gid * 2u;
    if (p0 >= params.total_pixels) {
        return;
    }

    uint y0 = p0 / params.width;
    uint x0 = p0 - y0 * params.width;
    uint k0 = quantizePixel(x0, y0);

    uint k1 = 0u;
    if (p0 + 1u < params.total_pixels) {
        uint x1 = x0 + 1u;
        uint wrap = uint(x1 == params.width);
        x1 = (wrap != 0u) ? 0u : x1;
        uint y1 = y0 + wrap;
        k1 = quantizePixel(x1, y1);
    }

    out_buf.data[gid] = k0 | (k1 << 16u);
}
