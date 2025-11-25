const std = @import("std");
const Allocator = std.mem.Allocator;
const io = std.io;

const isLittleEndian = @import("builtin").cpu.arch.endian() == .little;

const Self = @This();

const tape_size: u32 = 8000000; // 8 MB
const stack_size: usize = 512;

pub const Error = error{
    OutOfMemoryForRom,
    StackOverflow,
    StackUnderflow,
    InvalidAddress,
    IllegalInstruction,
};

pub const ArgSize = enum(u2) {
    b1,
    b2,
    b3,
    b4,

    pub fn asSize(self: ArgSize) usize {
        return @as(usize, @intFromEnum(self)) + 1;
    }
};

pub const Opcode = enum(u5) {
    lit,
    dei,
    deo,
    hlt,
    brp,
    dup,
    swp,
    rot,
    pop,
    sth,
    gpc,
    memr,
    memw,
    memc,
    jmp,
    tjmp,
    fjmp,
    eq,
    ne,
    lt,
    gt,
    add,
    sub,
    mul,
    div,
    @"and",
    @"or",
    xor,
    not,
    _,
};

pub const Instruction = packed struct {
    r: bool,
    s: ArgSize,
    op: Opcode,

    pub fn fromByte(b: u8) Instruction {
        return .{
            .r = b & 0b10000000 == 1,
            .s = @enumFromInt((b & 0b01100000) >> 5),
            .op = @enumFromInt(b & 0b00011111),
        };
    }

    pub fn format(
        self: Instruction,
        writer: anytype,
    ) !void {
        try writer.print("{any}{s}{d}", .{ self.op, if (self.r) "r" else "", self.s.asSize() });
    }
};

gpa: Allocator,
in: *io.Reader,
out: *io.Writer,
err: *io.Writer,
romaddr: usize,
pc: usize,
dptr: usize,
rptr: usize,
dstack: [stack_size]u8,
rstack: [stack_size]u8,
mem: []u8,

pub fn init(gpa: Allocator, in: *io.Reader, out: *io.Writer, err: *io.Writer) !Self {
    var vm: Self = .{
        .gpa = gpa,
        .in = in,
        .out = out,
        .err = err,
        .romaddr = undefined,
        .pc = undefined,
        .dptr = 0,
        .rptr = 0,
        .dstack = undefined,
        .rstack = undefined,
        .mem = try gpa.alloc(u8, tape_size),
    };

    @memset(&vm.dstack, 0);
    @memset(&vm.rstack, 0);
    @memset(vm.mem, 0);

    return vm;
}

pub fn deinit(self: *Self) void {
    self.gpa.free(self.mem);
}

fn debug(self: *Self) !void {
    try self.err.writeAll("Virtual machine information:\n");
    try self.err.print("PC: {d}\n", .{self.pc});
    try self.err.print("Current instruction: {f}\n", .{Instruction.fromByte(self.mem[self.pc])});

    try self.err.print("DST({d}): ", .{self.dptr});
    try formatStack(self.err, self.dptr, &self.dstack, 10);
    try self.err.writeByte('\n');

    try self.err.print("RST({d}): ", .{self.rptr});
    try formatStack(self.err, self.rptr, &self.rstack, 10);
    try self.err.writeByte('\n');
}

fn fatal(self: *Self, comptime fmt: []const u8, args: anytype) !void {
    try self.err.writeAll("A fatal error occured during virtual machine execution: ");
    try self.err.print(fmt, args);
    try self.err.writeByte('\n');
    try self.debug();
}

const StackSpan = struct {
    stptr: *usize,
    span: []u8,
};

fn stackSpan(self: *Self, offset: bool, r: bool, size: usize) !StackSpan {
    const st: []u8 = if (r) &self.rstack else &self.dstack;
    const stptr = if (r) &self.rptr else &self.dptr;

    if (offset and stptr.* + size > st.len) {
        try self.fatal("Stack overflow", .{});
        return error.StackOverflow;
    }

    if (!offset and stptr.* < size) {
        try self.fatal("Stack underflow; expected at least {d} bytes, but found {d}", .{ size, stptr.* });
        return error.StackUnderflow;
    }

    return .{
        .stptr = @constCast(stptr),
        .span = if (offset)
            st[stptr.* .. stptr.* + size]
        else
            st[stptr.* - size .. stptr.*],
    };
}

fn argsStackSpan(self: *Self, offset: bool, r: bool, size: ArgSize) !StackSpan {
    return self.stackSpan(offset, r, size.asSize());
}

fn insStackSpan(self: *Self, offset: bool, ins: Instruction) !StackSpan {
    return self.argsStackSpan(offset, ins.r, ins.s);
}

fn checkSpan(self: *Self, addr: usize, size: usize) !void {
    if (addr >= self.mem.len) {
        try self.fatal("Address {d} is not valid\n", .{addr});
        return error.InvalidAddress;
    } else if (addr + size > self.mem.len) {
        try self.fatal("Address {d}+{d} is not valid\n", .{ addr, size });
        return error.InvalidAddress;
    }
}

fn memr(self: *Self, addr: usize, size: usize) ![]u8 {
    try self.checkSpan(addr, size);

    return self.mem[addr .. addr + size];
}

fn insMemr(self: *Self, addr: usize, ins: Instruction) ![]u8 {
    return self.memr(addr, ins.s.asSize());
}

fn memw(self: *Self, addr: usize, size: usize, buf: []u8) !void {
    try self.checkSpan(addr, size);

    @memcpy(self.mem[addr .. addr + size], buf);
}

fn insMemw(self: *Self, addr: usize, ins: Instruction, buf: []u8) !void {
    return self.memw(addr + 1, ins.s.asSize(), buf);
}

fn push(self: *Self, val: u32, r: bool, size: ArgSize) !void {
    const st = try self.argsStackSpan(true, r, size);

    @memcpy(st.span, @as([*]const u8, @ptrCast(&val)));

    if (isLittleEndian)
        reverseSlice(st.span);

    st.stptr.* += size.asSize();
}

fn insPush(self: *Self, val: u32, ins: Instruction) !void {
    return self.push(val, ins.r, ins.s);
}

fn pop(self: *Self, r: bool, size: ArgSize) !u32 {
    const st = try self.argsStackSpan(false, r, size);

    if (isLittleEndian)
        reverseSlice(st.span);

    var n: u32 = 0;

    @memcpy(@as([*]u8, @ptrCast(&n)), st.span);

    @memset(st.span, 0);

    st.stptr.* -= size.asSize();

    return n;
}

fn insPop(self: *Self, ins: Instruction) !u32 {
    return self.pop(ins.r, ins.s);
}

pub fn loadRom(self: *Self, rom: []const u8) !void {
    if (rom.len > self.mem.len) {
        try self.err.print("Not enough memory for ROM; {d} is needed, but the memory is only {d}\n", .{ rom.len, self.mem.len });
        return error.OutOfMemoryForRom;
    }

    self.romaddr = self.mem.len - rom.len;
    self.pc = self.romaddr;

    @memcpy(@as([*]u8, @ptrCast(&self.mem[self.romaddr])), rom);
}

pub fn execute(self: *Self) !u8 {
    while (self.pc < self.mem.len) {
        const ins = Instruction.fromByte(self.mem[self.pc]);

        //std.debug.print("INS: {b}, {d}, {any}, {f}\n", .{ self.mem[self.pc], self.mem[self.pc], ins.r, ins });

        switch (ins.op) {
            .lit => {
                const val = try self.insMemr(self.pc + 1, ins);
                const st = try self.insStackSpan(true, ins);

                @memcpy(st.span, val);

                st.stptr.* += ins.s.asSize();
                self.pc += ins.s.asSize() + 1;
            },
            .dei => {
                const port = try self.pop(ins.r, .b1);
                const dvc = try self.pop(ins.r, .b1);

                const d = selectDevice(@truncate(dvc)) catch |err| {
                    try self.fatal("invalid device {d}", .{dvc});
                    return err;
                };

                const res = d(self, @intCast(port), 0, ins.op == .dei) catch |err| {
                    if (err == DeviceError.InvalidPort)
                        try self.fatal("invalid device port {d} for device {d}", .{ port, dvc });

                    return err;
                };

                try self.push(res, ins.r, ins.s);

                self.pc += 1;
            },
            .deo => {
                const port = try self.pop(ins.r, .b1);
                const dvc = try self.pop(ins.r, .b1);
                const val = try self.pop(ins.r, ins.s);

                const d = selectDevice(@truncate(dvc)) catch |err| {
                    try self.fatal("invalid device {d}", .{dvc});
                    return err;
                };

                _ = d(self, @intCast(port), val, ins.op == .dei) catch |err| {
                    if (err == DeviceError.InvalidPort)
                        try self.fatal("invalid device port {d}", .{port});

                    return err;
                };

                self.pc += 1;
            },
            .hlt => {
                const ec = try self.pop(ins.r, .b1);

                return @intCast(ec);
            },
            .brp => {
                try self.err.writeAll("BREAKPOINT REACHED\n");
                try self.debug();

                //const s = try std.fmt.allocPrint(self.gpa, "{d}_brpmem.bin", .{brp_count});
                //defer self.gpa.free(s);

                //try self.err.print("\nMemory has been written to {s}\n", .{s});

                //try std.fs.cwd().writeFile(.{
                //    .sub_path = s,
                //    .data = self.mem,
                //});

                try self.err.writeAll("\nPress any button to continue execution ");

                try self.err.flush();

                const b = try self.in.takeByte();

                if (b != '\n')
                    try self.err.writeByte('\n');

                self.pc += 1;
            },
            .dup => {
                const src = try self.insStackSpan(false, ins);
                const dst = try self.insStackSpan(true, ins);

                @memcpy(dst.span, src.span);

                dst.stptr.* += ins.s.asSize();
                self.pc += 1;
            },
            .swp => {
                const st = try self.stackSpan(false, ins.r, ins.s.asSize() * 2);
                reverseSlice(st.span);
                self.pc += 1;
            },
            .rot => {
                const c = try self.insPop(ins);
                const b = try self.insPop(ins);
                const a = try self.insPop(ins);

                try self.insPush(b, ins);
                try self.insPush(c, ins);
                try self.insPush(a, ins);

                self.pc += 1;
            },
            .pop => {
                _ = try self.pop(ins.r, ins.s);
                self.pc += 1;
            },
            .sth => {
                const src = try self.insPop(ins);
                const dst = try self.argsStackSpan(true, !ins.r, ins.s);

                @memcpy(dst.span, @as([*]const u8, @ptrCast(&src)));

                self.pc += 1;
            },
            .gpc => {
                try self.insPush(@intCast(self.pc), ins);
                self.pc += 1;
            },
            .memr => {
                const addr = try self.pop(ins.r, .b4);
                const src = try self.insMemr(addr + 1, ins);
                const dst = try self.insStackSpan(true, ins);

                @memcpy(dst.span, src);

                dst.stptr.* += ins.s.asSize();

                self.pc += 1;
            },
            .memw => {
                const addr = try self.pop(ins.r, .b4);
                const dst = try self.insMemr(addr, ins);
                const src = try self.insStackSpan(false, ins);

                @memcpy(dst, src.span);

                self.pc += 1;
            },
            .memc => {
                const srcAddr = try self.pop(ins.r, .b4);
                const dstAddr = try self.pop(ins.r, .b4);
                const len = try self.insPop(ins);

                const src = try self.memr(srcAddr, len);

                try self.memw(dstAddr, len, src);

                self.pc += 1;
            },
            .jmp => {
                const addr = try self.pop(ins.r, .b4);
                self.pc = addr;
            },
            .tjmp, .fjmp => {
                const addr = try self.pop(ins.r, .b4);
                const cond = try self.insPop(ins);

                const b = if (ins.op == .fjmp) cond == 0 else cond != 0;

                if (b)
                    self.pc = addr
                else
                    self.pc += 1;
            },
            .eq, .ne, .lt, .gt => {
                const b = try self.insPop(ins);
                const a = try self.insPop(ins);

                const cond = switch (ins.op) {
                    .eq => a == b,
                    .ne => a != b,
                    .lt => a < b,
                    .gt => a > b,
                    else => unreachable,
                };

                try self.insPush(if (cond) 1 else 0, ins);

                self.pc += 1;
            },
            .add, .sub, .mul, .div, .@"and", .@"or", .xor => {
                const b = try self.insPop(ins);
                const a = try self.insPop(ins);

                const val = switch (ins.op) {
                    .add => a + b,
                    .sub => a - b,
                    .mul => a * b,
                    .div => @divExact(a, b),
                    .@"and" => a & b,
                    .@"or" => a | b,
                    .xor => a ^ b,
                    else => unreachable,
                };

                try self.insPush(val, ins);

                self.pc += 1;
            },
            .not => {
                const n = try self.insPop(ins);
                try self.insPush(~n, ins);
                self.pc += 1;
            },
            _ => {
                try self.fatal("Illegal instruction {d}", .{ins.op});
                return error.IllegalInstruction;
            },
        }
    }

    return 0;
}

pub fn formatStack(w: *io.Writer, ptr: usize, buf: []const u8, stop_at: usize) !void {
    for (buf, 1..) |b, i| {
        if (i > stop_at and stop_at != 0)
            break;

        try w.print("{x:0>2}", .{b});

        if (ptr == i)
            try w.writeByte('|')
        else if (i < buf.len)
            try w.writeByte(' ');
    }
}

fn reverseSlice(buf: []u8) void {
    if (buf.len < 2)
        return;

    var i: usize = 0;
    var j: usize = buf.len - 1;

    while (i < j) {
        const t = buf[j];
        buf[j] = buf[i];
        buf[i] = t;
        i += 1;
        j -= 1;
    }
}

pub const DeviceError = error{
    InvalidDevice,
    InvalidPort,
};

fn selectDevice(dvc: u8) DeviceError!*const fn (vm: *Self, port: u8, val: u32, read: bool) anyerror!u32 {
    return switch (dvc) {
        1 => selectConsolePort,
        else => error.InvalidDevice,
    };
}

fn selectConsolePort(vm: *Self, port: u8, val: u32, read: bool) anyerror!u32 {
    if (read) {
        return switch (port) {
            0 => {
                const buf = try vm.in.takeDelimiterExclusive('\n');
                return @intCast(buf[0]);
            },
            else => 0,
        };
    } else {
        switch (port) {
            1 => try vm.out.writeByte(@intCast(val)),
            2 => try vm.err.writeByte(@intCast(val)),
            else => {},
        }

        return 0;
    }
}
