//! The commands PlumCache supports: parsing names and dispatching to handlers.

const std = @import("std");
const handlers = @import("../handlers/handler.zig");
const hooks = @import("../core/hooks.zig");

/// The supported commands.
pub const Command = enum {
    PING,
    SET,
    GET,
    DELETE,
};

/// Returns the command named by `cmd`, or `null`. Names are case-sensitive.
pub fn ParseCommand(cmd: []const u8) ?Command {
    // Log the command string being parsed for debugging purposes.
    std.debug.print("Parsing command: {s}\n", .{cmd});
    // Compare the input command string with known command variants.
    if (std.mem.eql(u8, cmd, "PING")) return Command.PING;
    if (std.mem.eql(u8, cmd, "SET")) return Command.SET;
    if (std.mem.eql(u8, cmd, "GET")) return Command.GET;
    if (std.mem.eql(u8, cmd, "DELETE")) return Command.DELETE;
    // If no matching command is found, return null to indicate it's an unrecognized command.
    return null;
}

/// Runs `cmd` with the space-separated arguments in `args` and returns the reply.
///
/// The reply is `PONG`, `OK`, `NOT_FOUND`, `ERROR` or a stored value. A stored
/// value is a copy that stays valid until the next successful `GET`.
pub fn ExecuteCommand(cmd: Command, args: []const u8) []const u8 {
    // Log the command being executed and its arguments for debugging purposes.
    std.debug.print("Executing command: {any}, with args: \"{s}\"\n", .{ cmd, args });
    // Apply what finished hooks changed before the command looks at the data.
    if (cmd != .PING) hooks.merge();
    // Use a switch statement to dispatch the command to the appropriate handler function
    // based on the `Command` enum variant.
    switch (cmd) {
        // Handle the PING command: call the `ping.Ping` handler, which returns "PONG".
        Command.PING => return handlers.ping.Ping(),
        // Handle the SET command: call the `set.Set` handler with the provided arguments.
        // Catch any potential errors (like OutOfMemory) and return "ERROR".
        Command.SET => return handlers.set.Set(args) catch return "ERROR",
        // Handle the GET command: call the `get.Get` handler with the provided arguments.
        Command.GET => return handlers.get.Get(args),
        // Handle the DELETE command: call the `delete.Delete` handler with the provided arguments.
        Command.DELETE => return handlers.delete.Delete(args),
    }
}
