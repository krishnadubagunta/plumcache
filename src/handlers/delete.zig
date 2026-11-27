//! Handler for `DELETE <key>`.

const std = @import("std");
const plum = @import("../core/store.zig");
const tokenize = @import("../utils/tokenize.zig");

/// Removes the key given by the first argument, along with every key under it.
///
/// Returns `OK`, `NOT_FOUND`, or `ERROR` if no key is given.
pub fn Delete(args: []const u8) []const u8 {
    var tokens: std.mem.TokenIterator(u8, .sequence) = tokenize.Tokenize(args, " ");

    // A request without a key is rejected.
    const key = tokens.next() orelse return "ERROR";

    // It's assumed that `InitPlumStore` has already been called.
    plum.GetPlumStore().delete(key) catch |err| switch (err) {
        error.KeyNotFound => return "NOT_FOUND",
    };
    return "OK";
}
