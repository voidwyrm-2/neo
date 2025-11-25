const std = @import("std");
const fs = std.fs;

const isDebug = @import("builtin").mode == .Debug;

const Omparse = @import("Omparse.zig");

const Neo = @import("Neo.zig");

var stdin_buffer: [256]u8 = undefined;
var stdout_buffer: [2048]u8 = undefined;
var stderr_buffer: [2048]u8 = undefined;

pub fn main() !u8 {
    var dba = std.heap.DebugAllocator(.{}).init;
    defer _ = dba.deinit();

    const gpa = dba.allocator();

    var stderr_writer = fs.File.stdout().writer(&stderr_buffer);
    const stderr = &stderr_writer.interface;

    stderr_writer.file.lock(.exclusive) catch |err| {
        std.debug.print("Error acquiring lock to stderr file descriptor: {any}\n", .{err});
        return 1;
    };

    defer {
        stderr.flush() catch {};
        stderr_writer.file.unlock();
    }

    var stdout_writer = fs.File.stdout().writer(&stdout_buffer);
    const stdout = &stdout_writer.interface;

    stdout_writer.file.lock(.exclusive) catch |err| {
        std.debug.print("Error acquiring lock to stdout file descriptor: {any}\n", .{err});
        return 1;
    };

    defer {
        stdout.flush() catch {};
        stdout_writer.file.unlock();
    }

    const rawArgs = try std.process.argsAlloc(gpa);
    defer std.process.argsFree(gpa, rawArgs);

    var argp = try Omparse.init(gpa, stderr, "neo", "A virtual machine for general usage.");
    defer argp.deinit();

    const f_help = try argp.addFlag(&.{ "h", "help" }, false, "Shows this message.");
    const f_version = try argp.addFlag(&.{ "v", "version" }, false, "Displays the version.");

    const args = argp.parse(rawArgs[1..]) catch |err|
        if (@import("builtin").mode == .Debug)
            return err
        else
            return 1;

    if (f_help.exists()) {
        try stdout.print("{s}\n", .{try argp.help()});
        return 0;
    }

    if (f_version.exists()) {
        try stdout.print("Neo version {s}\n", .{@import("build.zig.zon").version});
        return 0;
    }

    if (args.len == 0) {
        try stderr.writeAll("No input files\n");
        return 1;
    }

    const path = args[0];

    const rom = std.fs.cwd().readFileAllocOptions(gpa, path, std.math.maxInt(u32), null, .of(u8), 0) catch |err| {
        if (err == error.FileNotFound) {
            try stderr.print("Cannot open file '{s}'\n", .{path});

            if (!isDebug)
                return 1;
        }

        return err;
    };
    defer gpa.free(rom);

    var stdin_reader = fs.File.stdout().reader(&stdin_buffer);

    stdin_reader.file.lock(.exclusive) catch |err| {
        std.debug.print("Error acquiring lock to stdin file descriptor: {any}\n", .{err});
        return 1;
    };

    var vm = try Neo.init(gpa, &stdin_reader.interface, stdout, stderr);
    defer vm.deinit();

    vm.loadRom(rom) catch |err| return if (isDebug) err else 1;

    const ec = vm.execute() catch |err| return if (isDebug) err else 1;

    //std.debug.print("DPTR: {d}, DSTACK: {any}\n", .{ vm.dptr, vm.dstack });

    return ec;
}
