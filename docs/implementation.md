# Implementation Details

This document explains how the `timeout` utility works internally and the reasoning behind key architectural decisions.

## Overview

The `timeout` utility implements a deadline-based process execution system. It spawns a child process, monitors its execution, and enforces a time limit by sending SIGKILL if the process exceeds the specified timeout.

## Architecture

### Core Components

1. **Argument Parsing** - Validates and parses command-line arguments
2. **Child Process Management** - Spawns and monitors the target command
3. **Threading Model** - Uses a dedicated wait thread to monitor process completion
4. **Timeout Enforcement** - Main thread sleeps for the timeout duration and kills if needed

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
         ├──────────────────┐
         ▼                  ▼
┌─────────────────┐  ┌─────────────────┐
│  Wait Thread    │  │  Main Thread    │
│                 │  │                 │
│  Blocks on      │  │  Sleeps for     │
│  child.wait()   │  │  timeout_ns     │
│                 │  │                 │
│  Sets atomic    │  │  Checks atomic  │
│  done flag      │  │  done flag      │
└────────┬────────┘  └────────┬────────┘
         │                    │
         └──────────┬─────────┘
                    ▼
         ┌──────────────────┐
         │  Process Done?   │
         └────────┬─────────┘
                  │
         ┌────────┴────────┐
         ▼                 ▼
    ┌────────┐        ┌────────┐
    │  Yes   │        │   No   │
    │        │        │        │
    │ Return │        │  Send  │
    │  exit  │        │ SIGKILL│
    │  code  │        │        │
    │        │        │ Exit   │
    │        │        │  124   │
    └────────┘        └────────┘
```

## Key Design Decisions

### 1. Multi-threaded Approach

**Why threads?**

The Zig standard library's `std.process.Child.wait()` is a **blocking** call with no built-in timeout mechanism. We need to:
- Wait for the child process to complete
- Enforce a timeout

**Alternatives considered:**

| Approach | Pros | Cons | Verdict |
|----------|------|------|---------|
| Polling with non-blocking wait | Simple | No non-blocking wait API in Zig std | ❌ Not feasible |
| Single-threaded with signals | No threads needed | Complex signal handling, race conditions | ❌ Too complex |
| **Thread-based wait** | Clean separation of concerns | Requires thread synchronization | ✅ **Chosen** |

**How it works:**

```zig
// Wait thread blocks on child process completion
const wait_thread = try std.Thread.spawn(.{}, struct {
    fn waitForChild(ctx: *WaitContext) void {
        const term = ctx.child_ptr.wait() catch return;
        ctx.mutex.lock();
        defer ctx.mutex.unlock();
        ctx.term = term;
        ctx.done.store(true, .release);  // Atomic flag
    }
}.waitForChild, .{&wait_ctx});

// Main thread sleeps for timeout duration
std.Thread.sleep(timeout_ns);

// Check if process completed
if (!wait_ctx.done.load(.acquire)) {
    // Timeout expired - kill the process
    std.posix.kill(child.id, std.posix.SIG.KILL) catch {};
}
```

### 2. Atomic Synchronization

**Why atomics?**

We use `std.atomic.Value(bool)` for the `done` flag to avoid race conditions between the wait thread and main thread.

**Memory ordering:**

- **`.release`** (wait thread): Ensures all writes to `ctx.term` happen before setting `done = true`
- **`.acquire`** (main thread): Ensures we see the latest value of `ctx.term` after reading `done = true`

This provides lock-free communication between threads for the common case (process completes quickly).

### 3. Mutex for Shared State

**Why a mutex?**

The `ctx.term` field (process termination status) is shared between threads:
- Wait thread writes it when the process completes
- Main thread reads it after the process finishes

The mutex ensures that if we read `term`, we get a complete, valid value (not a torn read).

**Lock hierarchy:**

```zig
// Wait thread:
wait() -> lock -> set term -> set atomic done -> unlock

// Main thread:
sleep() -> check atomic done -> lock -> read term -> unlock
```

### 4. Using std.posix.kill Instead of child.kill()

**Why not use `child.kill()`?**

The `std.process.Child.kill()` method:
1. Sends SIGKILL
2. **Calls `waitpid()` internally** to reap the process

**The problem:**

Our wait thread is already blocking on `child.wait()`, which also calls `waitpid()`. If both threads call `waitpid()` on the same process:

```
Thread 1 (wait):     waitpid(pid) -> blocks
Thread 2 (main):     kill() -> waitpid(pid) -> ECHILD error
                                                 ↑
                                        Already reaped by thread 1!
```

This causes a panic: `unreachable: The process specified does not exist`

**The solution:**

Use `std.posix.kill()` to send SIGKILL **without** calling waitpid:

```zig
std.posix.kill(child.id, std.posix.SIG.KILL) catch {};
wait_thread.join();  // Let the wait thread reap the process
```

Now only the wait thread calls `waitpid()`, avoiding the race condition.

### 5. Buffered stderr Writer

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

### 6. Exit Code 124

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

The process might have already exited naturally right after our timeout check. This is a benign race condition - the wait thread will have the correct termination status either way.

## Testing Strategy

The test suite validates three core scenarios:

1. **Fast completion** - Command finishes well before timeout
2. **Timeout expiration** - Command killed after exceeding timeout
3. **Instant execution** - Very fast commands work correctly

Each test uses the same threading model as the main code to validate the synchronization logic.

## Performance Considerations

### Thread Overhead

Creating a thread has some overhead (~few microseconds), but this is negligible for any realistic timeout value (>= 0.1s).

### Sleep Precision

`std.Thread.sleep()` provides nanosecond precision on the input, but the actual sleep duration depends on OS scheduler granularity (typically 1-10ms on modern systems). This means:

- Timeout of 1.000s might actually be 1.001s or 0.999s
- For very short timeouts (<10ms), precision decreases
- This is acceptable for the use case (process timeout enforcement)

### Memory Usage

Stack memory per execution:
- Main thread stack: ~1KB (stderr buffer + local variables)
- Wait thread stack: default OS thread stack (typically 8MB reserved, few KB used)

Total: ~1MB reserved, ~few KB actually used

## Future Enhancements

Possible improvements (not currently implemented):

1. **Different signals** - Support SIGTERM with grace period before SIGKILL
2. **Preserve signal** - Option to return 128+N when child killed by signal
3. **Foreground mode** - Preserve terminal signal handling (Ctrl-C)
4. **Timeout status reporting** - Verbose mode showing time elapsed

These were intentionally omitted to keep the implementation simple and focused.
