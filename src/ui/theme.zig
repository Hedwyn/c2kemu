//! Look of the UI: fonts, colors and metrics. Black surfaces with an orange accent,
//! matching the documentation site. `apply` is called once, after the ImGui context exists.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const zgui = @import("zgui");

const inter = @embedFile("fonts/InterVariable.ttf");
const mono_regular = @embedFile("fonts/JetBrainsMono-Regular.ttf");
const mono_bold = @embedFile("fonts/JetBrainsMono-Bold.ttf");

pub const font_size: f32 = 15;
pub const mono_size: f32 = 14;

pub const Color = [4]f32;

fn rgb(comptime hex: u24) Color {
    return rgba(hex, 1);
}

fn rgba(comptime hex: u24, alpha: f32) Color {
    return .{
        @as(f32, @floatFromInt((hex >> 16) & 0xff)) / 255.0,
        @as(f32, @floatFromInt((hex >> 8) & 0xff)) / 255.0,
        @as(f32, @floatFromInt(hex & 0xff)) / 255.0,
        alpha,
    };
}

/// Palette, shared with custom drawing (plots, source gutter, status colors).
pub const palette = struct {
    pub const base = rgb(0x0b0c10);
    pub const surface = rgb(0x111318);
    pub const raised = rgb(0x1a1d27);
    pub const raised_hover = rgb(0x232734);
    pub const border = rgb(0x252932);
    pub const text = rgb(0xe6e8ee);
    pub const text_dim = rgb(0x8b92a3);
    pub const text_disabled = rgb(0x4d5262);
    pub const accent = rgb(0xffa724);
    pub const accent_hover = rgb(0xffb94d);
    pub const accent_active = rgb(0xe08a00);
    pub const accent_soft = rgba(0xffa724, 0.16);
    pub const accent_ink = rgb(0x1a1000);
    pub const running = rgb(0x4ade80);
    pub const halted = rgb(0xffa724);
    pub const fault = rgb(0xf87171);
    pub const info = rgb(0x7da2f0);
};

/// Monospace font for source, memory and numeric columns: push with `zgui.pushFont(theme.mono(), theme.mono_size)`.
var mono_font: ?zgui.Font = null;
var mono_bold_font: ?zgui.Font = null;

pub fn mono() ?zgui.Font {
    return mono_font;
}

pub fn monoBold() ?zgui.Font {
    return mono_bold_font;
}

fn addFont(data: []const u8, size: f32) zgui.Font {
    var config = zgui.FontConfig.init();
    // The data is embedded in the binary: the atlas must not free it.
    config.font_data_owned_by_atlas = false;
    return zgui.io.addFontFromMemoryWithConfig(data, size, config, null);
}

pub fn apply() void {
    const sans = addFont(inter, font_size);
    mono_font = addFont(mono_regular, mono_size);
    mono_bold_font = addFont(mono_bold, mono_size);
    zgui.io.setDefaultFont(sans);

    const style = zgui.getStyle();
    style.window_padding = .{ 12, 10 };
    style.frame_padding = .{ 10, 5 };
    style.item_spacing = .{ 8, 7 };
    style.item_inner_spacing = .{ 6, 4 };
    style.cell_padding = .{ 8, 4 };
    style.indent_spacing = 16;
    style.scrollbar_size = 10;
    style.grab_min_size = 10;
    style.window_border_size = 0;
    style.child_border_size = 1;
    style.popup_border_size = 1;
    style.frame_border_size = 0;
    style.tab_border_size = 0;
    style.tab_bar_border_size = 1;
    style.tab_bar_overline_size = 2;
    style.window_rounding = 0;
    style.child_rounding = 6;
    style.popup_rounding = 8;
    style.frame_rounding = 6;
    style.scrollbar_rounding = 6;
    style.grab_rounding = 6;
    style.tab_rounding = 5;
    style.window_title_align = .{ 0, 0.5 };

    const p = palette;
    const set = struct {
        fn color(s: *zgui.Style, index: zgui.StyleCol, value: Color) void {
            s.setColor(index, value);
        }
    }.color;
    set(style, .text, p.text);
    set(style, .text_disabled, p.text_disabled);
    set(style, .window_bg, p.surface);
    set(style, .child_bg, p.base);
    set(style, .popup_bg, p.raised);
    set(style, .border, p.border);
    set(style, .border_shadow, .{ 0, 0, 0, 0 });
    set(style, .frame_bg, p.base);
    set(style, .frame_bg_hovered, p.raised);
    set(style, .frame_bg_active, p.raised_hover);
    set(style, .title_bg, p.base);
    set(style, .title_bg_active, p.base);
    set(style, .title_bg_collapsed, p.base);
    set(style, .menu_bar_bg, p.surface);
    set(style, .scrollbar_bg, .{ 0, 0, 0, 0 });
    set(style, .scrollbar_grab, p.border);
    set(style, .scrollbar_grab_hovered, p.text_disabled);
    set(style, .scrollbar_grab_active, p.text_dim);
    set(style, .check_mark, p.accent);
    set(style, .slider_grab, p.accent);
    set(style, .slider_grab_active, p.accent_hover);
    set(style, .button, p.raised);
    set(style, .button_hovered, p.raised_hover);
    set(style, .button_active, p.accent_soft);
    set(style, .header, p.accent_soft);
    set(style, .header_hovered, rgba(0xffa724, 0.10));
    set(style, .header_active, rgba(0xffa724, 0.24));
    set(style, .separator, p.border);
    set(style, .separator_hovered, p.accent);
    set(style, .separator_active, p.accent_hover);
    set(style, .resize_grip, .{ 0, 0, 0, 0 });
    set(style, .resize_grip_hovered, p.accent_soft);
    set(style, .resize_grip_active, p.accent);
    set(style, .input_text_cursor, p.accent);
    set(style, .tab, p.surface);
    set(style, .tab_hovered, p.raised);
    set(style, .tab_selected, p.raised);
    set(style, .tab_selected_overline, p.accent);
    set(style, .tab_dimmed, p.surface);
    set(style, .tab_dimmed_selected, p.raised);
    set(style, .tab_dimmed_selected_overline, p.border);
    set(style, .plot_lines, p.accent);
    set(style, .plot_lines_hovered, p.accent_hover);
    set(style, .plot_histogram, p.accent);
    set(style, .plot_histogram_hovered, p.accent_hover);
    set(style, .table_header_bg, p.surface);
    set(style, .table_border_strong, p.border);
    set(style, .table_border_light, rgba(0x252932, 0.6));
    set(style, .table_row_bg, .{ 0, 0, 0, 0 });
    set(style, .table_row_bg_alt, rgba(0xffffff, 0.02));
    set(style, .text_link, p.accent);
    set(style, .text_selected_bg, rgba(0xffa724, 0.30));
    set(style, .drag_drop_target, p.accent);
    set(style, .nav_cursor, p.accent);
    set(style, .modal_window_dim_bg, rgba(0x000000, 0.6));
}

/// Primary action button (filled orange). Pair with `endPrimary`.
pub fn beginPrimary() void {
    zgui.pushStyleColor4f(.{ .idx = .button, .c = palette.accent });
    zgui.pushStyleColor4f(.{ .idx = .button_hovered, .c = palette.accent_hover });
    zgui.pushStyleColor4f(.{ .idx = .button_active, .c = palette.accent_active });
    zgui.pushStyleColor4f(.{ .idx = .text, .c = palette.accent_ink });
}

pub fn endPrimary() void {
    zgui.popStyleColor(.{ .count = 4 });
}
