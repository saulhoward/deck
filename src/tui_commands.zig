//! The TUI's Ex commands. Completion, dispatch, the selected-message
//! allowlist and the :help lines all read this one table.
const std = @import("std");
const Commands = @This();

pub const Id = enum { mouse_toggle, older, latest, sidebar_toggle, tools, agentsmd, new, new_child, child_open, hosts, brief, cancel, tasks, task, task_at, select, hub, subagent, parent, rex_status, rex_inspect, rex_open, model, send, retry, discard, stop, quit, quit_force, help };

pub const Command = struct {
    id: Id,
    names: []const []const u8, // Help shows the first; the rest are aliases.
    // Placeholder for an argument. The handler validates it, including absence.
    arg: ?[]const u8 = null,
    selected: bool = false, // Allowed while a message is selected.
    help: []const u8,
};

// In :help order.
pub const table = [_]Command{
    .{ .id = .mouse_toggle, .names = &.{"mouse-toggle"}, .help = "opt out of wheel reporting for native selection" },
    .{ .id = .older, .names = &.{"older"}, .selected = true, .help = "previous history page" },
    .{ .id = .latest, .names = &.{"latest"}, .selected = true, .help = "return to live messages" },
    .{ .id = .sidebar_toggle, .names = &.{"sidebar-toggle"}, .help = "override responsive right sidebar visibility" },
    .{ .id = .tools, .names = &.{"tools"}, .help = "full tool inventory and loaded context; j/k to scroll" },
    .{ .id = .agentsmd, .names = &.{"agentsmd"}, .help = "load ~/.codex/AGENTS.md from this chat's machine" },
    .{ .id = .new, .names = &.{"new"}, .help = "hub only: JSON task-brief composer (Ctrl-S creates)" },
    .{ .id = .new_child, .names = &.{"new-child"}, .arg = "PROBLEM", .help = "create/open child of this chat (1..2048 UTF-8 bytes)" },
    .{ .id = .child_open, .names = &.{"child-open"}, .arg = "ID", .help = "explicitly open a direct child in this Rex session" },
    .{ .id = .hosts, .names = &.{"hosts"}, .help = "registered hosts; Enter selects host for new task" },
    .{ .id = .brief, .names = &.{"brief"}, .help = "inspect saved creation brief (read only)" },
    .{ .id = .cancel, .names = &.{"cancel"}, .help = "clear an unsubmitted task form, not admitted work" },
    .{ .id = .tasks, .names = &.{"tasks"}, .help = "hub only: inspect tasks read-only" },
    .{ .id = .task, .names = &.{"task"}, .arg = "TITLE", .help = "hub only: create task and open Rex" },
    .{ .id = .task_at, .names = &.{"task-at"}, .arg = "JSON", .help = "hub only: {machineId,cwd,title} target" },
    .{ .id = .select, .names = &.{"select"}, .arg = "ID", .help = "hub only: inspect task" },
    .{ .id = .hub, .names = &.{ "hub", "main" }, .help = "hub only: return to hub" },
    .{ .id = .subagent, .names = &.{"subagent"}, .arg = "NAME", .help = "read a direct child chat (case-insensitive)" },
    .{ .id = .parent, .names = &.{"parent"}, .help = "return from child inspection" },
    .{ .id = .rex_status, .names = &.{ "rex", "rex status" }, .help = "selected task Rex status; i inspect, o open" },
    .{ .id = .rex_inspect, .names = &.{"rex inspect"}, .help = "sample the selected task's Rex terminal presence" },
    .{ .id = .rex_open, .names = &.{ "rex open", "rex reopen" }, .help = "explicit best-effort open; no automatic retry" },
    .{ .id = .model, .names = &.{"model"}, .help = "type to filter; arrows/Ctrl-N/P, Enter, Esc" },
    .{ .id = .send, .names = &.{"send"}, .help = "explicitly submit (Ctrl-S, steer); save before send" },
    .{ .id = .retry, .names = &.{"retry"}, .help = "resend saved input; no automatic replay" },
    .{ .id = .discard, .names = &.{"discard"}, .help = "drop saved input; no automatic replay" },
    .{ .id = .stop, .names = &.{"stop"}, .help = "explicit stop request, not effect drainage" },
    .{ .id = .quit, .names = &.{ "q", "quit" }, .selected = true, .help = "detach (Ctrl-C), never stop" },
    .{ .id = .quit_force, .names = &.{"q!"}, .selected = true, .help = "detach and drop unsent text" },
    .{ .id = .help, .names = &.{"help"}, .selected = true, .help = "this help (F1); Esc closes" },
};

pub fn get(id: Id) Command {
    for (table) |command| if (command.id == id) return command;
    unreachable;
}

pub const Parsed = struct { id: Id, arg: []const u8 };
// Exact spellings only. An argument command also matches `NAME rest`, with
// the bytes after the single separating space passed through untrimmed.
pub fn parse(text: []const u8) ?Parsed {
    for (table) |command| for (command.names) |name| {
        if (std.mem.eql(u8, text, name)) return .{ .id = command.id, .arg = "" };
        if (command.arg != null and text.len > name.len and text[name.len] == ' ' and std.mem.startsWith(u8, text, name)) return .{ .id = command.id, .arg = text[name.len + 1 ..] };
    };
    return null;
}

// Every spelling completion offers. Argument commands end in a space so the
// next Tab completes the argument.
pub const spellings = blk: {
    var count = 0;
    for (table) |command| count += command.names.len;
    var list: [count][]const u8 = undefined;
    var index = 0;
    for (table) |command| for (command.names) |name| {
        list[index] = if (command.arg != null) name ++ " " else name;
        index += 1;
    };
    const result = list;
    break :blk &result;
};

// The command lines of :help, aligned with its key lines at column 22.
pub const help = blk: {
    var text: []const u8 = "";
    for (table) |command| {
        const spelled = ":" ++ command.names[0] ++ (if (command.arg) |arg| " " ++ arg else "");
        var aliases: []const u8 = "";
        for (command.names[1..]) |name| aliases = aliases ++ (if (aliases.len == 0) " (also :" else ", :") ++ name;
        if (aliases.len > 0) aliases = aliases ++ ")";
        text = text ++ std.fmt.comptimePrint("{s: <21} {s}{s}\n", .{ spelled, command.help, aliases });
    }
    break :blk text;
};

test "every spelling parses to its command and arguments pass through untrimmed" {
    for (table) |command| for (command.names) |name| {
        try std.testing.expectEqual(command.id, Commands.parse(name).?.id);
        try std.testing.expectEqualStrings("", Commands.parse(name).?.arg);
    };
    try std.testing.expectEqualDeep(Parsed{ .id = .new_child, .arg = "  fix it " }, Commands.parse("new-child   fix it ").?);
    try std.testing.expectEqualDeep(Parsed{ .id = .task_at, .arg = "{\"title\":\"t\"}" }, Commands.parse("task-at {\"title\":\"t\"}").?);
    try std.testing.expectEqualDeep(Parsed{ .id = .task, .arg = "Keep 界" }, Commands.parse("task Keep 界").?);
    // A no-argument command never swallows a longer spelling.
    try std.testing.expectEqual(Id.rex_open, Commands.parse("rex open").?.id);
    try std.testing.expectEqual(Id.tasks, Commands.parse("tasks").?.id);
    for ([_][]const u8{ "rex nothing", "tasksx", "task-atx", "newx", "q !", "HELP", "", " help" }) |text| try std.testing.expect(Commands.parse(text) == null);
}

test "help names every command and only history, help and detach work on a selection" {
    inline for (table) |command| try std.testing.expect(std.mem.indexOf(u8, help, ":" ++ command.names[0]) != null);
    var allowed: [table.len]Id = undefined;
    var count: usize = 0;
    for (table) |command| if (command.selected) {
        allowed[count] = command.id;
        count += 1;
    };
    try std.testing.expectEqualSlices(Id, &.{ .older, .latest, .quit, .quit_force, .help }, allowed[0..count]);
}
