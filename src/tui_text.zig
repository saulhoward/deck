//! Terminal text: grapheme-safe cells, display widths, soft-wrapped rows and
//! the runic reveal. Every TUI surface draws text through these helpers.
const std = @import("std");
const vaxis = @import("vaxis");
const fw = vaxis.vxfw;
const Theme = @import("tui_theme.zig");
const Markdown = @import("tui_markdown.zig");
const base = Theme.base;
const dim = Theme.dim;

pub const Row = struct { entry_id: ?i64 = null, text: []const u8 = "", style: vaxis.Style = base, offset: usize = 0, cells: ?Markdown.Line = null, speaker: ?[]const u8 = null, speaker_style: vaxis.Style = dim, user: bool = false, admitted: bool = false, active_prefix: usize = 0 };

// Defense in depth at the final terminal boundary. Even a compromised bridge
// cannot install OSC links/clipboard, emit CSI, or hide labels with bidi controls.
fn safeGrapheme(text: []const u8) []const u8 {
    if (text.len > 256) return "�";
    var it = (std.unicode.Utf8View.init(text) catch return "�").iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp < 32 or (cp >= 127 and cp <= 159) or cp == 0x061c or cp == 0x200b or cp == 0x200e or cp == 0x200f or (cp >= 0x2028 and cp <= 0x202e) or (cp >= 0x2060 and cp <= 0x206f) or cp == 0xfeff) return "�";
    }
    if (vaxis.gwidth.gwidth(text, .unicode) == 0) return "�";
    return text;
}
pub fn glyph(ctx: fw.DrawContext, text: []const u8) struct { text: []const u8, width: u8 } {
    const safe = safeGrapheme(text);
    const width = ctx.stringWidth(safe);
    // Respect the library's negotiated width method, including legacy terminals.
    // Pathological standalone/very-wide clusters get a display-only replacement.
    if (width == 0 or width > 16) return .{ .text = "�", .width = 1 };
    return .{ .text = safe, .width = @intCast(width) };
}
pub fn displayWidth(ctx: fw.DrawContext, text: []const u8) usize {
    var it = vaxis.unicode.graphemeIterator(text);
    var width: usize = 0;
    while (it.next()) |g| width += glyph(ctx, g.bytes(text)).width;
    return width;
}
// Animate only visible graphemes, preserving spaces and terminal cell widths.
// A wide emoji/CJK grapheme cycles through two runes, then lands as one glyph.
pub fn animatedText(ctx: fw.DrawContext, saved: []const u8, columns: u16, pulse: ?Theme.Pulse) ![]const u8 {
    const Item = struct { text: []const u8, width: u8, rank: ?usize };
    var items: [512]Item = undefined;
    var len: usize = 0;
    var cells: usize = 0;
    var count: usize = 0;
    var it = vaxis.unicode.graphemeIterator(saved);
    while (it.next()) |g| {
        const item = glyph(ctx, g.bytes(saved));
        if (len == items.len or cells + item.width > columns) break;
        const blank = std.mem.eql(u8, item.text, " ");
        items[len] = .{ .text = item.text, .width = item.width, .rank = if (blank) null else count };
        if (!blank) count += 1;
        cells += item.width;
        len += 1;
    }
    var ranks: [512]usize = undefined;
    if (pulse) |p| Theme.revealRanks(ranks[0..count], p.seed);
    var out: std.ArrayList(u8) = .empty;
    for (items[0..len]) |item| {
        if (pulse) |p| if (item.rank) |index| {
            const settled = (@min(p.step, p.duration) * count) / @max(1, p.duration);
            if (ranks[index] >= settled) {
                for (0..item.width) |column| {
                    var bytes: [4]u8 = undefined;
                    const size = std.unicode.utf8Encode(Theme.rune(p.seed, p.step, index * 16 + column), &bytes) catch unreachable;
                    const rune_text = bytes[0..size];
                    try out.appendSlice(ctx.arena, if (ctx.stringWidth(rune_text) == 1) rune_text else "?");
                }
                continue;
            }
        };
        try out.appendSlice(ctx.arena, item.text);
    }
    return out.items;
}
pub fn rows(ctx: fw.DrawContext, list: *std.ArrayList(Row), text: []const u8, width: u16, style: vaxis.Style) !void {
    // Soft-wrap at whitespace without inserting/removing a single source byte.
    // Keep byte offsets, including trailing spaces, for cursor/visual selection.
    var start: usize = 0;
    while (true) {
        var it = vaxis.unicode.graphemeIterator(text[start..]);
        var col: usize = 0;
        var boundary: ?usize = null;
        var end = text.len;
        var next: ?usize = null;
        while (it.next()) |g| {
            const chunk = g.bytes(text[start..]);
            const at = start + g.start;
            if (std.mem.eql(u8, chunk, "\n")) {
                end = at;
                next = at + g.len;
                break;
            }
            const columns = glyph(ctx, chunk).width;
            if (col + columns > width and col > 0) {
                end = boundary orelse at;
                next = end;
                break;
            }
            col += columns;
            if (std.mem.eql(u8, chunk, " ") or std.mem.eql(u8, chunk, "\t")) boundary = at + g.len;
        }
        try list.append(ctx.arena, .{ .text = text[start..end], .style = style, .offset = start });
        start = next orelse break;
    }
}
pub fn line(ctx: fw.DrawContext, surface: fw.Surface, x: u16, y: u16, text: []const u8, style: vaxis.Style, selection_range: ?[2]usize, offset: usize) void {
    lineLimit(ctx, surface, x, y, text, style, selection_range, offset, surface.size.width);
}
pub fn lineLimit(ctx: fw.DrawContext, surface: fw.Surface, x: u16, y: u16, text: []const u8, style: vaxis.Style, selection_range: ?[2]usize, offset: usize, right: u16) void {
    var it = vaxis.unicode.graphemeIterator(text);
    var col = x;
    while (it.next()) |g| {
        const displayed = glyph(ctx, g.bytes(text));
        const chunk = displayed.text;
        const width = displayed.width;
        if (@as(usize, col) + width > @min(right, surface.size.width)) break;
        var s = style;
        if (selection_range) |range| if (offset + g.start >= range[0] and offset + g.start < range[1]) {
            s.reverse = true;
        };
        surface.writeCell(col, y, .{ .char = .{ .grapheme = chunk, .width = width }, .style = s });
        col += width;
    }
}
pub fn tailColumns(ctx: fw.DrawContext, text: []const u8, width: u16) ![]const u8 {
    var remaining = displayWidth(ctx, text);
    if (remaining <= width) return text;
    var it = vaxis.unicode.graphemeIterator(text);
    var start: usize = 0;
    while (remaining + 1 > width) {
        const g = it.next() orelse break;
        start = g.start + g.len;
        remaining -= glyph(ctx, g.bytes(text)).width;
    }
    return std.fmt.allocPrint(ctx.arena, "…{s}", .{text[start..]});
}

test "soft wrapping preserves exact bytes, Unicode clusters and cursor offsets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    fw.DrawContext.init(.unicode);
    const ctx: fw.DrawContext = .{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 24 }, .cell_size = .{ .width = 8, .height = 16 } };
    var result: std.ArrayList(Row) = .empty;
    try rows(ctx, &result, "alpha beta gamma", 12, base);
    try std.testing.expectEqual(@as(usize, 2), result.items.len);
    try std.testing.expectEqualStrings("alpha beta ", result.items[0].text);
    try std.testing.expectEqualStrings("gamma", result.items[1].text);
    try std.testing.expectEqual(@as(usize, 11), result.items[1].offset);
    result.clearRetainingCapacity();
    try rows(ctx, &result, "界界 é\n\nend\n", 5, base);
    try std.testing.expectEqualStrings("界界 ", result.items[0].text);
    try std.testing.expectEqualStrings("é", result.items[1].text);
    try std.testing.expectEqual(@as(usize, 7), result.items[1].offset);
    try std.testing.expectEqualStrings("", result.items[result.items.len - 1].text);
    result.clearRetainingCapacity();
    try rows(ctx, &result, "12345678", 3, base);
    try std.testing.expectEqualStrings("123", result.items[0].text);
    try std.testing.expectEqualStrings("456", result.items[1].text);
    try std.testing.expectEqualStrings("78", result.items[2].text);
}

test "untrusted terminal and bidi controls never reach cells" {
    try std.testing.expectEqualStrings("�", safeGrapheme("\x1b]52;c;SECRET\x07"));
    try std.testing.expectEqualStrings("�", safeGrapheme("\xc2\x9b31m"));
    try std.testing.expectEqualStrings("�", safeGrapheme("\u{202e}spoof"));
    try std.testing.expectEqualStrings("👩🏽‍💻", safeGrapheme("👩🏽‍💻"));
}

test "runic reveals preserve Unicode widths, clipping and monotonic randomized settlement" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    fw.DrawContext.init(.unicode);
    const ctx: fw.DrawContext = .{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = 140, .height = 40 }, .cell_size = .{ .width = 8, .height = 16 } };
    const unicode = "A 界👩🏽‍💻é task";
    for (0..21) |width| {
        const plain = try animatedText(ctx, unicode, @intCast(width), null);
        for (0..19) |step| {
            const animated = try animatedText(ctx, unicode, @intCast(width), .{ .step = step, .duration = 18, .seed = 42 });
            try std.testing.expect(std.unicode.utf8ValidateSlice(animated));
            try std.testing.expectEqual(displayWidth(ctx, plain), displayWidth(ctx, animated));
            if (step == 18) try std.testing.expectEqualStrings(plain, animated);
        }
    }
    try std.testing.expectEqualStrings(unicode, try animatedText(ctx, unicode, 140, null));
    const ascii = "abcdefghijklmnopqrstuvwxyz";
    var landed: [ascii.len]bool = @splat(false);
    for (0..19) |step| {
        const animated = try animatedText(ctx, ascii, 140, .{ .step = step, .duration = 18, .seed = 42 });
        var it = vaxis.unicode.graphemeIterator(animated);
        var count: usize = 0;
        for (ascii, 0..) |_, index| {
            const is_original = std.mem.eql(u8, it.next().?.bytes(animated), ascii[index..][0..1]);
            if (landed[index]) try std.testing.expect(is_original);
            landed[index] = is_original;
            if (is_original) count += 1;
        }
        try std.testing.expect(it.next() == null);
        try std.testing.expectEqual(step * ascii.len / 18, count);
        if (step == 9) {
            try std.testing.expect(!std.mem.allEqual(bool, landed[0..13], true));
            try std.testing.expect(!std.mem.allEqual(bool, landed[13..], false));
        }
    }
}
