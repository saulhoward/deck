//! Full-screen dialogs: the :help text, the pager that scrolls every
//! read-only dialog, and the filtered pickers for tasks, hosts and models.
const std = @import("std");
const vaxis = @import("vaxis");
const fw = vaxis.vxfw;
const wire = @import("generated/contracts.zig");
const Theme = @import("tui_theme.zig");
const Text = @import("tui_text.zig");
const Commands = @import("tui_commands.zig");
const Row = Text.Row;
const line = Text.line;
const lineLimit = Text.lineLimit;
const base = Theme.base;
const dim = Theme.dim;
const accent = Theme.green;

// Key lines, then one generated line per command, then standing notes.
pub const help =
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

// Scroll state for the open read-only dialog. Draw sets the height and
// clamps; keys and the wheel move within it.
pub const Pager = struct {
    scroll: usize = 0,
    max: usize = 0,
    height: usize = 10,

    // Vim scrolling. Returns false for keys the pager does not own.
    pub fn key(self: *Pager, k: vaxis.Key) bool {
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
    pub fn by(self: *Pager, up: bool, amount: usize) void {
        self.scroll = if (up) self.scroll -| amount else @min(self.max, self.scroll + amount);
    }
    // Draw the window of `list` that fits `height` rows from row `y`.
    pub fn draw(self: *Pager, ctx: fw.DrawContext, surface: fw.Surface, list: []const Row, x: u16, y: u16, height: u16, right: u16) void {
        self.height = height;
        self.max = list.len -| height;
        self.scroll = @min(self.scroll, self.max);
        for (list[self.scroll..@min(list.len, self.scroll + height)], 0..) |row, index| lineLimit(ctx, surface, x, @intCast(y + index), row.text, row.style, null, 0, right);
    }
};

// One row of a picker: a selectable first line and dim detail lines.
pub const PickerItem = struct { text: []const u8, details: []const []const u8 = &.{} };
pub const Picker = struct {
    heading: []const u8,
    // Null when the reply carried no list: only the frame is drawn.
    items: ?[]const PickerItem,
    lines: u16 = 1, // Rows per item; every item in one picker has the same shape.
    empty: []const u8 = "No matches. Ctrl-U clears search.",
    hint: ?[]const u8 = null,
    keys: []const u8,
};

// Heading, search line, the window of matches that holds the selection,
// then the hint, the notice and the key line.
pub fn drawPicker(ctx: fw.DrawContext, surface: fw.Surface, picker: Picker, query: []const u8, selected: usize, notice: []const u8) !void {
    const h = surface.size.height;
    line(ctx, surface, 1, 1, picker.heading, accent, null, 0);
    line(ctx, surface, 1, 2, try std.fmt.allocPrint(ctx.arena, "Search: {s}", .{query}), base, null, 0);
    if (picker.items) |items| {
        if (items.len == 0) line(ctx, surface, 1, 3, picker.empty, dim, null, 0);
        const count = (h - 6) / picker.lines;
        const start = (selected + 1) -| count;
        for (items[start..@min(items.len, start + count)], start..) |item, index| {
            const y: u16 = @intCast(3 + picker.lines * (index - start));
            var style = base;
            style.reverse = index == selected;
            line(ctx, surface, 1, y, try std.fmt.allocPrint(ctx.arena, "{s} {s}", .{ if (index == selected) ">" else " ", item.text }), style, null, 0);
            for (item.details, 1..) |detail, offset| line(ctx, surface, 1, @intCast(y + offset), detail, dim, null, 0);
        }
    }
    if (picker.hint) |hint| line(ctx, surface, 1, h - 3, hint, dim, null, 0);
    line(ctx, surface, 1, h - 2, notice, dim, null, 0);
    line(ctx, surface, 1, h - 1, picker.keys, accent, null, 0);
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
pub fn taskOrder(page: wire.TuiTasks) [25]usize {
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
