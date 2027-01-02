//! Remove terminal queries from program output before it goes to clients.
//!
//! den's emulator answers every question a program asks its terminal
//! (cursor position, device attributes, colors, modes, sizes). Clients get
//! the program's output to draw it, and a client's own terminal would
//! answer the same questions again; the program would then read the second
//! answer as typed text. So the questions are cut out of what clients get.
//!
//! The filter is streaming: a sequence split across two reads is held back
//! until it is complete. Anything that is not a known query passes through
//! unchanged, byte for byte. One OSC can ask for some colors and set others;
//! then only the questions are cut out.

const std = @import("std");

const ESC = 0x1b;
const BEL = 0x07;
const ENQ = 0x05;
const CAN = 0x18;
const SUB = 0x1a;
const DEL = 0x7f;

/// The longest sequence looked at; a longer one is passed through (an OSC
/// 52 clipboard write can be megabytes). One OSC 4 or 21 can ask for or set
/// the whole palette, which takes up to about 7000 bytes.
const max_held = 8 * 1024;

pub const Filter = struct {
    state: State = .ground,
    /// The sequence seen so far, while it may still turn out to be a query.
    held: [max_held]u8 = undefined,
    held_len: usize = 0,
    /// The string in progress is an OSC: BEL ends it too.
    osc: bool = false,
    /// What was passed on last is an unfinished sequence, aborted by the
    /// one in `held`. If that is cut out, something must still abort it.
    unfinished: bool = false,

    const State = enum {
        ground,
        /// After ESC.
        escape,
        /// After ESC and a byte that takes another, such as ESC ( B.
        escape_charset,
        csi,
        /// OSC, DCS or APC: up to BEL or ESC \.
        string,
        /// Inside a string that is already known not to be a query.
        string_pass,
        /// A query string just ended with ESC; drop the backslash of its ST.
        query_end,
    };

    /// Append `data` minus any queries to `out`.
    pub fn feed(f: *Filter, gpa: std.mem.Allocator, data: []const u8, out: *std.ArrayList(u8)) !void {
        try out.ensureUnusedCapacity(gpa, f.held_len + data.len);
        var i: usize = 0;
        while (i < data.len) : (i += 1) {
            if (f.state == .ground) {
                // Most output is text: copy it up to the next sequence.
                const end = std.mem.indexOfAnyPos(u8, data, i, &.{ ESC, ENQ }) orelse data.len;
                try out.appendSlice(gpa, data[i..end]);
                i = end;
                if (i == data.len) break;
            }
            try f.byte(gpa, data[i], out);
        }
    }

    fn byte(f: *Filter, gpa: std.mem.Allocator, b: u8, out: *std.ArrayList(u8)) std.mem.Allocator.Error!void {
        switch (f.state) {
            .ground => switch (b) {
                ESC => f.start(b),
                ENQ => {}, // answerback request
                else => try out.append(gpa, b),
            },
            .escape => switch (b) {
                ESC => {
                    try f.emit(gpa, out);
                    f.start(b);
                    f.unfinished = true;
                },
                '[' => try f.hold(b, .csi, gpa, out),
                ']', 'P', '_' => {
                    f.osc = b == ']';
                    try f.hold(b, .string, gpa, out);
                },
                ' '...'/' => try f.hold(b, .escape_charset, gpa, out),
                else => if (isControl(b)) try f.control(b, gpa, out) else {
                    try f.hold(b, .ground, gpa, out);
                    try f.emit(gpa, out);
                },
            },
            .escape_charset => {
                if (b == ESC) {
                    try f.emit(gpa, out);
                    f.start(b);
                    f.unfinished = true;
                    return;
                }
                if (isControl(b)) return f.control(b, gpa, out);
                try f.hold(b, .escape_charset, gpa, out);
                if (b < ' ' or b > '/') {
                    try f.emit(gpa, out);
                    f.reset();
                }
            },
            .csi => {
                if (b == ESC or b == CAN or b == SUB) {
                    // Sequence aborted: pass it on, then handle this byte.
                    try f.emit(gpa, out);
                    f.reset();
                    try f.byte(gpa, b, out);
                    f.unfinished = b == ESC;
                    return;
                }
                if (isControl(b)) return f.control(b, gpa, out);
                try f.hold(b, .csi, gpa, out);
                if (f.state == .csi and b >= 0x40 and b <= 0x7e) {
                    if (isCsiQuery(f.held[2..f.held_len])) try f.cut(gpa, out) else try f.emit(gpa, out);
                    f.reset();
                }
            },
            .string => switch (b) {
                BEL => {
                    if (!f.osc) return f.hold(b, .string, gpa, out);
                    if (try f.endString("\x07", gpa, out)) try out.append(gpa, b) else try f.cut(gpa, out);
                    f.reset();
                },
                // ESC \ ends the string; ESC and anything else aborts it.
                // Either way the string ends here.
                ESC => if (try f.endString("\x1b\\", gpa, out)) {
                    f.start(b);
                    f.unfinished = true;
                } else {
                    try f.cut(gpa, out);
                    f.reset();
                    f.state = .query_end;
                },
                CAN, SUB => {
                    // Aborted. den's emulator still answers a DCS, but
                    // ignores an OSC, sets included.
                    if (!f.osc and isStringQuery(f.held[1..f.held_len])) try f.cut(gpa, out) else try f.emit(gpa, out);
                    try out.append(gpa, b);
                    f.reset();
                },
                else => try f.hold(b, .string, gpa, out),
            },
            .query_end => {
                f.state = .ground;
                if (b == '\\') return;
                f.start(ESC);
                try f.byte(gpa, b, out);
            },
            .string_pass => switch (b) {
                BEL, CAN, SUB => {
                    try out.append(gpa, b);
                    if (b != BEL or f.osc) f.reset();
                },
                ESC => {
                    f.start(b);
                    f.unfinished = true;
                },
                else => try out.append(gpa, b),
            },
        }
    }

    /// The held string is complete: pass on what of it is not a query.
    /// `end` is how it ends. Returns whether anything was passed on, which
    /// then still needs its end.
    fn endString(f: *Filter, end: []const u8, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !bool {
        var body: []const u8 = f.held[1..f.held_len];
        // Terminals ignore control characters inside an OSC.
        var buf: [max_held]u8 = undefined;
        if (f.osc) {
            var n: usize = 0;
            for (body) |b| if (b >= ' ') {
                buf[n] = b;
                n += 1;
            };
            body = buf[0..n];
        }
        if (!isStringQuery(body)) {
            try f.emit(gpa, out);
            return true;
        }
        return body[0] == ']' and try keepSets(body[1..], end, gpa, out);
    }

    fn start(f: *Filter, b: u8) void {
        f.held[0] = b;
        f.held_len = 1;
        f.unfinished = false;
        f.state = .escape;
    }

    /// Keep `b` while the sequence may be a query. Past `max_held` bytes it
    /// cannot be one: pass everything on and stop holding.
    fn hold(f: *Filter, b: u8, next: State, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        if (f.held_len < max_held) {
            f.held[f.held_len] = b;
            f.held_len += 1;
            f.state = next;
            return;
        }
        try f.emit(gpa, out);
        try out.append(gpa, b);
        f.state = if (next == .string) .string_pass else .ground;
    }

    fn emit(f: *Filter, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try out.appendSlice(gpa, f.held[0..f.held_len]);
        f.held_len = 0;
        f.unfinished = false;
    }

    /// Terminals act on a control character inside an escape sequence at
    /// once, as if it came before, so pass it on before what is held.
    fn control(f: *Filter, b: u8, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        if (b == ENQ or b == DEL) return;
        if (f.unfinished) try out.appendSlice(gpa, "\x1b\\");
        f.unfinished = false;
        try out.append(gpa, b);
        if (b == CAN or b == SUB) f.reset();
    }

    /// Drop the held sequence, a query.
    fn cut(f: *Filter, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        if (f.unfinished) try out.appendSlice(gpa, "\x1b\\");
        f.held_len = 0;
        f.unfinished = false;
    }

    fn reset(f: *Filter) void {
        f.held_len = 0;
        f.state = .ground;
    }
};

fn isControl(b: u8) bool {
    return (b < ' ' and b != ESC) or b == DEL;
}

/// `body` is everything after "ESC [", final byte included.
fn isCsiQuery(body: []const u8) bool {
    const final = body[body.len - 1];
    var prefix: u8 = 0;
    var rest = body[0 .. body.len - 1];
    if (rest.len > 0 and rest[0] >= 0x3c and rest[0] <= 0x3f) {
        prefix = rest[0];
        rest = rest[1..];
    }
    // Intermediate bytes (0x20-0x2f) sit between the parameters and the final.
    var inter: u8 = 0;
    var params = rest;
    if (params.len > 0 and params[params.len - 1] >= 0x20 and params[params.len - 1] <= 0x2f) {
        inter = params[params.len - 1];
        params = params[0 .. params.len - 1];
    }
    return switch (final) {
        'n' => inter == 0, // DSR: status, cursor position, color scheme
        'c' => inter == 0, // DA1, DA2 (>), DA3 (=)
        'p' => inter == '$', // DECRQM
        'y' => inter == '*', // DECRQCRA
        'q' => prefix == '>' and inter == 0, // XTVERSION; CSI SP q is the cursor style
        'u' => prefix == '?' and inter == 0, // kitty keyboard flags
        'm' => prefix == '?' and inter == 0, // XTQMODKEYS
        't' => prefix == 0 and inter == 0 and windowReport(params),
        else => false,
    };
}

/// XTWINOPS reports; the others in that family resize or move the window
/// or push and pop the title.
fn windowReport(params: []const u8) bool {
    const end = std.mem.indexOfScalar(u8, params, ';') orelse params.len;
    const n = std.fmt.parseInt(u8, params[0..end], 10) catch return false;
    return switch (n) {
        11, 13, 14, 15, 16, 18, 19, 20, 21 => true,
        else => false,
    };
}

/// `body` is everything after ESC: "]...", "P..." or "_...".
fn isStringQuery(body: []const u8) bool {
    if (body.len < 2) return false;
    const s = body[1..];
    switch (body[0]) {
        // OSC 4/5 palette, 10-19 dynamic colors, 21 kitty colors, 52
        // clipboard, 7501 program status: "?" asks.
        ']' => {
            var it = std.mem.splitScalar(u8, s, ';');
            const ps = std.fmt.parseInt(u16, it.first(), 10) catch return false;
            switch (ps) {
                4, 5, 10...19, 52, 7501 => while (it.next()) |field| {
                    if (isAsk(field)) return true;
                },
                21 => while (it.next()) |field| {
                    if (isKittyColorQuery(field)) return true;
                },
                else => {},
            }
            return false;
        },
        // DECRQSS and XTGETTCAP.
        'P' => {
            const t = std.mem.trimStart(u8, s, "0123456789;");
            return std.mem.startsWith(u8, t, "$q") or std.mem.startsWith(u8, t, "+q");
        },
        // Kitty graphics support query: APC G a=q,... ;
        '_' => {
            if (s.len == 0 or s[0] != 'G') return false;
            const keys = s[1 .. std.mem.indexOfScalar(u8, s, ';') orelse s.len];
            var it = std.mem.splitScalar(u8, keys, ',');
            while (it.next()) |kv| if (std.mem.eql(u8, kv, "a=q")) return true;
            return false;
        },
        else => return false,
    }
}

fn isAsk(field: []const u8) bool {
    return std.mem.eql(u8, field, "?");
}

/// `field` is one "key=value" of an OSC 21. Spaces around the value don't
/// count, as in den's emulator.
fn isKittyColorQuery(field: []const u8) bool {
    const eq = std.mem.indexOfScalar(u8, field, '=') orelse return false;
    return isAsk(std.mem.trim(u8, field[eq + 1 ..], " "));
}

/// `osc` is an OSC (without "ESC ]" and its end) with a query in it. Append
/// what else it does to `out`, without the last end. Returns false if it
/// only asks. Empty fields are skipped, as in den's emulator.
fn keepSets(osc: []const u8, end: []const u8, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !bool {
    var it = std.mem.tokenizeScalar(u8, osc, ';');
    const ps = it.next() orelse return false;
    const n = std.fmt.parseInt(u16, ps, 10) catch return false;
    var kept = false;
    switch (n) {
        // Pairs of color number and value.
        4, 5 => while (it.next()) |color| {
            const value = it.next() orelse break;
            if (isAsk(value)) {
                // Terminals stop at the first bad pair; so must the rest.
                _ = std.fmt.parseInt(u9, color, 10) catch break;
                continue;
            }
            if (!kept) try out.print(gpa, "\x1b]{s}", .{ps});
            try out.print(gpa, ";{s};{s}", .{ color, value });
            kept = true;
        },
        // Values for color n, n+1 and so on: a value after a query needs
        // its own OSC to keep its number.
        10...19 => {
            var color = n;
            var next: ?u16 = null; // the color one more field would set
            while (it.next()) |value| : (color += 1) {
                if (isAsk(value) or color > 19) continue;
                if (next != color) {
                    if (kept) try out.appendSlice(gpa, end);
                    try out.print(gpa, "\x1b]{d}", .{color});
                }
                try out.print(gpa, ";{s}", .{value});
                next = color + 1;
                kept = true;
            }
        },
        21 => while (it.next()) |field| {
            if (isKittyColorQuery(field)) continue;
            if (!kept) try out.print(gpa, "\x1b]{s}", .{ps});
            try out.print(gpa, ";{s}", .{field});
            kept = true;
        },
        else => {}, // one question, nothing to keep
    }
    return kept;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;
const vt = @import("ghostty-vt");

fn filterAll(chunks: []const []const u8) ![]u8 {
    var f: Filter = .{};
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    for (chunks) |c| try f.feed(testing.allocator, c, &out);
    return out.toOwnedSlice(testing.allocator);
}

fn expectFiltered(want: []const u8, input: []const u8) !void {
    const got = try filterAll(&.{input});
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "queries are removed" {
    try expectFiltered("ab", "a\x1b[6nb");
    try expectFiltered("ab", "a\x1b[?6nb");
    try expectFiltered("ab", "a\x1b[5n\x1b[?996nb");
    try expectFiltered("ab", "a\x1b[c\x1b[>c\x1b[=c\x1b[0cb");
    try expectFiltered("ab", "a\x1b[?2004$p\x1b[4$pb");
    try expectFiltered("ab", "a\x1b[>qb");
    try expectFiltered("ab", "a\x1b[?ub");
    try expectFiltered("ab", "a\x1b[?4mb");
    try expectFiltered("ab", "a\x1b[18t\x1b[14t\x1b[21tb");
    try expectFiltered("ab", "a\x1b]11;?\x07b");
    try expectFiltered("ab", "a\x1b]10;?\x1b\\b");
    try expectFiltered("ab", "a\x1b]4;1;?\x1b\\b");
    try expectFiltered("ab", "a\x1b]52;c;?\x07b");
    try expectFiltered("ab", "a\x1b]7501;?\x1b\\b");
    try expectFiltered("ab", "a\x1bP$qm\x1b\\b");
    try expectFiltered("ab", "a\x1bP+q544e\x1b\\b");
    try expectFiltered("ab", "a\x1b_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\b");
    try expectFiltered("ab", "a\x05b");
    try expectFiltered("a\x1b[1mb", "a\x1b[\x051mb");
    try expectFiltered("ab", "a\x1bP1;$qm\x1b\\\x1b]11;?\n\x07b");
    // A line feed inside a query still counts.
    try expectFiltered("a\nb\n", "a\x1b[6\nnb\x1b\n[6n");
}

test "kitty color queries are removed, sets and resets are kept" {
    // Only queries: nothing is left.
    try expectFiltered("ab", "a\x1b]21;foreground=?\x1b\\b");
    try expectFiltered("ab", "a\x1b]21;foreground=?;background=?;2=?\x07b");
    try expectFiltered("ab", "a\x1b]21;cursor= ? \x07b");
    // Mixed: the query may be first, in the middle or last.
    try expectFiltered("a\x1b]21;background=#102030\x1b\\b", "a\x1b]21;foreground=?;background=#102030\x1b\\b");
    try expectFiltered("a\x1b]21;background=#102030\x07b", "a\x1b]21;background=#102030;foreground=?\x07b");
    try expectFiltered("\x1b]21;1=red;cursor=;3=blue\x1b\\", "\x1b]21;1=red;2=?;cursor=;4=?;3=blue\x1b\\");
    // The next sequence starts fresh.
    try expectFiltered("\x1b]21;1=red\x07x", "\x1b]21;1=red\x07\x1b]21;1=?\x07x");
    // Aborted by another sequence.
    try expectFiltered("\x1b[31mx", "\x1b]21;1=?\x1b[31mx");
    try expectFiltered("\x1b]21;1=red\x1b[31mx", "\x1b]21;1=red;2=?\x1b[31mx");
}

test "palette and dynamic color queries are removed, sets are kept" {
    // OSC 4 and 5: pairs.
    try expectFiltered("\x1b]4;1;red\x07", "\x1b]4;1;red;2;?\x07");
    try expectFiltered("\x1b]4;1;red;3;blue\x1b\\x", "\x1b]4;0;?;1;red;2;?;3;blue\x1b\\x");
    try expectFiltered("\x1b]5;0;red\x07", "\x1b]5;1;?;0;red\x07");
    try expectFiltered("", "\x1b]4;0;?;1;?\x07");
    // OSC 10-19: each value is for the next color.
    try expectFiltered("\x1b]10;red\x07", "\x1b]10;red;?\x07");
    try expectFiltered("\x1b]11;red\x1b\\x", "\x1b]10;?;red\x1b\\x");
    try expectFiltered("\x1b]10;red\x1b\\\x1b]12;blue\x1b\\", "\x1b]10;red;?;blue\x1b\\");
    try expectFiltered("\x1b]11;red;blue\x07", "\x1b]10;?;red;blue;?\x07");
    try expectFiltered("", "\x1b]10;?;?\x07");
    try expectFiltered("", "\x1b]19;?;red\x07"); // there is no color 20
}

test "long queries are removed" {
    const a = testing.allocator;
    var in: std.ArrayList(u8) = .empty;
    defer in.deinit(a);
    // Every palette color at once.
    try in.appendSlice(a, "\x1b]21");
    for (0..256) |i| try in.print(a, ";{d}=?", .{i});
    try in.appendSlice(a, "\x1b\\");
    try expectFiltered("", in.items);

    // The same with OSC 4, and one that sets all but the last.
    in.clearRetainingCapacity();
    try in.appendSlice(a, "\x1b]4");
    for (0..256) |i| try in.print(a, ";{d};?", .{i});
    try in.appendSlice(a, "\x07");
    try expectFiltered("", in.items);

    in.clearRetainingCapacity();
    try in.appendSlice(a, "\x1b]4");
    for (0..255) |i| try in.print(a, ";{d};rgb:ffff/ffff/ffff", .{i});
    const sets = in.items.len;
    try in.appendSlice(a, ";255;?\x07");
    const want = try std.mem.concat(a, u8, &.{ in.items[0..sets], "\x07" });
    defer a.free(want);
    try expectFiltered(want, in.items);

    // Other queries longer than a few words.
    const long: [200]u8 = @splat('A');
    try expectFiltered("", "\x1bP+q" ++ long ++ "\x1b\\\x1b_Gi=1,a=q;" ++ long ++ "\x1b\\");
}

test "everything else passes through unchanged" {
    const keep = [_][]const u8{
        "plain text \r\n",
        "\x1b[31mred\x1b[0m",
        "\x1b[2 q", // cursor style
        "\x1b[>4;1m", // XTMODKEYS set
        "\x1b[>1u\x1b[<u", // kitty keyboard push / pop
        "\x1b[22;0t\x1b[23;0t\x1b[8;24;80t", // title stack, resize
        "\x1b]11;#102030\x07", // set background
        "\x1b]21;foreground=#102030;cursor=;2=rgb:1/2/3\x1b\\", // kitty colors: set, reset
        "\x1b]21;cursor\x07\x1b]21;\x07\x1b]21\x07\x1b]21;?\x07", // no "key=?"
        "\x1b]2;what?\x07\x1b]2;?\x1b\\", // titles, even "?"
        "\x1b]52;c;aGVsbG8=\x07", // clipboard write
        "\x1b]7501;state=done:app=x\x1b\\", // program status report
        "\x1bPq#0;2;0;0;0#0!10~\x1b\\", // sixel
        "\x1b_Ga=T,f=100;AAAA\x1b\\", // kitty graphics draw
        "\x1b(B\x1b7\x1b8\x1bM", // charset, save/restore cursor, reverse index
        "\x1b[?1049h\x1b[?1049l\x1b[H\x1b[2J",
        "caf\xc3\xa9 \xe2\x9c\x93", // UTF-8
    };
    for (keep) |k| try expectFiltered(k, k);
}

test "long strings pass through" {
    const a = testing.allocator;
    const filler = try a.alloc(u8, 3 * max_held);
    defer a.free(filler);
    @memset(filler, 'A');
    for ([_][2][]const u8{ .{ "\x1b]52;c;", "\x07after" }, .{ "\x1b]2;", "\x1b\\after" } }) |ends| {
        const big = try std.mem.concat(a, u8, &.{ ends[0], filler, ends[1] });
        defer a.free(big);
        try expectFiltered(big, big);
        // And what follows is filtered again.
        const more = try std.mem.concat(a, u8, &.{ big, "\x1b[6n" });
        defer a.free(more);
        try expectFiltered(big, more);
    }
}

test "split at every byte gives the same result" {
    const colors = "\x1b]21;1=?;2=red;3=?;4=" ++ @as([80]u8, @splat('A')) ++ ";5=?\x1b\\\x1b]21;1=?\x1b\\";
    const input = colors ++ "\x1b]10;red;?;blue\x07x\x1b[6ny\x1b]11;?\x1b\\z\x1b[31mq\x1b]2;title\x07\x1bP$qm\x1b\\\x1b[2 qw\x1b[?ue";
    const whole = try filterAll(&.{input});
    defer testing.allocator.free(whole);
    try testing.expectEqualStrings("\x1b]21;2=red;4=" ++ @as([80]u8, @splat('A')) ++ "\x1b\\\x1b]10;red\x07\x1b]12;blue\x07xyz\x1b[31mq\x1b]2;title\x07\x1b[2 qwe", whole);
    for (1..input.len) |i| {
        const split = try filterAll(&.{ input[0..i], input[i..] });
        defer testing.allocator.free(split);
        try testing.expectEqualStrings(whole, split);
    }
}

test "an aborted sequence is passed on" {
    try expectFiltered("\x1b]2;a\x18b", "\x1b]2;a\x18b\x1b[6n");
    try expectFiltered("\x18b", "\x1bP$qm\x18b");
    try expectFiltered("\x1b]11;?\x1ab", "\x1b]11;?\x1a\x1b[6nb");
    try expectFiltered("\x1b[12\x1b[31mx", "\x1b[12\x1b[31mx");
    try expectFiltered("\x1b]11\x1b[mx", "\x1b]11\x1b[mx");
    try expectFiltered("\x1b]2;a\x1b]4;1;red\x07b", "\x1b]2;a\x1b]4;1;red;2;?\x07\x1b[6nb");
    // Aborted by a query: what follows must not become part of it.
    try expectFiltered("\x1b]2;a\x1b\\b", "\x1b]2;a\x1b[6nb");
    try expectFiltered("\x1b[3\x1b\\1m", "\x1b[3\x1b[6n1m");
    try expectFiltered("\x1b(\x1b\\B", "\x1b(\x1b[6nB");
    try expectFiltered("\x1b\x1b\\c", "\x1b\x1b]11;?\x07c");
}

/// An emulator set up like den's that counts its answers.
const Emulator = struct {
    term: vt.Terminal,
    stream: vt.TerminalStream,
    var answered: usize = 0;
    var last: [256]u8 = undefined;
    var last_len: usize = 0;

    fn init(e: *Emulator) !void {
        e.term = try vt.Terminal.init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
        e.term.colors.foreground = .init(.{ .r = 1, .g = 2, .b = 3 });
        e.term.colors.background = .init(.{ .r = 4, .g = 5, .b = 6 });
        e.stream = e.term.vtStream();
        const fx = &e.stream.handler.effects;
        fx.write_pty = &answer;
        fx.device_attributes = &attributes;
        fx.color_scheme = &scheme;
        fx.size = &size;
        fx.program_status = &status;
    }

    fn deinit(e: *Emulator) void {
        e.stream.deinit();
        e.term.deinit(testing.allocator);
    }

    fn answer(_: *vt.TerminalStream.Handler, data: []const u8) void {
        answered += 1;
        last_len = @min(data.len, last.len);
        @memcpy(last[0..last_len], data[0..last_len]);
    }
    fn attributes(_: *vt.TerminalStream.Handler) vt.device_attributes.Attributes {
        return .{};
    }
    fn scheme(_: *vt.TerminalStream.Handler) ?vt.device_status.ColorScheme {
        return .dark;
    }
    fn size(_: *vt.TerminalStream.Handler) ?vt.size_report.Size {
        return .{ .rows = 24, .columns = 80, .cell_width = 9, .cell_height = 18 };
    }
    fn status(_: *vt.TerminalStream.Handler, _: vt.osc.program_status.Report) void {}
};

// The emulator is the reference for what is a query: it must find nothing to
// answer in filtered output, and still see every color the program set.
test "the emulator answers nothing in filtered output" {
    const a = testing.allocator;
    // Random input makes the emulator log a lot of warnings.
    const level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = level;
    const pieces = [_][]const u8{
        "\x1b]",   "\x1b[",  "\x1bP",    "\x1b_G",  "\x1b\\",  "\x07",     "\x1b",        "\x18", "\x05",
        "4;",      "5;",     "10;",      "11;",     "21;",     "52;c;",    "7501;",       ";",    "?",
        "1;",      "red",    "?;",       "#102030", "fg=",     "2=?",      "background=", "=?",   "a=q,i=1,s=1,v=1,f=24;AAAA",
        "\x1b[6n", "\x1b[c", "\x1b[>q",  "?2026$p", "18t",     "+q544e",   "$qm",         "?u",   "xyz",
        "\n",      "\x1b(",  "\x1a",     "\x1b[5n", "\x1b]2;", "\x1b[16t", "?996n",       "$p",   ">",
        "\x1b]4;", "1",      "\x1b]10;",
    };
    var prng: std.Random.DefaultPrng = .init(21);
    const rand = prng.random();
    var in: std.ArrayList(u8) = .empty;
    defer in.deinit(a);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var asked: usize = 0;
    for (0..1000) |round| {
        in.clearRetainingCapacity();
        out.clearRetainingCapacity();
        // Odd rounds: well-formed color requests. Even ones: anything.
        const colors = round % 2 == 1;
        for (0..rand.intRangeAtMost(usize, 1, 12)) |_| {
            if (!colors) {
                try in.appendSlice(a, pieces[rand.uintLessThan(usize, pieces.len)]);
                continue;
            }
            const values = [_][]const u8{ "?", "red", "#102030", "rgb:12/34/56" };
            const kind = rand.uintLessThan(u8, 3);
            switch (kind) {
                0 => try in.appendSlice(a, "\x1b]4"),
                1 => try in.print(a, "\x1b]{d}", .{rand.intRangeAtMost(u8, 10, 19)}),
                else => try in.appendSlice(a, "\x1b]21"),
            }
            for (0..rand.intRangeAtMost(usize, 1, 6)) |_| {
                const value = values[rand.uintLessThan(usize, values.len)];
                const n = rand.int(u8);
                switch (kind) {
                    0 => try in.print(a, ";{d};{s}", .{ n, value }),
                    1 => try in.print(a, ";{s}", .{value}),
                    else => switch (n % 4) {
                        0 => try in.print(a, ";foreground={s}", .{value}),
                        1 => try in.print(a, ";cursor={s}", .{value}),
                        else => try in.print(a, ";{d}={s}", .{ n, value }),
                    },
                }
            }
            try in.appendSlice(a, if (rand.boolean()) "\x07" else "\x1b\\");
        }

        var f: Filter = .{};
        const cut = rand.uintAtMost(usize, in.items.len);
        try f.feed(a, in.items[0..cut], &out);
        try f.feed(a, in.items[cut..], &out);

        var den: Emulator = undefined;
        try den.init();
        defer den.deinit();
        Emulator.answered = 0;
        den.stream.nextSlice(in.items);
        asked += Emulator.answered;

        var client: Emulator = undefined;
        try client.init();
        defer client.deinit();
        Emulator.answered = 0;
        client.stream.nextSlice(out.items);

        errdefer std.debug.print("in:  {f}\nout: {f}\nanswer: {f}\n", .{
            std.ascii.hexEscape(in.items, .lower),                            std.ascii.hexEscape(out.items, .lower),
            std.ascii.hexEscape(Emulator.last[0..Emulator.last_len], .lower),
        });
        try testing.expectEqual(0, Emulator.answered);
        if (!colors) continue;
        try testing.expectEqual(den.term.colors.foreground.override, client.term.colors.foreground.override);
        try testing.expectEqual(den.term.colors.background.override, client.term.colors.background.override);
        try testing.expectEqual(den.term.colors.cursor.override, client.term.colors.cursor.override);
        try testing.expectEqualSlices(vt.color.RGB, &den.term.colors.palette.current, &client.term.colors.palette.current);
    }
    try testing.expect(asked > 0);
}
