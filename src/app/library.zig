//! The library as the app keeps it in memory: the rolls in a folder, and their thumbnails on the
//! GPU.

const std = @import("std");
const c = @import("c");
const minilab = @import("minilab");
const Texture = @import("../platform/texture.zig").Texture;
const display_colour = @import("../platform/display_colour.zig");
const trash = @import("../platform/trash.zig");

const image = minilab.image;
const roll = minilab.roll;
const gui = @import("../ui/gui.zig");
const labels = @import("labels.zig");

pub const Key = struct { roll: usize, frame: usize };

pub const Library = struct {
    /// The values `which` has across the rolls, newest first, to suggest when filling it in.
    /// They last for this frame.
    pub fn suggestions(library: *const Library, which: roll.Detail) []const []const u8 {
        return roll.detailValues(gui.frameAllocator(), library.rolls.items, which) catch &.{};
    }

    path: []const u8,
    /// The user's home folder, if known: Linux's Trash is in it.
    home: ?[]const u8,
    /// The path as the interface shows it, with the home folder as ~.
    label: []const u8,
    rolls: std.ArrayList(roll.Roll) = .empty,
    thumbnails: std.AutoHashMapUnmanaged(Key, Texture) = .empty,
    /// When the display's colours change, the thumbnails are made again in them.
    display: display_colour.Watch = .{},
    /// Thumbnails that have been asked for but aren't made yet.
    wanted: std.ArrayList(Key) = .empty,
    /// Thumbnails that couldn't be made. They aren't tried again until their frame changes.
    failed: std.AutoHashMapUnmanaged(Key, void) = .empty,
    /// The looks frames can be developed with: the built-in ones, and the LUTs and fitted looks
    /// in the library's Looks folder.
    looks: minilab.look.Catalog,
    /// The scanners calibrated against the film makers' datasheets, for Stock balance.
    calibrations: minilab.calibration.Calibrations,
    /// The user's changes to raw setup, per scanner.
    scanner_settings: minilab.scanner_settings.Settings,
    /// Thumbnails dropped during a frame. ImGui may still draw them in that frame, so they're only
    /// released once it has been drawn (`releaseRetired`).
    retired: std.ArrayList(Texture) = .empty,
    /// What the library's folders looked like on disk when `refresh` last looked, or null before
    /// it first does.
    on_disk: ?u64 = null,
    gpa: std.mem.Allocator,

    /// Loads the library at `path`. `home` is the user's home folder, used for the label.
    pub fn load(gpa: std.mem.Allocator, io: std.Io, path: []const u8, home: ?[]const u8) !Library {
        const label = try labelOf(gpa, path, home);
        errdefer gpa.free(label);
        const owned_home = if (home) |h| try gpa.dupe(u8, h) else null;
        errdefer if (owned_home) |h| gpa.free(h);
        const owned_path = try gpa.dupe(u8, path);
        errdefer gpa.free(owned_path);
        var looks: minilab.look.Catalog = try .init(gpa, path);
        errdefer looks.deinit(gpa);
        var calibrations: minilab.calibration.Calibrations = try .load(gpa, io, path);
        errdefer calibrations.deinit();
        var scanner_settings: minilab.scanner_settings.Settings = try .load(gpa, io, path);
        errdefer scanner_settings.deinit();
        return .{
            .path = owned_path,
            .home = owned_home,
            .label = label,
            .looks = looks,
            .calibrations = calibrations,
            .scanner_settings = scanner_settings,
            .rolls = try roll.listRolls(gpa, io, path),
            .gpa = gpa,
        };
    }

    /// The library's path as the interface shows it: with the home folder as ~ when it's inside
    /// it. "/home/al" doesn't make "/home/alice" into "~ice".
    fn labelOf(gpa: std.mem.Allocator, path: []const u8, home: ?[]const u8) ![]u8 {
        if (home) |h| if (h.len > 0 and std.mem.startsWith(u8, path, h)) {
            if (path.len == h.len or std.fs.path.isSep(path[h.len])) return std.mem.concat(gpa, u8, &.{ "~", path[h.len..] });
        };
        return gpa.dupe(u8, path);
    }

    pub fn deinit(library: *Library, gpa: std.mem.Allocator, gpu: *c.SDL_GPUDevice) void {
        library.forgetThumbnails();
        library.releaseRetired(gpu);
        library.retired.deinit(gpa);
        library.failed.deinit(gpa);
        library.thumbnails.deinit(gpa);
        library.wanted.deinit(gpa);
        for (library.rolls.items) |*r| r.close();
        library.rolls.deinit(gpa);
        library.looks.deinit(gpa);
        library.calibrations.deinit();
        library.scanner_settings.deinit();
        gpa.free(library.path);
        if (library.home) |h| gpa.free(h);
        gpa.free(library.label);
    }

    /// Forgets the thumbnails of the frames developed with `id`, after the look changed.
    pub fn lookChanged(library: *Library, gpa: std.mem.Allocator, id: minilab.look.Id) void {
        library.looks.forget(gpa, id);
        for (library.rolls.items, 0..) |r, i| {
            for (r.frames.items, 0..) |frame, j| {
                if (frame.developed and frame.look.eql(&id)) library.invalidate(.{ .roll = i, .frame = j });
            }
        }
    }

    fn forgetThumbnails(library: *Library) void {
        var each = library.thumbnails.valueIterator();
        while (each.next()) |t| library.retire(t.*);
        library.thumbnails.clearRetainingCapacity();
        library.wanted.clearRetainingCapacity();
        library.failed.clearRetainingCapacity();
    }

    /// Keeps `texture` until the frame has been drawn. If there's no memory to keep it, it stays on
    /// the GPU until the app ends, rather than being released while it might still be drawn.
    /// The views use it too, for a texture they replace after this frame has already drawn it.
    pub fn retire(library: *Library, texture: Texture) void {
        library.retired.append(library.gpa, texture) catch std.log.warn("a texture stays on the GPU: out of memory", .{});
    }

    /// Releases the thumbnails dropped during the frame that was just drawn.
    pub fn releaseRetired(library: *Library, gpu: *c.SDL_GPUDevice) void {
        for (library.retired.items) |*t| t.release(gpu);
        library.retired.clearRetainingCapacity();
    }

    /// Reads the rolls again, after one was added or changed.
    pub fn reload(library: *Library, gpa: std.mem.Allocator, io: std.Io) !void {
        // Read the new list first, so if that fails the old one is still good.
        const rolls = try roll.listRolls(gpa, io, library.path);
        library.forgetThumbnails();
        for (library.rolls.items) |*r| r.close();
        library.rolls.deinit(gpa);
        library.rolls = rolls;
    }

    /// Display names and existing folders are reserved, even after a roll was renamed.
    pub fn nameUsed(library: *const Library, value: []const u8, except: ?usize) bool {
        const name = std.mem.trim(u8, value, roll.field_whitespace);
        for (library.rolls.items, 0..) |r, i| {
            if (except == i) continue;
            if (std.ascii.eqlIgnoreCase(name, std.mem.trim(u8, r.info.name, roll.field_whitespace)) or
                std.ascii.eqlIgnoreCase(name, std.fs.path.basename(r.path))) return true;
        }
        return false;
    }

    /// Renames the roll and its calibration measurements without moving its folder.
    pub fn renameRoll(library: *Library, io: std.Io, index: usize, name: []const u8) !void {
        if (index >= library.rolls.items.len) return error.RollNotFound;
        if (library.nameUsed(name, index)) return error.RollExists;
        const r = &library.rolls.items[index];
        const previous = r.info.name;
        try r.setName(io, name);
        library.calibrations.renameRoll(io, previous, r.info.name) catch |err| {
            r.setName(io, previous) catch |restore_err| {
                std.log.err("can't restore {s} after saving its calibration failed: {t}", .{ previous, restore_err });
                return restore_err;
            };
            return err;
        };
    }

    /// Reads the rolls again if the library changed on disk since the last look, say from rolls
    /// added by `minilab import` or in the Finder, or frames added to one.
    pub fn refresh(library: *Library, gpa: std.mem.Allocator, io: std.Io) void {
        const now = library.fingerprint(io) catch return;
        const before = library.on_disk;
        library.on_disk = now;
        if (before == null or before.? == now) return;
        library.reload(gpa, io) catch |err| std.log.err("can't read the library again: {t}", .{err});
    }

    /// A fingerprint of the library's folders: the time of the library's folder, and for each
    /// folder in it, whether it's a roll and the names of its frames' files. Adding, removing or
    /// renaming a roll or a frame changes it. Saving a roll's or a frame's file doesn't, so the
    /// app's own saves don't count.
    fn fingerprint(library: *const Library, io: std.Io) !u64 {
        const cwd = std.Io.Dir.cwd();
        var dir = try cwd.openDir(io, library.path, .{ .iterate = true });
        defer dir.close(io);
        // The folders come in no set order, so their hashes are added up rather than chained.
        var sum: u64 = std.hash.Wyhash.hash(0, std.mem.asBytes(&(try dir.stat(io)).mtime.nanoseconds));
        var each = dir.iterate();
        while (try each.next(io)) |entry| {
            if (entry.kind != .directory) continue;
            var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const info = std.fmt.bufPrint(&path_buffer, "{s}/{s}", .{ entry.name, roll.info_file }) catch continue;
            const is_roll = if (dir.access(io, info, .{})) |_| true else |_| false;
            var names: u64 = @intFromBool(is_roll);
            const frames_path = std.fmt.bufPrint(&path_buffer, "{s}/{s}", .{ entry.name, roll.frames_dir }) catch continue;
            if (dir.openDir(io, frames_path, .{ .iterate = true })) |opened| {
                var frames_folder = opened;
                defer frames_folder.close(io);
                var frame_files = frames_folder.iterate();
                while (frame_files.next(io) catch null) |file| {
                    // A file on its way to replacing a frame's file isn't a change yet.
                    if (std.mem.endsWith(u8, file.name, minilab.json_file.partial_suffix)) continue;
                    names +%= std.hash.Wyhash.hash(1, file.name);
                }
            } else |_| {}
            sum +%= std.hash.Wyhash.hash(names, entry.name);
        }
        return sum;
    }

    /// Moves roll `index` (its folder, with its scans, settings and exports) to the system's Trash,
    /// and reads the rolls again.
    pub fn trashRoll(library: *Library, gpa: std.mem.Allocator, io: std.Io, index: usize) !void {
        // The Trash needs the full path: a library opened as `--library Rolls` has a relative one,
        // and Windows deletes for good what it's given that way. The folder it's in is resolved,
        // not the roll's own, so a roll that's a link is trashed as the link.
        const given = library.rolls.items[index].path;
        const parent = try std.Io.Dir.cwd().realPathFileAlloc(io, std.fs.path.dirname(given) orelse ".", gpa);
        defer gpa.free(parent);
        const path = try std.fs.path.join(gpa, &.{ parent, std.fs.path.basename(given) });
        defer gpa.free(path);
        try trash.move(gpa, io, path, library.home);
        try library.reload(gpa, io);
    }

    /// The index of the roll in the folder at `path`.
    pub fn find(library: *const Library, path: []const u8) ?usize {
        for (library.rolls.items, 0..) |r, i| {
            if (std.mem.eql(u8, r.path, path)) return i;
        }
        return null;
    }

    /// The scanner or camera a roll was made with, under the name its calibration uses.
    pub fn scannerOf(info: roll.Info) ?[]const u8 {
        return info.scanner orelse info.camera;
    }

    /// The layer slopes of the roll's stock on the roll's scanner, for Stock balance. You only get
    /// them when the stock has a preset with gammas, its corrections are on, and the scanner is
    /// calibrated.
    pub fn stockSlopes(library: *const Library, rl: *const roll.Roll) ?[3]f32 {
        if (rl.info.kind != .colour_negative or !rl.info.stock_corrections) return null;
        const gamma = labels.stockGamma(rl.info.stock) orelse return null;
        const factors = library.calibrations.factors(scannerOf(rl.info) orelse return null) orelse return null;
        return minilab.calibration.stockSlopes(factors, gamma);
    }

    /// The curves of the roll's stock on the roll's scanner, for frames of film `kind`. Null when
    /// the stock has no curves, its corrections are off, or the film is a different kind.
    pub fn stockCurves(library: *const Library, rl: *const roll.Roll, kind: minilab.develop.FilmKind) ?minilab.stock_curves.Curves {
        if (!rl.info.stock_corrections) return null;
        const choice = labels.findStock(rl.info.stock orelse return null) orelse return null;
        const preset = choice.preset orelse return null;
        if (choice.kind != kind) return null;
        // Each layer's density relative to Status M. Green is taken to read Status M, and the
        // others are scaled by the scanner's calibration. Without a calibration, they all count as
        // Status M.
        var scale: [3]f32 = @splat(1);
        if (scannerOf(rl.info)) |scanner| if (library.calibrations.factors(scanner)) |factors| {
            for (&scale, factors) |*s, f| s.* = if (f > 0) 1 / f else 1;
        };
        return minilab.stock_curves.of(preset.*, scale);
    }

    /// What `importScans` added: the frames from index `first` onwards, from `files` files.
    pub const Imported = struct { first: usize, files: usize };

    /// Adds the scans at `paths` (PNM, TIFF, camera RAW, or finished JPEGs, which are copied) to
    /// roll `index` as new frames, in the order given: one frame per scan, or one per frame on a
    /// strip. A camera roll's frames are divided by its flat field. A scan that can't be read is
    /// logged and skipped.
    pub fn importScans(library: *Library, gpa: std.mem.Allocator, io: std.Io, index: usize, paths: []const []const u8) Imported {
        const r = &library.rolls.items[index];
        var imported: Imported = .{ .first = r.frames.items.len, .files = 0 };
        var flat = r.flatField(gpa, io) catch |err| {
            std.log.err("can't read the flat field of {s}: {t}", .{ r.info.name, err });
            return imported;
        };
        defer if (flat) |*f| f.deinit(gpa);
        for (paths) |path| {
            _ = r.importFile(gpa, io, path, if (flat) |*f| f else null, .copy) catch |err| {
                std.log.err("can't add {s} to {s}: {t}", .{ path, r.info.name, err });
                continue;
            };
            imported.files += 1;
        }
        return imported;
    }

    /// Forgets one frame's thumbnail, after its settings changed.
    pub fn invalidate(library: *Library, key: Key) void {
        if (library.thumbnails.fetchRemove(key)) |entry| library.retire(entry.value);
        _ = library.failed.remove(key);
    }

    /// Returns the thumbnail for `key`. Returns null if it isn't made yet (it's then asked for) or
    /// couldn't be made.
    pub fn thumbnail(library: *Library, gpa: std.mem.Allocator, key: Key) ?Texture {
        if (library.display.changed()) library.forgetThumbnails();
        if (library.thumbnails.get(key)) |t| return t;
        if (library.failed.contains(key)) return null;
        for (library.wanted.items) |w| if (std.meta.eql(w, key)) return null;
        library.wanted.append(gpa, key) catch {};
        return null;
    }

    /// Makes one of the wanted thumbnails.
    pub fn work(library: *Library, gpa: std.mem.Allocator, io: std.Io, gpu: *c.SDL_GPUDevice) void {
        const key = library.wanted.pop() orelse return;
        const texture = makeThumbnail(library, gpa, io, gpu, key) catch |err| {
            std.log.warn("thumbnail of roll {d} frame {d}: {t}", .{ key.roll, key.frame, err });
            library.failed.put(gpa, key, {}) catch {};
            return;
        };
        library.thumbnails.put(gpa, key, texture) catch {};
    }
};

fn makeThumbnail(library: *Library, gpa: std.mem.Allocator, io: std.Io, gpu: *c.SDL_GPUDevice, key: Key) !Texture {
    const r = &library.rolls.items[key.roll];
    const settings = r.frames.items[key.frame];
    var scan = try r.frameThumbnail(gpa, io, key.frame);
    defer scan.deinit(gpa);

    const pixels = try gpa.alloc([4]u8, scan.pixels.len);
    defer gpa.free(pixels);
    if (!settings.developed) {
        // Undeveloped frames show the film as it is, on a light table.
        const gain = if (r.baseFor(key.frame)) |base| minilab.light_table.gainForBase(base) else minilab.light_table.gainForScan(scan);
        minilab.light_table.toScreen(scan.pixels, gain, pixels);
    } else {
        // A thumbnail is usually too small for dust to show, and then this leaves it as it is. So
        // it doesn't read the infrared plane: infrared dust removal finds dust by its shape here.
        var cleaned = (try settings.settings.withoutDust(gpa, scan, null, @max(scan.width, scan.height))).scan;
        defer if (cleaned) |*s| s.deinit(gpa);
        var rendered = try minilab.look.render(gpa, cleaned orelse scan, settings.settings, try library.looks.resolve(gpa, io, settings.look));
        defer rendered.deinit(gpa);
        minilab.encode.toRgba8(rendered, pixels);
    }
    return Texture.upload(gpu, @intCast(scan.width), @intCast(scan.height), pixels, .srgb);
}

test "the library's label has ~ for the home folder, and only for it" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { path: []const u8, home: ?[]const u8, label: []const u8 }{
        .{ .path = "/home/al/Pictures/Rolls", .home = "/home/al", .label = "~/Pictures/Rolls" },
        .{ .path = "/home/al", .home = "/home/al", .label = "~" },
        .{ .path = "/home/alice/Pictures/Rolls", .home = "/home/al", .label = "/home/alice/Pictures/Rolls" },
        .{ .path = "/mnt/Rolls", .home = null, .label = "/mnt/Rolls" },
    };
    for (cases) |case| {
        const label = try Library.labelOf(gpa, case.path, case.home);
        defer gpa.free(label);
        try std.testing.expectEqualStrings(case.label, label);
    }
}

test "renamed display names and original folders remain reserved in the library" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(folder);
    var first = try roll.Roll.create(gpa, io, folder, .{ .name = "First" });
    const first_path = try gpa.dupe(u8, first.path);
    defer gpa.free(first_path);
    first.close();
    var second = try roll.Roll.create(gpa, io, folder, .{ .name = "Second" });
    second.close();
    var library = try Library.load(gpa, io, folder, null);
    defer library.deinit(gpa, undefined);
    const index = library.find(first_path).?;
    try std.testing.expectError(error.RollExists, library.renameRoll(io, index, " second "));
    try library.renameRoll(io, index, " New name ");
    try std.testing.expectEqualStrings("New name", library.rolls.items[index].info.name);
    try std.testing.expectEqualStrings(first_path, library.rolls.items[index].path);
    try std.testing.expect(library.nameUsed("new NAME", null));
    try std.testing.expect(library.nameUsed("First", null));
    try std.testing.expect(!library.nameUsed("First", index));
    try library.reload(gpa, io);
    try std.testing.expectEqualStrings("New name", library.rolls.items[library.find(first_path).?].info.name);
}

test "renaming a calibrated roll keeps one measurement per scanner after measuring it again" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(folder);
    var made = try roll.Roll.create(gpa, io, folder, .{ .name = "Original" });
    made.close();
    var library = try Library.load(gpa, io, folder, null);
    defer library.deinit(gpa, undefined);
    for ([_][]const u8{ "Epson", "Camera" }) |scanner| {
        try library.calibrations.add(io, scanner, .{ .roll = "Original", .stock = "Gold", .frames = 24, .factors = .{ 1.2, 1, 0.8 } });
        try library.calibrations.add(io, scanner, .{ .roll = "Other roll", .stock = "Portra", .frames = 36, .factors = .{ 1.4, 1, 0.9 } });
    }
    try library.renameRoll(io, 0, " New name ");
    var reopened = try Library.load(gpa, io, folder, null);
    defer reopened.deinit(gpa, undefined);
    for ([_][]const u8{ "Epson", "Camera" }) |scanner| {
        const measured = reopened.calibrations.rolls(scanner);
        try std.testing.expectEqual(@as(usize, 2), measured.len);
        try std.testing.expectEqualStrings("New name", measured[0].roll);
        try std.testing.expectEqualStrings("Gold", measured[0].stock);
        try std.testing.expectEqual(@as(u32, 24), measured[0].frames);
        try std.testing.expectEqual([3]f32{ 1.2, 1, 0.8 }, measured[0].factors);
        try std.testing.expectEqualStrings("Other roll", measured[1].roll);
        try reopened.calibrations.add(io, scanner, .{ .roll = "New name", .stock = "Gold", .frames = 25, .factors = .{ 1.3, 1, 0.85 } });
        try std.testing.expectEqual(@as(usize, 2), reopened.calibrations.rolls(scanner).len);
    }
}

test "failed roll or calibration saves keep both names and files unchanged" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ false, true }) |block_calibration| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const folder = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(folder);
        var made = try roll.Roll.create(gpa, io, folder, .{ .name = "Original" });
        made.close();
        var library = try Library.load(gpa, io, folder, null);
        defer library.deinit(gpa, undefined);
        try library.calibrations.add(io, "Epson", .{ .roll = "Original", .stock = "Gold", .frames = 24, .factors = .{ 1.2, 1, 0.8 } });
        const info = "Original/" ++ roll.info_file;
        const calibration_file = minilab.calibration.file_name;
        const before_roll = try tmp.dir.readFileAlloc(io, info, gpa, .limited(minilab.json_file.max_bytes));
        defer gpa.free(before_roll);
        const before_calibration = try tmp.dir.readFileAlloc(io, calibration_file, gpa, .limited(minilab.json_file.max_bytes));
        defer gpa.free(before_calibration);
        const blocked = try std.mem.concat(gpa, u8, &.{ if (block_calibration) calibration_file else info, minilab.json_file.partial_suffix });
        defer gpa.free(blocked);
        try tmp.dir.createDir(io, blocked, .default_dir);
        try library.renameRoll(io, 0, "Original");
        var failed = false;
        library.renameRoll(io, 0, "New name") catch {
            failed = true;
        };
        try std.testing.expect(failed);
        try std.testing.expectEqualStrings("Original", library.rolls.items[0].info.name);
        try std.testing.expectEqualStrings("Original", library.calibrations.rolls("Epson")[0].roll);
        const after_roll = try tmp.dir.readFileAlloc(io, info, gpa, .limited(minilab.json_file.max_bytes));
        defer gpa.free(after_roll);
        const after_calibration = try tmp.dir.readFileAlloc(io, calibration_file, gpa, .limited(minilab.json_file.max_bytes));
        defer gpa.free(after_calibration);
        try std.testing.expectEqualStrings(before_roll, after_roll);
        try std.testing.expectEqualStrings(before_calibration, after_calibration);
    }
}
