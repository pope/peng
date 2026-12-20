//! Internal headless GPU test fixture for unit tests.

const builtin = @import("builtin");
const graphics = @import("graphics.zig");

/// Headless SDL3 + GPU device fixture for unit tests requiring real
/// `gpu.Texture` handles without forging pointers.
pub const TestGpu = struct {
    dev: graphics.Device,

    /// Initializes headless SDL core and creates a real GPU device, returning
    /// `error.SkipZigTest` when no GPU backend is available (e.g. `dummy`).
    pub fn init() !TestGpu {
        if (!builtin.is_test) {
            @compileError("TestGpu is only available in unit tests");
        }
        graphics.initSdlCore(true) catch return error.SkipZigTest;
        errdefer graphics.quitSdlCore();

        const dev = graphics.createGpuDevice(false) catch
            return error.SkipZigTest;
        return .{ .dev = dev };
    }

    /// Destroys the GPU device and shuts down headless SDL core.
    pub fn deinit(self: TestGpu) void {
        self.dev.destroy();
        graphics.quitSdlCore();
    }

    /// Allocates a real 1x1 sampler GPU texture on this device.
    pub fn createTexture(self: TestGpu) !graphics.Texture {
        const raw = self.dev.raw.createTexture(&.{
            .width = 1,
            .height = 1,
        }) orelse return error.TextureCreationFailed;
        return .fromSdl(raw);
    }
};
