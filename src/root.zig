//! PlumCache: an in-memory key-value store built on the Plum data structure,
//! a trie of key segments with interned strings.
//!
//! This is the root of the `plum_lib` module.
//!
//! - `store`: the public key-value interface, `PlumStore`.
//! - `commands`: parsing and dispatching client commands.
//! - `handlers`: one handler per command.
//! - `tokenize`: string splitting.
//! - `orchestration`: plugin loading.
//! - `hooks`: running plugin hooks around store operations.
//! - `config`: reading the TOML config file.
//!
//! ## The Plum data structure
//!
//! Keys are split on `:` by default, and each segment is one level of the trie. See
//! `store.PlumStore` for the interface. The repository's `docs/architecture.md`
//! has diagrams and a full description.
//!
//! ## Protocol
//!
//! The server takes one command per TCP connection: `PING`, `SET <key> <value>`,
//! `GET <key>` or `DELETE <key>`. It replies in plain text and closes the
//! connection.

pub const store = @import("core/store.zig");
pub const commands = @import("utils/commands.zig");
pub const handlers = @import("handlers/handler.zig");
pub const tokenize = @import("plumplugin").tokenize;
pub const orchestration = @import("orchestrator.zig");
pub const config = @import("utils/config/extractor.zig");
pub const hooks = @import("core/hooks.zig");

test {
    _ = store;
    _ = hooks;
}

test "commands with missing arguments return ERROR" {
    try @import("std").testing.expectEqualStrings("ERROR", commands.ExecuteCommand(.GET, ""));
    try @import("std").testing.expectEqualStrings("ERROR", commands.ExecuteCommand(.SET, ""));
    try @import("std").testing.expectEqualStrings("ERROR", commands.ExecuteCommand(.SET, "key"));
}

test "DELETE command removes a stored key" {
    const std = @import("std");
    const testing = std.testing;
    try store.InitPlumStore(.{
        .minimal = undefined,
        .arena = undefined,
        .gpa = testing.allocator,
        .io = testing.io,
        .environ_map = undefined,
        .preopens = undefined,
    }, ":");
    defer {
        store.GetPlumStore().deinit();
        testing.allocator.destroy(store.GetPlumStore());
    }

    try testing.expectEqualStrings("OK", commands.ExecuteCommand(.SET, "key value"));
    try testing.expectEqualStrings("OK", commands.ExecuteCommand(.DELETE, "key"));
    try testing.expectEqualStrings("NOT_FOUND", commands.ExecuteCommand(.GET, "key"));
    try testing.expectEqualStrings("NOT_FOUND", commands.ExecuteCommand(.DELETE, "key"));
    try testing.expectEqualStrings("ERROR", commands.ExecuteCommand(.DELETE, ""));
}
