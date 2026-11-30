//! Local chat renderer. No Pi runtime, transcript store, admission queue,
//! retry timer, or implicit terminal creation lives here. A single explicit
//! send can wait locally in the locked prompt for the bridge request slot.
const std = @import("std");
const vaxis = @import("vaxis");
const fw = vaxis.vxfw;
const Native = @import("native.zig");
const Bridge = @import("tui_bridge.zig");
const Editor = @import("tui_editor.zig");
const ExternalEditor = @import("tui_external_editor.zig");
const MessageContent = @import("tui_message_content.zig");
const MessageViewer = @import("tui_message_viewer.zig");
const wire = @import("generated/contracts.zig");
const TerminalStatus = @import("tui_status.zig");
const Theme = @import("tui_theme.zig");
const Markdown = @import("tui_markdown.zig");
const Filter = @import("tui_filter.zig");
const Completion = @import("tui_completion.zig");
const Commands = @import("tui_commands.zig");
const Scrollback = @import("tui_scrollback.zig");
const Action = @FieldType(wire.TuiRequest, "action");
var stopping: std.atomic.Value(bool) = .init(false);
fn signal(_: std.posix.SIG) callconv(.c) void {
    stopping.store(true, .monotonic);
}
// Key lines, then one generated line per command, then standing notes.
const help =
    \\DECK · local client / Vim-style editing
    \\
    \\Tab / Shift-Tab       complete / cycle :commands and known subagent names
    \\Tab or Ctrl-W w       switch chat / prompt (Normal mode)
    \\Ctrl-W k / j          focus chat / prompt
    \\Chat j/k, gg/G        scroll / oldest loaded / latest
    \\Ctrl-U/D, Ctrl-B/F    half / full page (Normal mode)
    \\Ctrl-P / Ctrl-N       select message: older / newer; newest → prompt
    \\Click message         select on release; dragging does not select
    \\Selected v / l        full message in nvim / Leaf (read-only copy)
    \\Selected Esc          return to Normal prompt, keep scroll position
    \\Mouse wheel           scroll chat in any editing mode
    \\Shift-drag            terminal selection; use terminal Copy/Paste
    \\Scroll to chat top    fetch older history without moving your view
    \\Scroll to chat bottom return to live messages automatically
    \\
    \\Prompt i a I A o O    enter Insert mode; Esc returns to Normal
    \\h j k l, w b e W B E  grapheme / line / word motions
    \\0 ^ $ gg G            line / buffer motions; numeric counts
    \\d c y + motion        delete / change / yank; dd cc yy
    \\x X D C Y r, p P      edits / replace / internal-register paste
    \\v                     edit prompt in $EDITOR (Normal mode)
    \\V, u, Ctrl-R          linewise visual selection, undo / redo
    \\Space t / m / n       tasks / models / new task (Normal mode)
    \\Enter                 send (waits for request slot); Esc cancels wait
    \\Shift-Enter/Ctrl-J    newline in Insert mode
    \\Shift-Tab             cycle supported thinking levels (idle chat)
    \\Picker Ctrl-U         clear query; task Ctrl-F/R next/first page
    \\Dialogs j/k, g/G      scroll; Ctrl-U/D, PgUp/PgDn; q or Esc closes
    \\
    \\
++ Commands.help ++
    \\
    \\Task clients are Rex-bound and locked; use :rex open to participate.
    \\Saved requests are locked; retry uses original bytes, not preview.
    \\Starts in Insert mode; Esc then : enters a footer command.
    \\Unsubmitted text stays local. $EDITOR uses a temporary private file.
    \\:q protects unsent text; editor failure preserves it.
    \\Switching refuses unsent text or unresolved requests; nothing is lost.
    \\Markdown chat, bounded task pages, 16 KiB prompt, 32 undo steps.
    \\No macros, dot-repeat, text objects or clipboard reads.
;
const base = Theme.base;
const dim = Theme.dim;
const accent = Theme.green;
const bar = Theme.dim;
const hub_bar = bar;
pub const Row = struct { entry_id: ?i64 = null, text: []const u8 = "", style: vaxis.Style = base, offset: usize = 0, cells: ?Markdown.Line = null, speaker: ?[]const u8 = null, speaker_style: vaxis.Style = dim, user: bool = false, admitted: bool = false, active_prefix: usize = 0 };

const TransportStatus = enum {
    quiet,
    idle,
    waiting,
    fenced,

    fn observe(action: ?Action, elapsed: std.Io.Duration, precise: bool, failed: bool) TransportStatus {
        if (failed) return .fenced;
        if (action) |a| {
            if (a != .poll or precise or elapsed.nanoseconds >= 500 * std.time.ns_per_ms) return .waiting;
        } else if (precise) return .idle;
        // Neutral, not a claim that the request slot or worker is idle.
        return .quiet;
    }
    fn text(self: TransportStatus) []const u8 {
        return switch (self) {
            .quiet => "client",
            .idle => "client idle",
            .waiting => "", // Request admission still uses this state, never a flashing label.
            .fenced => "client fenced",
        };
    }
};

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
fn glyph(ctx: fw.DrawContext, text: []const u8) struct { text: []const u8, width: u8 } {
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
fn animatedText(ctx: fw.DrawContext, saved: []const u8, columns: u16, pulse: ?Theme.Pulse) ![]const u8 {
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
fn lineLimit(ctx: fw.DrawContext, surface: fw.Surface, x: u16, y: u16, text: []const u8, style: vaxis.Style, selection_range: ?[2]usize, offset: usize, right: u16) void {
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
fn isBash(part: wire.TuiPart) bool {
    return std.mem.eql(u8, part.toolName orelse "", "bash");
}
fn toolPartRows(ctx: fw.DrawContext, list: *std.ArrayList(Row), part: wire.TuiPart, width: u16) !void {
    const name = part.toolName orelse "tool";
    try rows(ctx, list, try std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ name, if (part.isError orelse false) " (error)" else "" }), width, dim);
    if (part.text.len == 0) return;
    var output: std.ArrayList(Row) = .empty;
    try rows(ctx, &output, part.text, width, dim);
    // A terminal newline ends the last line, not a ninth blank line.
    if (output.items.len > 1 and output.items[output.items.len - 1].text.len == 0) _ = output.pop();
    if (isBash(part)) {
        // The bridge preserves the UTF-8 tail even for byte-clipped results.
        // Count visual rows AFTER wrapping so narrow panes still show <= 8.
        try list.appendSlice(ctx.arena, output.items[output.items.len -| 8..]);
    } else {
        try list.appendSlice(ctx.arena, output.items[0..@min(8, output.items.len)]);
        if (output.items.len > 8) try rows(ctx, list, "[output truncated after 8 lines; full output retained in history]", width, dim) else if (part.clipped orelse false) try rows(ctx, list, "[view clipped; full output retained in history]", width, dim);
    }
}
fn thinkingRows(ctx: fw.DrawContext, list: *std.ArrayList(Row), tokens: i64, width: u16) !void {
    if (tokens > 0) try rows(ctx, list, try std.fmt.allocPrint(ctx.arena, "[thinking: {d} tokens]", .{tokens}), width, dim);
}
fn hasMessage(entry: wire.TuiEntry) bool {
    if (entry.role == .tool) return false;
    // A task-to-task message has a note role (not human input) and typed text.
    for (entry.parts) |part| if (part.kind == .text and part.text.len > 0) return true;
    return false;
}

// One replaceable activity item, never part of retained page layout. A real
// message is a boundary even when its entry also has usage or tool metadata.
fn transientRows(ctx: fw.DrawContext, entries: []const wire.TuiEntry, preview: []const u8, width: u16) ![]const Row {
    var list: std.ArrayList(Row) = .empty;
    if (preview.len > 0) {
        try rows(ctx, &list, preview, width, dim);
        return list.items;
    }
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        const entry = entries[i];
        if (hasMessage(entry)) break;
        var j = entry.parts.len;
        while (j > 0) {
            j -= 1;
            const part = entry.parts[j];
            if (part.kind == .tool) {
                try toolPartRows(ctx, &list, part, width);
            } else if (part.text.len > 0) try rows(ctx, &list, part.text, width, dim);
            if (list.items.len > 0) return list.items;
        }
        if (list.items.len == 0) try thinkingRows(ctx, &list, entry.thinkingTokens orelse 0, width);
        if (list.items.len > 0) break;
    }
    return list.items;
}
const Message = struct {
    entry_id: ?i64 = null,
    role: @FieldType(wire.TuiEntry, "role"),
    parts: []const wire.TuiPart,
    admitted: bool = false,
};
fn messageRows(ctx: fw.DrawContext, chat: *std.ArrayList(Row), entry: Message, width: u16, assistant: []const u8) !void {
    const user = entry.role == .user;
    const panel = user and !entry.admitted;
    if (user and chat.items.len == 0) try chat.append(ctx.arena, .{});
    const panel_start = chat.items.len;
    if (user) try chat.append(ctx.arena, .{ .user = panel });
    const first = chat.items.len;
    const parts = entry.parts;
    var index: usize = 0;
    while (index < parts.len) {
        const part = parts[index];
        index += 1;
        switch (part.kind) {
            .tool_request, .tool => {},
            .notice => if (entry.role == .note or (part.clipped orelse false)) try rows(ctx, chat, part.text, width, dim),
            .text => {
                // Adjacent text blocks form one Markdown document (fences
                // and tables may span blocks). Notices never enter Markdown.
                var text: std.ArrayList(u8) = .empty;
                try text.appendSlice(ctx.arena, part.text);
                while (index < parts.len and parts[index].kind == .text) : (index += 1) {
                    try text.append(ctx.arena, '\n');
                    try text.appendSlice(ctx.arena, parts[index].text);
                }
                if (text.items.len > 0) for (try Markdown.render(ctx, text.items, width, base)) |cells| try chat.append(ctx.arena, .{ .cells = cells });
            },
        }
    }
    if (chat.items.len == first) {
        if (!user) return; // Hidden/non-text-only entries produce no filler.
        try chat.append(ctx.arena, .{});
    }
    for (chat.items[first..]) |*row| {
        row.user = panel;
        row.admitted = entry.admitted;
    }
    chat.items[first].speaker = if (user) "•" else if (entry.role == .assistant) assistant else "·";
    chat.items[first].speaker_style = if (panel) accent else dim;
    try chat.append(ctx.arena, .{ .user = panel });
    for (chat.items[panel_start..]) |*row| row.entry_id = entry.entry_id;
    if (user) try chat.append(ctx.arena, .{});
}
fn chatRows(ctx: fw.DrawContext, chat: *std.ArrayList(Row), entries: []const wire.TuiEntry, width: u16, assistant: []const u8) !void {
    for (entries) |entry| if (hasMessage(entry)) try messageRows(ctx, chat, .{ .entry_id = entry.id, .role = entry.role, .parts = entry.parts }, width, assistant);
}
fn historyPageRows(ctx: fw.DrawContext, entries: []const wire.TuiEntry, width: u16, assistant: []const u8) ![]const Row {
    var page: std.ArrayList(Row) = .empty;
    try chatRows(ctx, &page, entries, width, assistant);
    return page.items;
}
fn shortDirectory(a: std.mem.Allocator, directory: []const u8, home: ?[]const u8) ![]const u8 {
    if (home) |prefix| if (prefix.len > 0 and std.mem.startsWith(u8, directory, prefix) and (directory.len == prefix.len or directory[prefix.len] == '/')) return std.fmt.allocPrint(a, "~{s}", .{directory[prefix.len..]});
    return directory;
}
fn tailColumns(ctx: fw.DrawContext, text: []const u8, width: u16) ![]const u8 {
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
// Presentation order only. Wire pages/cursors retain canonical ascending IDs.
fn taskRoot(page: wire.TuiTasks, index: usize) u64 {
    var current = page.items[index];
    for (0..25) |_| {
        const parent = current.parentChatId orelse return std.fmt.parseInt(u64, current.chatId, 10) catch 0;
        var found = false;
        for (page.items) |row| if (std.mem.eql(u8, row.chatId, parent)) {
            current = row;
            found = true;
            break;
        };
        if (!found) return std.fmt.parseInt(u64, parent, 10) catch 0;
    }
    return 0; // The ingress guard refuses cyclic/non-ancestral parent IDs.
}
fn taskOrder(page: wire.TuiTasks) [25]usize {
    var order: [25]usize = undefined;
    for (0..page.items.len) |i| {
        order[i] = i;
        var j = i;
        while (j > 0 and taskRoot(page, order[j - 1]) > taskRoot(page, order[j])) : (j -= 1) std.mem.swap(usize, &order[j - 1], &order[j]);
    }
    return order;
}
test "task display groups children without changing the canonical page or IDs" {
    const page: wire.TuiTasks = .{ .items = &.{
        .{ .chatId = "1", .kind = .main, .title = "Hub", .machineId = "a", .cwd = "/" },
        .{ .chatId = "3", .kind = .task, .title = "Task", .machineId = "b", .cwd = "/remote" },
        .{ .chatId = "7", .kind = .subagent, .title = "Child", .machineId = "a", .cwd = "/", .parentChatId = "1" },
        .{ .chatId = "9", .kind = .subagent, .title = "Other page parent", .machineId = "c", .cwd = "/", .parentChatId = "2" },
    }, .next = "10" };
    const order = taskOrder(page);
    try std.testing.expectEqualSlices(usize, &.{ 0, 2, 3, 1 }, order[0..4]);
    try std.testing.expectEqualStrings("3", page.items[1].chatId);
    try std.testing.expectEqualStrings("10", page.next.?);
}
// Both lists share presentation only, never ownership or navigation authority.
fn subagentRows(ctx: fw.DrawContext, list: *std.ArrayList(Row), sample: ?wire.SubagentSnapshot, width: u16, budget: usize) !void {
    try agentRows(wire.SubagentSnapshot, ctx, list, sample, width, budget);
}
// Keep status visible even when a name/problem is too wide for the sidebar.
fn agentRows(comptime Sample: type, ctx: fw.DrawContext, list: *std.ArrayList(Row), sample: ?Sample, width: u16, budget: usize) !void {
    if (budget == 0) return;
    const children = sample orelse {
        try list.append(ctx.arena, .{ .text = "Unavailable", .style = dim });
        return;
    };
    if (children.items.len == 0) {
        try list.append(ctx.arena, .{ .text = if (children.hasMore) "Children omitted" else "None", .style = dim });
        return;
    }
    const overflow = children.hasMore or children.items.len > budget / 2;
    const count = @min(children.items.len, (budget - @intFromBool(overflow)) / 2);
    for (children.items[0..count]) |child| {
        const status = if (child.status) |value| @tagName(value.state) else "unknown";
        const name = child.agentName orelse "unnamed";
        const label = if (Sample == wire.ManagedChildSnapshot)
            try std.fmt.allocPrint(ctx.arena, "{s} {s}", .{ child.agentRune orelse "·", name })
        else
            name;
        const status_width = @min(width, displayWidth(ctx, status));
        const shown = try animatedText(ctx, label, @intCast(width -| (status_width + 1)), null);
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(ctx.arena, shown);
        try text.appendNTimes(ctx.arena, ' ', width - status_width - displayWidth(ctx, shown));
        try text.appendSlice(ctx.arena, status);
        try list.append(ctx.arena, .{ .text = text.items, .style = dim, .active_prefix = if (child.status != null and child.status.?.state == .working) shown.len else 0 });
        // One bounded task line per child, never a detached/truncated pair.
        const task = child.title[0 .. std.mem.indexOfScalar(u8, child.title, '\n') orelse child.title.len];
        try list.append(ctx.arena, .{ .text = try animatedText(ctx, task, width, null), .style = dim });
    }
    if (overflow) try list.append(ctx.arena, .{ .text = try std.fmt.allocPrint(ctx.arena, "{d}{s} more", .{ children.items.len - count, if (children.hasMore) "+" else "" }), .style = dim });
}
// Activity is a sample, not tool availability or proof of execution. Promote
// active names so a busy server is visible even when the catalog overflows.
fn contextRows(ctx: fw.DrawContext, list: *std.ArrayList(Row), inv: wire.ToolInventory, active: []const []const u8, width: u16, heading: vaxis.Style) !void {
    for (active) |name| {
        const label = blk: {
            for (inv.mcp) |profile| for (profile.tools) |tool| {
                if (profile.state == .enabled and std.mem.eql(u8, tool.alias, name)) break :blk try std.fmt.allocPrint(ctx.arena, "{s} · {s}/{s}", .{ @tagName(profile.location), profile.profileId, tool.name });
            };
            for (inv.builtins) |tool| if (std.mem.eql(u8, tool.name, name)) break :blk try std.fmt.allocPrint(ctx.arena, "{s} · {s}", .{ @tagName(tool.location), name });
            continue;
        };
        const first = list.items.len;
        try rows(ctx, list, try std.fmt.allocPrint(ctx.arena, "● {s}", .{label}), width, Theme.green);
        for (list.items[first..]) |*row| row.active_prefix = row.text.len;
    }
    if (inv.agentsMdLoaded == true) try rows(ctx, list, "AGENTS.md loaded", width, dim);
    if (inv.loadedSkills) |skills| {
        try rows(ctx, list, "LOADED SKILLS", width, heading);
        for (skills) |skill| try rows(ctx, list, try std.fmt.allocPrint(ctx.arena, "{s} · {s}", .{ @tagName(skill.scope), skill.name }), width, dim);
    }
}

// Compact sidebar and expanded inventory share one projection. Compact rows
// never claim clipped data is complete: the sidebar counts omitted rows.
fn inventoryRows(ctx: fw.DrawContext, list: *std.ArrayList(Row), snapshot: ?wire.TuiSnapshot, width: u16, compact: bool, fresh: bool) !void {
    const heading = if (compact) Theme.sidebar_heading else accent;
    const warning = if (compact) dim else Theme.orange;
    const normal = if (compact) dim else base;
    const inventory = if (snapshot) |s| s.toolInventory else null;
    const inv = inventory orelse {
        try rows(ctx, list, "Inventory unavailable", width, warning);
        try rows(ctx, list, "Unknown, not an empty tool list.", width, dim);
        return;
    };
    try contextRows(ctx, list, inv, if (fresh and snapshot.?.activityKnown) snapshot.?.activeTools orelse &.{} else &.{}, width, heading);
    if (!compact) {
        try rows(ctx, list, "Execution location: hub = central Deck host; worker local = this chat's assigned machine, not necessarily this terminal.", width, dim);
        if (inv.hubMachineId) |id| try rows(ctx, list, try std.fmt.allocPrint(ctx.arena, "Hub machine: {s}", .{id}), width, dim);
        if (inv.workerMachineId) |id| try rows(ctx, list, try std.fmt.allocPrint(ctx.arena, "Assigned machine: {s}", .{id}), width, dim);
        try list.append(ctx.arena, .{});
    }
    if (inv.mcp.len == 0) {
        try rows(ctx, list, "MCP SERVERS", width, heading);
        try rows(ctx, list, "No profiles for this chat", width, dim);
        try list.append(ctx.arena, .{});
    }
    for ([_]@FieldType(wire.InventoryMcpProfile, "location"){ .hub, .worker }) |location| {
        var count: usize = 0;
        for (inv.mcp) |profile| if (profile.location == location) {
            count += 1;
        };
        if (count == 0) continue;
        try rows(ctx, list, if (location == .hub) "MCP · HUB" else "MCP · WORKER LOCAL", width, heading);
        for ([_]@FieldType(wire.InventoryMcpProfile, "state"){ .enabled, .not_granted, .unavailable }) |state| {
            for (inv.mcp) |profile| {
                if (profile.location != location or profile.state != state) continue;
                const style = switch (state) {
                    .enabled => normal,
                    .not_granted => dim,
                    .unavailable => warning,
                };
                const label = switch (state) {
                    .enabled => "enabled",
                    .not_granted => "not granted",
                    .unavailable => "unavailable",
                };
                const symbol = switch (state) {
                    .enabled => "●",
                    .not_granted => "○",
                    .unavailable => "!",
                };
                const summary = if (state == .unavailable)
                    try std.fmt.allocPrint(ctx.arena, "{s} {s} · {s}", .{ symbol, profile.profileId, label })
                else
                    try std.fmt.allocPrint(ctx.arena, "{s} {s} · {s} ({d})", .{ symbol, profile.profileId, label, profile.tools.len });
                try rows(ctx, list, summary, width, style);
                if (!compact) {
                    try rows(ctx, list, try std.fmt.allocPrint(ctx.arena, "  Host {s} · workspace {s}", .{ profile.machineId, if (profile.workspace) |workspace| @tagName(workspace) else "unknown" }), width, dim);
                    try rows(ctx, list, try std.fmt.allocPrint(ctx.arena, "  Revision {s}", .{profile.revision}), width, dim);
                    for (profile.tools) |tool| {
                        try rows(ctx, list, try std.fmt.allocPrint(ctx.arena, "  {s}", .{tool.name}), width, style);
                        try rows(ctx, list, try std.fmt.allocPrint(ctx.arena, "    {s}", .{tool.alias}), width, dim);
                    }
                    try list.append(ctx.arena, .{});
                }
            }
        }
        if (compact) try list.append(ctx.arena, .{});
    }
    for ([_]@FieldType(wire.InventoryBuiltin, "location"){ .worker, .hub, .environment }) |location| {
        var names: std.ArrayList(u8) = .empty;
        for (inv.builtins) |tool| {
            if (tool.location != location) continue;
            if (names.items.len > 0) try names.appendSlice(ctx.arena, " · ");
            try names.appendSlice(ctx.arena, tool.name);
        }
        if (names.items.len == 0) continue;
        try rows(ctx, list, switch (location) {
            .worker => "BUILT-IN · WORKER LOCAL",
            .hub => "BUILT-IN · HUB",
            .environment => "ENVIRONMENT TOOLS",
        }, width, heading);
        try rows(ctx, list, names.items, width, normal);
        try list.append(ctx.arena, .{});
    }
    if (inv.builtins.len == 0) try rows(ctx, list, "No non-MCP model tools", width, dim);
    try rows(ctx, list, if (compact) "Enabled ≠ health checked" else "Not granted = approved candidate, NOT exposed to this model. Unavailable = missing or incompatible grant/catalog/model surface. Enabled does not prove server or worker health.", width, dim);
    try rows(ctx, list, if (compact) "Shell also exposes host commands." else "MCP is not the whole tool surface. File/shell and hub coordination tools above are separate. When bash or another execution tool is offered, host programs (e.g. git, compilers, tests) are accessible through it subject to that host's permissions and installed software; these are not separate MCP servers or an enumerated command allowlist.", width, dim);
}

// Managed children are anchored below identity, above the bottom-aligned
// captured-subagent/tool block. Reserve identity, footer and bottom padding;
// never let either bounded list overwrite another section in a short pane.
fn sidebarRows(ctx: fw.DrawContext, list: *std.ArrayList(Row), snapshot: ?wire.TuiSnapshot, width: u16, height: u16, online: bool, fresh: bool) !void {
    if (height < 12) return;
    const available: usize = height - 10;
    if (height >= 16) {
        try list.append(ctx.arena, .{ .text = if (fresh) "#CHILDREN" else "#CHILDREN · STALE", .style = Theme.sidebar_heading });
        const budget = @min(12, @max(1, (height -| 17) / 2));
        try agentRows(wire.ManagedChildSnapshot, ctx, list, if (snapshot) |s| s.children else null, width, budget);
        try list.append(ctx.arena, .{ .style = dim });
    }
    var bottom: std.ArrayList(Row) = .empty;
    if (height >= 19) {
        try bottom.append(ctx.arena, .{ .text = if (fresh) "#SUBAGENTS" else "#SUBAGENTS · STALE", .style = Theme.sidebar_heading });
        const budget = @min(@min(12, (height - 14) / 2), available - list.items.len - 5);
        try subagentRows(ctx, &bottom, if (snapshot) |s| s.subagents else null, width, budget);
        try bottom.append(ctx.arena, .{ .style = dim });
    }
    try bottom.append(ctx.arena, .{ .text = if (online) "#TOOLS" else "#TOOLS · STALE", .style = Theme.sidebar_heading });
    var inventory: std.ArrayList(Row) = .empty;
    try inventoryRows(ctx, &inventory, snapshot, width, true, fresh);
    const budget = available - list.items.len - bottom.items.len;
    const overflow = inventory.items.len > budget;
    const count = @min(inventory.items.len, budget - @intFromBool(overflow));
    try bottom.appendSlice(ctx.arena, inventory.items[0..count]);
    if (overflow) try bottom.append(ctx.arena, .{ .text = try std.fmt.allocPrint(ctx.arena, "{d} more rows", .{inventory.items.len - count}), .style = dim });
    // Fill only the gap between the top and bottom blocks. Extra height must
    // not push #CHILDREN down or move the tool inventory away from the footer.
    if (height >= 16) try list.appendNTimes(ctx.arena, .{ .style = dim }, available - list.items.len - bottom.items.len);
    try list.appendSlice(ctx.arena, bottom.items);
    for (list.items) |*row| if (row.active_prefix > 0) {
        row.style = dim; // Sidebar-only color overlay; full :tools stays static.
        if (!fresh) row.active_prefix = 0;
    };
}

// One view owns the keys and the screen at a time. Chat is the default; the
// others are full-screen dialogs over it.
const View = enum {
    chat,
    tasks,
    hosts,
    models,
    tools,
    brief,
    rex,
    help,

    // A paste into a picker edits its search query.
    fn picker(self: View) bool {
        return switch (self) {
            .tasks, .hosts, .models => true,
            .chat, .tools, .brief, .rex, .help => false,
        };
    }
    // Read-only dialogs scroll with the Pager keys.
    fn paged(self: View) bool {
        return switch (self) {
            .tools, .brief, .rex, .help => true,
            .chat, .tasks, .hosts, .models => false,
        };
    }
    fn pausesPolls(self: View) bool {
        return switch (self) {
            .tasks, .hosts, .models, .brief, .rex => true,
            .chat, .tools, .help => false,
        };
    }
};

// Scroll state for the open read-only dialog. Draw sets the height and
// clamps; keys and the wheel move within it.
const Pager = struct {
    scroll: usize = 0,
    max: usize = 0,
    height: usize = 10,

    // Vim scrolling. Returns false for keys the pager does not own.
    fn key(self: *Pager, k: vaxis.Key) bool {
        const half = @max(1, self.height / 2);
        if (k.matches('j', .{}) or k.matches(vaxis.Key.down, .{})) {
            self.by(false, 1);
        } else if (k.matches('k', .{}) or k.matches(vaxis.Key.up, .{})) {
            self.by(true, 1);
        } else if (k.matches('d', .{ .ctrl = true })) {
            self.by(false, half);
        } else if (k.matches('u', .{ .ctrl = true })) {
            self.by(true, half);
        } else if (k.matches(vaxis.Key.page_down, .{}) or k.matches('f', .{ .ctrl = true })) {
            self.by(false, self.height);
        } else if (k.matches(vaxis.Key.page_up, .{}) or k.matches('b', .{ .ctrl = true })) {
            self.by(true, self.height);
        } else if (k.matches('g', .{})) {
            self.scroll = 0;
        } else if (k.matches('G', .{})) {
            self.scroll = self.max;
        } else return false;
        return true;
    }
    fn by(self: *Pager, up: bool, amount: usize) void {
        self.scroll = if (up) self.scroll -| amount else @min(self.max, self.scroll + amount);
    }
    // Draw the window of `list` that fits `height` rows from row `y`.
    fn draw(self: *Pager, ctx: fw.DrawContext, surface: fw.Surface, list: []const Row, x: u16, y: u16, height: u16, right: u16) void {
        self.height = height;
        self.max = list.len -| height;
        self.scroll = @min(self.scroll, self.max);
        for (list[self.scroll..@min(list.len, self.scroll + height)], 0..) |row, index| lineLimit(ctx, surface, x, @intCast(y + index), row.text, row.style, null, 0, right);
    }
};

// One row of a picker: a selectable first line and dim detail lines.
const PickerItem = struct { text: []const u8, details: []const []const u8 = &.{} };
const Picker = struct {
    heading: []const u8,
    // Null when the reply carried no list: only the frame is drawn.
    items: ?[]const PickerItem,
    lines: u16 = 1, // Rows per item; every item in one picker has the same shape.
    empty: []const u8 = "No matches. Ctrl-U clears search.",
    hint: ?[]const u8 = null,
    keys: []const u8,
};

// One Ctrl-N gesture past the newest loaded message: fresh forward reads
// after `after`, at most `budget` more pages. A held gesture keeps its cursor
// so the next Ctrl-N on the same anchor continues instead of restarting.
const Newer = struct {
    anchor: i64,
    after: i64,
    budget: u8,
    phase: enum { wanted, inflight, held },
};

// vxfw Surface multiplies u16 dimensions, so a frame holds at most 65,535
// cells. Width keeps its 512-column cap and height takes the rest, so tall
// terminals draw every row. Frames under 20 columns show only a resize hint,
// which bounds the rows a chat frame can have.
const max_cells = std.math.maxInt(u16);
const min_chat_width = 20;
fn frameSize(width: u16, height: u16) struct { w: u16, h: u16 } {
    const w: u16 = @min(512, width);
    return .{ .w = w, .h = @min(height, max_cells / @max(1, w)) };
}

const Model = struct {
    a: std.mem.Allocator,
    bridge: *Bridge,
    editor: Editor,
    terminal_status: ?*TerminalStatus = null,
    snapshot: ?std.json.Parsed(wire.TuiResponse) = null,
    focus: enum { prompt, chat } = .prompt,
    command: std.ArrayList(u8) = .empty,
    command_mode: bool = false,
    command_overflow: bool = false, // Refuse Enter after a bounded append was rejected.
    completion: Completion = .{},
    completion_names: Completion.Names = .{},
    leader: bool = false,
    external_edit: bool = false,
    message_view: ?struct { entry_id: i64, viewer: @import("tui_message_viewer.zig").Kind } = null,
    selected_message: ?i64 = null,
    // A press is only a candidate. Never lock the prompt or prefetch until an
    // unmodified release proves a stationary click, not terminal text selection.
    message_click: ?struct { id: i64, mouse: vaxis.Mouse, width: u16, height: u16 } = null,
    selection_reveal: bool = false,
    selection_older: bool = false, // One boundary traversal, not a queue of keys.
    newer: ?Newer = null,
    // Native-owned viewport after a forward adoption or cancelled boundary
    // traversal. Keep it across samples until older/latest/navigation syncs it.
    forward_view: bool = false,
    // Owned IDs from the last exact chat viewport, never borrowed draw rows.
    message_hits: [max_cells / min_chat_width]?i64 = @splat(null),
    message_hit_width: u16 = 0,
    message_hit_height: u16 = 0,
    message_frame_width: u16 = 0,
    message_frame_height: u16 = 0,
    newest_visible_message: ?i64 = null,
    view: View = .chat,
    // A tasks, hosts or models read claims its picker when it starts. Every
    // view change drops the claim, so the reply opens the picker only if the
    // user has not moved to another view since asking.
    view_claim: ?View = null,
    pager: Pager = .{},
    picker_index: usize = 0, // Into the open picker's filtered matches.
    filter: Filter = .{},
    mouse_tracking: bool = true,
    queued_send: bool = false, // One local send intent; exact bytes stay locked in editor.
    home: ?[]const u8 = null,
    task_form: bool = false,
    settings_uncertain: bool = false,
    paste_mode: bool = false,
    filter_paste: bool = false,
    reject_paste: bool = false,
    paste_overflow: bool = false,
    paste_buffer: std.ArrayList(u8) = .empty,
    window_prefix: bool = false,
    chat_g: bool = false,
    chat_count: usize = 0,
    scroll: usize = 0,
    scroll_max: usize = 0,
    chat_height: usize = 10,
    scrollback: Scrollback = .{},
    page_rows: usize = 0,
    rendered_rows: usize = 0,
    admitted_rows: usize = 0, // Live-edge echoes never enter cached history pages.
    history_browsing: bool = false,
    pad_newest: bool = false,
    pin_top: bool = false,
    older_wanted: bool = false,
    latest_wanted: bool = false, // Downward intent at the bottom; one read, never an input.
    auto_older: bool = false,
    older_failed: bool = false,
    older_budget: u8 = 0, // At most four invisible pages per upward gesture.
    older_check_rows: ?usize = null,
    older_started: u64 = 0,
    ticks: u64 = 0,
    frame: u64 = 0, // Monotonic 50ms quanta, not a count of rendered frames.
    animation_epoch: std.Io.Timestamp = .zero,
    animations: Theme.Animation = .{},
    activity_seen: u64 = 0,
    sidebar_override: ?bool = null,
    sidebar_visible: bool = false,
    sidebar_flickering: bool = false, // Only active text actually drawn in the sidebar.
    pending_since: std.Io.Timestamp = .zero,
    shown_transport: TransportStatus = .quiet,
    worker_transport: bool = false,
    uncertain: bool = false,
    // An import and its retry/discard never own the user's unsent editor text.
    context_draft: bool = false,
    command_creation: bool = false, // Command creation/recovery never owns the prompt.
    online: bool = false,
    notice: [1024]u8 = undefined,
    notice_len: usize = 0,
    fn loadingOlder(self: *Model) bool {
        return self.auto_older and self.frame -| self.older_started >= 5;
    }
    fn freshActivity(self: *Model) bool {
        return self.online and !self.bridge.failed and self.frame -| self.activity_seen < 100;
    }
    fn sidebarFlickerChanged(self: *Model, previous_frame: u64) bool {
        return self.sidebar_flickering and self.freshActivity() and Theme.activityChanged(previous_frame, self.frame);
    }
    fn freshBusy(self: *Model) bool {
        if (!self.freshActivity()) return false;
        const s = self.state() orelse return false;
        return s.activityKnown and (s.busy or s.queued > 0);
    }
    fn animation(self: *Model, target: Theme.Target) ?Theme.Pulse {
        if (self.state()) |s| if (s.kind == .subagent) return null;
        if (self.animations.mode == .busy and !self.freshBusy()) return null;
        return self.animations.pulse(target, self.frame);
    }
    fn animating(self: *Model) bool {
        return self.animation(.sidebar) != null or self.animation(.problem) != null;
    }
    fn rune(s: wire.TuiSnapshot) []const u8 {
        if (s.kind == .subagent) return "";
        if (std.mem.eql(u8, s.chatId, s.hubChatId)) return "Δ";
        const value = s.agentRune orelse return "·";
        return if (std.mem.eql(u8, value, "Δ")) "·" else value;
    }
    fn deinit(self: *Model) void {
        if (self.snapshot) |s| s.deinit();
        self.scrollback.clear(self.a);
        self.editor.deinit();
        self.command.deinit(self.a);
        self.paste_buffer.deinit(self.a);
    }
    fn widget(self: *Model) fw.Widget {
        return .{ .userdata = self, .eventHandler = event, .drawFn = draw };
    }
    fn state(self: *Model) ?wire.TuiSnapshot {
        return if (self.snapshot) |s| s.value.case0.snapshot else null;
    }
    fn show(self: *Model, view: View) void {
        if (view != self.view) self.pager = .{};
        self.view = view;
        self.view_claim = null;
    }
    // History reads, wheel scrolling and message selection pause while a
    // dialog is open or the task form owns the prompt.
    fn chatInteractive(self: *Model) bool {
        return self.view == .chat and !self.task_form;
    }
    fn messageHit(self: *Model, mouse: vaxis.Mouse) ?i64 {
        if (self.terminal_status) |status| {
            const window = status.vx.window();
            // vxfw can batch a resize followed by a click before the next draw.
            const frame = frameSize(window.width, window.height);
            if (frame.w != self.message_frame_width or frame.h != self.message_frame_height) return null;
        }
        if (mouse.button != .left or mouse.mods.shift or mouse.mods.ctrl or mouse.mods.alt or mouse.col < 0 or mouse.row < 0 or mouse.col >= self.message_hit_width or mouse.row >= self.message_hit_height) return null;
        return self.message_hits[@intCast(mouse.row)];
    }
    fn messageClick(self: *Model, mouse: vaxis.Mouse) ?i64 {
        const pending = self.message_click;
        self.message_click = null;
        if (!self.mouse_tracking or !self.chatInteractive() or self.command_mode or self.paste_mode) return null;
        // Any motion/drag cancels, even within a cell or back to the origin.
        if (mouse.type != .press and mouse.type != .release) return null;
        const id = self.messageHit(mouse) orelse return null;
        if (mouse.type == .press) {
            self.message_click = .{ .id = id, .mouse = mouse, .width = self.message_frame_width, .height = self.message_frame_height };
        } else if (pending) |gesture| {
            if (id == gesture.id and mouse.col == gesture.mouse.col and mouse.row == gesture.mouse.row and
                mouse.xoffset == gesture.mouse.xoffset and mouse.yoffset == gesture.mouse.yoffset and
                self.message_frame_width == gesture.width and self.message_frame_height == gesture.height) return id;
        }
        return null;
    }
    fn newerActive(self: *Model) bool {
        return if (self.newer) |gesture| gesture.phase != .held else false;
    }
    fn clearSelection(self: *Model, normal: bool) void {
        self.message_click = null;
        // Esc must not let the next ordinary poll perform the very forward jump
        // it just cancelled, even when the old selected page looked live.
        if (normal and self.newer != null) self.forward_view = true;
        self.newer = null;
        self.selected_message = null;
        self.selection_reveal = false;
        self.selection_older = false;
        self.focus = .prompt;
        if (normal) {
            self.editor.mode = .normal;
            self.editor.pending = null;
            self.editor.count = 0;
        }
    }
    fn messageNeighbor(self: *Model, id: ?i64, older: bool) ?i64 {
        var found: ?i64 = null;
        if (self.state()) |s| neighborEntries(s.entries, id, older, &found);
        for (self.scrollback.pages.items) |page| neighborEntries(page.entries(), id, older, &found);
        return found;
    }
    fn neighborEntries(entries: []const wire.TuiEntry, id: ?i64, older: bool, found: *?i64) void {
        for (entries) |entry| {
            if (!hasMessage(entry)) continue;
            if (id) |boundary| {
                if (older and entry.id >= boundary or !older and entry.id <= boundary) continue;
            }
            if (found.* == null or (if (older) entry.id > found.*.? else entry.id < found.*.?)) found.* = entry.id;
        }
    }
    fn containsMessage(self: *Model, id: i64) bool {
        if (self.state()) |s| for (s.entries) |entry| {
            if (entry.id == id and hasMessage(entry)) return true;
        };
        for (self.scrollback.pages.items) |page| for (page.entries()) |entry| {
            if (entry.id == id and hasMessage(entry)) return true;
        };
        return false;
    }
    fn selectionAtOldest(self: *Model) bool {
        const id = self.selected_message orelse return false;
        return self.messageNeighbor(id, true) == null;
    }
    fn selectionPrefetch(self: *Model) void {
        if (self.newerActive() or !self.selectionAtOldest()) return;
        const s = self.state() orelse return;
        if (!s.hasOlder or self.auto_older or self.older_wanted) return;
        self.latest_wanted = false;
        // Retain the current live page when the older reply arrives, without
        // pinning or otherwise moving the viewport just to prefetch.
        if (!self.history_browsing) self.pad_newest = self.scroll_max == 0;
        self.history_browsing = true;
        self.older_failed = false;
        self.older_wanted = true;
        self.older_budget = 4;
    }
    fn selectMessage(self: *Model, id: i64, reveal: bool) void {
        self.message_click = null;
        if (!self.containsMessage(id)) return;
        self.newer = null;
        self.selected_message = id;
        self.selection_reveal = reveal;
        self.selection_older = false;
        self.leader = false;
        self.window_prefix = false;
        self.chat_g = false;
        self.chat_count = 0;
        self.selectionPrefetch();
    }
    fn traverseMessage(self: *Model, older: bool) void {
        if (older) self.newer = null;
        if (self.selected_message) |id| {
            self.selection_older = false;
            if (self.messageNeighbor(id, older)) |next| {
                self.selectMessage(next, true);
            } else if (!older) {
                // Even a live-looking cached page may miss newly committed
                // messages while selection holds polling. Prove the end fresh.
                if (self.newerActive()) return;
                const after = if (self.newer) |held| (if (held.anchor == id) held.after else id) else id;
                self.newer = .{ .anchor = id, .after = after, .budget = 4, .phase = .wanted };
                self.older_wanted = false;
                self.older_budget = 0;
                self.older_check_rows = null;
            } else {
                self.selection_older = if (self.state()) |s| s.hasOlder else false;
                if (self.selection_older) self.selectionPrefetch();
            }
        } else if (older) {
            // Even if a reply invalidated click geometry before this frame's
            // draw, prefer the retained ID the user most recently saw.
            const newest = if (self.newest_visible_message) |id| (if (self.containsMessage(id)) id else null) else null;
            if (newest orelse self.messageNeighbor(null, true)) |id| self.selectMessage(id, true);
        }
    }
    fn reconcileSelection(self: *Model) void {
        self.message_hit_height = 0; // A reply can change layout before a redraw.
        const id = self.selected_message orelse return;
        if (!self.containsMessage(id)) {
            self.clearSelection(false); // Eviction is not permission to select a different entry.
            return;
        }
        if (self.selection_older) {
            if (self.messageNeighbor(id, true)) |next| {
                self.selected_message = next;
                self.selection_reveal = true;
                self.selection_older = false;
                self.selectionPrefetch();
            } else if (self.older_budget == 0 or !(if (self.state()) |s| s.hasOlder else false)) self.selection_older = false;
        }
    }
    fn selectedKey(self: *Model, ctx: *fw.EventContext, key: vaxis.Key) !void {
        if (key.matches(vaxis.Key.escape, .{})) {
            self.clearSelection(true);
        } else if (key.matches('p', .{ .ctrl = true }) or key.matches('n', .{ .ctrl = true })) {
            self.traverseMessage(key.matches('p', .{ .ctrl = true }));
        } else if (key.matches('v', .{}) or key.matches('l', .{})) {
            if (self.bridge.failed) {
                self.note("Message viewer unavailable: client bridge lost. Detach and reconnect.");
            } else if (self.bridge.pending != null) {
                self.note("Wait for the in-flight request before opening this message; press v/l again after its reply.");
            } else {
                self.message_view = .{ .entry_id = self.selected_message.?, .viewer = if (key.matches('v', .{})) .nvim else .leaf };
                ctx.quit = true;
            }
        } else if (key.matches(':', .{})) {
            self.completion.reset();
            self.command_mode = true;
        } else if (key.matches(vaxis.Key.f1, .{})) {
            self.show(.help);
        } else if (key.matches('G', .{})) {
            self.scrollChat(false, self.scroll_max);
        } else if (key.matches('g', .{})) {
            if (self.chat_g) self.scrollChat(true, self.scroll_max);
            self.chat_g = !self.chat_g;
        } else {
            const up = key.matches('k', .{}) or key.matches(vaxis.Key.up, .{}) or key.matches(vaxis.Key.page_up, .{}) or key.matches('u', .{ .ctrl = true }) or key.matches('b', .{ .ctrl = true });
            const down = key.matches('j', .{}) or key.matches(vaxis.Key.down, .{}) or key.matches(vaxis.Key.page_down, .{}) or key.matches('d', .{ .ctrl = true }) or key.matches('f', .{ .ctrl = true });
            if (up or down) {
                const half = key.matches('u', .{ .ctrl = true }) or key.matches('d', .{ .ctrl = true });
                const full = key.matches(vaxis.Key.page_up, .{}) or key.matches(vaxis.Key.page_down, .{}) or key.matches('b', .{ .ctrl = true }) or key.matches('f', .{ .ctrl = true });
                self.scrollChat(up, if (half) @max(1, self.chat_height / 2) else if (full) self.chat_height else 1);
            }
        }
    }
    fn resetHistory(self: *Model) void {
        self.message_click = null;
        self.newer = null;
        self.message_hit_height = 0;
        self.newest_visible_message = null;
        self.selection_older = false;
        self.scrollback.clear(self.a);
        self.history_browsing = false;
        self.latest_wanted = false;
        self.pad_newest = false;
        self.pin_top = false;
        self.older_wanted = false;
        self.older_failed = false;
        self.older_budget = 0;
        self.older_check_rows = null;
    }
    fn scrollChat(self: *Model, up: bool, amount: usize) void {
        self.message_click = null;
        self.newer = null;
        self.message_hit_height = 0;
        self.selection_reveal = false;
        self.selection_older = false;
        if (!up) {
            self.scroll -|= amount;
            self.older_wanted = false;
            self.older_budget = 0;
            self.pin_top = false;
            self.older_check_rows = null;
            if (amount > 0 and self.scroll == 0) {
                const pending = if (self.bridge.pending) |request| request.action else null;
                if (pending != .latest) {
                    if (self.auto_older or pending == .older or self.forward_view or (if (self.state()) |s| s.historical else false)) {
                        self.latest_wanted = true;
                    } else if (self.history_browsing) self.resetHistory();
                }
            }
            return;
        }
        self.latest_wanted = false; // Reversing direction cancels an undispatched return.
        self.scroll = @min(self.scroll_max, self.scroll +| amount);
        if (self.scroll < self.scroll_max) return;
        const s = self.state() orelse return;
        if (!self.history_browsing) self.pad_newest = self.scroll_max == 0;
        self.history_browsing = true;
        self.pin_top = true; // Account for the scroll notice taking one row.
        self.older_failed = false;
        if (!s.hasOlder or self.auto_older) return;
        self.older_wanted = true;
        self.older_budget = 4;
    }
    fn returningLatest(self: *Model) bool {
        return !self.bridge.failed and (self.latest_wanted or (if (self.bridge.pending) |p| p.action == .latest else false));
    }
    fn flushLatest(self: *Model) !void {
        if (!self.latest_wanted) return;
        if (self.bridge.failed or self.scroll != 0) {
            self.latest_wanted = false;
            return;
        }
        if (self.bridge.pending != null or self.auto_older or self.queued_send or !self.chatInteractive() or self.command_mode or self.leader or self.paste_mode) return;
        // Reuse the explicit latest read: the bridge owns the historical cursor.
        // Keep the cached viewport until success; failure needs fresh down intent.
        if (try self.bridge.request(.latest, null, null)) {
            self.latest_wanted = false;
            self.pending_since = std.Io.Timestamp.now(self.bridge.io, .awake);
        }
    }
    fn flushOlder(self: *Model) !void {
        if (self.latest_wanted or self.newerActive()) return;
        if (!self.older_wanted or self.auto_older or self.pin_top or self.older_check_rows != null) return;
        if (self.bridge.failed or self.older_budget == 0) {
            self.older_wanted = false;
            return;
        }
        if (self.bridge.pending != null or self.queued_send or !self.chatInteractive() or self.command_mode or self.leader or self.paste_mode) return;
        const s = self.state() orelse return;
        if (!s.hasOlder or (self.scroll < self.scroll_max and !self.selectionAtOldest())) {
            self.older_wanted = false;
            return;
        }
        if (try self.bridge.older(self.forwardBefore())) {
            self.pending_since = std.Io.Timestamp.now(self.bridge.io, .awake);
            self.older_started = self.frame;
            self.older_wanted = false;
            self.auto_older = true;
            self.older_budget -= 1;
        }
    }
    fn forwardBefore(self: *Model) ?i64 {
        const s = self.state() orelse return null;
        return if (self.forward_view and s.entries.len > 0) s.entries[0].id else null;
    }
    fn flushNewer(self: *Model) !void {
        const gesture = if (self.newer) |*value| value else return;
        if (gesture.phase != .wanted) return;
        if (self.bridge.failed or gesture.budget == 0 or self.selected_message != gesture.anchor) {
            gesture.phase = .held;
            return;
        }
        if (self.bridge.pending != null or self.auto_older or self.queued_send or !self.chatInteractive() or self.command_mode or self.paste_mode) return;
        if (try self.bridge.newer(gesture.after)) {
            gesture.phase = .inflight;
            gesture.budget -= 1;
            self.pending_since = std.Io.Timestamp.now(self.bridge.io, .awake);
        }
    }
    // Return true only when the still-active gesture adopts a forward page.
    fn acceptNewer(self: *Model, next: wire.TuiSnapshot) bool {
        const gesture = if (self.newer) |*value| value else return false;
        if (gesture.phase != .inflight or self.selected_message != gesture.anchor) return false;
        gesture.phase = .held;
        if (next.newerFound.?) {
            var target: ?i64 = null;
            neighborEntries(next.entries, gesture.anchor, false, &target);
            self.resetHistory(); // Forward pages cannot enter the newest-first older cache.
            self.forward_view = true;
            self.history_browsing = true;
            self.selected_message = target;
            self.selection_reveal = true;
            return true;
        }
        if (next.newerNext) |cursor| {
            gesture.after = std.fmt.parseInt(i64, cursor, 10) catch unreachable;
            if (gesture.budget > 0) gesture.phase = .wanted else self.note("More newer history; Ctrl-N to continue.");
        } else self.clearSelection(false); // Only a fresh, exhausted read proves the end.
        return false;
    }
    fn acceptOlder(self: *Model, next: wire.TuiSnapshot) !void {
        self.auto_older = false;
        self.older_wanted = false;
        self.pin_top = false;
        self.older_failed = false;
        const prior = self.state() orelse return;
        // Empty/no-progress reads retain the current page; never duplicate it.
        if (next.entries.len == 0 or prior.entries.len == 0 or next.entries[next.entries.len - 1].id >= prior.entries[0].id) return;
        const expected_pages = self.scrollback.pages.items.len + 1;
        const newest_rows = if (self.scrollback.pages.items.len > 0) self.scrollback.pages.items[0].rows else self.page_rows;
        const old_padding = if (self.pad_newest) self.chat_height -| (newest_rows + self.admitted_rows) else 0;
        const had_newest = !self.scrollback.newer_omitted;
        const dropped = try self.scrollback.retain(self.a, prior.entries, self.page_rows);
        const trimmed = self.scrollback.pages.items.len < expected_pages;
        // Padding belongs only to the original short newest page. Retiring
        // that page must not attach fresh padding to another cached page.
        if (trimmed) self.pad_newest = false;
        const echoes_dropped = if (trimmed and had_newest) self.admitted_rows else 0;
        self.scroll -|= dropped + echoes_dropped + (if (trimmed) old_padding else 0);
        self.scroll_max -|= dropped + echoes_dropped + (if (trimmed) old_padding else 0);
        self.rendered_rows -|= dropped + echoes_dropped;
        // Independent page layout keeps old Markdown/bash groups and margins
        // identical. Keeping the bottom-relative offset anchors the viewport.
        if (self.older_budget > 0) self.older_check_rows = self.rendered_rows;
    }
    // Retain only row counts, never draw-arena cells or borrowed graphemes.
    // On resize measure one immutable page at a time. On ordinary redraws,
    // lay out the active snapshot and only the saved pages touching the viewport.
    fn historyViewport(self: *Model, ctx: fw.DrawContext, width: u16, height: u16, fallback: []const u8) ![]const Row {
        const snap = self.state();
        const speaker = if (snap) |s| rune(s) else "·";
        var active = try historyPageRows(ctx, if (snap) |s| s.entries else &.{}, width, speaker);
        self.page_rows = active.len;
        self.rendered_rows = active.len;
        const pages = self.scrollback.pages.items;
        for (pages) |*page| {
            if (page.width != width) {
                var scratch = std.heap.ArenaAllocator.init(self.a);
                defer scratch.deinit();
                var measure = ctx;
                measure.arena = scratch.allocator();
                page.rows = (try historyPageRows(measure, page.entries(), width, speaker)).len;
                page.width = width;
            }
            self.rendered_rows += page.rows;
        }
        var admitted: std.ArrayList(Row) = .empty;
        if (snap) |s| if (!s.historical or (pages.len > 0 and !self.scrollback.newer_omitted)) {
            if (s.admittedInputs) |inputs| for (inputs) |input| try messageRows(ctx, &admitted, .{ .role = .user, .parts = &.{.{ .kind = .text, .text = input.text }}, .admitted = true }, width, speaker);
        };
        self.admitted_rows = admitted.items.len;
        self.rendered_rows += self.admitted_rows;
        const newest_rows = (if (pages.len > 0) pages[0].rows else active.len) + self.admitted_rows;
        var total = self.rendered_rows + if (self.pad_newest) height -| newest_rows else 0;
        if (total == 0 and fallback.len != 0) {
            var hint: std.ArrayList(Row) = .empty;
            try rows(ctx, &hint, fallback, width, dim);
            active = hint.items;
            total = active.len;
        }
        self.scroll_max = total -| height;
        self.scroll = if (self.pin_top) self.scroll_max else @min(self.scroll, self.scroll_max);
        self.pin_top = false;
        if (self.older_check_rows) |before| {
            self.older_check_rows = null;
            if (self.rendered_rows == before and (self.scroll == self.scroll_max or self.selectionAtOldest()) and self.older_budget > 0 and (if (snap) |s| s.hasOlder else false)) self.older_wanted = true;
        }
        if (self.selection_reveal) {
            self.selection_reveal = false;
            if (self.selected_message) |id| {
                var offset: usize = 0;
                var target: ?[]const Row = null;
                for (active) |row| if (row.entry_id == id) {
                    target = active;
                    break;
                };
                if (target == null) {
                    offset = active.len;
                    var index = pages.len;
                    while (index > 0) {
                        index -= 1;
                        const page = pages[index];
                        for (page.entries()) |entry| if (entry.id == id and hasMessage(entry)) {
                            target = try historyPageRows(ctx, page.entries(), width, speaker);
                            break;
                        };
                        if (target != null) break;
                        offset += page.rows;
                    }
                }
                if (target) |content| {
                    var begin: ?usize = null;
                    var finish: usize = 0;
                    for (content, 0..) |row, index| if (row.entry_id == id) {
                        if (begin == null) begin = offset + index;
                        finish = offset + index + 1;
                    };
                    if (begin) |top| {
                        const first_row = self.scroll_max - self.scroll;
                        const wanted = if (top < first_row or finish - top > height) top else if (finish > first_row + height) finish -| height else first_row;
                        self.scroll = self.scroll_max -| @min(wanted, self.scroll_max);
                    }
                }
            }
        }
        const first = self.scroll_max - self.scroll;
        const end = first + height;
        var visible: std.ArrayList(Row) = .empty;
        if (first < active.len) try visible.appendSlice(ctx.arena, active[first..@min(end, active.len)]);
        var pos = active.len;
        var i = pages.len;
        while (i > 0 and pos < end) {
            i -= 1;
            const page = pages[i];
            if (page.rows > 0 and pos + page.rows > first) {
                const content = try historyPageRows(ctx, page.entries(), width, speaker);
                try visible.appendSlice(ctx.arena, content[first -| pos..@min(end - pos, content.len)]);
            }
            pos += page.rows;
        }
        if (pos < end and pos + admitted.items.len > first) try visible.appendSlice(ctx.arena, admitted.items[first -| pos..@min(end - pos, admitted.items.len)]);
        return visible.items; // Trailing padding is already blank on the surface.
    }
    fn note(self: *Model, text: []const u8) void {
        var n = @min(text.len, self.notice.len);
        while (n > 0 and !std.unicode.utf8ValidateSlice(text[0..n])) n -= 1;
        @memcpy(self.notice[0..n], text[0..n]);
        self.notice_len = n;
    }
    fn locked(self: *Model) bool {
        if (self.queued_send) return true;
        if (self.state()) |s| if (s.draft != null) return true;
        if (self.bridge.pending) |p| if (p.action == .send or p.action == .retry or p.action == .discard or p.action == .agentsmd or p.action == .create or p.action == .newChild or p.action == .childOpen or p.action == .select or p.action == .subagent or p.action == .parent) return true;
        return self.uncertain or self.snapshot == null or self.bridge.failed;
    }
    fn transportStatus(self: *Model, now: std.Io.Timestamp) TransportStatus {
        return TransportStatus.observe(if (self.bridge.pending) |p| p.action else null, self.pending_since.durationTo(now), self.command_mode or self.snapshot == null, self.bridge.failed);
    }
    fn readOnly(self: *Model) bool {
        return if (self.state()) |s| (s.kind == .subagent or s.inspectParentChatId != null or (s.clientMode == .hub and !std.mem.eql(u8, s.chatId, s.hubChatId))) else false;
    }
    fn canWrite(self: *Model) bool {
        if (self.selected_message != null) return false;
        if (!self.readOnly()) return true;
        self.note(if (self.state().?.kind == .subagent) "Read-only subagent inspection. Use :parent to return." else "Read-only task inspection. :rex open to participate in its Rex session.");
        return false;
    }
    fn canList(self: *Model) bool {
        if (self.bridge.client_mode != .task) return true;
        self.note("Task client locked to this task. Use the hub TUI for other tasks.");
        return false;
    }
    fn settings(self: *Model) ?wire.ModelSettingsSnapshot {
        return if (self.state()) |s| s.modelSettings else null;
    }
    fn matches(self: *Model) Filter.Matches {
        var result: Filter.Matches = .{};
        const s = self.state() orelse return result;
        var buffer: [8192]u8 = undefined;
        switch (self.view) {
            .tasks => if (s.tasks) |page| for (taskOrder(page)[0..page.items.len]) |index| {
                const item = page.items[index];
                const label = std.fmt.bufPrint(&buffer, "{s} {s} {s} {s} {s}", .{ item.agentName orelse "", item.title, item.chatId, item.machineId, item.cwd }) catch continue;
                result.add(self.filter, label, index);
            },
            .hosts => if (s.hosts) |hosts| for (hosts.items, 0..) |item, index| {
                const label = std.fmt.bufPrint(&buffer, "{s} {s} {s}", .{ item.machineId, @tagName(item.kind), @tagName(item.connection) }) catch continue;
                result.add(self.filter, label, index);
            },
            .models => if (self.settings()) |settings_value| for (settings_value.models, 0..) |item, index| {
                const label = std.fmt.bufPrint(&buffer, "{s}/{s} {s}", .{ item.provider, item.modelId, item.name }) catch continue;
                result.add(self.filter, label, index);
            },
            .chat, .tools, .brief, .rex, .help => {},
        }
        return result;
    }
    fn filterKey(self: *Model, key: vaxis.Key) void {
        const count = self.matches().len;
        if (key.matches(vaxis.Key.down, .{}) or key.matches('n', .{ .ctrl = true })) self.picker_index = @min(count -| 1, self.picker_index + 1) else if (key.matches(vaxis.Key.up, .{}) or key.matches('p', .{ .ctrl = true })) self.picker_index -|= 1 else if (self.filter.key(key)) self.picker_index = 0;
    }
    fn configure(self: *Model, selection: wire.ModelSelection) !void {
        if (!self.canWrite()) return;
        const current = self.settings() orelse {
            self.note("Model settings unavailable; open :model (requires an updated hub).");
            return;
        };
        if (self.locked() or self.settings_uncertain) {
            self.note("Resolve unconfirmed requests/settings before changing model or thinking.");
            return;
        }
        if (try self.bridge.configure(.{ .expected = current.selection, .selection = selection })) {
            self.pending_since = std.Io.Timestamp.now(self.bridge.io, .awake);
            self.show(.chat);
        } else self.note("Client request in flight; settings action not queued. Try again after its reply.");
    }
    fn cycleThinking(self: *Model) !void {
        if (!self.canWrite()) return;
        const current = self.settings() orelse {
            self.note("Open :model to read available settings first.");
            return;
        };
        for (current.models) |model| {
            if (!std.mem.eql(u8, model.provider, current.selection.provider) or !std.mem.eql(u8, model.modelId, current.selection.modelId)) continue;
            if (model.thinkingLevels.len == 1 and model.thinkingLevels[0] == current.selection.thinkingLevel) {
                self.note("This model has only one supported thinking level.");
                return;
            }
            var next = model.defaultThinkingLevel;
            for (model.thinkingLevels, 0..) |level, index| if (level == current.selection.thinkingLevel) {
                next = model.thinkingLevels[(index + 1) % model.thinkingLevels.len];
                break;
            };
            var selection = current.selection;
            selection.thinkingLevel = next;
            try self.configure(selection);
            return;
        }
        self.note("Selected model no longer in the hub catalog; choose :model.");
    }
    fn canNavigate(self: *Model) bool {
        if (self.selected_message != null) return false;
        return self.canList() and self.canInspect();
    }
    fn canInspect(self: *Model) bool {
        if (self.locked() or (self.settings_uncertain and !self.readOnly())) {
            self.note("Resolve saved requests/settings before switching or creating tasks.");
            return false;
        }
        if (self.editor.text.items.len != 0) {
            self.note("Unsent prompt preserved. Send or clear it before switching or creating tasks.");
            return false;
        }
        return true;
    }
    fn selectChat(self: *Model, id: []const u8) !void {
        if (!self.canNavigate()) return;
        if (try self.bridge.selectChat(id)) self.pending_since = std.Io.Timestamp.now(self.bridge.io, .awake) else self.note("Client request in flight; selection not queued.");
    }
    fn inspectChild(self: *Model, name: ?[]const u8) !void {
        if (!self.canInspect()) return;
        if (name == null and (self.state() == null or self.state().?.inspectParentChatId == null)) {
            self.note("Not inspecting a subagent. Use :subagent NAME first.");
            return;
        }
        if (try self.bridge.request(if (name != null) .subagent else .parent, name, null)) self.pending_since = std.Io.Timestamp.now(self.bridge.io, .awake) else self.note("Client request in flight; inspection not queued.");
    }
    fn taskPage(self: *Model, after: ?[]const u8) !void {
        if (!self.canList()) return;
        if (try self.bridge.tasks(after)) {
            self.pending_since = std.Io.Timestamp.now(self.bridge.io, .awake);
            self.view_claim = .tasks;
        } else self.note("Client request in flight; task read not queued.");
    }
    fn beginTaskForm(self: *Model, machine: ?[]const u8) !void {
        if (!self.canNavigate()) return;
        if (self.readOnly()) {
            self.note("Return to :hub to create a task.");
            return;
        }
        if (self.bridge.pending != null) {
            self.note("Client request in flight; creation composer not queued.");
            return;
        }
        if (machine) |id| {
            const text = try std.fmt.allocPrint(self.a, "{{\"title\":\"\",\"machineId\":\"{s}\",\"cwd\":\"\",\"problem\":\"\",\"description\":\"\"}}", .{id});
            defer self.a.free(text);
            try self.editor.set(text);
        }
        self.show(.chat);
        self.task_form = true;
        self.focus = .prompt;
        self.note("Paste JSON {title,problem?,description?,machineId?,cwd?}. Ctrl-S creates; :cancel clears. No input/generation.");
    }
    fn commandCreationDraft(self: *Model) bool {
        if (self.command_creation) return true;
        // A task draft discovered after reconnect has no local form to clear.
        return !self.task_form and (if (self.state()) |s| (if (s.draft) |d| d.kind == .task else false) else false);
    }
    fn canManageChild(self: *Model) bool {
        if (!self.canWrite()) return false;
        if (self.task_form) {
            self.note("Resolve the current task form first; :cancel clears only unsubmitted text.");
            return false;
        }
        if (self.locked() or self.settings_uncertain) {
            self.note("Resolve saved requests/settings before creating or opening children.");
            return false;
        }
        if (self.bridge.pending != null) {
            self.note("Client request in flight; child action not queued.");
            return false;
        }
        return true; // An unrelated unsent prompt is deliberately allowed.
    }
    fn newChild(self: *Model, problem: []const u8) !void {
        if (problem.len > 2048 or !std.unicode.utf8ValidateSlice(problem) or std.mem.indexOfAny(u8, problem, "\x00\r\n\x1b") != null) {
            self.note("Child problem must be 1..2048 UTF-8 bytes on one command line.");
            return;
        }
        if (!@import("managed_child.zig").problemText(problem)) {
            self.note("Usage: :new-child PROBLEM (1..2048 UTF-8 bytes, not just whitespace).");
            return;
        }
        if (!self.canManageChild()) return;
        if (try self.bridge.request(.newChild, problem, null)) {
            self.command_creation = true;
            self.pending_since = std.Io.Timestamp.now(self.bridge.io, .awake);
        } else self.note("Client request in flight; child creation not queued.");
    }
    fn openChild(self: *Model, child: []const u8) !void {
        if (!self.canManageChild()) return;
        const s = self.state() orelse return;
        if (!@import("managed_child.zig").precedes(.{ .string = s.chatId }, .{ .string = child })) {
            self.note("Use :child-open with a direct child's numeric chat ID.");
            return;
        }
        if (try self.bridge.childOpen(child)) self.pending_since = std.Io.Timestamp.now(self.bridge.io, .awake) else self.note("Client request in flight; child open not queued.");
    }
    fn submitTaskForm(self: *Model) !void {
        if (!self.canWrite() or self.locked() or self.settings_uncertain) {
            self.note("Resolve saved requests/settings before creating.");
            return;
        }
        const raw = std.json.parseFromSlice(std.json.Value, self.a, self.editor.text.items, .{}) catch {
            self.note("Invalid task JSON; composer unchanged.");
            return;
        };
        defer raw.deinit();
        if (!@import("task_brief.zig").form(raw.value)) {
            self.note("Use title <=200, problem <=2048, description <=8192 bytes; host/cwd together. Composer unchanged.");
            return;
        }
        const form = try wire.parseTaskCreationForm(self.a, self.editor.text.items);
        defer form.deinit();
        if (self.bridge.client_mode == .task) {
            const own = if (self.state()) |s| s.chatId else "";
            if (form.value.managedParentChatId == null or !std.mem.eql(u8, form.value.managedParentChatId.?, own)) {
                self.note("Task client locked: form must create a managed child of this agent.");
                return;
            }
        }
        if (try self.bridge.createForm(form.value)) self.pending_since = std.Io.Timestamp.now(self.bridge.io, .awake) else self.note("Client request in flight; creation not queued.");
    }
    fn createAt(self: *Model, json: []const u8) !void {
        if (!self.canNavigate()) return;
        const raw = std.json.parseFromSlice(std.json.Value, self.a, json, .{}) catch {
            self.note("Invalid :task-at JSON: use {machineId,cwd,title}.");
            return;
        };
        defer raw.deinit();
        if (!Bridge.validTaskTarget(raw.value)) {
            self.note("Invalid task target: full machine ID, absolute cwd, title up to 200 bytes required.");
            return;
        }
        const target = try wire.parseTaskCreationTarget(self.a, json);
        defer target.deinit();
        try self.createTask(target.value.title, target.value);
    }
    fn createTask(self: *Model, title: []const u8, target: ?wire.TaskCreationTarget) !void {
        if (!self.canNavigate()) return;
        if (self.readOnly()) {
            self.note("Return to :hub to create and open a Rex task.");
            return;
        }
        if (title.len == 0 or title.len > 200) {
            self.note("Task title must be 1 to 200 UTF-8 bytes.");
            return;
        }
        const started = if (target) |t| try self.bridge.createAt(t) else try self.bridge.request(.create, title, null);
        if (started) self.pending_since = std.Io.Timestamp.now(self.bridge.io, .awake) else self.note("Client request in flight; task creation not queued.");
    }
    fn issue(self: *Model, action: Action) !void {
        if (self.selected_message != null and action != .poll and action != .older and action != .latest) return;
        if (action == .send and self.queued_send) return; // Repeated Enter is not another message.
        if (action == .hosts and !self.canList()) return;
        if (action == .send and self.task_form) return self.submitTaskForm();
        if ((action == .send or action == .retry or action == .discard or action == .stop or action == .configure or action == .agentsmd) and !self.canWrite()) return;
        if (action == .retry and !self.uncertain and !self.context_draft) if (self.state()) |s| {
            if (s.draft == null) {
                self.note("No pending draft to retry. For a created child, use :child-open ID.");
                return;
            }
        };
        if (self.settings_uncertain and (action == .send or action == .retry or action == .agentsmd)) {
            self.note("Settings outcome unconfirmed; wait for a fresh observation before input.");
            return;
        }
        if (self.bridge.failed) {
            self.note("Client bridge lost; issued outcome unconfirmed. Detach and inspect saved drafts; no replay.");
            return;
        }
        if ((action == .send or action == .agentsmd) and self.locked()) {
            self.note("Saved/unconfirmed request locked: :retry or :discard; workspace instruction drafts only :discard");
            return;
        }
        if (action == .send and std.mem.trim(u8, self.editor.text.items, " \t\r\n").len == 0) return;
        if (action == .send and self.bridge.pending != null) {
            // No request ID/admission yet. Keep one immutable prompt locally,
            // then recheck the normal guards after the outstanding reply.
            self.queued_send = true;
            self.note("Message queued locally; Esc cancels before sending.");
            return;
        }
        if (action == .latest or action == .older or action == .send) {
            self.newer = null;
            self.latest_wanted = false;
            self.older_wanted = false;
            self.older_budget = 0;
        }
        const started = if (action == .older) try self.bridge.older(self.forwardBefore()) else try self.bridge.request(action, if (action == .send) self.editor.text.items else null, if (action == .poll) (self.scroll > 0 or self.history_browsing or self.selected_message != null or self.forward_view) else null);
        if (started) {
            self.pending_since = std.Io.Timestamp.now(self.bridge.io, .awake);
            if (action == .agentsmd) self.context_draft = true;
            self.view_claim = switch (action) {
                .hosts => .hosts,
                .models => .models,
                else => null,
            };
            if (action == .rexStatus or action == .rexInspect or action == .rexOpen) self.show(.rex);
            if (action == .send or action == .retry or action == .stop or action == .rexOpen) {
                if (self.terminal_status) |status| status.presentation.invalidate();
            }
        } else self.note("Client request in flight; action not queued. Try again after its reply.");
    }
    fn flushQueuedSend(self: *Model) !void {
        if (!self.queued_send or self.bridge.pending != null or self.selected_message != null) return;
        self.queued_send = false;
        try self.issue(.send); // Rechecks drafts, settings, authority and the fenced bridge.
        if (self.bridge.pending) |pending| if (pending.action == .send) self.note("Sending message; awaiting acknowledgement.");
    }
    fn quit(self: *Model, ctx: *fw.EventContext, force: bool) void {
        self.queued_send = false; // A detach attempt must not send later while protecting unsaved text.
        self.latest_wanted = false;
        const saved = if (self.state()) |s| (if (s.draft) |draft| draft.saved and (draft.kind == .input or (self.task_form and draft.kind == .task)) else false) else false;
        if (!force and self.editor.text.items.len > 0 and !saved) {
            self.note("Prompt has no confirmed saved draft. :send / :retry, or :q! to detach without it.");
            return;
        }
        ctx.quit = true;
    }
    fn observeCompletionNames(self: *Model) void {
        const s = self.state() orelse return;
        const parent = s.inspectParentChatId orelse s.chatId;
        if (self.completion_names.select(parent)) self.completion.reset();
        if (s.inspectParentChatId != null) {
            // :subagent from inspection selects a sibling, not a grandchild.
            if (s.agentName) |name| self.completion_names.add(name);
        } else if (s.subagents) |children| {
            if (std.mem.eql(u8, children.chatId, parent)) for (children.items) |child| {
                if (child.agentName) |name| self.completion_names.add(name);
            };
        }
    }
    fn ex(self: *Model, ctx: *fw.EventContext) !void {
        if (self.command_overflow) {
            self.note("Command limit exceeded; Backspace to correct or Esc to cancel. Nothing submitted.");
            return;
        }
        defer {
            self.command_mode = false;
            self.command.clearRetainingCapacity();
        }
        const parsed = Commands.parse(self.command.items);
        if (self.selected_message != null and !(if (parsed) |command| Commands.get(command.id).selected else false)) {
            return self.note("Message selected: Esc returns to the prompt; only history, help and detach commands are available.");
        }
        const command = parsed orelse return self.note("Unknown command. :help shows the supported Vim and client commands.");
        const arg = command.arg;
        switch (command.id) {
            .sidebar_toggle => self.sidebar_override = !self.sidebar_visible,
            .tools => self.show(.tools),
            .new_child => try self.newChild(arg),
            .child_open => try self.openChild(std.mem.trim(u8, arg, " ")),
            .new => try self.beginTaskForm(null),
            .hosts => try self.issue(.hosts),
            .brief => self.show(.brief),
            .cancel => if (!self.task_form) {
                self.note("No unsubmitted task form to clear.");
            } else if (self.locked() or self.bridge.pending != null) {
                self.note("Resolve the creation request with :retry or :discard first.");
            } else {
                try self.editor.set("");
                self.task_form = false;
                self.note("Unsubmitted task form cleared; no task requested.");
            },
            .mouse_toggle => {
                self.mouse_tracking = !self.mouse_tracking;
                if (self.terminal_status) |status| try status.vx.setMouseMode(status.writer, self.mouse_tracking);
                self.note(if (self.mouse_tracking) "Mouse wheel reporting enabled; use terminal selection override (usually Shift-drag) to copy." else "Terminal mouse selection enabled; drag and use your terminal's Copy action. Ctrl-U/D scrolls history.");
            },
            .parent => try self.inspectChild(null),
            .subagent => if (arg.len == 0) {
                self.note("Use :subagent NAME, for example :subagent DS001.");
            } else {
                const name = std.mem.trim(u8, arg, " ");
                if (!wire.validAgentNameQuery(.{ .string = name })) self.note("Use :subagent NAME (case-insensitive).") else try self.inspectChild(name);
            },
            .tasks => try self.taskPage(null),
            .task_at => try self.createAt(arg),
            .task => try self.createTask(std.mem.trim(u8, arg, " "), null),
            .select => {
                const id = std.mem.trim(u8, arg, " ");
                if (!wire.validPiId(.{ .string = id })) self.note("Use :select with a positive chat ID from :tasks.") else try self.selectChat(id);
            },
            .hub => if (self.state()) |s| try self.selectChat(s.hubChatId),
            .rex_status => try self.issue(.rexStatus),
            .rex_inspect => try self.issue(.rexInspect),
            .rex_open => try self.issue(.rexOpen),
            .model => try self.issue(.models),
            .quit => self.quit(ctx, false),
            .quit_force => self.quit(ctx, true),
            .help => self.show(.help),
            .send => try self.issue(.send),
            .agentsmd => try self.issue(.agentsmd),
            .retry => try self.issue(.retry),
            .discard => try self.issue(.discard),
            .stop => try self.issue(.stop),
            .older => try self.issue(.older),
            .latest => try self.issue(.latest),
        }
    }
    fn viewKey(self: *Model, key: vaxis.Key) !void {
        if (key.matches(vaxis.Key.escape, .{}) or (self.view.paged() and key.matches('q', .{}))) return self.show(.chat);
        if (self.view.paged() and self.pager.key(key)) return;
        switch (self.view) {
            .chat => unreachable,
            .tools, .brief, .help => {},
            .rex => if (key.matches('s', .{})) try self.issue(.rexStatus) else if (key.matches('i', .{})) try self.issue(.rexInspect) else if (key.matches('o', .{})) try self.issue(.rexOpen),
            .hosts => {
                const hosts = if (self.state()) |s| s.hosts orelse return else return;
                if (key.matches('r', .{ .ctrl = true })) try self.issue(.hosts) else if (key.matches(vaxis.Key.enter, .{})) {
                    if (self.matches().raw(self.picker_index)) |raw| try self.beginTaskForm(hosts.items[raw].machineId);
                } else self.filterKey(key);
            },
            .tasks => {
                const page = if (self.state()) |s| s.tasks orelse return else return;
                if (key.matches('f', .{ .ctrl = true })) {
                    if (page.next) |next| try self.taskPage(next);
                } else if (key.matches('r', .{ .ctrl = true })) try self.taskPage(null) else if (key.matches(vaxis.Key.enter, .{})) {
                    if (self.matches().raw(self.picker_index)) |raw| try self.selectChat(page.items[raw].chatId);
                } else self.filterKey(key);
            },
            .models => {
                const current = self.settings() orelse return;
                if (key.matches(vaxis.Key.enter, .{})) {
                    const raw = self.matches().raw(self.picker_index) orelse return;
                    const model = current.models[raw];
                    var level = model.defaultThinkingLevel;
                    for (model.thinkingLevels) |supported| if (supported == current.selection.thinkingLevel) {
                        level = supported;
                        break;
                    };
                    try self.configure(.{ .provider = model.provider, .modelId = model.modelId, .thinkingLevel = level });
                } else self.filterKey(key);
            },
        }
    }
    fn press(self: *Model, ctx: *fw.EventContext, key: vaxis.Key) !void {
        self.message_click = null;
        if (self.paste_mode) {
            if (self.selected_message == null and !self.reject_paste and !self.paste_overflow) {
                const text = if (key.matches(vaxis.Key.enter, .{})) "\r" else if (key.matches('j', .{ .ctrl = true })) "\n" else if (key.matches(vaxis.Key.tab, .{})) "    " else key.text orelse "";
                const existing = if (self.filter_paste) self.filter.len else self.editor.text.items.len;
                const limit: usize = if (self.filter_paste) 256 else Editor.limit;
                if (self.paste_buffer.items.len + text.len + existing > limit) self.paste_overflow = true else try self.paste_buffer.appendSlice(self.a, text);
            }
            return;
        }
        if (key.matches('c', .{ .ctrl = true })) {
            self.quit(ctx, false);
            return;
        }
        if (self.selected_message != null and !self.command_mode and self.view == .chat) {
            try self.selectedKey(ctx, key);
            return;
        }
        if (self.selected_message == null and self.queued_send and !self.command_mode and key.matches(vaxis.Key.escape, .{})) {
            self.queued_send = false;
            self.editor.mode = .normal;
            self.note("Queued send cancelled; prompt preserved.");
            return;
        }
        if (self.view != .chat) return self.viewKey(key);
        if (self.selected_message == null and !self.command_mode and key.matches(vaxis.Key.tab, .{ .shift = true })) {
            try self.cycleThinking();
            return;
        }
        if (key.matches(vaxis.Key.f1, .{})) {
            self.show(.help);
            return;
        }
        if (self.command_mode) {
            if (key.matches(vaxis.Key.tab, .{}) or key.matches(vaxis.Key.tab, .{ .shift = true })) {
                self.observeCompletionNames();
                try self.completion.complete(self.a, &self.command, &self.completion_names, key.mods.shift);
                return;
            }
            self.completion.reset(); // Editing, Enter and Escape end the frozen cycle.
            if (key.matches(vaxis.Key.escape, .{})) {
                self.command_mode = false;
                self.command.clearRetainingCapacity();
                self.command_overflow = false;
            } else if (key.matches(vaxis.Key.enter, .{})) try self.ex(ctx) else if (key.matches(vaxis.Key.backspace, .{})) {
                var it = vaxis.unicode.graphemeIterator(self.command.items);
                var last: usize = 0;
                while (it.next()) |g| last = g.start;
                self.command.shrinkRetainingCapacity(last);
                self.command_overflow = false;
            } else if (!key.mods.ctrl and !key.mods.alt) {
                if (key.text) |text| {
                    if (std.unicode.utf8ValidateSlice(text) and std.mem.indexOfAny(u8, text, "\x00\r\n\x1b") == null) {
                        // Only the required-problem command gets a larger buffer.
                        // Check the prospective prefix too (a key can carry a chunk).
                        const prefix = "new-child ";
                        const head = @min(self.command.items.len, prefix.len);
                        const child_command = std.mem.eql(u8, self.command.items[0..head], prefix[0..head]) and
                            (head == prefix.len or (text.len >= prefix.len - head and std.mem.startsWith(u8, text, prefix[head..])));
                        const limit: usize = if (child_command) prefix.len + 2048 else 256;
                        if (self.command.items.len + text.len <= limit) {
                            try self.command.appendSlice(self.a, text);
                        } else {
                            self.command_overflow = true;
                            self.note("Command limit exceeded; Backspace to correct or Esc to cancel. Nothing submitted.");
                        }
                    }
                }
            }
            return;
        }
        const normal = self.focus == .chat or self.editor.mode != .insert or self.locked() or self.readOnly();
        if (normal and self.chatInteractive() and key.matches('p', .{ .ctrl = true })) {
            self.traverseMessage(true);
            return;
        }
        if (normal and self.leader) {
            self.leader = false;
            if (key.matches('t', .{})) try self.taskPage(null) else if (key.matches('m', .{})) try self.issue(.models) else if (key.matches('n', .{})) try self.beginTaskForm(null);
            return;
        }
        if (key.matches(vaxis.Key.enter, .{ .shift = true }) and self.focus == .prompt) {
            if (!self.locked() and !self.readOnly()) {
                self.editor.mode = .insert;
                try self.editor.insert("\n");
            }
            return;
        }
        if (key.matches('s', .{ .ctrl = true }) or (self.focus == .prompt and key.matches(vaxis.Key.enter, .{}))) {
            try self.issue(.send);
            return;
        }
        if (normal and key.matches(' ', .{})) {
            self.leader = true;
            return;
        }
        if (normal and key.matches(':', .{})) {
            self.completion.reset();
            self.command_mode = true;
            return;
        }
        if (normal and key.matches('v', .{})) {
            if (!self.canWrite()) return;
            if (self.locked() or self.bridge.pending != null) {
                self.note("Editor unavailable while a request is pending or the prompt is locked.");
                return;
            }
            self.external_edit = true;
            ctx.quit = true; // Stop/join terminal input before giving the TTY to $EDITOR.
            return;
        }
        if (normal and self.window_prefix) {
            self.window_prefix = false;
            if (key.matches('k', .{})) self.focus = .chat else if (key.matches('j', .{})) self.focus = .prompt else if (key.matches('w', .{}) or key.matches('w', .{ .ctrl = true })) self.focus = if (self.focus == .chat) .prompt else .chat;
            return;
        }
        if (normal and key.matches('w', .{ .ctrl = true })) {
            self.window_prefix = true;
            return;
        }
        if (normal and key.matches(vaxis.Key.tab, .{})) {
            self.focus = if (self.focus == .chat) .prompt else .chat;
            return;
        }
        const up = key.matches(vaxis.Key.page_up, .{}) or (normal and (key.matches('u', .{ .ctrl = true }) or key.matches('b', .{ .ctrl = true })));
        const down = key.matches(vaxis.Key.page_down, .{}) or (normal and (key.matches('d', .{ .ctrl = true }) or key.matches('f', .{ .ctrl = true })));
        if (up or down) {
            const amount = @max(1, if (key.matches('u', .{ .ctrl = true }) or key.matches('d', .{ .ctrl = true })) self.chat_height / 2 else self.chat_height);
            self.scrollChat(up, amount);
            return;
        }
        if (self.focus == .chat) {
            const cp = key.codepoint;
            if (cp >= '1' and cp <= '9') {
                self.chat_count = @min(9999, self.chat_count * 10 + cp - '0');
                return;
            }
            const count = @max(1, self.chat_count);
            self.chat_count = 0;
            if (key.matches('k', .{}) or key.matches(vaxis.Key.up, .{})) self.scrollChat(true, count) else if (key.matches('j', .{}) or key.matches(vaxis.Key.down, .{})) self.scrollChat(false, count) else if (key.matches('G', .{})) {
                self.scroll = 0;
                try self.issue(.latest);
            } else if (key.matches('g', .{})) {
                if (self.chat_g) self.scrollChat(true, self.scroll_max);
                self.chat_g = !self.chat_g;
                return;
            } else if (key.matches('i', .{})) {
                self.focus = .prompt;
                if (!self.locked() and !self.readOnly()) try self.editor.key(key);
            }
            self.chat_g = false;
            return;
        }
        if (!self.locked() and !self.readOnly()) try self.editor.key(key) else if (key.matches(vaxis.Key.escape, .{})) self.editor.mode = .normal;
    }
    fn event(ptr: *anyopaque, ctx: *fw.EventContext, ev: fw.Event) !void {
        const self: *Model = @ptrCast(@alignCast(ptr));
        defer if (self.terminal_status) |status| {
            status.publish(.{
                .online = self.online,
                .fenced = self.bridge.failed,
                .unresolved_input = self.uncertain or (if (self.state()) |s| s.draft != null else false),
                .settings_uncertain = self.settings_uncertain,
            }, std.Io.Timestamp.now(ctx.io, .awake)) catch {};
        };
        switch (ev) {
            .init => {
                // Wheel reporting stays enabled across focus/mode changes and
                // editor re-entry unless the user explicitly opts out.
                if (self.terminal_status) |status| try status.vx.setMouseMode(status.writer, self.mouse_tracking);
                try ctx.requestFocus(self.widget());
                try self.issue(.poll);
                try ctx.tick(50, self.widget());
            },
            .tick => {
                const was_animated = self.animating();
                const was_fresh = self.freshActivity();
                const was_loading = self.loadingOlder();
                const previous_frame = self.frame;
                self.frame = @intCast(@divFloor(@max(0, self.animation_epoch.durationTo(std.Io.Timestamp.now(ctx.io, .awake)).nanoseconds), 50 * std.time.ns_per_ms));
                self.animations.advance(self.frame, self.freshBusy());
                if (was_animated or self.animating() or self.sidebarFlickerChanged(previous_frame) or was_fresh != self.freshActivity() or was_loading != self.loadingOlder()) ctx.redraw = true;
                if (stopping.load(.monotonic)) {
                    ctx.quit = true;
                    return;
                }
                const action: ?Action = if (self.bridge.pending) |p| p.action else null;
                const received = self.bridge.poll() catch {
                    self.online = false;
                    if (self.terminal_status) |status| status.presentation.invalidate();
                    self.note(if (self.queued_send) "Client bridge lost; queued message not sent. Prompt preserved; detach with :q!." else "Client bridge lost; outcome unconfirmed. Saved drafts remain. Detach with :q.");
                    self.queued_send = false;
                    self.older_wanted = false;
                    self.auto_older = false;
                    self.latest_wanted = false;
                    self.older_check_rows = null;
                    self.selection_older = false;
                    self.newer = null;
                    ctx.redraw = true;
                    try ctx.tick(50, self.widget());
                    return;
                };
                if (received) |response| {
                    // Leave a usable idle interval after each observation; a
                    // slow read must not trigger an immediate new poll.
                    self.ticks = 0;
                    ctx.redraw = true;
                    const claim = self.view_claim; // Owned by this reply's request.
                    self.view_claim = null;
                    if (response.value == .case1) {
                        self.latest_wanted = false;
                        if (self.auto_older and action == .older) self.older_failed = true;
                        self.auto_older = false;
                        self.older_wanted = false;
                        self.older_budget = 0;
                        self.older_check_rows = null;
                        self.selection_older = false;
                        if (self.newer) |*gesture| gesture.phase = .held; // Ctrl-N retries from its cursor.
                        if (self.queued_send) {
                            const message = try std.fmt.allocPrint(self.a, "Queued message not sent; prompt preserved. {s}", .{response.value.case1.@"error"});
                            defer self.a.free(message);
                            self.note(message);
                            self.queued_send = false;
                        } else self.note(response.value.case1.@"error");
                        self.online = false;
                        if (self.terminal_status) |status| status.presentation.invalidate();
                        if (action == .send or action == .retry or action == .create) self.uncertain = !(response.value.case1.notSent orelse false);
                        if (action == .newChild) {
                            const not_sent = response.value.case1.notSent orelse false;
                            // A preflight rejection clears only this new command's
                            // uncertainty, never an already saved recovery draft.
                            const has_draft = if (self.state()) |s| s.draft != null else false;
                            if (!not_sent) self.uncertain = true else if (!has_draft) {
                                self.uncertain = false;
                                self.command_creation = false;
                            }
                        }
                        if (action == .configure) self.settings_uncertain = true;
                        response.deinit();
                    } else success: {
                        var s = response.value.case0.snapshot;
                        const command_creation = self.commandCreationDraft();
                        if (action == .newer) {
                            if (!self.acceptNewer(s)) {
                                response.deinit();
                                break :success;
                            }
                            // Reply-only fields must never leak into ordinary snapshots.
                            s.newerAfter = null;
                            s.newerFound = null;
                            s.newerNext = null;
                        }
                        const navigation = action == .select or action == .subagent or action == .parent or (if (self.state()) |prior| !std.mem.eql(u8, prior.chatId, s.chatId) else false);
                        if (navigation) self.clearSelection(false);
                        // Samples/ACKs still belong to the helper's old page after
                        // a nonmutating forward read. Copy only our retained viewport
                        // into their owned arena, keeping all fresh status fields.
                        if ((self.forward_view or self.newerActive()) and action != .newer and action != .older and action != .latest and !navigation) {
                            const prior = self.state().?;
                            const bytes = try std.json.Stringify.valueAlloc(self.a, prior.entries, .{});
                            defer self.a.free(bytes);
                            s.entries = try std.json.parseFromSliceLeaky([]const wire.TuiEntry, response.arena.allocator(), bytes, .{ .allocate = .alloc_always });
                            s.hasOlder = prior.hasOlder;
                            s.historical = prior.historical;
                        }
                        const automatic_older = action == .older and (self.auto_older or self.forward_view);
                        if (automatic_older) {
                            if (self.state()) |prior| if (s.entries.len == 0 or (prior.entries.len > 0 and s.entries[s.entries.len - 1].id >= prior.entries[0].id)) {
                                // Empty/overlapping replies must not replace the retained
                                // anchor or duplicate a cached page. Require fresh intent.
                                self.auto_older = false;
                                self.older_wanted = false;
                                self.older_budget = 0;
                                self.older_check_rows = null;
                                self.selection_older = false;
                                self.older_failed = s.hasOlder;
                                self.note(if (s.hasOlder) "Older history made no progress; scroll up to retry." else "Start of history.");
                                self.snapshot.?.value.case0.snapshot.hasOlder = s.hasOlder;
                                response.deinit();
                                break :success;
                            };
                            try self.acceptOlder(s);
                            self.forward_view = false;
                        }
                        if (navigation or action == .latest or (action == .older and !automatic_older) or action == .send or (action == .retry and !command_creation)) {
                            // A down gesture during manual :older still means
                            // return live after that page replacement finishes.
                            const return_at_bottom = action == .older and self.latest_wanted;
                            self.resetHistory();
                            self.latest_wanted = return_at_bottom;
                        }
                        if (navigation or action == .latest) self.forward_view = false;
                        if (self.snapshot == null or navigation) self.animations.attach(self.frame, !std.mem.eql(u8, s.chatId, s.hubChatId));
                        if (action == .poll or action == .latest or navigation) self.activity_seen = self.frame;
                        if (self.terminal_status) |status| try status.identity(rune(s), TerminalStatus.problem(s));
                        if (navigation) {
                            // Help is the same for every chat; other views showed the old one.
                            if (self.view != .help) self.show(.chat);
                            self.task_form = false;
                            self.command_creation = false;
                            self.scroll = 0;
                            self.focus = .prompt;
                            self.uncertain = false;
                            self.settings_uncertain = s.settingsPending orelse false;
                            try self.editor.set(if (s.draft) |draft| (if (draft.kind == .task) "" else draft.text) else "");
                            if (self.terminal_status) |status| status.presentation = .{};
                        }
                        if (claim) |picker| {
                            self.show(picker);
                            self.filter.clear();
                            self.picker_index = 0;
                            if (picker == .models) if (s.modelSettings) |settings_value| for (settings_value.models, 0..) |model, index| {
                                if (std.mem.eql(u8, model.provider, settings_value.selection.provider) and std.mem.eql(u8, model.modelId, settings_value.selection.modelId)) {
                                    self.picker_index = index;
                                    break;
                                }
                            };
                        }
                        if (action == .create) {
                            self.uncertain = false;
                            if (self.task_form) {
                                try self.editor.set("");
                                self.task_form = false;
                            }
                        }
                        if (action == .newChild) {
                            self.uncertain = false;
                            self.command_creation = false;
                        }
                        // Only a fresh observation updates the indicator: action
                        // ACKs and older pages can carry cached display fields.
                        if (action == .poll or action == .latest) {
                            if (self.terminal_status) |status| status.presentation.observe(s.agentStatus, std.Io.Timestamp.now(ctx.io, .awake));
                        }
                        if (s.settingsPending) |pending| self.settings_uncertain = pending else if (s.modelSettings != null and (action == .poll or action == .latest or action == .models or action == .configure)) self.settings_uncertain = false;
                        if (self.snapshot == null and s.draft != null and s.draft.?.kind != .task) try self.editor.set(s.draft.?.text);
                        if (action == .send or action == .retry or action == .discard) {
                            self.uncertain = false;
                            if (!self.context_draft and !command_creation) {
                                self.task_form = false;
                                try self.editor.set("");
                                self.scroll = 0;
                            }
                        }
                        if (action == .send or action == .retry or action == .discard) self.command_creation = false;
                        if (!self.task_form) if (s.draft) |d| {
                            if (d.kind == .task) self.command_creation = true;
                        };
                        self.context_draft = if (s.draft) |d| d.kind == .instructions else false;
                        if ((action == .older and !automatic_older) or action == .latest) self.scroll = 0;
                        if (action != .poll or self.state() == null or !std.mem.eql(u8, self.state().?.notice, s.notice)) self.note(s.notice);
                        if (self.snapshot) |old| old.deinit();
                        self.snapshot = response;
                        self.snapshot.?.value.case0.snapshot = s;
                        self.reconcileSelection();
                        self.observeCompletionNames();
                        self.online = true;
                        self.animations.advance(self.frame, self.freshBusy());
                        try self.flushQueuedSend(); // Explicit sends take priority over background polling.
                    }
                }
                try self.flushLatest(); // Return at the bottom, behind any explicit queued send.
                try self.flushNewer(); // One bounded read intent, serialized behind pending reads.
                try self.flushOlder(); // Only explicit upward intent; never a polling crawl.
                self.ticks += 1;
                if (self.ticks % 10 == 0 and self.bridge.pending == null and !self.command_mode and !self.leader and !self.paste_mode and !self.view.pausesPolls()) {
                    try self.issue(.poll);
                }
                // Only actionable transport state is shown; routine in-flight
                // reads never flash a waiting label or displace footer content.
                if (self.transportStatus(std.Io.Timestamp.now(ctx.io, .awake)) != self.shown_transport) ctx.redraw = true;
                try ctx.tick(50, self.widget());
            },
            .key_press => |key| {
                // Give explicit input a quiet interval instead of starting a
                // background poll between the final typed character and Enter.
                // An already-issued request is never cancelled or replayed.
                self.ticks = 0;
                if (self.terminal_status) |status| status.presentation.acknowledge();
                const prior_cursor = self.editor.cursor;
                const prior_length = self.editor.text.items.len;
                self.press(ctx, key) catch |err| {
                    if (err == error.PromptTooLarge) self.note("Prompt limit: 16 KiB. Paste/edit refused; nothing submitted.") else if (err == error.InvalidUtf8) self.note("Invalid UTF-8 input refused; prompt unchanged.") else return err;
                };
                if (prior_cursor != self.editor.cursor or prior_length != self.editor.text.items.len) self.message_hit_height = 0;
                ctx.consumeAndRedraw();
            },
            .paste_start => {
                self.message_click = null;
                if (self.terminal_status) |status| status.presentation.acknowledge();
                self.paste_mode = true;
                self.leader = false;
                self.filter_paste = self.view.picker();
                self.reject_paste = self.selected_message != null or self.command_mode or (!self.filter_paste and (self.view != .chat or self.locked() or self.readOnly()));
                self.paste_overflow = false;
                self.paste_buffer.clearRetainingCapacity();
            },
            .paste_end => {
                self.ticks = 0;
                if (self.paste_overflow) self.note(if (self.filter_paste) "Search limit: 256 bytes; paste refused." else "Paste exceeds 16 KiB; entire paste refused, prompt unchanged.") else if (!self.reject_paste and self.filter_paste) {
                    if (self.filter.key(.{ .codepoint = 0, .text = self.paste_buffer.items })) {
                        self.picker_index = 0;
                    }
                } else if (!self.reject_paste and self.selected_message == null and !self.locked() and !self.readOnly()) {
                    self.editor.paste(self.paste_buffer.items) catch |err| {
                        if (err == error.PromptTooLarge or err == error.InvalidUtf8) self.note("Invalid or oversized paste refused in full; prompt unchanged.") else return err;
                    };
                }
                self.message_hit_height = 0;
                self.paste_mode = false;
                self.reject_paste = false;
                self.paste_buffer.clearRetainingCapacity();
                ctx.consumeAndRedraw();
            },
            .paste => self.note("Clipboard replies ignored; use terminal bracketed paste."),
            .focus_out, .mouse_leave => self.message_click = null,
            .mouse => |mouse| {
                const clicked = self.messageClick(mouse);
                if (!self.mouse_tracking) return;
                // Like typing, pointer gestures get a quiet polling interval.
                // Do not start a background page refresh between down/up or
                // repeatedly repaint history while the user is dragging text.
                self.ticks = 0;
                if (self.view.paged()) {
                    if (mouse.button == .wheel_up) self.pager.by(true, 3) else if (mouse.button == .wheel_down) self.pager.by(false, 3) else return;
                } else if (self.chatInteractive() and !self.command_mode and !self.paste_mode) {
                    if (mouse.button == .wheel_up) self.scrollChat(true, 3) else if (mouse.button == .wheel_down) self.scrollChat(false, 3) else if (clicked) |id| self.selectMessage(id, false) else return;
                } else return;
                // Press/drag/modified reports have no selection, editor, read or
                // redraw effects. The terminal owns text selection and copying.
                if (self.terminal_status) |status| status.presentation.acknowledge();
                ctx.consumeAndRedraw();
            },
            else => {},
        }
    }
    // Heading, search line, the window of matches that holds the selection,
    // then the hint, the notice and the key line.
    fn drawPicker(self: *Model, ctx: fw.DrawContext, surface: fw.Surface, picker: Picker) !void {
        const h = surface.size.height;
        line(ctx, surface, 1, 1, picker.heading, accent, null, 0);
        line(ctx, surface, 1, 2, try std.fmt.allocPrint(ctx.arena, "Search: {s}", .{self.filter.query()}), base, null, 0);
        if (picker.items) |items| {
            if (items.len == 0) line(ctx, surface, 1, 3, picker.empty, dim, null, 0);
            const count = (h - 6) / picker.lines;
            const start = (self.picker_index + 1) -| count;
            for (items[start..@min(items.len, start + count)], start..) |item, index| {
                const y: u16 = @intCast(3 + picker.lines * (index - start));
                var style = base;
                style.reverse = index == self.picker_index;
                line(ctx, surface, 1, y, try std.fmt.allocPrint(ctx.arena, "{s} {s}", .{ if (index == self.picker_index) ">" else " ", item.text }), style, null, 0);
                for (item.details, 1..) |detail, offset| line(ctx, surface, 1, @intCast(y + offset), detail, dim, null, 0);
            }
        }
        if (picker.hint) |hint| line(ctx, surface, 1, h - 3, hint, dim, null, 0);
        line(ctx, surface, 1, h - 2, self.notice[0..self.notice_len], dim, null, 0);
        line(ctx, surface, 1, h - 1, picker.keys, accent, null, 0);
    }
    fn draw(ptr: *anyopaque, ctx: fw.DrawContext) std.mem.Allocator.Error!fw.Surface {
        const self: *Model = @ptrCast(@alignCast(ptr));
        self.message_hit_height = 0;
        self.newest_visible_message = null;
        self.sidebar_flickering = false;
        self.shown_transport = self.transportStatus(std.Io.Timestamp.now(self.bridge.io, .awake));
        const frame = frameSize(ctx.max.width orelse 80, ctx.max.height orelse 24);
        const w = frame.w;
        const h = frame.h;
        if (w != self.message_frame_width or h != self.message_frame_height or !self.chatInteractive()) self.message_click = null;
        self.message_frame_width = w;
        self.message_frame_height = h;
        var surface = try fw.Surface.init(ctx.arena, self.widget(), .{ .width = w, .height = h });
        @memset(surface.buffer, .{ .style = base });
        if (w == 0 or h == 0) return surface;
        if (w < min_chat_width or h < 9) {
            line(ctx, surface, 0, 0, "Resize to 20 x 9", accent, null, 0);
            return surface;
        }
        const s = self.state();
        const status_bar = if (self.bridge.client_mode == .hub) hub_bar else bar;
        const title = try std.fmt.allocPrint(ctx.arena, " deck / {s} · {s} · chat {s} · {s} [{s}]", .{ if (self.bridge.client_mode == .hub) "hub" else "task / Rex locked", if (s) |v| v.title else "connecting", if (s) |v| v.chatId else "?", if (s) |v| v.model else "", if (self.settings()) |settings_value| @tagName(settings_value.selection.thinkingLevel) else "thinking unavailable" });
        for (0..w) |x| surface.writeCell(@intCast(x), 0, .{ .style = status_bar });
        line(ctx, surface, 0, 0, title, status_bar, null, 0);
        switch (self.view) {
            .chat => {},
            .tasks => {
                var items: std.ArrayList(PickerItem) = .empty;
                const page = if (s) |snap| snap.tasks else null;
                if (page) |tasks| {
                    const found = self.matches();
                    for (found.items[0..found.len]) |item| {
                        const task = tasks.items[item.index];
                        const parent = if (task.managedParentChatId) |id| try std.fmt.allocPrint(ctx.arena, " managed child of {s}", .{id}) else if (task.parentChatId) |id| try std.fmt.allocPrint(ctx.arena, " captured child of {s}", .{id}) else "";
                        try items.append(ctx.arena, .{
                            .text = try std.fmt.allocPrint(ctx.arena, "{s} [{s}]{s} {s} · {s}", .{ task.chatId, if (task.kind == .main) "hub" else @tagName(task.kind), parent, task.agentName orelse "unnamed", task.title }),
                            .details = try ctx.arena.dupe([]const u8, &.{
                                try std.fmt.allocPrint(ctx.arena, "  saved {s}:{s}", .{ task.machineId, task.cwd }),
                                try std.fmt.allocPrint(ctx.arena, "  link {s} · agent {s} · saved Rex {s}", .{ if (task.connection) |v| @tagName(v) else "unknown", if (task.activity) |v| @tagName(v) else "unknown", task.rexState orelse "unknown" }),
                            }),
                        });
                    }
                }
                try self.drawPicker(ctx, surface, .{
                    .heading = "TASKS · filter this page · samples are not task lifecycle",
                    .items = if (page != null) items.items else null,
                    .lines = 3,
                    .empty = "No matches on this page. Ctrl-U clears search.",
                    .hint = if (page) |tasks| (if (tasks.next != null) "More pages: Ctrl-F · first page: Ctrl-R" else "Last page · first page: Ctrl-R") else null,
                    .keys = "Type to filter · arrows/Ctrl-N/P · Enter inspect · Esc close",
                });
                return surface;
            },
            .hosts => {
                var items: std.ArrayList(PickerItem) = .empty;
                const hosts = if (s) |snap| snap.hosts else null;
                if (hosts) |list| {
                    const found = self.matches();
                    for (found.items[0..found.len]) |item| {
                        const host = list.items[item.index];
                        try items.append(ctx.arena, .{ .text = try std.fmt.allocPrint(ctx.arena, "{s} · {s} · {s} · Rex {s}", .{ host.machineId, @tagName(host.kind), @tagName(host.connection), if (host.rex) "approved" else "not approved" }) });
                    }
                }
                try self.drawPicker(ctx, surface, .{
                    .heading = "HOSTS · sampled connection is not readiness",
                    .items = if (hosts != null) items.items else null,
                    .hint = "Sample only; offline tasks stay bound. No fallback or enrollment.",
                    .keys = "Type to filter · arrows/Ctrl-N/P · Enter choose · Ctrl-R refresh · Esc",
                });
                return surface;
            },
            .models => {
                var items: std.ArrayList(PickerItem) = .empty;
                const settings_value = self.settings();
                if (settings_value) |catalog| {
                    const found = self.matches();
                    for (found.items[0..found.len]) |item| {
                        const model = catalog.models[item.index];
                        const current = std.mem.eql(u8, model.provider, catalog.selection.provider) and std.mem.eql(u8, model.modelId, catalog.selection.modelId);
                        const default_model = std.mem.eql(u8, model.provider, catalog.defaultModel.provider) and std.mem.eql(u8, model.modelId, catalog.defaultModel.modelId);
                        try items.append(ctx.arena, .{ .text = try std.fmt.allocPrint(ctx.arena, "{s}/{s} · {s}{s}{s}", .{ model.provider, model.modelId, model.name, if (current) " [selected]" else "", if (default_model) " [hub default]" else "" }) });
                    }
                }
                try self.drawPicker(ctx, surface, .{
                    .heading = "MODELS · hub catalog (account access not guaranteed)",
                    .items = if (settings_value != null) items.items else null,
                    .keys = if (self.readOnly()) "Read-only settings · Esc close · :rex open to participate" else "Type to filter · arrows/Ctrl-N/P · Enter select · Esc · idle chats only",
                });
                return surface;
            },
            .tools => {
                line(ctx, surface, 2, 1, try std.fmt.allocPrint(ctx.arena, "TOOLS · chat {s} · {s}", .{ if (s) |snap| snap.chatId else "?", if (self.online) "read only" else "STALE observation" }), Theme.orange, null, 0);
                line(ctx, surface, 2, 2, "Enabled = model-visible, not a health check.", dim, null, 0);
                var detail: std.ArrayList(Row) = .empty;
                try inventoryRows(ctx, &detail, s, w - 4, false, self.freshActivity());
                self.pager.draw(ctx, surface, detail.items, 2, 4, h - 6, w - 2);
                line(ctx, surface, 1, h - 1, try std.fmt.allocPrint(ctx.arena, "j/k · PgUp/PgDn · g/G · Esc close   {d}/{d}", .{ self.pager.scroll + 1, self.pager.max + 1 }), accent, null, 0);
                return surface;
            },
            .brief => {
                line(ctx, surface, 1, 2, "TASK BRIEF · immutable creation snapshot · read only", accent, null, 0);
                var detail: std.ArrayList(Row) = .empty;
                if (s) |snap| {
                    try rows(ctx, &detail, snap.title, w - 4, accent);
                    if (snap.brief) |brief| {
                        try rows(ctx, &detail, try std.fmt.allocPrint(ctx.arena, "Problem:\n{s}\nDescription:\n{s}", .{ brief.problem orelse "", brief.description orelse "" }), w - 4, base);
                    } else try rows(ctx, &detail, "No structured brief saved (legacy/title-only task).", w - 4, dim);
                }
                self.pager.draw(ctx, surface, detail.items, 2, 3, h - 5, w);
                line(ctx, surface, 1, h - 1, "j/k · PgUp/PgDn · g/G · Esc close · brief changes never submit input", accent, null, 0);
                return surface;
            },
            .rex => {
                line(ctx, surface, 1, 2, "REX · selected chat · terminal presence is not agent health", accent, null, 0);
                var detail: std.ArrayList(Row) = .empty;
                if (s) |snap| if (snap.rex) |rex| {
                    try rows(ctx, &detail, try std.fmt.allocPrint(ctx.arena, "{s}Allocation: {s} (historical, not readiness)", .{ if (self.online) "" else "STALE · ", @tagName(rex.status.status) }), w - 4, base);
                    if (rex.status.binding orelse rex.status.previousBinding) |binding| {
                        try rows(ctx, &detail, try std.fmt.allocPrint(ctx.arena, "{s}Machine: {s}\nServer: {s}\nSession: {s}\nWindow: {s}\nTerminal: {s}", .{ if (rex.status.binding == null) "Previous binding · " else "", binding.machineId, binding.server, binding.sessionId, binding.windowId, binding.blockId }), w - 4, dim);
                    }
                    if (rex.inspection) |inspection| {
                        try rows(ctx, &detail, try std.fmt.allocPrint(ctx.arena, "Presence: {s} · sample {d} ms", .{ if (inspection.observation) |observation| @tagName(observation.state) else @tagName(inspection.status), inspection.finishedAtMs }), w - 4, accent);
                    } else try rows(ctx, &detail, "Presence: not sampled; press i to inspect", w - 4, dim);
                };
                self.pager.draw(ctx, surface, detail.items, 2, 3, h - 7, w);
                line(ctx, surface, 1, h - 3, "Best-effort open may leave duplicates; inspect before repeating.", dim, null, 0);
                line(ctx, surface, 1, h - 2, self.notice[0..self.notice_len], dim, null, 0);
                line(ctx, surface, 1, h - 1, "s status · i inspect · o open/reopen · j/k scroll · Esc close", accent, null, 0);
                return surface;
            },
            .help => {
                var help_rows: std.ArrayList(Row) = .empty;
                try rows(ctx, &help_rows, help, w - 4, base);
                self.pager.draw(ctx, surface, help_rows.items, 2, 2, h - 4, w);
                line(ctx, surface, 1, h - 1, "HELP · j/k · PgUp/PgDn · g/G · Esc close", accent, null, 0);
                return surface;
            },
        }
        // Normal chat has no banner; dialogs above retain their scoped headings.
        @memset(surface.buffer, .{ .style = base });
        const layout = Theme.Layout.init(w, self.sidebar_override);
        self.sidebar_visible = layout.sidebar > 0;
        const right = layout.main - 1;
        var prompt: std.ArrayList(Row) = .empty;
        try rows(ctx, &prompt, self.editor.text.items, layout.body, base);
        const last = prompt.items[prompt.items.len - 1];
        if (displayWidth(ctx, last.text) >= layout.body) try prompt.append(ctx.arena, .{ .offset = self.editor.text.items.len });
        const prompt_h: u16 = @intCast(@min(@max(2, @min(h / 2, h - 7)), @max(2, prompt.items.len)));
        const prompt_y = h - 3 - prompt_h;
        const upper = prompt_y - 1;
        const historical = if (s) |snap| snap.historical else false;
        const away = self.scroll > 0 or historical or self.history_browsing or self.latest_wanted;
        // Give the scroll indicator its own last chat line; do not cover an
        // error/admission notice or a retained message with it.
        const notice_y = upper - 1 - @as(u16, if (away) 1 else 0);
        const transient: []const Row = if (s != null and !away) try transientRows(ctx, s.?.entries, if (self.freshActivity()) s.?.preview else "", layout.body) else &.{};
        const shown = transient[0..@min(transient.len, (notice_y + 1) / 2)];
        const chat_h = notice_y - @as(u16, @intCast(shown.len));
        self.chat_height = chat_h;
        const fallback = if (s == null) (if (self.bridge.failed) "Selected hub connection failed; no local fallback." else if (self.worker_transport) "Connecting to the selected hub via this worker…" else "Connecting to the selected hub…") else if (s.?.inspectParentChatId != null) "Read-only subagent · :parent to return" else if (self.readOnly()) "Read-only inspection · :rex open to participate" else "Enter to send · Esc for Normal mode · :help";
        const visible = try self.historyViewport(ctx, layout.body, chat_h, if (shown.len == 0) fallback else "");
        self.message_hit_width = layout.main;
        self.message_hit_height = @intCast(visible.len);
        for (visible, 0..) |row, y| {
            self.message_hits[y] = row.entry_id;
            if (row.entry_id) |id| self.newest_visible_message = id;
            const selected_row = row.entry_id != null and row.entry_id == self.selected_message;
            if (row.user) for (0..layout.main) |x| surface.writeCell(@intCast(x), @intCast(y), .{ .style = Theme.user });
            if (selected_row) {
                var border_style = Theme.message_border;
                if (row.user) border_style.bg = Theme.user.bg;
                surface.writeCell(0, @intCast(y), .{ .char = .{ .grapheme = "│", .width = 1 }, .style = border_style });
            }
            var speaker_style = row.speaker_style;
            if (row.user) speaker_style.bg = Theme.user.bg;
            if (selected_row) speaker_style.fg = base.fg;
            // Reserve column zero even with a forced sidebar at tiny widths.
            // Keep the marker at the same position before/after selection.
            if (row.speaker) |speaker| lineLimit(ctx, surface, @max(1, layout.x -| 2), @intCast(y), speaker, speaker_style, null, 0, layout.x);
            if (row.cells) |cells| {
                var x = layout.x;
                for (cells) |original| {
                    var cell = original;
                    if (row.user) cell.style.bg = Theme.user.bg;
                    if (row.admitted) {
                        cell.style.fg = dim.fg;
                        cell.style.bg = base.bg;
                    }
                    if (selected_row) cell.style.fg = base.fg;
                    if (x + cell.char.width > layout.x + layout.body) break;
                    surface.writeCell(x, @intCast(y), cell);
                    x += cell.char.width;
                }
            } else {
                var style = row.style;
                if (selected_row) style.fg = base.fg;
                lineLimit(ctx, surface, layout.x, @intCast(y), row.text, style, null, 0, layout.x + layout.body);
            }
        }
        for (shown, 0..) |row, i| lineLimit(ctx, surface, layout.x, @intCast(visible.len + i), row.text, dim, null, 0, layout.x + layout.body);
        if (away) {
            const history_notice = if (self.returningLatest()) "Returning to latest…" else if (self.loadingOlder()) "Loading older history…" else if (self.older_failed) "Older history unavailable · scroll up to retry" else if (self.history_browsing and self.scroll == self.scroll_max and !(if (s) |snap| snap.hasOlder else true)) "Start of history · :latest to return" else if (self.scrollback.newer_omitted) "Older history · newer pages trimmed · :latest to return" else if (historical or self.history_browsing) "Older history · :latest to return" else "Scrolled up · :latest to follow new messages";
            lineLimit(ctx, surface, 1, upper - 1, history_notice, accent, null, 0, right);
        }
        const sending = if (self.bridge.pending) |pending| pending.action == .send else false;
        const mode = if (self.selected_message != null) "SELECT MESSAGE · Ctrl-P/N · v nvim / l Leaf · Esc" else if (self.readOnly()) "READ ONLY" else if (self.queued_send) "SEND QUEUED" else if (sending) "SENDING" else if (s != null and s.?.draft != null and !s.?.draft.?.saved) "LOCKED UNSAVED" else if (s != null and s.?.draft != null and s.?.draft.?.clipped) "SAVED PREVIEW" else if (s != null and s.?.draft != null and s.?.draft.?.saved) "SAVED LOCKED" else if (self.locked()) "LOCKED" else "";
        for (0..layout.main) |x| surface.writeCell(@intCast(x), upper, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = Theme.rule });
        for (0..w) |x| surface.writeCell(@intCast(x), h - 3, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = Theme.rule });
        const border = try std.fmt.allocPrint(ctx.arena, " {s}{s} ", .{ if (self.task_form) "TASK BRIEF " else "", mode });
        if (self.task_form or mode.len > 0) lineLimit(ctx, surface, 1, upper, border, dim, null, 0, right);
        if (self.editor.text.items.len * 5 >= Editor.limit * 4) {
            const bytes_label = try std.fmt.allocPrint(ctx.arena, " {d}/{d} bytes ", .{ self.editor.text.items.len, Editor.limit });
            if (layout.main > border.len + bytes_label.len + 4) lineLimit(ctx, surface, @intCast(right - bytes_label.len), upper, bytes_label, Theme.rule, null, 0, right);
        }
        // Local request-slot readiness is independent of the last hub observation.
        // Keep explicit retry readiness visible while stale, but never for an
        // occupied/fenced bridge. Routine waiting still has no flashing label.
        const warning = if (self.shown_transport == .fenced)
            "STALE · client fenced"
        else if (self.command_mode and self.shown_transport == .idle)
            (if (self.online) "client idle" else "STALE · client idle")
        else if (!self.online)
            "STALE"
        else
            "";
        // Commands use the footer, so put their warning at the right of the
        // notice row and clip the notice before it. Never paint over error text.
        const warning_x: u16 = @intCast(right - @min(right - 1, displayWidth(ctx, warning)));
        const notice_right = if (self.command_mode and warning.len > 0) warning_x -| 1 else right;
        const notice = self.notice[0..self.notice_len];
        lineLimit(ctx, surface, 1, notice_y, notice, dim, null, 0, notice_right);
        var cursor_row: usize = 0;
        for (prompt.items, 0..) |row, i| if (self.editor.cursor >= row.offset) {
            cursor_row = i;
        };
        const start = (cursor_row + 1) -| prompt_h;
        for (prompt.items[start..@min(prompt.items.len, start + prompt_h)], 0..) |row, y| lineLimit(ctx, surface, layout.x, @intCast(prompt_y + y), row.text, if (self.queued_send or sending) dim else base, if (self.selected_message != null or self.queued_send or sending) null else self.editor.selection(), row.offset, layout.x + layout.body);
        if (self.selected_message == null and self.focus == .prompt and !self.command_mode and !self.locked() and !self.readOnly()) {
            const row = prompt.items[cursor_row];
            const end = @min(self.editor.cursor - row.offset, row.text.len);
            surface.cursor = .{ .col = @intCast(layout.x + @min(layout.body - 1, displayWidth(ctx, row.text[0..end]))), .row = @intCast(prompt_y + cursor_row - start), .shape = if (self.editor.mode == .insert) .beam else .block };
        }
        const is_hub = if (s) |snap| std.mem.eql(u8, snap.chatId, snap.hubChatId) else false;
        const saved_name = if (is_hub) "hub" else if (s) |snap| snap.agentName orelse "unnamed" else "connecting";
        const symbol = if (s) |snap| rune(snap) else "·";
        const symbol_sep: []const u8 = if (symbol.len == 0) "" else " ";
        const symbol_width: u16 = @intCast(displayWidth(ctx, symbol) + symbol_sep.len);
        const role = if (is_hub) "" else if (s) |snap| (if (snap.kind == .subagent) "subagent" else if (snap.managedParentChatId) |parent| try std.fmt.allocPrint(ctx.arena, "managed child of {s}", .{parent}) else "agent") else "";
        if (layout.sidebar > 0) {
            for (0..h - 3) |y| @memset(surface.buffer[y * w + layout.main + 1 .. (y + 1) * w], .{ .style = dim });
            for (0..h - 3) |y| surface.writeCell(layout.main, @intCast(y), .{ .char = .{ .grapheme = if (y == upper) "┤" else "│", .width = 1 }, .style = Theme.rule });
            surface.writeCell(layout.main, h - 3, .{ .char = .{ .grapheme = "┴", .width = 1 }, .style = Theme.rule });
            const available = layout.sidebar - 3;
            const identity = try std.fmt.allocPrint(ctx.arena, "{s}{s}{s}", .{ symbol, symbol_sep, try animatedText(ctx, saved_name, available -| symbol_width, self.animation(.sidebar)) });
            const identity_x: u16 = @intCast(layout.main + 2 + (available - @min(available, displayWidth(ctx, identity))) / 2);
            const role_x: u16 = @intCast(layout.main + 2 + (available - @min(available, displayWidth(ctx, role))) / 2);
            lineLimit(ctx, surface, identity_x, 2, identity, Theme.orange, null, 0, w - 1);
            lineLimit(ctx, surface, role_x, 4, role, dim, null, 0, w - 1);
            var sidebar: std.ArrayList(Row) = .empty;
            try sidebarRows(ctx, &sidebar, s, available, h, self.online, self.freshActivity());
            const sidebar_y = h - 4 - sidebar.items.len;
            for (sidebar.items, 0..) |row, index| {
                const y: u16 = @intCast(sidebar_y + index);
                lineLimit(ctx, surface, layout.main + 2, y, row.text, row.style, null, 0, w - 1);
                if (row.active_prefix > 0) {
                    self.sidebar_flickering = true;
                    lineLimit(ctx, surface, layout.main + 2, y, row.text[0..row.active_prefix], Theme.activityStyle(self.frame), null, 0, w - 1);
                }
            }
        }
        const footer_right = w - 1;
        const directory = if (s) |snap| snap.cwd orelse "directory unavailable" else "connecting";
        const branch = if (s) |snap| snap.gitBranch orelse "branch —" else "branch —";
        const location = try std.fmt.allocPrint(ctx.arena, "{s} ({s})", .{ try shortDirectory(ctx.arena, directory, self.home), branch });
        const shown_location = try tailColumns(ctx, location, (@as(u16, w) * 2) / 3);
        const location_x: u16 = @intCast(footer_right - displayWidth(ctx, shown_location));
        const problem = if (is_hub) "hub" else if (s) |snap| (if (snap.brief) |brief| brief.problem orelse snap.title else snap.title) else "connecting";
        const problem_line = problem[0 .. std.mem.indexOfScalar(u8, problem, '\n') orelse problem.len];
        const problem_width = (location_x -| 2) -| symbol_width;
        const task_label = try std.fmt.allocPrint(ctx.arena, "{s}{s}{s}", .{ symbol, symbol_sep, try animatedText(ctx, problem_line, problem_width, self.animation(.problem)) });
        lineLimit(ctx, surface, 1, h - 2, task_label, Theme.orange, null, 0, location_x -| 1);
        lineLimit(ctx, surface, location_x, h - 2, shown_location, dim, null, 0, footer_right);
        const status = try std.fmt.allocPrint(ctx.arena, "{s} [{s}]", .{ if (s) |snap| snap.model else "model —", if (self.settings()) |settings_value| @tagName(settings_value.selection.thinkingLevel) else "thinking —" });
        // Reserve room for uncertainty even with long model names.
        const warning_width = @min(footer_right - 2, displayWidth(ctx, warning));
        const model_width = @min(displayWidth(ctx, status), if (self.command_mode or warning_width > 0) footer_right / 2 else footer_right - 1);
        const model_x: u16 = @intCast(footer_right - model_width);
        lineLimit(ctx, surface, model_x, h - 1, status, dim, null, 0, footer_right);
        const command_right = model_x -| 1;
        if (self.command_mode) {
            const command_text = try std.fmt.allocPrint(ctx.arena, ":{s}", .{self.command.items});
            // Scroll the entry, not the model, when an Ex command is long.
            var start_byte: usize = 0;
            var it = vaxis.unicode.graphemeIterator(command_text);
            var remaining = displayWidth(ctx, command_text);
            while (remaining >= command_right -| 1) {
                const g = it.next() orelse break;
                start_byte = g.start + g.len;
                remaining -= glyph(ctx, g.bytes(command_text)).width;
            }
            lineLimit(ctx, surface, 1, h - 1, command_text[start_byte..], accent, null, 0, command_right);
            surface.cursor = .{ .row = h - 1, .col = @intCast(@min(command_right, 1 + remaining)), .shape = .beam };
            // Keep slot/fence information observable without displacing commands.
            if (warning_width > 0) lineLimit(ctx, surface, warning_x, notice_y, warning, if (self.online) dim else Theme.orange, null, 0, right);
        } else if (warning_width > 0) lineLimit(ctx, surface, 1, h - 1, warning, Theme.orange, null, 0, command_right);
        return surface;
    }
};

fn messageViewError(err: anyerror) []const u8 {
    return switch (err) {
        error.NvimUnavailable => "nvim is unavailable on PATH; no viewer opened.",
        error.LeafUnavailable => "Leaf is unavailable on PATH; install https://github.com/RivoLink/leaf.",
        error.ViewerRexContext => "Cannot verify this terminal's Rex session/block; no viewer opened.",
        error.ViewerRexUnavailable => "Local Rex is unavailable or changed identity; no viewer opened.",
        error.ViewerLaunchUnconfirmed => "Viewer launch unconfirmed. Inspect Rex before retrying; private export retained (details on terminal scrollback).",
        error.MessageTooLarge => "Message exceeds the 16 MiB export limit; nothing truncated or opened.",
        error.MessageContentBusy => "Client request in flight; wait before opening the message.",
        error.MessageContentUnavailable => "Full retained message unavailable (missing, oversized, unsupported hub or connection failure); no viewer opened.",
        error.InvalidMessageContent => "Full-message integrity check failed; no viewer opened.",
        error.MessageContentTimeout => "Message read timed out; connection fenced, no viewer opened.",
        error.MessageContentCancelled, error.Cancelled => "Message viewing cancelled; prompt unchanged.",
        else => "Could not create the private message export; prompt unchanged.",
    };
}

pub fn run(init: std.process.Init, args: []const []const u8) !void {
    if (std.c.isatty(0) != 1 or std.c.isatty(1) != 1) return error.InteractiveTerminalRequired;
    var forwarded: std.ArrayList([]const u8) = .empty;
    defer forwarded.deinit(init.gpa);
    var hub_id: ?[]const u8 = null;
    var chat_id: ?[]const u8 = null;
    var allocation_id: ?[]const u8 = null;
    var attach_machine: ?[]const u8 = null;
    var here_startup: ?[]const u8 = null;
    var worker_socket: ?[]const u8 = null;
    var bootstrap_id: ?[]const u8 = null;
    var client_state: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--tui")) continue;
        const key = args[i];
        if (!std.mem.eql(u8, key, "--port") and !std.mem.eql(u8, key, "--task") and !std.mem.eql(u8, key, "--hub-id") and !std.mem.eql(u8, key, "--rex-allocation") and !std.mem.eql(u8, key, "--worker-socket") and !std.mem.eql(u8, key, "--attach-machine") and !std.mem.eql(u8, key, "--here-startup") and !std.mem.eql(u8, key, "--agent-bootstrap") and !std.mem.eql(u8, key, "--client-state")) return error.UnsupportedTuiOption;
        i += 1;
        if (i == args.len) return error.MissingOptionValue;
        if (std.mem.eql(u8, key, "--port")) {
            const n = std.fmt.parseInt(u16, args[i], 10) catch return error.InvalidPort;
            if (n == 0) return error.InvalidPort;
        }
        if (std.mem.eql(u8, key, "--task")) {
            if (!wire.validPiId(.{ .string = args[i] })) return error.InvalidChat;
            chat_id = args[i];
        }
        if (std.mem.eql(u8, key, "--hub-id")) {
            if (args[i].len == 0 or args[i].len > 200 or !std.unicode.utf8ValidateSlice(args[i])) return error.InvalidHub;
            hub_id = args[i];
        }
        if (std.mem.eql(u8, key, "--rex-allocation")) {
            if (!wire.validRexUuid(.{ .string = args[i] })) return error.InvalidAllocation;
            allocation_id = args[i];
        }
        if (std.mem.eql(u8, key, "--client-state")) {
            if (!Native.absolute(args[i])) return error.InvalidArguments;
            client_state = args[i];
        }
        if (std.mem.eql(u8, key, "--agent-bootstrap")) {
            if (!wire.validRexUuid(.{ .string = args[i] })) return error.InvalidAllocation;
            bootstrap_id = args[i];
        }
        if (std.mem.eql(u8, key, "--here-startup")) {
            if (here_startup != null or !wire.validRexUuid(.{ .string = args[i] })) return error.InvalidArguments;
            here_startup = args[i];
        }
        if (std.mem.eql(u8, key, "--attach-machine")) {
            if (attach_machine != null or !wire.validMachineIdentity(.{ .string = args[i] })) return error.InvalidArguments;
            attach_machine = args[i];
        }
        if (std.mem.eql(u8, key, "--worker-socket")) {
            if (!std.fs.path.isAbsolute(args[i]) or args[i].len > 100 or std.mem.indexOfAny(u8, args[i], "\x00\r\n") != null) return error.InvalidWorkerSocket;
            worker_socket = args[i];
        }
        try forwarded.appendSlice(init.gpa, &.{ key, args[i] });
    }
    if (here_startup != null and ((attach_machine == null and allocation_id == null) or client_state == null or bootstrap_id != null)) return error.InvalidAllocation;
    if (attach_machine != null and (allocation_id != null or bootstrap_id != null or hub_id == null or chat_id == null)) return error.InvalidAllocation;
    if (attach_machine != null and !wire.validRexUuid(.{ .string = hub_id.? })) return error.InvalidHub;
    if ((worker_socket != null or bootstrap_id != null) and allocation_id == null and attach_machine == null) return error.InvalidAllocation;
    if (bootstrap_id != null and client_state == null) return error.InvalidAllocation;
    if (allocation_id != null and (hub_id == null or chat_id == null)) return error.InvalidAllocation;
    var bridge = try Bridge.start(.{ .io = init.io, .environ = init.minimal.environ }, init.gpa, forwarded.items);
    defer bridge.deinit();
    bridge.client_mode = if (allocation_id != null or attach_machine != null) .task else .hub;
    if (hub_id) |id| bridge.hub_id = try init.gpa.dupe(u8, id);
    if (chat_id) |id| bridge.chat_id = try init.gpa.dupe(u8, id);
    var model: Model = .{ .a = init.gpa, .bridge = &bridge, .editor = Editor.init(init.gpa), .worker_transport = worker_socket != null };
    var animation_seed: [8]u8 = undefined;
    init.io.random(&animation_seed);
    model.animations.random_state = std.mem.readInt(u64, &animation_seed, .little);
    model.animation_epoch = std.Io.Timestamp.now(init.io, .awake);
    model.editor.mode = .insert;
    model.home = init.environ_map.get("HOME");
    defer model.deinit();
    stopping.store(false, .monotonic);
    const signals = [_]std.posix.SIG{ .TERM, .HUP, .INT };
    var previous: [signals.len]std.posix.Sigaction = undefined;
    const handler: std.posix.Sigaction = .{ .handler = .{ .handler = signal }, .mask = std.posix.sigemptyset(), .flags = 0 };
    for (signals, 0..) |sig, n| std.posix.sigaction(sig, &handler, &previous[n]);
    defer for (signals, 0..) |sig, n| std.posix.sigaction(sig, &previous[n], null);
    var previous_pipe: std.posix.Sigaction = undefined;
    const ignore_pipe: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.PIPE, &ignore_pipe, &previous_pipe);
    defer std.posix.sigaction(.PIPE, &previous_pipe, null);
    while (!stopping.load(.monotonic)) {
        {
            var buffer: [4096]u8 = undefined;
            var app = fw.App.init(init.io, init.gpa, init.environ_map, &buffer) catch |err| {
                vaxis.recover();
                vaxis.tty.global_tty = null;
                return err;
            };
            defer {
                app.deinit();
                vaxis.tty.global_tty = null;
            }
            // Bracketed paste uses key events; never decode/allocate unsolicited OSC 52.
            app.vx.opts.system_clipboard_allocator = null;
            var title_buffer: [192]u8 = undefined;
            const snapshot = model.state();
            var terminal_status: TerminalStatus = .{ .vx = &app.vx, .writer = app.tty.writer(), .title = TerminalStatus.identityTitle(&title_buffer, if (snapshot) |s| TerminalStatus.problem(s) else "connecting", if (snapshot) |s| Model.rune(s) else if (chat_id == null) "Δ" else "·") };
            defer terminal_status.end();
            try terminal_status.begin();
            model.terminal_status = &terminal_status;
            defer model.terminal_status = null;
            try app.run(model.widget(), .{ .framerate = 30 });
        } // Event loop joined, raw mode/alternate screen/title restored first.
        if (stopping.load(.monotonic)) break;
        if (!model.external_edit and model.message_view == null) break;
        for (model.scrollback.pages.items) |*page| page.width = 0; // Next app negotiates terminal width handling anew.
        model.online = false;
        model.animations.mode = .idle;
        if (model.message_view) |view| {
            model.message_view = null; // Explicit action, never retried on redraw or reconnect.
            const native: @import("native.zig") = .{ .io = init.io, .environ = init.minimal.environ };
            const content = MessageContent.download(native, init.gpa, &bridge, view.entry_id, &stopping) catch |err| {
                model.note(messageViewError(err));
                continue;
            };
            defer init.gpa.free(content);
            MessageViewer.open(native, init.gpa, init.environ_map, content, view.viewer, &stopping) catch |err| {
                model.note(messageViewError(err));
                continue;
            };
            model.note("Message viewer launch admitted in this Rex session; export copy only, prompt unchanged.");
            continue;
        }
        model.external_edit = false;
        const edited = ExternalEditor.run(.{ .io = init.io, .environ = init.minimal.environ }, init.gpa, init.environ_map, model.editor.text.items, &stopping) catch |err| {
            var message: [256]u8 = undefined;
            model.note(std.fmt.bufPrint(&message, "Editor failed ({s}); prompt unchanged. Set $EDITOR to an executable with optional arguments.", .{@errorName(err)}) catch "Editor failed; prompt unchanged.");
            continue;
        };
        defer init.gpa.free(edited);
        model.editor.replace(edited) catch {
            model.note("Could not load editor contents; prompt unchanged.");
            continue;
        };
        model.focus = .prompt;
        model.note("Editor contents loaded; Enter sends, i edits. Nothing submitted.");
    }
}

test "paste is atomic literal data and layout uses bounded grapheme-safe surfaces" {
    const a = std.testing.allocator;
    var bridge: Bridge = .{ .a = a, .io = std.testing.io, .child = undefined };
    const owned = try a.create(std.heap.ArenaAllocator);
    owned.* = .init(a);
    var model: Model = .{ .a = a, .bridge = &bridge, .editor = Editor.init(a), .snapshot = .{
        .arena = owned,
        .value = .{ .case0 = .{ .version = 1, .id = "1", .ok = true, .snapshot = .{
            .hubId = "hub",
            .chatId = "1",
            .clientMode = .hub,
            .hubChatId = "1",
            .title = "Hub",
            .agentName = "wintermute",
            .model = "mock",
            .tools = "offline",
            .toolInventoryStatus = .unavailable,
            .activityKnown = false,
            .busy = false,
            .queued = 0,
            .entries = &.{.{ .id = 1, .role = .assistant, .parts = &.{.{ .kind = .text, .text = "unsafe \x1b]52;c;data\x07 \xc2\x9b control" }} }},
            .hasOlder = false,
            .historical = false,
            .preview = "",
            .notice = "",
            .draft = null,
        } } },
    } };
    defer model.deinit();
    var ctx: fw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
    defer ctx.cmds.deinit(a);
    try model.editor.paste("base");
    try Model.event(&model, &ctx, .paste_start);
    const huge: [Editor.limit]u8 = @splat('x');
    try model.press(&ctx, .{ .codepoint = 'x', .text = &huge });
    try Model.event(&model, &ctx, .paste_end);
    try std.testing.expectEqualStrings("base", model.editor.text.items);
    try std.testing.expect(std.mem.indexOf(u8, model.notice[0..model.notice_len], "entire paste refused") != null);
    try Model.event(&model, &ctx, .paste_start);
    try model.press(&ctx, .{ .codepoint = 's', .mods = .{ .ctrl = true } });
    try model.press(&ctx, .{ .codepoint = ':', .text = ":q!\n" });
    try Model.event(&model, &ctx, .paste_end);
    try std.testing.expectEqualStrings("base:q!\n", model.editor.text.items);
    try std.testing.expect(!ctx.quit and !model.command_mode and bridge.pending == null);
    try Model.event(&model, &ctx, .paste_start);
    try model.press(&ctx, .{ .codepoint = 'x', .text = "\xff" });
    try Model.event(&model, &ctx, .paste_end);
    try std.testing.expectEqualStrings("base:q!\n", model.editor.text.items);
    try model.editor.set("");
    try model.editor.paste("A界👩‍💻é");
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    fw.DrawContext.init(.unicode);
    const draw_ctx: fw.DrawContext = .{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = 100, .height = 40 }, .cell_size = .{ .width = 8, .height = 16 } };
    const surface = try Model.draw(&model, draw_ctx);
    try std.testing.expectEqual(16, surface.cursor.?.col);
    var rendered: std.ArrayList(u8) = .empty;
    defer rendered.deinit(a);
    for (surface.buffer) |cell| try rendered.appendSlice(a, cell.char.grapheme);
    try std.testing.expect(std.mem.indexOf(u8, rendered.items, "Δ unsafe") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered.items, "wintermute") == null);
    try std.testing.expect(std.mem.indexOf(u8, rendered.items, "#1") == null);
    for (surface.buffer) |cell| {
        try std.testing.expect(std.mem.indexOfScalar(u8, cell.char.grapheme, 27) == null);
        try std.testing.expect(std.mem.indexOf(u8, cell.char.grapheme, "\xc2\x9b") == null);
    }
    var small = draw_ctx;
    small.max = .{ .width = 10, .height = 3 };
    try std.testing.expectEqual(30, (try Model.draw(&model, small)).buffer.len);
    small.max = .{ .width = 80, .height = 0 };
    try std.testing.expectEqual(0, (try Model.draw(&model, small)).buffer.len);
    for ([_]u16{ 20, 40, 80, 111, 112, 140, 512 }) |width| {
        for ([_]u16{ 9, 10, 24, 120 }) |height| {
            small.max = .{ .width = width, .height = height };
            model.sidebar_override = true;
            const resized = try Model.draw(&model, small);
            if (resized.cursor) |cursor| try std.testing.expect(cursor.col < width and cursor.row < height);
        }
    }
    model.sidebar_override = null;
    model.animations.attach(0, true);
    model.frame = 0;
    try std.testing.expectEqual(@as(u64, 0), model.animation(.sidebar).?.step);
    model.frame = 18;
    try std.testing.expect(model.animation(.sidebar) == null);
    model.online = true;
    model.snapshot.?.value.case0.snapshot.activityKnown = true;
    model.snapshot.?.value.case0.snapshot.busy = true;
    model.activity_seen = 160;
    model.frame = 160;
    model.animations.advance(model.frame, model.freshBusy());
    try std.testing.expect(model.animating());
    model.frame = 260;
    try std.testing.expect(!model.animating()); // stale busy never animates
    model.animations.mode = .idle;
    model.online = false;
    var large = draw_ctx;
    large.max = .{ .width = 500, .height = 500 };
    bridge.pending = .{ .version = 1, .id = "pending", .action = .poll };
    model.pending_since = std.Io.Timestamp.now(bridge.io, .awake).subDuration(.fromMilliseconds(501));
    const started = model.pending_since;
    try model.issue(.older); // Refusal must not restart the waiting indicator's delay.
    try std.testing.expectEqualDeep(started, model.pending_since);
    const waiting_surface = try Model.draw(&model, large);
    try std.testing.expectEqual(500 * 131, waiting_surface.buffer.len);
    var footer: std.ArrayList(u8) = .empty;
    defer footer.deinit(a);
    for (waiting_surface.buffer[500 * 130 ..]) |cell| try footer.appendSlice(a, cell.char.grapheme);
    try std.testing.expect(std.mem.indexOf(u8, footer.items, "client waiting") == null);
    try std.testing.expect(std.mem.indexOf(u8, footer.items, "STALE") != null);
    bridge.pending = null;
    model.snapshot.?.value.case0.snapshot.draft = .{ .kind = .input, .requestId = "saved", .text = "preview", .clipped = false, .saved = false };
    try model.press(&ctx, .{ .codepoint = 'v', .text = "v" });
    try std.testing.expect(!model.external_edit and !ctx.quit);
    model.quit(&ctx, false);
    try std.testing.expect(!ctx.quit);
    model.snapshot.?.value.case0.snapshot.draft.?.saved = true;
    model.quit(&ctx, false);
    try std.testing.expect(ctx.quit);

    model.snapshot.?.value.case0.snapshot.draft.?.kind = .task;
    model.task_form = true;
    ctx.quit = false;
    model.quit(&ctx, false);
    try std.testing.expect(ctx.quit);
    model.task_form = false;
    model.snapshot.?.value.case0.snapshot.draft = null;
    try model.editor.set("UNSENT prompt");
    try model.beginTaskForm(null);
    try std.testing.expect(!model.task_form);
    try std.testing.expectEqualStrings("UNSENT prompt", model.editor.text.items);
    try model.editor.set("");
    model.settings_uncertain = false;
    try model.beginTaskForm(null);
    try std.testing.expect(model.task_form);
    try model.editor.set("{\"title\":\"Unsubmitted\"}");
    try model.newChild("2");
    try std.testing.expectEqualStrings("{\"title\":\"Unsubmitted\"}", model.editor.text.items);
    bridge.pending = .{ .version = 1, .id = "pending", .action = .create };
    try model.newChild("2");
    try std.testing.expectEqualStrings("{\"title\":\"Unsubmitted\"}", model.editor.text.items);
    bridge.pending = null;
    try model.command.appendSlice(a, "cancel");
    try model.ex(&ctx);
    try std.testing.expect(!model.task_form);
    try std.testing.expectEqualStrings("", model.editor.text.items);
    try std.testing.expect(bridge.pending == null);

    try model.newChild("");
    try model.newChild("   ");
    try std.testing.expect(!model.task_form and bridge.pending == null);
    try std.testing.expect(std.mem.startsWith(u8, model.notice[0..model.notice_len], "Usage: :new-child PROBLEM"));
    // Hub inspection keeps the hub color but cannot edit or mutate a task.
    model.snapshot.?.value.case0.snapshot.draft = null;
    model.snapshot.?.value.case0.snapshot.chatId = "2";
    try model.editor.set("");
    try std.testing.expect(model.readOnly());
    ctx.quit = false;
    try model.press(&ctx, .{ .codepoint = 'v', .text = "v" });
    try std.testing.expect(!model.external_edit and !ctx.quit);
    try model.press(&ctx, .{ .codepoint = 'i', .text = "i" });
    try Model.event(&model, &ctx, .paste_start);
    try model.press(&ctx, .{ .codepoint = 'x', .text = "must not edit" });
    try Model.event(&model, &ctx, .paste_end);
    try std.testing.expectEqualStrings("", model.editor.text.items);
    for ([_]Action{ .send, .retry, .discard, .stop, .agentsmd }) |action| try model.issue(action);
    try std.testing.expect(bridge.pending == null);
    const inspect_surface = try Model.draw(&model, draw_ctx);
    try std.testing.expectEqualDeep(hub_bar.bg, inspect_surface.buffer[0].style.bg);
    try std.testing.expectEqualDeep(hub_bar.bg, inspect_surface.buffer[3999].style.bg);
    try std.testing.expect(inspect_surface.cursor == null);

    // Task clients use a different color and cannot navigate, including :main.
    bridge.client_mode = .task;
    model.snapshot.?.value.case0.snapshot.clientMode = .task;
    try std.testing.expect(!model.readOnly());
    for ([_][]const u8{ "tasks", "hosts", "new", "hub", "main", "select 1", "task no" }) |cmd| {
        try model.command.appendSlice(a, cmd);
        try model.ex(&ctx);
        try std.testing.expect(bridge.pending == null);
    }
    for ([_]u21{ 't', 'n' }) |key| {
        try model.press(&ctx, .{ .codepoint = ' ' });
        try model.press(&ctx, .{ .codepoint = key });
        try std.testing.expect(bridge.pending == null and !model.task_form and !model.leader);
    }
    bridge.pending = .{ .version = 1, .id = "read", .action = .poll };
    try model.press(&ctx, .{ .codepoint = 'v' });
    try std.testing.expect(!model.external_edit and !ctx.quit);
    bridge.pending = null;
    const task_surface = try Model.draw(&model, draw_ctx);
    try std.testing.expectEqualDeep(bar.bg, task_surface.buffer[0].style.bg);
    try std.testing.expectEqualDeep(bar.bg, task_surface.buffer[3999].style.bg);
    try std.testing.expectEqualDeep(hub_bar.bg, bar.bg); // Same monochrome chrome, authority is not a color.
    var wide_ctx = draw_ctx;
    wide_ctx.max.width = 140;
    model.sidebar_override = true;
    model.snapshot.?.value.case0.snapshot.agentRune = "ᚦ";
    const centered = try Model.draw(&model, wide_ctx);
    try std.testing.expectEqualStrings("ᚦ", centered.buffer[2 * 140 + 108].char.grapheme);
    try std.testing.expectEqualStrings("a", centered.buffer[4 * 140 + 112].char.grapheme);
    try model.press(&ctx, .{ .codepoint = 'v' });
    try std.testing.expect(model.external_edit and ctx.quit);
}

test "transport tracks admission state without displaying a waiting label" {
    // Repeated healthy background observations keep exactly the same label.
    for (0..20) |_| {
        try std.testing.expectEqual(TransportStatus.quiet, TransportStatus.observe(null, .zero, false, false));
        try std.testing.expectEqual(TransportStatus.quiet, TransportStatus.observe(.poll, .fromMilliseconds(499), false, false));
        try std.testing.expectEqual(TransportStatus.quiet, TransportStatus.observe(null, .fromMilliseconds(499), false, false));
    }
    try std.testing.expectEqualStrings("client", TransportStatus.quiet.text());
    try std.testing.expectEqualStrings("", TransportStatus.waiting.text());
    try std.testing.expectEqual(TransportStatus.waiting, TransportStatus.observe(.poll, .fromMilliseconds(500), false, false));
    try std.testing.expectEqual(TransportStatus.quiet, TransportStatus.observe(null, .fromMilliseconds(1000), false, false));
    for ([_]Action{ .send, .retry, .discard, .stop, .older, .latest, .models, .configure }) |action|
        try std.testing.expectEqual(TransportStatus.waiting, TransportStatus.observe(action, .zero, false, false));
    // Startup and Ex commands still expose the exact slot, not debounced readiness.
    try std.testing.expectEqual(TransportStatus.waiting, TransportStatus.observe(.poll, .zero, true, false));
    try std.testing.expectEqual(TransportStatus.idle, TransportStatus.observe(null, .zero, true, false));
    try std.testing.expectEqual(TransportStatus.fenced, TransportStatus.observe(.poll, .zero, false, true));
    try std.testing.expectEqual(TransportStatus.fenced, TransportStatus.observe(null, .zero, true, true));
}

test "connection presentation distinguishes the selected worker route and terminal failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bridge: Bridge = .{ .a = a, .io = std.testing.io, .child = undefined };
    var model: Model = .{ .a = a, .bridge = &bridge, .editor = Editor.init(a) };
    fw.DrawContext.init(.unicode);
    const ctx: fw.DrawContext = .{ .arena = a, .min = .{}, .max = .{ .width = 100, .height = 40 }, .cell_size = .{ .width = 8, .height = 16 } };
    for ([_]bool{ false, true }) |worker_route| {
        model.worker_transport = worker_route;
        const text = try testSurfaceText(a, try Model.draw(&model, ctx));
        try std.testing.expect(std.mem.indexOf(u8, text, "Connecting to the selected hub") != null);
        try std.testing.expect((std.mem.indexOf(u8, text, "via this worker") != null) == worker_route);
        try std.testing.expect(std.mem.indexOf(u8, text, "local hub") == null);
    }
    bridge.failed = true;
    const failed = try testSurfaceText(a, try Model.draw(&model, ctx));
    try std.testing.expect(std.mem.indexOf(u8, failed, "Selected hub connection failed; no local fallback.") != null);
    try std.testing.expect(std.mem.indexOf(u8, failed, "Connecting") == null);
}

test "command readiness keeps stale and fenced warnings separate from error notices" {
    const a = std.testing.allocator;
    var bridge: Bridge = .{ .a = a, .io = std.testing.io, .child = undefined };
    var model: Model = .{ .a = a, .bridge = &bridge, .editor = .init(a), .uncertain = true };
    defer model.deinit();
    try model.command.appendSlice(a, "retry");
    const notice = "Connection lost or cancelled; request outcome unconfirmed";
    model.note(notice);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    fw.DrawContext.init(.unicode);
    var ctx: fw.DrawContext = .{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = 100, .height = 40 }, .cell_size = .{ .width = 8, .height = 16 } };
    for ([_]u16{ 80, 100, 140 }) |width| {
        ctx.max.width = width;
        for ([_]bool{ false, true }) |online| {
            model.online = online;
            for ([_]bool{ false, true }) |commands| {
                model.command_mode = commands;
                for ([_]?Action{ null, .poll, .create }) |pending| {
                    bridge.pending = if (pending) |action| .{ .version = 1, .id = "pending", .action = action } else null;
                    for ([_]bool{ false, true }) |fenced| {
                        bridge.failed = fenced;
                        const text = try testSurfaceText(ctx.arena, try Model.draw(&model, ctx));
                        try std.testing.expectEqual(commands and pending == null and !fenced, std.mem.indexOf(u8, text, "client idle") != null);
                        try std.testing.expectEqual(!online or fenced, std.mem.indexOf(u8, text, "STALE") != null);
                        try std.testing.expectEqual(fenced, std.mem.indexOf(u8, text, "client fenced") != null);
                        try std.testing.expect(std.mem.indexOf(u8, text, "client waiting") == null);
                        const visible_notice = if (width >= 100 or !commands) notice else "Connection lost or cancelled; request outcome";
                        try std.testing.expect(std.mem.indexOf(u8, text, visible_notice) != null);
                        try std.testing.expectEqualStrings(notice, model.notice[0..model.notice_len]);
                        if (commands) try std.testing.expect(std.mem.indexOf(u8, text, ":retry") != null);
                    }
                }
            }
        }
    }
    // Warning and notice regions remain bounded on narrow command panes too.
    model.online = false;
    model.command_mode = true;
    bridge.pending = null;
    bridge.failed = false;
    for ([_]u16{ 20, 40 }) |width| {
        ctx.max.width = width;
        const surface = try Model.draw(&model, ctx);
        try std.testing.expect(std.unicode.utf8ValidateSlice(try testSurfaceText(ctx.arena, surface)));
        try std.testing.expect(surface.cursor.?.col < width);
    }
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

test "tools cap eight visual rows; bash keeps the tail without an extra truncation line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    fw.DrawContext.init(.unicode);
    const ctx: fw.DrawContext = .{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 24 }, .cell_size = .{ .width = 8, .height = 16 } };
    var result: std.ArrayList(Row) = .empty;
    try toolPartRows(ctx, &result, .{ .kind = .tool, .toolName = "bash", .text = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n" }, 80);
    try std.testing.expectEqual(@as(usize, 9), result.items.len);
    try std.testing.expectEqualStrings("3", result.items[1].text);
    try std.testing.expectEqualStrings("10", result.items[8].text);
    result.clearRetainingCapacity();
    try toolPartRows(ctx, &result, .{ .kind = .tool, .toolName = "bash", .text = "1\n2\n3\n4\n5\n6\n7\n8\n" }, 80);
    try std.testing.expectEqual(@as(usize, 9), result.items.len);
    const wide: [100]u8 = @splat('x');
    result.clearRetainingCapacity();
    try toolPartRows(ctx, &result, .{ .kind = .tool, .toolName = "read", .text = &wide }, 10);
    try std.testing.expect(std.mem.startsWith(u8, result.items[9].text, "[output"));
    try std.testing.expectEqualStrings("~", try shortDirectory(ctx.arena, "/home/me", "/home/me"));
    try std.testing.expectEqualStrings("~/src", try shortDirectory(ctx.arena, "/home/me/src", "/home/me"));
    try std.testing.expectEqualStrings("/home/me-too/src", try shortDirectory(ctx.arena, "/home/me-too/src", "/home/me"));
}

test "user panels pad full chat width, task footer uses brief, and filters cannot select absent rows" {
    const a = std.testing.allocator;
    var bridge: Bridge = .{ .a = a, .io = std.testing.io, .child = undefined };
    const owned = try a.create(std.heap.ArenaAllocator);
    owned.* = .init(a);
    var model: Model = .{ .a = a, .bridge = &bridge, .editor = Editor.init(a), .home = "/home/me", .snapshot = .{
        .arena = owned,
        .value = .{ .case0 = .{ .version = 1, .id = "1", .ok = true, .snapshot = .{
            .hubId = "hub",
            .chatId = "2",
            .hubChatId = "1",
            .clientMode = .task,
            .title = "Short title",
            .agentRune = "ᚦ",
            .agentName = "wintermute",
            .model = "mock",
            .tools = "offline",
            .toolInventoryStatus = .unavailable,
            .cwd = "/home/me/project",
            .gitBranch = "feature/demo",
            .brief = .{ .problem = "Fix the actual task problem" },
            .activityKnown = false,
            .busy = false,
            .queued = 0,
            .entries = &.{ .{ .id = 1, .role = .user, .parts = &.{.{ .kind = .text, .text = "**Hello**" }} }, .{ .id = 2, .role = .assistant, .parts = &.{.{ .kind = .text, .text = "Answer" }}, .thinkingTokens = 27 } },
            .hasOlder = false,
            .historical = false,
            .preview = "",
            .notice = "",
            .draft = null,
            .modelSettings = .{ .hubId = "hub", .chatId = "2", .selection = .{ .provider = "mock", .modelId = "zeta", .thinkingLevel = .off }, .defaultModel = .{ .provider = "mock", .modelId = "zeta" }, .models = &.{
                .{ .provider = "mock", .modelId = "zeta", .name = "Zeta", .thinkingLevels = &.{.off}, .defaultThinkingLevel = .off },
                .{ .provider = "mock", .modelId = "gpt-fast", .name = "GPT Fast", .thinkingLevels = &.{.off}, .defaultThinkingLevel = .off },
            } },
        } } },
    } };
    defer model.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    fw.DrawContext.init(.unicode);
    const draw_ctx: fw.DrawContext = .{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = 140, .height = 40 }, .cell_size = .{ .width = 8, .height = 16 } };
    const surface = try Model.draw(&model, draw_ctx);
    for (1..4) |y| for (0..88) |x| try std.testing.expectEqualDeep(Theme.user.bg, surface.buffer[y * 140 + x].style.bg);
    for ([_]usize{ 0, 4 }) |y| for (0..88) |x| {
        const cell = surface.buffer[y * 140 + x];
        try std.testing.expectEqualDeep(base.bg, cell.style.bg);
        try std.testing.expectEqualStrings(" ", cell.char.grapheme);
    };
    try std.testing.expectEqualDeep(base.bg, surface.buffer[89].style.bg);
    try std.testing.expectEqualStrings("•", surface.buffer[2 * 140 + 2].char.grapheme);
    try std.testing.expectEqualDeep(base.fg, surface.buffer[5 * 140 + 4].style.fg);
    try std.testing.expect(std.mem.indexOf(u8, try testSurfaceText(draw_ctx.arena, surface), "[thinking:") == null);
    var footer: std.ArrayList(u8) = .empty;
    defer footer.deinit(a);
    for (surface.buffer[38 * 140 .. 39 * 140]) |cell| try footer.appendSlice(a, cell.char.grapheme);
    try std.testing.expect(std.mem.indexOf(u8, footer.items, "ᚦ Fix the actual task problem") != null);
    try std.testing.expect(std.mem.endsWith(u8, footer.items, "~/project (feature/demo) "));
    // Empty/small prompts stay quiet; the first visible count is ceil(80%).
    const prompt: [Editor.limit]u8 = @splat('a');
    for ([_]usize{ 0, 1, 13107, 13108, Editor.limit }) |len| {
        try model.editor.set(prompt[0..len]);
        const drawn = try Model.draw(&model, draw_ctx);
        var text: std.ArrayList(u8) = .empty;
        for (drawn.buffer) |cell| try text.appendSlice(arena.allocator(), cell.char.grapheme);
        try std.testing.expectEqual(len >= 13108, std.mem.indexOf(u8, text.items, "/16384 bytes") != null);
        if (len >= 13108) try std.testing.expect(std.mem.indexOf(u8, text.items, try std.fmt.allocPrint(arena.allocator(), "{d}/16384 bytes", .{len})) != null);
    }
    try model.editor.set("");
    // Sidebar stops at the full-width footer; prompt keeps its own junction.
    for ([_]bool{ false, true }) |sidebar| {
        model.sidebar_override = sidebar;
        for ([_]u16{ 60, 100, 140 }) |width| {
            var resized = draw_ctx;
            resized.max.width = width;
            for ([_][]const u8{ "", "one\ntwo\nthree\nfour" }) |text| {
                try model.editor.set(text);
                const drawn = try Model.draw(&model, resized);
                const layout = Theme.Layout.init(width, sidebar);
                const upper: usize = if (text.len == 0) 34 else 32;
                if (sidebar) {
                    for (0..37) |y| try std.testing.expectEqualStrings(if (y == upper) "┤" else "│", drawn.buffer[y * width + layout.main].char.grapheme);
                    try std.testing.expectEqualStrings("┴", drawn.buffer[37 * width + layout.main].char.grapheme);
                    for (38..40) |y| try std.testing.expect(!std.mem.eql(u8, "│", drawn.buffer[y * width + layout.main].char.grapheme));
                    for (0..width) |x| try std.testing.expectEqualStrings(if (x == layout.main) "┴" else "─", drawn.buffer[37 * width + x].char.grapheme);
                } else {
                    for (drawn.buffer) |cell| try std.testing.expect(!std.mem.eql(u8, cell.char.grapheme, "┤"));
                }
            }
        }
    }
    try model.editor.set("");
    model.sidebar_override = null;
    model.snapshot.?.value.case0.snapshot.entries = &.{.{ .id = 1, .role = .assistant, .parts = &.{.{ .kind = .text, .text = "Answer" }}, .thinkingTokens = 0 }};
    const zero = try Model.draw(&model, draw_ctx);
    var zero_text: std.ArrayList(u8) = .empty;
    for (zero.buffer) |cell| try zero_text.appendSlice(arena.allocator(), cell.char.grapheme);
    try std.testing.expect(std.mem.indexOf(u8, zero_text.items, "[thinking:") == null);
    try std.testing.expect(model.mouse_tracking);
    var event_ctx: fw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
    defer event_ctx.cmds.deinit(a);
    model.view = .models;
    try model.press(&event_ctx, .{ .codepoint = 'g', .text = "gpt" });
    try std.testing.expectEqual(@as(?usize, 1), model.matches().raw(model.picker_index));
    try model.press(&event_ctx, .{ .codepoint = 'q', .text = "q" });
    try std.testing.expect(model.view == .models and model.matches().len == 0);
    try model.press(&event_ctx, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(bridge.pending == null);
    try model.press(&event_ctx, .{ .codepoint = 'u', .mods = .{ .ctrl = true } });
    try Model.event(&model, &event_ctx, .paste_start);
    try model.press(&event_ctx, .{ .codepoint = 0, .text = "gpt" });
    try Model.event(&model, &event_ctx, .paste_end);
    try std.testing.expectEqualStrings("gpt", model.filter.query());
    try std.testing.expectEqualStrings("", model.editor.text.items);
    try std.testing.expect(bridge.pending == null);
    const filtered = try Model.draw(&model, draw_ctx);
    try std.testing.expectEqual(@as(u16, 140), filtered.size.width);
}

test "untrusted terminal and bidi controls never reach cells" {
    try std.testing.expectEqualStrings("�", safeGrapheme("\x1b]52;c;SECRET\x07"));
    try std.testing.expectEqualStrings("�", safeGrapheme("\xc2\x9b31m"));
    try std.testing.expectEqualStrings("�", safeGrapheme("\u{202e}spoof"));
    try std.testing.expectEqualStrings("👩🏽‍💻", safeGrapheme("👩🏽‍💻"));
}

fn testSurfaceText(a: std.mem.Allocator, surface: fw.Surface) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (surface.buffer, 0..) |cell, index| {
        try text.appendSlice(a, cell.char.grapheme);
        if ((index + 1) % surface.size.width == 0) try text.append(a, '\n');
    }
    return text.items;
}

fn testSidebarPalette(surface: fw.Surface, layout: Theme.Layout, active: bool) !void {
    if (layout.sidebar == 0) return;
    const width = surface.size.width;
    for (0..surface.size.height - 3) |y| for (surface.buffer[y * width + layout.main .. (y + 1) * width]) |cell| {
        try std.testing.expect(cell.style.fg == .rgb);
        const rgb = cell.style.fg.rgb;
        if (y == 2 and !std.mem.eql(u8, cell.char.grapheme, "│") and (!std.mem.eql(u8, cell.char.grapheme, " ") or std.meta.eql(cell.style.fg, Theme.orange.fg))) {
            try std.testing.expectEqualDeep(Theme.orange.fg, cell.style.fg);
        } else if (!(active and y >= 6 and std.meta.eql(cell.style.fg, Theme.green.fg))) try std.testing.expect(rgb[0] == rgb[1] and rgb[1] == rgb[2] and rgb[0] < 255);
        try std.testing.expectEqualDeep(base.bg, cell.style.bg);
    };
}
fn testSurfaceRowText(a: std.mem.Allocator, surface: fw.Surface, y: usize, x: usize) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    const width = surface.size.width;
    for (surface.buffer[y * width + x .. (y + 1) * width]) |cell| try text.appendSlice(a, cell.char.grapheme);
    return std.mem.trim(u8, text.items, " ");
}

test "tool inventory separates locations and grants, preserves unknown, and offers all overflow read-only" {
    const a = std.testing.allocator;
    var bridge: Bridge = .{ .a = a, .io = std.testing.io, .child = undefined };
    var model: Model = .{ .a = a, .bridge = &bridge, .editor = .init(a), .online = true, .snapshot = .{
        .arena = try a.create(std.heap.ArenaAllocator),
        .value = .{ .case0 = .{ .version = 1, .id = "1", .ok = true, .snapshot = .{
            .clientMode = .task,
            .hubChatId = "1",
            .hubId = "hub",
            .chatId = "2",
            .title = "Inventory",
            .model = "mock",
            .tools = "native-files + bash",
            .toolInventoryStatus = .unavailable,
            .activityKnown = false,
            .busy = false,
            .queued = 0,
            .entries = &.{},
            .hasOlder = false,
            .historical = false,
            .preview = "",
            .notice = "",
            .draft = null,
        } } },
    } };
    model.snapshot.?.arena.* = std.heap.ArenaAllocator.init(a);
    defer model.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    fw.DrawContext.init(.unicode);
    var ctx: fw.DrawContext = .{ .arena = alloc, .min = .{}, .max = .{ .width = 140, .height = 40 }, .cell_size = .{ .width = 8, .height = 16 } };
    const snap = &model.snapshot.?.value.case0.snapshot;
    const unknown = try testSurfaceText(alloc, try Model.draw(&model, ctx));
    try std.testing.expect(std.mem.indexOf(u8, unknown, "Inventory unavailable") != null);
    try std.testing.expect(std.mem.indexOf(u8, unknown, "No profiles") == null);
    const hub_machine = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const worker_machine = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    const revision = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc";
    snap.toolInventoryStatus = .ready;
    snap.toolInventory = .{ .chatId = "2", .hubMachineId = hub_machine, .workerMachineId = worker_machine, .builtins = &.{
        .{ .name = "read", .location = .worker },   .{ .name = "write", .location = .worker }, .{ .name = "edit", .location = .worker },                         .{ .name = "bash", .location = .worker },
        .{ .name = "task_list", .location = .hub }, .{ .name = "subagent", .location = .hub }, .{ .name = "custom_environment_tool", .location = .environment },
    }, .mcp = &.{
        .{ .profileId = "search", .machineId = hub_machine, .location = .hub, .workspace = .fixed, .revision = revision, .state = .enabled, .tools = &.{.{ .name = "search", .alias = "mcp_search_alias" }} },
        .{ .profileId = "workspace", .machineId = worker_machine, .location = .worker, .workspace = .task, .revision = revision, .state = .enabled, .tools = &.{.{ .name = "lookup", .alias = "mcp_lookup_alias" }} },
        .{ .profileId = "browser", .machineId = worker_machine, .location = .worker, .workspace = .task, .revision = revision, .state = .not_granted, .tools = &.{.{ .name = "browse", .alias = "mcp_browse_alias" }} },
        .{ .profileId = "old_revision", .machineId = worker_machine, .location = .worker, .revision = revision, .state = .unavailable, .tools = &.{} },
    } };
    const inventory_surface = try Model.draw(&model, ctx);
    try testSidebarPalette(inventory_surface, Theme.Layout.init(ctx.max.width.?, null), false);
    const text = try testSurfaceText(alloc, inventory_surface);
    try std.testing.expect(std.mem.indexOf(u8, text, ":tools") == null);
    for ([_][]const u8{ "MCP · HUB", "MCP · WORKER LOCAL", "search · enabled (1)", "workspace · enabled (1)", "browser · not granted (1)", "old_revision · unavailable", "BUILT-IN · WORKER LOCAL", "read · write · edit · bash", "BUILT-IN · HUB", "task_list · subagent", "ENVIRONMENT TOOLS", "custom_environment_tool" }) |expected| try std.testing.expect(std.mem.indexOf(u8, text, expected) != null);
    ctx.max.height = 24;
    snap.activityKnown = true;
    snap.activeTools = &.{ "bash", "mcp_lookup_alias", "mcp_browse_alias" };
    snap.toolInventory.?.loadedSkills = &.{.{ .scope = .local, .name = "release" }};
    snap.toolInventory.?.agentsMdLoaded = true;
    const busy_surface = try Model.draw(&model, ctx);
    const busy_text = try testSurfaceText(alloc, busy_surface);
    for ([_][]const u8{ "● worker · bash", "● worker · workspace/lookup", "local · release", "AGENTS.md loaded", "more rows" }) |expected| try std.testing.expect(std.mem.indexOf(u8, busy_text, expected) != null);
    try std.testing.expect(std.mem.indexOf(u8, busy_text, "browser/browse") == null);
    const side_x = Theme.Layout.init(ctx.max.width.?, null).main + 2;
    var green_rows: usize = 0;
    for (0..busy_surface.size.height - 3) |y| {
        if (std.meta.eql(Theme.green.fg, busy_surface.buffer[y * busy_surface.size.width + side_x].style.fg)) green_rows += 1;
    }
    try std.testing.expectEqual(2, green_rows);
    model.online = false;
    const stale_surface = try Model.draw(&model, ctx);
    try std.testing.expect(std.mem.indexOf(u8, try testSurfaceText(alloc, stale_surface), "TOOLS · STALE") != null);
    try testSidebarPalette(stale_surface, Theme.Layout.init(ctx.max.width.?, null), false);
    model.online = true;
    var event: fw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
    defer event.cmds.deinit(a);
    try model.editor.set("preserve unsent prompt");
    try model.command.appendSlice(a, "tools");
    try model.ex(&event);
    try std.testing.expect(model.view == .tools and bridge.pending == null);
    ctx.max = .{ .width = 100, .height = 12 }; // Full view also works without sidebar.
    var all: std.ArrayList(u8) = .empty;
    while (true) {
        try all.appendSlice(alloc, try testSurfaceText(alloc, try Model.draw(&model, ctx)));
        if (model.pager.scroll == model.pager.max) break;
        try model.press(&event, .{ .codepoint = vaxis.Key.page_down });
    }
    for ([_][]const u8{ "mcp_search_alias", "mcp_lookup_alias", "mcp_browse_alias", hub_machine, worker_machine, revision, "workspace unknown", "permissions" }) |expected| try std.testing.expect(std.mem.indexOf(u8, all.items, expected) != null);
    try model.press(&event, .{ .codepoint = 'g' });
    try std.testing.expectEqual(0, model.pager.scroll);
    try model.press(&event, .{ .codepoint = 'G' });
    try std.testing.expectEqual(model.pager.max, model.pager.scroll);
    try model.press(&event, .{ .codepoint = 's', .mods = .{ .ctrl = true } });
    try Model.event(&model, &event, .paste_start);
    try model.press(&event, .{ .codepoint = 0, .text = "do not insert or execute" });
    try Model.event(&model, &event, .paste_end);
    try std.testing.expectEqualStrings("preserve unsent prompt", model.editor.text.items);
    try std.testing.expect(bridge.pending == null);
    try model.press(&event, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(model.view != .tools);
    snap.toolInventory.?.mcp = &.{};
    ctx.max = .{ .width = 140, .height = 40 };
    try std.testing.expect(std.mem.indexOf(u8, try testSurfaceText(alloc, try Model.draw(&model, ctx)), "No profiles for this chat") != null);
    // Fully populated inventory stays within every bounded surface/override.
    for ([_]u16{ 20, 60, 100, 112, 140, 512 }) |width| for ([_]u16{ 9, 12, 24, 120 }) |height| {
        ctx.max = .{ .width = width, .height = height };
        model.sidebar_override = true;
        _ = try Model.draw(&model, ctx);
        model.view = .tools;
        _ = try Model.draw(&model, ctx);
        model.view = .chat;
    };
}

fn testRowsText(a: std.mem.Allocator, rendered: []const Row) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (rendered) |row| {
        if (row.cells) |cells| {
            for (cells) |cell| try text.appendSlice(a, cell.char.grapheme);
        } else try text.appendSlice(a, row.text);
        try text.append(a, '\n');
    }
    return text.items;
}

test "only message text persists; literal brackets stay white and latest notice is plain text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    fw.DrawContext.init(.unicode);
    const ctx: fw.DrawContext = .{ .arena = a, .min = .{}, .max = .{ .width = 80, .height = 40 }, .cell_size = .{ .width = 8, .height = 16 } };
    var rendered: std.ArrayList(Row) = .empty;
    const entries: []const wire.TuiEntry = &.{
        .{ .id = 1, .role = .assistant, .parts = &.{
            .{ .kind = .text, .text = "[error]\n[non-text content]" },
            .{ .kind = .notice, .text = "[view clipped]", .clipped = true },
            .{ .kind = .tool_request, .toolName = "read", .text = "[tool requested: read]" },
            .{ .kind = .notice, .text = "[error]" },
        }, .thinkingTokens = 27 },
        .{ .id = 2, .role = .assistant, .parts = &.{} },
    };
    try chatRows(ctx, &rendered, entries, 80, "Δ");
    try std.testing.expectEqual(4, rendered.items.len); // two literal rows, truncation marker and a gap
    try std.testing.expectEqualStrings("[view clipped]", rendered.items[2].text);
    for (rendered.items[0..2]) |row| for (row.cells.?) |cell| try std.testing.expectEqualDeep(base.fg, cell.style.fg);
    try std.testing.expectEqual(0, (try transientRows(ctx, entries, "", 80)).len);
    // The clipped flag, not the notice wording, shows a notice in a message.
    rendered.clearRetainingCapacity();
    try chatRows(ctx, &rendered, &.{.{ .id = 4, .role = .assistant, .parts = &.{
        .{ .kind = .text, .text = "body" },
        .{ .kind = .notice, .text = "[view clipped]" },
        .{ .kind = .notice, .text = "[omitted]", .clipped = true },
    } }}, 80, "Δ");
    try std.testing.expectEqualStrings("body\n[omitted]\n\n", try testRowsText(a, rendered.items));
    // Notice wrapping does not route continuation lines through Markdown.
    const notice = try transientRows(ctx, &.{.{ .id = 3, .role = .assistant, .parts = &.{.{ .kind = .notice, .text = "[a **long** generated notice that wraps]" }} }}, "", 10);
    try std.testing.expect(notice.len > 3);
    for (notice) |row| {
        try std.testing.expect(row.cells == null);
        try std.testing.expectEqualDeep(dim.fg, row.style.fg);
        try std.testing.expect(displayWidth(ctx, row.text) <= 10);
    }
}

test "one ephemeral activity is replaced by a new tool request, preview or real message" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    fw.DrawContext.init(.unicode);
    const ctx: fw.DrawContext = .{ .arena = a, .min = .{}, .max = .{ .width = 80, .height = 40 }, .cell_size = .{ .width = 8, .height = 16 } };
    var entries: std.ArrayList(wire.TuiEntry) = .empty;
    for (0..6) |i| {
        try entries.append(a, .{ .id = @intCast(3 * i + 1), .role = .assistant, .parts = &.{.{ .kind = .tool_request, .toolName = "bash", .text = "[tool requested: bash]" }}, .thinkingTokens = 2 });
        try entries.append(a, .{ .id = @intCast(3 * i + 2), .role = .assistant, .parts = &.{} });
        const parts = try a.alloc(wire.TuiPart, 1);
        parts[0] = .{ .kind = .tool, .toolName = "bash", .text = if (i == 5) "old1\nold2\nfinal3\nfinal4\nfinal5\nfinal6\nfinal7\nfinal8\nfinal9\nfinal10\n" else "old output must disappear" };
        try entries.append(a, .{ .id = @intCast(3 * i + 3), .role = .tool, .parts = parts });
    }
    var rendered: std.ArrayList(Row) = .empty;
    try chatRows(ctx, &rendered, entries.items, 80, "Δ");
    try std.testing.expectEqual(0, rendered.items.len);
    const latest = try transientRows(ctx, entries.items, "", 80);
    try std.testing.expectEqual(9, latest.len);
    try std.testing.expectEqualStrings("bash", latest[0].text);
    try std.testing.expectEqualStrings("final3", latest[1].text);
    try std.testing.expectEqualStrings("final10", latest[8].text);
    // A pending request replaces the previous result.
    try entries.append(a, .{ .id = 19, .role = .assistant, .parts = &.{.{ .kind = .tool_request, .toolName = "bash", .text = "[tool requested: bash]" }} });
    const pending = try transientRows(ctx, entries.items, "", 80);
    try std.testing.expectEqual(1, pending.len);
    try std.testing.expectEqualStrings("[tool requested: bash]", pending[0].text);
    try std.testing.expectEqualStrings("streaming", (try transientRows(ctx, entries.items, "streaming", 80))[0].text);
    try entries.append(a, .{ .id = 20, .role = .user, .parts = &.{.{ .kind = .text, .text = "follow-up" }} });
    try std.testing.expectEqual(0, (try transientRows(ctx, entries.items, "", 80)).len);
    // Rendering is pure: earlier results and canonical IDs are unchanged.
    try std.testing.expectEqualStrings("old output must disappear", entries.items[2].parts[0].text);
    try std.testing.expectEqual(18, entries.items[17].id);
}

test "older pages render only the conversation; ephemeral bash tails stay bounded on resize" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    fw.DrawContext.init(.unicode);
    const ctx: fw.DrawContext = .{ .arena = a, .min = .{}, .max = .{ .width = 80, .height = 40 }, .cell_size = .{ .width = 8, .height = 16 } };
    const bash: wire.TuiPart = .{ .kind = .tool, .toolName = "bash", .text = "body" };
    const entries: []const wire.TuiEntry = &.{
        .{ .id = 1, .role = .tool, .parts = &.{ bash, bash, .{ .kind = .tool, .toolName = "read", .text = "file body" }, bash, bash } },
        .{ .id = 2, .role = .assistant, .parts = &.{.{ .kind = .text, .text = "Message boundary" }} },
        .{ .id = 3, .role = .tool, .parts = &.{bash} },
        .{ .id = 4, .role = .note, .parts = &.{.{ .kind = .notice, .text = "[retained notice]" }} },
        .{ .id = 5, .role = .tool, .parts = &.{.{ .kind = .tool, .toolName = "bash", .text = "first result" }} },
        .{ .id = 6, .role = .tool, .parts = &.{.{ .kind = .tool, .toolName = "bash", .isError = true, .text = "latest result" }} },
    };
    var rendered: std.ArrayList(Row) = .empty;
    try chatRows(ctx, &rendered, entries, 80, "Δ");
    try std.testing.expectEqualStrings("Message boundary\n\n", try testRowsText(a, rendered.items));
    try std.testing.expectEqualStrings("bash (error)\nlatest result\n", try testRowsText(a, try transientRows(ctx, entries, "", 80)));
    // Resizing bounds *visual* rows, including wide graphemes and final LF.
    const unicode = "界界界界界界界界界界界界界界界界界界界界界界界界界界界界界界界界\nlast\n";
    for ([_]u16{ 4, 10, 80 }) |width| {
        rendered.clearRetainingCapacity();
        try toolPartRows(ctx, &rendered, .{ .kind = .tool, .toolName = "bash", .text = unicode, .clipped = true }, width);
        try std.testing.expect(rendered.items.len <= 9);
        try std.testing.expectEqualStrings("last", rendered.items[rendered.items.len - 1].text);
        for (rendered.items) |row| try std.testing.expect(displayWidth(ctx, row.text) <= width);
    }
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

test "busy sidebar and problem animate independently; waiting stays silent and real warnings remain" {
    const a = std.testing.allocator;
    var bridge: Bridge = .{ .a = a, .io = std.testing.io, .child = undefined };
    var model: Model = .{ .a = a, .bridge = &bridge, .editor = .init(a), .online = true, .snapshot = .{
        .arena = try a.create(std.heap.ArenaAllocator),
        .value = .{ .case0 = .{ .version = 1, .id = "1", .ok = true, .snapshot = .{
            .clientMode = .task,
            .hubChatId = "1",
            .hubId = "hub",
            .chatId = "2",
            .title = "Title fallback",
            .brief = .{ .problem = "Fix the actual task problem\nnot in footer" },
            .agentName = "wintermute",
            .agentRune = "ᚦ",
            .model = "mock",
            .tools = "offline",
            .toolInventoryStatus = .unavailable,
            .activityKnown = true,
            .busy = true,
            .queued = 0,
            .entries = &.{},
            .hasOlder = false,
            .historical = false,
            .preview = "",
            .notice = "",
            .draft = null,
        } } },
    } };
    model.snapshot.?.arena.* = std.heap.ArenaAllocator.init(a);
    defer model.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    fw.DrawContext.init(.unicode);
    var ctx: fw.DrawContext = .{ .arena = alloc, .min = .{}, .max = .{ .width = 140, .height = 40 }, .cell_size = .{ .width = 8, .height = 16 } };
    for ([_]bool{ true, false }) |sidebar| {
        model.sidebar_override = sidebar;
        for ([_]Theme.Target{ .sidebar, .problem }) |target| {
            model.animations = .{ .mode = .busy, .target = target, .started = 0 };
            const text = try testSurfaceText(alloc, try Model.draw(&model, ctx));
            try std.testing.expectEqual(target == .sidebar, std.mem.indexOf(u8, text, "Fix the actual task problem") != null);
            try std.testing.expectEqual(sidebar and target == .problem, std.mem.indexOf(u8, text, "wintermute") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "not in footer") == null);
        }
    }
    model.animations.mode = .idle;
    bridge.pending = .{ .version = 1, .id = "read", .action = .poll };
    model.pending_since = std.Io.Timestamp.now(bridge.io, .awake).subDuration(.fromMilliseconds(501));
    for ([_]bool{ false, true }) |commands| {
        model.command_mode = commands;
        const text = try testSurfaceText(alloc, try Model.draw(&model, ctx));
        try std.testing.expect(std.mem.indexOf(u8, text, "client waiting") == null);
        try std.testing.expect(std.mem.indexOf(u8, text, "STALE") == null);
    }
    model.command_mode = false;
    model.online = false;
    try std.testing.expect(std.mem.indexOf(u8, try testSurfaceText(alloc, try Model.draw(&model, ctx)), "STALE") != null);
    bridge.failed = true;
    try std.testing.expect(std.mem.indexOf(u8, try testSurfaceText(alloc, try Model.draw(&model, ctx)), "client fenced") != null);
    // Narrow viewports and Unicode problems keep the fixed rune and directory safe.
    bridge.failed = false;
    model.online = true;
    model.snapshot.?.value.case0.snapshot.brief.?.problem = "A 界👩🏽‍💻é task";
    for ([_]u16{ 10, 20, 40, 80, 140 }) |width| {
        ctx.max.width = width;
        model.animations = .{ .mode = .busy, .target = .problem };
        const surface = try Model.draw(&model, ctx);
        try std.testing.expectEqual(@as(usize, width) * 40, surface.buffer.len);
        const text = try testSurfaceText(alloc, surface);
        try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    }
    model.online = false;
    try std.testing.expect(!model.animating());
    model.online = true;
    model.snapshot.?.value.case0.snapshot.activityKnown = false;
    try std.testing.expect(!model.animating());
    model.snapshot.?.value.case0.snapshot.activityKnown = true;
    model.snapshot.?.value.case0.snapshot.busy = false;
    try std.testing.expect(!model.animating());
}

fn testChatModel(a: std.mem.Allocator, bridge: *Bridge) !Model {
    var model: Model = .{ .a = a, .bridge = bridge, .editor = .init(a), .online = true, .snapshot = try std.json.parseFromSlice(wire.TuiResponse, a,
        \\{"version":1,"id":"1","ok":true,"snapshot":{"hubId":"hub","chatId":"1","clientMode":"hub","hubChatId":"1","title":"Hub","model":"mock","tools":"offline","toolInventoryStatus":"unavailable","activityKnown":false,"busy":false,"queued":0,"entries":[],"hasOlder":false,"historical":false,"preview":"","notice":"","draft":null}}
    , .{ .allocate = .alloc_always }) };
    model.editor.mode = .insert;
    return model;
}

test "one queued send freezes the prompt, rechecks admission guards and never duplicates input" {
    const a = std.testing.allocator;
    const text = "  Exact queued 👩🏽‍💻 é\nmessage  \n";
    for ([_][]const u8{ "ready", "settings", "draft", "readonly", "fenced", "uncertain", "escape", "detach", "quit" }) |outcome| {
        var bridge: Bridge = .{ .a = a, .io = std.testing.io, .child = undefined, .pending = .{ .version = 1, .id = "poll", .action = .poll } };
        defer bridge.output.deinit(a);
        var model = try testChatModel(a, &bridge);
        defer model.deinit();
        var ctx: fw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
        defer ctx.cmds.deinit(a);
        try model.editor.set(text);
        try model.issue(.send);
        try std.testing.expect(model.queued_send and model.locked());
        try model.issue(.send);
        try model.press(&ctx, .{ .codepoint = 'x', .text = "not appended" });
        try model.press(&ctx, .{ .codepoint = vaxis.Key.enter, .mods = .{ .shift = true } });
        try Model.event(&model, &ctx, .paste_start);
        try model.press(&ctx, .{ .codepoint = 'x', .text = "not pasted" });
        try Model.event(&model, &ctx, .paste_end);
        try std.testing.expectEqualStrings(text, model.editor.text.items);
        try std.testing.expectEqual(0, bridge.output.items.len);
        try std.testing.expect(!model.canNavigate());
        if (std.mem.eql(u8, outcome, "escape")) try model.press(&ctx, .{ .codepoint = vaxis.Key.escape });
        if (std.mem.eql(u8, outcome, "detach")) model.quit(&ctx, true);
        if (std.mem.eql(u8, outcome, "quit")) {
            model.quit(&ctx, false);
            try std.testing.expect(!ctx.quit); // Still protects unsaved text, but cancels the wait.
        }
        bridge.pending = null; // Successful reply frees the one transport slot.
        if (std.mem.eql(u8, outcome, "settings")) model.settings_uncertain = true;
        if (std.mem.eql(u8, outcome, "draft")) model.snapshot.?.value.case0.snapshot.draft = .{ .kind = .input, .requestId = "existing", .text = "existing bytes", .saved = true, .clipped = false };
        if (std.mem.eql(u8, outcome, "readonly")) model.snapshot.?.value.case0.snapshot.chatId = "2";
        if (std.mem.eql(u8, outcome, "fenced")) bridge.failed = true;
        if (std.mem.eql(u8, outcome, "uncertain")) model.uncertain = true;
        try model.flushQueuedSend();
        try std.testing.expect(!model.queued_send);
        try std.testing.expectEqualStrings(text, model.editor.text.items);
        if (std.mem.eql(u8, outcome, "ready")) {
            try std.testing.expectEqual(Action.send, bridge.pending.?.action);
            const request = try wire.parseTuiRequest(a, bridge.output.items[4..]);
            defer request.deinit();
            try std.testing.expectEqualStrings(text, request.value.text.?);
            try model.flushQueuedSend();
            try model.issue(.send);
            try std.testing.expectEqual(1, bridge.sequence);
            try std.testing.expect(model.locked());
        } else {
            try std.testing.expect(bridge.pending == null);
            try std.testing.expectEqual(0, bridge.sequence);
        }
    }
}

test "bridge loss cancels an unsent queue without admitting or clearing the prompt" {
    const a = std.testing.allocator;
    const pipe = try Native.pipe();
    defer Native.close(pipe[0]);
    Native.close(pipe[1]); // EOF on the helper reply channel.
    var bridge: Bridge = .{ .a = a, .io = std.testing.io, .child = .{ .id = null, .thread_handle = {}, .stdin = null, .stdout = .{ .handle = pipe[0], .flags = .{ .nonblocking = false } }, .stderr = null, .request_resource_usage_statistics = false }, .pending = .{ .version = 1, .id = "poll", .action = .poll } };
    defer bridge.input.deinit(a);
    var model = try testChatModel(a, &bridge);
    defer model.deinit();
    var ctx: fw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
    defer ctx.cmds.deinit(a);
    try model.editor.set("preserve on bridge loss");
    try model.issue(.send);
    stopping.store(false, .monotonic);
    try Model.event(&model, &ctx, .tick);
    try std.testing.expect(bridge.failed and !model.queued_send);
    try std.testing.expectEqualStrings("preserve on bridge loss", model.editor.text.items);
    try std.testing.expect(std.mem.indexOf(u8, model.notice[0..model.notice_len], "queued message not sent") != null);
    try model.flushQueuedSend();
    try std.testing.expectEqual(0, bridge.sequence);
    try std.testing.expectEqual(0, bridge.output.items.len);
}

test "subagent sidebar rows preserve statuses, unknowns, and explicit overflow within their budget" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    fw.DrawContext.init(.unicode);
    const ctx: fw.DrawContext = .{ .arena = a, .min = .{}, .max = .{ .width = 140, .height = 40 }, .cell_size = .{ .width = 8, .height = 16 } };
    const sample: wire.SubagentSnapshot = .{ .chatId = "1", .hasMore = false, .items = &.{
        .{ .chatId = "6", .title = "Review", .agentName = "WM001", .agentRune = "ᚠ", .status = .{ .state = .working } },
        .{ .chatId = "5", .title = "Tests", .agentName = "glasscut", .status = .{ .state = .done, .taskId = "10" } },
        .{ .chatId = "4", .title = "Audit", .agentName = "staticdrift", .status = .{ .state = .@"error", .taskId = "11" } },
        .{ .chatId = "3", .title = "Stopped", .status = .{ .state = .idle } },
        .{ .chatId = "2", .title = "Unknown 界 👩🏽‍💻 helper" },
    } };
    var list: std.ArrayList(Row) = .empty;
    try subagentRows(ctx, &list, sample, 26, 10);
    try std.testing.expectEqual(10, list.items.len);
    for ([_][]const u8{ "working", "done", "error", "idle", "unknown" }, 0..) |status, i| {
        const row = list.items[i * 2];
        try std.testing.expectEqualStrings(try animatedText(ctx, sample.items[i].title, 26, null), list.items[i * 2 + 1].text);
        try std.testing.expect(std.mem.endsWith(u8, row.text, status));
        try std.testing.expectEqual(26, displayWidth(ctx, row.text));
        try std.testing.expectEqualDeep(dim, row.style);
        try std.testing.expectEqual(@as(usize, if (i == 0) 5 else 0), row.active_prefix);
        try std.testing.expectEqual(0, list.items[i * 2 + 1].active_prefix);
    }
    try std.testing.expect(std.mem.startsWith(u8, list.items[0].text, "WM001"));
    try std.testing.expectEqualDeep(dim, list.items[1].style);
    try std.testing.expectEqualDeep(dim, list.items[2].style);
    list.clearRetainingCapacity();
    try subagentRows(ctx, &list, sample, 12, 3);
    try std.testing.expectEqual(3, list.items.len);
    try std.testing.expect(std.mem.endsWith(u8, list.items[0].text, "working"));
    try std.testing.expectEqualDeep(dim, list.items[0].style);
    try std.testing.expectEqualStrings("4 more", list.items[2].text);
    list.clearRetainingCapacity();
    var more = sample;
    more.hasMore = true;
    try subagentRows(ctx, &list, more, 26, 1);
    try std.testing.expectEqualStrings("5+ more", list.items[0].text);
    list.clearRetainingCapacity();
    try subagentRows(ctx, &list, .{ .chatId = "1", .items = &.{}, .hasMore = false }, 26, 2);
    try std.testing.expectEqualStrings("None", list.items[0].text);
    list.clearRetainingCapacity();
    try subagentRows(ctx, &list, null, 26, 2);
    try std.testing.expectEqualStrings("Unavailable", list.items[0].text);
}

test "subagent sidebar coexists with inventory, marks stale samples, and stays bounded on resize" {
    const a = std.testing.allocator;
    var bridge: Bridge = .{ .a = a, .io = std.testing.io, .child = undefined };
    var model: Model = .{ .a = a, .bridge = &bridge, .editor = .init(a), .online = true, .snapshot = .{
        .arena = try a.create(std.heap.ArenaAllocator),
        .value = .{ .case0 = .{ .version = 1, .id = "1", .ok = true, .snapshot = .{
            .clientMode = .task,
            .hubChatId = "1",
            .hubId = "hub",
            .chatId = "2",
            .title = "Parent",
            .model = "mock",
            .tools = "offline",
            .toolInventoryStatus = .unavailable,
            .activityKnown = true,
            .busy = false,
            .queued = 0,
            .entries = &.{},
            .hasOlder = false,
            .historical = false,
            .preview = "",
            .notice = "",
            .draft = null,
            .subagents = .{ .chatId = "2", .hasMore = false, .items = &.{.{ .chatId = "3", .title = "Review", .agentName = "wintermute", .status = .{ .state = .working } }} },
        } } },
    } };
    model.snapshot.?.arena.* = std.heap.ArenaAllocator.init(a);
    defer model.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    fw.DrawContext.init(.unicode);
    var ctx: fw.DrawContext = .{ .arena = alloc, .min = .{}, .max = .{ .width = 140, .height = 40 }, .cell_size = .{ .width = 8, .height = 16 } };
    const fresh_surface = try Model.draw(&model, ctx);
    try testSidebarPalette(fresh_surface, Theme.Layout.init(140, null), true);
    const fresh = try testSurfaceText(alloc, fresh_surface);
    try std.testing.expect(std.mem.indexOf(u8, fresh, ":tools") == null);
    try std.testing.expectEqualStrings("#SUBAGENTS", try testSurfaceRowText(alloc, fresh_surface, 29, 90));
    try std.testing.expectEqualStrings("Review", try testSurfaceRowText(alloc, fresh_surface, 31, 90));
    try std.testing.expectEqualStrings("#TOOLS", try testSurfaceRowText(alloc, fresh_surface, 33, 90));
    try std.testing.expectEqualStrings("Unknown, not an empty tool list.", try testSurfaceRowText(alloc, fresh_surface, 35, 90));
    try std.testing.expectEqualStrings("#CHILDREN", try testSurfaceRowText(alloc, fresh_surface, 6, 90));
    try std.testing.expectEqualStrings("Unavailable", try testSurfaceRowText(alloc, fresh_surface, 7, 90));
    for (8..29) |y| try std.testing.expectEqualStrings("", try testSurfaceRowText(alloc, fresh_surface, y, 90));
    try std.testing.expectEqualStrings("", try testSurfaceRowText(alloc, fresh_surface, 36, 90));
    // A taller terminal adds space between the blocks, not above children or below tools.
    ctx.max.height = 60;
    const taller = try Model.draw(&model, ctx);
    try std.testing.expectEqualStrings("#CHILDREN", try testSurfaceRowText(alloc, taller, 6, 90));
    try std.testing.expectEqualStrings("#SUBAGENTS", try testSurfaceRowText(alloc, taller, 49, 90));
    try std.testing.expectEqualStrings("Unknown, not an empty tool list.", try testSurfaceRowText(alloc, taller, 55, 90));
    ctx.max.height = 40;
    for ([_][]const u8{ "#SUBAGENTS", "wintermute", "working", "#TOOLS", "Inventory unavailable" }) |text| try std.testing.expect(std.mem.indexOf(u8, fresh, text) != null);
    try std.testing.expect(std.mem.indexOf(u8, fresh, "STALE") == null);
    model.frame = 100;
    try std.testing.expect(std.mem.indexOf(u8, try testSurfaceText(alloc, try Model.draw(&model, ctx)), "SUBAGENTS · STALE") != null);
    model.frame = 0;
    model.online = false;
    try std.testing.expect(std.mem.indexOf(u8, try testSurfaceText(alloc, try Model.draw(&model, ctx)), "SUBAGENTS · STALE") != null);
    model.online = true;
    const snap = &model.snapshot.?.value.case0.snapshot;
    snap.subagents = .{ .chatId = "2", .items = &.{}, .hasMore = false };
    const empty = try testSurfaceText(alloc, try Model.draw(&model, ctx));
    try std.testing.expect(std.mem.indexOf(u8, empty, "None") != null);
    try std.testing.expect(std.mem.indexOf(u8, empty, "wintermute") == null);
    snap.subagents = null;
    try std.testing.expect(std.mem.indexOf(u8, try testSurfaceText(alloc, try Model.draw(&model, ctx)), "Unavailable") != null);
    var children: [16]wire.SubagentItem = undefined;
    for (&children) |*child| child.* = .{ .chatId = "3", .title = "界 👩🏽‍💻 very long child name that must never push status offscreen", .status = .{ .state = .working } };
    snap.subagents = .{ .chatId = "2", .items = &children, .hasMore = true };
    for ([_]u16{ 20, 60, 100, 112, 140, 512 }) |width| for ([_]u16{ 9, 12, 16, 24, 120 }) |height| {
        ctx.max = .{ .width = width, .height = height };
        model.sidebar_override = true;
        const visible = try Model.draw(&model, ctx);
        try testSidebarPalette(visible, Theme.Layout.init(width, true), true);
        try std.testing.expectEqualStrings("", try testSurfaceRowText(alloc, visible, height - 4, Theme.Layout.init(width, true).main + 2));
        if (height >= 12) try std.testing.expect((try testSurfaceRowText(alloc, visible, height - 5, Theme.Layout.init(width, true).main + 2)).len > 0);
        model.sidebar_override = false;
        const hidden = try testSurfaceText(alloc, try Model.draw(&model, ctx));
        try std.testing.expect(std.mem.indexOf(u8, hidden, "SUBAGENTS") == null);
    };
    try std.testing.expect(bridge.pending == null);
}

test "managed children stay at the sidebar top, separate from captured helpers, without changing prompt or selection" {
    const a = std.testing.allocator;
    var bridge: Bridge = .{ .a = a, .io = std.testing.io, .child = undefined };
    defer bridge.output.deinit(a);
    var model = try testChatModel(a, &bridge);
    defer model.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    var ctx = selectionTestDraw(alloc, 140, 40);
    const snap = &model.snapshot.?.value.case0.snapshot;
    snap.activityKnown = true;
    snap.entries = &.{.{ .id = 10, .role = .user, .parts = &.{.{ .kind = .text, .text = "Retained message" }} }};
    snap.subagents = .{ .chatId = "1", .items = &.{.{ .chatId = "3", .title = "Captured review", .agentName = "DS001" }}, .hasMore = false };
    var child: wire.ManagedChildItem = .{ .chatId = "2", .title = "Saved problem", .agentName = "wintermute", .agentRune = "ᚠ", .status = .{ .state = .working } };
    snap.children = .{ .chatId = "1", .items = (&child)[0..1], .hasMore = false };
    const exact = "  Unsent 界 é\ntrailing  \n";
    try model.editor.set(exact);
    model.editor.cursor = 3;
    model.editor.mode = .normal;
    model.selectMessage(10, false);
    const editor_before = model.editor;
    const fresh = try Model.draw(&model, ctx);
    try std.testing.expectEqualStrings("#CHILDREN", try testSurfaceRowText(alloc, fresh, 6, 90));
    const name = try testSurfaceRowText(alloc, fresh, 7, 90);
    try std.testing.expect(std.mem.startsWith(u8, name, "ᚠ wintermute") and std.mem.endsWith(u8, name, "working"));
    try std.testing.expectEqualStrings("Saved problem", try testSurfaceRowText(alloc, fresh, 8, 90));
    try std.testing.expectEqualStrings("#SUBAGENTS", try testSurfaceRowText(alloc, fresh, 29, 90));
    try std.testing.expectEqualStrings("Captured review", try testSurfaceRowText(alloc, fresh, 31, 90));
    try std.testing.expect(model.sidebar_flickering);
    try testSidebarPalette(fresh, Theme.Layout.init(140, null), true);
    for ([_]?wire.AgentStatus{ .{ .state = .done, .taskId = "10" }, .{ .state = .@"error", .taskId = "11" }, .{ .state = .idle }, null }) |status| {
        child.status = status;
        const drawn = try Model.draw(&model, ctx);
        try std.testing.expect(!model.sidebar_flickering);
        try std.testing.expect(std.mem.endsWith(u8, try testSurfaceRowText(alloc, drawn, 7, 90), if (status) |value| @tagName(value.state) else "unknown"));
    }
    child.status = .{ .state = .working };
    model.frame = 100;
    const stale = try Model.draw(&model, ctx);
    try std.testing.expectEqualStrings("#CHILDREN · STALE", try testSurfaceRowText(alloc, stale, 6, 90));
    try std.testing.expect(!model.sidebar_flickering);
    model.frame = 0;
    for ([_]bool{ false, true }) |has_more| {
        snap.children = .{ .chatId = "1", .items = &.{}, .hasMore = has_more };
        try std.testing.expectEqualStrings(if (has_more) "Children omitted" else "None", try testSurfaceRowText(alloc, try Model.draw(&model, ctx), 7, 90));
    }
    snap.children = null;
    try std.testing.expectEqualStrings("Unavailable", try testSurfaceRowText(alloc, try Model.draw(&model, ctx), 7, 90));
    var children: [16]wire.ManagedChildItem = @splat(child);
    var captured: [16]wire.SubagentItem = @splat(.{ .chatId = "3", .title = "Captured", .agentName = "DS001" });
    snap.children = .{ .chatId = "1", .items = &children, .hasMore = true };
    snap.subagents = .{ .chatId = "1", .items = &captured, .hasMore = true };
    for ([_]u16{ 20, 24, 60, 112, 140, 512 }) |width| for ([_]u16{ 9, 12, 15, 16, 17, 18, 19, 20, 21, 22, 24, 40, 120 }) |height| {
        ctx.max = .{ .width = width, .height = height };
        model.sidebar_override = true;
        const drawn = try Model.draw(&model, ctx);
        const left = Theme.Layout.init(width, true).main + 2;
        try std.testing.expectEqualStrings("", try testSurfaceRowText(alloc, drawn, height - 4, left));
        if (width >= 112 and height >= 16) try std.testing.expectEqualStrings("#CHILDREN", try testSurfaceRowText(alloc, drawn, 6, left));
        if (width >= 112 and height >= 19) {
            const text = try testSurfaceText(alloc, drawn);
            try std.testing.expect(std.mem.indexOf(u8, text, "#SUBAGENTS") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "#TOOLS") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "+ more") != null);
        }
    };
    try std.testing.expectEqual(@as(?i64, 10), model.selected_message);
    try std.testing.expectEqualDeep(editor_before, model.editor);
    try std.testing.expectEqualStrings(exact, model.editor.text.items);
    try std.testing.expect(bridge.pending == null and bridge.output.items.len == 0);
}

test "automatic scrollback anchors Markdown and bash page boundaries through prepend, resize and eviction" {
    const a = std.testing.allocator;
    var bridge: Bridge = .{ .a = a, .io = std.testing.io, .child = undefined };
    defer bridge.output.deinit(a);
    var model = try testChatModel(a, &bridge);
    defer model.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    fw.DrawContext.init(.unicode);
    var ctx: fw.DrawContext = .{ .arena = alloc, .min = .{}, .max = .{ .width = 100, .height = 40 }, .cell_size = .{ .width = 8, .height = 16 } };
    const entries = [_]wire.TuiEntry{
        .{ .id = 100, .role = .tool, .parts = &.{.{ .kind = .tool, .toolName = "bash", .text = "old result\nlast line" }} },
        .{ .id = 101, .role = .assistant, .parts = &.{.{ .kind = .text, .text = "# Heading\n\n| Task | State |\n| --- | --- |\n| 界 | ready |\n\n```zig\nconst x = 1;\n```" }} },
        .{ .id = 102, .role = .user, .parts = &.{.{ .kind = .text, .text = "Keep my position" }} },
    };
    model.snapshot.?.value.case0.snapshot.entries = &entries;
    model.snapshot.?.value.case0.snapshot.hasOlder = true;
    try model.editor.set("unsent prompt");
    _ = try Model.draw(&model, ctx);
    model.scrollChat(true, 9999);
    const before = try Model.draw(&model, ctx);
    try model.flushOlder();
    try std.testing.expect(model.auto_older);
    try std.testing.expectEqual(Action.older, bridge.pending.?.action);
    // Resizing while the request is pending recalculates each page's rows.
    ctx.max = .{ .width = 60, .height = 24 };
    const resized = try Model.draw(&model, ctx);
    const original_scroll = model.scroll;
    var next = model.state().?;
    next.entries = &.{.{ .id = 99, .role = .tool, .parts = &.{.{ .kind = .tool, .toolName = "bash", .text = "newly loaded result" }} }};
    next.historical = true;
    bridge.pending = null;
    try model.acceptOlder(next);
    model.snapshot.?.value.case0.snapshot = next;
    const after = try Model.draw(&model, ctx);
    try std.testing.expectEqual(original_scroll, model.scroll);
    for (0..model.chat_height) |y| try std.testing.expectEqualStrings(try testSurfaceRowText(alloc, resized, y, 0), try testSurfaceRowText(alloc, after, y, 0));
    try std.testing.expectEqualStrings("unsent prompt", model.editor.text.items);
    try std.testing.expectEqual(1, model.scrollback.pages.items.len);
    try std.testing.expect(before.buffer.len > after.buffer.len);
    // Load beyond the cache cap. Evict newer pages, not the visible oldest
    // page; subtract their row counts so its anchor survives every trim.
    for (0..Scrollback.max_pages + 3) |i| {
        model.scrollChat(true, 9999);
        const anchored = try Model.draw(&model, ctx);
        var older = model.state().?;
        const item = [_]wire.TuiEntry{.{ .id = @intCast(98 - i), .role = .assistant, .parts = &.{.{ .kind = .text, .text = "Older page\n\nPreserve my viewport" }} }};
        older.entries = &item;
        try model.acceptOlder(older);
        // Keep the current entry in the snapshot arena, like real replies.
        const owned = model.snapshot.?.arena.allocator();
        older.entries = try owned.dupe(wire.TuiEntry, &item);
        model.snapshot.?.value.case0.snapshot = older;
        const drawn = try Model.draw(&model, ctx);
        for (0..model.chat_height) |y| try std.testing.expectEqualStrings(try testSurfaceRowText(alloc, anchored, y, 0), try testSurfaceRowText(alloc, drawn, y, 0));
    }
    try std.testing.expectEqual(Scrollback.max_pages, model.scrollback.pages.items.len);
    try std.testing.expect(model.scrollback.newer_omitted);
    model.resetHistory();
    try std.testing.expectEqual(0, model.scrollback.pages.items.len);
    try std.testing.expect(!model.history_browsing and !model.pad_newest and !model.older_wanted);
}

test "warm viewport draw allocations do not scale with offscreen retained pages" {
    const a = std.testing.allocator;
    var bridge: Bridge = .{ .a = a, .io = std.testing.io, .child = undefined };
    var model = try testChatModel(a, &bridge);
    defer model.deinit();
    fw.DrawContext.init(.unicode);
    const entries = [_]wire.TuiEntry{.{ .id = 42, .role = .assistant, .parts = &.{.{ .kind = .text, .text = "# Title\n\n```zig\nconst x = 1;\n```\n\nMore than one row" }} }};
    var one_page: usize = 0;
    for (0..Scrollback.max_pages) |i| {
        _ = try model.scrollback.retain(a, &entries, 0);
        for (0..2) |pass| {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            // Count layout requests, not backing arena chunks: their capacities
            // depend on whether the backing allocator can grow them in place.
            var counter = std.testing.FailingAllocator.init(arena.allocator(), .{ .resize_fail_index = 0 });
            const ctx: fw.DrawContext = .{ .arena = counter.allocator(), .min = .{}, .max = .{}, .cell_size = .{ .width = 8, .height = 16 } };
            const view = try model.historyViewport(ctx, 80, 2, "empty");
            try std.testing.expectEqual(2, view.len);
            if (pass == 1) {
                if (i == 0) one_page = counter.allocated_bytes;
                try std.testing.expectEqual(one_page, counter.allocated_bytes);
            }
        }
    }
}

test "automatic older intent waits for the slot, yields to sends, cancels on down and stays out of dialogs" {
    const a = std.testing.allocator;
    var bridge: Bridge = .{ .a = a, .io = std.testing.io, .child = undefined, .pending = .{ .version = 1, .id = "poll", .action = .poll } };
    defer bridge.output.deinit(a);
    var model = try testChatModel(a, &bridge);
    defer model.deinit();
    model.snapshot.?.value.case0.snapshot.hasOlder = true;
    model.scroll_max = 10;
    model.scrollChat(true, 10);
    model.pin_top = false; // Draw acknowledges the reached boundary.
    try model.flushOlder();
    try std.testing.expect(model.older_wanted and bridge.sequence == 0);
    model.scrollChat(false, 1);
    bridge.pending = null;
    try model.flushOlder();
    try std.testing.expect(!model.older_wanted and bridge.sequence == 0);
    model.scrollChat(true, 1);
    model.pin_top = false;
    model.queued_send = true;
    try model.flushOlder();
    try std.testing.expect(bridge.sequence == 0);
    model.queued_send = false;
    for (std.enums.values(View)) |view| if (view != .chat) {
        model.view = view;
        try model.flushOlder();
        try std.testing.expect(bridge.sequence == 0);
        model.view = .chat;
    };
    for ([_]*bool{ &model.task_form, &model.command_mode, &model.leader, &model.paste_mode }) |flag| {
        flag.* = true;
        try model.flushOlder();
        try std.testing.expect(bridge.sequence == 0);
        flag.* = false;
    }
    try model.flushOlder();
    try std.testing.expect(model.auto_older and !model.older_wanted);
    try std.testing.expectEqual(1, bridge.sequence);
    model.frame = model.older_started + 4;
    try std.testing.expect(!model.loadingOlder());
    model.frame += 3; // A delayed event loop can skip the exact five-tick boundary.
    try std.testing.expect(model.loadingOlder());
    for (0..5) |_| {
        model.scrollChat(true, 3);
        try model.flushOlder();
    }
    try std.testing.expectEqual(1, bridge.sequence);
}

test "sidebar flickers only visible fresh active names and tool text, without changing layout or data" {
    const a = std.testing.allocator;
    var bridge: Bridge = .{ .a = a, .io = std.testing.io, .child = undefined };
    var model = try testChatModel(a, &bridge);
    defer model.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    fw.DrawContext.init(.unicode);
    var ctx: fw.DrawContext = .{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = 140, .height = 60 }, .cell_size = .{ .width = 8, .height = 16 } };
    const snap = &model.snapshot.?.value.case0.snapshot;
    var children = [_]wire.SubagentItem{
        .{ .chatId = "3", .title = "Review task", .agentName = "DS001", .status = .{ .state = .working } },
        .{ .chatId = "2", .title = "Finished task", .agentName = "DS002", .status = .{ .state = .done, .taskId = "10" } },
    };
    snap.subagents = .{ .chatId = "1", .items = &children, .hasMore = false };
    snap.activityKnown = true;
    snap.activeTools = &.{ "bash", "mcp_lookup_alias", "mcp_blocked_alias", "absent" };
    snap.toolInventory = .{ .chatId = "1", .builtins = &.{.{ .name = "bash", .location = .worker }}, .mcp = &.{
        .{ .profileId = "workspace", .machineId = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .location = .worker, .state = .enabled, .revision = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc", .tools = &.{.{ .name = "lookup", .alias = "mcp_lookup_alias" }} },
        .{ .profileId = "blocked", .machineId = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .location = .worker, .state = .not_granted, .revision = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc", .tools = &.{.{ .name = "blocked", .alias = "mcp_blocked_alias" }} },
    } };
    const bright = try Model.draw(&model, ctx);
    try std.testing.expect(model.sidebar_flickering and !model.freshBusy()); // Parent need not be busy.
    const left = Theme.Layout.init(140, null).main + 2;
    var active_rows: usize = 0;
    for (0..bright.size.height - 3) |y| {
        const text = try testSurfaceRowText(ctx.arena, bright, y, left);
        if (std.mem.startsWith(u8, text, "DS001")) {
            active_rows += 1;
            for (0..5) |x| try std.testing.expectEqualDeep(Theme.green.fg, bright.buffer[y * 140 + left + x].style.fg);
            for (left + 5..139) |x| try std.testing.expectEqualDeep(dim.fg, bright.buffer[y * 140 + x].style.fg);
        } else if (std.mem.startsWith(u8, text, "● worker · bash") or std.mem.startsWith(u8, text, "● worker · workspace/lookup")) {
            active_rows += 1;
            try std.testing.expectEqualDeep(Theme.green.fg, bright.buffer[y * 140 + left].style.fg);
        } else if (std.mem.startsWith(u8, text, "DS002") or std.mem.eql(u8, text, "Review task") or std.mem.eql(u8, text, "Finished task")) {
            for (left..139) |x| try std.testing.expectEqualDeep(dim.fg, bright.buffer[y * 140 + x].style.fg);
        }
    }
    try std.testing.expectEqual(3, active_rows);
    for ([_]u64{ 1, 4, 5, 6, 18, 24, 46, 48 }) |frame| {
        model.frame = frame;
        try std.testing.expectEqual(Theme.activityChanged(0, frame), model.sidebarFlickerChanged(0));
        const drawn = try Model.draw(&model, ctx);
        for (bright.buffer, drawn.buffer) |original, cell| {
            try std.testing.expectEqualStrings(original.char.grapheme, cell.char.grapheme);
            try std.testing.expectEqualDeep(original.style.bg, cell.style.bg);
            try std.testing.expectEqualDeep(if (std.meta.eql(original.style.fg, Theme.green.fg)) Theme.activityStyle(frame).fg else original.style.fg, cell.style.fg);
        }
    }
    // Stale/offline/fenced observations never light up yesterday's work.
    for (0..3) |reason| {
        model.frame = if (reason == 0) 100 else 0;
        model.online = reason != 1;
        bridge.failed = reason == 2;
        const stale = try Model.draw(&model, ctx);
        try std.testing.expect(!model.sidebar_flickering and !model.sidebarFlickerChanged(4));
        try testSidebarPalette(stale, Theme.Layout.init(140, null), false);
    }
    model.frame = 0;
    model.online = true;
    bridge.failed = false;
    snap.activeTools = &.{};
    for ([_]?wire.AgentStatus{ .{ .state = .done, .taskId = "10" }, .{ .state = .@"error", .taskId = "10" }, .{ .state = .idle }, null }) |status| {
        children[0].status = status;
        const idle = try Model.draw(&model, ctx);
        try std.testing.expect(!model.sidebar_flickering);
        try testSidebarPalette(idle, Theme.Layout.init(140, null), false);
    }
    // No animation wakeups for clipped/hidden work or other views. Full :tools
    // retains its static green palette, including during an 'a' phase.
    children[0].status = .{ .state = .working };
    snap.activeTools = &.{"bash"};
    model.frame = 4;
    model.view = .tools;
    const tools = try Model.draw(&model, ctx);
    try std.testing.expect(!model.sidebar_flickering);
    var static_green = false;
    for (tools.buffer) |cell| if (std.meta.eql(cell.style.fg, Theme.green.fg)) {
        static_green = true;
    };
    try std.testing.expect(static_green);
    model.view = .chat;
    model.sidebar_override = false;
    _ = try Model.draw(&model, ctx);
    try std.testing.expect(!model.sidebar_flickering);
    model.sidebar_override = true;
    ctx.max.height = 9;
    _ = try Model.draw(&model, ctx);
    try std.testing.expect(!model.sidebar_flickering);
    try std.testing.expect(bridge.pending == null and bridge.output.items.len == 0);
}

test "reaching the bottom returns historical views once, defers behind reads and sends, and cancels on upward intent" {
    const a = std.testing.allocator;
    var bridge: Bridge = .{ .a = a, .io = std.testing.io, .child = undefined };
    defer bridge.output.deinit(a);
    var model = try testChatModel(a, &bridge);
    defer model.deinit();
    try model.editor.set("Keep exact unsent text\n界");
    const snap = &model.snapshot.?.value.case0.snapshot;
    snap.hasOlder = true;
    model.scroll_max = 20;
    // Top reached but no older read was sent: just resume ordinary live polling.
    model.scrollChat(true, 20);
    model.scrollChat(false, 20);
    try model.flushLatest();
    try std.testing.expect(!model.history_browsing and !model.latest_wanted and !model.older_wanted);
    try std.testing.expect(bridge.pending == null);
    // Manual older and a cache whose newest pages were evicted both need a fresh latest read.
    snap.historical = true;
    model.scrollback.newer_omitted = true;
    model.scroll = 10;
    model.scrollChat(false, 9);
    try std.testing.expect(!model.latest_wanted);
    bridge.pending = .{ .version = 1, .id = "poll", .action = .poll };
    model.scrollChat(false, 1);
    try model.flushLatest();
    try std.testing.expect(model.latest_wanted and model.returningLatest() and bridge.sequence == 0);
    model.scrollChat(true, 1);
    bridge.pending = null;
    try model.flushLatest();
    try std.testing.expect(!model.latest_wanted and bridge.sequence == 0);
    model.scrollChat(false, 1);
    model.queued_send = true;
    try model.flushLatest();
    try std.testing.expect(model.latest_wanted and bridge.sequence == 0);
    model.queued_send = false;
    for (std.enums.values(View)) |view| if (view != .chat) {
        model.view = view;
        try model.flushLatest();
        try std.testing.expect(bridge.sequence == 0);
        model.view = .chat;
    };
    for ([_]*bool{ &model.task_form, &model.command_mode, &model.leader, &model.paste_mode }) |flag| {
        flag.* = true;
        try model.flushLatest();
        try std.testing.expect(bridge.sequence == 0);
        flag.* = false;
    }
    try model.flushLatest();
    try std.testing.expectEqual(Action.latest, bridge.pending.?.action);
    try std.testing.expect(!model.latest_wanted);
    for (0..5) |_| {
        model.scrollChat(false, 3);
        try model.flushLatest();
    }
    try std.testing.expectEqual(1, bridge.sequence);
    // A successful latest read resets local history; a later down gesture is a no-op.
    bridge.pending = null;
    snap.historical = false;
    model.resetHistory();
    model.scrollChat(false, 3);
    try model.flushLatest();
    try std.testing.expect(!model.returningLatest() and !model.scrollback.newer_omitted and bridge.sequence == 1);
    // A short exhausted page can be both the top and bottom; down resumes
    // without inventing a read or requiring :latest after the start notice.
    snap.hasOlder = false;
    model.scroll_max = 0;
    model.scrollChat(true, 0);
    try std.testing.expect(model.history_browsing);
    model.scrollChat(false, 1);
    try model.flushLatest();
    try std.testing.expect(!model.history_browsing and bridge.sequence == 1);
    // Reaching bottom while older is in flight retains one return intent.
    bridge.pending = .{ .version = 1, .id = "older", .action = .older };
    model.auto_older = true;
    model.history_browsing = true;
    model.scroll = 3;
    model.scrollChat(false, 3);
    try model.flushLatest();
    try std.testing.expect(model.latest_wanted and bridge.sequence == 1);
    var older = snap.*;
    older.historical = true;
    try model.acceptOlder(older);
    snap.* = older;
    bridge.pending = null;
    try model.flushLatest();
    try std.testing.expectEqual(Action.latest, bridge.pending.?.action);
    try std.testing.expectEqual(2, bridge.sequence);
    try std.testing.expectEqualStrings("Keep exact unsent text\n界", model.editor.text.items);
    // A fenced bridge must not keep automatic work armed.
    bridge.pending = null;
    model.latest_wanted = true;
    bridge.failed = true;
    try model.flushLatest();
    try std.testing.expect(!model.latest_wanted and !model.returningLatest());
}

test "admitted chat messages use grey text and markers without any blue or Markdown background" {
    const a = std.testing.allocator;
    var bridge: Bridge = .{ .a = a, .io = std.testing.io, .child = undefined };
    var model = try testChatModel(a, &bridge);
    defer model.deinit();
    const snap = &model.snapshot.?.value.case0.snapshot;
    const text = "**Pending** `code` 界\n\n```sh\necho hello\n```\n\n| Heading | Value |\n| --- | --- |\n| left | right |";
    snap.entries = &.{};
    snap.admittedInputs = &.{.{ .requestId = "request", .text = text }};
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    fw.DrawContext.init(.unicode);
    var ctx: fw.DrawContext = .{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = 140, .height = 60 }, .cell_size = .{ .width = 8, .height = 16 } };
    for ([_]u16{ 40, 80, 140 }) |width| {
        ctx.max.width = width;
        const surface = try Model.draw(&model, ctx);
        try std.testing.expect(std.mem.indexOf(u8, try testSurfaceText(ctx.arena, surface), "Pending") != null);
        var markers: usize = 0;
        for (0..model.chat_height) |y| for (0..Theme.Layout.init(width, null).main) |x| {
            const cell = surface.buffer[y * width + x];
            try std.testing.expectEqualDeep(base.bg, cell.style.bg);
            if (!std.mem.eql(u8, cell.char.grapheme, " ") and cell.char.grapheme.len != 0) try std.testing.expectEqualDeep(dim.fg, cell.style.fg);
            if (std.mem.eql(u8, cell.char.grapheme, "•")) markers += 1;
        };
        try std.testing.expectEqual(1, markers);
        try std.testing.expectEqual(0, model.page_rows); // Not a fabricated history entry.
        try std.testing.expectEqual(model.rendered_rows, model.admitted_rows);
    }
    // Once observed, the single canonical user message has normal styling.
    snap.admittedInputs = null;
    snap.entries = &.{.{ .id = 1, .role = .user, .parts = &.{.{ .kind = .text, .text = "Confirmed" }} }};
    const surface = try Model.draw(&model, ctx);
    try std.testing.expectEqualDeep(Theme.user.bg, surface.buffer[2 * 140 + 4].style.bg);
    try std.testing.expectEqualDeep(base.fg, surface.buffer[2 * 140 + 4].style.fg);
}

test "admitted echoes stay at the cached live edge, never enter scrollback pages, and hide on newest eviction" {
    const a = std.testing.allocator;
    var bridge: Bridge = .{ .a = a, .io = std.testing.io, .child = undefined };
    var model = try testChatModel(a, &bridge);
    defer model.deinit();
    const snap = &model.snapshot.?.value.case0.snapshot;
    snap.entries = &.{.{ .id = 100, .role = .user, .parts = &.{.{ .kind = .text, .text = "canonical" }} }};
    snap.admittedInputs = &.{.{ .requestId = "r", .text = "unobserved echo" }};
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    fw.DrawContext.init(.unicode);
    const ctx: fw.DrawContext = .{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = 100, .height = 40 }, .cell_size = .{ .width = 8, .height = 16 } };
    _ = try Model.draw(&model, ctx);
    model.pad_newest = true;
    for (0..17) |i| {
        var next = snap.*;
        const entries = try ctx.arena.alloc(wire.TuiEntry, 1);
        entries[0] = .{ .id = @intCast(99 - i), .role = .user, .parts = &.{.{ .kind = .text, .text = "older canonical" }} };
        next.entries = entries;
        next.historical = true;
        model.auto_older = true;
        try model.acceptOlder(next);
        snap.* = next;
        model.scroll = 0;
        const surface = try Model.draw(&model, ctx);
        const shown = try testSurfaceText(ctx.arena, surface);
        try std.testing.expectEqual(i < 16, std.mem.indexOf(u8, shown, "unobserved echo") != null);
        for (model.scrollback.pages.items) |page| for (page.entries()) |entry| for (entry.parts) |part| try std.testing.expect(std.mem.indexOf(u8, part.text, "unobserved") == null);
    }
    model.resetHistory();
    _ = try Model.draw(&model, ctx); // A manual historical page has no live-edge echo.
    try std.testing.expectEqual(0, model.admitted_rows);
    snap.historical = false;
    const restored = try testSurfaceText(ctx.arena, try Model.draw(&model, ctx));
    try std.testing.expect(std.mem.indexOf(u8, restored, "unobserved echo") != null);
}

test "command Tab completion is local, preserves locked input, and Shift-Tab never changes settings" {
    const a = std.testing.allocator;
    var bridge: Bridge = .{ .a = a, .io = std.testing.io, .child = undefined };
    defer bridge.output.deinit(a);
    var model = try testChatModel(a, &bridge);
    defer model.deinit();
    var ctx: fw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
    defer ctx.cmds.deinit(a);
    const snap = &model.snapshot.?.value.case0.snapshot;
    snap.subagents = .{ .chatId = "1", .hasMore = true, .items = &.{
        .{ .chatId = "3", .title = "second", .agentName = "DS002" },
        .{ .chatId = "2", .title = "first", .agentName = "DS001" },
    } };
    snap.modelSettings = .{ .hubId = "hub", .chatId = "1", .selection = .{ .provider = "mock", .modelId = "echo", .thinkingLevel = .off }, .defaultModel = .{ .provider = "mock", .modelId = "echo" }, .models = &.{.{ .provider = "mock", .modelId = "echo", .name = "Echo", .thinkingLevels = &.{ .off, .low }, .defaultThinkingLevel = .off }} };
    try model.editor.set("Keep exact unsent input\n界");
    model.editor.mode = .normal;
    try model.press(&ctx, .{ .codepoint = ':' });
    try model.press(&ctx, .{ .codepoint = 's', .text = "su" });
    try model.press(&ctx, .{ .codepoint = vaxis.Key.tab });
    try std.testing.expectEqualStrings("subagent ", model.command.items);
    try model.press(&ctx, .{ .codepoint = 'd', .text = "ds" });
    try model.press(&ctx, .{ .codepoint = vaxis.Key.tab });
    try std.testing.expectEqualStrings("subagent DS001", model.command.items);
    try model.press(&ctx, .{ .codepoint = vaxis.Key.tab, .mods = .{ .shift = true } });
    try std.testing.expectEqualStrings("subagent DS002", model.command.items);
    try std.testing.expectEqual(wire.ThinkingLevel.off, snap.modelSettings.?.selection.thinkingLevel);
    try model.press(&ctx, .{ .codepoint = vaxis.Key.backspace });
    try model.press(&ctx, .{ .codepoint = vaxis.Key.tab });
    try std.testing.expectEqualStrings("subagent DS001", model.command.items);
    model.note("Retain this unrelated warning");
    snap.draft = .{ .requestId = "saved", .kind = .input, .text = "Original draft", .saved = true, .clipped = false };
    model.uncertain = true;
    model.queued_send = true;
    bridge.failed = true;
    bridge.pending = .{ .version = 1, .id = "poll", .action = .poll };
    try model.press(&ctx, .{ .codepoint = vaxis.Key.tab });
    try std.testing.expectEqualStrings("subagent DS002", model.command.items);
    try std.testing.expectEqualStrings("Retain this unrelated warning", model.notice[0..model.notice_len]);
    try std.testing.expectEqualStrings("Original draft", snap.draft.?.text);
    try model.press(&ctx, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(!model.command_mode and model.queued_send and model.uncertain);
    try std.testing.expectEqualStrings("Keep exact unsent input\n界", model.editor.text.items);
    try std.testing.expectEqual(0, bridge.output.items.len);
    try std.testing.expectEqual(0, bridge.sequence);
    try std.testing.expectEqual(Action.poll, bridge.pending.?.action);
    // Completion can suggest even a detach command; only Enter executes it.
    try model.press(&ctx, .{ .codepoint = ':' });
    try model.press(&ctx, .{ .codepoint = 'q', .text = "q!" });
    try model.press(&ctx, .{ .codepoint = vaxis.Key.tab });
    try std.testing.expect(!ctx.quit);
    try model.press(&ctx, .{ .codepoint = vaxis.Key.escape });
    try model.press(&ctx, .{ .codepoint = ':' });
    try model.press(&ctx, .{ .codepoint = 'h', .text = "he" });
    try model.press(&ctx, .{ .codepoint = vaxis.Key.tab });
    try std.testing.expect(model.view != .help);
    try model.press(&ctx, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(model.view == .help and !model.command_mode and !ctx.quit);
}

test "subagent completion retains sibling names through inspection but clears unrelated parent scopes" {
    const a = std.testing.allocator;
    var bridge: Bridge = .{ .a = a, .io = std.testing.io, .child = undefined };
    var model = try testChatModel(a, &bridge);
    defer model.deinit();
    const snap = &model.snapshot.?.value.case0.snapshot;
    snap.subagents = .{ .chatId = "1", .items = &.{.{ .chatId = "2", .title = "Review", .agentName = "DS001" }}, .hasMore = true };
    model.observeCompletionNames();
    snap.chatId = "2";
    snap.kind = .subagent;
    snap.inspectParentChatId = "1";
    snap.agentName = "DS999"; // Successfully inspected by name, outside the sampled window.
    snap.subagents = .{ .chatId = "2", .items = &.{.{ .chatId = "3", .title = "Grandchild", .agentName = "ZZ001" }}, .hasMore = false };
    model.observeCompletionNames();
    try model.command.appendSlice(a, "subagent ds");
    try model.completion.complete(a, &model.command, &model.completion_names, false);
    try std.testing.expectEqualStrings("subagent DS001", model.command.items);
    try model.completion.complete(a, &model.command, &model.completion_names, false);
    try std.testing.expectEqualStrings("subagent DS999", model.command.items);
    model.completion.reset();
    model.command.clearRetainingCapacity();
    try model.command.appendSlice(a, "subagent zz");
    try model.completion.complete(a, &model.command, &model.completion_names, false);
    try std.testing.expectEqualStrings("subagent zz", model.command.items);
    snap.chatId = "1";
    snap.inspectParentChatId = null;
    snap.kind = .main;
    snap.subagents = null; // Unavailable observation does not revoke known names.
    model.observeCompletionNames();
    try std.testing.expectEqual(2, model.completion_names.len);
    snap.chatId = "7";
    model.observeCompletionNames();
    try std.testing.expectEqual(0, model.completion_names.len);
    try std.testing.expect(!model.completion.active);
}

fn selectionTestDraw(a: std.mem.Allocator, width: u16, height: u16) fw.DrawContext {
    fw.DrawContext.init(.unicode);
    return .{ .arena = a, .min = .{}, .max = .{ .width = width, .height = height }, .cell_size = .{ .width = 8, .height = 16 } };
}
fn selectionTestMouse(x: i16, y: i16) vaxis.Mouse {
    return .{ .col = x, .row = y, .button = .left, .type = .press, .mods = .{} };
}

test "select message keyboard mode locks exact unsent editor state and all prompt actions" {
    const a = std.testing.allocator;
    var bridge: Bridge = .{ .a = a, .io = std.testing.io, .child = undefined };
    defer bridge.output.deinit(a);
    var model = try testChatModel(a, &bridge);
    defer model.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const draw_ctx = selectionTestDraw(arena.allocator(), 100, 40);
    var event_ctx: fw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
    defer event_ctx.cmds.deinit(a);
    const exact = "  Unsent 界 é 👩‍💻\ntrailing  \n";
    try model.editor.set(exact);
    model.editor.cursor = 3;
    model.editor.mode = .insert;
    model.snapshot.?.value.case0.snapshot.entries = &.{
        .{ .id = 1, .role = .user, .parts = &.{.{ .kind = .text, .text = "Oldest" }} },
        .{ .id = 2, .role = .tool, .parts = &.{.{ .kind = .tool, .toolName = "bash", .text = "not selectable" }} },
        .{ .id = 3, .role = .note, .parts = &.{.{ .kind = .notice, .text = "not a typed message" }} },
        .{ .id = 4, .role = .note, .parts = &.{.{ .kind = .text, .text = "Typed task message" }} },
        .{ .id = 5, .role = .assistant, .parts = &.{.{ .kind = .text, .text = "Newest retained" }} },
        .{ .id = 6, .role = .assistant, .parts = &.{.{ .kind = .tool_request, .text = "read" }} },
    };
    _ = try Model.draw(&model, draw_ctx);
    try model.press(&event_ctx, .{ .codepoint = 'p', .mods = .{ .ctrl = true } });
    try std.testing.expect(model.selected_message == null); // Insert Ctrl-P is not chat navigation.
    model.editor.mode = .normal;
    try model.press(&event_ctx, .{ .codepoint = 'p', .mods = .{ .ctrl = true } });
    try std.testing.expectEqual(@as(?i64, 5), model.selected_message);
    const before = model.editor;
    for ([_]vaxis.Key{
        .{ .codepoint = 'x', .text = "x" },               .{ .codepoint = 'i', .text = "i" },                            .{ .codepoint = 'a', .text = "a" },
        .{ .codepoint = 'p', .text = "p" },               .{ .codepoint = 'u', .text = "u" },                            .{ .codepoint = ' ', .text = " " },
        .{ .codepoint = vaxis.Key.enter },                .{ .codepoint = vaxis.Key.enter, .mods = .{ .shift = true } }, .{ .codepoint = 's', .mods = .{ .ctrl = true } },
        .{ .codepoint = 'j', .mods = .{ .ctrl = true } }, .{ .codepoint = vaxis.Key.tab },                               .{ .codepoint = vaxis.Key.tab, .mods = .{ .shift = true } },
        .{ .codepoint = 'w', .mods = .{ .ctrl = true } }, .{ .codepoint = 'r', .mods = .{ .ctrl = true } },
    }) |key| try model.press(&event_ctx, key);
    try Model.event(&model, &event_ctx, .paste_start);
    try model.press(&event_ctx, .{ .codepoint = 0, .text = "must not enter prompt\n" });
    try Model.event(&model, &event_ctx, .paste_end);
    for ([_][]const u8{ "send", "discard", "retry", "cancel", "new", "new-child", "child-open 2", "select 2", "hub", "parent", "agentsmd", "model", "tasks" }) |cmd| {
        try model.command.appendSlice(a, cmd);
        try model.ex(&event_ctx);
    }
    try std.testing.expectEqualStrings(exact, model.editor.text.items);
    try std.testing.expectEqual(before.cursor, model.editor.cursor);
    try std.testing.expectEqual(before.mode, model.editor.mode);
    try std.testing.expectEqual(before.undo.items.len, model.editor.undo.items.len);
    try std.testing.expect(!model.external_edit and !model.leader and !model.window_prefix and !model.queued_send);
    try std.testing.expect(bridge.pending == null and bridge.sequence == 0);
    const selected_surface = try Model.draw(&model, draw_ctx);
    try std.testing.expect(selected_surface.cursor == null);
    try std.testing.expect(std.mem.indexOf(u8, try testSurfaceText(draw_ctx.arena, selected_surface), "SELECT MESSAGE") != null);
    for ([_]i64{ 4, 1 }) |id| {
        try model.press(&event_ctx, .{ .codepoint = 'p', .mods = .{ .ctrl = true } });
        try std.testing.expectEqual(@as(?i64, id), model.selected_message);
    }
    for ([_]i64{ 4, 5 }) |id| {
        try model.press(&event_ctx, .{ .codepoint = 'n', .mods = .{ .ctrl = true } });
        try std.testing.expectEqual(@as(?i64, id), model.selected_message);
    }
    try model.press(&event_ctx, .{ .codepoint = 'n', .mods = .{ .ctrl = true } });
    try std.testing.expect(model.selected_message == 5 and model.newer.?.phase == .wanted);
    model.newer.?.phase = .inflight;
    var end = model.state().?;
    end.newerFound = false;
    try std.testing.expect(!model.acceptNewer(end));
    try std.testing.expect(model.selected_message == null and model.focus == .prompt);
    try std.testing.expect((try Model.draw(&model, draw_ctx)).cursor != null);
    // Deferred sends are postponed, not dropped or sent by selecting a message.
    model.selectMessage(5, false);
    model.queued_send = true;
    try model.flushQueuedSend();
    try std.testing.expect(model.queued_send and bridge.pending == null);
    model.clearSelection(false);
    try model.flushQueuedSend();
    try std.testing.expect(bridge.pending.?.action == .send and !model.queued_send);
}

test "message clicks wait for release and paint only a left border, preserving markdown and panel backgrounds" {
    const a = std.testing.allocator;
    var bridge: Bridge = .{ .a = a, .io = std.testing.io, .child = undefined };
    var model = try testChatModel(a, &bridge);
    defer model.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var event_ctx: fw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
    defer event_ctx.cmds.deinit(a);
    model.snapshot.?.value.case0.snapshot.entries = &.{
        .{ .id = 10, .role = .user, .parts = &.{.{ .kind = .text, .text = "**User** `code`" }} },
        .{ .id = 11, .role = .assistant, .parts = &.{.{ .kind = .text, .text = "# Heading\n\n**bold** *italic* ~~strike~~ [link](https://example.com) 界\n\n```zig\nconst x = 1;\n```\n\n| Name | State |\n| --- | --- |\n| 界 | ready |" }} },
        .{ .id = 12, .role = .tool, .parts = &.{.{ .kind = .tool, .toolName = "bash", .text = "not selectable" }} },
    };
    try model.editor.set("  preserved unsent\ntext  ");
    model.editor.mode = .insert;
    model.editor.cursor = 5;
    for ([_]u16{ 140, 60, 112, 20 }) |width| {
        const draw_ctx = selectionTestDraw(arena.allocator(), width, 40);
        model.scroll = 0;
        model.clearSelection(false);
        const plain = try Model.draw(&model, draw_ctx);
        const layout = Theme.Layout.init(width, null);
        var hit_row: ?usize = null;
        for (model.message_hits[0..model.message_hit_height], 0..) |id, y| if (id == 11) {
            hit_row = y;
            break;
        };
        const y = hit_row.?;
        // Both outer margins belong to the panel, not the sidebar separator.
        for ([_]i16{ 0, @intCast(layout.main - 1) }) |x| {
            var mouse = selectionTestMouse(x, @intCast(y));
            event_ctx.redraw = false;
            try Model.event(&model, &event_ctx, .{ .mouse = mouse });
            try std.testing.expect(model.selected_message == null and !event_ctx.redraw);
            // Ordinary redraws while held must not turn the press into a click.
            _ = try Model.draw(&model, draw_ctx);
            mouse.type = .release;
            try Model.event(&model, &event_ctx, .{ .mouse = mouse });
            try std.testing.expectEqual(@as(?i64, 11), model.selected_message);
            try std.testing.expectEqual(Editor.Mode.insert, model.editor.mode);
            try std.testing.expectEqual(5, model.editor.cursor);
            const colored = try Model.draw(&model, draw_ctx);
            try std.testing.expect(colored.cursor == null);
            for (model.message_hits[0..model.message_hit_height], 0..) |id, row| {
                for (0..layout.main) |col| {
                    const cell = colored.buffer[row * width + col];
                    var expected = plain.buffer[row * width + col];
                    if (id == 11) {
                        expected.style.fg = if (col == 0) Theme.orange.fg else base.fg;
                        if (col == 0) expected.char = .{ .grapheme = "│", .width = 1 };
                    }
                    try std.testing.expect(!std.meta.eql(Theme.orange.fg, cell.style.bg));
                    try std.testing.expectEqualDeep(expected, cell);
                }
            }
            // Fresh end proof restores the exact prior editing mode/cursor.
            try model.press(&event_ctx, .{ .codepoint = 'n', .mods = .{ .ctrl = true } });
            model.newer.?.phase = .inflight;
            var end = model.state().?;
            end.newerFound = false;
            try std.testing.expect(!model.acceptNewer(end));
            try std.testing.expect(model.selected_message == null and model.editor.mode == .insert);
        }
        for ([_][2]i16{ .{ @intCast(layout.main), @intCast(y) }, .{ 0, @intCast(model.message_hit_height) }, .{ 0, 37 }, .{ 0, 39 }, .{ -1, 0 }, .{ 0, -1 } }) |point| {
            var mouse = selectionTestMouse(point[0], point[1]);
            try Model.event(&model, &event_ctx, .{ .mouse = mouse });
            mouse.type = .release;
            try Model.event(&model, &event_ctx, .{ .mouse = mouse });
            try std.testing.expect(model.selected_message == null);
        }
        var modified = selectionTestMouse(0, @intCast(y));
        modified.mods.shift = true;
        try Model.event(&model, &event_ctx, .{ .mouse = modified });
        modified.mods.shift = false;
        for ([_]vaxis.Mouse.Type{ .release, .drag, .motion }) |kind| {
            modified.type = kind;
            try Model.event(&model, &event_ctx, .{ .mouse = modified });
        }
        try std.testing.expect(model.selected_message == null);
        // Dialog and too-small layouts invalidate the map instead of retaining old hits.
        model.view = .tools;
        _ = try Model.draw(&model, draw_ctx);
        try std.testing.expectEqual(0, model.message_hit_height);
        try Model.event(&model, &event_ctx, .{ .mouse = selectionTestMouse(0, @intCast(y)) });
        try std.testing.expect(model.selected_message == null);
        model.view = .chat;
        _ = try Model.draw(&model, selectionTestDraw(arena.allocator(), 10, 8));
        try std.testing.expectEqual(0, model.message_hit_height);
    }
    try std.testing.expectEqualStrings("  preserved unsent\ntext  ", model.editor.text.items);
}

test "selection border and speaker stay distinct with a narrow forced sidebar" {
    const a = std.testing.allocator;
    var bridge: Bridge = .{ .a = a, .io = std.testing.io, .child = undefined };
    var model = try testChatModel(a, &bridge);
    defer model.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    model.sidebar_override = true;
    model.snapshot.?.value.case0.snapshot.entries = &.{
        .{ .id = 10, .role = .user, .parts = &.{.{ .kind = .text, .text = "User" }} },
        .{ .id = 11, .role = .assistant, .parts = &.{.{ .kind = .text, .text = "Answer" }} },
    };
    for (20..27) |width| {
        const draw_ctx = selectionTestDraw(arena.allocator(), @intCast(width), 24);
        const layout = Theme.Layout.init(@intCast(width), true);
        model.clearSelection(false);
        const plain = try Model.draw(&model, draw_ctx);
        for ([_]i64{ 10, 11 }) |selected_id| {
            model.selectMessage(selected_id, false);
            const surface = try Model.draw(&model, draw_ctx);
            var saw_speaker = false;
            for (model.message_hits[0..model.message_hit_height], 0..) |id, row| {
                for (0..width) |col| {
                    var expected = plain.buffer[row * width + col];
                    if (id == selected_id and col < layout.main) {
                        expected.style.fg = if (col == 0) Theme.orange.fg else base.fg;
                        if (col == 0) expected.char = .{ .grapheme = "│", .width = 1 };
                        if (col == @max(1, layout.x -| 2) and !std.mem.eql(u8, expected.char.grapheme, " ")) saw_speaker = true;
                    }
                    try std.testing.expectEqualDeep(expected, surface.buffer[row * width + col]);
                }
            }
            try std.testing.expect(saw_speaker);
        }
    }
}

test "message mouse drags modifiers stale releases and context changes never steal text selection" {
    const a = std.testing.allocator;
    const Case = enum { drag, motion, return_to_origin, moved_release, pixel_release, shift_press, shift_release, ctrl_release, alt_release, right_button, stray_release, key, paste, focus, leave, scroll, resize, stale_hit, dialog, disabled };
    for ([_]bool{ false, true }) |already_selected| for (std.meta.tags(Case)) |case| {
        var bridge: Bridge = .{ .a = a, .io = std.testing.io, .child = undefined };
        var model = try testChatModel(a, &bridge);
        defer model.deinit();
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var ctx: fw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
        defer ctx.cmds.deinit(a);
        model.snapshot.?.value.case0.snapshot.entries = &.{
            .{ .id = 10, .role = .user, .parts = &.{.{ .kind = .text, .text = "Select these words with the terminal mouse" }} },
            .{ .id = 11, .role = .assistant, .parts = &.{.{ .kind = .text, .text = "Existing selection must not change" }} },
        };
        try model.editor.set("  keep exact draft 界  ");
        model.editor.cursor = 5;
        model.editor.mode = .insert;
        if (already_selected) model.selectMessage(11, false);
        const draw_ctx = selectionTestDraw(arena.allocator(), 100, 40);
        _ = try Model.draw(&model, draw_ctx);
        var y: i16 = 0;
        while (model.message_hits[@intCast(y)] != 10) : (y += 1) {}
        var mouse = selectionTestMouse(15, y);
        if (case == .shift_press) mouse.mods.shift = true;
        if (case != .stray_release) try Model.event(&model, &ctx, .{ .mouse = mouse });
        try std.testing.expectEqual(@as(?i64, if (already_selected) 11 else null), model.selected_message);
        try std.testing.expect(!model.older_wanted and !model.newerActive() and bridge.pending == null);
        var release = selectionTestMouse(15, y);
        release.type = .release;
        switch (case) {
            .drag, .motion, .return_to_origin => {
                mouse.type = if (case == .motion) .motion else .drag;
                if (case == .return_to_origin) mouse.col += 3;
                try Model.event(&model, &ctx, .{ .mouse = mouse });
                mouse.col = 15;
                try Model.event(&model, &ctx, .{ .mouse = mouse });
            },
            .moved_release => release.col += 1,
            .pixel_release => release.xoffset += 1,
            .shift_press, .stray_release => {},
            .shift_release => release.mods.shift = true,
            .ctrl_release => release.mods.ctrl = true,
            .alt_release => release.mods.alt = true,
            .right_button => {
                mouse.button = .right;
                try Model.event(&model, &ctx, .{ .mouse = mouse });
            },
            .key => try model.press(&ctx, .{ .codepoint = vaxis.Key.f12 }),
            .paste => try Model.event(&model, &ctx, .paste_start),
            .focus => try Model.event(&model, &ctx, .focus_out),
            .leave => try Model.event(&model, &ctx, .mouse_leave),
            .scroll => model.scrollChat(true, 1),
            .resize => {
                _ = try Model.draw(&model, selectionTestDraw(arena.allocator(), 90, 40));
                _ = try Model.draw(&model, draw_ctx);
            },
            .stale_hit => model.message_hits[@intCast(y)] = 11,
            .dialog => model.view = .help,
            .disabled => model.mouse_tracking = false,
        }
        try Model.event(&model, &ctx, .{ .mouse = release });
        // Even a subsequent unmodified release at the original position cannot
        // revive a drag or a cancelled candidate.
        release = selectionTestMouse(15, y);
        release.type = .release;
        try Model.event(&model, &ctx, .{ .mouse = release });
        try std.testing.expectEqual(@as(?i64, if (already_selected) 11 else null), model.selected_message);
        try std.testing.expect(model.message_click == null);
        try std.testing.expectEqualStrings("  keep exact draft 界  ", model.editor.text.items);
        try std.testing.expectEqual(5, model.editor.cursor);
        try std.testing.expectEqual(Editor.Mode.insert, model.editor.mode);
        try std.testing.expect(bridge.pending == null and !model.older_wanted and !model.newerActive());
    };
}

test "selection starts at newest visible retained entry not preview or admitted input and scroll keeps input enabled" {
    const a = std.testing.allocator;
    var bridge: Bridge = .{ .a = a, .io = std.testing.io, .child = undefined };
    var model = try testChatModel(a, &bridge);
    defer model.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const draw_ctx = selectionTestDraw(arena.allocator(), 60, 24);
    var event_ctx: fw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
    defer event_ctx.cmds.deinit(a);
    var entries: [30]wire.TuiEntry = undefined;
    for (&entries, 0..) |*entry, i| entry.* = .{ .id = @intCast(i + 1), .role = .assistant, .parts = &.{.{ .kind = .text, .text = "A retained message with wrapped Unicode 界 and enough text to wrap at a narrow width." }} };
    const snap = &model.snapshot.?.value.case0.snapshot;
    snap.entries = &entries;
    snap.admittedInputs = &.{.{ .requestId = "queued", .text = "not retained" }};
    snap.preview = "transient preview";
    model.editor.mode = .normal;
    _ = try Model.draw(&model, draw_ctx);
    // Admitted echoes, preview, notice, prompt and footer cells carry no ID.
    for (0..24) |y| {
        if (y < model.message_hit_height and model.message_hits[y] != null) continue;
        try Model.event(&model, &event_ctx, .{ .mouse = selectionTestMouse(0, @intCast(y)) });
        try std.testing.expect(model.selected_message == null);
    }
    model.scrollChat(true, 9999);
    const scrolled = try Model.draw(&model, draw_ctx);
    try std.testing.expect(model.selected_message == null and scrolled.cursor != null);
    var newest: ?i64 = null;
    for (model.message_hits[0..model.message_hit_height]) |id| if (id != null) {
        newest = id;
    };
    try std.testing.expect(newest.? < 30);
    model.reconcileSelection(); // A poll between the last visible frame and Ctrl-P.
    try model.press(&event_ctx, .{ .codepoint = 'p', .mods = .{ .ctrl = true } });
    try std.testing.expectEqual(newest, model.selected_message);
    for (0..8) |_| try model.press(&event_ctx, .{ .codepoint = 'n', .mods = .{ .ctrl = true } });
    _ = try Model.draw(&model, draw_ctx);
    var selected_visible = false;
    for (model.message_hits[0..model.message_hit_height]) |id| if (id == model.selected_message) {
        selected_visible = true;
    };
    try std.testing.expect(selected_visible);
    const selected_id = model.selected_message;
    const before = model.scroll;
    model.scrollChat(true, 2);
    _ = try Model.draw(&model, draw_ctx);
    try std.testing.expectEqual(selected_id, model.selected_message);
    const kept = model.scroll;
    try model.press(&event_ctx, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(model.selected_message == null and model.editor.mode == .normal);
    try std.testing.expectEqual(kept, model.scroll);
    try std.testing.expect(kept >= before);
    // Scrolling alone must not turn the prompt read-only, even while away.
    model.editor.mode = .insert;
    try model.press(&event_ctx, .{ .codepoint = 'x', .text = "x" });
    try std.testing.expectEqualStrings("x", model.editor.text.items);
    try std.testing.expect((try Model.draw(&model, draw_ctx)).cursor != null);
}

test "selected message viewers are explicit retained ID handoffs and never queue behind reads" {
    const a = std.testing.allocator;
    var bridge: Bridge = .{ .a = a, .io = std.testing.io, .child = undefined };
    var model = try testChatModel(a, &bridge);
    defer model.deinit();
    var ctx: fw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
    defer ctx.cmds.deinit(a);
    model.snapshot.?.value.case0.snapshot.entries = &.{.{ .id = 9, .role = .assistant, .parts = &.{.{ .kind = .text, .text = "[view clipped]" }} }};
    model.snapshot.?.value.case0.snapshot.kind = .subagent;
    try model.editor.set("unsent exact  ");
    model.selectMessage(9, false);
    bridge.pending = .{ .version = 1, .id = "1", .action = .poll };
    try model.press(&ctx, .{ .codepoint = 'v' });
    try std.testing.expect(model.message_view == null and !ctx.quit);
    try std.testing.expect(std.mem.indexOf(u8, model.notice[0..model.notice_len], "Wait for the in-flight") != null);
    bridge.pending = null;
    try std.testing.expect(model.message_view == null); // No retry/automatic open after reply.
    bridge.failed = true;
    try model.press(&ctx, .{ .codepoint = 'l' });
    try std.testing.expect(model.message_view == null and !ctx.quit);
    bridge.failed = false;
    try model.press(&ctx, .{ .codepoint = 'v', .mods = .{ .alt = true } });
    try std.testing.expect(model.message_view == null);
    for ([_]u21{ 'v', 'l' }) |key| {
        ctx.quit = false;
        model.message_view = null;
        try model.press(&ctx, .{ .codepoint = key });
        try std.testing.expect(ctx.quit and !model.external_edit);
        try std.testing.expectEqual(9, model.message_view.?.entry_id);
        try std.testing.expectEqual(if (key == 'v') @import("tui_message_viewer.zig").Kind.nvim else .leaf, model.message_view.?.viewer);
    }
    try std.testing.expectEqualStrings("unsent exact  ", model.editor.text.items);
    try std.testing.expect(bridge.sequence == 0);
    ctx.quit = false;
    try model.press(&ctx, .{ .codepoint = 'c', .mods = .{ .ctrl = true } });
    try std.testing.expect(!ctx.quit); // Detach still protects unsaved input.
    try model.command.appendSlice(a, "q!");
    try model.ex(&ctx);
    try std.testing.expect(ctx.quit);
}

const SelectionTestPipe = struct {
    bridge: Bridge,
    peer_read: std.posix.fd_t,
    peer_write: std.posix.fd_t,
    fn init() !@This() {
        const input = try Native.pipe();
        errdefer for (input) |fd| Native.close(fd);
        const output = try Native.pipe();
        errdefer for (output) |fd| Native.close(fd);
        const flags = try Native.fcntl(output[0], std.posix.F.GETFL, 0);
        _ = try Native.fcntl(output[0], std.posix.F.SETFL, flags | @as(u32, @bitCast(std.posix.O{ .NONBLOCK = true })));
        return .{ .peer_read = input[0], .peer_write = output[1], .bridge = .{
            .a = std.testing.allocator,
            .io = std.testing.io,
            .child = .{ .id = null, .thread_handle = {}, .stdin = .{ .handle = input[1], .flags = .{ .nonblocking = false } }, .stdout = .{ .handle = output[0], .flags = .{ .nonblocking = true } }, .stderr = null, .request_resource_usage_statistics = false },
        } };
    }
    fn deinit(self: *@This()) void {
        self.bridge.deinit();
        Native.close(self.peer_read);
        Native.close(self.peer_write);
    }
    fn reply(self: *@This(), model: *Model, ctx: *fw.EventContext, snapshot: ?wire.TuiSnapshot) !void {
        const response: wire.TuiResponse = if (snapshot) |s| .{ .case0 = .{ .version = 1, .id = self.bridge.pending.?.id, .ok = true, .snapshot = s } } else .{ .case1 = .{ .version = 1, .id = self.bridge.pending.?.id, .ok = false, .@"error" = "older unavailable", .notSent = true } };
        try self.respond(model, ctx, response);
    }
    fn respond(self: *@This(), model: *Model, ctx: *fw.EventContext, response: wire.TuiResponse) !void {
        const bytes = try std.json.Stringify.valueAlloc(std.testing.allocator, response, .{});
        defer std.testing.allocator.free(bytes);
        try @import("frame.zig").write(std.testing.io, self.peer_write, bytes, bytes.len, .{});
        stopping.store(false, .monotonic);
        try Model.event(model, ctx, .tick);
    }
};

fn testCommand(model: *Model, ctx: *fw.EventContext, cmd: []const u8) !void {
    try model.command.appendSlice(model.a, cmd);
    try model.ex(ctx);
}

test "every read-only dialog scrolls with the same keys and opens at its top" {
    const a = std.testing.allocator;
    var bridge: Bridge = .{ .a = a, .io = std.testing.io, .child = undefined };
    defer bridge.output.deinit(a);
    var model = try testChatModel(a, &bridge);
    defer model.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const draw_ctx = selectionTestDraw(arena.allocator(), 80, 12);
    var ctx: fw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
    defer ctx.cmds.deinit(a);
    const snap = &model.snapshot.?.value.case0.snapshot;
    snap.brief = .{ .problem = "first brief line\n2\n3\n4\n5\n6\n7\n8\nlast brief line" };
    const binding: wire.RexPublicBinding = .{ .machineId = "m", .cwd = "/", .server = "s", .hostId = "h", .instanceId = "i", .sessionId = "session", .windowId = "w", .blockId = "b", .hubId = "hub", .chatId = "1", .taskId = "1", .readiness = "ready" };
    snap.rex = .{ .status = .{ .version = 1, .hubId = "hub", .chatId = "1", .taskId = null, .status = .allocated, .binding = binding, .previousBinding = null, .bestEffort = true } };
    const wheel: vaxis.Mouse = .{ .col = 1, .row = 3, .button = .wheel_down, .type = .press, .mods = .{} };
    // Each dialog opens at its top even though the one before was left at its bottom.
    for ([_]struct { command: []const u8, first: []const u8, last: []const u8 }{
        .{ .command = "help", .first = "DECK · local client", .last = "No macros, dot-repeat" },
        .{ .command = "brief", .first = "Problem:", .last = "last brief line" },
        .{ .command = "rex", .first = "Allocation: allocated", .last = "Presence: not sampled" },
    }) |case| {
        try model.press(&ctx, .{ .codepoint = vaxis.Key.escape });
        try testCommand(&model, &ctx, case.command);
        var text = try testSurfaceText(draw_ctx.arena, try Model.draw(&model, draw_ctx));
        try std.testing.expect(std.mem.indexOf(u8, text, case.first) != null and std.mem.indexOf(u8, text, case.last) == null);
        try model.press(&ctx, .{ .codepoint = 'G' });
        text = try testSurfaceText(draw_ctx.arena, try Model.draw(&model, draw_ctx));
        try std.testing.expect(std.mem.indexOf(u8, text, case.first) == null and std.mem.indexOf(u8, text, case.last) != null);
        try model.press(&ctx, .{ .codepoint = 'g' });
        text = try testSurfaceText(draw_ctx.arena, try Model.draw(&model, draw_ctx));
        try std.testing.expect(std.mem.indexOf(u8, text, case.first) != null);
        try Model.event(&model, &ctx, .{ .mouse = wheel });
        text = try testSurfaceText(draw_ctx.arena, try Model.draw(&model, draw_ctx));
        try std.testing.expect(std.mem.indexOf(u8, text, case.first) == null);
        try model.press(&ctx, .{ .codepoint = 'G' });
    }
}

test "terminals taller than 120 rows draw the footer on the last row and hit-test every chat row" {
    const a = std.testing.allocator;
    var bridge: Bridge = .{ .a = a, .io = std.testing.io, .child = undefined };
    defer bridge.output.deinit(a);
    var model = try testChatModel(a, &bridge);
    defer model.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const entries = try arena.allocator().alloc(wire.TuiEntry, 150);
    for (entries, 0..) |*entry, index| {
        const parts = try arena.allocator().alloc(wire.TuiPart, 1);
        parts[0] = .{ .kind = .text, .text = try std.fmt.allocPrint(arena.allocator(), "message {d}", .{index}) };
        entry.* = .{ .id = @intCast(index + 1), .role = .assistant, .parts = parts };
    }
    model.snapshot.?.value.case0.snapshot.entries = entries;
    var ctx: fw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
    defer ctx.cmds.deinit(a);
    const draw_ctx = selectionTestDraw(arena.allocator(), 100, 200);
    const surface = try Model.draw(&model, draw_ctx);
    try std.testing.expectEqual(100 * 200, surface.buffer.len);
    try std.testing.expect(std.mem.indexOf(u8, try testSurfaceRowText(draw_ctx.arena, surface, 199, 0), "mock") != null);
    var y: usize = 150;
    while (model.message_hits[y] == null) : (y += 1) {}
    const id = model.message_hits[y].?;
    var click = selectionTestMouse(10, @intCast(y));
    try Model.event(&model, &ctx, .{ .mouse = click });
    click.type = .release;
    try Model.event(&model, &ctx, .{ .mouse = click });
    try std.testing.expectEqual(@as(?i64, id), model.selected_message);
    // The cell budget, not a row cap, bounds a wide and tall frame.
    try std.testing.expectEqual(512 * 127, (try Model.draw(&model, selectionTestDraw(draw_ctx.arena, 600, 200))).buffer.len);
}

test "a late picker reply never covers the view the user moved to" {
    const a = std.testing.allocator;
    var pipe = try SelectionTestPipe.init();
    defer pipe.deinit();
    var model = try testChatModel(a, &pipe.bridge);
    defer model.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const draw_ctx = selectionTestDraw(arena.allocator(), 100, 24);
    var ctx: fw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
    defer ctx.cmds.deinit(a);
    const page: wire.TuiTasks = .{ .items = &.{.{ .chatId = "1", .kind = .main, .title = "Hub", .machineId = "a", .cwd = "/" }} };
    // :tools before the :tasks reply arrives. The pager the user opened stays,
    // and keys act on the view that is drawn.
    try testCommand(&model, &ctx, "tasks");
    try testCommand(&model, &ctx, "tools");
    var reply = model.state().?;
    reply.tasks = page;
    try pipe.reply(&model, &ctx, reply);
    var text = try testSurfaceText(draw_ctx.arena, try Model.draw(&model, draw_ctx));
    try std.testing.expect(std.mem.indexOf(u8, text, "TOOLS · chat") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "TASKS") == null);
    try model.press(&ctx, .{ .codepoint = vaxis.Key.escape });
    text = try testSurfaceText(draw_ctx.arena, try Model.draw(&model, draw_ctx));
    try std.testing.expect(std.mem.indexOf(u8, text, "TOOLS · chat") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "TASKS") == null);
    // With no view change since the request, the reply opens its picker.
    try testCommand(&model, &ctx, "tasks");
    reply = model.state().?;
    reply.tasks = page;
    try pipe.reply(&model, &ctx, reply);
    text = try testSurfaceText(draw_ctx.arena, try Model.draw(&model, draw_ctx));
    try std.testing.expect(std.mem.indexOf(u8, text, "TASKS ·") != null);
}

test "selection older boundary uses bounded automatic pages, skips sparse entries and anchors cached identity" {
    const a = std.testing.allocator;
    var pipe = try SelectionTestPipe.init();
    defer pipe.deinit();
    var model = try testChatModel(a, &pipe.bridge);
    defer model.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const draw_ctx = selectionTestDraw(arena.allocator(), 100, 24);
    var ctx: fw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
    defer ctx.cmds.deinit(a);
    try model.editor.set("Unsaved exact 界\n  draft ");
    model.snapshot.?.value.case0.snapshot.entries = &.{.{ .id = 100, .role = .assistant, .parts = &.{.{ .kind = .text, .text = "# Newest retained\n\n**Message**" }} }};
    model.snapshot.?.value.case0.snapshot.hasOlder = true;
    _ = try Model.draw(&model, draw_ctx);
    model.selectMessage(100, true);
    _ = try Model.draw(&model, draw_ctx);
    try model.flushOlder(); // Merely selecting oldest starts the prefetch.
    try std.testing.expectEqual(Action.older, pipe.bridge.pending.?.action);
    try std.testing.expectEqual(1, pipe.bridge.sequence);
    try model.press(&ctx, .{ .codepoint = 'p', .mods = .{ .ctrl = true } });
    try std.testing.expect(model.selection_older);
    for (0..4) |i| {
        // Repeated keys do not enqueue more reads or reset the invisible-page budget.
        for (0..3) |_| {
            try model.press(&ctx, .{ .codepoint = 'p', .mods = .{ .ctrl = true } });
            try model.flushOlder();
        }
        try std.testing.expectEqual(i + 1, pipe.bridge.sequence);
        const before = try Model.draw(&model, draw_ctx);
        const old_scroll = model.scroll;
        var next = model.state().?;
        const entries: []const wire.TuiEntry = &.{.{ .id = @intCast(99 - i), .role = .tool, .parts = &.{.{ .kind = .tool, .toolName = "bash", .text = "sparse tool page" }} }};
        next.entries = entries;
        next.historical = true;
        try pipe.reply(&model, &ctx, next);
        const after = try Model.draw(&model, draw_ctx);
        try std.testing.expectEqual(old_scroll, model.scroll);
        try std.testing.expectEqual(@as(?i64, 100), model.selected_message);
        for (0..model.chat_height) |row| try std.testing.expectEqualStrings(try testSurfaceRowText(draw_ctx.arena, before, row, 0), try testSurfaceRowText(draw_ctx.arena, after, row, 0));
        try model.flushOlder();
    }
    try std.testing.expectEqual(4, pipe.bridge.sequence);
    try std.testing.expect(pipe.bridge.pending == null and !model.selection_older);
    try model.press(&ctx, .{ .codepoint = 'p', .mods = .{ .ctrl = true } });
    _ = try Model.draw(&model, draw_ctx);
    try model.flushOlder(); // Fresh boundary gesture gets a new bounded budget.
    var next = model.state().?;
    next.entries = &.{.{ .id = 80, .role = .assistant, .parts = &.{.{ .kind = .text, .text = "Older retained message\n\n```zig\nconst x = 1;\n```" }} }};
    next.hasOlder = false;
    try pipe.reply(&model, &ctx, next);
    try std.testing.expectEqual(@as(?i64, 80), model.selected_message);
    try std.testing.expect(!model.selection_older);
    _ = try Model.draw(&model, selectionTestDraw(arena.allocator(), 40, 24));
    var visible = false;
    for (model.message_hits[0..model.message_hit_height]) |id| if (id == 80) {
        visible = true;
    };
    try std.testing.expect(visible);
    try model.press(&ctx, .{ .codepoint = 'n', .mods = .{ .ctrl = true } });
    try std.testing.expectEqual(@as(?i64, 100), model.selected_message);
    _ = try Model.draw(&model, draw_ctx);
    // A historical poll preserves selection even when the entry is in a cached page.
    try model.issue(.poll);
    try std.testing.expect(pipe.bridge.pending.?.hold.?);
    next = model.state().?;
    try pipe.reply(&model, &ctx, next);
    try std.testing.expectEqual(@as(?i64, 100), model.selected_message);
    try std.testing.expectEqualStrings("Unsaved exact 界\n  draft ", model.editor.text.items);
    try std.testing.expectEqual(5, model.scrollback.pages.items.len);
}

test "selection errors no-progress latest navigation and eviction never retarget an entry ID" {
    const a = std.testing.allocator;
    var pipe = try SelectionTestPipe.init();
    defer pipe.deinit();
    var model = try testChatModel(a, &pipe.bridge);
    defer model.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const draw_ctx = selectionTestDraw(arena.allocator(), 100, 24);
    var ctx: fw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
    defer ctx.cmds.deinit(a);
    model.snapshot.?.value.case0.snapshot.entries = &.{.{ .id = 100, .role = .assistant, .parts = &.{.{ .kind = .text, .text = "Selected anchor" }} }};
    model.snapshot.?.value.case0.snapshot.hasOlder = true;
    _ = try Model.draw(&model, draw_ctx);
    model.selectMessage(100, false);
    _ = try Model.draw(&model, draw_ctx);
    try model.flushOlder();
    model.traverseMessage(true);
    try pipe.reply(&model, &ctx, null);
    try std.testing.expectEqual(@as(?i64, 100), model.selected_message);
    try std.testing.expect(model.older_failed and !model.selection_older and !model.auto_older and !model.older_wanted);
    for (0..2) |attempt| {
        model.traverseMessage(true);
        _ = try Model.draw(&model, draw_ctx);
        try model.flushOlder();
        var next = model.state().?;
        if (attempt == 0) next.entries = &.{}; // Empty, then overlapping: neither may drop/duplicate anchor.
        try pipe.reply(&model, &ctx, next);
        try std.testing.expectEqual(@as(?i64, 100), model.selected_message);
        try std.testing.expectEqual(0, model.scrollback.pages.items.len);
        try std.testing.expect(!model.selection_older and !model.auto_older and !model.older_wanted);
        try std.testing.expectEqual(100, model.state().?.entries[0].id);
    }
    // :latest can retain the same identity, but cannot transfer it to another message.
    try model.issue(.latest);
    var latest = model.state().?;
    latest.historical = false;
    latest.hasOlder = false;
    try pipe.reply(&model, &ctx, latest);
    try std.testing.expectEqual(@as(?i64, 100), model.selected_message);
    try model.issue(.latest);
    latest = model.state().?;
    latest.entries = &.{.{ .id = 101, .role = .assistant, .parts = &.{.{ .kind = .text, .text = "Different retained message" }} }};
    try pipe.reply(&model, &ctx, latest);
    try std.testing.expect(model.selected_message == null);
    // Actual navigation clears even if the new chat happens to have the same ID.
    model.selectMessage(101, false);
    try std.testing.expect(try pipe.bridge.selectChat("2"));
    latest = model.state().?;
    latest.chatId = "2";
    try pipe.reply(&model, &ctx, latest);
    try std.testing.expect(model.selected_message == null);
    // Cache eviction clears instead of snapping selection to the same row number.
    _ = try model.scrollback.retain(a, &.{.{ .id = 999, .role = .assistant, .parts = &.{.{ .kind = .text, .text = "Newer cached anchor" }} }}, 2);
    model.selectMessage(999, false);
    for (0..Scrollback.max_pages) |i| {
        _ = try model.scrollback.retain(a, &.{.{ .id = @intCast(998 - i), .role = .assistant, .parts = &.{.{ .kind = .text, .text = "Older page" }} }}, 2);
    }
    model.reconcileSelection();
    try std.testing.expect(model.selected_message == null and model.scrollback.newer_omitted);
}

fn forwardTestEntry(id: i64) wire.TuiEntry {
    return .{ .id = id, .role = .assistant, .parts = &.{.{ .kind = .text, .text = "Forward message" }} };
}

test "newer boundary fresh reads serialize behind polls and replace rather than stitch forward pages" {
    const a = std.testing.allocator;
    for (0..3) |origin| {
        var pipe = try SelectionTestPipe.init();
        defer pipe.deinit();
        var model = try testChatModel(a, &pipe.bridge);
        defer model.deinit();
        var ctx: fw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
        defer ctx.cmds.deinit(a);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const draw_ctx = selectionTestDraw(arena.allocator(), 100, 24);
        try model.editor.set("exact unsent 🧪  ");
        model.snapshot.?.value.case0.snapshot.entries = &.{forwardTestEntry(100)};
        model.snapshot.?.value.case0.snapshot.hasOlder = false;
        model.snapshot.?.value.case0.snapshot.historical = origin == 1;
        model.scrollback.newer_omitted = origin == 2;
        _ = try Model.draw(&model, draw_ctx);
        try model.issue(.poll); // May have started unheld before selection.
        model.selectMessage(100, false);
        model.traverseMessage(false);
        try model.flushNewer();
        try std.testing.expect(pipe.bridge.pending.?.action == .poll and model.selected_message == 100);
        var old = model.state().?;
        old.entries = &.{forwardTestEntry(200)}; // In-flight latest must not evict the selected anchor.
        try pipe.reply(&model, &ctx, old);
        try std.testing.expectEqual(@as(?i64, 100), model.selected_message);
        try std.testing.expectEqual(100, model.state().?.entries[0].id);
        try std.testing.expectEqual(Action.newer, pipe.bridge.pending.?.action);
        try std.testing.expectEqualStrings("100", pipe.bridge.pending.?.after.?);
        var next = model.state().?;
        next.newerAfter = "100";
        next.newerFound = true;
        next.entries = &.{ forwardTestEntry(101), forwardTestEntry(102) };
        next.hasOlder = true;
        try pipe.reply(&model, &ctx, next);
        try std.testing.expectEqual(@as(?i64, 101), model.selected_message);
        try std.testing.expect(model.forward_view and !model.scrollback.newer_omitted and model.scrollback.pages.items.len == 0);
        _ = try Model.draw(&model, draw_ctx);
        try model.issue(.poll);
        old = model.state().?;
        old.entries = &.{forwardTestEntry(100)};
        try pipe.reply(&model, &ctx, old); // Helper never committed the forward read.
        try std.testing.expectEqual(101, model.state().?.entries[0].id);
        try std.testing.expectEqual(@as(?i64, 101), model.selected_message);
        try std.testing.expectEqualStrings("exact unsent 🧪  ", model.editor.text.items);
        // Backward traversal explicitly reloads the correct previous page.
        model.traverseMessage(true);
        _ = try Model.draw(&model, draw_ctx);
        try model.flushOlder();
        try std.testing.expectEqual(Action.older, pipe.bridge.pending.?.action);
        try std.testing.expectEqualStrings("101", pipe.bridge.pending.?.before.?);
        old = model.state().?;
        old.entries = &.{forwardTestEntry(100)};
        old.hasOlder = false;
        old.historical = true;
        try pipe.reply(&model, &ctx, old);
        try std.testing.expectEqual(@as(?i64, 100), model.selected_message);
        try std.testing.expect(!model.forward_view);
        model.traverseMessage(false);
        try std.testing.expectEqual(@as(?i64, 101), model.selected_message);
    }
}

test "newer sparse continuation is four pages per gesture, retries only explicitly, and exits only at fresh end" {
    const a = std.testing.allocator;
    var pipe = try SelectionTestPipe.init();
    defer pipe.deinit();
    var model = try testChatModel(a, &pipe.bridge);
    defer model.deinit();
    var ctx: fw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
    defer ctx.cmds.deinit(a);
    model.snapshot.?.value.case0.snapshot.entries = &.{forwardTestEntry(100)};
    model.snapshot.?.value.case0.snapshot.hasOlder = false;
    try model.editor.set("sparse draft");
    model.selectMessage(100, false);
    model.traverseMessage(false);
    try model.flushNewer();
    for (0..4) |i| {
        model.traverseMessage(false); // Repeats cannot reset the gesture budget.
        var next = model.state().?;
        var after: [20]u8 = undefined;
        var cursor: [20]u8 = undefined;
        next.newerAfter = try std.fmt.bufPrint(&after, "{d}", .{100 + i});
        next.newerNext = try std.fmt.bufPrint(&cursor, "{d}", .{101 + i});
        next.newerFound = false;
        try pipe.reply(&model, &ctx, next);
        try std.testing.expectEqual(@as(?i64, 100), model.selected_message);
        try std.testing.expectEqual(100, model.state().?.entries[0].id);
    }
    try std.testing.expect(pipe.bridge.pending == null and pipe.bridge.sequence == 4);
    model.traverseMessage(false);
    try model.flushNewer();
    try std.testing.expectEqualStrings("104", pipe.bridge.pending.?.after.?);
    try pipe.reply(&model, &ctx, null);
    try model.flushNewer();
    try std.testing.expect(pipe.bridge.pending == null and model.selected_message == 100);
    model.traverseMessage(false);
    try model.flushNewer();
    try std.testing.expectEqualStrings("104", pipe.bridge.pending.?.after.?);
    var end = model.state().?;
    end.newerAfter = "104";
    end.newerFound = false;
    try pipe.reply(&model, &ctx, end);
    try std.testing.expect(model.selected_message == null);
    try std.testing.expectEqualStrings("sparse draft", model.editor.text.items);
}

test "Esc click and reversal cancel newer before or after dispatch without changing the viewport" {
    const a = std.testing.allocator;
    for (0..3) |cancel| {
        var pipe = try SelectionTestPipe.init();
        defer pipe.deinit();
        var model = try testChatModel(a, &pipe.bridge);
        defer model.deinit();
        var ctx: fw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
        defer ctx.cmds.deinit(a);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const draw_ctx = selectionTestDraw(arena.allocator(), 100, 24);
        model.snapshot.?.value.case0.snapshot.entries = &.{ forwardTestEntry(99), forwardTestEntry(100) };
        model.snapshot.?.value.case0.snapshot.hasOlder = false;
        try model.editor.set("cancelled draft");
        _ = try Model.draw(&model, draw_ctx);
        model.selectMessage(100, false);
        model.traverseMessage(false);
        try model.flushNewer();
        const before = try Model.draw(&model, draw_ctx);
        const scroll = model.scroll;
        switch (cancel) {
            0 => try model.press(&ctx, .{ .codepoint = vaxis.Key.escape }),
            1 => model.selectMessage(100, false), // Click same identity still cancels old intent.
            else => model.traverseMessage(true),
        }
        var next = model.state().?;
        next.newerAfter = "100";
        next.newerFound = true;
        next.entries = &.{forwardTestEntry(101)};
        try pipe.reply(&model, &ctx, next);
        try std.testing.expectEqual(@as(?i64, if (cancel == 0) null else if (cancel == 1) 100 else 99), model.selected_message);
        try std.testing.expectEqual(99, model.state().?.entries[0].id);
        if (cancel == 0) {
            const after = try Model.draw(&model, draw_ctx);
            try std.testing.expectEqual(scroll, model.scroll);
            // Esc removes column zero's border, not any message text.
            for (0..model.chat_height) |row| try std.testing.expectEqualStrings(try testSurfaceRowText(draw_ctx.arena, before, row, 1), try testSurfaceRowText(draw_ctx.arena, after, row, 1));
        }
        try model.issue(.poll);
        try pipe.reply(&model, &ctx, model.state().?);
        try std.testing.expectEqual(99, model.state().?.entries[0].id);
        try std.testing.expectEqualStrings("cancelled draft", model.editor.text.items);
        model.selectMessage(100, false);
        try model.issue(.poll);
        model.traverseMessage(false);
        model.clearSelection(true);
        try pipe.reply(&model, &ctx, model.state().?);
        try std.testing.expect(pipe.bridge.pending == null and !model.newerActive());
    }
}

test "newer intent waits behind already dispatched oldest prefetch" {
    const a = std.testing.allocator;
    var pipe = try SelectionTestPipe.init();
    defer pipe.deinit();
    var model = try testChatModel(a, &pipe.bridge);
    defer model.deinit();
    var ctx: fw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
    defer ctx.cmds.deinit(a);
    model.snapshot.?.value.case0.snapshot.entries = &.{forwardTestEntry(100)};
    model.snapshot.?.value.case0.snapshot.hasOlder = true;
    model.selectMessage(100, false);
    try model.flushOlder();
    model.traverseMessage(false);
    try model.flushNewer();
    try std.testing.expectEqual(Action.older, pipe.bridge.pending.?.action);
    var older = model.state().?;
    older.entries = &.{forwardTestEntry(90)};
    older.historical = true;
    try pipe.reply(&model, &ctx, older);
    try std.testing.expectEqual(@as(?i64, 100), model.selected_message);
    try std.testing.expectEqual(Action.newer, pipe.bridge.pending.?.action);
    var next = model.state().?;
    next.entries = &.{forwardTestEntry(101)};
    next.newerAfter = "100";
    next.newerFound = true;
    try pipe.reply(&model, &ctx, next);
    try std.testing.expectEqual(@as(?i64, 101), model.selected_message);
    try std.testing.expectEqual(0, model.scrollback.pages.items.len);
}

test "new-child command never edits prompt state and rejects every non-writable scope or unresolved request" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "ready", "form", "draft", "uncertain", "settings", "hub-task", "inspection", "selected", "pending", "queued" }) |guard| {
        var pipe = try SelectionTestPipe.init();
        defer pipe.deinit();
        var model = try testChatModel(a, &pipe.bridge);
        defer model.deinit();
        var ctx: fw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
        defer ctx.cmds.deinit(a);
        try model.issue(.poll);
        try pipe.reply(&model, &ctx, model.state().?); // Pin bridge identity.
        try model.editor.set("before");
        const prompt = "  UNSENT 界\nexact bytes  ";
        try model.editor.replace(prompt);
        model.editor.cursor = 4;
        model.editor.mode = .visual;
        model.editor.anchor = 2;
        model.scroll = 7;
        const prior = model.editor;
        if (std.mem.eql(u8, guard, "form")) model.task_form = true;
        if (std.mem.eql(u8, guard, "draft")) model.snapshot.?.value.case0.snapshot.draft = .{ .kind = .task, .requestId = "saved", .text = "preview", .clipped = false, .saved = true };
        if (std.mem.eql(u8, guard, "uncertain")) model.uncertain = true;
        if (std.mem.eql(u8, guard, "settings")) model.settings_uncertain = true;
        if (std.mem.eql(u8, guard, "hub-task")) model.snapshot.?.value.case0.snapshot.chatId = "2";
        if (std.mem.eql(u8, guard, "inspection")) model.snapshot.?.value.case0.snapshot.inspectParentChatId = "2";
        if (std.mem.eql(u8, guard, "selected")) model.selected_message = 10;
        if (std.mem.eql(u8, guard, "pending")) pipe.bridge.pending = .{ .version = 1, .id = "read", .action = .poll };
        if (std.mem.eql(u8, guard, "queued")) model.queued_send = true;
        const sequence = pipe.bridge.sequence;
        try model.command.appendSlice(a, "new-child 2 numeric first word is the problem  ");
        try model.ex(&ctx);
        try std.testing.expectEqualStrings(prompt, model.editor.text.items);
        try std.testing.expectEqualDeep(prior, model.editor);
        try std.testing.expectEqual(7, model.scroll);
        if (std.mem.eql(u8, guard, "ready")) {
            try std.testing.expectEqual(Action.newChild, pipe.bridge.pending.?.action);
            try std.testing.expectEqualStrings("2 numeric first word is the problem  ", pipe.bridge.pending.?.text.?);
            try std.testing.expect(model.locked() and model.command_creation and !model.task_form);
            try pipe.reply(&model, &ctx, model.state().?);
            try std.testing.expect(!model.command_creation and !model.uncertain);
            try std.testing.expectEqualDeep(prior, model.editor);
            try std.testing.expectEqual(7, model.scroll);
            try model.openChild("3"); // Recovery opens, never navigates or owns prompt.
            try std.testing.expectEqual(Action.childOpen, pipe.bridge.pending.?.action);
            try pipe.reply(&model, &ctx, model.state().?);
            try std.testing.expectEqualDeep(prior, model.editor);
            try std.testing.expectEqual(7, model.scroll);
        } else try std.testing.expectEqual(sequence, pipe.bridge.sequence);
    }
}

test "command creation lost ACK retry discard and reconnect preserve prompt but legacy forms still clear" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "retry", "discard", "reconnect-retry", "reconnect-discard", "legacy-retry", "legacy-discard", "not-sent", "not-sent-draft" }) |outcome| {
        var pipe = try SelectionTestPipe.init();
        defer pipe.deinit();
        var model = try testChatModel(a, &pipe.bridge);
        defer model.deinit();
        var ctx: fw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
        defer ctx.cmds.deinit(a);
        const recovered = std.mem.startsWith(u8, outcome, "reconnect");
        const legacy = std.mem.startsWith(u8, outcome, "legacy");
        if (recovered) {
            var next = model.state().?;
            next.draft = .{ .kind = .task, .requestId = "saved", .text = "TASK PREVIEW IS NOT A PROMPT", .clipped = false, .saved = true };
            model.snapshot.?.deinit();
            model.snapshot = null;
            try model.issue(.poll);
            // Construct an independent snapshot after freeing the original.
            next.hubId = "hub";
            next.chatId = "1";
            next.hubChatId = "1";
            next.title = "Hub";
            next.model = "mock";
            next.tools = "offline";
            next.preview = "";
            next.notice = "";
            next.entries = &.{};
            try pipe.reply(&model, &ctx, next);
            try std.testing.expectEqualStrings("", model.editor.text.items);
        } else {
            try model.issue(.poll);
            try pipe.reply(&model, &ctx, model.state().?);
        }
        const prompt = "  exact unsent\n界  ";
        try model.editor.replace(prompt);
        model.editor.cursor = 3;
        model.editor.mode = .visual_line;
        model.editor.anchor = 1;
        model.scroll = 5;
        model.history_browsing = true;
        const prior = model.editor;
        if (legacy) {
            model.task_form = true;
            model.snapshot.?.value.case0.snapshot.draft = .{ .kind = .task, .requestId = "saved", .text = "legacy form", .clipped = false, .saved = true };
        } else if (!recovered) {
            try model.newChild("child problem");
            if (std.mem.eql(u8, outcome, "not-sent-draft")) {
                model.uncertain = true;
                model.snapshot.?.value.case0.snapshot.draft = .{ .kind = .task, .requestId = "saved", .text = "existing", .clipped = false, .saved = true };
            }
            const not_sent = std.mem.startsWith(u8, outcome, "not-sent");
            try pipe.respond(&model, &ctx, .{ .case1 = .{ .version = 1, .id = pipe.bridge.pending.?.id, .ok = false, .@"error" = "creation unconfirmed", .notSent = if (not_sent) true else null } });
            try std.testing.expectEqualDeep(prior, model.editor);
            try std.testing.expectEqual(5, model.scroll);
            if (not_sent) {
                try std.testing.expectEqual(std.mem.eql(u8, outcome, "not-sent-draft"), model.uncertain);
                try std.testing.expectEqual(std.mem.eql(u8, outcome, "not-sent-draft"), model.command_creation);
                continue;
            }
            try std.testing.expect(model.uncertain and model.command_creation);
        }
        try model.issue(if (std.mem.endsWith(u8, outcome, "discard")) .discard else .retry);
        var next = model.state().?;
        next.draft = null;
        try pipe.reply(&model, &ctx, next);
        try std.testing.expect(!model.uncertain and !model.command_creation and !model.task_form);
        if (legacy) {
            try std.testing.expectEqualStrings("", model.editor.text.items);
            try std.testing.expectEqual(0, model.scroll);
        } else {
            try std.testing.expectEqualStrings(prompt, model.editor.text.items);
            try std.testing.expectEqualDeep(prior, model.editor);
            try std.testing.expectEqual(5, model.scroll);
            try std.testing.expect(model.history_browsing);
        }
    }
}

test "new-child command bounded UTF-8 problem refuses truncated Enter and missing argument" {
    const a = std.testing.allocator;
    var pipe = try SelectionTestPipe.init();
    defer pipe.deinit();
    var model = try testChatModel(a, &pipe.bridge);
    defer model.deinit();
    var ctx: fw.EventContext = .{ .io = std.testing.io, .alloc = a, .cmds = .empty };
    defer ctx.cmds.deinit(a);
    try model.issue(.poll);
    try pipe.reply(&model, &ctx, model.state().?);
    try model.editor.replace("unsent prompt");
    const prior = model.editor;
    for ([_][]const u8{ "new-child", "new-child   " }) |cmd| {
        try model.command.appendSlice(a, cmd);
        try model.ex(&ctx);
        try std.testing.expect(pipe.bridge.pending == null and !model.task_form);
        try std.testing.expect(std.mem.startsWith(u8, model.notice[0..model.notice_len], "Usage:"));
    }
    model.command_mode = true;
    try model.press(&ctx, .{ .codepoint = 0, .text = "new-child " });
    for (0..1024) |_| try model.press(&ctx, .{ .codepoint = 0xe9, .text = "é" });
    try std.testing.expectEqual(2058, model.command.items.len);
    try model.press(&ctx, .{ .codepoint = 'x', .text = "x" });
    try std.testing.expect(model.command_overflow);
    try model.press(&ctx, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(pipe.bridge.pending == null and model.command_mode);
    try model.press(&ctx, .{ .codepoint = vaxis.Key.backspace });
    try model.press(&ctx, .{ .codepoint = 0xe9, .text = "é" });
    try std.testing.expect(!model.command_overflow);
    try model.press(&ctx, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqual(2048, pipe.bridge.pending.?.text.?.len);
    try pipe.reply(&model, &ctx, model.state().?);
    try std.testing.expectEqualDeep(prior, model.editor);
    model.command_mode = true;
    try model.press(&ctx, .{ .codepoint = 0, .text = "new-child " });
    for ([_][]const u8{ "bad\nline", "bad\rline", "bad\x00line", "\xff" }) |text| try model.press(&ctx, .{ .codepoint = 0, .text = text });
    try std.testing.expectEqualStrings("new-child ", model.command.items);
    try Model.event(&model, &ctx, .paste_start);
    try model.press(&ctx, .{ .codepoint = 0, .text = "paste does not execute" });
    try Model.event(&model, &ctx, .paste_end);
    try std.testing.expectEqualStrings("new-child ", model.command.items);
    try model.press(&ctx, .{ .codepoint = vaxis.Key.escape });
    model.command_mode = true;
    const large: [257]u8 = @splat('x');
    try model.press(&ctx, .{ .codepoint = 0, .text = &large });
    try std.testing.expect(model.command_overflow and model.command.items.len == 0);
    try model.press(&ctx, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(pipe.bridge.pending == null);
    try model.press(&ctx, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(!model.command_overflow and !model.command_mode);
    try std.testing.expectEqualDeep(prior, model.editor);
}
