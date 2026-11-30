//! The right sidebar: managed children, captured subagents and the tool
//! inventory, each bounded to its share of the pane. The full :tools view
//! draws the same inventory uncompacted.
const std = @import("std");
const vaxis = @import("vaxis");
const fw = vaxis.vxfw;
const wire = @import("generated/contracts.zig");
const Theme = @import("tui_theme.zig");
const Text = @import("tui_text.zig");
const Row = Text.Row;
const rows = Text.rows;
const displayWidth = Text.displayWidth;
const animatedText = Text.animatedText;
const base = Theme.base;
const dim = Theme.dim;
const accent = Theme.green;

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
pub fn inventoryRows(ctx: fw.DrawContext, list: *std.ArrayList(Row), snapshot: ?wire.TuiSnapshot, width: u16, compact: bool, fresh: bool) !void {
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
pub fn sidebarRows(ctx: fw.DrawContext, list: *std.ArrayList(Row), snapshot: ?wire.TuiSnapshot, width: u16, height: u16, online: bool, fresh: bool) !void {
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
