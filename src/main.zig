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

    // Poll for completion with timeout using non-blocking waitpid
    const start_time = std.time.nanoTimestamp();
    const poll_interval_ns: u64 = 10 * std.time.ns_per_ms; // Check every 10ms

    while (true) {
        // Non-blocking check if child exited
        const result = std.posix.waitpid(child.id, std.posix.W.NOHANG);

        if (result.pid != 0) {
            // Process exited - decode and return its status
            const status = result.status;
            if (std.posix.W.IFEXITED(status)) {
                std.process.exit(std.posix.W.EXITSTATUS(status));
            } else if (std.posix.W.IFSIGNALED(status)) {
                std.process.exit(@intCast(128 + std.posix.W.TERMSIG(status)));
            } else if (std.posix.W.IFSTOPPED(status)) {
                std.process.exit(@intCast(128 + std.posix.W.STOPSIG(status)));
            } else {
                std.process.exit(@intCast(status));
            }
        }

        // Check if timeout expired
        const elapsed = std.time.nanoTimestamp() - start_time;
        if (elapsed >= timeout_ns) {
            // Timeout expired, send SIGKILL to the process
            std.posix.kill(child.id, std.posix.SIG.KILL) catch {};
            // Reap the killed process
            _ = std.posix.waitpid(child.id, 0);
            try stderr.print("timeout: process killed after {d} seconds\n", .{timeout_seconds});
            try stderr.flush();
            std.process.exit(124);
        }

        // Sleep briefly before checking again
        std.Thread.sleep(poll_interval_ns);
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
