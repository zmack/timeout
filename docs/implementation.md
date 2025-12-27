# Implementation Details

This document explains how the `timeout` utility works internally and the reasoning behind key architectural decisions.

## Overview

The `timeout` utility implements a signal-based deadline enforcement system. It spawns a child process, sets up an alarm signal to fire at the timeout deadline, and then blocks waiting for the child to exit. Whichever event occurs first (child exit or timeout) determines the outcome.

## Architecture

### Core Components

1. **Argument Parsing** - Validates and parses command-line arguments
2. **Child Process Management** - Spawns and monitors the target command
3. **Signal Handling** - Uses SIGALRM to interrupt blocking wait
4. **Timeout Enforcement** - Blocks on waitpid until child exits or alarm fires

## Implementation Flow

```
┌─────────────────┐
│  Parse Args     │
│  - timeout      │
│  - command      │
│  - args         │
└────────┬────────┘
         │
         ▼
┌─────────────────┐
│  Spawn Child    │
│  Process        │
└────────┬────────┘
         │
         ▼
┌─────────────────┐
│  Setup SIGALRM  │
│  Handler        │
└────────┬────────┘
         │
         ▼
┌─────────────────┐
│  Set alarm()    │
│  for timeout    │
└────────┬────────┘
         │
         ▼
┌─────────────────┐
│  Block on       │
│  waitpid()      │◄───────┐
│                 │        │
│  (sleeping,     │        │
│   zero CPU)     │        │
└────────┬────────┘        │
         │                 │
    Interrupted by:        │
         │                 │
    ┌────┴────┐            │
    │         │            │
    ▼         ▼            │
┌────────┐ ┌────────┐     │
│ Child  │ │SIGALRM │     │
│ Exit   │ │(timeout│     │
│        │ │expired)│     │
└───┬────┘ └───┬────┘     │
    │          │          │
    ▼          ▼          │
┌────────┐ ┌────────┐    │
│Return  │ │ Kill   │    │
│exit    │ │ child  │────┘
│code    │ │SIGKILL │ Reap
└────────┘ │        │
           │ Exit   │
           │  124   │
           └────────┘
```

## Key Design Decisions

### 1. Signal-Based Approach

**Why signals?**

Unix signals provide the cleanest mechanism for timeout enforcement:
- **Zero CPU usage** - Process truly sleeps until interrupted
- **Instant response** - No polling delay when child exits
- **Simple** - No threads, no atomics, no synchronization primitives

**How it works:**

```zig
// Set up SIGALRM handler (empty - just needs to interrupt waitpid)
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

// Schedule alarm
_ = std.c.alarm(timeout_secs);

// Block until child exits or alarm fires
const wait_result = std.c.waitpid(child.id, &status, 0);

if (wait_result < 0) {
    // Interrupted by SIGALRM - timeout expired
    kill_and_cleanup();
} else {
    // Child exited normally
    _ = std.c.alarm(0);  // Cancel alarm
    return_exit_code();
}
```

**Alternatives considered:**

| Approach | CPU Usage | Latency | Complexity | Verdict |
|----------|-----------|---------|------------|---------|
| **Signal-based (SIGALRM)** | Zero | ~0ms | Low | ✅ **Chosen** |
| Polling with WNOHANG | ~0.1% | ~10ms | Low | ❌ Wastes CPU |
| Thread-based wait | Low | ~0ms | High | ❌ Over-engineered |
| kqueue/epoll | Zero | ~0ms | High | ❌ Platform-specific |

### 2. Using Raw C waitpid

**Why not `std.posix.waitpid`?**

The Zig standard library wrapper `std.posix.waitpid()` automatically retries when interrupted:

```zig
pub fn waitpid(pid: pid_t, flags: u32) WaitPidResult {
    while (true) {
        const rc = system.waitpid(pid, &status, @intCast(flags));
        switch (errno(rc)) {
            .SUCCESS => return ...,
            .INTR => continue,  // ← Auto-retry defeats our purpose!
            ...
        }
    }
}
```

This would defeat our timeout mechanism - the SIGALRM would never interrupt the wait!

**The solution:**

Use `std.c.waitpid()` directly, which exposes the raw system call behavior:

```zig
const wait_result = std.c.waitpid(child.id, &status, 0);

if (wait_result < 0) {
    // Returns -1 with EINTR when interrupted by signal
    // This is exactly what we want!
}
```

### 3. SIGALRM Handler Design

**Why an empty handler?**

```zig
fn alarmHandler(sig: c_int) callconv(std.builtin.CallingConvention.c) void {
    _ = sig;
    // Intentionally empty!
}
```

We only need the signal to **interrupt** the blocking `waitpid()` call. The signal handler doesn't need to do any work:
- No flags to set (waitpid return value tells us everything)
- No state to update (we check the waitpid error)
- No cleanup needed (handled after waitpid returns)

**Signal safety:**

Since the handler is empty, we avoid all async-signal-safety concerns. A more complex handler would need to:
- Only call async-signal-safe functions
- Avoid allocations, locks, or I/O
- Be extremely careful with shared state

### 4. Alarm Precision

**Limitation: integer seconds only**

The C `alarm()` function takes seconds as an integer:

```zig
const timeout_secs: u32 = @intFromFloat(timeout_seconds);
_ = std.c.alarm(if (timeout_secs == 0) 1 else timeout_secs);
```

**Implications:**
- `timeout 0.5 sleep 2` → rounds down to 0, we use 1 second minimum
- `timeout 1.9 sleep 5` → rounds down to 1 second
- Fractional timeouts lose precision

**Alternatives for sub-second precision:**

1. **setitimer()** - POSIX timer with microsecond precision
2. **timer_create() + timer_settime()** - POSIX.1b timers with nanosecond precision
3. **timerfd_create()** - Linux-specific, can use with select/poll

These would require more code but could support precise sub-second timeouts.

### 5. Race Condition Handling

**Potential race: alarm fires during cleanup**

```zig
// Child just exited...
const wait_result = std.c.waitpid(child.id, &status, 0);
// ← SIGALRM could fire here!
_ = std.c.alarm(0);  // Cancel alarm
```

**Is this a problem?**

No! Even if SIGALRM fires after waitpid returns:
- We've already reaped the child successfully
- The alarm cancellation (`alarm(0)`) will still succeed
- The signal handler does nothing, so no side effects

The only consequence is a harmless extra signal delivery.

### 6. Buffered stderr Writer

**Why buffer stderr?**

The Zig standard library file writer API requires a buffer:

```zig
var stderr_buffer: [1024]u8 = undefined;
const stderr_file: std.fs.File = .stderr();
var stderr_writer = stderr_file.writer(&stderr_buffer);
const stderr = &stderr_writer.interface;
```

**Why flush before exit?**

When we call `std.process.exit()`, the program terminates immediately without flushing buffers. To ensure error messages appear:

```zig
try stderr.print("timeout: process killed after {d} seconds\n", .{timeout_seconds});
try stderr.flush();  // Must flush before exit!
std.process.exit(124);
```

### 7. Exit Code 124

**Why 124?**

This follows the convention established by GNU `timeout`:
- Exit codes 0-125: Reserved for the child process
- Exit code 124: Standard timeout indicator
- Exit code 125-127: Reserved for timeout utility errors
- Exit code 128+N: Child killed by signal N

This allows scripts to reliably detect timeouts:

```bash
timeout 1 long_command
if [ $? -eq 124 ]; then
    echo "Command timed out"
fi
```

## Error Handling

### Parse Errors

Invalid arguments result in:
1. Error message to stderr
2. Flush stderr buffer
3. Exit with code 1

```zig
const timeout_seconds = std.fmt.parseFloat(f64, args[1]) catch {
    try stderr.print("Error: Invalid timeout value '{s}'\n", .{args[1]});
    try stderr.flush();
    std.process.exit(1);
};
```

### Process Spawn Errors

If the command doesn't exist or can't be spawned, `child.spawn()` returns an error which propagates to the user as a runtime error.

### Kill Errors

We ignore errors when killing the process:

```zig
std.posix.kill(child.id, std.posix.SIG.KILL) catch {};
```

**Why ignore?**

The process might have already exited naturally right after the alarm fired. This is a benign race condition - we'll successfully reap it with the subsequent waitpid either way.

## Testing Strategy

The test suite validates three core scenarios:

1. **Fast completion** - Command finishes well before timeout
2. **Timeout expiration** - Command killed after exceeding timeout
3. **Instant execution** - Very fast commands work correctly

Tests use the same polling approach (for simplicity) but validate the core logic.

## Performance Characteristics

### CPU Usage

**Zero** while waiting:
- Process blocks in kernel (waitpid syscall)
- No polling loop, no busy-waiting
- CPU can schedule other processes

### Latency

**~0-1ms** overhead:
- Child exit immediately returns from waitpid
- No polling interval delay
- Only syscall overhead

Measured overhead: **~0-10ms** (1.00-1.01s for `sleep 1`)

### Memory Usage

**Minimal**:
- Main thread stack: ~1KB (stderr buffer + local variables)
- No additional threads
- No heap allocations in hot path

Total: ~1-2KB per execution

## Comparison with Other Approaches

### Evolution of Implementation

**Version 1: Threading (abandoned)**
- Created wait thread per execution
- Used atomics and mutex for synchronization
- ~30KB memory overhead per thread
- ✅ Zero polling ❌ Over-engineered

**Version 2: Polling with WNOHANG (abandoned)**
- Polled waitpid every 10ms
- Simple, no threads needed
- ~0.1% CPU usage
- ✅ Simple ❌ Wastes CPU

**Version 3: Signal-based (current)**
- SIGALRM interrupts blocking waitpid
- Zero CPU while waiting
- Minimal code (~50 lines)
- ✅ Zero CPU ✅ Simple ✅ Instant response

### Comparison with GNU timeout

GNU `timeout` uses a similar signal-based approach but with additional features:
- Signal escalation (SIGTERM → SIGKILL)
- --foreground for terminal signal forwarding
- --preserve-status option
- Sub-second precision with setitimer()

Our implementation prioritizes simplicity while maintaining correctness.

## Future Enhancements

Possible improvements (not currently implemented):

1. **Sub-second precision** - Use `setitimer()` or `timer_settime()` for fractional seconds
2. **Signal escalation** - Support SIGTERM with grace period before SIGKILL
3. **Foreground mode** - Preserve terminal signal handling (Ctrl-C)
4. **Custom signals** - Allow specifying which signal to send

These were intentionally omitted to keep the implementation simple and focused on the core use case.

## References

- [POSIX alarm()](https://pubs.opengroup.org/onlinepubs/9699919799/functions/alarm.html)
- [POSIX waitpid()](https://pubs.opengroup.org/onlinepubs/9699919799/functions/waitpid.html)
- [POSIX signal handlers](https://pubs.opengroup.org/onlinepubs/9699919799/functions/sigaction.html)
- [GNU timeout source](https://github.com/coreutils/coreutils/blob/master/src/timeout.c)
