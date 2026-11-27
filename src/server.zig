//! Networking: reads one command from a connection and writes the reply.
//!
//! Each connection carries one command, received in a single read of up to 1024
//! bytes. The single read is intentional: it is meant to avoid race conditions in
//! a multi-threaded design. The reply is plain text with no trailing newline, and
//! the connection is closed after it.

const std = @import("std");
const lib = @import("plum_lib");

/// Handles one client connection, then closes it.
///
/// Nothing is sent if the client closes without sending data, sends no command,
/// or sends an unknown command.
///
/// Returns an error if reading from or writing to the connection fails.
pub fn handleConnection(proc: std.process.Init, conn: std.Io.net.Stream) !void {
    // Ensure the connection is closed when the function exits, regardless of success or failure.
    defer conn.close(proc.io);

    // Declare a fixed-size buffer to store incoming command data from the client.
    var buf: [1024]u8 = undefined;
    // Create a reader that receives into `buf`.
    var reader = conn.reader(proc.io, &buf);
    // Wait for data and take whatever has arrived. A client that closes without sending anything is ignored.
    const request = reader.interface.peekGreedy(1) catch |err| switch (err) {
        error.EndOfStream => return,
        error.ReadFailed => return reader.err.?,
    };
    // Trim any trailing carriage returns and newlines from the received data to get the clean command line.
    const line = std.mem.trimEnd(u8, request, "\r\n");
    // Print the received command line for debugging purposes.
    std.debug.print("Line: {s}\n", .{line});
    // Create a token iterator to split the command line into individual tokens (command and arguments)
    // using a space as the delimiter.
    var tokens: std.mem.TokenIterator(u8, .sequence) = lib.tokenize.Tokenize(line, " ");

    // Attempt to extract the first token, which is expected to be the command itself.
    if (tokens.next()) |cmd| {
        // Parse the extracted command string into a `Command` enum variant.
        // If the command is not recognized, `ParseCommand` returns `null`.
        const command = lib.commands.ParseCommand(cmd) orelse {
            // Log an error if the command is invalid and return, closing the connection.
            std.debug.print("Invalid command: {s}\n", .{cmd});
            return;
        };
        // Execute the parsed command, passing the remaining tokens as arguments.
        // The `ExecuteCommand` function handles dispatching to the appropriate handler and returns a response.
        const response = lib.commands.ExecuteCommand(command, tokens.rest());
        // Print the generated response for debugging.
        std.debug.print("Response: {s}\n", .{response});
        // Write the response back to the client over the network stream.
        var writer = conn.writer(proc.io, &.{});
        try writer.interface.writeAll(response);
        try writer.interface.flush();
    }
}
