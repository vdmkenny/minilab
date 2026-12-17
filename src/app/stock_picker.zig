//! Group stock names for browsing without changing the strings saved on rolls.

const std = @import("std");
const labels = @import("labels.zig");
const gui = @import("../ui/gui.zig");
const c = @import("c");
const i18n = @import("../i18n/i18n.zig");
const theme = @import("../ui/theme.zig");

/// The last item clears a stock. An unrecognised name stays visible but has no menu index.
pub fn current(names: []const []const u8, saved: ?[]const u8) ?usize {
    const stock = saved orelse return names.len - 1;
    for (names[0 .. names.len - 1], 0..) |name, i| if (std.mem.eql(u8, name, stock)) return i;
    return null;
}

const Entry = struct {
    index: usize,
    brand: []const u8,
    film: []const u8,

    fn lessThan(_: void, a: Entry, b: Entry) bool {
        return switch (std.ascii.orderIgnoreCase(a.brand, b.brand)) {
            .lt => true,
            .gt => false,
            .eq => std.ascii.lessThanIgnoreCase(a.film, b.film),
        };
    }
};

fn brandOf(name: []const u8) []const u8 {
    // A respool belongs under the name on the box, not the maker of the underlying film.
    if (labels.findStock(name)) |choice| if (choice.preset) |stock| {
        if (std.mem.eql(u8, name, stock.name)) return stock.maker;
    };
    for ([_][]const u8{ "Reflx Lab", "Kosmo Foto", "Optik Oldschool" }) |brand| {
        if (std.mem.startsWith(u8, name, brand)) return brand;
    }
    if (std.mem.startsWith(u8, name, "LomoChrome ")) return "Lomography";
    return name[0 .. std.mem.findScalar(u8, name, ' ') orelse name.len];
}

fn group(names: []const []const u8, buffer: []Entry) []const Entry {
    const entries = buffer[0..names.len];
    for (entries, names, 0..) |*entry, name, i| {
        const end = if (std.mem.endsWith(u8, name, ")")) std.mem.find(u8, name, " (") orelse name.len else name.len;
        entry.* = .{ .index = i, .brand = brandOf(name), .film = name[0..end] };
    }
    // Stable order keeps development times and push ratings in catalogue order.
    std.mem.sort(Entry, entries, {}, Entry.lessThan);
    return entries;
}

fn select(name: []const u8, chosen: bool) bool {
    return c.ImGui_SelectableEx(gui.print("{s}", .{name}).ptr, chosen, 0, gui.vec2(0, 0));
}

fn browse(names: []const []const u8, chosen: ?usize) ?usize {
    const last = names.len - 1;
    var buffer: [labels.stock_choices.len]Entry = undefined;
    const entries = group(names[0..last], &buffer);
    var i: usize = 0;
    while (i < entries.len) {
        const start = i;
        const brand = entries[i].brand;
        while (i < entries.len and std.mem.eql(u8, entries[i].brand, brand)) i += 1;
        if (!c.ImGui_BeginMenu(gui.print("{s}", .{brand}).ptr)) continue;
        defer c.ImGui_EndMenu();
        var j = start;
        while (j < i) {
            const first = j;
            const film = entries[j].film;
            while (j < i and std.mem.eql(u8, entries[j].film, film)) j += 1;
            const variants = j - first > 1;
            if (variants and !c.ImGui_BeginMenu(gui.print("{s}", .{film}).ptr)) continue;
            defer if (variants) c.ImGui_EndMenu();
            for (entries[first..j]) |entry| {
                const name = names[entry.index];
                const text = if (variants and name.len > film.len) name[film.len + 2 .. name.len - 1] else name;
                if (select(text, chosen == entry.index)) return entry.index;
            }
        }
    }
    return if (select(names[last], chosen == last)) last else null;
}

/// What's typed into the open searchable drop-down. Only one can be open at a time.
var search_buffer: [64:0]u8 = @splat(0);

pub fn draw(items: []const []const u8, chosen: ?usize, preview: []const u8, hint: [:0]const u8) ?usize {
    if (!gui.beginCombo("stock", preview, 0, .tall)) return null;
    defer gui.endCombo();
    if (c.ImGui_IsWindowAppearing()) {
        search_buffer = @splat(0);
        c.ImGui_SetKeyboardFocusHere();
    }
    c.ImGui_SetNextItemWidth(-std.math.floatMin(f32));
    const entered = c.ImGui_InputTextWithHint("##search", hint.ptr, &search_buffer, search_buffer.len + 1, c.ImGuiInputTextFlags_EnterReturnsTrue);
    const query = std.mem.sliceTo(&search_buffer, 0);
    if (std.mem.trim(u8, query, " ").len == 0) return browse(items, chosen);
    var picked: ?usize = null;
    var first: ?usize = null;
    for (items, 0..) |item, i| {
        if (!gui.matchesWords(item, query)) continue;
        if (first == null) first = i;
        if (select(item, i == chosen)) picked = i;
    }
    if (first == null) gui.textColored(theme.colors.text_tertiary, i18n.t.gui.no_matches);
    if (entered and picked == null) {
        if (first) |i| {
            picked = i;
            c.ImGui_CloseCurrentPopup();
        }
    }
    return picked;
}

test "a saved stock survives browsing and saving an unrelated roll field" {
    const roll = @import("minilab").roll;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_][]const u8{ "Kodak Portra 800 (push 1, EI 1600)", "Kodak Ektacolor Pro 400", "My stock (9 min)" }) |name| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(dir);
        var original = try roll.Roll.create(gpa, io, dir, .{ .name = "Test", .stock = name, .stock_corrections = false });
        defer original.close();
        var loaded = try roll.Roll.open(gpa, io, original.path);
        defer loaded.close();
        var names: [labels.stock_choices.len + 1][]const u8 = undefined;
        const items = labels.stockNames(loaded.info.kind, "None", &names);
        var entries: [labels.stock_choices.len]Entry = undefined;
        _ = group(items[0 .. items.len - 1], &entries);
        if (current(items, loaded.info.stock)) |i| try std.testing.expectEqualStrings(name, items[i]);
        loaded.info.camera = "Test camera";
        try loaded.saveInfo(io);
        var again = try roll.Roll.open(gpa, io, loaded.path);
        defer again.close();
        try std.testing.expectEqualStrings(name, again.info.stock.?);
        try std.testing.expect(!again.info.stock_corrections);
    }
}

test "an unknown saved stock is not the None choice" {
    const items = [_][]const u8{ "Kodak Portra 400", "None" };
    try std.testing.expectEqual(@as(?usize, 0), current(&items, "Kodak Portra 400"));
    try std.testing.expectEqual(@as(?usize, 1), current(&items, null));
    try std.testing.expectEqual(@as(?usize, null), current(&items, "My stock (9 min)"));
}

test "browsing keeps original indices, groups variants and uses the brand on the box" {
    const items = [_][]const u8{ "Kodak Portra 800", "Reflx Lab 500T", "Kodak Portra 800 (push 1, EI 1600)", "Eastman Double-X 5222" };
    var buffer: [items.len]Entry = undefined;
    const entries = group(&items, &buffer);
    try std.testing.expectEqualStrings("Kodak", entries[0].brand);
    try std.testing.expectEqualStrings("Reflx Lab", entries[3].brand);
    try std.testing.expectEqualStrings(entries[1].film, entries[2].film);
    for (entries, [_]usize{ 3, 0, 2, 1 }) |entry, index| try std.testing.expectEqual(index, entry.index);
}
