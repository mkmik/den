//! Program status records (OSC 7501,
//! https://www.superlogical.com/rex/docs/build/program-status).
//!
//! A program tells its terminal what it is doing: idle, working, done,
//! blocked on the user, or failed. den is the terminal of its program, so
//! den keeps the records and shows them in `status.programStatus`. Whoever
//! reads the Den's status (den get, dennet, dense) sees them, whether or
//! not a client is attached. libghostty parses and checks the reports;
//! this file keeps the records and drops them when the spec says to.

const std = @import("std");
const vt = @import("ghostty-vt");

const ps = vt.osc.program_status;
pub const State = ps.State;
pub const Kind = ps.Kind;

/// One record, as status shows it. `title` and `msg` are decoded text.
pub const Record = struct {
    /// Absent for the root record, the program itself.
    id: ?[]const u8 = null,
    state: State,
    /// Only with `blocked`: what the program needs from the user.
    kind: ?Kind = null,
    /// 0-100, only with `working` or `blocked`; absent means unknown.
    progress: ?u8 = null,
    /// A name for machines (claude-code, cargo), not a label.
    app: ?[]const u8 = null,
    title: ?[]const u8 = null,
    msg: ?[]const u8 = null,

    fn free(r: Record, gpa: std.mem.Allocator) void {
        for ([_]?[]const u8{ r.id, r.app, r.title, r.msg }) |s| if (s) |v| gpa.free(v);
    }

    fn dupe(r: Record, gpa: std.mem.Allocator) !Record {
        var out: Record = .{ .state = r.state, .kind = r.kind, .progress = r.progress };
        errdefer out.free(gpa);
        inline for (.{ "id", "app", "title", "msg" }) |f|
            if (@field(r, f)) |v| {
                @field(out, f) = try gpa.dupe(u8, v);
            };
        return out;
    }
};

/// The spec lets a terminal keep as few as 64; status stays small.
pub const max_records = 64;

pub const Records = struct {
    /// Least recently updated first. Owns every string.
    items: std.ArrayList(Record) = .empty,

    pub fn deinit(rs: *Records, gpa: std.mem.Allocator) void {
        for (rs.items.items) |r| r.free(gpa);
        rs.items.deinit(gpa);
    }

    /// Apply a report: it replaces its record whole, or `clear` removes
    /// the record and everything below it (everything, without an id).
    pub fn report(rs: *Records, gpa: std.mem.Allocator, rep: ps.Report) !void {
        const id = rep.readOption(.id);
        if (rep.state == .clear) {
            var i: usize = 0;
            while (i < rs.items.items.len) {
                const r = rs.items.items[i];
                if (id == null or (r.id != null and under(r.id.?, id.?))) {
                    r.free(gpa);
                    _ = rs.items.orderedRemove(i);
                } else i += 1;
            }
            return;
        }
        var title: [ps.max_title_bytes]u8 = undefined;
        var msg: [ps.max_msg_bytes]u8 = undefined;
        const rec = try (Record{
            .id = id,
            .state = rep.state,
            .kind = rep.readOption(.kind),
            .progress = rep.readOption(.progress),
            .app = rep.readOption(.app),
            .title = try text(rep, .title, &title),
            .msg = try text(rep, .msg, &msg),
        }).dupe(gpa);
        errdefer rec.free(gpa);
        try rs.put(gpa, rec);
    }

    /// Add `rec` (owned) in place of the record with its id, as the most
    /// recently updated, evicting the least recently updated over the cap.
    fn put(rs: *Records, gpa: std.mem.Allocator, rec: Record) !void {
        if (rs.find(rec.id)) |i| {
            rs.items.items[i].free(gpa);
            _ = rs.items.orderedRemove(i);
        } else if (rs.items.items.len == max_records) {
            rs.items.items[0].free(gpa);
            _ = rs.items.orderedRemove(0);
        }
        try rs.items.append(gpa, rec);
    }

    /// The states whose records go when the program exits or a new shell
    /// prompt starts: the spec drops working and blocked, and lets idle go
    /// too, as Rex does, since nothing is left at rest.
    pub const over: []const State = &.{ .working, .blocked, .idle };

    /// Remove the records in any of `states`: `over` when the program
    /// exits or a new shell prompt starts; `done` and `error` once the user
    /// is back and types.
    pub fn drop(rs: *Records, gpa: std.mem.Allocator, states: []const State) void {
        var i: usize = 0;
        while (i < rs.items.items.len) {
            const r = rs.items.items[i];
            if (std.mem.indexOfScalar(State, states, r.state) != null) {
                r.free(gpa);
                _ = rs.items.orderedRemove(i);
            } else i += 1;
        }
    }

    /// Take records carried over by `den upgrade`.
    pub fn restore(rs: *Records, gpa: std.mem.Allocator, recs: []const Record) !void {
        for (recs) |r| {
            const owned = try r.dupe(gpa);
            errdefer owned.free(gpa);
            try rs.put(gpa, owned);
        }
    }

    /// The records for status, with `app` filled in from the nearest
    /// ancestor that has one, as the spec says. Allocated with `a`; the
    /// strings are shared with `rs`.
    pub fn view(rs: *const Records, a: std.mem.Allocator) ![]Record {
        const out = try a.dupe(Record, rs.items.items);
        for (out) |*r| if (r.app == null) {
            r.app = rs.inheritedApp(r.id);
        };
        return out;
    }

    fn inheritedApp(rs: *const Records, id: ?[]const u8) ?[]const u8 {
        var cur = id orelse return null;
        while (true) {
            const parent: ?[]const u8 = if (std.mem.lastIndexOfScalar(u8, cur, '/')) |i| cur[0..i] else null;
            if (rs.find(parent)) |i| if (rs.items.items[i].app) |app| return app;
            cur = parent orelse return null;
        }
    }

    fn find(rs: *const Records, id: ?[]const u8) ?usize {
        for (rs.items.items, 0..) |r, i| {
            if (r.id == null and id == null) return i;
            if (r.id != null and id != null and std.mem.eql(u8, r.id.?, id.?)) return i;
        }
        return null;
    }
};

/// Whether `id` is `top` or below it.
fn under(id: []const u8, top: []const u8) bool {
    return std.mem.startsWith(u8, id, top) and (id.len == top.len or id[top.len] == '/');
}

/// The decoded text of `title` or `msg`, in `buf`; null if absent.
fn text(rep: ps.Report, comptime opt: ps.Option, buf: []u8) !?[]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    try rep.writeText(opt, &w);
    return if (w.end == 0) null else w.buffered();
}

const testing = std.testing;

/// Feed `seqs` through a terminal stream into `rs`.
fn feed(rs: *Records, seqs: []const u8) !void {
    var term: vt.Terminal = try .init(testing.io, testing.allocator, .{ .cols = 20, .rows = 5 });
    defer term.deinit(testing.allocator);
    var stream = term.vtStream();
    defer stream.deinit();
    const S = struct {
        var target: *Records = undefined;
        fn cb(_: *vt.TerminalStream.Handler, rep: ps.Report) void {
            target.report(testing.allocator, rep) catch unreachable;
        }
    };
    S.target = rs;
    stream.handler.effects.program_status = &S.cb;
    stream.nextSlice(seqs);
}

fn json(rs: *const Records) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    return std.json.Stringify.valueAlloc(testing.allocator, try rs.view(arena.allocator()), .{ .emit_null_optional_fields = false });
}

fn expectJson(rs: *const Records, want: []const u8) !void {
    const got = try json(rs);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "reports replace their record; app is inherited; clear removes subtrees" {
    var rs: Records = .{};
    defer rs.deinit(testing.allocator);
    try expectJson(&rs, "[]");
    // msg "Apply?", title "US"
    try feed(&rs, "\x1b]7501;state=working:app=tf:progress=10\x1b\\" ++
        "\x1b]7501;state=blocked:kind=permission:app=tf:msg=QXBwbHk/\x07" ++
        "\x1b]7501;state=working:id=us:title=VVM=:progress=40\x1b\\" ++
        "\x1b]7501;state=done:id=us/east\x1b\\");
    try expectJson(&rs,
        \\[{"state":"blocked","kind":"permission","app":"tf","msg":"Apply?"},{"id":"us","state":"working","progress":40,"app":"tf","title":"US"},{"id":"us/east","state":"done","app":"tf"}]
    );
    try feed(&rs, "\x1b]7501;state=clear:id=us\x1b\\");
    try expectJson(&rs,
        \\[{"state":"blocked","kind":"permission","app":"tf","msg":"Apply?"}]
    );
    // Clear without an id removes everything.
    try feed(&rs, "\x1b]7501;state=idle:id=x\x1b\\\x1b]7501;state=clear\x1b\\");
    try expectJson(&rs, "[]");
}

test "a full reset clears; drop removes states; the oldest goes over the cap" {
    var rs: Records = .{};
    defer rs.deinit(testing.allocator);
    try feed(&rs, "\x1b]7501;state=done:id=a\x1b\\\x1bc");
    try expectJson(&rs, "[]");

    try feed(&rs, "\x1b]7501;state=done:id=a\x1b\\\x1b]7501;state=working:id=b\x1b\\" ++
        "\x1b]7501;state=error:id=c\x1b\\\x1b]7501;state=blocked:id=d\x1b\\" ++
        "\x1b]7501;state=idle:id=e\x1b\\");
    rs.drop(testing.allocator, Records.over);
    try expectJson(&rs,
        \\[{"id":"a","state":"done"},{"id":"c","state":"error"}]
    );
    rs.drop(testing.allocator, &.{ .done, .@"error" });
    try expectJson(&rs, "[]");

    var seqs: std.ArrayList(u8) = .empty;
    defer seqs.deinit(testing.allocator);
    for (0..max_records + 1) |i| try seqs.print(testing.allocator, "\x1b]7501;state=idle:id=r{d}\x1b\\", .{i});
    try feed(&rs, seqs.items);
    try testing.expectEqual(max_records, rs.items.items.len);
    try testing.expectEqualStrings("r1", rs.items.items[0].id.?);
}
