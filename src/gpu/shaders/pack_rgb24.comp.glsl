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
    uint flag_word;    // trailing has_alpha uint index
    uint _pad0;
    uint _pad1;
    uint _pad2;
}
params;

shared uint wg_has_alpha;

uint loadPx(uint x, uint y) {
    ivec2 coord = ivec2(int(params.reg_x + x), int(params.reg_y + y));
    return packUnorm4x8(texelFetch(srcImage, coord, 0));
}

// Packs 4 RGBA32 pixels (12 RGB bytes = 3 aligned uint32 words) per thread,
// checking opacity across all 4 pixels in one bitwise AND (`< 0xFF000000u`).
void main() {
    if (gl_LocalInvocationIndex == 0u) {
        wg_has_alpha = 0u;
    }
    barrier();

    uint gid = gl_GlobalInvocationID.x;
    uint base_px = gid * 4u;
    bool local_alpha = false;

    if (base_px < params.total_pixels) {
        uint y = base_px / params.width;
        uint x = base_px - y * params.width;
        uint out_base = gid * 3u;

        // Straight-line fast path (>99% of threads, 100% when 4 | width):
        // 4 back-to-back texelFetch loads and 3 unguarded coalesced stores.
        if (base_px + 3u < params.total_pixels && x + 3u < params.width) {
            int rx = int(params.reg_x + x);
            int ry = int(params.reg_y + y);
            uint p0 = packUnorm4x8(texelFetch(srcImage, ivec2(rx, ry), 0));
            uint p1 = packUnorm4x8(texelFetch(srcImage, ivec2(rx + 1, ry), 0));
            uint p2 = packUnorm4x8(texelFetch(srcImage, ivec2(rx + 2, ry), 0));
            uint p3 = packUnorm4x8(texelFetch(srcImage, ivec2(rx + 3, ry), 0));

            local_alpha = (p0 & p1 & p2 & p3) < 0xFF000000u;

            out_buf.data[out_base] = bitfieldInsert(p0, p1, 24, 8);
            out_buf.data[out_base + 1u] = bitfieldInsert(p1 >> 8u, p2, 16, 16);
            out_buf.data[out_base + 2u] = bitfieldInsert(p2 >> 16u, p3, 8, 24);
        } else {
            uint p0 = loadPx(x, y);
            uint p1 = 0xFF000000u;
            uint p2 = 0xFF000000u;
            uint p3 = 0xFF000000u;

            uint rem = params.total_pixels - base_px;
            if (rem > 1u) {
                x += 1u;
                bool wrap = (x == params.width);
                x = wrap ? 0u : x;
                y += uint(wrap);
                p1 = loadPx(x, y);
            }
            if (rem > 2u) {
                x += 1u;
                bool wrap = (x == params.width);
                x = wrap ? 0u : x;
                y += uint(wrap);
                p2 = loadPx(x, y);
            }
            if (rem > 3u) {
                x += 1u;
                bool wrap = (x == params.width);
                x = wrap ? 0u : x;
                y += uint(wrap);
                p3 = loadPx(x, y);
            }

            local_alpha = (p0 & p1 & p2 & p3) < 0xFF000000u;

            out_buf.data[out_base] = bitfieldInsert(p0, p1, 24, 8);
            if (rem > 1u) {
                out_buf.data[out_base + 1u] =
                    bitfieldInsert(p1 >> 8u, p2, 16, 16);
            }
            if (rem > 2u) {
                out_buf.data[out_base + 2u] =
                    bitfieldInsert(p2 >> 16u, p3, 8, 24);
            }
        }
    }

    if (local_alpha) {
        atomicOr(wg_has_alpha, 1u);
    }
    barrier();
    if (gl_LocalInvocationIndex == 0u && wg_has_alpha != 0u) {
        atomicOr(out_buf.data[params.flag_word], 1u);
    }
}
