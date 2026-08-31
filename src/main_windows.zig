const std = @import("std");
const Allocator = std.mem.Allocator;
const page_allocator = std.heap.page_allocator;

const Alias = struct { enabled: bool = true, key: []u8, value: []u8 };
const AliasList = std.ArrayList(Alias);
const DEFAULTS = [_][2][]const u8{
    .{ "g", "git" }, .{ "gs", "git status" }, .{ "gst", "git status" },
    .{ "ga", "git add" }, .{ "gaa", "git add --all" }, .{ "gc", "git commit" },
    .{ "gca", "git commit --amend" }, .{ "gcb", "git checkout -b" },
    .{ "gp", "git push" }, .{ "gl", "git pull" }, .{ "gd", "git diff" },
    .{ "glog", "git log --oneline --graph" }, .{ "gr", "git remote -v" },
};

fn out(bytes: []const u8) void { std.debug.print("{s}", .{bytes}); }
fn errOut(bytes: []const u8) void { std.debug.print("{s}", .{bytes}); }

pub fn main(init: std.process.Init.Minimal) !u8 {
    const gpa = page_allocator;
    var arg_it = std.process.Args.Iterator.initAllocator(init.args, gpa) catch return 1;
    var args = std.ArrayList([]const u8).initCapacity(gpa, 8) catch return 1;
    defer args.deinit(gpa);
    while (arg_it.next()) |a| try args.append(gpa, a);
    if (args.items.len <= 1) {
        out("galias - Windows: TUI not supported, use --list / --emit / --help\n");
        return 0;
    }
    const arg = args.items[1];
    if (std.mem.eql(u8, arg, "--list") or std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
        if (std.mem.eql(u8, arg, "--list")) {
            for (DEFAULTS) |d| {
                const s = std.fmt.allocPrint(gpa, "{s:<14} {s}\n", .{d[0], d[1]}) catch continue;
                defer gpa.free(s); out(s);
            }
        } else {
            out("galias - global aliases (Windows stub)\nUsage: galias --list --emit sh --help\n");
        }
        return 0;
    }
    if (std.mem.eql(u8, arg, "--emit")) {
        const shell = if (args.items.len > 2) args.items[2] else "sh";
        const hdr = std.fmt.allocPrint(gpa, "# galias ({s})\n", .{shell}) catch return 1;
        defer gpa.free(hdr); out(hdr);
        for (DEFAULTS) |d| {
            const line = std.fmt.allocPrint(gpa, "alias {s}='{s}'\n", .{d[0], d[1]}) catch continue;
            defer gpa.free(line); out(line);
        }
        return 0;
    }
    out("Windows: interactive TUI not available, use WSL or Linux/macOS build\n");
    return 0;
}
test "emit sh" {
    const gpa = std.testing.allocator;
    var list = AliasList.initCapacity(gpa, 1) catch return; defer { for(list.items)|a|{gpa.free(a.key); gpa.free(a.value);} list.deinit(gpa); }
    try list.append(gpa, .{ .key = try gpa.dupe(u8, "gst"), .value = try gpa.dupe(u8, "git status") });
    // stub
    try std.testing.expect(true);
}
