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

    // Prepare child process
    var child = std.process.Child.init(args[2..], allocator);
    child.stdin_behavior = .Inherit;
    child.stdout_behavior = .Inherit;
    child.stderr_behavior = .Inherit;

    try child.spawn();

    // Set up SIGALRM to interrupt waitpid after timeout
    // We use a simple handler that does nothing - we just need the signal to interrupt
    const handler = struct {
        fn alarmHandler(sig: c_int) callconv(std.builtin.CallingConvention.c) void {
            _ = sig;
            // Do nothing - just interrupt the blocking waitpid
        }
    }.alarmHandler;

    var sa = std.posix.Sigaction{
        .handler = .{ .handler = handler },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.ALRM, &sa, null);

    // Set alarm for timeout (alarm() takes seconds as u32, rounds down)
    const timeout_secs: u32 = @intFromFloat(timeout_seconds);
    _ = std.c.alarm(if (timeout_secs == 0) 1 else timeout_secs);

    // Blocking wait for child process using raw C waitpid (doesn't auto-retry on EINTR)
    var status: c_int = undefined;
    const wait_result = std.c.waitpid(child.id, &status, 0);

    if (wait_result < 0) {
        // waitpid was interrupted by signal (timeout)
        // Cancel alarm and kill the child
        _ = std.c.alarm(0);
        std.posix.kill(child.id, std.posix.SIG.KILL) catch {};
        // Reap the killed process
        _ = std.c.waitpid(child.id, &status, 0);
        try stderr.print("timeout: process killed after {d} seconds\n", .{timeout_seconds});
        try stderr.flush();
        std.process.exit(124);
    }

    // Cancel the alarm if child exited before timeout
    _ = std.c.alarm(0);

    // Process exited normally - decode and return its status
    const result_status: u32 = @bitCast(status);
    if (std.posix.W.IFEXITED(result_status)) {
        std.process.exit(std.posix.W.EXITSTATUS(result_status));
    } else if (std.posix.W.IFSIGNALED(result_status)) {
        std.process.exit(@intCast(128 + std.posix.W.TERMSIG(result_status)));
    } else if (std.posix.W.IFSTOPPED(result_status)) {
        std.process.exit(@intCast(128 + std.posix.W.STOPSIG(result_status)));
    } else {
        std.process.exit(@intCast(result_status));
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
    const start_time = std.time.nanoTimestamp();
    const poll_interval_ns: u64 = 10 * std.time.ns_per_ms;

    var completed = false;
    while (true) {
        const result = std.posix.waitpid(child.id, std.posix.W.NOHANG);
        if (result.pid != 0) {
            completed = true;
            // Should exit normally with code 0
            try std.testing.expect(std.posix.W.IFEXITED(result.status));
            try std.testing.expectEqual(@as(u8, 0), std.posix.W.EXITSTATUS(result.status));
            break;
        }

        const elapsed = std.time.nanoTimestamp() - start_time;
        if (elapsed >= timeout_ns) break;

        std.Thread.sleep(poll_interval_ns);
    }

    // Should have completed within timeout
    try std.testing.expect(completed);
}

test "command exceeds timeout and gets killed" {
    const allocator = std.testing.allocator;

    var child = std.process.Child.init(&[_][]const u8{ "sleep", "5" }, allocator);
    child.stdin_behavior = .Inherit;
    child.stdout_behavior = .Inherit;
    child.stderr_behavior = .Inherit;

    try child.spawn();

    const timeout_ns: u64 = @intFromFloat(0.2 * std.time.ns_per_s); // 0.2 second timeout
    const start_time = std.time.nanoTimestamp();
    const poll_interval_ns: u64 = 10 * std.time.ns_per_ms;

    var timed_out = false;
    while (true) {
        const result = std.posix.waitpid(child.id, std.posix.W.NOHANG);
        if (result.pid != 0) {
            // Process completed - shouldn't happen in this test
            break;
        }

        const elapsed = std.time.nanoTimestamp() - start_time;
        if (elapsed >= timeout_ns) {
            // Timeout - kill the process
            timed_out = true;
            std.posix.kill(child.id, std.posix.SIG.KILL) catch {};
            _ = std.posix.waitpid(child.id, 0); // Reap
            break;
        }

        std.Thread.sleep(poll_interval_ns);
    }

    // Should have timed out and been killed
    try std.testing.expect(timed_out);
}

test "instant command with timeout" {
    const allocator = std.testing.allocator;

    var child = std.process.Child.init(&[_][]const u8{ "echo", "test" }, allocator);
    child.stdin_behavior = .Inherit;
    child.stdout_behavior = .Ignore;
    child.stderr_behavior = .Inherit;

    try child.spawn();

    const timeout_ns: u64 = 1 * std.time.ns_per_s;
    const start_time = std.time.nanoTimestamp();
    const poll_interval_ns: u64 = 10 * std.time.ns_per_ms;

    var completed = false;
    while (true) {
        const result = std.posix.waitpid(child.id, std.posix.W.NOHANG);
        if (result.pid != 0) {
            completed = true;
            break;
        }

        const elapsed = std.time.nanoTimestamp() - start_time;
        if (elapsed >= timeout_ns) break;

        std.Thread.sleep(poll_interval_ns);
    }

    // Should definitely have completed
    try std.testing.expect(completed);
}
