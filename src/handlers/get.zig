//! Handler for `GET <key>`.

const std = @import("std");
const plum = @import("../core/store.zig");
const tokenize = @import("../utils/tokenize.zig");

/// Returns the value stored at the first argument.
///
/// Returns `NOT_FOUND` if there is no value, or `ERROR` if no key is given.
pub fn Get(args: []const u8) []const u8 {
    // Create a token iterator to parse the `args` string.
    // The delimiter is a space, expecting a format like "GET <key>".
    var tokens: std.mem.TokenIterator(u8, .sequence) = tokenize.Tokenize(args, " ");

    // A request without a key is rejected.
    const key = tokens.next() orelse return "ERROR";

    // Obtain the singleton instance of the PlumStore.
    // It's assumed that `InitPlumStore` has already been called.
    var plumStore = plum.GetPlumStore();
    // Attempt to retrieve the value associated with the key.
    return plumStore.get(key) catch |err| {
        // Handle potential errors from `plumStore.get`.
        return switch (err) {
            // If the key is not found, return the "NOT_FOUND" string.
            error.KeyNotFound => "NOT_FOUND",
        };
    };
}
