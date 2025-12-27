const std = @import("std");

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    var stderr_buffer: [1024]u8 = undefined;
    const stderr_file: std.fs.File = .stderr();
    var stderr_writer = stderr_file.writer(&stderr_buffer);
    const stderr = &stderr_writer.interface;

    if (args.len < 3) {
        try stderr.print("Usage: timeout <seconds> <command> [args...]\n", .{});
        try stderr.flush();
        std.process.exit(1);
    }

    const timeout_seconds = std.fmt.parseFloat(f64, args[1]) catch {
        try stderr.print("Error: Invalid timeout value '{s}'\n", .{args[1]});
        try stderr.flush();
        std.process.exit(1);
    };

    const timeout_ns: u64 = @intFromFloat(timeout_seconds * std.time.ns_per_s);

    // Prepare child process
    var child = std.process.Child.init(args[2..], allocator);
    child.stdin_behavior = .Inherit;
    child.stdout_behavior = .Inherit;
    child.stderr_behavior = .Inherit;

    try child.spawn();

    // Context for the wait thread
    const WaitContext = struct {
        child_ptr: *std.process.Child,
        done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        term: ?std.process.Child.Term = null,
        mutex: std.Thread.Mutex = .{},
    };

    var wait_ctx = WaitContext{ .child_ptr = &child };

    // Spawn a thread to wait for the child process
    const wait_thread = try std.Thread.spawn(.{}, struct {
        fn waitForChild(ctx: *WaitContext) void {
            const term = ctx.child_ptr.wait() catch return;
            ctx.mutex.lock();
            defer ctx.mutex.unlock();
            ctx.term = term;
            ctx.done.store(true, .release);
        }
    }.waitForChild, .{&wait_ctx});

    // Wait for timeout or completion
    std.Thread.sleep(timeout_ns);

    if (!wait_ctx.done.load(.acquire)) {
        // Timeout expired, send SIGKILL to the process
        std.posix.kill(child.id, std.posix.SIG.KILL) catch {};
        wait_thread.join();
        try stderr.print("timeout: process killed after {d} seconds\n", .{timeout_seconds});
        try stderr.flush();
        std.process.exit(124);
    }

    // Process completed within timeout
    wait_thread.join();
    wait_ctx.mutex.lock();
    const term = wait_ctx.term.?;
    wait_ctx.mutex.unlock();

    switch (term) {
        .Exited => |code| std.process.exit(code),
        .Signal => |sig| std.process.exit(128 + @as(u8, @intCast(sig))),
        .Stopped => |sig| std.process.exit(128 + @as(u8, @intCast(sig))),
        .Unknown => |code| std.process.exit(@intCast(code)),
    }
}

test "command completes within timeout" {
    const allocator = std.testing.allocator;

    var child = std.process.Child.init(&[_][]const u8{ "sleep", "0.1" }, allocator);
    child.stdin_behavior = .Inherit;
    child.stdout_behavior = .Inherit;
    child.stderr_behavior = .Inherit;

    try child.spawn();

    const timeout_ns: u64 = 1 * std.time.ns_per_s; // 1 second timeout

    const WaitContext = struct {
        child_ptr: *std.process.Child,
        done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        term: ?std.process.Child.Term = null,
        mutex: std.Thread.Mutex = .{},
    };

    var wait_ctx = WaitContext{ .child_ptr = &child };

    const wait_thread = try std.Thread.spawn(.{}, struct {
        fn waitForChild(ctx: *WaitContext) void {
            const term = ctx.child_ptr.wait() catch return;
            ctx.mutex.lock();
            defer ctx.mutex.unlock();
            ctx.term = term;
            ctx.done.store(true, .release);
        }
    }.waitForChild, .{&wait_ctx});

    std.Thread.sleep(timeout_ns);

    // Should complete within timeout
    try std.testing.expect(wait_ctx.done.load(.acquire));
    wait_thread.join();

    wait_ctx.mutex.lock();
    const term = wait_ctx.term.?;
    wait_ctx.mutex.unlock();

    // Should exit normally with code 0
    try std.testing.expectEqual(std.process.Child.Term{ .Exited = 0 }, term);
}

test "command exceeds timeout and gets killed" {
    const allocator = std.testing.allocator;

    var child = std.process.Child.init(&[_][]const u8{ "sleep", "5" }, allocator);
    child.stdin_behavior = .Inherit;
    child.stdout_behavior = .Inherit;
    child.stderr_behavior = .Inherit;

    try child.spawn();

    const timeout_ns: u64 = @intFromFloat(0.2 * std.time.ns_per_s); // 0.2 second timeout

    const WaitContext = struct {
        child_ptr: *std.process.Child,
        done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        term: ?std.process.Child.Term = null,
        mutex: std.Thread.Mutex = .{},
    };

    var wait_ctx = WaitContext{ .child_ptr = &child };

    const wait_thread = try std.Thread.spawn(.{}, struct {
        fn waitForChild(ctx: *WaitContext) void {
            const term = ctx.child_ptr.wait() catch return;
            ctx.mutex.lock();
            defer ctx.mutex.unlock();
            ctx.term = term;
            ctx.done.store(true, .release);
        }
    }.waitForChild, .{&wait_ctx});

    std.Thread.sleep(timeout_ns);

    // Should NOT be done yet
    const timed_out = !wait_ctx.done.load(.acquire);

    if (timed_out) {
        // Kill the process
        std.posix.kill(child.id, std.posix.SIG.KILL) catch {};
        wait_thread.join();
        try std.testing.expect(true); // Successfully killed
    } else {
        wait_thread.join();
        try std.testing.expect(false); // Should have timed out
    }
}

test "instant command with timeout" {
    const allocator = std.testing.allocator;

    var child = std.process.Child.init(&[_][]const u8{ "echo", "test" }, allocator);
    child.stdin_behavior = .Inherit;
    child.stdout_behavior = .Ignore;
    child.stderr_behavior = .Inherit;

    try child.spawn();

    const timeout_ns: u64 = 1 * std.time.ns_per_s;

    const WaitContext = struct {
        child_ptr: *std.process.Child,
        done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        term: ?std.process.Child.Term = null,
        mutex: std.Thread.Mutex = .{},
    };

    var wait_ctx = WaitContext{ .child_ptr = &child };

    const wait_thread = try std.Thread.spawn(.{}, struct {
        fn waitForChild(ctx: *WaitContext) void {
            const term = ctx.child_ptr.wait() catch return;
            ctx.mutex.lock();
            defer ctx.mutex.unlock();
            ctx.term = term;
            ctx.done.store(true, .release);
        }
    }.waitForChild, .{&wait_ctx});

    std.Thread.sleep(timeout_ns);

    // Should definitely be done
    try std.testing.expect(wait_ctx.done.load(.acquire));
    wait_thread.join();
}
