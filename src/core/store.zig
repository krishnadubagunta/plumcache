//! `PlumStore`: the public interface to the Plum data structure.
//!
//! ```
//! PlumStore                  one global instance
//! └── primary_store: Store
//!     ├── interner           InternPool of key segments
//!     └── collection         PlumTrie of PlumAtom nodes
//! ```
//!
//! The trie, atoms and intern pool come from the `plumplugin` package.
//!
//! Call `InitPlumStore` once at startup, then use `GetPlumStore`.
//! The trie is not thread-safe. Only the thread running commands may use it;
//! plugin hooks work on snapshots.

const std = @import("std");
const plumplugin = @import("plumplugin");
const trie = plumplugin.trie;
const intern = plumplugin.intern;

/// The pool created by the most recent `Store.init`. Each `Store` also keeps its
/// own pointer, in `Store.interner`.
var interner: *intern.InternPool = undefined;

/// One storage backend: a `PlumTrie` and the `InternPool` it uses.
const Store = struct {
    /// Process context used for allocation.
    __proc: std.process.Init,
    /// The pool of key segments, owned by this store.
    interner: *intern.InternPool,
    /// The trie holding the data.
    collection: trie.PlumTrie,

    /// Creates the intern pool and an empty trie. The store keeps its own copy of
    /// `delimiter`.
    pub fn init(proc: std.process.Init, delimiter: []const u8) !Store {
        if (delimiter.len == 0) return error.EmptyDelimiter;
        const owned_delimiter = try proc.gpa.dupe(u8, delimiter);
        errdefer proc.gpa.free(owned_delimiter);
        // Allocate and initialize the intern pool.
        interner = try proc.gpa.create(intern.InternPool);
        interner.* = intern.InternPool.init(proc.gpa);

        return Store{
            .__proc = proc,
            .interner = interner,
            .collection = try trie.PlumTrie.init(proc, interner, owned_delimiter),
        };
    }

    /// Frees the trie, then the intern pool.
    pub fn deinit(self: *Store) void {
        // The trie releases its paths into the interner, so it goes first.
        self.collection.deinit();
        self.__proc.gpa.free(self.collection.delimiter);
        self.interner.deinit();
        // Free the memory for the interner struct itself, as it was `create`d.
        self.__proc.gpa.destroy(self.interner);
    }

    /// Stores a copy of `value` at `key`.
    pub fn set(self: *Store, key: []const u8, value: []const u8) error{OutOfMemory}!void {
        self.collection.set(key, value) catch |err| {
            return err;
        };
    }

    /// Returns the value at `key`. Returns `error.KeyNotFound` if the path does not
    /// exist or its node has no value.
    pub fn get(self: *Store, key: []const u8) error{KeyNotFound}!?[]u8 {
        if (try self.collection.get(key)) |value| {
            return value;
        } else {
            return error.KeyNotFound;
        }
    }

    /// Removes `key` and every key under it.
    pub fn delete(self: *Store, key: []const u8) error{ KeyNotFound, OutOfMemory }!void {
        try self.collection.delete(key);
    }
};

/// The global store. Undefined until `InitPlumStore` succeeds.
var plum_store: *PlumStore = undefined;

/// Returns the global store.
///
/// Calling this before `InitPlumStore` has succeeded is undefined behavior.
pub fn GetPlumStore() *PlumStore {
    return plum_store;
}

/// Creates the global store. Call once, before `GetPlumStore`.
///
/// Returns `error.PlumStoreInitError` if the store cannot be allocated, or the
/// error from `PlumStore.init`.
pub fn InitPlumStore(proc: std.process.Init, delimiter: []const u8) !void {
    // Allocate memory for the global PlumStore instance.
    plum_store = proc.gpa.create(PlumStore) catch return error.PlumStoreInitError;
    // Initialize the PlumStore instance. If initialization fails, destroy the
    // allocated memory and return the error.
    plum_store.* = PlumStore.init(proc, delimiter) catch |err| {
        proc.gpa.destroy(plum_store);
        return err;
    };
}

/// The key-value store used by the command handlers.
///
/// Keys are paths split on the store's delimiter. See `PlumTrie` for how they are interpreted.
pub const PlumStore = struct {
    /// Process context used for allocation.
    __proc: std.process.Init,
    /// The backend holding all data.
    primary_store: Store,
    /// The latest reply copied with `keepReply`.
    reply: ?[]u8 = null,

    /// Creates an empty store that splits keys on `delimiter`. Returns
    /// `error.EmptyDelimiter` if it is empty.
    pub fn init(proc: std.process.Init, delimiter: []const u8) !PlumStore {
        return PlumStore{
            .__proc = proc,
            .primary_store = try Store.init(proc, delimiter),
        };
    }

    /// Frees all stored data.
    ///
    /// For the global store, the caller must also destroy the `PlumStore` itself.
    pub fn deinit(self: *PlumStore) void {
        if (self.reply) |reply| self.__proc.gpa.free(reply);
        self.primary_store.deinit();
    }

    /// Copies `value` so that it stays readable if the trie changes. The copy is
    /// valid until the next call.
    pub fn keepReply(self: *PlumStore, value: []const u8) error{OutOfMemory}![]const u8 {
        const copy = try self.__proc.gpa.dupe(u8, value);
        if (self.reply) |old| self.__proc.gpa.free(old);
        self.reply = copy;
        return copy;
    }

    /// Stores a copy of `value` at `key`, replacing any existing value.
    pub fn set(self: *PlumStore, key: []const u8, value: []const u8) error{OutOfMemory}!void {
        self.primary_store.set(key, value) catch |err| {
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
            }
        };
    }

    /// Returns the value at `key`, or `error.KeyNotFound` if there is none.
    ///
    /// The slice belongs to the store and is invalidated when the key is overwritten
    /// or deleted.
    pub fn get(self: *PlumStore, key: []const u8) ![]u8 {
        if (try self.primary_store.get(key)) |value| {
            return value;
        } else {
            return error.KeyNotFound;
        }
    }

    /// Removes `key` and every key under it.
    ///
    /// Returns `error.KeyNotFound` if the path does not exist.
    pub fn delete(self: *PlumStore, key: []const u8) error{ KeyNotFound, OutOfMemory }!void {
        try self.primary_store.delete(key);
    }
};

fn testProc() std.process.Init {
    return .{
        .minimal = undefined,
        .arena = undefined,
        .gpa = std.testing.allocator,
        .io = std.testing.io,
        .environ_map = undefined,
        .preopens = undefined,
    };
}

test "deinit frees nested, shared and overwritten entries" {
    var s = try PlumStore.init(testProc(), ":");
    defer s.deinit();

    try s.set("a:b", "one");
    try s.set("a:b", "two");
    try s.set("c:b", "three");
    try std.testing.expectEqualStrings("two", try s.get("a:b"));
    try std.testing.expectEqualStrings("three", try s.get("c:b"));
}

test "deinit works after the intern pool has grown" {
    var s = try PlumStore.init(testProc(), ":");
    defer s.deinit();

    var buf: [16]u8 = undefined;
    for (0..200) |i| {
        try s.set(try std.fmt.bufPrint(&buf, "key{d}", .{i}), "v");
    }
}

test "delete removes a key and its children only" {
    var s = try PlumStore.init(testProc(), ":");
    defer s.deinit();

    try s.set("a:b:c", "child");
    try s.set("a:d", "sibling");
    try s.delete("a:b");

    try std.testing.expectError(error.KeyNotFound, s.get("a:b"));
    try std.testing.expectError(error.KeyNotFound, s.get("a:b:c"));
    try std.testing.expectEqualStrings("sibling", try s.get("a:d"));
    try std.testing.expectError(error.KeyNotFound, s.delete("missing"));

    try s.set("a:b", "again");
    try std.testing.expectEqualStrings("again", try s.get("a:b"));
}

test "keys are split on ':' into separate levels" {
    var s = try PlumStore.init(testProc(), ":");
    defer s.deinit();

    try s.set("user:name", "Alice");
    try s.delete("user");
    try std.testing.expectError(error.KeyNotFound, s.get("user:name"));
}

test "keys are split on the given delimiter only" {
    var config_value = [_]u8{ '-', '>' };
    var s = try PlumStore.init(testProc(), &config_value);
    defer s.deinit();
    // The store must keep its own copy: the config is freed after startup.
    @memset(&config_value, 'x');

    try s.set("a->b", "nested");
    try s.set("c:d", "flat");
    try s.delete("a");
    try std.testing.expectError(error.KeyNotFound, s.get("a->b"));
    try std.testing.expectError(error.KeyNotFound, s.delete("c"));
    try std.testing.expectEqualStrings("flat", try s.get("c:d"));
}

test "an empty delimiter is rejected" {
    try std.testing.expectError(error.EmptyDelimiter, PlumStore.init(testProc(), ""));
}
