//! Handler for `GET <key>`.

const std = @import("std");
const plum = @import("../core/store.zig");
const tokenize = @import("plumplugin").tokenize;
const hooks = @import("../core/hooks.zig");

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
    const gpa = plumStore.__proc.gpa;

    // Hooks work on copies, so they cannot touch the request or the store.
    const hook_key = gpa.dupe(u8, key) catch return "ERROR";
    defer gpa.free(hook_key);
    var no_value: [0]u8 = .{};
    hooks.run(.BeforeGet, plumStore, hook_key, &no_value);

    // Attempt to retrieve the value associated with the key.
    const value = plumStore.get(hook_key) catch |err| {
        // Handle potential errors from `plumStore.get`.
        return switch (err) {
            // If the key is not found, return the "NOT_FOUND" string.
            error.KeyNotFound => "NOT_FOUND",
        };
    };
    // Merging hook changes can alter the trie, so the reply must be a copy.
    const reply = plumStore.keepReply(value) catch return "ERROR";

    const hook_value = gpa.dupe(u8, reply) catch return "ERROR";
    defer gpa.free(hook_value);
    hooks.run(.AfterGet, plumStore, hook_key, hook_value);

    return reply;
}
