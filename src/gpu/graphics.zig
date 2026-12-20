const builtin = @import("builtin");
const geom = @import("geom");
const geometry = @import("geometry.zig");
const sdl = @import("sdl");
const state = @import("state");
const std = @import("std");
const text_cache = @import("text_cache.zig");
const window = @import("window");

const FontMeasurer = text_cache.FontMeasurer;
const PositiveDimsU32 = geom.PositiveDimsU32;
const TextCache = text_cache.TextCache;
const UiRenderMetrics = state.UiRenderMetrics;
const UiRenderMetricsSnapshot = state.UiRenderMetricsSnapshot;

/// Opaque GPU device handle insulating callers from `sdl.gpu.Device`.
pub const Device = struct {
    raw: sdl.gpu.Device,

    /// Wraps an `sdl.gpu.Device` handle for Layer 2 callers.
    pub inline fn fromSdl(dev: sdl.gpu.Device) Device {
        return .{ .raw = dev };
    }

    /// Unwraps the underlying `sdl.gpu.Device` handle for Layer 2 callers.
    pub inline fn toSdl(self: Device) sdl.gpu.Device {
        return self.raw;
    }

    /// Destroys the GPU device and releases backend resources.
    pub inline fn destroy(self: Device) void {
        self.raw.destroy();
    }

    /// Releases a GPU texture allocated on this device.
    pub inline fn releaseTexture(self: Device, tex: Texture) void {
        self.raw.releaseTexture(tex.raw);
    }

    /// Blocks until all submitted GPU work on this device completes.
    pub inline fn waitForIdle(self: Device) bool {
        return self.raw.waitForIdle();
    }

    /// Hints the GPU driver to reclaim unused memory allocations.
    pub inline fn reclaimMemory(self: Device) void {
        self.raw.reclaimMemory();
    }
};

/// Opaque GPU texture handle insulating callers from `sdl.gpu.Texture`.
pub const Texture = struct {
    raw: sdl.gpu.Texture,

    /// Wraps an `sdl.gpu.Texture` handle for Layer 2 callers.
    pub inline fn fromSdl(tex: sdl.gpu.Texture) Texture {
        return .{ .raw = tex };
    }

    /// Unwraps the underlying `sdl.gpu.Texture` handle for Layer 2 callers.
    pub inline fn toSdl(self: Texture) sdl.gpu.Texture {
        return self.raw;
    }

    /// Returns the opaque numeric handle identity of this texture.
    pub inline fn id(self: Texture) usize {
        return self.raw.id();
    }

    /// Returns whether two texture handles reference the same object.
    pub inline fn eql(self: Texture, other: Texture) bool {
        return self.raw.id() == other.raw.id();
    }
};

/// Opaque GPU compute pipeline handle insulating callers from
/// `sdl.gpu.ComputePipeline`.
pub const ComputePipeline = struct {
    raw: sdl.gpu.ComputePipeline,

    /// Wraps an `sdl.gpu.ComputePipeline` handle for Layer 2 callers.
    pub inline fn fromSdl(pipeline: sdl.gpu.ComputePipeline) ComputePipeline {
        return .{ .raw = pipeline };
    }

    /// Unwraps the underlying `sdl.gpu.ComputePipeline` handle for Layer 2
    /// callers.
    pub inline fn toSdl(self: ComputePipeline) sdl.gpu.ComputePipeline {
        return self.raw;
    }
};

/// Options for creating a GPU device.
pub const DeviceOptions = struct {
    debug: bool = false,
    low_power: bool = false,
};

/// Initialized window handle and initial DPI scale factor (before GPU device
/// creation or claim).
pub const WindowSetup = struct {
    window: window.Window,
    initial_dpi_scale: f32,
};

/// Render target format source for `initGpuResources`: either a GPU-claimed
/// window (matching its swapchain format) or headless offscreen rendering
/// (`.rgba8_unorm`).
pub const ResourceTarget = union(enum) {
    window: window.Window,
    headless,
};

/// Configuration options for graphics and window creation (headless mode,
/// initial hidden state, high-DPI scaling, and borderless mode).
pub const GraphicsOptions = struct {
    headless: bool = false,
    hidden: bool = false,
    high_dpi: bool = true,
    borderless: bool = false,
    debug_mode: bool = builtin.mode == .debug,
};

/// Immediate uniform parameters for Dual Kawase downsample and upsample passes.
pub const BlurUniforms = extern struct {
    texel_size_x: f32,
    texel_size_y: f32,
    radius: f32,
    padding: f32 = 0.0,
};

const StaticInitPayload = extern struct {
    fullscreen_verts: [6]geometry.Vertex = .{
        .{ .x = -1.0, .y = 1.0, .u = 0.0, .v = 0.0, .color = 0xFFFFFFFF },
        .{ .x = -1.0, .y = -1.0, .u = 0.0, .v = 1.0, .color = 0xFFFFFFFF },
        .{ .x = 1.0, .y = 1.0, .u = 1.0, .v = 0.0, .color = 0xFFFFFFFF },
        .{ .x = 1.0, .y = 1.0, .u = 1.0, .v = 0.0, .color = 0xFFFFFFFF },
        .{ .x = -1.0, .y = -1.0, .u = 0.0, .v = 1.0, .color = 0xFFFFFFFF },
        .{ .x = 1.0, .y = -1.0, .u = 1.0, .v = 1.0, .color = 0xFFFFFFFF },
    },
    white_pixel: [4]u8 = .{ 255, 255, 255, 255 },

    const verts_size =
        @sizeOf(@FieldType(StaticInitPayload, "fullscreen_verts"));
    const verts_offset = @offsetOf(StaticInitPayload, "fullscreen_verts");
    const pixel_offset = @offsetOf(StaticInitPayload, "white_pixel");
};

const quad_vertex_attribs = [_]sdl.gpu.VertexAttribute{
    .{
        .location = 0,
        .buffer_slot = 0,
        .format = .float2,
        .offset = @offsetOf(geometry.Vertex, "x"),
    },
    .{
        .location = 1,
        .buffer_slot = 0,
        .format = .float2,
        .offset = @offsetOf(geometry.Vertex, "u"),
    },
    .{
        .location = 2,
        .buffer_slot = 0,
        .format = .ubyte4_norm,
        .offset = @offsetOf(geometry.Vertex, "color"),
    },
};

const quad_vertex_buf_descs = [_]sdl.gpu.VertexBufferDescription{
    .{
        .slot = 0,
        .pitch = @sizeOf(geometry.Vertex),
        .input_rate = .vertex,
        .instance_step_rate = 0,
    },
};

const sdf_vertex_attribs = [_]sdl.gpu.VertexAttribute{
    .{
        .location = 0,
        .buffer_slot = 0,
        .format = .float4,
        .offset = @offsetOf(geometry.UiQuadInstance, "rect"),
    },
    .{
        .location = 1,
        .buffer_slot = 0,
        .format = .float4,
        .offset = @offsetOf(geometry.UiQuadInstance, "radii"),
    },
    .{
        .location = 2,
        .buffer_slot = 0,
        .format = .float4,
        .offset = @offsetOf(geometry.UiQuadInstance, "border"),
    },
    .{
        .location = 3,
        .buffer_slot = 0,
        .format = .ubyte4_norm,
        .offset = @offsetOf(geometry.UiQuadInstance, "fill_color"),
    },
    .{
        .location = 4,
        .buffer_slot = 0,
        .format = .ubyte4_norm,
        .offset = @offsetOf(geometry.UiQuadInstance, "border_color"),
    },
    .{
        .location = 5,
        .buffer_slot = 0,
        .format = .float2,
        .offset = @offsetOf(geometry.UiQuadInstance, "softness"),
    },
};

const sdf_vertex_buf_descs = [_]sdl.gpu.VertexBufferDescription{
    .{
        .slot = 0,
        .pitch = @sizeOf(geometry.UiQuadInstance),
        .input_rate = .instance,
        .instance_step_rate = 0,
    },
};

/// Nominal 64-bit Wyhash digest identifying the Pass 1 base scene stored in
/// `BlurResources.Textures`.
pub const BaseSceneHash = enum(u64) { _ };

/// Manages pipelines and offscreen textures for the 2-level, 3-pass Dual Kawase
/// backdrop blur. State is modeled as a tagged union to guarantee that callers
/// can never observe or assume partially-initialized resources, with no
/// non-null assertions required.
pub const BlurResources = union(enum) {
    uninitialized,
    failed,
    pipelines_ready: Pipelines,
    initialized: Initialized,

    /// Compiled Dual Kawase downsample and upsample graphics pipelines.
    pub const Pipelines = struct {
        down: sdl.gpu.Pipeline,
        up: sdl.gpu.Pipeline,

        /// Releases both Kawase blur pipelines from `dev`.
        pub fn deinit(self: Pipelines, dev: sdl.gpu.Device) void {
            dev.releasePipeline(self.down);
            dev.releasePipeline(self.up);
        }
    };

    /// Window-sized scene texture and 2-level Kawase ping-pong render targets
    /// (`blur` at half resolution, `blur_down` at quarter resolution).
    pub const Textures = struct {
        scene: sdl.gpu.Texture,
        blur_down: sdl.gpu.Texture,
        blur: sdl.gpu.Texture,
        target_dims: PositiveDimsU32,
        target_format: sdl.gpu.TextureFormat,
        half_dims: PositiveDimsU32,
        down_dims: PositiveDimsU32,
        /// Cached Wyhash of the Pass 1 base scene currently stored in
        /// `scene` and `blur` (`null` until populated or after resize/hide).
        cached_base_hash: ?BaseSceneHash = null,

        /// Releases the scene and downsample/upsample textures from `dev`.
        pub fn deinit(self: Textures, dev: sdl.gpu.Device) void {
            dev.releaseTexture(self.scene);
            dev.releaseTexture(self.blur_down);
            dev.releaseTexture(self.blur);
        }

        /// Returns `true` if the offscreen textures match `dims` and `fmt`.
        pub fn matches(
            self: Textures,
            dims: PositiveDimsU32,
            fmt: sdl.gpu.TextureFormat,
        ) bool {
            return self.target_dims.w == dims.w and
                self.target_dims.h == dims.h and
                self.target_format == fmt;
        }
    };

    /// Fully initialized Kawase blur pipelines and offscreen textures.
    pub const Initialized = struct {
        pipelines: Pipelines,
        textures: Textures,

        /// Releases both pipelines and offscreen textures from `dev`.
        pub fn deinit(self: *Initialized, dev: sdl.gpu.Device) void {
            self.pipelines.deinit(dev);
            self.textures.deinit(dev);
            self.* = undefined;
        }
    };

    /// Returns the blurred scene texture if blur resources are initialized and
    /// ready.
    pub fn getBlurTexture(self: *const BlurResources) ?sdl.gpu.Texture {
        return switch (self.*) {
            .initialized => |init_res| init_res.textures.blur,
            .uninitialized, .failed, .pipelines_ready => null,
        };
    }

    /// Releases offscreen blur textures while retaining compiled pipelines in
    /// `.pipelines_ready`, returning `true` if textures were freed.
    pub fn releaseTextures(self: *BlurResources, dev: sdl.gpu.Device) bool {
        switch (self.*) {
            .initialized => |init_res| {
                init_res.textures.deinit(dev);
                self.* = .{ .pipelines_ready = init_res.pipelines };
                return true;
            },
            .uninitialized, .failed, .pipelines_ready => return false,
        }
    }

    /// Releases blur pipelines and textures and resets state to .uninitialized.
    pub fn reset(self: *BlurResources, dev: sdl.gpu.Device) void {
        switch (self.*) {
            .initialized => |*init_res| init_res.deinit(dev),
            .pipelines_ready => |pipes| pipes.deinit(dev),
            .uninitialized, .failed => {},
        }
        self.* = .uninitialized;
    }

    fn createPipelines(dev: sdl.gpu.Device) !Pipelines {
        const vert_code_spv = @embedFile("shaders/vert.spv");
        const vert_code_msl = @embedFile("shaders/vert.msl");
        const blur_down_code_spv = @embedFile("shaders/blur_down.spv");
        const blur_down_code_msl = @embedFile("shaders/blur_down.msl");
        const blur_up_code_spv = @embedFile("shaders/blur_up.spv");
        const blur_up_code_msl = @embedFile("shaders/blur_up.msl");

        const shader_formats = dev.getShaderFormats();

        const vert_shader = try createShaderFromFormat(
            dev,
            shader_formats,
            .vertex,
            vert_code_spv,
            vert_code_msl,
            0,
            0,
        );
        defer dev.releaseShader(vert_shader);

        const blur_down_frag_shader = try createShaderFromFormat(
            dev,
            shader_formats,
            .fragment,
            blur_down_code_spv,
            blur_down_code_msl,
            1,
            1,
        );
        defer dev.releaseShader(blur_down_frag_shader);

        const blur_up_frag_shader = try createShaderFromFormat(
            dev,
            shader_formats,
            .fragment,
            blur_up_code_spv,
            blur_up_code_msl,
            1,
            1,
        );
        defer dev.releaseShader(blur_up_frag_shader);

        const color_targets = [_]sdl.gpu.ColorTargetDescription{.{
            .format = .rgba8_unorm,
            .blend_state = .{
                .src_color_blendfactor = .one,
                .dst_color_blendfactor = .zero,
                .color_blend_op = .add,
                .src_alpha_blendfactor = .one,
                .dst_alpha_blendfactor = .zero,
                .alpha_blend_op = .add,
                .color_write_mask = sdl.gpu.ColorComponent.r |
                    sdl.gpu.ColorComponent.g |
                    sdl.gpu.ColorComponent.b |
                    sdl.gpu.ColorComponent.a,
                .enable_blend = false,
                .enable_color_write_mask = true,
            },
        }};

        var blur_down_pipeline_info: sdl.gpu.GraphicsPipelineCreateInfo = .{
            .vertex_shader = vert_shader,
            .fragment_shader = blur_down_frag_shader,
            .vertex_input_state = .{
                .vertex_attributes = &quad_vertex_attribs,
                .vertex_buffer_descriptions = &quad_vertex_buf_descs,
            },
            .primitive_type = .triangle_list,
            .rasterizer_state = .{
                .fill_mode = .fill,
                .cull_mode = .none,
                .front_face = .counter_clockwise,
            },
            .multisample_state = .{
                .sample_count = .count_1,
            },
            .depth_stencil_state = .{
                .compare_op = .never,
            },
            .target_info = .{
                .color_target_descriptions = &color_targets,
            },
            .props = 0,
        };

        const blur_down_pipeline =
            dev.createPipeline(&blur_down_pipeline_info) orelse {
                std.log.err(
                    "Failed to create blur down pipeline: {s}",
                    .{sdl.getError()},
                );
                return error.PipelineCreationFailed;
            };
        errdefer dev.releasePipeline(blur_down_pipeline);

        var blur_up_pipeline_info = blur_down_pipeline_info;
        blur_up_pipeline_info.fragment_shader = blur_up_frag_shader;
        const blur_up_pipeline =
            dev.createPipeline(&blur_up_pipeline_info) orelse {
                std.log.err(
                    "Failed to create blur up pipeline: {s}",
                    .{sdl.getError()},
                );
                return error.PipelineCreationFailed;
            };

        return .{
            .down = blur_down_pipeline,
            .up = blur_up_pipeline,
        };
    }

    fn createTextures(
        dev: sdl.gpu.Device,
        dims: PositiveDimsU32,
        target_format: sdl.gpu.TextureFormat,
    ) !Textures {
        const scene_tex = dev.createTexture(&sdl.gpu.TextureCreateInfo{
            .type = .type_2d,
            .format = target_format,
            .usage = sdl.gpu.TextureUsage.color_target |
                sdl.gpu.TextureUsage.sampler,
            .width = dims.w,
            .height = dims.h,
            .layer_count_or_depth = 1,
            .num_levels = 1,
            .sample_count = .count_1,
            .props = 0,
        }) orelse return error.SceneTextureCreationFailed;
        errdefer dev.releaseTexture(scene_tex);

        const half_dims: PositiveDimsU32 = .{
            .w = @max(1, @divCeil(dims.w, 2)),
            .h = @max(1, @divCeil(dims.h, 2)),
        };
        const down_dims: PositiveDimsU32 = .{
            .w = @max(1, @divCeil(dims.w, 4)),
            .h = @max(1, @divCeil(dims.h, 4)),
        };

        const half_info: sdl.gpu.TextureCreateInfo = .{
            .type = .type_2d,
            .format = .rgba8_unorm,
            .usage = sdl.gpu.TextureUsage.color_target |
                sdl.gpu.TextureUsage.sampler,
            .width = half_dims.w,
            .height = half_dims.h,
            .layer_count_or_depth = 1,
            .num_levels = 1,
            .sample_count = .count_1,
            .props = 0,
        };
        const down_info: sdl.gpu.TextureCreateInfo = .{
            .type = .type_2d,
            .format = .rgba8_unorm,
            .usage = sdl.gpu.TextureUsage.color_target |
                sdl.gpu.TextureUsage.sampler,
            .width = down_dims.w,
            .height = down_dims.h,
            .layer_count_or_depth = 1,
            .num_levels = 1,
            .sample_count = .count_1,
            .props = 0,
        };

        const blur_down_tex = dev.createTexture(&down_info) orelse
            return error.BlurTextureCreationFailed;
        errdefer dev.releaseTexture(blur_down_tex);

        const blur_tex = dev.createTexture(&half_info) orelse
            return error.BlurTextureCreationFailed;

        return .{
            .scene = scene_tex,
            .blur_down = blur_down_tex,
            .blur = blur_tex,
            .target_dims = dims,
            .target_format = target_format,
            .half_dims = half_dims,
            .down_dims = down_dims,
        };
    }

    /// Ensures blur pipelines and offscreen textures are ready for rendering.
    /// On failure, logs a single warning and latches .failed for the session
    /// without log spam.
    pub fn ensure(
        self: *BlurResources,
        dev: sdl.gpu.Device,
        dims: PositiveDimsU32,
        target_format: sdl.gpu.TextureFormat,
    ) void {
        if (dims.w == 0 or dims.h == 0) return;

        switch (self.*) {
            .failed => return,
            .uninitialized => {
                const pipes = createPipelines(dev) catch |err| {
                    std.log.warn(
                        "Failed to initialize blur pipelines: {}, " ++
                            "disabling backdrop blur",
                        .{err},
                    );
                    self.* = .failed;
                    return;
                };

                const textures = createTextures(
                    dev,
                    dims,
                    target_format,
                ) catch |err| {
                    std.log.warn(
                        "Failed to allocate blur textures: {}, " ++
                            "disabling backdrop blur",
                        .{err},
                    );
                    pipes.deinit(dev);
                    self.* = .failed;
                    return;
                };

                self.* = .{
                    .initialized = .{
                        .pipelines = pipes,
                        .textures = textures,
                    },
                };
            },
            .pipelines_ready => |pipes| {
                const textures = createTextures(
                    dev,
                    dims,
                    target_format,
                ) catch |err| {
                    std.log.warn(
                        "Failed to allocate blur textures from warm " ++
                            "pipelines: {}, disabling backdrop blur",
                        .{err},
                    );
                    pipes.deinit(dev);
                    self.* = .failed;
                    return;
                };

                self.* = .{
                    .initialized = .{
                        .pipelines = pipes,
                        .textures = textures,
                    },
                };
            },
            .initialized => |*init_res| {
                if (init_res.textures.matches(dims, target_format)) {
                    return;
                }

                const textures = createTextures(
                    dev,
                    dims,
                    target_format,
                ) catch |err| {
                    std.log.warn(
                        "Failed to reallocate blur textures on resize: {}, " ++
                            "disabling backdrop blur",
                        .{err},
                    );
                    init_res.deinit(dev);
                    self.* = .failed;
                    return;
                };

                init_res.textures.deinit(dev);
                init_res.textures = textures;
            },
        }
    }
};

/// Result of ensuring a per-frame GPU buffer or transfer buffer, pairing the
/// non-null handle with whether the underlying allocation was freshly replaced.
pub fn AcquiredFrameBuffer(comptime Handle: type) type {
    return struct {
        handle: Handle,
        reallocated: bool,
    };
}

/// Lifecycle state for an optional GPU pipeline compiled lazily on first use.
pub fn LazyPipeline(comptime Handle: type) type {
    return union(enum) {
        uninitialized,
        ready: Handle,
        failed,

        const Self = @This();

        /// Returns the compiled pipeline handle if ready, or `null` otherwise.
        pub inline fn get(self: Self) ?Handle {
            return switch (self) {
                .ready => |p| p,
                .uninitialized, .failed => null,
            };
        }
    };
}

/// Cached offscreen color target texture for headless rendering, reallocated
/// only when dimensions or format change.
pub const OffscreenTarget = union(enum) {
    unallocated,
    allocated: struct {
        texture: sdl.gpu.Texture,
        dims: PositiveDimsU32,
        format: sdl.gpu.TextureFormat,
    },

    /// Returns a cached texture matching `dims` and `format`, reallocating if
    /// absent or mismatched.
    pub fn ensure(
        self: *OffscreenTarget,
        dev: sdl.gpu.Device,
        dims: PositiveDimsU32,
        format: sdl.gpu.TextureFormat,
    ) !sdl.gpu.Texture {
        switch (self.*) {
            .allocated => |a| {
                if (a.dims.w == dims.w and
                    a.dims.h == dims.h and
                    a.format == format)
                {
                    return a.texture;
                }
                dev.releaseTexture(a.texture);
                self.* = .unallocated;
            },
            .unallocated => {},
        }
        const tex = dev.createTexture(&sdl.gpu.TextureCreateInfo{
            .type = .type_2d,
            .format = format,
            .usage = sdl.gpu.TextureUsage.color_target |
                sdl.gpu.TextureUsage.compute_storage_read,
            .width = dims.w,
            .height = dims.h,
            .layer_count_or_depth = 1,
            .num_levels = 1,
            .sample_count = .count_1,
            .props = 0,
        }) orelse {
            std.log.err(
                "Failed to create offscreen target texture: {s}",
                .{sdl.getError()},
            );
            return error.OffscreenTargetTextureCreationFailed;
        };
        self.* = .{
            .allocated = .{
                .texture = tex,
                .dims = dims,
                .format = format,
            },
        };
        return tex;
    }

    /// Releases the cached offscreen texture if allocated, returning `true` if
    /// a texture was freed.
    pub fn release(self: *OffscreenTarget, dev: sdl.gpu.Device) bool {
        switch (self.*) {
            .allocated => |a| {
                dev.releaseTexture(a.texture);
                self.* = .unallocated;
                return true;
            },
            .unallocated => return false,
        }
    }
};

/// Tracks the last presented swapchain frame signature so redundant no-op
/// frames can skip GPU work and swapchain acquisition.
pub const PresentedFrameCache = struct {
    last_hash: ?state.FrameHash = null,

    /// Returns `true` when `hash` matches the last presented frame.
    pub fn matches(self: PresentedFrameCache, hash: state.FrameHash) bool {
        return self.last_hash != null and self.last_hash.? == hash;
    }

    /// Records `hash` as the most recently presented swapchain frame.
    pub fn record(self: *PresentedFrameCache, hash: state.FrameHash) void {
        self.last_hash = hash;
    }

    /// Clears any cached presented-frame signature.
    pub fn invalidate(self: *PresentedFrameCache) void {
        self.last_hash = null;
    }
};

/// Cohesive GPU context and render resources initialized for GPU-accelerated
/// rendering.
pub const RenderResources = struct {
    io: std.Io,
    device: sdl.gpu.Device,
    swapchain_format: sdl.gpu.TextureFormat = .rgba8_unorm,
    image_pipeline: LazyPipeline(sdl.gpu.Pipeline) = .uninitialized,
    image_pipeline_replace: LazyPipeline(sdl.gpu.Pipeline) = .uninitialized,
    blit_pipeline: sdl.gpu.Pipeline,
    blit_pipeline_replace: LazyPipeline(sdl.gpu.Pipeline) = .uninitialized,
    glyph_pipeline: sdl.gpu.Pipeline,
    sdf_pipeline: sdl.gpu.Pipeline,
    fullscreen_vertex_buffer: sdl.gpu.Buffer,
    unpack_compute_pipeline: LazyPipeline(sdl.gpu.ComputePipeline) =
        .uninitialized,
    pack_rgb24_compute_pipeline: LazyPipeline(sdl.gpu.ComputePipeline) =
        .uninitialized,
    png_filter_compute_pipeline: LazyPipeline(sdl.gpu.ComputePipeline) =
        .uninitialized,
    sixel_quant_compute_pipeline: LazyPipeline(sdl.gpu.ComputePipeline) =
        .uninitialized,
    sampler: sdl.gpu.Sampler,
    white_texture: sdl.gpu.Texture,

    // Offscreen blur subsystem (lazily initialized on first blur demand)
    blur: BlurResources = .uninitialized,

    // Reusable headless offscreen render target and GPU->CPU readback buffers
    offscreen_target: OffscreenTarget = .unallocated,
    download_buffer: sdl.gpu.RetainedTransferBuffer = .unallocated,
    compute_readback_buffer: sdl.gpu.RetainedBuffer = .unallocated,
    zero_upload_buffer: sdl.gpu.RetainedTransferBuffer = .unallocated,

    // Persistent double-buffered vertex and transfer staging buffers
    vertex_buffers: [2]sdl.gpu.RetainedBuffer = .{
        .unallocated,
        .unallocated,
    },
    transfer_buffers: [2]sdl.gpu.RetainedTransferBuffer = .{
        .unallocated,
        .unallocated,
    },
    frame_index: usize = 0,

    // Font text texture cache & font
    text_cache: TextCache = .{},
    fonts: [1]?sdl.Font = .{null},
    fallback_font_attempted: bool = false,
    metrics: UiRenderMetrics = .{},
    frame_cache: PresentedFrameCache = .{},

    /// Invalidates both the whole-frame presented cache and any cached
    /// base-scene blur textures so the next frame renders fresh pixels.
    pub fn invalidateFrameCache(self: *RenderResources) void {
        self.frame_cache.invalidate();
        switch (self.blur) {
            .initialized => |*init_res| {
                init_res.textures.cached_base_hash = null;
            },
            .uninitialized, .failed, .pipelines_ready => {},
        }
    }

    /// Lazily loads and attaches the CJK/Unicode fallback font to
    /// `self.fonts[font_id]` on first non-ASCII glyph demand.
    pub fn ensureFallbackFont(self: *RenderResources, font_id: usize) void {
        if (font_id >= self.fonts.len) return;
        if (self.fonts[font_id]) |*font| {
            text_cache.ensureFallbackFont(font, &self.fallback_font_attempted);
        }
    }

    fn compileImagePipeline(
        self: *RenderResources,
        slot: *LazyPipeline(sdl.gpu.Pipeline),
        enable_blend: bool,
    ) ?sdl.gpu.Pipeline {
        switch (slot.*) {
            .ready => |pipe| return pipe,
            .failed => return null,
            .uninitialized => {},
        }

        const dev = self.device;
        const shader_formats = dev.getShaderFormats();
        const vert_code_spv = @embedFile("shaders/vert.spv");
        const vert_code_msl = @embedFile("shaders/vert.msl");
        const image_frag_code_spv = @embedFile("shaders/image.frag.spv");
        const image_frag_code_msl = @embedFile("shaders/image.frag.msl");

        const vert_shader = createShaderFromFormat(
            dev,
            shader_formats,
            .vertex,
            vert_code_spv,
            vert_code_msl,
            0,
            0,
        ) catch {
            slot.* = .failed;
            return null;
        };
        defer dev.releaseShader(vert_shader);

        const image_frag_shader = createShaderFromFormat(
            dev,
            shader_formats,
            .fragment,
            image_frag_code_spv,
            image_frag_code_msl,
            1,
            1,
        ) catch {
            slot.* = .failed;
            return null;
        };
        defer dev.releaseShader(image_frag_shader);

        const color_targets = if (enable_blend)
            makeAlphaBlendColorTargets(self.swapchain_format)
        else
            makeReplaceColorTargets(self.swapchain_format);
        const pipeline_info = makeQuadPipelineInfo(
            vert_shader,
            image_frag_shader,
            &color_targets,
        );
        const pipe = dev.createPipeline(&pipeline_info) orelse {
            std.log.err(
                "Failed to create image graphics pipeline: {s}",
                .{sdl.getError()},
            );
            slot.* = .failed;
            return null;
        };
        slot.* = .{ .ready = pipe };
        return pipe;
    }

    /// Lazily compiles and caches the full color-grading / resampling image
    /// pipeline on first demand. Latches `.failed` to avoid retry churn.
    pub fn ensureImagePipeline(self: *RenderResources) ?sdl.gpu.Pipeline {
        return self.compileImagePipeline(&self.image_pipeline, true);
    }

    /// Lazily compiles and caches the blend-disabled image pipeline used by
    /// offscreen straight-RGBA readbacks so semi-transparent images are not
    /// premultiplied against the transparent clear color.
    pub fn ensureImagePipelineReplace(
        self: *RenderResources,
    ) ?sdl.gpu.Pipeline {
        return self.compileImagePipeline(&self.image_pipeline_replace, false);
    }

    /// Lazily compiles and caches the blend-disabled textured-quad blit
    /// pipeline used by offscreen straight-RGBA readbacks.
    pub fn ensureBlitPipelineReplace(self: *RenderResources) ?sdl.gpu.Pipeline {
        switch (self.blit_pipeline_replace) {
            .ready => |pipe| return pipe,
            .failed => return null,
            .uninitialized => {},
        }

        const dev = self.device;
        const shader_formats = dev.getShaderFormats();
        const vert_shader = createShaderFromFormat(
            dev,
            shader_formats,
            .vertex,
            @embedFile("shaders/vert.spv"),
            @embedFile("shaders/vert.msl"),
            0,
            0,
        ) catch {
            self.blit_pipeline_replace = .failed;
            return null;
        };
        defer dev.releaseShader(vert_shader);

        const blit_frag = createShaderFromFormat(
            dev,
            shader_formats,
            .fragment,
            @embedFile("shaders/blit.frag.spv"),
            @embedFile("shaders/blit.frag.msl"),
            1,
            0,
        ) catch {
            self.blit_pipeline_replace = .failed;
            return null;
        };
        defer dev.releaseShader(blit_frag);

        const color_targets = makeReplaceColorTargets(self.swapchain_format);
        const pipeline_info = makeQuadPipelineInfo(
            vert_shader,
            blit_frag,
            &color_targets,
        );
        const pipe = dev.createPipeline(&pipeline_info) orelse {
            std.log.err(
                "Failed to create replace blit pipeline: {s}",
                .{sdl.getError()},
            );
            self.blit_pipeline_replace = .failed;
            return null;
        };
        self.blit_pipeline_replace = .{ .ready = pipe };
        return pipe;
    }

    const ComputePipelineSpec = struct {
        name: []const u8,
        fallback_label: []const u8,
        spv: []const u8,
        msl: []const u8,
        ro_textures: u32 = 0,
        ro_buffers: u32 = 0,
        rw_textures: u32 = 0,
        rw_buffers: u32 = 0,
        uniform_buffers: u32 = 1,
        threadcount_x: u32,
        threadcount_y: u32 = 1,
        threadcount_z: u32 = 1,
    };

    fn ensureComputePipeline(
        self: *RenderResources,
        slot: *LazyPipeline(sdl.gpu.ComputePipeline),
        spec: ComputePipelineSpec,
    ) ?sdl.gpu.ComputePipeline {
        switch (slot.*) {
            .ready => |pipe| return pipe,
            .failed => return null,
            .uninitialized => {},
        }

        const dev = self.device;
        const shader_formats = dev.getShaderFormats();
        const is_spirv = (shader_formats & sdl.gpu.ShaderFormat.spirv) != 0;
        const is_msl = (shader_formats & sdl.gpu.ShaderFormat.msl) != 0;
        if (!is_spirv and !is_msl) {
            std.log.warn(
                "No supported shader format for {s} compute pipeline " ++
                    "(will fallback to {s})",
                .{ spec.name, spec.fallback_label },
            );
            slot.* = .failed;
            return null;
        }

        const comp_code = if (is_spirv) spec.spv else spec.msl;
        const comp_fmt = if (is_spirv)
            sdl.gpu.ShaderFormat.spirv
        else
            sdl.gpu.ShaderFormat.msl;
        const comp_entry = if (is_spirv) "main" else "main0";

        const info: sdl.gpu.ComputePipelineCreateInfo = .{
            .code = comp_code,
            .entrypoint = comp_entry,
            .format = comp_fmt,
            .num_readonly_storage_textures = spec.ro_textures,
            .num_readonly_storage_buffers = spec.ro_buffers,
            .num_readwrite_storage_textures = spec.rw_textures,
            .num_readwrite_storage_buffers = spec.rw_buffers,
            .num_uniform_buffers = spec.uniform_buffers,
            .threadcount_x = spec.threadcount_x,
            .threadcount_y = spec.threadcount_y,
            .threadcount_z = spec.threadcount_z,
        };
        const pipe = dev.createComputePipeline(&info) orelse {
            std.log.warn(
                "Failed to create {s} compute pipeline " ++
                    "(will fallback to {s}): {s}",
                .{ spec.name, spec.fallback_label, sdl.getError() },
            );
            slot.* = .failed;
            return null;
        };
        slot.* = .{ .ready = pipe };
        return pipe;
    }

    /// Lazily compiles and caches the RGB24/BGR24 compute unpack pipeline on
    /// first demand. Latches `.failed` to avoid retry churn.
    pub fn ensureUnpackComputePipeline(
        self: *RenderResources,
    ) ?sdl.gpu.ComputePipeline {
        return self.ensureComputePipeline(&self.unpack_compute_pipeline, .{
            .name = "unpack",
            .fallback_label = "SIMD",
            .spv = @embedFile("shaders/unpack_rgb.spv"),
            .msl = @embedFile("shaders/unpack_rgb.msl"),
            .ro_buffers = 1,
            .rw_textures = 1,
            .threadcount_x = 16,
            .threadcount_y = 16,
        });
    }

    /// Lazily compiles `png_filter.comp` for GPU-side PNG row filtering on
    /// first demand. Latches `.failed` to avoid retry churn.
    pub fn ensurePngFilterComputePipeline(
        self: *RenderResources,
    ) ?sdl.gpu.ComputePipeline {
        return self.ensureComputePipeline(&self.png_filter_compute_pipeline, .{
            .name = "png_filter",
            .fallback_label = "CPU",
            .spv = @embedFile("shaders/png_filter.spv"),
            .msl = @embedFile("shaders/png_filter.msl"),
            .ro_textures = 1,
            .rw_buffers = 1,
            .threadcount_x = 256,
        });
    }

    /// Lazily compiles `pack_rgb24.comp` for GPU-side speculative RGBA32 ->
    /// RGB24 packing and opacity detection on first demand. Latches `.failed`
    /// to avoid retry churn.
    pub fn ensurePackRgb24ComputePipeline(
        self: *RenderResources,
    ) ?sdl.gpu.ComputePipeline {
        return self.ensureComputePipeline(&self.pack_rgb24_compute_pipeline, .{
            .name = "pack_rgb24",
            .fallback_label = "CPU",
            .spv = @embedFile("shaders/pack_rgb24.spv"),
            .msl = @embedFile("shaders/pack_rgb24.msl"),
            .ro_textures = 1,
            .rw_buffers = 1,
            .threadcount_x = 256,
        });
    }

    /// Lazily compiles `sixel_quant.comp` for GPU-side Sixel Bayer dithering
    /// and 5-bit RGB key packing on first demand. Latches `.failed` to avoid
    /// retry churn.
    pub fn ensureSixelQuantComputePipeline(
        self: *RenderResources,
    ) ?sdl.gpu.ComputePipeline {
        return self.ensureComputePipeline(&self.sixel_quant_compute_pipeline, .{
            .name = "sixel_quant",
            .fallback_label = "CPU",
            .spv = @embedFile("shaders/sixel_quant.spv"),
            .msl = @embedFile("shaders/sixel_quant.msl"),
            .ro_textures = 1,
            .rw_buffers = 1,
            .threadcount_x = 256,
        });
    }

    /// Snapshots UI vertex/batch counts and live font-atlas metrics for HUD
    /// overlay display.
    pub fn snapshotMetrics(
        self: *const RenderResources,
    ) UiRenderMetricsSnapshot {
        return .{
            .last_ui_vertex_count = self.metrics.last_ui_vertex_count,
            .last_ui_batch_count = self.metrics.last_ui_batch_count,
            .atlas_size = text_cache.atlas_size,
            .atlas_max_pages = text_cache.max_font_size_pages,
            .atlas_shelf_x = self.text_cache.packer.cur_x,
            .atlas_shelf_y = self.text_cache.packer.cur_y,
            .atlas_used_h = self.text_cache.usedHeight(),
            .atlas_page_count = self.text_cache.page_count,
            .atlas_ascii_glyphs = self.text_cache.countCachedAsciiGlyphs(),
            .atlas_unicode_glyphs = self.text_cache.glyphs.count(),
        };
    }

    /// Returns a `FontMeasurer` bound to this resource context's loaded fonts
    /// and glyph cache.
    pub inline fn fontMeasurer(self: *RenderResources) FontMeasurer {
        return .{
            .fonts = self.fonts[0..],
            .fallback_attempted = &self.fallback_font_attempted,
            .cache = &self.text_cache,
        };
    }

    /// Returns the unified UI + font glyph atlas texture when initialized,
    /// falling back to the 1x1 `white_texture`.
    pub inline fn uiTexture(self: *const RenderResources) sdl.gpu.Texture {
        return self.text_cache.atlas_texture orelse self.white_texture;
    }

    /// Ensures the per-frame vertex buffer at `frame_idx` has at least
    /// `required_size` bytes, reallocating with 2x geometric growth if needed.
    pub fn ensureFrameVertexBuffer(
        self: *RenderResources,
        frame_idx: usize,
        required_size: usize,
    ) ?AcquiredFrameBuffer(sdl.gpu.Buffer) {
        switch (self.vertex_buffers[frame_idx]) {
            .allocated => |a| {
                if (a.capacity >= required_size) {
                    return .{ .handle = a.handle, .reallocated = false };
                }
                self.device.releaseBuffer(a.handle);
                self.vertex_buffers[frame_idx] = .unallocated;
            },
            .unallocated => {},
        }
        const new_vcap = std.mem.alignForward(
            usize,
            required_size * 2,
            4 * 1024,
        );
        const vb = self.device.createBuffer(&sdl.gpu.BufferCreateInfo{
            .usage = sdl.gpu.BufferUsage.vertex,
            .size = @intCast(new_vcap),
            .props = 0,
        }) orelse return null;
        self.vertex_buffers[frame_idx] = .{
            .allocated = .{ .handle = vb, .capacity = new_vcap },
        };
        return .{ .handle = vb, .reallocated = true };
    }

    /// Ensures the per-frame transfer buffer at `frame_idx` has at least
    /// `required_size` bytes. If an existing buffer is replaced, appends it to
    /// `temp_buffers` so in-flight copy operationsEarlier in the frame remain
    /// valid until command buffer submission.
    pub fn ensureFrameTransferBuffer(
        self: *RenderResources,
        frame_idx: usize,
        required_size: usize,
        min_capacity: usize,
        frame_allocator: std.mem.Allocator,
        temp_buffers: *std.ArrayList(sdl.gpu.TransferBuffer),
    ) ?AcquiredFrameBuffer(sdl.gpu.TransferBuffer) {
        switch (self.transfer_buffers[frame_idx]) {
            .allocated => |a| {
                if (a.capacity >= required_size) {
                    return .{ .handle = a.handle, .reallocated = false };
                }
                temp_buffers.append(frame_allocator, a.handle) catch |err| {
                    std.log.err(
                        "Failed to append old transfer buffer to cleanup " ++
                            "list: {}",
                        .{err},
                    );
                    self.device.releaseTransferBuffer(a.handle);
                };
                self.transfer_buffers[frame_idx] = .unallocated;
            },
            .unallocated => {},
        }
        const new_tbcap = std.mem.alignForward(
            usize,
            @max(required_size * 2, min_capacity),
            4 * 1024,
        );
        const tb = self.device.createTransferBuffer(
            &sdl.gpu.TransferBufferCreateInfo{
                .usage = .upload,
                .size = @intCast(new_tbcap),
                .props = 0,
            },
        ) orelse return null;
        self.transfer_buffers[frame_idx] = .{
            .allocated = .{ .handle = tb, .capacity = new_tbcap },
        };
        return .{ .handle = tb, .reallocated = true };
    }

    /// Releases transient window-scoped GPU allocations (cached glyph textures,
    /// offscreen blur textures, headless offscreen target, download readback
    /// buffer, and double-buffered vertex/transfer buffers) while preserving
    /// compiled pipelines, sampler, white texture, and fonts.
    /// Returns `true` if any GPU resources were released.
    pub fn releaseTransientResources(
        self: *RenderResources,
        allocator: std.mem.Allocator,
    ) bool {
        var released = false;
        if (self.text_cache.hasResources()) {
            self.text_cache.deinit(allocator, self.device);
            self.text_cache = .{};
            released = true;
        }
        if (self.blur.releaseTextures(self.device)) {
            released = true;
        }
        if (self.offscreen_target.release(self.device)) {
            released = true;
        }
        switch (self.download_buffer) {
            .unallocated => {},
            .allocated => |a| {
                self.device.releaseTransferBuffer(a.handle);
                self.download_buffer = .unallocated;
                released = true;
            },
        }
        switch (self.compute_readback_buffer) {
            .unallocated => {},
            .allocated => |a| {
                self.device.releaseBuffer(a.handle);
                self.compute_readback_buffer = .unallocated;
                released = true;
            },
        }
        switch (self.zero_upload_buffer) {
            .unallocated => {},
            .allocated => |a| {
                self.device.releaseTransferBuffer(a.handle);
                self.zero_upload_buffer = .unallocated;
                released = true;
            },
        }
        for (&self.vertex_buffers) |*slot| {
            switch (slot.*) {
                .unallocated => {},
                .allocated => |a| {
                    self.device.releaseBuffer(a.handle);
                    slot.* = .unallocated;
                    released = true;
                },
            }
        }
        for (&self.transfer_buffers) |*slot| {
            switch (slot.*) {
                .unallocated => {},
                .allocated => |a| {
                    self.device.releaseTransferBuffer(a.handle);
                    slot.* = .unallocated;
                    released = true;
                },
            }
        }
        self.metrics = .{};
        self.frame_cache.invalidate();
        return released;
    }

    /// Releases GPU pipelines, samplers, fallback textures, staging buffers,
    /// text cache, and fonts on application teardown.
    pub fn deinit(self: *RenderResources, allocator: std.mem.Allocator) void {
        _ = self.releaseTransientResources(allocator);
        self.text_cache.deinit(allocator, self.device);
        for (self.fonts) |f| {
            if (f) |font| font.close();
        }
        self.blur.reset(self.device);
        self.device.releaseBuffer(self.fullscreen_vertex_buffer);
        if (self.image_pipeline.get()) |pipe| {
            self.device.releasePipeline(pipe);
        }
        if (self.image_pipeline_replace.get()) |pipe| {
            self.device.releasePipeline(pipe);
        }
        self.device.releasePipeline(self.blit_pipeline);
        if (self.blit_pipeline_replace.get()) |pipe| {
            self.device.releasePipeline(pipe);
        }
        self.device.releasePipeline(self.glyph_pipeline);
        self.device.releasePipeline(self.sdf_pipeline);
        if (self.unpack_compute_pipeline.get()) |pipe| {
            self.device.releaseComputePipeline(pipe);
        }
        if (self.pack_rgb24_compute_pipeline.get()) |pipe| {
            self.device.releaseComputePipeline(pipe);
        }
        if (self.png_filter_compute_pipeline.get()) |pipe| {
            self.device.releaseComputePipeline(pipe);
        }
        if (self.sixel_quant_compute_pipeline.get()) |pipe| {
            self.device.releaseComputePipeline(pipe);
        }
        self.device.releaseSampler(self.sampler);
        self.device.releaseTexture(self.white_texture);
        self.* = undefined;
    }
};

// Zig's test runner fails tests on any `std.log.err`; headless CI tests
// expect SDL/GPU init to fail and skip cleanly.
fn logInitErr(comptime fmt: []const u8, args: anytype) void {
    if (!builtin.is_test) {
        std.log.err(fmt, args);
    }
}

// Returns `true` when every comma-separated entry in an SDL video driver list
// is already a virtual headless driver (`offscreen` or `dummy`).
fn isHeadlessVideoDriverSpec(driver_list: []const u8) bool {
    if (driver_list.len == 0) return false;
    var it = std.mem.splitScalar(u8, driver_list, ',');
    while (it.next()) |driver| {
        if (!std.mem.eql(u8, driver, "offscreen") and
            !std.mem.eql(u8, driver, "dummy"))
        {
            return false;
        }
    }
    return true;
}

// Forces SDL3's `offscreen` video driver at `.override` priority for headless
// sessions on Unix/Linux. Environment variables (including legacy
// `SDL_VIDEODRIVER=wayland`) hold `SDL_HINT_OVERRIDE` priority in SDL3, so a
// normal `SDL_SetHint` silently fails and breaks SSH/headless runs when
// `WAYLAND_DISPLAY` is unset. Explicit headless specs (`dummy`, `offscreen`)
// are preserved for sandboxed CI/Nix unit tests. Returns `true` when this call
// applied an override so callers can reset the hint if initialization fails.
fn configureHeadlessVideoDriver() bool {
    if (builtin.os.tag == .macos or builtin.os.tag == .windows) return false;
    if (sdl.hint.get("SDL_VIDEO_DRIVER")) |current| {
        if (isHeadlessVideoDriverSpec(current)) return false;
    }
    return sdl.hint.setWithPriority("SDL_VIDEO_DRIVER", "offscreen", .override);
}

/// Initializes SDL3 subsystems (video and events) and TTF engine.
/// Must be called before background workers start pushing SDL events or loading
/// surfaces.
pub fn initSdlCore(headless: bool) !void {
    const overrode_video_driver = if (headless)
        configureHeadlessVideoDriver()
    else
        false;
    errdefer if (overrode_video_driver) {
        _ = sdl.hint.reset("SDL_VIDEO_DRIVER");
    };
    // Keep window close (SDL_EVENT_WINDOW_CLOSE_REQUESTED) distinct from
    // process termination (SDL_EVENT_QUIT from SIGINT/SIGTERM) so server mode
    // hides the window on close while exiting cleanly on termination signals.
    _ = sdl.hint.set("SDL_QUIT_ON_LAST_WINDOW_CLOSE", "0");

    // Allow the OS screensaver and power management by default; we dynamically
    // inhibit it only while an active slideshow is playing in a visible window.
    _ = sdl.hint.set("SDL_VIDEO_ALLOW_SCREENSAVER", "1");
    _ = sdl.hint.set(
        "SDL_SCREENSAVER_INHIBIT_ACTIVITY_NAME",
        "Viewing a slideshow",
    );
    _ = sdl.hint.set("SDL_APP_NAME", "Peng");
    // Disable 3D acceleration for `SDL_GetWindowSurface` so software-first
    // startup stays pure CPU for fast first-frame display (no OpenGL/EGL
    // init). Rendering upgrades to the hardware-accelerated SDL GPU pipeline
    // (Vulkan/Metal) once background device initialization finishes.
    _ = sdl.hint.set("SDL_FRAMEBUFFER_ACCELERATION", "0");

    if (!sdl.init(sdl.init_flags.video | sdl.init_flags.events)) {
        logInitErr("SDL_Init Error: {s}", .{sdl.getError()});
        return error.SDLInitFailed;
    }
    errdefer sdl.quit();

    sdl.initTtf() catch |err| {
        logInitErr("TTF_Init Error: {}", .{err});
        return error.TTFInitFailed;
    };
}

/// Shuts down SDL TTF engine and SDL subsystems.
pub fn quitSdlCore() void {
    sdl.quitTtf();
    sdl.quit();
}

/// Creates the main SDL window and queries its initial DPI scale without
/// initializing a GPU device yet. Assumes `initSdlCore` has been called.
pub fn createWindowOnly(
    window_title: [:0]const u8,
    options: GraphicsOptions,
) !WindowSetup {
    std.debug.assert(
        (sdl.wasInit(sdl.init_flags.video) & sdl.init_flags.video) != 0,
    );
    var win_flags = if (options.headless)
        sdl.window_flags.hidden
    else if (options.high_dpi)
        sdl.window_flags.resizable | sdl.window_flags.high_pixel_density
    else
        sdl.window_flags.resizable;
    if (options.borderless and !options.headless) {
        win_flags |= sdl.window_flags.borderless;
    }
    if (options.hidden and !options.headless) {
        win_flags |= sdl.window_flags.hidden;
    }
    const win =
        sdl.Window.createZ(window_title, 1024, 768, win_flags) orelse {
            logInitErr("SDL_CreateWindow Error: {s}", .{sdl.getError()});
            return error.WindowCreationFailed;
        };
    errdefer win.destroy();

    const win_size = win.getSize();
    const pix_size = win.getSizeInPixels();
    const initial_dpi_scale = if (win_size.w > 0)
        @as(f32, @floatFromInt(pix_size.w)) /
            @as(f32, @floatFromInt(win_size.w))
    else
        1.0;

    return .{
        .window = .fromSdl(win),
        .initial_dpi_scale = initial_dpi_scale,
    };
}

/// Claims `win` for rendering by `dev`.
pub fn claimWindow(dev: Device, win: window.Window) bool {
    return win.raw.claimForGpu(dev.raw);
}

/// Releases `win` from `dev`.
pub fn releaseWindow(dev: Device, win: window.Window) void {
    win.raw.releaseFromGpu(dev.raw);
}

/// Creates an SDL3 GPU device (SPIR-V/MSL) with explicit options without
/// requiring a window. Assumes `initSdlCore` has been called.
pub fn createGpuDeviceWithOptions(opts: DeviceOptions) !Device {
    std.debug.assert(
        (sdl.wasInit(sdl.init_flags.video) & sdl.init_flags.video) != 0,
    );
    const shader_flags = sdl.gpu.ShaderFormat.spirv | sdl.gpu.ShaderFormat.msl;
    const raw = sdl.gpu.Device.createWithOptions(
        shader_flags,
        opts.debug,
        opts.low_power,
    ) orelse {
        logInitErr("SDL_CreateGPUDevice Error: {s}", .{sdl.getError()});
        return error.DeviceCreationFailed;
    };
    return .fromSdl(raw);
}

/// Creates an SDL3 GPU device (SPIR-V/MSL) without requiring a window.
/// Assumes `initSdlCore` has been called.
pub fn createGpuDevice(debug_mode: bool) !Device {
    std.debug.assert(
        (sdl.wasInit(sdl.init_flags.video) & sdl.init_flags.video) != 0,
    );
    const shader_flags = sdl.gpu.ShaderFormat.spirv | sdl.gpu.ShaderFormat.msl;
    const raw = sdl.gpu.Device.create(shader_flags, debug_mode) orelse {
        logInitErr("SDL_CreateGPUDevice Error: {s}", .{sdl.getError()});
        return error.DeviceCreationFailed;
    };
    return .fromSdl(raw);
}

fn createShaderFromFormat(
    dev: sdl.gpu.Device,
    shader_formats: u32,
    stage: sdl.gpu.ShaderStage,
    spv: []const u8,
    msl: []const u8,
    num_samplers: u32,
    num_uniform_buffers: u32,
) !sdl.gpu.Shader {
    const is_spirv = (shader_formats & sdl.gpu.ShaderFormat.spirv) != 0;
    const is_msl = (shader_formats & sdl.gpu.ShaderFormat.msl) != 0;

    if (!is_spirv and !is_msl) {
        std.log.err(
            "No supported shader format for stage {} (formats mask: {X})",
            .{ stage, shader_formats },
        );
        return error.UnsupportedShaderFormat;
    }

    const code = if (is_spirv) spv else msl;
    const fmt =
        if (is_spirv) sdl.gpu.ShaderFormat.spirv else sdl.gpu.ShaderFormat.msl;
    const entry = if (is_spirv) "main" else "main0";

    const info: sdl.gpu.ShaderCreateInfo = .{
        .code = code,
        .entrypoint = entry,
        .format = fmt,
        .stage = stage,
        .num_samplers = num_samplers,
        .num_storage_buffers = 0,
        .num_storage_textures = 0,
        .num_uniform_buffers = num_uniform_buffers,
        .props = 0,
    };

    return dev.createShader(&info) orelse {
        std.log.err(
            "Failed to create shader for stage {}: {s}",
            .{ stage, sdl.getError() },
        );
        return error.ShaderCreationFailed;
    };
}

fn makeReplaceColorTargets(
    target_format: sdl.gpu.TextureFormat,
) [1]sdl.gpu.ColorTargetDescription {
    return .{.{
        .format = target_format,
        .blend_state = .{
            .src_color_blendfactor = .one,
            .dst_color_blendfactor = .zero,
            .color_blend_op = .add,
            .src_alpha_blendfactor = .one,
            .dst_alpha_blendfactor = .zero,
            .alpha_blend_op = .add,
            .color_write_mask = sdl.gpu.ColorComponent.r |
                sdl.gpu.ColorComponent.g |
                sdl.gpu.ColorComponent.b |
                sdl.gpu.ColorComponent.a,
            .enable_blend = false,
            .enable_color_write_mask = true,
        },
    }};
}

fn makeAlphaBlendColorTargets(
    target_format: sdl.gpu.TextureFormat,
) [1]sdl.gpu.ColorTargetDescription {
    return .{.{
        .format = target_format,
        .blend_state = .{
            .src_color_blendfactor = .src_alpha,
            .dst_color_blendfactor = .one_minus_src_alpha,
            .color_blend_op = .add,
            .src_alpha_blendfactor = .one,
            .dst_alpha_blendfactor = .one_minus_src_alpha,
            .alpha_blend_op = .add,
            .color_write_mask = sdl.gpu.ColorComponent.r |
                sdl.gpu.ColorComponent.g |
                sdl.gpu.ColorComponent.b |
                sdl.gpu.ColorComponent.a,
            .enable_blend = true,
            .enable_color_write_mask = true,
        },
    }};
}

fn makeQuadPipelineInfo(
    vertex_shader: sdl.gpu.Shader,
    fragment_shader: sdl.gpu.Shader,
    color_targets: *const [1]sdl.gpu.ColorTargetDescription,
) sdl.gpu.GraphicsPipelineCreateInfo {
    return .{
        .vertex_shader = vertex_shader,
        .fragment_shader = fragment_shader,
        .vertex_input_state = .{
            .vertex_attributes = &quad_vertex_attribs,
            .vertex_buffer_descriptions = &quad_vertex_buf_descs,
        },
        .primitive_type = .triangle_list,
        .rasterizer_state = .{
            .fill_mode = .fill,
            .cull_mode = .none,
            .front_face = .counter_clockwise,
        },
        .multisample_state = .{
            .sample_count = .count_1,
        },
        .depth_stencil_state = .{
            .compare_op = .never,
        },
        .target_info = .{
            .color_target_descriptions = color_targets,
        },
        .props = 0,
    };
}

/// Creates core GPU pipelines, samplers, primary font, and static buffers.
/// Targets either a GPU-claimed window swapchain format or headless offscreen
/// rendering (`.rgba8_unorm`). Heavy optional resources (`image_pipeline`,
/// RGB24 compute unpack, blur pipelines, and CJK fallback font) are
/// initialized lazily on first demand to minimize cold-start latency.
pub fn initGpuResources(
    io: std.Io,
    dev_handle: Device,
    target: ResourceTarget,
    initial_dpi_scale: f32,
) !RenderResources {
    const dev = dev_handle.raw;
    const target_format = switch (target) {
        .window => |win| win.raw.getSwapchainTextureFormat(dev),
        .headless => sdl.gpu.TextureFormat.rgba8_unorm,
    };

    // Load primary UI font from memory (CJK fallback `unifont_jp.otf` is
    // attached lazily on first non-ASCII glyph demand).
    const initial_font_size = 20.0 * initial_dpi_scale;
    const roboto_font_bytes = @embedFile("resources/Roboto-Regular.ttf");
    const font = sdl.Font.openConstMem(
        roboto_font_bytes,
        initial_font_size,
    ) orelse {
        std.log.err("TTF_OpenFontIO Error: {s}", .{sdl.getError()});
        return error.TTFOpenFontFailed;
    };
    errdefer font.close();

    const fonts = [1]?sdl.Font{font};

    // Compile lightweight UI/blit shaders (`image.frag` and `unpack_rgb` are
    // compiled lazily on first demand).
    const vert_code_spv = @embedFile("shaders/vert.spv");
    const vert_code_msl = @embedFile("shaders/vert.msl");
    const blit_frag_code_spv = @embedFile("shaders/blit.frag.spv");
    const blit_frag_code_msl = @embedFile("shaders/blit.frag.msl");

    const shader_formats = dev.getShaderFormats();

    const vert_shader = try createShaderFromFormat(
        dev,
        shader_formats,
        .vertex,
        vert_code_spv,
        vert_code_msl,
        0,
        0,
    );
    defer dev.releaseShader(vert_shader);

    const blit_frag_shader = try createShaderFromFormat(
        dev,
        shader_formats,
        .fragment,
        blit_frag_code_spv,
        blit_frag_code_msl,
        1,
        0,
    );
    defer dev.releaseShader(blit_frag_shader);

    // Create sampler
    const sampler_info: sdl.gpu.SamplerCreateInfo = .{
        .min_filter = .linear,
        .mag_filter = .linear,
        .mipmap_mode = .linear,
        .address_mode_u = .clamp_to_edge,
        .address_mode_v = .clamp_to_edge,
        .address_mode_w = .clamp_to_edge,
        .mip_lod_bias = 0.0,
        .max_anisotropy = 1.0,
        .compare_op = .never,
        .min_lod = 0.0,
        .max_lod = 1000.0,
        .props = 0,
    };
    const sampler = dev.createSampler(&sampler_info) orelse {
        std.log.err("Failed to create GPU sampler: {s}", .{sdl.getError()});
        return error.SamplerCreationFailed;
    };
    errdefer dev.releaseSampler(sampler);

    // Create 1x1 white texture
    const texture_info: sdl.gpu.TextureCreateInfo = .{
        .type = .type_2d,
        .format = .rgba8_unorm,
        .usage = sdl.gpu.TextureUsage.sampler |
            sdl.gpu.TextureUsage.color_target,
        .width = 1,
        .height = 1,
        .layer_count_or_depth = 1,
        .num_levels = 1,
        .sample_count = .count_1,
        .props = 0,
    };
    const white_texture = dev.createTexture(&texture_info) orelse {
        std.log.err("Failed to create white texture: {s}", .{sdl.getError()});
        return error.TextureCreationFailed;
    };
    errdefer dev.releaseTexture(white_texture);

    // Create textured-quad blit Graphics Pipeline (glyphs, fast image blit)
    const color_targets = makeAlphaBlendColorTargets(target_format);
    const blit_pipeline_info = makeQuadPipelineInfo(
        vert_shader,
        blit_frag_shader,
        &color_targets,
    );
    const blit_pipeline = dev.createPipeline(&blit_pipeline_info) orelse {
        std.log.err(
            "Failed to create blit graphics pipeline: {s}",
            .{sdl.getError()},
        );
        return error.PipelineCreationFailed;
    };
    errdefer dev.releasePipeline(blit_pipeline);

    // Create R8 glyph atlas Graphics Pipeline
    const glyph_frag_spv = @embedFile("shaders/glyph.frag.spv");
    const glyph_frag_msl = @embedFile("shaders/glyph.frag.msl");
    const glyph_frag = try createShaderFromFormat(
        dev,
        shader_formats,
        .fragment,
        glyph_frag_spv,
        glyph_frag_msl,
        1,
        0,
    );
    defer dev.releaseShader(glyph_frag);

    const glyph_pipeline_info = makeQuadPipelineInfo(
        vert_shader,
        glyph_frag,
        &color_targets,
    );
    const glyph_pipeline = dev.createPipeline(&glyph_pipeline_info) orelse {
        std.log.err(
            "Failed to create glyph graphics pipeline: {s}",
            .{sdl.getError()},
        );
        return error.PipelineCreationFailed;
    };
    errdefer dev.releasePipeline(glyph_pipeline);

    // Create instanced SDF UI Graphics Pipeline
    const sdf_vert_spv = @embedFile("shaders/sdf.vert.spv");
    const sdf_vert_msl = @embedFile("shaders/sdf.vert.msl");
    const sdf_frag_spv = @embedFile("shaders/sdf.frag.spv");
    const sdf_frag_msl = @embedFile("shaders/sdf.frag.msl");

    const sdf_vert = try createShaderFromFormat(
        dev,
        shader_formats,
        .vertex,
        sdf_vert_spv,
        sdf_vert_msl,
        0,
        1,
    );
    defer dev.releaseShader(sdf_vert);

    const sdf_frag = try createShaderFromFormat(
        dev,
        shader_formats,
        .fragment,
        sdf_frag_spv,
        sdf_frag_msl,
        1,
        0,
    );
    defer dev.releaseShader(sdf_frag);

    var sdf_pipeline_info = makeQuadPipelineInfo(
        sdf_vert,
        sdf_frag,
        &color_targets,
    );
    sdf_pipeline_info.vertex_input_state = .{
        .vertex_attributes = &sdf_vertex_attribs,
        .vertex_buffer_descriptions = &sdf_vertex_buf_descs,
    };
    const sdf_pipeline = dev.createPipeline(&sdf_pipeline_info) orelse {
        std.log.err(
            "Failed to create SDF graphics pipeline: {s}",
            .{sdl.getError()},
        );
        return error.PipelineCreationFailed;
    };
    errdefer dev.releasePipeline(sdf_pipeline);

    // Create static 6-vertex buffer for fullscreen passes
    const fullscreen_vertex_buffer = dev.createBuffer(&sdl.gpu.BufferCreateInfo{
        .usage = sdl.gpu.BufferUsage.vertex,
        .size = @intCast(StaticInitPayload.verts_size),
        .props = 0,
    }) orelse return error.GPUVertexBufferCreationFailed;
    errdefer dev.releaseBuffer(fullscreen_vertex_buffer);

    // Upload static 1x1 white pixel texture and 6-vertex fullscreen quad in
    // a single copy pass
    {
        const transfer_buf =
            dev.createTransferBuffer(&sdl.gpu.TransferBufferCreateInfo{
                .usage = .upload,
                .size = @intCast(@sizeOf(StaticInitPayload)),
                .props = 0,
            }) orelse return error.TransferBufferCreationFailed;
        defer dev.releaseTransferBuffer(transfer_buf);

        const mapped: *StaticInitPayload = @ptrCast(@alignCast(
            dev.mapTransferBuffer(transfer_buf, false) orelse
                return error.MapFailed,
        ));
        mapped.* = .{};
        dev.unmapTransferBuffer(transfer_buf);

        const cmd_buf_wrapper = dev.acquireCommandBuffer() orelse
            return error.CommandBufferAcquisitionFailed;
        const copy_pass = cmd_buf_wrapper.beginCopyPass() orelse {
            _ = cmd_buf_wrapper.cancel();
            return error.CopyPassCreationFailed;
        };
        copy_pass.uploadToTexture(&sdl.gpu.TextureTransferInfo{
            .transfer_buffer = transfer_buf,
            .offset = StaticInitPayload.pixel_offset,
            .pixels_per_row = 1,
            .rows_per_layer = 1,
        }, &sdl.gpu.TextureRegion{
            .texture = white_texture,
            .w = 1,
            .h = 1,
            .d = 1,
        }, false);
        copy_pass.uploadToBuffer(&sdl.gpu.TransferBufferLocation{
            .transfer_buffer = transfer_buf,
            .offset = StaticInitPayload.verts_offset,
        }, &sdl.gpu.BufferRegion{
            .buffer = fullscreen_vertex_buffer,
            .offset = 0,
            .size = @intCast(StaticInitPayload.verts_size),
        }, false);
        copy_pass.end();
        _ = cmd_buf_wrapper.submit();
    }

    return .{
        .io = io,
        .device = dev,
        .swapchain_format = target_format,
        .image_pipeline = .uninitialized,
        .blit_pipeline = blit_pipeline,
        .glyph_pipeline = glyph_pipeline,
        .sdf_pipeline = sdf_pipeline,
        .blur = .uninitialized,
        .fullscreen_vertex_buffer = fullscreen_vertex_buffer,
        .unpack_compute_pipeline = .uninitialized,
        .sampler = sampler,
        .white_texture = white_texture,
        .fonts = fonts,
    };
}

test "BlurResources tagged union lifecycle and failure latching" {
    initSdlCore(true) catch return error.SkipZigTest;
    defer quitSdlCore();

    const dev = (createGpuDevice(false) catch return error.SkipZigTest).toSdl();
    defer dev.destroy();

    var blur: BlurResources = .uninitialized;
    defer blur.reset(dev);

    switch (blur) {
        .uninitialized => {},
        .pipelines_ready, .initialized, .failed => {
            return error.TestExpectedUninitialized;
        },
    }
    try std.testing.expect(blur.getBlurTexture() == null);

    // Zero dimensions short-circuit without allocating pipelines or textures.
    blur.ensure(dev, .{ .w = 0, .h = 0 }, .rgba8_unorm);
    switch (blur) {
        .uninitialized => {},
        .pipelines_ready, .initialized, .failed => {
            return error.TestExpectedUninitialized;
        },
    }

    // First valid ensure compiles pipelines and allocates offscreen textures.
    blur.ensure(dev, .{ .w = 800, .h = 600 }, .rgba8_unorm);
    const initial_init = switch (blur) {
        .initialized => |init_res| init_res,
        .uninitialized, .pipelines_ready, .failed => {
            return error.TestExpectedInitialized;
        },
    };
    try std.testing.expect(
        initial_init.textures.matches(.{ .w = 800, .h = 600 }, .rgba8_unorm),
    );
    try std.testing.expect(
        !initial_init.textures.matches(.{ .w = 1024, .h = 768 }, .rgba8_unorm),
    );
    try std.testing.expectEqual(
        PositiveDimsU32{ .w = 400, .h = 300 },
        initial_init.textures.half_dims,
    );
    try std.testing.expectEqual(
        PositiveDimsU32{ .w = 200, .h = 150 },
        initial_init.textures.down_dims,
    );
    const initial_blur_tex = blur.getBlurTexture() orelse
        return error.TestExpectedBlurTexture;
    try std.testing.expect(initial_init.textures.blur.eql(initial_blur_tex));

    // Calling ensure with matching dimensions and format is a no-op.
    blur.ensure(dev, .{ .w = 800, .h = 600 }, .rgba8_unorm);
    const same_blur_tex = blur.getBlurTexture() orelse
        return error.TestExpectedBlurTexture;
    try std.testing.expect(initial_blur_tex.eql(same_blur_tex));

    // Resizing reallocates textures while retaining compiled pipelines.
    blur.ensure(dev, .{ .w = 1024, .h = 768 }, .rgba8_unorm);
    const resized_init = switch (blur) {
        .initialized => |init_res| init_res,
        .uninitialized, .pipelines_ready, .failed => {
            return error.TestExpectedInitialized;
        },
    };
    try std.testing.expect(
        initial_init.pipelines.down.eql(resized_init.pipelines.down),
    );
    try std.testing.expect(
        initial_init.pipelines.up.eql(resized_init.pipelines.up),
    );
    try std.testing.expect(
        resized_init.textures.matches(.{ .w = 1024, .h = 768 }, .rgba8_unorm),
    );
    try std.testing.expectEqual(
        PositiveDimsU32{ .w = 512, .h = 384 },
        resized_init.textures.half_dims,
    );
    try std.testing.expectEqual(
        PositiveDimsU32{ .w = 256, .h = 192 },
        resized_init.textures.down_dims,
    );

    // releaseTextures transitions .initialized -> .pipelines_ready and keeps
    // warm pipelines alive; a second releaseTextures returns false.
    try std.testing.expect(blur.releaseTextures(dev));
    const warm_pipes = switch (blur) {
        .pipelines_ready => |pipes| pipes,
        .uninitialized, .initialized, .failed => {
            return error.TestExpectedPipelinesReady;
        },
    };
    try std.testing.expect(initial_init.pipelines.down.eql(warm_pipes.down));
    try std.testing.expect(initial_init.pipelines.up.eql(warm_pipes.up));
    try std.testing.expect(blur.getBlurTexture() == null);
    try std.testing.expect(!blur.releaseTextures(dev));

    // Re-ensuring from .pipelines_ready reuses the warm pipelines.
    blur.ensure(dev, .{ .w = 640, .h = 480 }, .rgba8_unorm);
    const reinit = switch (blur) {
        .initialized => |init_res| init_res,
        .uninitialized, .pipelines_ready, .failed => {
            return error.TestExpectedInitialized;
        },
    };
    try std.testing.expect(warm_pipes.down.eql(reinit.pipelines.down));
    try std.testing.expect(warm_pipes.up.eql(reinit.pipelines.up));
    try std.testing.expect(
        reinit.textures.matches(.{ .w = 640, .h = 480 }, .rgba8_unorm),
    );

    // Explicit deinit releases textures and pipelines back to .uninitialized.
    blur.reset(dev);
    switch (blur) {
        .uninitialized => {},
        .pipelines_ready, .initialized, .failed => {
            return error.TestExpectedUninitialized;
        },
    }

    // Transition to .failed latches failure and denies texture allocation.
    blur = .failed;
    try std.testing.expect(blur.getBlurTexture() == null);
    blur.ensure(dev, .{ .w = 800, .h = 600 }, .rgba8_unorm);
    switch (blur) {
        .failed => {},
        .uninitialized, .pipelines_ready, .initialized => {
            return error.TestExpectedFailed;
        },
    }

    // Deinit on .failed resets back to .uninitialized cleanly.
    blur.reset(dev);
    switch (blur) {
        .uninitialized => {},
        .pipelines_ready, .initialized, .failed => {
            return error.TestExpectedUninitialized;
        },
    }
}

test "StaticInitPayload packs fullscreen quad and 4-byte aligned white pixel" {
    const payload: StaticInitPayload = .{};
    try std.testing.expectEqual(@as(usize, 0), StaticInitPayload.verts_offset);
    try std.testing.expectEqual(
        @as(usize, 6 * @sizeOf(geometry.Vertex)),
        StaticInitPayload.verts_size,
    );
    try std.testing.expectEqual(
        @as(usize, 120),
        StaticInitPayload.pixel_offset,
    );
    try std.testing.expectEqual(
        @as(usize, 0),
        StaticInitPayload.pixel_offset % 4,
    );
    try std.testing.expectEqual(@as(usize, 124), @sizeOf(StaticInitPayload));
    try std.testing.expectEqualSlices(
        u8,
        &.{ 255, 255, 255, 255 },
        &payload.white_pixel,
    );
    try std.testing.expectEqual(@as(usize, 6), payload.fullscreen_verts.len);
}

test "RenderResources.snapshotMetrics combines pass and atlas telemetry" {
    initSdlCore(true) catch return error.SkipZigTest;
    defer quitSdlCore();

    const dev = (createGpuDevice(false) catch return error.SkipZigTest).toSdl();
    defer dev.destroy();

    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var gpu_res = try initGpuResources(io, .fromSdl(dev), .headless, 1.0);
    defer gpu_res.deinit(allocator);

    gpu_res.metrics.last_ui_vertex_count = 360;
    gpu_res.metrics.last_ui_batch_count = 6;
    gpu_res.text_cache.packer.cur_x = 128;
    gpu_res.text_cache.packer.cur_y = 64;
    gpu_res.text_cache.page_count = 1;

    const snap = gpu_res.snapshotMetrics();
    try std.testing.expectEqual(@as(usize, 360), snap.last_ui_vertex_count);
    try std.testing.expectEqual(@as(usize, 6), snap.last_ui_batch_count);
    try std.testing.expectEqual(@as(u32, 128), snap.atlas_shelf_x);
    try std.testing.expectEqual(@as(u32, 64), snap.atlas_shelf_y);
    try std.testing.expectEqual(
        gpu_res.text_cache.usedHeight(),
        snap.atlas_used_h,
    );
    try std.testing.expectEqual(@as(usize, 1), snap.atlas_page_count);

    // First call releases text_cache (page_count == 1) and resets metrics.
    try std.testing.expect(gpu_res.releaseTransientResources(allocator));
    const reset_snap = gpu_res.snapshotMetrics();
    try std.testing.expectEqual(
        @as(usize, 0),
        reset_snap.last_ui_vertex_count,
    );
    try std.testing.expectEqual(@as(usize, 0), reset_snap.last_ui_batch_count);

    // Subsequent call with only metrics populated must return false while
    // still resetting metrics.
    gpu_res.metrics.last_ui_vertex_count = 42;
    gpu_res.metrics.last_ui_batch_count = 3;
    try std.testing.expect(!gpu_res.releaseTransientResources(allocator));
    const second_snap = gpu_res.snapshotMetrics();
    try std.testing.expectEqual(
        @as(usize, 0),
        second_snap.last_ui_vertex_count,
    );
    try std.testing.expectEqual(
        @as(usize, 0),
        second_snap.last_ui_batch_count,
    );
}

test "isHeadlessVideoDriverSpec accepts only headless driver lists" {
    try std.testing.expect(isHeadlessVideoDriverSpec("offscreen"));
    try std.testing.expect(isHeadlessVideoDriverSpec("dummy"));
    try std.testing.expect(isHeadlessVideoDriverSpec("offscreen,dummy"));
    try std.testing.expect(isHeadlessVideoDriverSpec("dummy,offscreen"));
    try std.testing.expect(!isHeadlessVideoDriverSpec(""));
    try std.testing.expect(!isHeadlessVideoDriverSpec(","));
    try std.testing.expect(!isHeadlessVideoDriverSpec("offscreen,"));
    try std.testing.expect(!isHeadlessVideoDriverSpec("wayland"));
    try std.testing.expect(!isHeadlessVideoDriverSpec("x11"));
    try std.testing.expect(!isHeadlessVideoDriverSpec("wayland,offscreen"));
    try std.testing.expect(!isHeadlessVideoDriverSpec("offscreen,wayland"));
}

test "configureHeadlessVideoDriver overrides windowed hints but keeps dummy" {
    if (builtin.os.tag == .macos or builtin.os.tag == .windows) {
        return error.SkipZigTest;
    }
    defer _ = sdl.hint.reset("SDL_VIDEO_DRIVER");

    // Simulate an exported desktop env var (`SDL_VIDEODRIVER=wayland`), which
    // SDL3 registers at `.override` priority.
    try std.testing.expect(
        sdl.hint.setWithPriority("SDL_VIDEO_DRIVER", "wayland", .override),
    );
    try std.testing.expect(configureHeadlessVideoDriver());
    try std.testing.expectEqualStrings(
        "offscreen",
        sdl.hint.get("SDL_VIDEO_DRIVER").?,
    );

    try std.testing.expect(
        sdl.hint.setWithPriority("SDL_VIDEO_DRIVER", "wayland,x11", .override),
    );
    try std.testing.expect(configureHeadlessVideoDriver());
    try std.testing.expectEqualStrings(
        "offscreen",
        sdl.hint.get("SDL_VIDEO_DRIVER").?,
    );

    // Preserve explicit headless driver requests (e.g. Nix/CI dummy tests).
    try std.testing.expect(
        sdl.hint.setWithPriority("SDL_VIDEO_DRIVER", "dummy", .override),
    );
    try std.testing.expect(!configureHeadlessVideoDriver());
    try std.testing.expectEqualStrings(
        "dummy",
        sdl.hint.get("SDL_VIDEO_DRIVER").?,
    );

    try std.testing.expect(
        sdl.hint.setWithPriority(
            "SDL_VIDEO_DRIVER",
            "offscreen,dummy",
            .override,
        ),
    );
    try std.testing.expect(!configureHeadlessVideoDriver());
    try std.testing.expectEqualStrings(
        "offscreen,dummy",
        sdl.hint.get("SDL_VIDEO_DRIVER").?,
    );
}

test "TextCache.acquireGlyphUpload sub-allocates, cycles per frame, and grows" {
    initSdlCore(true) catch return error.SkipZigTest;
    defer quitSdlCore();

    const dev = (createGpuDevice(true) catch return error.SkipZigTest).toSdl();
    defer dev.destroy();

    const alloc = std.testing.allocator;
    var cache: TextCache = .{};
    defer cache.deinit(alloc, dev);

    var temp_bufs: std.ArrayList(sdl.gpu.TransferBuffer) = .empty;
    defer {
        for (temp_bufs.items) |tb| dev.releaseTransferBuffer(tb);
        temp_bufs.deinit(alloc);
    }

    // Frame 1: first upload allocates initial buffer (cycle = false)
    cache.beginFrameGlyphUploads();
    const s1 = cache.acquireGlyphUpload(dev, 13, alloc, &temp_bufs).?;
    try std.testing.expectEqual(@as(usize, 0), s1.offset);
    try std.testing.expect(!s1.cycle);
    try std.testing.expectEqual(@as(usize, 0), temp_bufs.items.len);

    // Same frame: second upload reuses buffer at 4-byte aligned offset (16)
    const s2 = cache.acquireGlyphUpload(dev, 20, alloc, &temp_bufs).?;
    try std.testing.expectEqual(s1.buffer, s2.buffer);
    try std.testing.expectEqual(@as(usize, 16), s2.offset);
    try std.testing.expect(!s2.cycle);

    // Frame 2: reset offset -> first upload cycles existing buffer
    cache.beginFrameGlyphUploads();
    const s3 = cache.acquireGlyphUpload(dev, 32, alloc, &temp_bufs).?;
    try std.testing.expectEqual(s1.buffer, s3.buffer);
    try std.testing.expectEqual(@as(usize, 0), s3.offset);
    try std.testing.expect(s3.cycle);

    // Overflow past initial_glyph_staging_bytes defers old buffer to temp_bufs
    const s4 = cache.acquireGlyphUpload(
        dev,
        text_cache.initial_glyph_staging_bytes,
        alloc,
        &temp_bufs,
    ).?;
    try std.testing.expectEqual(@as(usize, 0), s4.offset);
    try std.testing.expect(!s4.cycle);
    try std.testing.expectEqual(@as(usize, 1), temp_bufs.items.len);
    try std.testing.expectEqual(s1.buffer, temp_bufs.items[0]);
}
