//! Pure Data-Driven Intent Schema Definition
//!
//! Defines high-level application intents, scaling modes, palette modes,
//! and command payloads without depending on UI, hardware, or state structs.

const std = @import("std");

pub const actions = @import("actions.zig");
pub const keys = @import("keys.zig");
pub const types = @import("types.zig");

pub const ActivePaletteMode = types.ActivePaletteMode;
pub const AdjustIntent = types.AdjustIntent;
pub const AppIntent = types.AppIntent;
pub const CliOption = actions.CliOption;
pub const CliTarget = actions.CliTarget;
pub const DisplayKind = types.DisplayKind;
pub const EditDomain = types.EditDomain;
pub const EditParam = types.EditParam;
pub const filter_modes_string = types.filter_modes_string;
pub const FlagToken = actions.FlagToken;
pub const formatEditParamValue = types.formatEditParamValue;
pub const formatEditParamValueAlloc = types.formatEditParamValueAlloc;
pub const fromSlug = types.fromSlug;
pub const getSpec = types.getSpec;
pub const IpcCommandDesc = actions.IpcCommandDesc;
pub const Key = keys.Key;
pub const KeyboardShortcut = keys.KeyboardShortcut;
pub const KeyModifiers = keys.KeyModifiers;
pub const max_edit_value_len = types.max_edit_value_len;
pub const OpenPathTarget = types.OpenPathTarget;
pub const OptionId = actions.OptionId;
pub const PaletteMode = types.PaletteMode;
pub const ParamSpec = types.ParamSpec;
pub const PromptKind = types.PromptKind;
pub const scale_modes_string = types.scale_modes_string;
pub const specs = types.specs;
pub const StepDirection = types.StepDirection;
pub const TextureScaleMode = types.TextureScaleMode;
pub const ZoomPreset = types.ZoomPreset;

test {
    _ = actions;
    _ = keys;
    _ = types;
}
