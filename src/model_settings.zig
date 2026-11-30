const std = @import("std");
const wire = @import("generated/contracts.zig");
fn is(command: []const u8, value: []const u8) bool {
    return std.mem.eql(u8, command, value);
}
fn eq(a: std.json.Value, b: std.json.Value, field: []const u8) bool {
    return std.mem.eql(u8, a.object.get(field).?.string, b.object.get(field).?.string);
}
fn same(a: std.json.Value, b: std.json.Value) bool {
    return eq(a, b, "provider") and eq(a, b, "modelId");
}
fn rank(value: std.json.Value) usize {
    for ([_][]const u8{ "off", "minimal", "low", "medium", "high", "xhigh", "max" }, 0..) |level, i| if (is(value.string, level)) return i;
    unreachable;
}
pub fn validSnapshot(value: std.json.Value) bool {
    if (!wire.validModelSettingsSnapshot(value) or !wire.validPiId(value.object.get("chatId").?)) return false;
    const models = value.object.get("models").?.array.items;
    for (models, 0..) |model, i| {
        for (models[0..i]) |other| if (same(model, other)) return false;
        const levels = model.object.get("thinkingLevels").?.array.items;
        var found = false;
        for (levels, 0..) |level, j| {
            if (j > 0 and rank(level) <= rank(levels[j - 1])) return false;
            if (is(level.string, model.object.get("defaultThinkingLevel").?.string)) found = true;
        }
        if (!found) return false;
    }
    return true;
}
