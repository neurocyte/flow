const std = @import("std");
const TrueType = @import("TrueType");
const XY = @import("xy").XY;
pub const font_finder = @import("font_finder");
const fallback_resolver = @import("fallback_resolver");
const flow_sprite = @import("flow_sprite");
const root = @import("soft_root").root;
const gui_config = @import("gui_config");
const SymbolRasterizer = @import("gui_config").SymbolRasterizer;
const glyph_constraint = @import("glyph_constraint");
const blit = @import("blit");

const Self = @This();

const nerd_font_data = @embedFile("nerd_font");

// Built-in default face and last-resort fallback.
pub const iosevka_light = @embedFile("iosevka_light");
pub const iosevka_medium = @embedFile("iosevka_medium");
pub const iosevka_extrabold = @embedFile("iosevka_extrabold");
pub const iosevka_light_italic = @embedFile("iosevka_light_italic");
pub const iosevka_medium_italic = @embedFile("iosevka_medium_italic");
pub const iosevka_extrabold_italic = @embedFile("iosevka_extrabold_italic");

pub fn embeddedDefault(weight: gui_config.BuiltinWeight, italic: bool) []const u8 {
    return switch (weight) {
        .light => if (italic) iosevka_light_italic else iosevka_light,
        .medium => if (italic) iosevka_medium_italic else iosevka_medium,
        .extrabold => if (italic) iosevka_extrabold_italic else iosevka_extrabold,
    };
}

/// Identifies the built-in faces in regular_path; must not collide with a real path.
pub fn embeddedDefaultTag(weight: gui_config.BuiltinWeight, italic: bool) []const u8 {
    return switch (weight) {
        inline else => |w| if (italic)
            "<embedded:iosevka-" ++ @tagName(w) ++ "-italic>"
        else
            "<embedded:iosevka-" ++ @tagName(w) ++ ">",
    };
}

fn unitsPerEm(tt: *const TrueType) u16 {
    const head = tt.table_offsets[@backingInt(TrueType.TableId.head)];
    return std.mem.readInt(u16, tt.ttf_bytes[head + 18 ..][0..2], .big);
}

const ttcf_tag: u32 = 0x74746366; // 'ttcf'

fn rdU16(d: []const u8, off: usize) ?u16 {
    if (off + 2 > d.len) return null;
    return std.mem.readInt(u16, d[off..][0..2], .big);
}
fn rdU32(d: []const u8, off: usize) ?u32 {
    if (off + 4 > d.len) return null;
    return std.mem.readInt(u32, d[off..][0..4], .big);
}
fn pad4(n: u32) u32 {
    return (n + 3) & ~@as(u32, 3);
}

/// TrueType.load() does no bounds-checking
fn isLoadableSfnt(data: []const u8) bool {
    if (data.len < 12) return false;
    switch (std.mem.readInt(u32, data[0..4], .big)) {
        0x00010000, // TrueType outlines
        0x74727565, // 'true'
        => {},
        // reject 'OTTO' (CFF), 'typ1', 'ttcf', WOFF, etc.
        else => return false,
    }
    const num_tables = std.mem.readInt(u16, data[4..6], .big);
    const dir_end = 12 + 16 * @as(usize, num_tables);
    if (dir_end > data.len) return false;

    var i: usize = 0;
    while (i < num_tables) : (i += 1) {
        if (std.mem.eql(u8, data[12 + 16 * i ..][0..4], "glyf")) return true;
    }
    return false;
}

fn extractTtcSubfont(allocator: std.mem.Allocator, data: []const u8, face_index: i32) ![]u8 {
    const num_fonts = rdU32(data, 8) orelse return error.BadFont;
    const idx: u32 = if (face_index < 0) 0 else @as(u32, @intCast(face_index)) & 0xffff;
    if (idx >= num_fonts) return error.BadFont;
    const off_table = rdU32(data, 12 + 4 * idx) orelse return error.BadFont;
    const num_tables = rdU16(data, off_table + 4) orelse return error.BadFont;
    const dir = off_table + 12;

    var total: usize = 12 + 16 * @as(usize, num_tables);
    var i: usize = 0;
    while (i < num_tables) : (i += 1) {
        const e = dir + 16 * i;
        const offset = rdU32(data, e + 8) orelse return error.BadFont;
        const length = rdU32(data, e + 12) orelse return error.BadFont;
        if (@as(usize, offset) + length > data.len) return error.BadFont;
        total += pad4(length);
    }

    var out = try allocator.alloc(u8, total);
    errdefer allocator.free(out);
    // Offset table header (sfnt version + table count + search hints).
    @memcpy(out[0..12], data[off_table..][0..12]);
    var write_pos: u32 = @intCast(12 + 16 * @as(usize, num_tables));
    @memset(out[write_pos..], 0); // zero padding between tables
    i = 0;
    while (i < num_tables) : (i += 1) {
        const e_src = dir + 16 * i;
        const e_dst = 12 + 16 * i;
        @memcpy(out[e_dst..][0..16], data[e_src..][0..16]);
        const offset = std.mem.readInt(u32, data[e_src + 8 ..][0..4], .big);
        const length = std.mem.readInt(u32, data[e_src + 12 ..][0..4], .big);
        std.mem.writeInt(u32, out[e_dst + 8 ..][0..4], write_pos, .big);
        @memcpy(out[write_pos..][0..length], data[offset..][0..length]);
        write_pos += pad4(length);
    }
    return out;
}

fn loadFontData(allocator: std.mem.Allocator, raw: []u8, face_index: i32) ?[]u8 {
    if (raw.len >= 12 and std.mem.readInt(u32, raw[0..4], .big) == ttcf_tag) {
        const sub = extractTtcSubfont(allocator, raw, face_index) catch {
            allocator.free(raw);
            return null;
        };
        allocator.free(raw);
        return sub;
    }
    return raw;
}

const TtBackend = struct {
    pub const Context = void;
    pub const Face = struct {
        tt: TrueType,
        units_per_em: u16,
        data: ?[]u8,
        size_px: u16,
    };

    pub const embedded_fonts = [_]fallback_resolver.EmbeddedFont{
        .{ .data = nerd_font_data, .is_color = false, .tag = "<embedded:nerd_font>" },
        .{ .data = iosevka_medium, .is_color = false, .tag = "<embedded:iosevka>" },
    };

    /// truetype rasterizes only glyf
    pub const glyf_only = true;

    pub fn preferColor(_: u21) bool {
        return false;
    }

    pub fn loadEmbedded(_: void, _: std.mem.Allocator, data: []const u8, size_px: u16, _: bool) ?Face {
        const tt = TrueType.load(data) catch return null;
        return .{ .tt = tt, .units_per_em = unitsPerEm(&tt), .data = null, .size_px = size_px };
    }

    pub fn loadPath(_: void, allocator: std.mem.Allocator, cand: font_finder.FallbackCandidate, size_px: u16) ?Face {
        const raw = readFontFile(allocator, cand.path) catch return null;
        const data = loadFontData(allocator, raw, cand.face_index) orelse return null;
        if (!isLoadableSfnt(data)) {
            allocator.free(data);
            return null;
        }
        const tt = TrueType.load(data) catch {
            allocator.free(data);
            return null;
        };
        if (tt.table_offsets[@backingInt(TrueType.TableId.glyf)] == 0) {
            allocator.free(data);
            return null;
        }
        return .{ .tt = tt, .units_per_em = unitsPerEm(&tt), .data = data, .size_px = size_px };
    }

    pub fn hasGlyph(face: *const Face, codepoint: u21) bool {
        return face.tt.codepointGlyphIndex(codepoint) != .notdef;
    }

    pub fn faceMetrics(face: *const Face) fallback_resolver.FaceMetrics {
        return ttFaceMetrics(&face.tt, face.size_px);
    }

    pub fn setFaceSize(_: void, face: *Face, size_px: u16) void {
        face.size_px = size_px;
    }

    pub fn deinitFace(_: void, allocator: std.mem.Allocator, face: *Face) void {
        if (face.data) |d| allocator.free(d);
    }
};

fn ttFaceMetrics(tt: *const TrueType, size_px: u16) fallback_resolver.FaceMetrics {
    const upm: u16 = unitsPerEm(tt);
    const scale: f64 = @as(f64, @floatFromInt(size_px)) / @as(f64, @floatFromInt(@max(upm, 1)));
    const vm = tt.verticalMetrics();
    const ascent: f64 = @as(f64, @floatFromInt(vm.ascent)) * scale;
    const descent: f64 = @as(f64, @floatFromInt(vm.descent)) * scale;
    const line_gap: f64 = @max(0.0, @as(f64, @floatFromInt(vm.line_gap)) * scale);

    var advance: f64 = @as(f64, @floatFromInt(size_px)) * 0.5;
    const m_glyph = tt.codepointGlyphIndex('M');
    if (m_glyph != .notdef) {
        const adv = @as(f64, @floatFromInt(tt.glyphHMetrics(m_glyph).advance_width)) * scale;
        if (adv > 0) advance = adv;
    }

    var ic: ?f64 = null;
    const ic_glyph = tt.codepointGlyphIndex('\u{6C34}');
    if (ic_glyph != .notdef) {
        const adv = @as(f64, @floatFromInt(tt.glyphHMetrics(ic_glyph).advance_width)) * scale;
        if (adv > 0) ic = adv;
    }

    return .{
        .px_per_em = @floatFromInt(@max(size_px, 1)),
        .advance = advance,
        .ascent = ascent,
        .line_height = (ascent - descent) + line_gap,
        .ic_width = ic,
    };
}

const FallbackResolver = fallback_resolver.FallbackResolver(TtBackend);

pub fn writeFallbackFontInfo(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    return FallbackResolver.writeLoaded(writer);
}

fn readFontFile(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const io = root.get_io();
    const f = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    const stat = try f.stat(io);
    var read_buf: [4096]u8 = undefined;
    var reader = f.reader(io, &read_buf);
    return try reader.interface.readAlloc(allocator, @intCast(stat.size));
}

pub const GlyphSplit = enum {
    single,
    left,
    right,
};

pub const RasterFormat = enum(u2) {
    alpha = 0,
    subpixel = 1,
    color = 2,
};

pub const RenderResult = struct { format: RasterFormat };

pub const SynthFlags = packed struct(u8) {
    italic: bool = false, // noop for TrueType
    bold: bool = false, // noop for TrueType
    _pad: u6 = 0,
};

pub const Font = struct {
    cell_size: XY(u16),
    scale: f32 = 0,
    size_px: u16 = 0,
    ascent_px: i32 = 0,
    /// Top edge of the underline bar, in pixels from the top of the cell.
    underline_position: i32 = 0,
    /// Thickness of the underline bar, in pixels (>= 1).
    underline_thickness: u16 = 1,
    box_thickness: u16 = 1,
    tt: ?TrueType = null,
    synth: SynthFlags = .{},

    face_width: f64 = 0,
    face_height: f64 = 0,
    face_y: f64 = 0,
    icon_height: f64 = 0,
    icon_height_single: f64 = 0,

    primary_metrics: fallback_resolver.FaceMetrics = .{},
};

pub fn constraintMetrics(font: Font) glyph_constraint.Metrics {
    return .{
        .cell_width = font.cell_size.x,
        .cell_height = font.cell_size.y,
        .face_width = font.face_width,
        .face_height = font.face_height,
        .face_y = font.face_y,
        .icon_height = font.icon_height,
        .icon_height_single = font.icon_height_single,
    };
}

pub const Fonts = struct {};

pub const FaceRequest = struct {
    family: []const u8,
    css_weight: u16,
    italic: bool,
    size_px: u16,
    /// regular face font set
    is_baseline: bool,
};

pub const FaceResolution = struct {
    font: Font,
    /// face differs from baseline
    is_real_match: bool,
};

const CachedData = struct {
    path: []u8,
    face_index: i32,
    data: []u8,
    generation: u64,
};

allocator: std.mem.Allocator,
font_data: std.ArrayList(CachedData),
generation: u64 = 0,
regular_path: ?[]u8 = null,
block_and_line_symbols: SymbolRasterizer = .default,
fallback: ?*FallbackResolver = null,
glyph_scratch: std.ArrayList(u8) = .empty,

pub fn init(allocator: std.mem.Allocator) !Self {
    return .{
        .allocator = allocator,
        .font_data = .empty,
    };
}

pub fn deinit(self: *Self) void {
    if (self.fallback) |fb| {
        fb.deinit({}, self.allocator);
        self.allocator.destroy(fb);
    }
    self.fallback = null;
    if (self.regular_path) |p| self.allocator.free(p);
    self.regular_path = null;
    for (self.font_data.items) |entry| {
        self.allocator.free(entry.path);
        self.allocator.free(entry.data);
    }
    self.font_data.deinit(self.allocator);
    self.glyph_scratch.deinit(self.allocator);
}

pub fn releaseUnusedFaces(self: *Self) void {
    var i: usize = 0;
    while (i < self.font_data.items.len) {
        const entry = self.font_data.items[i];
        if (entry.generation == self.generation) {
            i += 1;
            continue;
        }
        self.allocator.free(entry.path);
        self.allocator.free(entry.data);
        _ = self.font_data.swapRemove(i);
    }
}

fn fontData(self: *Self, path: []const u8, face_index: i32) ![]u8 {
    for (self.font_data.items) |*entry| {
        if (entry.face_index == face_index and std.mem.eql(u8, entry.path, path)) {
            entry.generation = self.generation;
            return entry.data;
        }
    }

    const io = root.get_io();
    const f = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    const stat = try f.stat(io);
    var read_buf: [4096]u8 = undefined;
    var reader = f.reader(io, &read_buf);
    const raw = try reader.interface.readAlloc(self.allocator, @intCast(stat.size));
    // Extract the requested subfont.
    const data = loadFontData(self.allocator, raw, face_index) orelse return error.BadFont;
    errdefer self.allocator.free(data);

    const path_copy = try self.allocator.dupe(u8, path);
    errdefer self.allocator.free(path_copy);

    try self.font_data.append(self.allocator, .{
        .path = path_copy,
        .face_index = face_index,
        .data = data,
        .generation = self.generation,
    });
    return data;
}

pub fn loadFont(self: *Self, name: []const u8, size_px: u16) !Font {
    const match = try font_finder.findFont(self.allocator, name);
    defer self.allocator.free(match.path);
    return self.loadFontFromPath(match.path, match.face_index, size_px);
}

pub fn loadFontFromPath(self: *Self, path: []const u8, face_index: i32, size_px: u16) !Font {
    return fontFromData(try self.fontData(path, face_index), size_px);
}

/// Load one of the built-in faces. The data is embedded in the binary, so
/// it needs no caching or ownership tracking.
pub fn loadFontFromMemory(_: *Self, data: []const u8, size_px: u16) !Font {
    return fontFromData(data, size_px);
}

fn fontFromData(data: []const u8, size_px: u16) !Font {
    const tt = try TrueType.load(data);

    const head_offset = tt.table_offsets[@backingInt(TrueType.TableId.head)];
    const units_per_em: u16 = std.mem.readInt(u16, tt.ttf_bytes[head_offset + 18 ..][0..2], .big);
    const scale: f32 = @as(f32, @floatFromInt(size_px)) / @as(f32, @floatFromInt(@max(units_per_em, 1)));
    const vm = tt.verticalMetrics();

    const sc: f64 = scale;
    const m_ascent: f64 = @as(f64, @floatFromInt(vm.ascent)) * sc;
    const m_descent: f64 = @as(f64, @floatFromInt(vm.descent)) * sc; // < 0, below baseline
    const m_line_gap: f64 = @max(0.0, @as(f64, @floatFromInt(vm.line_gap)) * sc);
    const m_line_height: f64 = (m_ascent - m_descent) + m_line_gap;
    const m_face_baseline: f64 = (m_line_gap / 2.0) - m_descent;
    const cell_h_f: f64 = @max(1.0, @round(m_line_height));
    const cell_h: u16 = @intFromFloat(cell_h_f);
    const cell_baseline: f64 = @round(m_face_baseline - (cell_h_f - m_line_height) / 2.0);
    const ascent_px: i32 = @intFromFloat(cell_h_f - cell_baseline);

    const m_glyph = tt.codepointGlyphIndex('M');
    const m_hmetrics = tt.glyphHMetrics(m_glyph);
    const cell_w_f: f32 = @as(f32, @floatFromInt(m_hmetrics.advance_width)) * scale;
    const cell_w: u16 = @max(1, @as(u16, @intFromFloat(@ceil(cell_w_f))));

    const m_bbox = tt.glyphBitmapBox(m_glyph, scale, scale);
    const cap_height_px: f64 = if (m_glyph != .notdef and m_bbox.y1 > m_bbox.y0)
        @floatFromInt(-@as(i32, m_bbox.y0))
    else
        @as(f64, @floatFromInt(ascent_px)) * 0.7;

    const grid_metrics = glyph_constraint.metricsFromFace(.{
        .cell_width = cell_w,
        .cell_height = cell_h,
        .cell_baseline_from_top = @floatFromInt(ascent_px),
        .face_advance = @as(f64, cell_w_f),
        .face_ascent = m_ascent,
        .face_descent = m_descent,
        .face_line_gap = m_line_gap,
        .cap_height = cap_height_px,
    });

    // Underline metrics: the TrueType package doesn't expose post/OS-2
    // tables, so use a heuristic derived from cell geometry. Roughly
    // matches what most fonts specify: thickness ≈ size / 14, position
    // about ⅓ of the way into the descender region.
    const ul_thk_px: u16 = @max(1, @as(u16, @intCast(@divFloor(@as(i32, @intCast(size_px)), 14))));
    const box_thk_px: u16 = @max(1, @as(u16, @intCast(@divFloor(@as(i32, @intCast(size_px)) + 13, 14))));
    const cell_h_i: i32 = @intCast(cell_h);
    const descender: i32 = @max(1, cell_h_i - ascent_px);
    const ul_pos_unclamped: i32 = ascent_px + @divFloor(descender, 3);
    const ul_top: i32 = @max(0, @min(cell_h_i - @as(i32, ul_thk_px), ul_pos_unclamped));

    return Font{
        .tt = tt, // TrueType holds a slice into `data` which is now owned by self.font_data
        .cell_size = .{ .x = cell_w, .y = cell_h },
        .scale = scale,
        .size_px = size_px,
        .ascent_px = ascent_px,
        .underline_position = ul_top,
        .underline_thickness = ul_thk_px,
        .box_thickness = box_thk_px,
        .face_width = grid_metrics.face_width,
        .face_height = grid_metrics.face_height,
        .face_y = grid_metrics.face_y,
        .icon_height = grid_metrics.icon_height,
        .icon_height_single = grid_metrics.icon_height_single,
        .primary_metrics = ttFaceMetrics(&tt, size_px),
    };
}

fn resolveBuiltin(self: *Self, req: FaceRequest) !FaceResolution {
    const weight = gui_config.BuiltinWeight.fromCss(req.css_weight);
    const tag = embeddedDefaultTag(weight, req.italic);
    const font = try self.loadFontFromMemory(embeddedDefault(weight, req.italic), req.size_px);
    if (req.is_baseline) {
        if (self.regular_path) |old| self.allocator.free(old);
        self.regular_path = self.allocator.dupe(u8, tag) catch null;
    }
    const is_real = if (req.is_baseline) true else if (self.regular_path) |reg| !std.mem.eql(u8, tag, reg) else true;
    return .{ .font = font, .is_real_match = is_real };
}

/// Resolve a face for a given family + weight + style
pub fn resolveFace(self: *Self, req: FaceRequest) !FaceResolution {
    if (req.is_baseline) {
        self.generation += 1;
        if (self.regular_path) |old| self.allocator.free(old);
        self.regular_path = null;
    }

    // The built-in face bypasses font lookup entirely.
    if (std.mem.eql(u8, req.family, gui_config.builtin_fontface))
        return self.resolveBuiltin(req);

    const match = font_finder.findFontVariant(
        self.allocator,
        req.family,
        req.css_weight,
        req.italic,
    ) catch {
        // No font_finder backend on this platform, or lookup failed outright.
        return self.resolveBuiltin(req);
    };
    errdefer self.allocator.free(match.path);

    const is_real = if (req.is_baseline)
        true
    else if (self.regular_path) |reg|
        !std.mem.eql(u8, match.path, reg)
    else
        true;

    const font = try self.loadFontFromPath(match.path, match.face_index, req.size_px);

    if (req.is_baseline) {
        self.regular_path = match.path; // transfer ownership
    } else {
        self.allocator.free(match.path);
    }

    return .{ .font = font, .is_real_match = is_real };
}

/// Rasterize a glyph into the staging buffer
/// The staging buffer is RGBA8
/// alpha format is written into the red channel
pub fn render(
    self: *const Self,
    font: Font,
    codepoint: u21,
    emoji_presentation: bool,
    constraint: glyph_constraint.Constraint,
    constraint_width: u2,
    split: GlyphSplit,
    staging_buf: []u8,
) RenderResult {
    _ = emoji_presentation; // truetype has no color path
    const buf_w: i32 = @as(i32, @intCast(font.cell_size.x)) * 2;
    const buf_h: i32 = @intCast(font.cell_size.y);
    const x_offset: i32 = switch (split) {
        .single, .left => 0,
        .right => @intCast(font.cell_size.x),
    };
    const cw: i32 = @intCast(font.cell_size.x);
    const ch: i32 = @intCast(font.cell_size.y);

    if (self.block_and_line_symbols == .sprite) {
        if (flow_sprite.renderSprite(self.allocator, codepoint, staging_buf, buf_w, buf_h, x_offset, cw, ch, font.box_thickness))
            return .{ .format = .alpha };
    }

    const tt = font.tt orelse return .{ .format = .alpha };

    const glyph = tt.codepointGlyphIndex(codepoint);

    const metrics = constraintMetrics(font);

    const scratch: *std.ArrayList(u8) = @constCast(&self.glyph_scratch);

    if (glyph == .notdef and codepoint != 0) {
        if (self.fallbackResolver()) |fb| {
            if (fb.resolve({}, self.allocator, codepoint, font.size_px, false, true, font.primary_metrics)) |fb_face| {
                const fg = fb_face.tt.codepointGlyphIndex(codepoint);
                const fscale: f32 = @as(f32, @floatFromInt(fb_face.size_px)) /
                    @as(f32, @floatFromInt(@max(fb_face.units_per_em, 1)));
                return rasterizeGlyph(self.allocator, scratch, &fb_face.tt, fscale, font.ascent_px, fg, split, constraint, constraint_width, metrics, font.cell_size, staging_buf);
            }
        }
    }

    return rasterizeGlyph(self.allocator, scratch, &tt, font.scale, font.ascent_px, glyph, split, constraint, constraint_width, metrics, font.cell_size, staging_buf);
}

fn fallbackResolver(self: *const Self) ?*FallbackResolver {
    if (self.fallback) |fb| return fb;
    const fb = self.allocator.create(FallbackResolver) catch return null;
    fb.* = .{};
    @constCast(&self.fallback).* = fb;
    return fb;
}

fn glyphOverflowsCell(tt: *const TrueType, glyph: TrueType.GlyphIndex, scale: f32, cell_w: u16) bool {
    const adv = @as(f32, @floatFromInt(tt.glyphHMetrics(glyph).advance_width)) * scale;
    return adv > @as(f32, @floatFromInt(cell_w)) * 1.2;
}

fn rasterizeGlyph(
    allocator: std.mem.Allocator,
    scratch: *std.ArrayList(u8),
    tt: *const TrueType,
    scale: f32,
    ascent_px: i32,
    glyph: TrueType.GlyphIndex,
    split: GlyphSplit,
    constraint: glyph_constraint.Constraint,
    constraint_width: u2,
    metrics: glyph_constraint.Metrics,
    cell_size: XY(u16),
    staging_buf: []u8,
) RenderResult {
    const buf_w: i32 = @as(i32, @intCast(cell_size.x)) * 2;
    const buf_h: i32 = @intCast(cell_size.y);

    const overflows = split == .single and !constraint.doesAnything() and
        glyphOverflowsCell(tt, glyph, scale, cell_size.x);
    const effective_constraint: glyph_constraint.Constraint = if (overflows) .{ .size = .fit } else constraint;
    if (effective_constraint.doesAnything()) {
        const box = tt.glyphBitmapBox(glyph, scale, scale);
        const rect_w: f64 = @floatFromInt(@as(i32, box.x1) - @as(i32, box.x0));
        const rect_h: f64 = @floatFromInt(@as(i32, box.y1) - @as(i32, box.y0));
        if (rect_w > 0 and rect_h > 0) {
            const rect_x: f64 = @floatFromInt(box.x0);
            const rect_y: f64 = @floatFromInt(-@as(i32, box.y1));
            const baseline_from_bottom: f64 = @as(f64, @floatFromInt(cell_size.y)) -
                @as(f64, @floatFromInt(ascent_px));
            const cg = effective_constraint.constrain(.{
                .width = rect_w,
                .height = rect_h,
                .x = rect_x,
                .y = rect_y + baseline_from_bottom,
            }, metrics, constraint_width);

            const cell_w_f: f64 = @floatFromInt(metrics.cell_width);
            var gx: f64 = cg.x;
            if (effective_constraint.size != .stretch and metrics.face_width < cell_w_f)
                gx += @round((cell_w_f - metrics.face_width) / 2.0);

            const sx: f32 = scale * @as(f32, @floatCast(cg.width / rect_w));
            const sy: f32 = scale * @as(f32, @floatCast(cg.height / rect_h));
            scratch.clearRetainingCapacity();
            const bdims = tt.glyphBitmap(allocator, scratch, glyph, sx, sy) catch return .{ .format = .alpha };
            if (bdims.width == 0 or bdims.height == 0) return .{ .format = .alpha };

            const dst_x0: i32 = @intFromFloat(@round(gx));
            const dst_y0: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(cell_size.y)) - (cg.y + cg.height)));
            blit.alpha8(staging_buf, buf_w, buf_h, scratch.items, @intCast(bdims.width), @intCast(bdims.height), dst_x0, dst_y0);
        }
        return .{ .format = .alpha };
    }

    scratch.clearRetainingCapacity();
    const dims = tt.glyphBitmap(allocator, scratch, glyph, scale, scale) catch return .{ .format = .alpha };

    if (dims.width == 0 or dims.height == 0) return .{ .format = .alpha };

    const glyph_extent: i32 = @as(i32, dims.off_x) + @as(i32, @intCast(dims.width));
    const center_offset: i32 = if (split != .single and glyph_extent < buf_w)
        @divTrunc(buf_w - glyph_extent, 2)
    else
        0;

    blit.alpha8(
        staging_buf,
        buf_w,
        buf_h,
        scratch.items,
        @intCast(dims.width),
        @intCast(dims.height),
        center_offset + @as(i32, dims.off_x),
        ascent_px + @as(i32, dims.off_y),
    );
    return .{ .format = .alpha };
}
