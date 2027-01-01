//! Resolves per-source coverage for one bundle: parse with yuku, walk the flat
//! node array for probes, map each through the source map, score against V8.
const std = @import("std");
const yuku = @import("parser");

/// Marks a branch V8 cannot speak to, so it is left out of the report entirely
/// rather than counted as taken or as missed.
pub const unknown_branch: i32 = std.math.minInt(i32);

pub const BranchType = enum(u8) {
    @"if",
    binary_expr,
    cond_expr,
    @"switch",
    default_arg,

    pub fn label(self: BranchType) []const u8 {
        return switch (self) {
            .@"if" => "if",
            .binary_expr => "binary-expr",
            .cond_expr => "cond-expr",
            .@"switch" => "switch",
            .default_arg => "default-arg",
        };
    }
};

/// A function or branch to score: `probe` is where the V8 count is read, `loc`
/// what identifies it in source. For a function those are rarely the same place.
pub const Item = struct {
    probe: u32,
    loc: u32,
    is_branch: bool,
    btype: BranchType = .@"if",
    slot: u16 = 0,
    /// An `if` with no `else` still has two branches; the implicit one ran
    /// however many times the `if` did minus the times the body did.
    implicit: bool = false,
    name_start: u32 = 0,
    name_len: u32 = 0,
    /// V8 says nothing about a default parameter, so its probe reads whatever
    /// encloses it. The only signal is a range *inside* the expression.
    unevidenced: bool = false,
    /// End of the expression `unevidenced` searches, in bytes.
    end: u32 = 0,
    /// End of the branch group's node, in bytes. Orders two groups starting in
    /// the same place: istanbul numbers them pre-order, outermost first.
    span_end: u32 = 0,
};

/// Where a count lands: a line and column of one of `Prepared.files`.
pub const Place = struct { file: u32, line: i32, col: i32 };

/// The V8 offsets to read a count at, ascending, and the slot each count is for.
const Reads = struct { offsets: []const u32, slots: []const u32 };

/// V8 offsets are UTF-16 code units; yuku's AST spans are bytes. Any non-ASCII
/// source drifts between the two, so they are translated rather than compared.
pub const Offsets = struct {
    line_b: []const u32,
    line_u16: []const u32,
    /// The byte after each character longer in bytes than in units, and how far
    /// apart the two are from there on.
    drift_b: []const u32,
    drift: []const u32,

    pub fn init(gpa: std.mem.Allocator, code: []const u8) !Offsets {
        var line_b: std.ArrayList(u32) = .empty;
        var line_u16: std.ArrayList(u32) = .empty;
        var drift_b: std.ArrayList(u32) = .empty;
        var drift: std.ArrayList(u32) = .empty;
        try line_b.append(gpa, 0);
        try line_u16.append(gpa, 0);
        try drift_b.append(gpa, 0);
        try drift.append(gpa, 0);
        var b: u32 = 0;
        var u: u32 = 0;
        while (b < code.len) {
            const len = charLen(code[b..]);
            if (code[b] == '\n') {
                try line_b.append(gpa, b + 1);
                try line_u16.append(gpa, u + 1);
            }
            u += if (len == 4) 2 else 1;
            b += len;
            if (len == 1) continue;
            try drift_b.append(gpa, b);
            try drift.append(gpa, b - u);
        }
        return .{
            .line_b = try line_b.toOwnedSlice(gpa),
            .line_u16 = try line_u16.toOwnedSlice(gpa),
            .drift_b = try drift_b.toOwnedSlice(gpa),
            .drift = try drift.toOwnedSlice(gpa),
        };
    }

    /// 1-based line for a byte offset.
    pub fn line(self: Offsets, byte_off: u32) i32 {
        return @intCast(upperBound(self.line_b, byte_off));
    }

    /// Byte offset -> UTF-16 offset, which is the space V8 ranges live in.
    pub fn toU16(self: Offsets, byte_off: u32) u32 {
        return byte_off - self.drift[upperBound(self.drift_b, byte_off) - 1];
    }

    /// UTF-16 column within the line holding `byte_off`.
    pub fn columnU16(self: Offsets, byte_off: u32) u32 {
        const idx = upperBound(self.line_b, byte_off) - 1;
        return self.toU16(byte_off) - self.line_u16[idx];
    }
};

/// How many bytes the next character takes. Bytes that are not UTF-8 take what a
/// decoder replaces with one U+FFFD: as much of a character as they begin.
fn charLen(bytes: []const u8) u3 {
    const len: u3, const min: u8, const max: u8 = switch (bytes[0]) {
        0xC2...0xDF => .{ 2, 0x80, 0xBF },
        0xE0 => .{ 3, 0xA0, 0xBF },
        0xE1...0xEC, 0xEE, 0xEF => .{ 3, 0x80, 0xBF },
        0xED => .{ 3, 0x80, 0x9F },
        0xF0 => .{ 4, 0x90, 0xBF },
        0xF1...0xF3 => .{ 4, 0x80, 0xBF },
        0xF4 => .{ 4, 0x80, 0x8F },
        else => return 1,
    };
    if (bytes.len < 2 or bytes[1] < min or bytes[1] > max) return 1;
    var n: u3 = 2;
    while (n < len and n < bytes.len and bytes[n] & 0xC0 == 0x80) n += 1;
    return n;
}

const Segment = struct { gen_line: u32, gen_col: u32, source: i32, src_line: i32, src_col: i32 };
pub const Range = struct { start: u32, end: u32, count: i32, fn_root: bool };

/// The next number, or null where the string ends or holds none that fits.
fn decodeVlq(s: []const u8, i: *usize) ?i32 {
    var result: i64 = 0;
    // Wider than the shift it feeds, so an over-long VLQ is rejected by the
    // guard below rather than wrapping the counter on the way there.
    var shift: u32 = 0;
    while (i.* < s.len) {
        const c = s[i.*];
        const digit: i64 = switch (c) {
            'A'...'Z' => c - 'A',
            'a'...'z' => c - 'a' + 26,
            '0'...'9' => c - '0' + 52,
            '+' => 62,
            '/' => 63,
            else => return null,
        };
        i.* += 1;
        // Checked before the shift, so an over-long VLQ is rejected rather than
        // wrapping. Six digits span the longest script V8 takes, and a thirteenth
        // would lose its top bits.
        if (shift > 55) return null;
        result += (digit & 31) << @as(u6, @intCast(shift));
        if (digit & 32 == 0) {
            const negative = result & 1 == 1;
            result >>= 1;
            // A map can spell a value no offset could hold; refuse it rather
            // than narrowing into a wrapped one.
            return std.math.cast(i32, if (negative) -result else result);
        }
        shift += 5;
    }
    return null;
}

/// `total` and the next number, or null where there is none or the sum does not fit.
fn advance(total: i32, s: []const u8, i: *usize) ?i32 {
    return std.math.add(i32, total, decodeVlq(s, i) orelse return null) catch null;
}

fn decodeMappings(gpa: std.mem.Allocator, mappings: []const u8) ![]Segment {
    var out: std.ArrayList(Segment) = .empty;
    var gen_line: u32 = 0;
    var gen_col: i32 = 0;
    var source: i32 = 0;
    var src_line: i32 = 0;
    var src_col: i32 = 0;
    var i: usize = 0;
    while (i < mappings.len) {
        const c = mappings[i];
        if (c == ';') {
            gen_line += 1;
            gen_col = 0;
            i += 1;
            continue;
        }
        if (c == ',') {
            i += 1;
            continue;
        }
        gen_col = advance(gen_col, mappings, &i) orelse {
            gen_col +|= 1;
            break;
        };
        // A one-field segment carries no source; skip it.
        if (i >= mappings.len or mappings[i] == ',' or mappings[i] == ';') continue;
        source = advance(source, mappings, &i) orelse break;
        src_line = advance(src_line, mappings, &i) orelse break;
        src_col = advance(src_col, mappings, &i) orelse break;
        // An optional name index may follow.
        if (i < mappings.len and mappings[i] != ',' and mappings[i] != ';') {
            _ = decodeVlq(mappings, &i) orelse break;
        }
        try out.append(gpa, .{
            .gen_line = gen_line,
            .gen_col = @max(0, gen_col),
            .source = source,
            .src_line = src_line,
            .src_col = src_col,
        });
    } else return out.toOwnedSlice(gpa);
    // Everything counts from the number before it, so past one that can't be read the
    // map says nothing. What follows goes nowhere, and not to the mapping before it.
    try out.append(gpa, .{
        .gen_line = gen_line,
        .gen_col = @max(0, gen_col),
        .source = -1,
        .src_line = -1,
        .src_col = 0,
    });
    return out.toOwnedSlice(gpa);
}

/// A hand-written or truncated map can decode to a source index that is
/// negative or past the end of `sources`; packing that into a key would fault.
fn validSegment(seg: Segment, source_count: usize) bool {
    if (seg.source < 0 or seg.source >= source_count) return false;
    if (seg.src_line < 0 or seg.src_line == std.math.maxInt(i32)) return false;
    return true;
}

fn lessSegment(_: void, a: Segment, b: Segment) bool {
    if (a.gen_line != b.gen_line) return a.gen_line < b.gen_line;
    return a.gen_col < b.gen_col;
}

pub fn lessRange(_: void, a: Range, b: Range) bool {
    if (a.start != b.start) return a.start < b.start;
    return a.end > b.end;
}

/// Raises each slot of `counts` to the highest count read for it: that of the
/// innermost range containing the offset, by a stack sweep over sorted ranges.
/// `items` is what the slots are, when that is functions and branches. A function
/// wants the plain innermost range: its count *is* the count of its own range.
fn scoreOffsets(
    gpa: std.mem.Allocator,
    reads: Reads,
    ranges: []const Range,
    items: ?[]const Item,
    counts: []i32,
) !void {
    var open: std.ArrayList(Range) = .empty;
    defer open.deinit(gpa);
    var next: usize = 0;
    for (reads.offsets, reads.slots) |offset, slot| {
        while (next < ranges.len and ranges[next].start <= offset) {
            try open.append(gpa, ranges[next]);
            next += 1;
        }
        while (open.items.len > 0 and open.items[open.items.len - 1].end <= offset) {
            _ = open.pop();
        }
        // A statement or branch that *is* a function sits on that function's own
        // range, which counts calls, so take the enclosing count. Only at a module's
        // start, after any byte order mark, is that range the module's own, which
        // nothing encloses.
        const skip_fn_roots = if (items) |list| list[slot].is_branch else true;
        var fallback: ?i32 = null;
        var i = open.items.len;
        while (i > 0) {
            i -= 1;
            const r = open.items[i];
            // Only the top of the stack is popped, so an entry below it may have
            // already ended; a finished sibling must not lend out its count.
            if (r.end <= offset) continue;
            if (skip_fn_roots and r.fn_root and r.start == offset) {
                if (offset <= 1) fallback = r.count;
                continue;
            }
            counts[slot] = @max(counts[slot], r.count);
            fallback = null;
            break;
        }
        if (fallback) |c| counts[slot] = @max(counts[slot], c);
    }
}

fn zeros(a: std.mem.Allocator, n: usize) ![]i32 {
    const counts = try a.alloc(i32, n);
    @memset(counts, 0);
    return counts;
}

/// The node kinds that count as statements: no blocks, no declarations, and
/// each `variable_declarator` counted individually.
fn isStatement(tag: anytype) bool {
    return switch (tag) {
        .expression_statement,
        .break_statement,
        .continue_statement,
        .debugger_statement,
        .do_while_statement,
        .for_in_statement,
        .for_of_statement,
        .for_statement,
        .if_statement,
        .labeled_statement,
        .return_statement,
        .switch_statement,
        .throw_statement,
        .try_statement,
        .while_statement,
        .with_statement,
        .variable_declarator,
        .property_definition,
        => true,
        else => false,
    };
}

/// Constructs whose V8 range starts at the body, so the count on the header is
/// inherited from whatever encloses it and says nothing about being reached.
fn hasInnerRange(tag: anytype) bool {
    return switch (tag) {
        .for_statement,
        .for_in_statement,
        .for_of_statement,
        .while_statement,
        .do_while_statement,
        .switch_statement,
        => true,
        else => false,
    };
}

pub const Span2 = struct {
    start: u32,
    end: u32,
    /// Owning statement list and position in it. Control flows top to bottom, so
    /// a statement runs at least as often as anything after it in the list.
    group: u32 = 0,
    order: u32 = 0,
    /// V8 starts a loop or switch range at the body brace, so the header falls
    /// in a gap and inherits the enclosing count whether or not it was reached.
    is_loop: bool = false,
};

/// One statement probe: `probe` is where the count is read, `loc` where the
/// statement is reported. A declarator counts at itself, reports at its init.
pub const Probe = struct {
    probe: u32,
    loc: u32,
};

/// Start and end offsets of every statement, for containment repair.
pub fn statementSpans(
    gpa: std.mem.Allocator,
    tree: *const yuku.ast.Tree,
    ignore: Ignore,
    out: *std.ArrayList(Span2),
) !void {
    if (ignore.whole_file) return;
    const data = tree.nodes.items(.data);
    const spans = tree.nodes.items(.span);

    // Statement-list membership, resolved once: node index -> (list, position).
    const group = try gpa.alloc(u32, data.len);
    defer gpa.free(group);
    const order = try gpa.alloc(u32, data.len);
    defer gpa.free(order);
    @memset(group, 0);
    @memset(order, 0);
    for (data, 0..) |d, i| {
        const body: yuku.ast.IndexRange = switch (d) {
            .program => |n| n.body,
            .block_statement => |n| n.body,
            .function_body => |n| n.body,
            .static_block => |n| n.body,
            .switch_case => |n| n.consequent,
            else => continue,
        };
        for (tree.extra(body), 0..) |child, k| {
            const ci = @intFromEnum(child);
            group[ci] = @intCast(i + 1);
            order[ci] = @intCast(k);
            // A declaration is not itself a statement; its declarators are, and
            // they inherit its place in the list.
            if (data[ci] == .variable_declaration) {
                for (tree.extra(data[ci].variable_declaration.declarators)) |dec| {
                    group[@intFromEnum(dec)] = @intCast(i + 1);
                    order[@intFromEnum(dec)] = @intCast(k);
                }
            }
        }
    }

    // One walk: a line's count is the max over its spans, so order is free.
    for (data, spans, 0..) |d, s, idx| {
        const tag = std.meta.activeTag(d);
        // Keeps the denominator in step with the probes: a bodyless arrow's
        // implicit return is a statement located at the body.
        if (tag == .arrow_function_expression) {
            const arrow = d.arrow_function_expression;
            if (!arrow.expression or arrow.body == .null) continue;
            if (ignore.covers(s.start)) continue;
            const body = unwrapParensIdx(data, @intFromEnum(arrow.body));
            try out.append(gpa, .{ .start = spans[body].start, .end = spans[body].end });
            continue;
        }
        if (!isStatement(tag)) continue;
        if (ignore.covers(s.start)) continue;
        // Located at what they assign rather than at the name: istanbul's
        // statement for `const x =\n  expr` is `expr`. Still counted at the name.
        var at = s;
        if (tag == .variable_declarator) {
            const init = d.variable_declarator.init;
            if (init == .null) continue;
            at = spans[@intFromEnum(init)];
        }
        if (tag == .property_definition) {
            const value = d.property_definition.value;
            if (value == .null) continue;
            at = spans[@intFromEnum(value)];
        }
        try out.append(gpa, .{ .start = at.start, .end = at.end, .group = group[idx], .order = order[idx], .is_loop = hasInnerRange(tag) });
    }
}

/// Start offsets of everything that counts as a statement.
pub fn statementOffsets(
    gpa: std.mem.Allocator,
    tree: *const yuku.ast.Tree,
    ignore: Ignore,
    out: *std.ArrayList(Probe),
) !void {
    if (ignore.whole_file) return;
    const data = tree.nodes.items(.data);
    const spans = tree.nodes.items(.span);
    // One walk: probes are sorted by the caller, so append order is free.
    for (data, spans) |d, s| {
        const tag = std.meta.activeTag(d);
        // A bodyless arrow's expression is its implicit return, counted at the
        // body where the enclosing range is the arrow's own count of calls.
        if (tag == .arrow_function_expression) {
            const arrow = d.arrow_function_expression;
            if (!arrow.expression or arrow.body == .null) continue;
            if (ignore.covers(s.start)) continue;
            const body = unwrapParensIdx(data, @intFromEnum(arrow.body));
            try out.append(gpa, .{ .probe = spans[body].start, .loc = spans[body].start });
            continue;
        }
        if (!isStatement(tag)) continue;
        if (ignore.covers(s.start)) continue;
        if (tag == .variable_declarator) {
            const init = d.variable_declarator.init;
            if (init == .null) continue;
            // Counted at the declarator so a folded-away initializer still has a
            // count to read; located at the init, where istanbul puts it.
            try out.append(gpa, .{ .probe = s.start, .loc = spans[@intFromEnum(init)].start });
            continue;
        }
        if (tag == .property_definition) {
            const value = d.property_definition.value;
            if (value == .null) continue;
            try out.append(gpa, .{ .probe = spans[@intFromEnum(value)].start, .loc = spans[@intFromEnum(value)].start });
            continue;
        }
        try out.append(gpa, .{ .probe = s.start, .loc = s.start });
    }
}

/// How far a continuation counter at a given position really reaches, keyed in
/// the UTF-16 offsets the ranges use. Derived from the parse, so it is built
/// once per script rather than once per process that ran it.
pub const ReachMap = std.AutoHashMapUnmanaged(u32, Reach);
pub const Reach = struct { list_end: u32, min_end: u32 };

/// Restores V8's truncated *continuation* counters: a range starting where a
/// statement ends really holds to the end of the enclosing statement list.
pub fn continuationReach(
    gpa: std.mem.Allocator,
    tree: *const yuku.ast.Tree,
    off: Offsets,
) !ReachMap {
    var reach_from: ReachMap = .empty;
    const data = tree.nodes.items(.data);
    const spans = tree.nodes.items(.span);

    for (data, spans) |d, s| {
        const body: yuku.ast.IndexRange = switch (d) {
            .program => |n| n.body,
            .block_statement => |n| n.body,
            .function_body => |n| n.body,
            .static_block => |n| n.body,
            // A case falls through, so a continuation inside one stops at its
            // end: the next case is still reachable by dispatch.
            .switch_case => |n| n.consequent,
            else => continue,
        };
        for (tree.extra(body)) |child| {
            const end = spans[@intFromEnum(child)].end;
            if (end < s.end) try addReach(gpa, &reach_from, off, end, s.end, 0);
            // A `try` carries a counter at its `catch` end too, but stretching
            // that is sound only once it already reaches past the `finally`.
            var inner = child;
            while (data[@intFromEnum(inner)] == .labeled_statement) {
                inner = data[@intFromEnum(inner)].labeled_statement.body;
            }
            if (data[@intFromEnum(inner)] != .try_statement) continue;
            const t = data[@intFromEnum(inner)].try_statement;
            if (t.handler == .null or t.finalizer == .null) continue;
            const handler_end = spans[@intFromEnum(t.handler)].end;
            const finalizer_end = spans[@intFromEnum(t.finalizer)].end;
            if (handler_end < s.end) try addReach(gpa, &reach_from, off, handler_end, s.end, finalizer_end);
        }
    }
    return reach_from;
}

/// Lets a range starting at `from` reach `list_end`, once it already reaches
/// `min_end`. All three are byte offsets.
fn addReach(
    gpa: std.mem.Allocator,
    reach_from: *ReachMap,
    off: Offsets,
    from: u32,
    list_end: u32,
    min_end: u32,
) !void {
    const reach: Reach = .{ .list_end = off.toU16(list_end), .min_end = off.toU16(min_end) };
    const g = try reach_from.getOrPut(gpa, off.toU16(from));
    // Two lists can only end a statement at the same offset in code written
    // without separators; the shorter reach is the safer read.
    if (!g.found_existing or g.value_ptr.list_end > reach.list_end) g.value_ptr.* = reach;
}

/// Widens this process's ranges to the extent `continuationReach` recovered.
pub fn applyContinuations(reach_from: ReachMap, ranges: []Range) void {
    if (reach_from.size == 0) return;
    var grew = false;
    for (ranges) |*r| {
        // In minified code a function can start right where a statement ends, but
        // V8 always knows where a function ends.
        if (r.fn_root) continue;
        const reach = reach_from.get(r.start) orelse continue;
        if (r.end < reach.min_end or reach.list_end <= r.end) continue;
        r.end = reach.list_end;
        grew = true;
    }
    // Starts are untouched, so the array is still ordered by start; only the
    // widest-first tie-break among equal starts can have been disturbed.
    if (grew) std.sort.pdq(Range, ranges, {}, lessRange);
}

/// `/* c8 ignore next */` and friends: anything inside one is left out of both
/// numerator and denominator. Read from whichever code is being scanned.
pub const Ignore = struct {
    ranges: []const Span2 = &.{},
    /// `ignore if` / `ignore else`: offsets of the if-statements whose
    /// consequent or alternate is dropped from the branch group.
    no_consequent: []const u32 = &.{},
    no_alternate: []const u32 = &.{},
    whole_file: bool = false,

    pub const none: Ignore = .{};

    pub fn covers(self: Ignore, offset: u32) bool {
        for (self.ranges) |r| {
            if (offset >= r.start and offset < r.end) return true;
        }
        return false;
    }

    fn has(list: []const u32, offset: u32) bool {
        for (list) |o| if (o == offset) return true;
        return false;
    }
};

const IGNORE_PREFIXES = [_][]const u8{ "istanbul", "c8", "v8", "node:coverage" };
const IGNORE_KINDS = [_][]const u8{ "if", "else", "next", "file" };
const IGNORE_SPANS = [_][]const u8{ "start", "stop" };

/// `<tool> ignore start|stop` anywhere on a line. A plain text search rather
/// than a comment scan, so it works in Vue and Svelte files too.
fn ignoreSpanKind(line: []const u8) ?usize {
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, line, at, "ignore")) |i| {
        at = i + 1;
        const before = std.mem.trimEnd(u8, line[0..i], " \t");
        var matched = false;
        for (IGNORE_PREFIXES) |p| {
            if (std.mem.endsWith(u8, before, p)) matched = true;
        }
        if (!matched or before.len == line[0..i].len) continue;
        var rest = line[i + "ignore".len ..];
        const n = rest.len;
        rest = std.mem.trimStart(u8, rest, " \t");
        if (rest.len == n) continue;
        for (IGNORE_SPANS, 0..) |k, idx| {
            if (!std.mem.startsWith(u8, rest, k)) continue;
            const after = rest[k.len..];
            if (after.len == 0 or !isWordChar(after[0])) return idx;
        }
    }
    return null;
}

/// Offset ranges for every `ignore start` .. `ignore stop` block. An unclosed
/// `start` runs to the end of the file, and a `stop` with no `start` is dropped.
fn ignoreSpanRanges(gpa: std.mem.Allocator, code: []const u8, out: *std.ArrayList(Span2)) !void {
    var open: ?u32 = null;
    var at: usize = 0;
    while (at <= code.len) {
        const nl = std.mem.indexOfScalarPos(u8, code, at, '\n') orelse code.len;
        const line = std.mem.trimEnd(u8, code[at..nl], "\r");
        if (ignoreSpanKind(line)) |kind| {
            if (kind == 0) {
                if (open == null) open = @intCast(at);
            } else if (open) |start| {
                try out.append(gpa, .{ .start = start, .end = @intCast(nl) });
                open = null;
            }
        }
        if (nl == code.len) break;
        at = nl + 1;
    }
    if (open) |start| try out.append(gpa, .{ .start = start, .end = @intCast(code.len) });
}

/// `<tool> ignore <kind>` with arbitrary surrounding whitespace, matching the
/// reference's regex without pulling in a regex engine.
fn ignoreKind(text: []const u8) ?usize {
    var rest = std.mem.trimStart(u8, text, " \t*");
    var matched = false;
    for (IGNORE_PREFIXES) |p| {
        if (std.mem.startsWith(u8, rest, p)) {
            rest = rest[p.len..];
            matched = true;
            break;
        }
    }
    if (!matched) return null;
    const before = rest.len;
    rest = std.mem.trimStart(u8, rest, " \t");
    if (rest.len == before) return null;
    if (!std.mem.startsWith(u8, rest, "ignore")) return null;
    rest = rest["ignore".len..];
    const before2 = rest.len;
    rest = std.mem.trimStart(u8, rest, " \t");
    if (rest.len == before2) return null;
    for (IGNORE_KINDS, 0..) |k, i| {
        if (!std.mem.startsWith(u8, rest, k)) continue;
        const after = rest[k.len..];
        if (after.len == 0 or !isWordChar(after[0])) return i;
    }
    return null;
}

fn isWordChar(c: u8) bool {
    return c == '_' or std.ascii.isAlphanumeric(c);
}

/// Comment hints attach to whatever node starts next and cover its whole
/// subtree, which for a flat node array is just an offset range.
pub fn ignoreRanges(gpa: std.mem.Allocator, tree: *const yuku.ast.Tree, code: []const u8) !Ignore {
    var span_ranges: std.ArrayList(Span2) = .empty;
    if (std.mem.indexOf(u8, code, "ignore ") != null) {
        try ignoreSpanRanges(gpa, code, &span_ranges);
    }
    if (tree.comments.len == 0) {
        return .{ .ranges = try span_ranges.toOwnedSlice(gpa) };
    }

    // Every hint resolved to its offset first, so the node array is walked once
    // for all of them: a bundle carries tens of thousands of comments.
    const Hint = struct { at: u32, kind: usize };
    var hints: std.ArrayList(Hint) = .empty;
    defer hints.deinit(gpa);
    for (tree.comments) |c| {
        const kind = ignoreKind(tree.strings.get(c.value)) orelse continue;
        if (kind == 3) return .{ .whole_file = true };
        var at: u32 = c.span.end;
        while (at < code.len and std.ascii.isWhitespace(code[at])) at += 1;
        try hints.append(gpa, .{ .at = at, .kind = kind });
    }
    if (hints.items.len == 0) {
        return .{ .ranges = try span_ranges.toOwnedSlice(gpa) };
    }
    std.sort.pdq(Hint, hints.items, {}, struct {
        fn lt(_: void, x: Hint, y: Hint) bool {
            return x.at < y.at;
        }
    }.lt);

    const data = tree.nodes.items(.data);
    const spans = tree.nodes.items(.span);
    // Widest node starting at each hint offset -- the walker reaches the
    // outermost first, and that is the subtree it suppresses.
    const targets = try gpa.alloc(Span2, hints.items.len);
    defer gpa.free(targets);
    @memset(targets, .{ .start = 0, .end = 0 });
    const arms = try gpa.alloc(Span2, hints.items.len);
    defer gpa.free(arms);
    @memset(arms, .{ .start = 0, .end = 0 });

    for (data, spans) |d, s| {
        const h = findHint(hints.items, s.start) orelse continue;
        const t = &targets[h];
        if (t.end == 0 or s.end > t.end) t.* = .{ .start = s.start, .end = s.end };
        if (hints.items[h].kind <= 1 and d == .if_statement) {
            const arm = if (hints.items[h].kind == 0) d.if_statement.consequent else d.if_statement.alternate;
            if (arm != .null) arms[h] = .{ .start = spans[@intFromEnum(arm)].start, .end = spans[@intFromEnum(arm)].end };
        }
    }

    var ranges: std.ArrayList(Span2) = span_ranges;
    var no_consequent: std.ArrayList(u32) = .empty;
    var no_alternate: std.ArrayList(u32) = .empty;
    for (hints.items, targets, arms) |h, target, arm| {
        if (target.end == 0) continue;
        switch (h.kind) {
            0 => try no_consequent.append(gpa, target.start),
            1 => try no_alternate.append(gpa, target.start),
            else => try ranges.append(gpa, target),
        }
        // `ignore if` / `ignore else` also suppress the arm they drop.
        if (h.kind <= 1 and arm.end != 0) try ranges.append(gpa, arm);
    }
    return .{
        .ranges = try ranges.toOwnedSlice(gpa),
        .no_consequent = try no_consequent.toOwnedSlice(gpa),
        .no_alternate = try no_alternate.toOwnedSlice(gpa),
    };
}

fn findHint(hints: anytype, offset: u32) ?usize {
    var lo: usize = 0;
    var hi: usize = hints.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (hints[mid].at < offset) lo = mid + 1 else hi = mid;
    }
    if (lo < hints.len and hints[lo].at == offset) return lo;
    return null;
}

/// Every function and branch, in AST order. Statements go through
/// `statementOffsets` instead: only they get a source-parsed denominator.
pub fn collectItems(
    gpa: std.mem.Allocator,
    tree: *const yuku.ast.Tree,
    ignore: Ignore,
    out: *std.ArrayList(Item),
) !void {
    if (ignore.whole_file) return;
    const data = tree.nodes.items(.data);
    const spans = tree.nodes.items(.span);

    // A method's function is reported at the method, so the inner one is
    // skipped; a nested logical folds into the outermost parent owning it.
    const skip_fn = try gpa.alloc(bool, data.len);
    defer gpa.free(skip_fn);
    @memset(skip_fn, false);
    const nested_logical = try gpa.alloc(bool, data.len);
    defer gpa.free(nested_logical);
    @memset(nested_logical, false);
    for (data) |d| {
        switch (d) {
            .method_definition => |m| {
                if (m.value != .null and isPlainFunction(data, m.value)) skip_fn[@intFromEnum(m.value)] = true;
            },
            .object_property => |p| {
                if (p.value != .null and isPlainFunction(data, p.value)) skip_fn[@intFromEnum(p.value)] = true;
            },
            .logical_expression => |l| {
                if (l.left != .null and data[@intFromEnum(l.left)] == .logical_expression)
                    nested_logical[@intFromEnum(l.left)] = true;
                if (l.right != .null and data[@intFromEnum(l.right)] == .logical_expression)
                    nested_logical[@intFromEnum(l.right)] = true;
            },
            else => {},
        }
    }

    for (data, spans, 0..) |d, s, i| switch (d) {
        // --- functions ----------------------------------------------------
        .function => |f| {
            if (skip_fn[i] or ignore.covers(s.start)) continue;
            if (f.type != .function_declaration and f.type != .function_expression) continue;
            var it: Item = .{ .probe = s.start, .loc = s.start, .is_branch = false };
            if (f.id != .null) {
                const id = spans[@intFromEnum(f.id)];
                it.loc = id.start;
                it.name_start = id.start;
                it.name_len = id.end - id.start;
            }
            try out.append(gpa, it);
        },
        .arrow_function_expression => {
            if (ignore.covers(s.start)) continue;
            try out.append(gpa, .{ .probe = s.start, .loc = s.start, .is_branch = false });
        },
        .method_definition => |m| {
            if (ignore.covers(s.start)) continue;
            try out.append(gpa, methodItem(data, spans, s, m.key, m.value));
        },
        .object_property => |p| {
            if (ignore.covers(s.start)) continue;
            if (p.value == .null or !isPlainFunction(data, p.value)) continue;
            try out.append(gpa, methodItem(data, spans, s, p.key, p.value));
        },

        // --- branches -----------------------------------------------------
        .if_statement => |n| {
            if (ignore.covers(s.start)) continue;
            // `ignore if` drops the whole group: with its only remaining arm
            // gone there is no branch left to record.
            if (Ignore.has(ignore.no_consequent, s.start)) continue;
            try out.append(gpa, branchItem(spans, s, n.consequent, .@"if", 0));
            if (Ignore.has(ignore.no_alternate, s.start)) continue;
            // V8 gives an `else ;` a range and never counts it, so it is worked out
            // the way a missing `else` is.
            if (n.alternate != .null and data[@intFromEnum(n.alternate)] != .empty_statement) {
                try out.append(gpa, branchItem(spans, s, n.alternate, .@"if", 1));
            } else {
                try out.append(gpa, .{
                    .probe = s.start,
                    .loc = s.start,
                    .span_end = s.end,
                    .is_branch = true,
                    .btype = .@"if",
                    .slot = 1,
                    .implicit = true,
                });
            }
        },
        .conditional_expression => |n| {
            if (ignore.covers(s.start)) continue;
            try out.append(gpa, branchItem(spans, s, unwrapParens(data, n.consequent), .cond_expr, 0));
            try out.append(gpa, branchItem(spans, s, unwrapParens(data, n.alternate), .cond_expr, 1));
        },
        .logical_expression => {
            if (nested_logical[i] or ignore.covers(s.start)) continue;
            var slot: u16 = 0;
            const self_idx: @TypeOf(d.logical_expression.left) = @enumFromInt(i);
            try flattenLogical(gpa, data, spans, self_idx, s, &slot, out);
        },
        .switch_statement => |n| {
            if (ignore.covers(s.start)) continue;
            for (tree.extra(n.cases), 0..) |c, k| {
                try out.append(gpa, branchItem(spans, s, c, .@"switch", @intCast(k)));
            }
        },
        .assignment_pattern => |n| {
            if (n.right == .null or ignore.covers(s.start)) continue;
            // V8 emits no range for a default parameter, so the probe would read
            // whatever encloses it; `unevidenced` looks inside instead.
            var it = branchItem(spans, s, n.right, .default_arg, 0);
            it.unevidenced = true;
            it.end = spans[@intFromEnum(n.right)].end;
            try out.append(gpa, it);
        },
        else => {},
    };
}

fn isPlainFunction(data: anytype, idx: anytype) bool {
    return data[@intFromEnum(idx)] == .function;
}

fn methodItem(data: anytype, spans: anytype, s: anytype, key: anytype, value: anytype) Item {
    var it: Item = .{ .probe = s.start, .loc = s.start, .is_branch = false };
    // Read where *V8* thinks the function starts, the value rather than the
    // member: `static m() {}` is measured from `m`, not from `static`.
    if (value != .null) it.probe = spans[@intFromEnum(value)].start;
    if (key == .null) return it;
    const k = spans[@intFromEnum(key)];
    it.loc = k.start;
    // `#priv` included, matching what V8 and c8 name it. A computed key stays
    // anonymous: its text is an expression rather than a name.
    switch (data[@intFromEnum(key)]) {
        .private_identifier,
        .identifier_name,
        .identifier_reference,
        .binding_identifier,
        .label_identifier,
        => {
            it.name_start = k.start;
            it.name_len = k.end - k.start;
        },
        else => {},
    }
    return it;
}

fn branchItem(spans: anytype, at: anytype, node: anytype, btype: BranchType, slot: u16) Item {
    return .{
        .probe = spans[@intFromEnum(node)].start,
        .loc = at.start,
        .span_end = at.end,
        .is_branch = true,
        .btype = btype,
        .slot = slot,
    };
}

/// Parentheses are preserved by the parser; coverage looks through them.
fn unwrapParensIdx(data: anytype, start: usize) usize {
    var i = start;
    while (std.meta.activeTag(data[i]) == .parenthesized_expression) {
        const inner = data[i].parenthesized_expression.expression;
        if (inner == .null) break;
        i = @intFromEnum(inner);
    }
    return i;
}

fn unwrapParens(data: anytype, node: anytype) @TypeOf(node) {
    var n = node;
    while (data[@intFromEnum(n)] == .parenthesized_expression) {
        const inner = data[@intFromEnum(n)].parenthesized_expression.expression;
        if (inner == .null) break;
        n = inner;
    }
    return n;
}

/// `a || b || c` is one branch with three leaves, not two nested branches.
fn flattenLogical(
    gpa: std.mem.Allocator,
    data: anytype,
    spans: anytype,
    node: anytype,
    at: anytype,
    slot: *u16,
    out: *std.ArrayList(Item),
) !void {
    const d = data[@intFromEnum(node)];
    if (d == .logical_expression) {
        const l = d.logical_expression;
        try flattenLogical(gpa, data, spans, l.left, at, slot, out);
        try flattenLogical(gpa, data, spans, l.right, at, slot, out);
        return;
    }
    try out.append(gpa, branchItem(spans, at, node, .binary_expr, slot.*));
    slot.* += 1;
}

/// Scores items that are not in probe order, returning counts in the order the
/// items were collected so the implicit-else subtraction still lines up.
fn scoreItems(gpa: std.mem.Allocator, prep: *const Prepared, ranges: []const Range) ![]i32 {
    const counts = try zeros(gpa, prep.items.len);
    try scoreOffsets(gpa, prep.item_reads, ranges, prep.items, counts);

    // An implicit else ran however many times its `if` did that its body did not.
    for (prep.items, 0..) |it, i| {
        // Clamped: an overshooting zero range can swallow the `if` but not its
        // body, and a branch cannot be taken fewer than no times.
        if (it.implicit and i > 0) counts[i] = @max(0, counts[i] - counts[i - 1]);
    }

    // Most scripts have a few default parameters and answer them by scanning
    // the ranges below. One with thousands would make that quadratic, so once
    // the scanning has cost more than the index would, the index gets built.
    var zero_reach: []u32 = &.{};
    var scanned: usize = 0;
    for (prep.defaults) |default| {
        // V8 emits ranges only for code that did *not* run, so a zero range over
        // the expression proves the default was skipped. Otherwise it is unknown.
        // One that starts with it is a function's own, and says nobody called it.
        counts[default.item] = unknown_branch;
        if (zero_reach.len == 0) {
            for (ranges) |r| {
                if (r.start >= default.start) break;
                scanned += 1;
                if (r.count == 0 and r.end >= default.end) counts[default.item] = 0;
            }
            if (scanned > 2 * ranges.len) zero_reach = try zeroReach(gpa, ranges);
            continue;
        }
        const upto = rangesStartingAtOrBefore(ranges, default.start - 1);
        if (upto > 0 and zero_reach[upto - 1] >= default.end) counts[default.item] = 0;
    }
    return counts;
}

/// Unknown wins over a count. A default parameter is only ever proven skipped
/// per process, so one that could not tell keeps the whole branch out of the
/// report rather than letting the other's zero read as a miss.
pub fn mergeBranch(a: i32, b: i32) i32 {
    if (a == unknown_branch or b == unknown_branch) return unknown_branch;
    return a +| b;
}

/// The furthest any zero range starting at or before each index reaches, so a
/// default parameter can be decided by one binary search and one lookup.
fn zeroReach(gpa: std.mem.Allocator, ranges: []const Range) ![]u32 {
    const out = try gpa.alloc(u32, ranges.len);
    var far: u32 = 0;
    for (ranges, out) |r, *slot| {
        if (r.count == 0 and r.end > far) far = r.end;
        slot.* = far;
    }
    return out;
}

/// How many of the sorted ranges start at or before `offset`.
fn rangesStartingAtOrBefore(ranges: []const Range, offset: u32) usize {
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (ranges[mid].start <= offset) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// Comments are read for one thing only, so a source with no `ignore` anywhere
/// in it has none worth collecting. A bundle carries tens of thousands.
pub fn parseOptions(code: []const u8, lang: yuku.ast.Lang) yuku.Options {
    return .{
        .lang = lang,
        .comments = if (std.mem.indexOf(u8, code, "ignore") == null) .none else .flat,
    };
}

pub fn lessProbe(_: void, a: Probe, b: Probe) bool {
    return a.probe < b.probe;
}

/// A line of one of `Prepared.files`.
pub const Line = struct { file: u32, line: i32 };
const Lines = std.AutoArrayHashMapUnmanaged(Line, void);

/// The UTF-16 extent of a default parameter's expression, and its item.
const Default = struct { item: u32, start: u32, end: u32 };

/// Takes a position in a script to the source it came from.
const Mapping = struct {
    off: Offsets,
    /// Null for a script that is its own source, which is not the same as a map
    /// decoding to no segments: that file is still generated code.
    segments: ?[]const Segment,
    /// Which of `Prepared.files` each source is, null for one nobody reports.
    file_of: []const ?u32,

    fn place(self: Mapping, byte_off: u32) ?Place {
        const line = self.off.line(byte_off);
        // Source map columns are UTF-16 units too.
        const col = self.off.columnU16(byte_off);
        const segments = self.segments orelse return .{ .file = 0, .line = line, .col = @intCast(col) };
        const seg = findSegment(segments, @intCast(line - 1), col) orelse return null;
        var at = self.segmentStart(seg) orelse return null;
        // A segment covers a span, so the source column has to advance with the
        // generated one. Taking `src_col` verbatim lands every item that starts
        // mid-span on whatever the segment opened with -- a callee, a string --
        // and a bundle that does map the item exactly then disagrees about where
        // it is, so the two never merge and one reads as never run. It wraps, as a
        // corrupt map can hold any number.
        at.col +%= @intCast(col - seg.gen_col);
        return at;
    }

    fn segmentStart(self: Mapping, seg: Segment) ?Place {
        if (!validSegment(seg, self.file_of.len)) return null;
        // Source-map lines are 0-based; coverage reports 1-based.
        return .{
            .file = self.file_of[@intCast(seg.source)] orelse return null,
            .line = seg.src_line + 1,
            .col = seg.src_col,
        };
    }
};

/// A script's parse, and everything else that does not depend on the V8 ranges:
/// which offsets to read, and where each count lands. A script has one of these
/// however many times it loaded, and a test runner that opens a page per test
/// loads its runtime thousands of times.
pub const Prepared = struct {
    /// The files counts land in: the sources a map names, or the script itself.
    files: []const []const u8,
    /// Every line a statement lands on.
    lines: []const Line,
    statements: Reads,
    /// How many units a script that opens with a byte order mark takes.
    marked_len: ?u32,
    /// Every line a mapping segment lands on, statement or not.
    resolved: []const Line,
    segments: Reads,
    items: []const Item,
    /// Where each item lands, or null when nothing maps it.
    places: []const ?Place,
    item_reads: Reads,
    defaults: []const Default,
    reach: ReachMap,
    /// The line denominator, for a script that is its own source. Saves the
    /// report walk parsing the same file a second time.
    spans: []Span2,
    off: Offsets,
};

/// Allocates entirely from `a`, which the caller owns and frees; nothing here
/// outlives the script it describes. `paths` says which files counts land in:
/// `script` is this one, and `source` finds what a map calls a source.
pub fn prepare(
    a: std.mem.Allocator,
    code: []const u8,
    map_json: ?[]const u8,
    lang: yuku.ast.Lang,
    paths: anytype,
) !Prepared {
    const marked = std.mem.startsWith(u8, code, "\u{FEFF}");
    var files: std.StringArrayHashMapUnmanaged(void) = .empty;
    var file_of: std.ArrayList(?u32) = .empty;
    var segments: []Segment = &.{};
    if (map_json) |mj| {
        // Every field is checked before it is read: a half-written or hand-made
        // `.map` should cost one script, not the whole run.
        const map = try std.json.parseFromSlice(std.json.Value, a, mj, .{});
        if (map.value != .object) return error.BadSourceMap;
        const sources_val = map.value.object.get("sources") orelse return error.NoSources;
        if (sources_val != .array) return error.BadSourceMap;
        // `sourceRoot` prefixes every entry in `sources`; webpack and rollup both
        // set it, and ignoring it puts every hit under a path that does not exist.
        var root: []const u8 = "";
        if (map.value.object.get("sourceRoot")) |r| {
            if (r == .string) root = r.string;
        }
        for (sources_val.array.items) |s| {
            const raw = if (s == .string) s.string else "";
            const name = if (root.len == 0 or raw.len == 0 or std.fs.path.isAbsolute(raw))
                raw
            else if (root[root.len - 1] == '/')
                try std.mem.concat(a, u8, &.{ root, raw })
            else
                try std.mem.concat(a, u8, &.{ root, "/", raw });
            const path = paths.source(name);
            try file_of.append(a, if (path) |p| @intCast((try files.getOrPut(a, p)).index) else null);
        }
        const mappings_val = map.value.object.get("mappings") orelse return error.NoMappings;
        if (mappings_val != .string) return error.BadSourceMap;
        segments = try decodeMappings(a, mappings_val.string);
        // A map's columns do not count a byte order mark, and every offset does.
        if (marked) for (segments) |*seg| {
            if (seg.gen_line == 0) seg.gen_col +|= 1;
        };
        std.sort.pdq(Segment, segments, {}, lessSegment);
    } else try files.put(a, paths.script, {});

    var tree = yuku.parse(a, code, parseOptions(code, lang)) catch return error.ParseFailed;
    const ignore = try ignoreRanges(a, &tree, code);
    var probes: std.ArrayList(Probe) = .empty;
    try statementOffsets(a, &tree, ignore, &probes);
    std.sort.pdq(Probe, probes.items, {}, lessProbe);
    var items: std.ArrayList(Item) = .empty;
    try collectItems(a, &tree, ignore, &items);

    // A bundle's sources are other files, so only a script V8 ran directly can
    // hand its denominator to the report.
    var spans: std.ArrayList(Span2) = .empty;
    if (map_json == null) try statementSpans(a, &tree, ignore, &spans);

    const off = try Offsets.init(a, code);
    const mapping: Mapping = .{
        .off = off,
        .segments = if (map_json == null) null else segments,
        .file_of = file_of.items,
    };

    var lines: Lines = .empty;
    var statement_offsets: std.ArrayList(u32) = .empty;
    var statement_slots: std.ArrayList(u32) = .empty;
    for (probes.items) |p| {
        const at = mapping.place(p.loc) orelse continue;
        const line = try lines.getOrPut(a, .{ .file = at.file, .line = at.line });
        try statement_offsets.append(a, off.toU16(p.probe));
        try statement_slots.append(a, @intCast(line.index));
    }

    var resolved: Lines = .empty;
    var segment_offsets: std.ArrayList(u32) = .empty;
    var segment_slots: std.ArrayList(u32) = .empty;
    const end_u = off.toU16(@intCast(code.len));
    for (segments) |seg| {
        const at = mapping.segmentStart(seg) orelse continue;
        // A stale map can name a line or column the generated file does not
        // have, and nothing ran there.
        if (seg.gen_line >= off.line_u16.len) continue;
        const next_line = seg.gen_line + 1;
        const line_end = if (next_line < off.line_u16.len) off.line_u16[next_line] else end_u;
        const offset = @as(u64, off.line_u16[seg.gen_line]) + seg.gen_col;
        if (offset > line_end) continue;
        const line = try resolved.getOrPut(a, .{ .file = at.file, .line = at.line });
        try segment_offsets.append(a, @intCast(offset));
        try segment_slots.append(a, @intCast(line.index));
    }

    const places = try a.alloc(?Place, items.items.len);
    const item_offsets = try a.alloc(u32, items.items.len);
    const item_slots = try a.alloc(u32, items.items.len);
    var defaults: std.ArrayList(Default) = .empty;
    for (items.items, places, item_offsets, item_slots, 0..) |it, *place, *offset, *slot, i| {
        place.* = mapping.place(it.loc);
        offset.* = off.toU16(it.probe);
        slot.* = @intCast(i);
        if (!it.unevidenced) continue;
        try defaults.append(a, .{ .item = slot.*, .start = off.toU16(it.probe), .end = off.toU16(it.end) });
    }
    std.sort.pdq(u32, item_slots, item_offsets, struct {
        fn lt(offsets: []const u32, x: u32, y: u32) bool {
            return offsets[x] < offsets[y];
        }
    }.lt);
    std.sort.pdq(u32, item_offsets, {}, std.sort.asc(u32));

    return .{
        .files = files.keys(),
        .lines = lines.keys(),
        .statements = .{ .offsets = statement_offsets.items, .slots = statement_slots.items },
        .marked_len = if (marked) end_u else null,
        .resolved = resolved.keys(),
        .segments = .{ .offsets = segment_offsets.items, .slots = segment_slots.items },
        .items = items.items,
        .places = places,
        .item_reads = .{ .offsets = item_offsets, .slots = item_slots },
        .defaults = defaults.items,
        .reach = try continuationReach(a, &tree, off),
        .spans = try spans.toOwnedSlice(a),
        .off = off,
    };
}

/// What a script's range sets add up to, slot for slot with `Prepared`.
pub const Totals = struct {
    lines: []i32,
    resolved: []i32,
    items: []i32,

    pub fn init(a: std.mem.Allocator, prep: *const Prepared) !Totals {
        return .{
            .lines = try zeros(a, prep.lines.len),
            .resolved = try zeros(a, prep.resolved.len),
            .items = try zeros(a, prep.items.len),
        };
    }
};

/// Adds one range set to a script's totals. `scratch` is per-set working memory.
///
/// Within one set the highest count on a line wins; across sets the counts add,
/// because each process really did execute the line that often.
pub fn scoreSet(scratch: std.mem.Allocator, prep: *const Prepared, ranges: []Range, totals: Totals) !void {
    applyContinuations(prep.reach, ranges);
    const lines = try zeros(scratch, prep.lines.len);
    try scoreOffsets(scratch, prep.statements, ranges, null, lines);
    for (totals.lines, lines) |*total, count| total.* +|= count;

    // Every segment, not just the ones a statement sits on: a bundler inlines
    // code whose statements never anchor anywhere.
    try scoreOffsets(scratch, prep.segments, ranges, null, totals.resolved);

    // `unknown_branch` travels to the merge rather than being dropped here: one
    // appearance proving a default skipped must not outvote one that could not tell.
    for (totals.items, try scoreItems(scratch, prep, ranges)) |*total, count| {
        total.* = mergeBranch(total.*, count);
    }
}

fn upperBound(items: []const u32, value: u32) usize {
    var lo: usize = 0;
    var hi: usize = items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (items[mid] <= value) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// Last segment at or before (line, col) on the same generated line.
fn findSegment(segments: []const Segment, line: u32, col: u32) ?Segment {
    var lo: usize = 0;
    var hi: usize = segments.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const s = segments[mid];
        if (s.gen_line < line or (s.gen_line == line and s.gen_col <= col)) lo = mid + 1 else hi = mid;
    }
    if (lo == 0) return null;
    const s = segments[lo - 1];
    if (s.gen_line != line) return null;
    return s;
}
