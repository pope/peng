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
    uint height;
    uint bpp;         // 3 = RGB24, 4 = RGBA32
    uint filter_type; // 1 = Sub, 4 = Paeth
    uint row_stride;  // 1 + width * bpp
    uint total_bytes; // row_stride * height
    uint flag_word;   // trailing has_alpha uint index (0xFFFFFFFF = off)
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

// Branchless RFC 2083 Paeth predictor (lowers to OpSelect / hardware CSEL).
uint paethPred(uint a, uint b, uint c) {
    int da = int(b) - int(c);
    int db = int(a) - int(c);
    int pa = abs(da);
    int pb = abs(db);
    int pc = abs(da + db);
    uint bc = (pb <= pc) ? b : c;
    return (pa <= pb && pa <= pc) ? a : bc;
}

void main() {
    if (params.flag_word != 0xFFFFFFFFu) {
        if (gl_LocalInvocationIndex == 0u) {
            wg_has_alpha = 0u;
        }
        barrier();
    }

    uint gid = gl_GlobalInvocationID.x;
    uint base_byte = gid * 4u;
    uint local_alpha = 0u;

    if (base_byte < params.total_bytes) {
        uint word = 0u;
        uint y = base_byte / params.row_stride;
        uint col = base_byte - y * params.row_stride;
        uint x = 0u;
        uint ch = 0u;
        if (col > 0u) {
            uint pix_byte = col - 1u;
            if (params.bpp == 4u) {
                x = pix_byte >> 2u;
                ch = pix_byte & 3u;
            } else {
                uint msb;
                uint lsb;
                umulExtended(pix_byte, 0xAAAAAAABu, msb, lsb);
                x = msb >> 1u;
                ch = pix_byte - x * 3u;
            }
        }

        uint cached_x = 0xFFFFFFFFu;
        uint cached_y = 0xFFFFFFFFu;
        uint cur_px = 0u;
        uint left_px = 0u;
        uint up_px = 0u;
        uint ul_px = 0u;

        for (uint k = 0u; k < 4u; k++) {
            if (base_byte + k >= params.total_bytes) {
                break;
            }
            uint out_byte = 0u;
            if (col == 0u) {
                out_byte = params.filter_type;
            } else {
                if (x != cached_x || y != cached_y) {
                    if (y == cached_y && x == cached_x + 1u) {
                        left_px = cur_px;
                        ul_px = up_px;
                    } else {
                        left_px = (x > 0u) ? loadPx(x - 1u, y) : 0u;
                        if (params.filter_type == 4u) {
                            ul_px = (x > 0u && y > 0u) ? loadPx(x - 1u, y - 1u)
                                                       : 0u;
                        }
                    }
                    cached_x = x;
                    cached_y = y;
                    cur_px = loadPx(x, y);
                    if (cur_px < 0xFF000000u) {
                        local_alpha = 1u;
                    }
                    if (params.filter_type == 4u) {
                        up_px = (y > 0u) ? loadPx(x, y - 1u) : 0u;
                    }
                }
                uint shift = ch * 8u;
                uint cur_c = (cur_px >> shift) & 0xFFu;
                uint left_c = (left_px >> shift) & 0xFFu;
                uint pred = left_c;
                if (params.filter_type == 4u) {
                    uint up_c = (up_px >> shift) & 0xFFu;
                    uint ul_c = (ul_px >> shift) & 0xFFu;
                    pred = paethPred(left_c, up_c, ul_c);
                }
                out_byte = (cur_c - pred) & 0xFFu;
                ch += 1u;
                if (ch == params.bpp) {
                    ch = 0u;
                    x += 1u;
                }
            }
            word |= (out_byte << (k * 8u));
            col += 1u;
            if (col == params.row_stride) {
                col = 0u;
                y += 1u;
                x = 0u;
                ch = 0u;
            }
        }
        out_buf.data[gid] = word;
    }

    if (params.flag_word != 0xFFFFFFFFu) {
        if (local_alpha != 0u) {
            atomicOr(wg_has_alpha, 1u);
        }
        barrier();
        if (gl_LocalInvocationIndex == 0u && wg_has_alpha != 0u) {
            atomicOr(out_buf.data[params.flag_word], 1u);
        }
    }
}
