# timeout

A simple, reliable command-line utility to run commands with time limits, written in Zig.

## What it does

`timeout` runs a command and kills it if it takes longer than a specified duration. If the command completes within the time limit, it returns the command's exit code. If the timeout expires, it sends SIGKILL (-9) to the process and exits with code 124.

**Implementation:** Uses POSIX signals (SIGALRM) for zero-overhead timeout enforcement - no polling, no threads, zero CPU usage while waiting.

## Installation

### Prerequisites

- [Zig](https://ziglang.org/) 0.15.2 or later

### Build from source

```bash
# Clone or download this repository
cd timeout

# Build the release binary
zig build -Doptimize=ReleaseSafe

# The binary will be at zig-out/bin/timeout
```

### Install to your system

```bash
# Option 1: Copy to a directory in your PATH
sudo cp zig-out/bin/timeout /usr/local/bin/

# Option 2: Add the zig-out/bin directory to your PATH
export PATH="$PATH:$(pwd)/zig-out/bin"
```

## Usage

```bash
timeout <seconds> <command> [args...]
```

### Arguments

- `<seconds>`: Timeout duration in seconds (accepts decimals but rounds down to nearest integer)
- `<command>`: The command to run
- `[args...]`: Optional arguments to pass to the command

**Note:** Due to using `alarm()` for timeout enforcement, fractional seconds are rounded down. For example, `timeout 1.9 sleep 5` will use a 1-second timeout.

### Exit codes

- `0-255`: The exit code of the command if it completes within the timeout
- `124`: The command was killed due to timeout

### Examples

```bash
# Run a command with 5 second timeout
timeout 5 sleep 2
# Exits with code 0 (command completed successfully)

# Kill a long-running command
timeout 1 sleep 10
# Prints: timeout: process killed after 1 seconds
# Exits with code 124

# Use with shell commands
timeout 2 sh -c 'echo "Starting"; sleep 5; echo "Done"'
# Prints: Starting
# Prints: timeout: process killed after 2 seconds
# Exits with code 124

# Decimal seconds (rounded down - 0.5 becomes 1 second minimum)
timeout 1.5 sleep 1
# Uses 1 second timeout (1.5 rounds down to 1)
```

## Development

### Running tests

```bash
zig build test
```

### Building for development

```bash
# Debug build
zig build

# The binary will be at zig-out/bin/timeout
./zig-out/bin/timeout 1 echo "test"
```

## Documentation

For implementation details and architectural decisions, see [docs/implementation.md](docs/implementation.md).

## License

This project is provided as-is for educational and practical use.
