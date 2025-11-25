//! Omparse 1.1.0

const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const StringHashMap = std.StringHashMap;
const io = std.io;

const Self = @This();

pub const Error = error{
    FlagStartsWithHyphen,
    FlagAlreadyExists,
    FlagDoesNotExist,
    MissingValue,
    FlagAlreadyPassed,
};

alloca: Allocator,
arena: std.heap.ArenaAllocator,
err: *io.Writer,
appname: []const u8,
desc: []const u8,
flags: ArrayList(Flag),
names: StringHashMap(usize),

pub fn init(alloca: Allocator, err: *io.Writer, appname: []const u8, desc: []const u8) !Self {
    return .{
        .alloca = alloca,
        .arena = .init(alloca),
        .err = err,
        .appname = appname,
        .desc = desc,
        .flags = try .initCapacity(alloca, 5),
        .names = .init(alloca),
    };
}

fn errf(self: *Self, comptime fmt: []const u8, args: anytype) io.Writer.Error!void {
    try self.err.print(fmt, args);
    try self.err.writeByte(10);
}

pub fn deinit(self: *Self) void {
    self.names.deinit();
    self.flags.deinit(self.alloca);
    _ = self.arena.reset(.free_all);
}

fn add(self: *Self, names: []const []const u8, needs_value: bool, default_exists: bool, default_value: []const u8, flagHelp: []const u8) !FlagGetter {
    for (names) |name| {
        if (name.len > 0 and name[0] == '-') {
            try self.errf("flag '{s}' starts with a hypen", .{name});
            return error.FlagStartsWithHyphen;
        }

        if (self.names.contains(name)) {
            try self.errf("flag '{s}' already exists", .{name});
            return error.FlagAlreadyExists;
        }

        try self.names.put(name, self.flags.items.len);
    }

    const getter: FlagGetter = .{
        .inner = &self.flags.items,
        .ind = self.flags.items.len,
    };

    try self.flags.append(self.alloca, .{
        .names = names,
        .help = flagHelp,
        .value = default_value,
        .exists = default_exists,
        .needs_value = needs_value,
    });

    return getter;
}

pub fn addFlag(self: *Self, names: []const []const u8, default: bool, flagHelp: []const u8) !FlagGetter {
    return self.add(names, false, default, "", flagHelp);
}

pub fn addOpt(self: *Self, names: []const []const u8, default: []const u8, flagHelp: []const u8) !FlagGetter {
    return self.add(names, true, false, default, flagHelp);
}

pub fn parse(self: *Self, args: []const []const u8) ![]const []const u8 {
    var leftover = try ArrayList([]const u8).initCapacity(self.arena.allocator(), 5);

    var collect_all = false;
    var needs_value = false;
    var value_ptr: *[]const u8 = undefined;

    for (args) |a| {
        if (collect_all) {
            try leftover.append(self.alloca, a);
        } else if (a.len > 0 and a[0] == '-') {
            if (needs_value) {
                try self.errf("", .{});
                return error.MissingValue;
            }

            if (a.len > 1 and a[1] == '-') {
                if (a.len == 2) {
                    collect_all = true;
                } else if (self.names.get(a[2..])) |ind| {
                    const f = &self.flags.items[ind];

                    if (f.exists) {
                        try self.errf("Flag '{s}' was already passed", .{a});
                        return error.FlagAlreadyPassed;
                    }

                    f.exists = true;
                    needs_value = f.needs_value;
                    value_ptr = &f.value;
                } else {
                    try self.errf("Unknown flag '{s}'", .{a});
                    return error.FlagDoesNotExist;
                }
            } else {
                for (a[1..], 0..) |c, j| {
                    if (self.names.get(&.{c})) |ind| {
                        const f = &self.flags.items[ind];

                        if (f.exists) {
                            try self.errf("Flag '{s}' was already passed", .{a});
                            return error.FlagAlreadyPassed;
                        }

                        f.exists = true;

                        if (f.needs_value and j == a.len - 2) {
                            needs_value = f.needs_value;
                            value_ptr = &f.value;
                        }
                    } else {
                        try self.errf("Unknown flag '{s}'", .{a});
                        return error.FlagDoesNotExist;
                    }
                }
            }
        } else if (needs_value) {
            value_ptr.* = a;
            needs_value = false;
        } else {
            try leftover.append(self.alloca, a);
        }
    }

    return leftover.items;
}

pub fn help(self: *Self) ![]const u8 {
    const alloca = self.arena.allocator();

    var buf = try ArrayList(u8).initCapacity(alloca, self.appname.len + self.desc.len + 5 + (25 * self.flags.items.len));

    buf.appendSliceAssumeCapacity(self.appname);

    if (self.flags.items.len > 0)
        buf.appendAssumeCapacity(' ');

    var flag_names = try self.alloca.alloc(struct { start: usize, end: usize }, self.flags.items.len);
    defer self.alloca.free(flag_names);

    for (0..self.flags.items.len) |i| {
        const f = &self.flags.items[i];

        buf.appendAssumeCapacity('[');

        const start = buf.items.len;

        for (f.names, 0..) |n, j| {
            buf.appendNTimesAssumeCapacity('-', if (n.len == 1) 1 else 2);

            buf.appendSliceAssumeCapacity(n);

            if (j != f.names.len - 1)
                buf.appendAssumeCapacity(' ');
        }

        flag_names[i] = .{
            .start = start,
            .end = buf.items.len,
        };

        buf.appendAssumeCapacity(']');

        if (i != self.flags.items.len - 1)
            buf.appendAssumeCapacity(' ');
    }

    buf.appendAssumeCapacity('\n');

    if (self.desc.len > 0) {
        buf.printAssumeCapacity("  {s}\n", .{self.desc});
    }

    if (self.flags.items.len > 0)
        buf.appendAssumeCapacity('\n');

    for (0..self.flags.items.len) |i| {
        const f = &self.flags.items[i];
        const fn_ind = flag_names[i];

        var needed_cap = buf.items.len + fn_ind.end - fn_ind.start + f.help.len + 6;

        if (i != self.flags.items.len - 1)
            needed_cap += 2;

        if (f.needs_value)
            needed_cap += 8;

        try buf.ensureTotalCapacity(alloca, needed_cap);

        try buf.printBounded(" {s}", .{buf.items[fn_ind.start..fn_ind.end]});

        if (f.needs_value)
            try buf.appendSliceBounded(" <value>");

        try buf.printBounded("\n   {s}", .{f.help});

        if (i != self.flags.items.len - 1)
            try buf.appendNTimesBounded('\n', 2);
    }

    return buf.items;
}

const Flag = struct {
    names: []const []const u8,
    help: []const u8,
    value: []const u8,
    exists: bool,
    needs_value: bool,
};

pub const FlagGetter = struct {
    inner: *const []const Flag,
    ind: usize,

    pub fn exists(self: *const FlagGetter) bool {
        return self.inner.ptr[self.ind].exists;
    }

    pub fn value(self: *const FlagGetter) []const u8 {
        return self.inner.ptr[self.ind].value;
    }
};
