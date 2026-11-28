//! Calibrates a scanner (or a camera) against the film makers' datasheets, so that a stock's
//! published contrasts can set the balance of its layers.
//!
//! A datasheet gives each layer's contrast (gamma) in Status M density, which is density read
//! through the standard filters labs use. A scanner's channels see the dyes through different
//! filters, so its densities come out different: on our V200, a colour negative's red needs 1.3 to
//! 1.7 times blue's slope, where Status M says 1.14. That difference comes from the scanner, not
//! the film, as long as each channel mostly reads one dye. So we measure it once per scanner, and
//! it holds for every stock:
//!
//! 1. On a roll of a stock with a preset, each frame's automatic balance gives the slopes that
//!    make that frame's neutrals neutral, relative to green.
//! 2. Taking the median over the roll cancels out the colours of the scenes themselves.
//! 3. Divide that by the slopes the datasheet predicts, and you get the scanner's factors.
//!
//! A stock's balance on that scanner is then its datasheet slopes times the factors. More rolls,
//! of any stock, refine the factors: the calibration is the median over all of them. They're kept
//! per scanner, under the name the roll records, in the library's calibration.json.

const std = @import("std");
const Io = std.Io;
const json_file = @import("json_file.zig");
const stats = @import("stats.zig");

pub const file_name = "calibration.json";
/// Added to the name of a calibration.json that can't be read, when it's moved aside.
pub const unreadable_suffix = json_file.unreadable_suffix;
/// The fewest frames a roll needs for a calibration. With fewer, the median still follows the
/// scenes.
pub const min_frames = 4;

/// What one roll measured.
pub const Measurement = struct {
    /// A roll is measured once per scanner (`json_file.write` matches entries by it).
    pub const json_identity = .{"roll"};

    roll: []const u8,
    stock: []const u8,
    frames: u32,
    /// The scanner's slope over the datasheet's, per layer, with green at 1.
    factors: [3]f32,
};

pub const Scanner = struct {
    pub const json_identity = .{"name"};

    name: []const u8,
    rolls: []const Measurement,
};

/// The layout of calibration.json.
const File = struct {
    scanners: []const Scanner = &.{},
};

/// The library's calibrations. The strings and lists live in the arena, and get copied when
/// something changes.
pub const Calibrations = struct {
    arena: std.heap.ArenaAllocator,
    scanners: []const Scanner = &.{},
    /// Where calibration.json is, or null if there's no file (as in the tests).
    path: ?[]const u8 = null,

    /// Reads the calibrations in `library`. A library without the file just has none.
    pub fn load(gpa: std.mem.Allocator, io: Io, library: []const u8) !Calibrations {
        var calibrations: Calibrations = .{ .arena = .init(gpa) };
        errdefer calibrations.arena.deinit();
        const a = calibrations.arena.allocator();
        calibrations.path = try std.fs.path.join(a, &.{ library, file_name });
        switch (try json_file.read(File, a, io, calibrations.path.?)) {
            .read => |file| calibrations.scanners = file.scanners,
            .missing, .moved_aside => {},
            // Rather than write over a file we couldn't read or move aside, don't save calibrations.
            .stuck => calibrations.path = null,
        }
        return calibrations;
    }

    pub fn deinit(calibrations: *Calibrations) void {
        calibrations.arena.deinit();
        calibrations.* = undefined;
    }

    fn find(calibrations: *const Calibrations, scanner: []const u8) ?*const Scanner {
        for (calibrations.scanners) |*s| if (std.mem.eql(u8, s.name, scanner)) return s;
        return null;
    }

    /// Returns the rolls `scanner` is calibrated from.
    pub fn rolls(calibrations: *const Calibrations, scanner: []const u8) []const Measurement {
        const s = calibrations.find(scanner) orelse return &.{};
        return s.rolls;
    }

    /// Returns `scanner`'s factors: the median over its rolls, per layer. Returns null until it
    /// has a roll.
    pub fn factors(calibrations: *const Calibrations, scanner: []const u8) ?[3]f32 {
        const measured = calibrations.rolls(scanner);
        var colours: [max_rolls][3]f32 = undefined;
        const count = @min(measured.len, max_rolls);
        for (colours[0..count], measured[0..count]) |*c, m| c.* = m.factors;
        var scratch: [max_rolls]f32 = undefined;
        return stats.channelMedian(colours[0..count], &scratch);
    }

    /// Records `measurement` for `scanner`, replacing any earlier one from the same roll, and
    /// writes the file.
    pub fn add(calibrations: *Calibrations, io: Io, scanner: []const u8, measurement: Measurement) !void {
        const a = calibrations.arena.allocator();
        const copy: Measurement = .{
            .roll = try a.dupe(u8, measurement.roll),
            .stock = try a.dupe(u8, measurement.stock),
            .frames = measurement.frames,
            .factors = measurement.factors,
        };
        var scanners: std.ArrayList(Scanner) = .empty;
        var found = false;
        for (calibrations.scanners) |s| {
            if (!std.mem.eql(u8, s.name, scanner)) {
                try scanners.append(a, s);
                continue;
            }
            found = true;
            var measured: std.ArrayList(Measurement) = .empty;
            for (s.rolls) |m| if (!std.mem.eql(u8, m.roll, measurement.roll)) try measured.append(a, m);
            try measured.append(a, copy);
            try scanners.append(a, .{ .name = s.name, .rolls = measured.items });
        }
        if (!found) try scanners.append(a, .{ .name = try a.dupe(u8, scanner), .rolls = try a.dupe(Measurement, &.{copy}) });
        calibrations.scanners = scanners.items;
        try calibrations.save(io);
    }

    /// Renames a roll's measurements on every scanner, keeping their factors and frame counts.
    /// A failed save leaves the in-memory measurements unchanged.
    pub fn renameRoll(calibrations: *Calibrations, io: Io, from: []const u8, to: []const u8) !void {
        if (std.mem.eql(u8, from, to)) return;
        var found = false;
        for (calibrations.scanners) |scanner| {
            for (scanner.rolls) |measurement| {
                if (std.mem.eql(u8, measurement.roll, from)) {
                    found = true;
                    for (scanner.rolls) |other| {
                        if (std.mem.eql(u8, other.roll, to)) return error.RollExists;
                    }
                }
            }
        }
        if (!found) return;
        const a = calibrations.arena.allocator();
        const name = try a.dupe(u8, to);
        const scanners = try a.dupe(Scanner, calibrations.scanners);
        for (scanners) |*scanner| {
            const measured = try a.dupe(Measurement, scanner.rolls);
            for (measured) |*measurement| {
                if (std.mem.eql(u8, measurement.roll, from)) measurement.roll = name;
            }
            scanner.rolls = measured;
        }
        try calibrations.saveRenamedRoll(io, from, to);
        calibrations.scanners = scanners;
    }

    /// Changes the saved identity too, so later writes still match its unknown keys.
    fn saveRenamedRoll(calibrations: *Calibrations, io: Io, from: []const u8, to: []const u8) !void {
        const path = calibrations.path orelse return;
        var temporary: std.heap.ArenaAllocator = .init(calibrations.arena.child_allocator);
        defer temporary.deinit();
        const a = temporary.allocator();
        const bytes = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_bytes));
        const file = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{ .parse_numbers = false });
        // The file might have changed since load. Refuse a different layout rather than
        // writing the old measurements over something we no longer recognise.
        if (file != .object) return error.CalibrationChanged;
        const scanners = file.object.get("scanners") orelse return error.CalibrationChanged;
        if (scanners != .array) return error.CalibrationChanged;
        var found = false;
        for (scanners.array.items) |scanner| {
            if (scanner != .object) return error.CalibrationChanged;
            const measured = scanner.object.get("rolls") orelse return error.CalibrationChanged;
            if (measured != .array) return error.CalibrationChanged;
            for (measured.array.items) |*measurement| {
                if (measurement.* != .object) return error.CalibrationChanged;
                const name = measurement.object.getPtr("roll") orelse return error.CalibrationChanged;
                if (name.* != .string) return error.CalibrationChanged;
                if (std.mem.eql(u8, name.string, from)) {
                    name.* = .{ .string = to };
                    found = true;
                }
            }
        }
        if (!found) return error.CalibrationChanged;
        try json_file.write(calibrations.arena.child_allocator, io, path, file);
    }

    fn save(calibrations: *Calibrations, io: Io) !void {
        const path = calibrations.path orelse return;
        try json_file.write(calibrations.arena.child_allocator, io, path, File{ .scanners = calibrations.scanners });
    }
};

/// Works out a scanner's factors from one roll of a stock whose datasheet gammas are `gamma` (R,
/// G, B). `slopes` are the frames' neutral slopes, relative to green. Returns null with fewer than
/// `min_frames` frames.
pub fn measure(slopes: []const [3]f32, gamma: [3]f32) ?[3]f32 {
    if (slopes.len < min_frames) return null;
    var scratch: [max_frames]f32 = undefined;
    const medians = stats.channelMedian(slopes, &scratch).?;
    var result: [3]f32 = undefined;
    for (&result, medians, datasheetSlopes(gamma)) |*r, m, d| r.* = m / d;
    return result;
}

/// Returns a stock's layer slopes, relative to green, on a scanner with `scanner_factors`: what its
/// datasheet gammas say, times the scanner's factors.
pub fn stockSlopes(scanner_factors: [3]f32, gamma: [3]f32) [3]f32 {
    var result: [3]f32 = undefined;
    for (&result, scanner_factors, datasheetSlopes(gamma)) |*r, f, d| r.* = f * d;
    return result;
}

/// The slopes that bring each layer to green's contrast, going by the datasheet: green's gamma
/// over the layer's.
fn datasheetSlopes(gamma: [3]f32) [3]f32 {
    return .{ gamma[1] / gamma[0], 1, gamma[1] / gamma[2] };
}

/// More frames than any roll has, and more rolls than anyone calibrates from.
const max_frames = 512;
const max_rolls = 256;
const max_bytes = json_file.max_bytes;

test "one roll calibrates the scanner, and the factors carry to another stock" {
    // Superia X-TRA 400's gammas, and slopes like the ones our V200 gets from it.
    const superia = [3]f32{ 0.610, 0.665, 0.696 };
    const slopes = [_][3]f32{
        .{ 1.12, 1, 0.79 }, .{ 1.30, 1, 0.90 }, .{ 1.47, 1, 0.88 },
        .{ 1.29, 1, 0.99 }, .{ 1.34, 1, 0.89 }, .{ 1.40, 1, 0.86 },
    };
    const f = measure(&slopes, superia).?;
    try std.testing.expectApproxEqAbs(@as(f32, 1), f[1], 1e-6);
    // The roll's own stock gets the roll's median slopes back.
    const back = stockSlopes(f, superia);
    try std.testing.expectApproxEqAbs(@as(f32, 1.32), back[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 0.885), back[2], 1e-3);
    // Another stock gets its own datasheet ratios, scaled the same way.
    const portra = [3]f32{ 0.547, 0.549, 0.635 };
    const other = stockSlopes(f, portra);
    try std.testing.expectApproxEqAbs(back[0] * (0.549 / 0.547) / (0.665 / 0.610), other[0], 1e-4);
    try std.testing.expectEqual(@as(?[3]f32, null), measure(slopes[0..3], superia));
}

test "calibrations keep one measurement per roll, and the median over rolls" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const library = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(library);

    var calibrations: Calibrations = try .load(gpa, io, library);
    try std.testing.expectEqual(@as(?[3]f32, null), calibrations.factors("Epson Perfection V200"));
    try calibrations.add(io, "Epson Perfection V200", .{ .roll = "Roll 002", .stock = "Fujifilm Superia X-TRA 400", .frames = 6, .factors = .{ 1.2, 1, 0.9 } });
    try calibrations.add(io, "Epson Perfection V200", .{ .roll = "Roll 003", .stock = "Kodak Portra 400", .frames = 36, .factors = .{ 1.4, 1, 0.8 } });
    try calibrations.add(io, "Epson Perfection V200", .{ .roll = "Roll 002", .stock = "Fujifilm Superia X-TRA 400", .frames = 6, .factors = .{ 1.3, 1, 1.0 } });
    try calibrations.add(io, "Epson Perfection V750", .{ .roll = "School 1", .stock = "Kodak Gold 200", .frames = 24, .factors = .{ 1.1, 1, 0.95 } });
    calibrations.deinit();

    var again: Calibrations = try .load(gpa, io, library);
    defer again.deinit();
    try std.testing.expectEqual(@as(usize, 2), again.rolls("Epson Perfection V200").len);
    const v200 = again.factors("Epson Perfection V200").?;
    try std.testing.expectApproxEqAbs(@as(f32, 1.35), v200[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.9), v200[2], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.1), again.factors("Epson Perfection V750").?[0], 1e-6);
}

test "an unreadable calibration.json is moved aside, not written over" {
    // The warning about the file is expected.
    std.testing.log_level = .err;
    defer std.testing.log_level = .warn;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const library = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(library);
    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = "{ not json" });
    var calibrations: Calibrations = try .load(gpa, io, library);
    defer calibrations.deinit();
    try calibrations.add(io, "EPSON Perfection V200", .{ .roll = "Roll 1", .stock = "Kodak Gold 200", .frames = 36, .factors = .{ 1.4, 1, 0.9 } });
    const kept = try tmp.dir.readFileAlloc(io, file_name ++ unreadable_suffix, gpa, .limited(max_bytes));
    defer gpa.free(kept);
    try std.testing.expectEqualStrings("{ not json", kept);
}

test "renaming refuses to replace another roll's calibration" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const library = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(library);
    var calibrations = try Calibrations.load(gpa, io, library);
    defer calibrations.deinit();
    for ([_][]const u8{ "Original", "Taken" }) |name| {
        try calibrations.add(io, "Epson", .{ .roll = name, .stock = "Gold", .frames = 24, .factors = .{ 1.2, 1, 0.8 } });
    }
    const before = try tmp.dir.readFileAlloc(io, file_name, gpa, .limited(max_bytes));
    defer gpa.free(before);
    try std.testing.expectError(error.RollExists, calibrations.renameRoll(io, "Original", "Taken"));
    try std.testing.expectEqualStrings("Original", calibrations.rolls("Epson")[0].roll);
    const after = try tmp.dir.readFileAlloc(io, file_name, gpa, .limited(max_bytes));
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
    // A roll without measurements does not need to write the calibration file.
    try tmp.dir.createDir(io, file_name ++ json_file.partial_suffix, .default_dir);
    try calibrations.renameRoll(io, "Unmeasured", "New name");
}

test "a renamed measurement keeps unknown keys when measured again" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const library = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(library);
    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data =
        \\{"scanners":[{"name":"Epson","rolls":[{"roll":"Original","stock":"Gold",
        \\"frames":24,"factors":[1.2,1,0.8],"future":42}]}]}
    });
    var calibrations = try Calibrations.load(gpa, io, library);
    defer calibrations.deinit();
    try calibrations.renameRoll(io, "Original", "New name");
    try calibrations.add(io, "Epson", .{ .roll = "New name", .stock = "Gold", .frames = 25, .factors = .{ 1.3, 1, 0.85 } });
    const bytes = try tmp.dir.readFileAlloc(io, file_name, gpa, .limited(max_bytes));
    defer gpa.free(bytes);
    const file = try std.json.parseFromSlice(std.json.Value, gpa, bytes, .{});
    defer file.deinit();
    const measured = file.value.object.get("scanners").?.array.items[0].object.get("rolls").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), measured.len);
    try std.testing.expectEqualStrings("New name", measured[0].object.get("roll").?.string);
    try std.testing.expectEqual(@as(i64, 42), measured[0].object.get("future").?.integer);
}
