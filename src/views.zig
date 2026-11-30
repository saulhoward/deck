const std = @import("std");
// Child and agent-status rules for the TUI bridge's snapshot check. Hub
// replies are bound to their request by the client, not here.
const wire = @import("generated/contracts.zig");

fn same(actual: std.json.Value, expected: ?std.json.Value) bool {
    return wire.validPiId(actual) and (if (expected) |id| wire.validPiId(id) and std.mem.eql(u8, actual.string, id.string) else true);
}
fn unitsWithin(value: std.json.Value, maximum: usize) bool {
    const view = std.unicode.Utf8View.init(value.string) catch return false;
    var it = view.iterator();
    var units: usize = 0;
    while (it.nextCodepoint()) |point| {
        units += if (point > 0xffff) @as(usize, 2) else 1;
        if (units > maximum) return false;
    }
    return true;
}
pub fn validAgentStatus(value: std.json.Value) bool {
    if (!wire.validAgentStatus(value)) return false;
    const state = value.object.get("state").?.string;
    const id = value.object.get("taskId");
    if (value.object.get("settledTaskId")) |settled| if (!std.mem.eql(u8, state, "working") or !wire.validPiId(settled)) return false;
    if (std.mem.eql(u8, state, "done") or std.mem.eql(u8, state, "error")) return if (id) |v| wire.validPiId(v) else false;
    return id == null;
}
pub fn validSubagents(value: std.json.Value, chat: ?std.json.Value) bool {
    if (!wire.validSubagentSnapshot(value) or !same(value.object.get("chatId").?, chat)) return false;
    return validChildItems(value);
}
pub fn validManagedChildren(value: std.json.Value, chat: ?std.json.Value) bool {
    return wire.validManagedChildSnapshot(value) and same(value.object.get("chatId").?, chat) and validChildItems(value);
}
fn validChildItems(value: std.json.Value) bool {
    const parent = std.fmt.parseInt(u64, value.object.get("chatId").?.string, 10) catch return false;
    var previous: u64 = std.math.maxInt(u64);
    for (value.object.get("items").?.array.items) |child| {
        const id = child.object.get("chatId").?;
        if (!wire.validPiId(id)) return false;
        const n = std.fmt.parseInt(u64, id.string, 10) catch return false;
        if (n <= parent or n >= previous or !unitsWithin(child.object.get("title").?, 160)) return false;
        if (child.object.get("agentRune")) |rune| if (std.mem.eql(u8, rune.string, "Δ")) return false;
        if (child.object.get("status")) |status| if (!validAgentStatus(status)) return false;
        previous = n;
    }
    return true;
}
