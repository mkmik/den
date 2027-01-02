//! Snapshot encoding, version 1: the terminal's state as VT escape sequences
//! that any terminal can play back.
//!
//! Order matters. The main screen (its scrollback, then its visible rows and
//! cursor) is always drawn first. If the alternate screen is active, the
//! snapshot then switches into it and draws it. A client that later sees the
//! program leave the alternate screen gets the main screen back intact.
//! zmx only drew the active screen, so the main screen was lost (zmx#297).

const std = @import("std");
const vt = @import("ghostty-vt");

const Terminal = vt.Terminal;
const Screen = vt.Screen;
const Writer = std.Io.Writer;

/// Modes that enter the alternate screen, in the order we prefer to replay
/// them. We emit the switch ourselves, at the right point in the stream.
const alt_modes = [_]vt.modes.Mode{
    .alt_screen_save_cursor_clear_enter, // 1049
    .alt_screen, // 1047
    .alt_screen_legacy, // 47
};
/// alt_modes, then synchronized output, which only clients must not see.
const masked_modes = alt_modes ++ [_]vt.modes.Mode{.synchronized_output};

/// Soft-wrapped rows go out unbroken, so the client wraps them itself and
/// rewraps them when it resizes. Broken with \r\n they would stay cut at the
/// width den had when the client attached.
/// den's own emulator needs the same after `den upgrade`, or `den logs` would
/// split the lines.
// ponytail: a line that wraps from scrollback into the viewport still gets a
// break at that edge (writeScrollback clears the viewport between them).
const unwrapped: vt.formatter.Options = .{ .emit = .vt, .unwrap = true };

/// Who plays the snapshot back.
pub const For = enum {
    /// A client's terminal: it keeps its own palette and tabstops, and
    /// must not see synchronized output (see `write`).
    client,
    /// den's own emulator after `den upgrade` (handoff.zig): everything the
    /// formatter can restore, so later snapshots are as good as before.
    handoff,
};

pub fn encode(alloc: std.mem.Allocator, term: *Terminal, for_: For) ![]u8 {
    var out: Writer.Allocating = .init(alloc);
    defer out.deinit();
    try write(&out.writer, term, for_);
    return out.toOwnedSlice();
}

pub fn write(w: *Writer, term: *Terminal, for_: For) Writer.Error!void {
    // Modes we must not replay through the formatter: synchronized output is
    // a handshake with the program's current client and would make a new
    // client defer rendering; the alternate-screen modes are emitted by hand.
    var saved: [masked_modes.len]bool = undefined;
    const masked = masked_modes[0 .. alt_modes.len + @intFromBool(for_ == .client)];
    for (masked, 0..) |m, i| {
        saved[i] = term.modes.get(m);
        term.modes.set(m, false);
    }
    defer for (masked, 0..) |m, i| term.modes.set(m, saved[i]);
    // Rows go out unwrapped (see `unwrapped`), so the terminal that plays them
    // back must wrap them. The formatter writes modes before the rows, so
    // autowrap stays on for them and goes off after, if the program set it so.
    const autowrap = term.modes.get(.wraparound);
    term.modes.set(.wraparound, true);
    defer term.modes.set(.wraparound, autowrap);

    // How many cells an emoji takes depends on this mode, so it has to come
    // before any text. Always, as the formatter leaves out a mode that has den's
    // default, which need not be the client's. Terminals without it ignore it.
    try w.print("\x1b[?2027{c}", .{@as(u8, if (term.modes.get(.grapheme_cluster)) 'h' else 'l')});
    try writeColorOverrides(w, term);

    const primary = term.screens.get(.primary).?;
    var sent: Sent = .empty;
    defer sent.deinit(primary.alloc);
    try writeScrollback(w, primary, &sent, for_);

    if (term.screens.active_key == .alternate) {
        // Main screen's visible rows and cursor, then switch. The alternate
        // screen has images of its own, so none of them are sent yet.
        try writeImages(w, primary, &sent);
        sent.clearRetainingCapacity();
        var f: vt.formatter.ScreenFormatter = .init(primary, unwrapped);
        f.content = .{ .selection = visible(primary) };
        f.extra = .all;
        try f.format(w);

        const enter: vt.modes.Mode = for (alt_modes, 0..) |m, i| {
            if (saved[i]) break m;
        } else .alt_screen_save_cursor_clear_enter;
        const tag: vt.modes.ModeTag = @bitCast(@backingInt(enter));
        try w.print("\x1b[?{d}h" ++ clear, .{tag.value});
    }

    // The active screen with all terminal-wide state (modes, margins, cursor).
    const active = term.screens.active;
    // Before the formatter: it sets modes (origin mode would skew our cursor
    // moves) and leaves the cursor where the program had it.
    try writeImages(w, active, &sent);
    var f: vt.formatter.TerminalFormatter = .init(term, unwrapped);
    f.content = .{ .selection = visible(active) };
    f.extra = .{
        .palette = for_ == .handoff,
        .modes = true,
        .scrolling_region = true,
        // Clients keep their own; the formatter homes the cursor after them.
        .tabstops = for_ == .handoff,
        .pwd = false, // the formatter's OSC 7 includes a NUL sentinel; see below
        .keyboard = true,
        .screen = .all,
    };
    try f.format(w);
    if (!autowrap) try w.writeAll("\x1b[?7l");

    if (term.getPwd()) |pwd| if (pwd.len > 0) try w.print("\x1b]7;{s}\x1b\\", .{pwd});
    if (term.getTitle()) |title| try w.print("\x1b]2;{s}\x07", .{title});
    try writeCursorStyle(w, term);
}

/// The screen as text for people: the main screen with its scrollback, then
/// the alternate screen if a program is using it. Soft-wrapped lines are
/// joined. With `color`, SGR sequences keep colors and styles; there are no
/// cursor moves or mode changes, so `cat` shows it in any terminal.
pub fn text(alloc: std.mem.Allocator, term: *vt.Terminal, color: bool) ![]u8 {
    var out: Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const w = &out.writer;
    const opts: vt.formatter.Options = .{ .emit = if (color) .vt else .plain, .unwrap = true };
    var f: vt.formatter.ScreenFormatter = .init(term.screens.get(.primary).?, opts);
    try f.format(w);
    if (term.screens.active_key == .alternate) {
        trimEnd(&out);
        if (out.written().len > 0) try w.writeByte('\n');
        f = .init(term.screens.get(.alternate).?, opts);
        try f.format(w);
    }
    // Blank rows below the last output are not history.
    trimEnd(&out);
    if (color) try w.writeAll("\x1b[0m");
    if (out.written().len > 0) try w.writeByte('\n');
    // VT output ends rows with \r\n; files and pipes want \n like plain text.
    const len = std.mem.replace(u8, out.written(), "\r\n", "\n", out.written());
    out.shrinkRetainingCapacity(out.written().len - len);
    return out.toOwnedSlice();
}

fn trimEnd(out: *Writer.Allocating) void {
    out.shrinkRetainingCapacity(std.mem.trimEnd(u8, out.written(), " \r\n").len);
}

/// Start from a clean viewport, push `screen`'s scrollback rows through it
/// into the client's own scrollback, and leave a clean viewport again.
///
/// Images can only be put on the viewport, so the rows go out in pieces: each
/// piece ends with a line that has images, and they are put there before the
/// next rows push it up.
fn writeScrollback(w: *Writer, screen: *Screen, sent: *Sent, for_: For) Writer.Error!void {
    try w.writeAll(clear);
    const pages = &screen.pages;
    const top = pages.getTopLeft(.screen);
    const active_top = pages.getTopLeft(.active);
    if (top.eql(active_top)) return;
    const rows = pages.pointFromPin(.screen, active_top).?.screen.y;

    var images = historyImages(screen, rows, for_) catch return error.WriteFailed;
    defer images.deinit(screen.alloc);

    var f: vt.formatter.ScreenFormatter = .init(screen, unwrapped);
    // Keep blank rows at the end of a piece: they are part of the layout, and
    // an image's row is often blank.
    f.opts.trim = false;
    var start = top;
    var row: u32 = 0;
    var i: usize = 0;
    while (row < rows) {
        // The last row of this piece: the end of the line with the next image,
        // as the client has to wrap a line by itself.
        var last = rows - 1;
        if (i < images.items.len) {
            var end = start.down(images.items[i].row - row).?;
            last = images.items[i].row;
            while (last + 1 < rows and end.rowAndCell().row.wrap) : (last += 1) end = end.down(1).?;
        }
        var end = start.down(last - row).?;
        end.x = @intCast(pages.cols - 1);
        f.content = .{ .selection = vt.Selection.init(start, end, false) };
        try f.format(w);

        while (i < images.items.len and images.items[i].row <= last) : (i += 1) {
            const h = images.items[i];
            // Up to its row and down again. Not ESC 7 and ESC 8: the program's
            // own ESC 8 would find that position.
            // ponytail: stops at the top of the viewport, so an image on a line
            // that wraps over more than a whole screen ends up too low.
            if (h.row < last) try w.print("\x1b[{d}A", .{last - h.row});
            try w.print("\x1b[{d}G", .{h.image.pin.x + 1});
            try putImage(w, screen, sent, h.image);
            if (h.row < last) try w.print("\x1b[{d}B", .{last - h.row});
        }
        row = last + 1;
        if (row == rows) break;
        try w.writeAll("\r\n");
        start = end.down(1).?;
        start.x = 0;
    }

    // The last history rows are still in the viewport; scroll every one of
    // them up into scrollback. That leaves the viewport blank. Erasing it
    // would also delete an image that reaches down into it from scrollback.
    for (0..pages.rows) |_| try w.writeAll("\r\n");
    try w.writeAll("\x1b[H");
}

/// The images a client already has: each is sent once, however often it is put.
const Sent = std.AutoHashMapUnmanaged(u32, void);

const ImageStorage = @FieldType(Screen, "kitty_images");

/// An image put somewhere on the screen that we can put on another one.
const Image = struct {
    key: ImageStorage.PlacementKey,
    p: ImageStorage.Placement,
    pin: vt.Pin,
    img: @FieldType(@FieldType(ImageStorage, "images").KV, "value"),
    /// The `f` key of the protocol.
    format: u8,
    data: []const u8,

    /// ponytail: null for relative (P=) and virtual (U=1) placements and for
    /// formats a program cannot send as they are (gray, from a PNG).
    fn init(screen: *Screen, e: @FieldType(ImageStorage, "placements").Entry) ?Image {
        const pin = switch (e.value_ptr.location) {
            .pin => |pin| pin.*,
            else => return null,
        };
        if (pin.garbage) return null;
        const img = screen.kitty_images.images.get(e.key_ptr.image_id) orelse return null;
        return .{
            .key = e.key_ptr.*,
            .p = e.value_ptr.*,
            .pin = pin,
            .img = img,
            .format = switch (img.format) {
                .rgb => 24,
                .rgba => 32,
                else => return null,
            },
            .data = img.data.bytes() orelse return null,
        };
    }
};

const HistoryImage = struct {
    /// Counted from the first row of the scrollback.
    row: u32,
    image: Image,

    fn above(_: void, a: HistoryImage, b: HistoryImage) bool {
        return a.row < b.row;
    }
};

/// How many bytes of images in scrollback a client gets, the newest ones: it
/// may be a phone, and it gets them again each time it attaches.
/// ponytail: counts an image again for each place it is put at.
const max_history_images = 1 << 20;

/// The images that start in the first `rows` rows (the scrollback), top first.
fn historyImages(screen: *Screen, rows: u32, for_: For) !std.ArrayList(HistoryImage) {
    var list: std.ArrayList(HistoryImage) = .empty;
    errdefer list.deinit(screen.alloc);
    var it = screen.kitty_images.placements.iterator();
    while (it.next()) |e| {
        const image = Image.init(screen, e) orelse continue;
        const pt = screen.pages.pointFromPin(.screen, image.pin) orelse continue;
        if (pt.screen.y < rows) try list.append(screen.alloc, .{ .row = pt.screen.y, .image = image });
    }
    std.mem.sort(HistoryImage, list.items, {}, HistoryImage.above);
    if (for_ == .client) {
        var bytes: usize = 0;
        var keep = list.items.len;
        while (keep > 0) : (keep -= 1) {
            bytes += list.items[keep - 1].image.data.len;
            if (bytes > max_history_images) break;
        }
        list.replaceRangeAssumeCapacity(0, keep, &.{});
    }
    return list;
}

/// Kitty graphics on the visible rows: the formatter only writes cells, so
/// images would vanish on reattach.
fn writeImages(w: *Writer, screen: *Screen, sent: *Sent) Writer.Error!void {
    var it = screen.kitty_images.placements.iterator();
    while (it.next()) |e| {
        const image = Image.init(screen, e) orelse continue;
        const pt = screen.pages.pointFromPin(.active, image.pin) orelse continue;
        try w.print("\x1b[{d};{d}H", .{ pt.active.y + 1, pt.active.x + 1 });
        try putImage(w, screen, sent, image);
    }
    // Callers expect the cursor home, where `clear` left it.
    try w.writeAll("\x1b[H");
}

/// Put an image at the cursor (a=p), after sending it if the client doesn't
/// have it yet (a=t). q=2: no replies to the client.
fn putImage(w: *Writer, screen: *Screen, sent: *Sent, image: Image) Writer.Error!void {
    const id = image.key.image_id;
    const gop = sent.getOrPut(screen.alloc, id) catch return error.WriteFailed;
    if (!gop.found_existing) {
        try w.print("\x1b_Ga=t,q=2,i={d},f={d},s={d},v={d}", .{ id, image.format, image.img.width, image.img.height });
        try writeChunked(w, image.data);
    }

    try w.print("\x1b_Ga=p,q=2,C=1,i={d}", .{id});
    const pid = image.key.placement_id;
    if (pid.tag == .external) try w.print(",p={d}", .{pid.id});
    const p = image.p;
    inline for (.{
        .{ "c", p.columns },      .{ "r", p.rows },
        .{ "X", p.x_offset },     .{ "Y", p.y_offset },
        .{ "x", p.source_x },     .{ "y", p.source_y },
        .{ "w", p.source_width }, .{ "h", p.source_height },
    }) |kv| if (kv[1] != 0) try w.print("," ++ kv[0] ++ "={d}", .{kv[1]});
    if (p.z != 0) try w.print(",z={d}", .{p.z});
    try w.writeAll("\x1b\\");
}

/// Finish an APC whose keys are already written: base64 `data` in chunks of
/// at most 4096 encoded bytes, as the protocol requires (m=1 means more).
fn writeChunked(w: *Writer, data: []const u8) Writer.Error!void {
    const enc = std.base64.standard.Encoder;
    var buf: [4096]u8 = undefined;
    var rest = data;
    var first = true;
    while (true) {
        const n = @min(rest.len, 3072);
        const more = n < rest.len;
        if (!first) try w.writeAll("\x1b_G");
        try w.print("{s}m={d};{s}\x1b\\", .{ if (first) "," else "", @intFromBool(more), enc.encode(&buf, rest[0..n]) });
        rest = rest[n..];
        first = false;
        if (!more) return;
    }
}

/// Reset style, home the cursor, erase the viewport.
const clear = "\x1b[0m\x1b[H\x1b[2J";

fn visible(screen: *Screen) ?vt.Selection {
    const pages = &screen.pages;
    const tl = pages.pin(.{ .active = .{ .x = 0, .y = 0 } }) orelse return null;
    const br = pages.pin(.{ .active = .{
        .x = @intCast(pages.cols - 1),
        .y = @intCast(pages.rows - 1),
    } }) orelse return null;
    return vt.Selection.init(tl, br, false);
}

fn writeColorOverrides(w: *Writer, term: *const Terminal) Writer.Error!void {
    const c = &term.colors;
    inline for (.{ .{ 10, c.foreground }, .{ 11, c.background }, .{ 12, c.cursor } }) |d| {
        if (d[1].override) |rgb| try w.print("\x1b]{d};rgb:{x:0>2}/{x:0>2}/{x:0>2}\x1b\\", .{ d[0], rgb.r, rgb.g, rgb.b });
    }
}

/// The formatter does not emit the cursor shape (DECSCUSR).
fn writeCursorStyle(w: *Writer, term: *Terminal) Writer.Error!void {
    if (term.cursor.is_default) return w.writeAll("\x1b[0 q");
    const blink = term.modes.get(.cursor_blinking);
    const style: u8 = switch (term.screens.active.cursor.cursor_style) {
        .block, .block_hollow => if (blink) 1 else 2,
        .underline => if (blink) 3 else 4,
        .bar => if (blink) 5 else 6,
    };
    try w.print("\x1b[{d} q", .{style});
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn newTerm(cols: u16, rows: u16, input: []const u8) !Terminal {
    var t = try Terminal.init(testing.io, testing.allocator, .{
        .cols = cols,
        .rows = rows,
        .max_scrollback_bytes = null,
        .max_scrollback_lines = 1000,
    });
    feed(&t, input);
    return t;
}

fn feed(t: *Terminal, input: []const u8) void {
    var s = t.vtStream();
    defer s.deinit();
    s.nextSlice(input);
}

/// Replay `src`'s snapshot into a fresh terminal of the same size.
fn replay(src: *Terminal) !Terminal {
    const snap = try encode(testing.allocator, src, .client);
    defer testing.allocator.free(snap);
    const p = &src.screens.active.pages;
    return newTerm(p.cols, p.rows, snap);
}

/// Everything on the active screen, scrollback included.
fn dump(t: *Terminal) ![]const u8 {
    return t.screens.active.dumpStringAlloc(testing.allocator, .{ .screen = .{} });
}

fn expectSameScreen(a: *Terminal, b: *Terminal) !void {
    const x = try dump(a);
    defer testing.allocator.free(x);
    const y = try dump(b);
    defer testing.allocator.free(y);
    try testing.expectEqualStrings(x, y);
    try testing.expectEqual(a.screens.active.cursor.x, b.screens.active.cursor.x);
    try testing.expectEqual(a.screens.active.cursor.y, b.screens.active.cursor.y);
}

const lines50 = blk: {
    var s: []const u8 = "";
    for (0..50) |i| s = s ++ std.fmt.comptimePrint("line {d}\r\n", .{i});
    break :blk s;
};

test "main screen with scrollback round-trips" {
    var src = try newTerm(40, 10, lines50 ++ "$ ");
    defer src.deinit(testing.allocator);
    var dst = try replay(&src);
    defer dst.deinit(testing.allocator);
    try expectSameScreen(&src, &dst);
}

// The zmx#297 case: detach while vim is on the alternate screen, reattach,
// quit vim. The main screen and its history must come back.
test "alternate screen keeps main screen history after exit" {
    var src = try newTerm(40, 10, lines50 ++ "$ vim\r\n" ++
        "\x1b[?1049h\x1b[2J\x1b[Hvim buffer\x1b[5;3H");
    defer src.deinit(testing.allocator);
    try testing.expectEqual(.alternate, src.screens.active_key);

    var dst = try replay(&src);
    defer dst.deinit(testing.allocator);
    try testing.expectEqual(.alternate, dst.screens.active_key);
    try expectSameScreen(&src, &dst);

    // vim quits on both.
    feed(&src, "\x1b[?1049l");
    feed(&dst, "\x1b[?1049l");
    try testing.expectEqual(.primary, dst.screens.active_key);
    try expectSameScreen(&src, &dst);

    const all = try dump(&dst);
    defer testing.allocator.free(all);
    try testing.expect(std.mem.indexOf(u8, all, "line 0\n") != null);
    try testing.expect(std.mem.indexOf(u8, all, "$ vim") != null);
    try testing.expect(std.mem.indexOf(u8, all, "vim buffer") == null);
}

test "alternate screen entered with 1047 replays as 1047" {
    var src = try newTerm(20, 5, "main\r\n\x1b[?1047halt");
    defer src.deinit(testing.allocator);
    const snap = try encode(testing.allocator, &src, .client);
    defer testing.allocator.free(snap);
    try testing.expect(std.mem.indexOf(u8, snap, "\x1b[?1047h") != null);
    try testing.expect(std.mem.indexOf(u8, snap, "\x1b[?1049h") == null);
    // The terminal's own modes are restored after encoding.
    try testing.expect(src.modes.get(.alt_screen));
}

test "synchronized output is not replayed" {
    var src = try newTerm(20, 5, "\x1b[?2004h\x1b[?2026hhi");
    defer src.deinit(testing.allocator);
    const snap = try encode(testing.allocator, &src, .client);
    defer testing.allocator.free(snap);
    try testing.expect(std.mem.indexOf(u8, snap, "\x1b[?2004h") != null);
    try testing.expect(std.mem.indexOf(u8, snap, "\x1b[?2026h") == null);
    try testing.expect(src.modes.get(.synchronized_output));
}

test "title and pwd are replayed" {
    var src = try newTerm(20, 5, "\x1b]2;my title\x07\x1b]7;file://h/tmp\x1b\\hi");
    defer src.deinit(testing.allocator);
    var dst = try replay(&src);
    defer dst.deinit(testing.allocator);
    try testing.expectEqualStrings("my title", dst.getTitle().?);
    try testing.expectEqualStrings("file://h/tmp", dst.getPwd().?);
}

test "kitty images on the visible screen are replayed" {
    // A 1x4 RGBA image, put at row 3 col 2 and stretched over 10x1 cells,
    // the way ~/bin/hr draws a rule.
    var src = try newTerm(20, 5, "a\r\nb\r\n\x1b[3;2H\x1b_Ga=T,f=32,s=1,v=4,c=10,r=1,C=1,q=2;" ++
        "AAAAAAAAAACAgID/AAAAAA==\x1b\\x");
    defer src.deinit(testing.allocator);
    try testing.expectEqual(1, src.screens.active.kitty_images.placements.count());

    var dst = try replay(&src);
    defer dst.deinit(testing.allocator);
    try expectSameScreen(&src, &dst);
    const st = &dst.screens.active.kitty_images;
    try testing.expectEqual(1, st.placements.count());
    var it = st.placements.iterator();
    const e = it.next().?;
    try testing.expectEqual(10, e.value_ptr.columns);
    try testing.expectEqual(1, e.value_ptr.rows);
    const pt = dst.screens.active.pages.pointFromPin(.active, e.value_ptr.location.pin.*).?;
    try testing.expectEqual(1, pt.active.x);
    try testing.expectEqual(2, pt.active.y);
    const img = st.images.get(e.key_ptr.image_id).?;
    try testing.expectEqualSlices(u8, src.screens.active.kitty_images.images.get(e.key_ptr.image_id).?.data.bytes().?, img.data.bytes().?);
}

/// What ~/bin/hr prints: a 1x4 image over 10x1 cells, on a line of its own.
const rule = "\x1b_Ga=T,f=32,s=1,v=4,c=10,r=1,C=1;AAAAAAAAAACAgID/AAAAAA==\x1b\\\r\n";

/// The rows of `t`'s main screen that have an image, counted from the start
/// of its scrollback, top first.
fn imageRows(t: *Terminal, buf: []u32) ![]u32 {
    const screen = t.screens.get(.primary).?;
    var n: usize = 0;
    var it = screen.kitty_images.placements.iterator();
    while (it.next()) |e| : (n += 1) buf[n] = screen.pages.pointFromPin(.screen, e.value_ptr.location.pin.*).?.screen.y;
    std.mem.sort(u32, buf[0..n], {}, std.sort.asc(u32));
    return buf[0..n];
}

test "kitty images in scrollback are replayed" {
    const wraps = "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz";
    const tall = "\x1b_Ga=T,f=32,s=1,v=4,c=10,r=4,C=1,q=2;AAAAAAAAAACAgID/AAAAAA==\x1b\\\r\n";
    const cases = [_][]const u8{
        rule ++ lines50 ++ rule ++ "\r\n\r\n" ++ rule ++ rule ++ lines50 ++ rule ++ "$ ",
        // Less scrollback than a screen, and only blank rows and images in it.
        rule ++ "\r\n" ++ rule ++ "\r\na\r\nb\r\nc\r\nd\r\n",
        // The last row of the scrollback, and one that reaches into the screen.
        lines50 ++ rule ++ "a\r\nb\r\nc\r\nd",
        lines50 ++ tall ++ "a\r\nb\r\nc\r\nd",
        // In the middle of a line that wraps, and with the main screen hidden.
        lines50 ++ wraps ++ "\x1b[2A" ++ rule ++ "\r\n\r\n" ++ lines50,
        rule ++ lines50 ++ rule ++ "$ vim\r\n\x1b[?1049h\x1b[2J\x1b[Hvim",
    };
    for (cases) |input| for ([_]For{ .client, .handoff }) |for_| {
        var src = try newTerm(20, 5, input);
        defer src.deinit(testing.allocator);
        const snap = try encode(testing.allocator, &src, for_);
        defer testing.allocator.free(snap);
        var dst = try newTerm(20, 5, snap);
        defer dst.deinit(testing.allocator);
        try expectSameScreen(&src, &dst);
        var a: [8]u32 = undefined;
        var b: [8]u32 = undefined;
        const want = try imageRows(&src, &a);
        try testing.expect(want.len > 0);
        try testing.expectEqualSlices(u32, want, try imageRows(&dst, &b));
        feed(&src, "\x1b[?1049l");
        feed(&dst, "\x1b[?1049l");
        try expectSameScreen(&src, &dst);
    };
}

test "a client gets only the newest images in scrollback" {
    // Three images of 480000 bytes: two fit.
    const data: [640_000]u8 = comptime @splat('A');
    const image = "\x1b_Ga=T,f=24,s=400,v=400,c=1,r=1,C=1;" ++ &data ++ "\x1b\\\r\n";
    var src = try newTerm(20, 5, image ++ image ++ image ++ lines50);
    defer src.deinit(testing.allocator);
    var buf: [8]u32 = undefined;
    var client = try replay(&src);
    defer client.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, &.{ 1, 2 }, try imageRows(&client, &buf));
    var den = try replayHandoff(&src);
    defer den.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, try imageRows(&den, &buf));
}

test "large images are sent in 4096-byte chunks" {
    var a: Writer.Allocating = .init(testing.allocator);
    defer a.deinit();
    const big: [7000]u8 = @splat(7);
    try writeChunked(&a.writer, &big);
    try testing.expectEqual(3, std.mem.count(u8, a.written(), "\x1b\\"));
    try testing.expect(std.mem.indexOf(u8, a.written(), "m=1;") != null);
    try testing.expect(std.mem.endsWith(u8, a.written(), "\x1b\\"));
    try testing.expectEqual(2, std.mem.count(u8, a.written(), "\x1b_Gm="));
}

test text {
    // 26 letters on a 10-column screen wrap twice; text joins them again.
    var t = try newTerm(10, 4, "abcdefghijklmnopqrstuvwxyz\r\n\x1b[31mred\x1b[0m\r\n1\r\n2\r\n3\r\n\x1b[?1049h\x1b[HVIM");
    defer t.deinit(testing.allocator);
    const plain = try text(testing.allocator, &t, false);
    defer testing.allocator.free(plain);
    try testing.expectEqualStrings("abcdefghijklmnopqrstuvwxyz\nred\n1\n2\n3\nVIM\n", plain);

    const color = try text(testing.allocator, &t, true);
    defer testing.allocator.free(color);
    try testing.expect(std.mem.indexOf(u8, color, "red") != null);
    try testing.expect(std.mem.indexOf(u8, color, "\x1b[") != null);
    try testing.expect(std.mem.endsWith(u8, color, "\x1b[0m\n"));
    try testing.expect(std.mem.indexOf(u8, color, "\r") == null);
}

// A client that attaches while small (a window not laid out yet, or a small
// one), then grows: soft-wrapped rows, in history and on screen, must rewrap
// to the new width, not stay cut at the old one.
test "long lines rewrap when the client grows" {
    const long = "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy";
    var src = try newTerm(20, 5, long ++ "\r\n" ++ lines50 ++ long ++ "\r\n$ ");
    defer src.deinit(testing.allocator);
    var dst = try replay(&src);
    defer dst.deinit(testing.allocator);
    try expectSameScreen(&src, &dst);
    try dst.resize(testing.allocator, .{ .cols = 80, .rows = 5 });
    const got = try dump(&dst);
    defer testing.allocator.free(got);
    // Once in history, once on screen.
    try testing.expectEqual(2, std.mem.count(u8, got, long ++ "\n"));
}

/// Replay `src`'s handoff snapshot into a fresh terminal of the same size.
fn replayHandoff(src: *Terminal) !Terminal {
    const snap = try encode(testing.allocator, src, .handoff);
    defer testing.allocator.free(snap);
    const p = &src.screens.active.pages;
    return newTerm(p.cols, p.rows, snap);
}

/// Everything den's emulator keeps that later snapshots and answers to
/// queries depend on.
fn expectSameState(a: *Terminal, b: *Terminal) !void {
    try testing.expectEqual(a.screens.active_key, b.screens.active_key);
    try expectSameScreen(a, b);
    const pa = try a.screens.get(.primary).?.dumpStringAlloc(testing.allocator, .{ .screen = .{} });
    defer testing.allocator.free(pa);
    const pb = try b.screens.get(.primary).?.dumpStringAlloc(testing.allocator, .{ .screen = .{} });
    defer testing.allocator.free(pb);
    try testing.expectEqualStrings(pa, pb);

    try testing.expect(std.meta.eql(a.modes.values, b.modes.values));
    for (0..a.cols) |col| try testing.expectEqual(a.tabstops.get(col), b.tabstops.get(col));
    try testing.expect(std.meta.eql(a.colors.palette.current, b.colors.palette.current));
    try testing.expect(std.meta.eql(a.colors.foreground.override, b.colors.foreground.override));
    try testing.expect(std.meta.eql(a.colors.background.override, b.colors.background.override));
    try testing.expect(std.meta.eql(a.colors.cursor.override, b.colors.cursor.override));
    try testing.expect(std.meta.eql(a.scrolling_region, b.scrolling_region));
    try testing.expectEqualStrings(a.getTitle() orelse "", b.getTitle() orelse "");
    try testing.expectEqualStrings(a.getPwd() orelse "", b.getPwd() orelse "");

    const sa = a.screens.active;
    const sb = b.screens.active;
    try testing.expect(std.meta.eql(sa.cursor.style, sb.cursor.style));
    try testing.expectEqual(sa.cursor.cursor_style, sb.cursor.cursor_style);
    try testing.expectEqual(sa.cursor.pending_wrap, sb.cursor.pending_wrap);
    try testing.expectEqual(sa.cursor.protected, sb.cursor.protected);
    try testing.expect(std.meta.eql(sa.charset, sb.charset));
    try testing.expectEqual(sa.kitty_keyboard.current(), sb.kitty_keyboard.current());
}

test "handoff snapshot restores the emulator's state" {
    var src = try newTerm(40, 10, lines50 ++
        "\x1b]4;1;rgb:12/34/56\x1b\\" ++ // palette entry 1
        "\x1b]10;rgb:ab/cd/ef\x1b\\\x1b]11;rgb:01/02/03\x1b\\" ++ // fg, bg
        "\x1b[3g\x1b[5G\x1bH\x1b[17G\x1bH\x1b[1G" ++ // tabstops at 5 and 17
        "\x1b[?2004h\x1b[?1000h\x1b[?1006h\x1b[?2026h\x1b[?25l" ++ // paste, mouse, sync, hidden cursor
        "\x1b[2;8r" ++ // scrolling region
        "\x1b(0" ++ // G0 is DEC line drawing
        "\x1b[>5u" ++ // kitty keyboard flags
        "\x1b[5 q" ++ // blinking bar cursor
        "\x1b]2;title\x07\x1b]7;file://h/tmp\x1b\\" ++
        "\x1b[1;31mred\x1b[4;12H"); // the pen stays bold red
    defer src.deinit(testing.allocator);
    var dst = try replayHandoff(&src);
    defer dst.deinit(testing.allocator);
    try expectSameState(&src, &dst);
    try testing.expect(dst.modes.get(.synchronized_output));
    try testing.expect(dst.tabstops.get(4) and dst.tabstops.get(16) and !dst.tabstops.get(8));

    // Both keep going the same way.
    const more = "q\x1b(B\x1b[0mplain\r\nx\x1b[r\x1b[10;1H\r\n\r\n";
    feed(&src, more);
    feed(&dst, more);
    try expectSameState(&src, &dst);
}

test "handoff snapshot on the alternate screen" {
    var src = try newTerm(40, 10, lines50 ++ "$ vim\r\n\x1b[?1049h\x1b[2J\x1b[Hvim buffer\x1b[5;3H\x1b[>1u");
    defer src.deinit(testing.allocator);
    var dst = try replayHandoff(&src);
    defer dst.deinit(testing.allocator);
    try expectSameState(&src, &dst);
    feed(&src, "\x1b[<u\x1b[?1049l$ ");
    feed(&dst, "\x1b[<u\x1b[?1049l$ ");
    try expectSameState(&src, &dst);
}

test "handoff snapshot with pending wrap" {
    // The last column is written: the next character wraps.
    var src = try newTerm(10, 4, "0123456789");
    defer src.deinit(testing.allocator);
    try testing.expect(src.screens.active.cursor.pending_wrap);
    var dst = try replayHandoff(&src);
    defer dst.deinit(testing.allocator);
    try expectSameState(&src, &dst);
    feed(&src, "x");
    feed(&dst, "x");
    try expectSameState(&src, &dst);
}

test "snapshots keep soft-wrapped lines whole" {
    // 15 characters on a 10-column screen: one line in two rows. Also in
    // scrollback, and with autowrap turned off afterwards.
    const input = "123456789012345\r\n" ++ lines50 ++ "abcdefghijklmno\r\nshort\r\n\x1b[?7l";
    var src = try newTerm(10, 4, input);
    defer src.deinit(testing.allocator);
    for ([_]For{ .handoff, .client }) |for_| {
        const snap = try encode(testing.allocator, &src, for_);
        defer testing.allocator.free(snap);
        var dst = try newTerm(10, 4, snap);
        defer dst.deinit(testing.allocator);
        const want = try text(testing.allocator, &src, false);
        defer testing.allocator.free(want);
        const got = try text(testing.allocator, &dst, false);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(want, got);
        try testing.expect(std.mem.indexOf(u8, got, "123456789012345\n") != null);
        try testing.expect(std.mem.indexOf(u8, got, "abcdefghijklmno\nshort") != null);
        try testing.expect(!dst.modes.get(.wraparound));

        // A wider screen reflows the line onto one row (only with autowrap on).
        feed(&dst, "\x1b[?7h");
        try dst.resize(testing.allocator, .{ .cols = 20, .rows = 4 });
        const wide = try dst.screens.active.dumpStringAlloc(testing.allocator, .{ .viewport = .{} });
        defer testing.allocator.free(wide);
        try testing.expect(std.mem.indexOf(u8, wide, "abcdefghijklmno\nshort") != null);
    }
}

test "emoji take the same cells in a snapshot as in den" {
    // Five families (ZWJ) or ten hearts (VS16), then a letter. With clustering
    // on they fill 10 or 20 columns; off, other widths and so other wraps.
    const family = "\u{1F469}\u{200D}\u{1F469}\u{200D}\u{1F467}";
    const heart = "\u{2764}\u{FE0F}";
    const hearts = heart ++ heart ++ heart ++ heart ++ heart;
    const emoji = family ++ family ++ family ++ family ++ family ++ "a\r\n" ++ hearts ++ hearts ++ "b\r\n";
    const inputs = [_][]const u8{
        emoji ++ lines50 ++ emoji ++ family, // in scrollback and on screen
        emoji ++ "$ vim\r\n\x1b[?1049h\x1b[2J\x1b[H" ++ emoji ++ family, // on both screens
    };
    // Whatever the defaults on either side, and whatever the program chose.
    for (inputs) |input| for ([_]For{ .client, .handoff }) |for_| for ([_]bool{ true, false }) |on| {
        for ([_]bool{ true, false }) |src_default| for ([_]bool{ true, false }) |dst_default| {
            var src = try newTerm(20, 10, "");
            defer src.deinit(testing.allocator);
            src.modes.setDefault(.grapheme_cluster, src_default);
            feed(&src, if (on) "\x1b[?2027h" else "\x1b[?2027l");
            feed(&src, input);
            const snap = try encode(testing.allocator, &src, for_);
            defer testing.allocator.free(snap);

            var dst = try newTerm(20, 10, "");
            defer dst.deinit(testing.allocator);
            dst.modes.setDefault(.grapheme_cluster, dst_default);
            feed(&dst, snap);
            try testing.expectEqual(on, dst.modes.get(.grapheme_cluster));
            try expectSameScreen(&src, &dst);
            feed(&src, "\x1b[?1049l");
            feed(&dst, "\x1b[?1049l");
            try expectSameScreen(&src, &dst);
        };
    };
}

test "client snapshot leaves palette, tabstops and synchronized output out" {
    var src = try newTerm(20, 5, "\x1b]4;1;rgb:12/34/56\x1b\\\x1b[3g\x1b[?2026h");
    defer src.deinit(testing.allocator);
    const snap = try encode(testing.allocator, &src, .client);
    defer testing.allocator.free(snap);
    for ([_][]const u8{ "\x1b]4;", "\x1b[3g", "\x1b[?2026h" }) |seq|
        try testing.expect(std.mem.indexOf(u8, snap, seq) == null);
}
