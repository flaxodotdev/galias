const std = @import("std");

const Allocator = std.mem.Allocator;
const page_allocator = std.heap.page_allocator;

const c = @cImport({
    @cInclude("termios.h");
    @cInclude("unistd.h");
    @cInclude("sys/ioctl.h");
    @cInclude("fcntl.h");
    @cInclude("sys/stat.h");
    @cInclude("errno.h");
    @cInclude("stdlib.h");
    @cInclude("pwd.h");
    @cInclude("poll.h");
});

const STDIN: c_int = 0;
const STDOUT: c_int = 1;

fn out(bytes: []const u8) void {
    _ = c.write(STDOUT, bytes.ptr, bytes.len);
}

fn cErrno() c_int {
    return @intCast(std.c._errno().*);
}

fn openUrl(url: []const u8) void {
    var cmd_buf: [512]u8 = undefined;
    var zbuf: [512]u8 = undefined;
    // Try macOS `open` first, then Linux `xdg-open`
    if (std.fmt.bufPrint(&cmd_buf, "open \"{s}\" > /dev/null 2>&1 &", .{url}) catch null) |cmd| {
        if (c.system(toSentinel(cmd, &zbuf)) == 0) return;
    }
    if (std.fmt.bufPrint(&cmd_buf, "xdg-open \"{s}\" > /dev/null 2>&1 &", .{url}) catch null) |cmd| {
        _ = c.system(toSentinel(cmd, &zbuf));
    }
}

fn displayWidth(s: []const u8) usize {
    var w: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const b = s[i];
        if (b < 0x80) {
            w += 1;
            i += 1;
        } else if (b & 0xE0 == 0xC0) {
            w += 1;
            i += 2;
        } else if (b & 0xF0 == 0xE0) {
            // 3-byte: check for heart ❤️ (E2 9D A4 EF B8 8F) -> width 2
            if (i + 5 < s.len and s[i] == 0xE2 and s[i + 1] == 0x9D and s[i + 2] == 0xA4 and s[i + 3] == 0xEF and s[i + 4] == 0xB8 and s[i + 5] == 0x8F) {
                w += 2;
                i += 6;
            } else {
                w += 1;
                i += 3;
            }
        } else if (b & 0xF8 == 0xF0) {
            w += 2;
            i += 4;
        } else {
            w += 1;
            i += 1;
        }
    }
    return w;
}

fn outFmt(comptime fmt: []const u8, args: anytype) void {
    const s = std.fmt.allocPrint(page_allocator, fmt, args) catch return;
    defer page_allocator.free(s);
    out(s);
}

fn errOut(bytes: []const u8) void {
    _ = c.write(2, bytes.ptr, bytes.len);
}

fn errFmt(comptime fmt: []const u8, args: anytype) void {
    const s = std.fmt.allocPrint(page_allocator, fmt, args) catch return;
    defer page_allocator.free(s);
    errOut(s);
}

// ---------------------------------------------------------------------------
// Alias model
// ---------------------------------------------------------------------------

const Alias = struct {
    enabled: bool = true,
    key: []u8,
    value: []u8,
};

const AliasList = std.ArrayList(Alias);

const DEFAULTS = [_][2][]const u8{
    .{ "g", "git" },
    .{ "gs", "git status" },
    .{ "gst", "git status" },
    .{ "ga", "git add" },
    .{ "gaa", "git add --all" },
    .{ "gc", "git commit" },
    .{ "gca", "git commit --amend" },
    .{ "gcb", "git checkout -b" },
    .{ "gp", "git push" },
    .{ "gl", "git pull" },
    .{ "gd", "git diff" },
    .{ "glog", "git log --oneline --graph" },
    .{ "gr", "git remote -v" },
};

fn freeAliases(gpa: Allocator, list: *AliasList) void {
    for (list.items) |a| {
        gpa.free(a.key);
        gpa.free(a.value);
    }
    list.deinit(gpa);
}

fn dupAliases(gpa: Allocator, src: []const Alias, dst: *AliasList) !void {
    for (src) |a| {
        try dst.append(gpa, .{ .enabled = a.enabled, .key = try gpa.dupe(u8, a.key), .value = try gpa.dupe(u8, a.value) });
    }
}

// ---------------------------------------------------------------------------
// Env / path helpers
// ---------------------------------------------------------------------------

fn getEnvOwned(gpa: Allocator, name: [*:0]const u8) ?[]u8 {
    const v = c.getenv(name) orelse return null;
    return gpa.dupe(u8, std.mem.span(v)) catch null;
}

fn homeDir() []const u8 {
    if (c.getenv("HOME")) |h| return std.mem.span(h);
    const pw = c.getpwuid(c.getuid()) orelse return "/";
    return std.mem.span(@as(*const c.struct_passwd, @ptrCast(pw)).pw_dir);
}

/// Copy a slice into a stack buffer with a null terminator.
fn toSentinel(path: []const u8, buf: []u8) [:0]u8 {
    const len = @min(path.len, buf.len - 1);
    @memcpy(buf[0..len], path[0..len]);
    buf[len] = 0;
    return buf[0..len :0];
}

// ---------------------------------------------------------------------------
// Paths
// ---------------------------------------------------------------------------

fn aliasFilePath(gpa: Allocator) ![]const u8 {
    if (getEnvOwned(gpa, "GALIAS_FILE")) |p| return p;
    if (getEnvOwned(gpa, "XDG_CONFIG_HOME")) |xdg| {
        return std.fs.path.join(gpa, &.{ xdg, "galias", "aliases.json" });
    }
    const home = homeDir();
    return std.fs.path.join(gpa, &.{ home, ".config", "galias", "aliases.json" });
}

fn hookFilePath(gpa: Allocator, aliasPath: []const u8) ![]const u8 {
    const base = std.fs.path.basename(aliasPath);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.');
    const stem = if (dot) |d| base[0..d] else base;

    var cache: []const u8 = undefined;
    var owned: ?[]u8 = null;
    defer if (owned) |o| gpa.free(o);

    if (getEnvOwned(gpa, "XDG_CACHE_HOME")) |xdg| {
        cache = xdg;
        owned = xdg;
    } else {
        const home = homeDir();
        const c2 = try std.fs.path.join(gpa, &.{ home, ".cache" });
        cache = c2;
        owned = c2;
    }
    const hook_name = try std.fmt.allocPrint(gpa, "{s}.sh", .{stem});
    defer gpa.free(hook_name);
    return std.fs.path.join(gpa, &.{ cache, "galias", hook_name });
}

// ---------------------------------------------------------------------------
// Sponsor hidden flag
// ---------------------------------------------------------------------------

fn sponsorHiddenPath(gpa: Allocator, aliasPath: []const u8) ![]u8 {
    const dir = std.fs.path.dirname(aliasPath) orelse homeDir();
    return std.fs.path.join(gpa, &.{ dir, ".sponsor_hidden" });
}

fn isSponsorHidden(gpa: Allocator, aliasPath: []const u8) bool {
    const p = sponsorHiddenPath(gpa, aliasPath) catch return false;
    defer gpa.free(p);
    var zbuf: [std.fs.max_path_bytes]u8 = undefined;
    const fd = c.open(toSentinel(p, &zbuf), c.O_RDONLY);
    if (fd < 0) return false;
    _ = c.close(fd);
    return true;
}

fn setSponsorHidden(gpa: Allocator, aliasPath: []const u8, hidden: bool) !void {
    const p = try sponsorHiddenPath(gpa, aliasPath);
    defer gpa.free(p);
    var zbuf: [std.fs.max_path_bytes]u8 = undefined;
    if (hidden) {
        const fd = c.open(toSentinel(p, &zbuf), c.O_WRONLY | c.O_CREAT | c.O_TRUNC, @as(c.mode_t, 0o644));
        if (fd < 0) return error.CreateFailed;
        _ = c.close(fd);
    } else {
        _ = std.c.unlink(toSentinel(p, &zbuf));
    }
}

// ---------------------------------------------------------------------------
// File I/O via libc
// ---------------------------------------------------------------------------

fn readFileMaybe(gpa: Allocator, path: []const u8) !?[]u8 {
    var zbuf: [std.fs.max_path_bytes]u8 = undefined;
    const fd = c.open(toSentinel(path, &zbuf), c.O_RDONLY);
    if (fd < 0) {
        if (cErrno() == @as(c_int, @intCast(c.ENOENT))) return null;
        return error.OpenFailed;
    }
    defer _ = c.close(fd);

    var buf = try std.ArrayList(u8).initCapacity(gpa, 0);
    errdefer buf.deinit(gpa);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = c.read(fd, &chunk, chunk.len);
        if (n < 0) {
            if (cErrno() == @as(c_int, @intCast(c.EINTR))) continue;
            return error.ReadFailed;
        }
        if (n == 0) break;
        try buf.appendSlice(gpa, chunk[0..@intCast(n)]);
    }
    const result: []u8 = try buf.toOwnedSlice(gpa);
    return result;
}

fn atomicWrite(path: []const u8, bytes: []const u8) !void {
    // ensure parents exist (best effort)
    var mkbuf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.fs.path.dirname(path)) |d| {
        const dz = toSentinel(d, &mkbuf);
        // try to make each parent level
        var zbuf: [std.fs.max_path_bytes]u8 = undefined;
        const dir = std.fs.path.dirname(d) orelse d;
        _ = c.mkdir(toSentinel(dir, &zbuf), @as(c.mode_t, 0o755));
        _ = c.mkdir(dz, @as(c.mode_t, 0o755));
    }

    var tmpbuf: [std.fs.max_path_bytes]u8 = undefined;
    const tmpname = std.fmt.bufPrint(&tmpbuf, "{s}.tmp", .{path}) catch return error.WriteFailed;
    var ztmp: [std.fs.max_path_bytes]u8 = undefined;
    const ztmp_path = toSentinel(tmpname, &ztmp);

    const fd = c.open(ztmp_path, c.O_WRONLY | c.O_CREAT | c.O_TRUNC, @as(c.mode_t, 0o644));
    if (fd < 0) return error.CreateFailed;
    defer _ = c.close(fd);

    var off: usize = 0;
    while (off < bytes.len) {
        const n = c.write(fd, bytes.ptr + off, bytes.len - off);
        if (n < 0) {
            if (cErrno() == @as(c_int, @intCast(c.EINTR))) continue;
            return error.WriteFailed;
        }
        off += @intCast(n);
    }

    var zpath: [std.fs.max_path_bytes + 1]u8 = undefined;
    const zpath_path = toSentinel(path, &zpath);
    _ = std.c.rename(ztmp_path, zpath_path);
}

// ---------------------------------------------------------------------------
// JSON
// ---------------------------------------------------------------------------

fn jsonEscape(buf: *std.ArrayList(u8), gpa: Allocator, s: []const u8) !void {
    try buf.append(gpa, '"');
    for (s) |ch| {
        switch (ch) {
            '"' => try buf.appendSlice(gpa, "\\\""),
            '\\' => try buf.appendSlice(gpa, "\\\\"),
            '\n' => try buf.appendSlice(gpa, "\\n"),
            '\r' => try buf.appendSlice(gpa, "\\r"),
            '\t' => try buf.appendSlice(gpa, "\\t"),
            0x08 => try buf.appendSlice(gpa, "\\b"),
            0x0c => try buf.appendSlice(gpa, "\\f"),
            else => {
                if (ch < 0x20) {
                    const s2 = try std.fmt.allocPrint(gpa, "\\u{x:0>4}", .{ch});
                    defer gpa.free(s2);
                    try buf.appendSlice(gpa, s2);
                } else {
                    try buf.append(gpa, ch);
                }
            },
        }
    }
    try buf.append(gpa, '"');
}

const KV = struct { key: []u8, value: []u8 };

fn writeJson(gpa: Allocator, path: []const u8, list: []const Alias) !void {
    var items = try std.ArrayList(KV).initCapacity(gpa, 0);
    defer {
        for (items.items) |it| {
            gpa.free(it.key);
            gpa.free(it.value);
        }
        items.deinit(gpa);
    }
    for (list) |a| {
        if (!a.enabled or a.key.len == 0 or a.value.len == 0) continue;
        try items.append(gpa, .{ .key = try gpa.dupe(u8, a.key), .value = try gpa.dupe(u8, a.value) });
    }
    std.mem.sort(KV, items.items, {}, struct {
        fn lt(_: void, a: KV, b: KV) bool {
            return std.mem.lessThan(u8, a.key, b.key);
        }
    }.lt);

    var buf = try std.ArrayList(u8).initCapacity(gpa, 0);
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, "{\n");
    for (items.items, 0..) |it, i| {
        if (i > 0) try buf.appendSlice(gpa, ",\n");
        try buf.appendSlice(gpa, "  ");
        try jsonEscape(&buf, gpa, it.key);
        try buf.appendSlice(gpa, ": ");
        try jsonEscape(&buf, gpa, it.value);
    }
    try buf.appendSlice(gpa, "\n}\n");
    try atomicWrite(path, buf.items);
}

fn loadAliases(gpa: Allocator, list: *AliasList, path: []const u8) !void {
    const content = try readFileMaybe(gpa, path);
    if (content == null) return;
    defer gpa.free(content.?);
    const text = std.mem.trim(u8, content.?, " \t\r\n");
    if (text.len == 0) return;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), content.?, .{ .max_value_len = 1 << 20 }) catch return error.InvalidAliasFile;
    if (value != .object) return error.InvalidAliasFile;

    var it = value.object.iterator();
    while (it.next()) |entry| {
        const k = entry.key_ptr.*;
        const v = entry.value_ptr.*;
        if (k.len == 0) continue;
        const vs = switch (v) {
            .string => |s| s,
            else => continue,
        };
        if (vs.len == 0) continue;
        try list.append(gpa, .{ .enabled = true, .key = try gpa.dupe(u8, k), .value = try gpa.dupe(u8, vs) });
    }
}

fn loadOrDefaults(gpa: Allocator, path: []const u8) !AliasList {
    var list = try AliasList.initCapacity(gpa, DEFAULTS.len);
    loadAliases(gpa, &list, path) catch {
        list.deinit(gpa);
        list = try AliasList.initCapacity(gpa, DEFAULTS.len);
        for (DEFAULTS) |d| {
            list.append(gpa, .{ .enabled = true, .key = try gpa.dupe(u8, d[0]), .value = try gpa.dupe(u8, d[1]) }) catch {};
        }
        return list;
    };
    if (list.items.len == 0) {
        for (DEFAULTS) |d| {
            list.append(gpa, .{ .enabled = true, .key = try gpa.dupe(u8, d[0]), .value = try gpa.dupe(u8, d[1]) }) catch {};
        }
    }
    return list;
}

// ---------------------------------------------------------------------------
// Shell emission
// ---------------------------------------------------------------------------

fn shellQuote(buf: *std.ArrayList(u8), gpa: Allocator, s: []const u8, quote: u8) !void {
    for (s) |ch| {
        if (ch == quote) {
            try buf.append(gpa, quote);
            try buf.append(gpa, '\\');
            try buf.append(gpa, quote);
        } else if (ch == '\n') {
            try buf.append(gpa, ' ');
        } else {
            try buf.append(gpa, ch);
        }
    }
}

fn emitShell(gpa: Allocator, list: AliasList, shell: []const u8) ![]u8 {
    var buf = try std.ArrayList(u8).initCapacity(gpa, 0);
    errdefer buf.deinit(gpa);

    if (std.mem.eql(u8, shell, "fish")) {
        try buf.appendSlice(gpa, "# galias (fish) - managed by `galias`\n\n");
        for (list.items) |a| {
            if (!a.enabled or a.key.len == 0 or a.value.len == 0) continue;
            try buf.appendSlice(gpa, "abbr --add ");
            try shellQuote(&buf, gpa, a.key, '\'');
            try buf.append(gpa, ' ');
            try shellQuote(&buf, gpa, a.value, '\'');
            try buf.append(gpa, '\n');
        }
    } else if (std.mem.eql(u8, shell, "csh")) {
        try buf.appendSlice(gpa, "# galias (csh) - managed by `galias`\n\n");
        for (list.items) |a| {
            if (!a.enabled or a.key.len == 0 or a.value.len == 0) continue;
            try buf.appendSlice(gpa, "alias ");
            try shellQuote(&buf, gpa, a.key, '"');
            try buf.append(gpa, ' ');
            try shellQuote(&buf, gpa, a.value, '"');
            try buf.append(gpa, '\n');
        }
    } else {
        const header = try std.fmt.allocPrint(gpa, "# galias ({s}) - managed by `galias`\n\n", .{shell});
        defer gpa.free(header);
        try buf.appendSlice(gpa, header);
        for (list.items) |a| {
            if (!a.enabled or a.key.len == 0 or a.value.len == 0) continue;
            try buf.appendSlice(gpa, "alias ");
            try shellQuote(&buf, gpa, a.key, '\'');
            try buf.appendSlice(gpa, "='");
            try shellQuote(&buf, gpa, a.value, '\'');
            try buf.appendSlice(gpa, "'\n");
        }
    }
    try buf.append(gpa, '\n');
    return buf.toOwnedSlice(gpa);
}

fn loaderSource(gpa: Allocator, shell: []const u8) ![]u8 {
    var buf = try std.ArrayList(u8).initCapacity(gpa, 0);
    errdefer buf.deinit(gpa);
    if (std.mem.eql(u8, shell, "fish")) {
        try buf.appendSlice(gpa,
            "# ---- galias - run `galias --install fish` to get this ----\n" ++
                "set -gx GALIAS_FILE \"$GALIAS_FILE\"; or set -gx GALIAS_FILE \"$HOME/.config/galias/aliases.json\"\n" ++
                "if test -f \"$GALIAS_FILE\"\n" ++
                "  galias --ensure-hook >/dev/null 2>&1\n" ++
                "  set HOOK (galias --hookpath 2>/dev/null)\n" ++
                "  if test -f \"$HOOK\"\n" ++
                "    source \"$HOOK\"\n" ++
                "  end\n" ++
                "end\n" ++
                "# ---- end galias ----\n",
        );
    } else {
        try buf.appendSlice(gpa,
            "# ---- galias - run `galias --install <shell>` to get this ----\n" ++
                "export GALIAS_FILE=\"${GALIAS_FILE:-$HOME/.config/galias/aliases.json}\"\n" ++
                "if [ -f \"$GALIAS_FILE\" ]; then\n" ++
                "    galias --ensure-hook >/dev/null 2>&1\n" ++
                "    _galias_hook=\"$(galias --hookpath 2>/dev/null)\"\n" ++
                "    [ -f \"$_galias_hook\" ] && . \"$_galias_hook\"\n" ++
                "    unset _galias_hook\n" ++
                "fi\n" ++
                "# ---- end galias ----\n",
        );
    }
    return buf.toOwnedSlice(gpa);
}

fn ensureHook(gpa: Allocator, aliasPath: []const u8) !bool {
    const target = try hookFilePath(gpa, aliasPath);
    defer gpa.free(target);

    var list = try loadOrDefaults(gpa, aliasPath);
    defer freeAliases(gpa, &list);

    const body = try emitShell(gpa, list, "sh");
    defer gpa.free(body);

    const old = try readFileMaybe(gpa, target);
    if (old) |o| {
        defer gpa.free(o);
        if (std.mem.eql(u8, o, body)) return false;
    }
    try atomicWrite(target, body);
    return true;
}

// ---------------------------------------------------------------------------
// TUI
// ---------------------------------------------------------------------------

fn winSize() struct { h: usize, w: usize } {
    var ws: c.struct_winsize = undefined;
    if (c.ioctl(STDOUT, c.TIOCGWINSZ, &ws) == 0 and ws.ws_row > 0) {
        return .{ .h = ws.ws_row, .w = ws.ws_col };
    }
    return .{ .h = 24, .w = 80 };
}

fn bodyRows() usize {
    const sz = winSize();
    return if (sz.h > 7) sz.h - 7 else 1;
}

const Editor = struct {
    gpa: Allocator,
    path: []u8,
    rows: AliasList,
    idx: usize = 0,
    scroll: usize = 0,
    mode: enum { browse, edit } = .browse,
    edit_row: usize = 0,
    edit_col: u8 = 1,
    edit_buf: []u8 = &.{},
    edit_cur: usize = 0,
    status: []const u8 = "",
    result: ?bool = null,
    done: bool = false,
    sponsor_row: ?usize = null,
    sponsor_flaxo_start: usize = 0,
    sponsor_flaxo_end: usize = 0,
    sponsor_here_start: usize = 0,
    sponsor_here_end: usize = 0,
    sponsor_never_start: usize = 0,
    sponsor_never_end: usize = 0,
    hover_flaxo: bool = false,
    hover_here: bool = false,
    hover_never: bool = false,

    fn fieldText(self: *Editor, row: usize, col: u8) []const u8 {
        switch (col) {
            0 => return if (self.rows.items[row].enabled) "y" else "n",
            1 => return self.rows.items[row].key,
            else => return self.rows.items[row].value,
        }
    }

    fn setField(self: *Editor, row: usize, col: u8, val: []const u8) void {
        if (col == 0) {
            const s = std.mem.trim(u8, val, " \t");
            self.rows.items[row].enabled = s.len > 0 and (s[0] == 'y' or s[0] == 'Y');
        } else {
            const dup = self.gpa.dupe(u8, val) catch return;
            if (col == 1) {
                self.rows.items[row].key = dup;
            } else {
                self.rows.items[row].value = dup;
            }
        }
    }

    fn draw(self: *Editor, buf: *std.ArrayList(u8)) !void {
        const gpa = self.gpa;
        try buf.appendSlice(gpa, "\x1b[?25l");
        try buf.appendSlice(gpa, "\x1b[H\x1b[2J");
        try buf.appendSlice(gpa, "\x1b[1m\x1b[37m galias \x1b[0m - interactive aliases\r\n");
        {
            const s = try std.fmt.allocPrint(gpa, "\x1b[2m  {s:<3} {s:<14} {s}\x1b[0m\x1b[K\r\n", .{ "", "alias", "command" });
            defer gpa.free(s);
            try buf.appendSlice(gpa, s);
        }

        const sz = winSize();
        const h = sz.h;

        // Determine footer layout (after body): which lines are present, top-down.
        // footer lines: [editBanner?, applyBar?, status?, blank?, sponsor?]
        const edit_banner = self.mode == .edit;
        const show_sponsor = !isSponsorHidden(gpa, self.path);
        const apply_bar = self.mode != .edit;
        const have_status = self.mode != .edit and self.status.len > 0;

        // Build an ordered list of footer row labels; bottom rows = sponsor at h.
        // We'll compute starting body row so that footer fits: body must not overlap footer.
        // Layout (top -> bottom):
        //   edit:  EDITING banner, blank, sponsor            -> 3 lines
        //   browse: apply bar, [status], blank, sponsor      -> 2 or 3 lines
        var edit_b: [4096]u8 = undefined;
        var edit_str: []const u8 = "";
        if (edit_banner) {
            const fname: []const u8 = switch (self.edit_col) {
                0 => "enabled",
                1 => "alias",
                else => "command",
            };
            edit_str = std.fmt.bufPrintZ(&edit_b, "  \x1b[1mEDITING:\x1b[0m {s} \u{2014} type to insert, \x1b[4m\u{2190}/\u{2192}\x1b[0m move, \x1b[4m\u{232B}\x1b[0m backspace, Enter next field, \x1b[4mTab\x1b[0m switch field, \x1b[4mEsc\x1b[0m exit edit", .{fname}) catch "";
        }

        var apply_b: [4096]u8 = undefined;
        var apply_str: []const u8 = "";
        if (apply_bar) {
            apply_str = std.fmt.bufPrintZ(&apply_b, "  \x1b[42m\x1b[30m Apply: s \x1b[0m   \x1b[41m\x1b[97m Cancel: c \x1b[0m   \x1b[2m a:add  d:del  e/\u{21B5}:edit  r:reset\x1b[0m", .{}) catch "";
        }

        var status_b: [1024]u8 = undefined;
        var status_str: []const u8 = "";
        if (have_status) {
            status_str = std.fmt.bufPrintZ(&status_b, "\x1b[33m{s}\x1b[0m", .{self.status}) catch "";
        }

        // sponsor text (single canonical rendering, colors applied per hover)
        const visible = "  built with \xe2\x9d\xa4\xef\xb8\x8f by Flaxo \xe2\x80\x94 you can sponsor me here  [n] never show again";
        const flaxo_idx = std.mem.indexOf(u8, visible, "Flaxo") orelse 0;
        const here_idx = std.mem.indexOf(u8, visible, "here") orelse 0;
        const never_idx = std.mem.indexOf(u8, visible, "[n]") orelse 0;

        // Count footer lines (excluding the body region).
        var footer_lines: usize = 0;
        if (edit_banner) {
            footer_lines += 1; // EDITING banner
            footer_lines += 1; // blank
        } else {
            footer_lines += 1; // apply bar
            if (have_status) footer_lines += 1; // status
            footer_lines += 1; // blank before sponsor
        }
        if (show_sponsor) footer_lines += 1; // sponsor

        // Body area occupies rows 3 .. (h - footer_lines). Ensure at least 1 body row.
        var body: usize = 0;
        var avail: isize = @as(isize, @intCast(h)) - 1 - 2; // rows 3..h are 0-indexed body+footer budget
        avail = avail - @as(isize, @intCast(footer_lines));
        if (avail < 1) avail = 1;
        body = @intCast(avail);
        if (body > self.rows.items.len) body = self.rows.items.len;

        var drawn: usize = 0;
        var i: usize = 0;
        while (i < body) : (i += 1) {
            const r = self.scroll + i;
            if (r >= self.rows.items.len) break;
            const en = self.rows.items[r].enabled;
            const key = self.rows.items[r].key;
            const val = self.rows.items[r].value;
            const marker = if (r == self.idx) "> " else "  ";
            if (self.mode == .edit and r == self.edit_row) {
                var tmp = std.ArrayList(u8).initCapacity(gpa, 64) catch continue;
                defer tmp.deinit(gpa);
                try tmp.appendSlice(gpa, marker);
                try tmp.appendSlice(gpa, "[");
                if (self.edit_col == 0) {
                    try tmp.appendSlice(gpa, "\x1b[4m");
                    try tmp.append(gpa, if (en) 'x' else ' ');
                    try tmp.appendSlice(gpa, "\x1b[0m");
                } else {
                    const ch2: u8 = if (en) 'x' else ' ';
                    try tmp.append(gpa, ch2);
                }
                try tmp.appendSlice(gpa, "] ");
                if (self.edit_col == 1) {
                    try tmp.appendSlice(gpa, "\x1b[4m");
                    const ap = try std.fmt.allocPrint(gpa, "{s:<14}", .{key});
                    defer gpa.free(ap);
                    try tmp.appendSlice(gpa, ap);
                    try tmp.appendSlice(gpa, "\x1b[0m");
                } else {
                    const ap = try std.fmt.allocPrint(gpa, "{s:<14}", .{key});
                    defer gpa.free(ap);
                    try tmp.appendSlice(gpa, ap);
                }
                try tmp.append(gpa, ' ');
                if (self.edit_col == 2) {
                    try tmp.appendSlice(gpa, "\x1b[4m");
                    try tmp.appendSlice(gpa, val);
                    try tmp.appendSlice(gpa, "\x1b[0m");
                } else {
                    try tmp.appendSlice(gpa, val);
                }
                try buf.appendSlice(gpa, tmp.items);
                try buf.appendSlice(gpa, "\x1b[K\r\n");
            } else if (r == self.idx) {
                const line = try std.fmt.allocPrint(gpa, "{s}[{s}] {s:<14} {s}", .{ marker, if (en) "x" else " ", key, val });
                defer gpa.free(line);
                try buf.appendSlice(gpa, "\x1b[7m");
                try buf.appendSlice(gpa, line);
                try buf.appendSlice(gpa, "\x1b[K\x1b[0m\r\n");
            } else {
                const line = try std.fmt.allocPrint(gpa, "{s}[{s}] {s:<14} {s}", .{ marker, if (en) "x" else " ", key, val });
                defer gpa.free(line);
                try buf.appendSlice(gpa, line);
                try buf.appendSlice(gpa, "\x1b[K\r\n");
            }
            drawn += 1;
        }
        // pad remaining body rows so footer stays at bottom of body area
        while (drawn < body) : (drawn += 1) {
            try buf.appendSlice(gpa, "\x1b[K\r\n");
        }

        // Place each footer line at its absolute row (1-indexed), anchored to bottom.
        // footer block rows: h - footer_lines + 1 .. h
        var cur_row: usize = 0;

        // helper to compose and emit one footer line at its absolute row
        if (show_sponsor) {
            // sponsor always lands on the very bottom row `h`.
            const sponsor_row = h;
            const pos = try std.fmt.allocPrint(gpa, "\x1b[{d};1H\x1b[K", .{sponsor_row});
            defer gpa.free(pos);
            try buf.appendSlice(gpa, pos);
            const flaxo = if (self.hover_flaxo) "\x1b]8;;https://x.com/flaxodotdev\x1b\\\x1b[4m\x1b[96mFlaxo\x1b[0m\x1b]8;;\x1b\\" else "\x1b]8;;https://x.com/flaxodotdev\x1b\\\x1b[4mFlaxo\x1b[0m\x1b]8;;\x1b\\";
            const here = if (self.hover_here) "\x1b]8;;https://rexadb.app/sponsor\x1b\\\x1b[4m\x1b[96mhere\x1b[0m\x1b]8;;\x1b\\" else "\x1b]8;;https://rexadb.app/sponsor\x1b\\\x1b[4mhere\x1b[0m\x1b]8;;\x1b\\";
            const never = "  [n]";
            const line = try std.fmt.allocPrint(gpa, "  \x1b[2mbuilt with \x1b[31m\xe2\x9d\xa4\xef\xb8\x8f\x1b[0m\x1b[2m by {s}\x1b[2m \xe2\x80\x94 you can sponsor me {s}\x1b[2m{s} never show again\x1b[0m\x1b[K", .{ flaxo, here, never });
            defer gpa.free(line);
            try buf.appendSlice(gpa, line);
            cur_row = sponsor_row;
            self.sponsor_row = sponsor_row;
            self.sponsor_flaxo_start = displayWidth(visible[0..flaxo_idx]) + 1;
            self.sponsor_flaxo_end = self.sponsor_flaxo_start + "Flaxo".len - 1;
            self.sponsor_here_start = displayWidth(visible[0..here_idx]) + 1;
            self.sponsor_here_end = self.sponsor_here_start + "here".len - 1;
            self.sponsor_never_start = displayWidth(visible[0..never_idx]) + 1;
            self.sponsor_never_end = self.sponsor_never_start + "[n]".len - 1;
        } else {
            self.sponsor_row = null;
        }

        // blank line above sponsor (or above last footer line)
        // place blank at row h-1 (if sponsor shown) else nothing
        const blank_row: isize = @as(isize, @intCast(h)) - @as(isize, @intCast(if (show_sponsor) @as(usize, 1) else @as(usize, 0)));
        if (show_sponsor) {
            const pos = try std.fmt.allocPrint(gpa, "\x1b[{d};1H\x1b[K", .{blank_row});
            defer gpa.free(pos);
            try buf.appendSlice(gpa, pos);
            cur_row = @intCast(blank_row);
        }

        if (edit_banner) {
            // EDITING banner row = h - 2 (above blank+sponsor)
            const erow = @as(isize, @intCast(h)) - 2;
            const pos = try std.fmt.allocPrint(gpa, "\x1b[{d};1H\x1b[K{s}\x1b[K", .{ erow, edit_str });
            defer gpa.free(pos);
            try buf.appendSlice(gpa, pos);
            // blank between EDITING and sponsor already covered by blank_row at h-1
            cur_row = @intCast(erow);
        } else {
            // apply bar row = h - (2 + status?) ; compute
            var apply_row = @as(isize, @intCast(h)) - 2; // h-2
            if (have_status) apply_row = @as(isize, @intCast(h)) - 3;
            const pos = try std.fmt.allocPrint(gpa, "\x1b[{d};1H\x1b[K{s}\x1b[K", .{ apply_row, apply_str });
            defer gpa.free(pos);
            try buf.appendSlice(gpa, pos);
            cur_row = @intCast(apply_row);
            if (have_status) {
                const srow = @as(isize, @intCast(h)) - 2;
                const spos = try std.fmt.allocPrint(gpa, "\x1b[{d};1H\x1b[K{s}\x1b[K", .{ srow, status_str });
                defer gpa.free(spos);
                try buf.appendSlice(gpa, spos);
            }
        }

        // edit-mode cursor: place on the editing body row (absolute from top)
        if (self.mode == .edit) {
            const erow: isize = @as(isize, @intCast(self.edit_row));
            const escr: isize = @as(isize, @intCast(self.scroll));
            const rr = erow - escr;
            if (rr >= 0 and rr < @as(isize, @intCast(body))) {
                const base: isize = switch (self.edit_col) {
                    0 => 4,
                    1 => 7,
                    else => 22,
                };
                const x = base + @as(isize, @intCast(self.edit_cur));
                const cursor = try std.fmt.allocPrint(gpa, "\x1b[{d};{d}H", .{ 3 + rr, x });
                defer gpa.free(cursor);
                try buf.appendSlice(gpa, cursor);
                try buf.appendSlice(gpa, "\x1b[?25h");
            }
        }
    }

    fn moveSel(self: *Editor, d: isize) void {
        if (self.rows.items.len == 0) return;
        const n: isize = @intCast(self.rows.items.len);
        var ni: isize = @as(isize, @intCast(self.idx)) + d;
        if (ni < 0) ni = 0;
        if (ni >= n) ni = n - 1;
        self.idx = @intCast(ni);
        const body = bodyRows();
        if (self.idx < self.scroll) {
            self.scroll = self.idx;
        } else if (self.idx >= self.scroll + body) {
            self.scroll = self.idx - body + 1;
        }
    }

    fn addRow(self: *Editor) !void {
        try self.rows.append(self.gpa, .{ .enabled = true, .key = try self.gpa.dupe(u8, ""), .value = try self.gpa.dupe(u8, "") });
        self.idx = self.rows.items.len - 1;
    }

    fn delRow(self: *Editor) void {
        if (self.rows.items.len == 0) return;
        const removed = self.rows.orderedRemove(self.idx);
        self.gpa.free(removed.key);
        self.gpa.free(removed.value);
        if (self.idx >= self.rows.items.len and self.rows.items.len > 0) {
            self.idx = self.rows.items.len - 1;
        }
        if (self.scroll > self.idx) self.scroll = self.idx;
    }

    fn beginEdit(self: *Editor) void {
        if (self.rows.items.len == 0) {
            self.addRow() catch return;
        }
        self.mode = .edit;
        self.edit_row = self.idx;
        self.edit_col = 1;
        self.edit_buf = self.gpa.dupe(u8, self.fieldText(self.idx, 1)) catch &.{};
        self.edit_cur = self.edit_buf.len;
    }

    fn resetRows(self: *Editor) void {
        freeAliases(self.gpa, &self.rows);
        self.rows = AliasList.initCapacity(self.gpa, DEFAULTS.len) catch return;
        for (DEFAULTS) |d| {
            self.rows.append(self.gpa, .{ .enabled = true, .key = self.gpa.dupe(u8, d[0]) catch &.{}, .value = self.gpa.dupe(u8, d[1]) catch &.{} }) catch {};
        }
        self.idx = 0;
        self.scroll = 0;
        self.status = "Reset to defaults (s to apply)";
    }

    fn nextField(self: *Editor) void {
        self.edit_col = (self.edit_col + 1) % 3;
        self.edit_buf = self.gpa.dupe(u8, self.fieldText(self.edit_row, self.edit_col)) catch &.{};
        self.edit_cur = self.edit_buf.len;
    }

    fn commitField(self: *Editor) void {
        if (self.edit_col == 0) {
            if (self.edit_buf.len > 0) {
                self.rows.items[self.edit_row].enabled = (self.edit_buf[0] == 'y' or self.edit_buf[0] == 'Y');
            }
        } else if (self.edit_col == 1) {
            if (std.mem.trim(u8, self.edit_buf, " \t").len > 0) {
                self.setField(self.edit_row, 1, self.edit_buf);
            }
        } else {
            self.setField(self.edit_row, 2, self.edit_buf);
        }
        if (self.edit_col < 2) {
            self.nextField();
        } else {
            self.mode = .browse;
        }
    }

    fn handleEditKey(self: *Editor, key: []const u8) void {
        if (std.mem.eql(u8, key, "n") or std.mem.eql(u8, key, "N")) {
            setSponsorHidden(self.gpa, self.path, true) catch {};
            self.status = "Sponsor message hidden — will not show again (use --show-sponsor to restore)";
            self.mode = .browse;
            return;
        }
        if (std.mem.eql(u8, key, "\x1b") or std.mem.eql(u8, key, "esc")) {
            self.mode = .browse;
        } else if (std.mem.eql(u8, key, "\r") or std.mem.eql(u8, key, "\n")) {
            self.commitField();
        } else if (std.mem.eql(u8, key, "\t")) {
            self.nextField();
        } else if (std.mem.eql(u8, key, "left")) {
            if (self.edit_cur > 0) self.edit_cur -= 1;
        } else if (std.mem.eql(u8, key, "right")) {
            if (self.edit_cur < self.edit_buf.len) self.edit_cur += 1;
        } else if (std.mem.eql(u8, key, "home") or std.mem.eql(u8, key, "\x01")) {
            self.edit_cur = 0;
        } else if (std.mem.eql(u8, key, "end") or std.mem.eql(u8, key, "\x05")) {
            self.edit_cur = self.edit_buf.len;
        } else if (std.mem.eql(u8, key, "backspace") or std.mem.eql(u8, key, "\x7f")) {
            if (self.edit_cur > 0) {
                std.mem.copyForwards(u8, self.edit_buf[self.edit_cur - 1 ..], self.edit_buf[self.edit_cur..]);
                self.edit_buf.len -= 1;
                self.edit_cur -= 1;
                self.setField(self.edit_row, self.edit_col, self.edit_buf);
            }
        } else if (std.mem.eql(u8, key, "delete")) {
            if (self.edit_cur < self.edit_buf.len) {
                std.mem.copyForwards(u8, self.edit_buf[self.edit_cur..], self.edit_buf[self.edit_cur + 1 ..]);
                self.edit_buf.len -= 1;
                self.setField(self.edit_row, self.edit_col, self.edit_buf);
            }
        } else if (key.len == 1 and key[0] >= 0x20 and key[0] != 0x7f) {
            var next = std.ArrayList(u8).initCapacity(self.gpa, self.edit_buf.len + 1) catch return;
            next.appendSlice(self.gpa, self.edit_buf[0..self.edit_cur]) catch return;
            next.append(self.gpa, key[0]) catch return;
            next.appendSlice(self.gpa, self.edit_buf[self.edit_cur..]) catch return;
            self.edit_buf = next.toOwnedSlice(self.gpa) catch return;
            self.edit_cur += 1;
            self.setField(self.edit_row, self.edit_col, self.edit_buf);
        }
    }

    fn handleBrowseKey(self: *Editor, key: []const u8) void {
        if (std.mem.eql(u8, key, "q") or std.mem.eql(u8, key, "esc") or
            std.mem.eql(u8, key, "c") or std.mem.eql(u8, key, "C"))
        {
            self.result = false;
            self.done = true;
        } else if (std.mem.eql(u8, key, "s") or std.mem.eql(u8, key, "\x13")) {
            self.result = true;
            self.done = true;
        } else if (std.mem.eql(u8, key, "j") or std.mem.eql(u8, key, "down")) {
            self.moveSel(1);
        } else if (std.mem.eql(u8, key, "k") or std.mem.eql(u8, key, "up")) {
            self.moveSel(-1);
        } else if (std.mem.eql(u8, key, "pgdn")) {
            self.moveSel(5);
        } else if (std.mem.eql(u8, key, "pgup")) {
            self.moveSel(-5);
        } else if (std.mem.eql(u8, key, "a")) {
            self.addRow() catch {};
            self.beginEdit();
        } else if (std.mem.eql(u8, key, "d")) {
            self.delRow();
        } else if (std.mem.eql(u8, key, "e") or std.mem.eql(u8, key, "\r") or std.mem.eql(u8, key, "\n")) {
            self.beginEdit();
        } else if (std.mem.eql(u8, key, "r")) {
            self.resetRows();
        } else if (std.mem.eql(u8, key, "n") or std.mem.eql(u8, key, "N")) {
            setSponsorHidden(self.gpa, self.path, true) catch {};
            self.status = "Sponsor message hidden — will not show again (use --show-sponsor to restore)";
        }
    }

    fn handleMouseClick(self: *Editor, col: usize, row: usize) void {
        if (self.sponsor_row) |sr| {
            if (row == sr) {
                if (col >= self.sponsor_flaxo_start and col <= self.sponsor_flaxo_end) {
                    openUrl("https://x.com/flaxodotdev");
                    return;
                } else if (col >= self.sponsor_here_start and col <= self.sponsor_here_end) {
                    openUrl("https://rexadb.app/sponsor");
                    return;
                } else if (col >= self.sponsor_never_start and col <= self.sponsor_never_end) {
                    setSponsorHidden(self.gpa, self.path, true) catch {};
                    self.status = "Sponsor message hidden — will not show again (use --show-sponsor to restore)";
                    return;
                }
            }
        }
    }

    fn readKey(self: *Editor, scratch: *[8]u8) []const u8 {
        if (c.read(STDIN, scratch, 1) != 1) return "";
        const ch = scratch[0];
        if (ch != 0x1b) {
            return switch (ch) {
                0x7f => "backspace",
                else => scratch[0..1],
            };
        }
        // single ESC vs escape sequence: wait briefly for follow-up bytes
        var pfd = c.pollfd{ .fd = STDIN, .events = c.POLLIN, .revents = 0 };
        if (c.poll(&pfd, 1, 50) <= 0) return "esc";
        if (c.read(STDIN, scratch, 1) != 1) return "esc";
        if (scratch[0] == '[') {
            if (c.read(STDIN, scratch, 1) != 1) return "esc";
            if (scratch[0] == '<') {
                var mouse_buf: [32]u8 = undefined;
                var mlen: usize = 0;
                while (mlen < mouse_buf.len) {
                    if (c.read(STDIN, &mouse_buf[mlen], 1) != 1) break;
                    const b = mouse_buf[mlen];
                    mlen += 1;
                    if (b == 'M' or b == 'm') break;
                }
                if (mlen == 0) return "";
                const is_press = mouse_buf[mlen - 1] == 'M';
                const seq = mouse_buf[0 .. mlen - 1];
                var it = std.mem.splitSequence(u8, seq, ";");
                const cb_str = it.next() orelse return "";
                const cx_str = it.next() orelse return "";
                const cy_str = it.next() orelse return "";
                const cb = std.fmt.parseInt(usize, cb_str, 10) catch return "";
                const cx = std.fmt.parseInt(usize, cx_str, 10) catch return "";
                const cy = std.fmt.parseInt(usize, cy_str, 10) catch return "";
                // hover motion (Cb 35 for pure motion, 32-34 for drag) -> update hover state
                if (cb == 35 or (cb >= 32 and cb <= 35)) {
                    self.hover_flaxo = false;
                    self.hover_here = false;
                    self.hover_never = false;
                    if (self.sponsor_row) |sr| {
                        if (cy == sr) {
                            if (cx >= self.sponsor_flaxo_start and cx <= self.sponsor_flaxo_end) {
                                self.hover_flaxo = true;
                            } else if (cx >= self.sponsor_here_start and cx <= self.sponsor_here_end) {
                                self.hover_here = true;
                            } else if (cx >= self.sponsor_never_start and cx <= self.sponsor_never_end) {
                                self.hover_never = true;
                            }
                        }
                    }
                    return "";
                }
                if (!is_press) return "";
                // any left click (Cb 0, 32, etc. where low 2 bits 0) -> handle
                if ((cb & 3) == 0) {
                    self.handleMouseClick(cx, cy);
                }
                return "";
            }
            switch (scratch[0]) {
                'A' => return "up",
                'B' => return "down",
                'C' => return "right",
                'D' => return "left",
                'H' => return "home",
                'F' => return "end",
                '5' => {
                    _ = c.read(STDIN, scratch, 1);
                    return "pgup";
                },
                '6' => {
                    _ = c.read(STDIN, scratch, 1);
                    return "pgdn";
                },
                '3' => {
                    _ = c.read(STDIN, scratch, 1);
                    return "delete";
                },
                '1' => {
                    _ = c.read(STDIN, scratch, 1);
                    _ = c.read(STDIN, scratch, 1);
                    return "home";
                },
                '4' => {
                    _ = c.read(STDIN, scratch, 1);
                    _ = c.read(STDIN, scratch, 1);
                    return "end";
                },
                else => return "esc",
            }
        } else if (scratch[0] == 'O') {
            if (c.read(STDIN, scratch, 1) != 1) return "esc";
            switch (scratch[0]) {
                'A' => return "up",
                'B' => return "down",
                'C' => return "right",
                'D' => return "left",
                'H' => return "home",
                'F' => return "end",
                else => return "esc",
            }
        }
        return "esc";
    }

    fn loop(self: *Editor) void {
        var buf = std.ArrayList(u8).initCapacity(self.gpa, 4096) catch return;
        defer buf.deinit(self.gpa);
        var scratch: [8]u8 = undefined;
        while (!self.done) {
            buf.clearRetainingCapacity();
            self.draw(&buf) catch continue;
            _ = c.write(STDOUT, buf.items.ptr, buf.items.len);
            const key = self.readKey(&scratch);
            if (self.mode == .edit) {
                self.handleEditKey(key);
            } else {
                self.handleBrowseKey(key);
            }
        }
    }

    fn apply(self: *Editor) !void {
        var seen = std.StringHashMap(void).init(self.gpa);
        defer seen.deinit();
        var dupes = std.ArrayList([]const u8).initCapacity(self.gpa, 0) catch return;
        defer {
            for (dupes.items) |d| self.gpa.free(d);
            dupes.deinit(self.gpa);
        }
        var newList = try AliasList.initCapacity(self.gpa, self.rows.items.len);
        defer freeAliases(self.gpa, &newList);

        for (self.rows.items) |a| {
            if (!a.enabled) continue;
            const k = std.mem.trim(u8, a.key, " \t");
            const v = std.mem.trim(u8, a.value, " \t");
            if (k.len == 0 or v.len == 0) continue;
            if (seen.contains(k)) {
                dupes.append(self.gpa, self.gpa.dupe(u8, k) catch continue) catch {};
            } else {
                seen.put(k, {}) catch {};
            }
            try newList.append(self.gpa, .{ .enabled = true, .key = try self.gpa.dupe(u8, k), .value = try self.gpa.dupe(u8, v) });
        }
        if (dupes.items.len > 0) {
            std.mem.sort([]const u8, dupes.items, {}, struct {
                fn lt(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.lessThan(u8, a, b);
                }
            }.lt);
            const joined = std.mem.join(self.gpa, ", ", dupes.items) catch "";
            defer self.gpa.free(joined);
            outFmt("\x1b[31mDuplicate alias names (only last wins):\x1b[0m {s}\n", .{joined});
        }
        try writeJson(self.gpa, self.path, newList.items);
        _ = ensureHook(self.gpa, self.path) catch false;
        const hp = try hookFilePath(self.gpa, self.path);
        defer self.gpa.free(hp);
        outFmt("\x1b[32mApplied {d} aliases \u{2192} {s}\x1b[0m\n", .{ newList.items.len, self.path });
        outFmt("\x1b[2mNext shell will pick them up. Source {s} to apply now.\x1b[0m\n", .{hp});
    }

    fn run(self: *Editor) u8 {
        const stdin_is_tty = c.isatty(STDIN) == 1;
        const stdout_is_tty = c.isatty(STDOUT) == 1;
        if (!stdin_is_tty or !stdout_is_tty) {
            return self.fallback();
        }

        var old: c.termios = undefined;
        if (c.tcgetattr(STDIN, &old) != 0) return 1;
        var raw = old;
        c.cfmakeraw(&raw);
        if (c.tcsetattr(STDIN, c.TCSANOW, &raw) != 0) return 1;
        out("\x1b[?1000h\x1b[?1002h\x1b[?1003h\x1b[?1006h");
        self.done = false;
        self.result = null;
        self.loop();
        // restore cooked terminal + clear TUI before printing results
        out("\x1b[?1006l\x1b[?1003l\x1b[?1002l\x1b[?1000l");
        _ = c.tcsetattr(STDIN, c.TCSANOW, &old);
        out("\x1b[?25h\x1b[0m\x1b[2J\x1b[H");

        if (self.result) |r| {
            if (r) {
                self.apply() catch {
                    errOut("\x1b[31mapply failed\x1b[0m\n");
                    return 1;
                };
                return 0;
            }
        }
        out("\x1b[2mCancelled - no changes made.\x1b[0m\n");
        return 0;
    }

    fn readLineAlloc(self: *Editor) ?[]u8 {
        var buf = std.ArrayList(u8).initCapacity(self.gpa, 64) catch return null;
        var byte: [1]u8 = undefined;
        var saw_any = false;
        while (true) {
            const n = c.read(STDIN, &byte, 1);
            if (n != 1) break;
            saw_any = true;
            if (byte[0] == '\n') break;
            buf.append(self.gpa, byte[0]) catch {
                buf.deinit(self.gpa);
                return null;
            };
        }
        if (!saw_any and buf.items.len == 0) {
            buf.deinit(self.gpa);
            return null;
        }
        return buf.toOwnedSlice(self.gpa) catch null;
    }

    fn fallback(self: *Editor) u8 {
        out("galias - no TTY detected; textual mode.\n");
        var cur = AliasList.initCapacity(self.gpa, self.rows.items.len) catch return 1;
        defer freeAliases(self.gpa, &cur);
        dupAliases(self.gpa, self.rows.items, &cur) catch {};

        while (true) {
            out("\nCurrent aliases:\n");
            if (cur.items.len == 0) out("  (none)\n");
            for (cur.items, 0..) |a, i| {
                outFmt("  {d:2}) {s} = {s}\n", .{ i + 1, a.key, a.value });
            }
            out("  [a]dd [d]el [e]dit [r]eset [s]ave [c]ancel > ");
            const lin = self.readLineAlloc() orelse return 0;
            defer self.gpa.free(lin);
            const line = std.mem.trim(u8, lin, " \t\r\n");
            if (std.mem.eql(u8, line, "s") or std.mem.eql(u8, line, "save") or std.mem.eql(u8, line, "S")) {
                writeJson(self.gpa, self.path, cur.items) catch {
                    errOut("save failed\n");
                    return 1;
                };
                _ = ensureHook(self.gpa, self.path) catch false;
                outFmt("Applied {d} aliases.\n", .{cur.items.len});
                return 0;
            } else if (std.mem.eql(u8, line, "c") or std.mem.eql(u8, line, "cancel")) {
                out("Cancelled.\n");
                return 0;
            } else if (std.mem.eql(u8, line, "a") or std.mem.eql(u8, line, "add")) {
                out("  alias name: ");
                const k = self.readLineAlloc() orelse continue;
                defer self.gpa.free(k);
                const kt = std.mem.trim(u8, k, " \t");
                if (kt.len == 0) continue;
                out("  command: ");
                const v = self.readLineAlloc() orelse continue;
                defer self.gpa.free(v);
                const vt = std.mem.trim(u8, v, " \t");
                if (vt.len == 0) continue;
                cur.append(self.gpa, .{ .enabled = true, .key = self.gpa.dupe(u8, kt) catch continue, .value = self.gpa.dupe(u8, vt) catch continue }) catch {};
            } else if (std.mem.eql(u8, line, "d") or std.mem.eql(u8, line, "del")) {
                out("  number: ");
                const nl = self.readLineAlloc() orelse continue;
                defer self.gpa.free(nl);
                const n = std.fmt.parseInt(usize, std.mem.trim(u8, nl, " \t"), 10) catch continue;
                if (n >= 1 and n <= cur.items.len) {
                    const removed = cur.orderedRemove(n - 1);
                    self.gpa.free(removed.key);
                    self.gpa.free(removed.value);
                }
            } else if (std.mem.eql(u8, line, "e") or std.mem.eql(u8, line, "edit")) {
                out("  number: ");
                const nl = self.readLineAlloc() orelse continue;
                defer self.gpa.free(nl);
                const n = std.fmt.parseInt(usize, std.mem.trim(u8, nl, " \t"), 10) catch continue;
                if (n >= 1 and n <= cur.items.len) {
                    out("  new value: ");
                    const nv = self.readLineAlloc() orelse continue;
                    defer self.gpa.free(nv);
                    const nvt = std.mem.trim(u8, nv, " \t");
                    if (nvt.len > 0) {
                        self.gpa.free(cur.items[n - 1].value);
                        cur.items[n - 1].value = self.gpa.dupe(u8, nvt) catch continue;
                    }
                }
            } else if (std.mem.eql(u8, line, "r") or std.mem.eql(u8, line, "reset")) {
                while (cur.items.len > 0) {
                    const removed = cur.pop().?;
                    self.gpa.free(removed.key);
                    self.gpa.free(removed.value);
                }
                for (DEFAULTS) |d| {
                    cur.append(self.gpa, .{ .enabled = true, .key = self.gpa.dupe(u8, d[0]) catch &.{}, .value = self.gpa.dupe(u8, d[1]) catch &.{} }) catch {};
                }
            }
        }
    }
};

// ---------------------------------------------------------------------------
// main
// ---------------------------------------------------------------------------

fn usage() void {
    out(
        "galias - global, interactive CLI aliases (dotfiles-portable).\n" ++
            "\n" ++
            "Usage: galias [options]\n" ++
            "  (no args)         interactive editor (add / remove / edit \u{2192} Apply / Cancel)\n" ++
            "  --list            print current aliases\n" ++
            "  --emit SHELL      print alias source for sh|bash|zsh|fish|csh|posix\n" ++
            "  --install [SHELL] print loader snippet for sh|bash|zsh|fish (default sh)\n" ++
            "  --ensure-hook     regenerate cached shell hook if stale (used by loader)\n" ++
            "  --hookpath        print path to generated shell-source file\n" ++
            "  --reset           restore built-in defaults\n" ++
            "  --hide-sponsor    never show the sponsor message again\n" ++
            "  --show-sponsor    show the sponsor message again\n" ++
            "  --file PATH       use custom JSON file (also honors $GALIAS_FILE)\n" ++
            "  -h, --help        show this help\n" ++
            "\n",
    );
}

pub fn main(init: std.process.Init.Minimal) !u8 {
    const gpa = page_allocator;

    var arg_it = std.process.Args.Iterator.initAllocator(init.args, gpa) catch {
        errOut("out of memory\n");
        return 1;
    };
    var args = try std.ArrayList([]const u8).initCapacity(gpa, 8);
    defer args.deinit(gpa);
    while (arg_it.next()) |a| {
        args.append(gpa, a) catch {
            errOut("out of memory\n");
            return 1;
        };
    }

    var opt_file: ?[]const u8 = null;
    var emit: ?[]const u8 = null;
    var do_list = false;
    var do_reset = false;
    var do_ensure = false;
    var do_hookpath = false;
    var do_hide_sponsor = false;
    var do_show_sponsor = false;
    var install: ?[]const u8 = null;

    var i: usize = 1;
    while (i < args.items.len) : (i += 1) {
        const arg = args.items[i];
        if (std.mem.eql(u8, arg, "--list")) {
            do_list = true;
        } else if (std.mem.eql(u8, arg, "--reset")) {
            do_reset = true;
        } else if (std.mem.eql(u8, arg, "--ensure-hook")) {
            do_ensure = true;
        } else if (std.mem.eql(u8, arg, "--hookpath")) {
            do_hookpath = true;
        } else if (std.mem.eql(u8, arg, "--emit")) {
            if (i + 1 >= args.items.len) {
                errOut("error: --emit needs an argument\n");
                return 1;
            }
            i += 1;
            emit = args.items[i];
        } else if (std.mem.eql(u8, arg, "--install")) {
            if (i + 1 < args.items.len and args.items[i + 1][0] != '-') {
                i += 1;
                install = args.items[i];
            } else {
                install = "sh";
            }
        } else if (std.mem.eql(u8, arg, "--file")) {
            if (i + 1 >= args.items.len) {
                errOut("error: --file needs an argument\n");
                return 1;
            }
            i += 1;
            opt_file = args.items[i];
        } else if (std.mem.eql(u8, arg, "--hide-sponsor")) {
            do_hide_sponsor = true;
        } else if (std.mem.eql(u8, arg, "--show-sponsor")) {
            do_show_sponsor = true;
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            usage();
            return 0;
        } else {
            errFmt("error: unknown option: {s}\n", .{arg});
            return 1;
        }
    }

    const path = if (opt_file) |f| gpa.dupe(u8, f) catch return 1 else (aliasFilePath(gpa) catch {
        errOut("error: cannot determine config path\n");
        return 1;
    });

    if (do_hide_sponsor) {
        setSponsorHidden(gpa, path, true) catch {
            errOut("error: cannot hide sponsor message\n");
            return 1;
        };
        out("Sponsor message hidden — will not show again (use --show-sponsor to restore)\n");
        return 0;
    }
    if (do_show_sponsor) {
        setSponsorHidden(gpa, path, false) catch {
            errOut("error: cannot show sponsor message\n");
            return 1;
        };
        out("Sponsor message will be shown again\n");
        return 0;
    }

    if (do_hookpath) {
        const hp = hookFilePath(gpa, path) catch {
            errOut("error: cannot determine hook path\n");
            return 1;
        };
        defer gpa.free(hp);
        outFmt("{s}\n", .{hp});
        return 0;
    }

    if (install) |sh| {
        const src = loaderSource(gpa, sh) catch {
            errOut("error: bad shell\n");
            return 1;
        };
        defer gpa.free(src);
        out(src);
        return 0;
    }

    if (do_ensure) {
        const changed = ensureHook(gpa, path) catch false;
        return if (changed) 0 else 1;
    }

    var list = loadOrDefaults(gpa, path) catch {
        errFmt("error: cannot load aliases from {s}\n", .{path});
        return 1;
    };

    if (emit) |sh| {
        defer freeAliases(gpa, &list);
        var shname = sh;
        if (std.mem.eql(u8, sh, "posix")) shname = "sh";
        const src = emitShell(gpa, list, shname) catch {
            errOut("error: emit failed\n");
            return 1;
        };
        defer gpa.free(src);
        out(src);
        return 0;
    }

    if (do_list) {
        defer freeAliases(gpa, &list);
        var idxs = try std.ArrayList(usize).initCapacity(gpa, list.items.len);
        defer idxs.deinit(gpa);
        for (0..list.items.len) |n| {
            idxs.append(gpa, n) catch {};
        }
        std.mem.sort(usize, idxs.items, list.items, struct {
            fn lt(l: []Alias, a: usize, b: usize) bool {
                return std.mem.lessThan(u8, l[a].key, l[b].key);
            }
        }.lt);
        for (idxs.items) |n| {
            outFmt("{s:<14} {s}\n", .{ list.items[n].key, list.items[n].value });
        }
        return 0;
    }

    if (do_reset) {
        defer freeAliases(gpa, &list);
        var nl = try AliasList.initCapacity(gpa, DEFAULTS.len);
        defer freeAliases(gpa, &nl);
        for (DEFAULTS) |d| {
            nl.append(gpa, .{ .enabled = true, .key = gpa.dupe(u8, d[0]) catch &.{}, .value = gpa.dupe(u8, d[1]) catch &.{} }) catch {};
        }
        writeJson(gpa, path, nl.items) catch {
            errOut("error: write failed\n");
            return 1;
        };
        _ = ensureHook(gpa, path) catch false;
        out("Reset to defaults.\n");
        return 0;
    }

    var ed = Editor{
        .gpa = gpa,
        .path = @constCast(path),
        .rows = list,
    };
    const rc = ed.run();
    freeAliases(gpa, &ed.rows);
    return rc;
}

test "emit sh" {
    const gpa = std.testing.allocator;
    var list = try AliasList.initCapacity(gpa, 1);
    defer freeAliases(gpa, &list);
    try list.append(gpa, .{ .enabled = true, .key = try gpa.dupe(u8, "gst"), .value = try gpa.dupe(u8, "git status") });
    const result = try emitShell(gpa, list, "sh");
    defer gpa.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, "alias gst='git status'") != null);
}
