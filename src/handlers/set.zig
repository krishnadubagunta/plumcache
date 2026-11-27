//! Handler for `SET <key> <value>`.

const std = @import("std");
const plum = @import("../core/store.zig");
const tokenize = @import("../utils/tokenize.zig");

/// Stores the first argument as the key and the second as the value. Any further
/// arguments are ignored.
///
/// Returns `OK`, or `ERROR` if an argument is missing or memory runs out.
pub fn Set(args: []const u8) ![]const u8 {
    // Create a token iterator to parse the `args` string, using a space as the delimiter.
    // This is expected to extract the key and the value from the input string.
    var tokens: std.mem.TokenIterator(u8, .sequence) = tokenize.Tokenize(args, " ");

    // A request without both a key and a value is rejected.
    const key = tokens.next() orelse return "ERROR";
    const value = tokens.next() orelse return "ERROR";

    // Obtain the singleton instance of PlumStore.
    // It's assumed that `InitPlumStore` has already been called.
    var plumStore = plum.GetPlumStore();
    // Attempt to set the key-value pair in the PlumStore.
    plumStore.set(key, value) catch |err| switch (err) {
        // Handle the specific `error.OutOfMemory` case.
        error.OutOfMemory => {
            // Print a debug message indicating out-of-memory error along with the key and value.
            std.debug.print("Out of memory, Key: {s}, Value: {s}\n", .{ key, value });
            // Return a generic "ERROR" string to the client.
            return "ERROR";
        },
    };
    // If the `set` operation is successful, return "OK".
    return "OK";
}
