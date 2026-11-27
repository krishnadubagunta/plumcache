//! Handler for `DELETE <key>`.

const std = @import("std");
const plum = @import("../core/store.zig");
const tokenize = @import("plumplugin").tokenize;
const hooks = @import("../core/hooks.zig");

/// Removes the key given by the first argument, along with every key under it.
///
/// Returns `OK`, `NOT_FOUND`, or `ERROR` if no key is given.
pub fn Delete(args: []const u8) []const u8 {
    var tokens: std.mem.TokenIterator(u8, .sequence) = tokenize.Tokenize(args, " ");

    // A request without a key is rejected.
    const key = tokens.next() orelse return "ERROR";

    // It's assumed that `InitPlumStore` has already been called.
    var plumStore = plum.GetPlumStore();
    const gpa = plumStore.__proc.gpa;

    // Hooks work on a copy, so they cannot touch the request or the store.
    const hook_key = gpa.dupe(u8, key) catch return "ERROR";
    defer gpa.free(hook_key);
    var no_value: [0]u8 = .{};
    hooks.run(.BeforeDelete, plumStore, hook_key, &no_value);

    plumStore.delete(hook_key) catch |err| switch (err) {
        error.KeyNotFound => return "NOT_FOUND",
        error.OutOfMemory => return "ERROR",
    };

    hooks.run(.AfterDelete, plumStore, hook_key, &no_value);
    return "OK";
}
