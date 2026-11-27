//! `PlumTrie`: the tree at the heart of the Plum data structure.
//!
//! A key is split on a delimiter, `:` by default, into segments, and each segment is one step down the tree.
//! Nodes are `PlumAtom`s. Their segment strings live in a shared `InternPool`.
//!
//! After setting `user:1001:name`, `user:1001:email` and `user:1002:name`:
//!
//! ```
//! root ""
//! └── user                      (no value)
//!     ├── 1001                  (no value)
//!     │   ├── name   = "Alice"      path ─┐
//!     │   └── email  = "..."              ├─> one interned "name", count 2
//!     └── 1002                  (no value)│
//!         └── name   = "Bob"        path ─┘
//!
//! InternPool: ""=1  user=1  1001=1  1002=1  name=2  email=1
//! ```
//!
//! Each operation takes O(m) time on average for a key of m bytes. Deleting also
//! costs time proportional to the size of the removed branch.

const std = @import("std");
const atom = @import("atom.zig");
const intern = @import("intern.zig");
const tokenize = @import("../utils/tokenize.zig");

/// A trie of `PlumAtom`s indexed by the segments of delimited keys.
///
/// With the default delimiter, empty segments are ignored, so `a::b` and
/// `:a:b:` mean the same as `a:b`. A key with no segments, such as `:`, refers
/// to the root.
pub const PlumTrie = struct {
    /// The pool holding every segment string. The trie does not own it.
    interner: *intern.InternPool,
    /// The string that splits keys into segments. The trie does not own it.
    delimiter: []const u8,
    /// The root node. Its segment is the empty string.
    root: atom.PlumAtom,
    /// Process context. Its `gpa` allocates nodes and values.
    __proc: std.process.Init,

    /// Creates a trie containing only the root node.
    ///
    /// `interner` and `delimiter` must outlive the trie. `delimiter` must not be
    /// empty.
    pub fn init(proc: std.process.Init, interner: *intern.InternPool, delimiter: []const u8) !PlumTrie {
        return PlumTrie{
            .delimiter = delimiter,
            .__proc = proc,
            .interner = interner,
            .root = try atom.PlumAtom.init(proc, "", interner), // Initialize the root node with an empty key.
        };
    }

    /// Frees every node and value, and releases their segments from the pool.
    pub fn deinit(self: *PlumTrie) void {
        // Recursively deinitialize the root atom, which will deinitialize all its children.
        self.root.deinit(self.interner);
    }

    /// Stores a copy of `value` at `full_key`, creating any missing nodes.
    ///
    /// An existing value is replaced. If allocation fails, nodes already created
    /// remain in the trie without a value.
    pub fn set(self: *PlumTrie, full_key: []const u8, value: []const u8) !void {
        // Tokenize the full key into segments. `null` indicates using the default delimiter.
        var tokens = tokenize.Tokenize(full_key, self.delimiter);
        // Start traversal from the root node.
        var current: *atom.PlumAtom = &self.root;

        // Iterate through each segment of the key.
        while (tokens.next()) |segment| {
            // Try to find a child node corresponding to the current segment.
            const maybe_child = current.findChild(segment);

            if (maybe_child) |child| {
                // If a child exists, move to that child node.
                current = child;
            } else {
                // If no child exists, create a new `PlumAtom` for this segment and add it.
                current = try current.addChild(segment, self.interner);
            }
        }

        // Once at the final node, set its `PurePlumAtom`'s value.
        try current.pure.setValue(value);
    }

    /// Returns the value at `full_key`, or `null` if the node exists without one.
    ///
    /// Returns `error.KeyNotFound` if the path does not exist. Reaching a node
    /// updates its access metadata, even if it has no value.
    ///
    /// The returned slice belongs to the trie and is invalidated when the key is
    /// overwritten or deleted.
    pub fn get(self: *PlumTrie, full_key: []const u8) error{KeyNotFound}!?[]u8 {
        // Tokenize the full key into segments.
        var tokens = tokenize.Tokenize(full_key, self.delimiter);
        // Start traversal from the root node.
        var current: *atom.PlumAtom = &self.root;

        // Iterate through each segment of the key.
        while (tokens.next()) |segment| {
            // Try to find a child node corresponding to the current segment.
            // If not found, the key path does not exist, so return `error.KeyNotFound`.
            const child = current.findChild(segment) orelse return error.KeyNotFound;
            // Move to the found child node.
            current = child;
        }

        // Once at the final node, update its access count and return its value.
        current.pure.updateAccessCount();
        return current.pure.value;
    }

    /// Removes the node at `full_key` together with all of its descendants.
    ///
    /// Ancestors left without a value or children are kept. The root cannot be
    /// removed. Returns `error.KeyNotFound` if the path does not exist or the key
    /// has no segments.
    pub fn delete(self: *PlumTrie, full_key: []const u8) error{KeyNotFound}!void {
        var tokens = tokenize.Tokenize(full_key, self.delimiter);
        var parent: *atom.PlumAtom = &self.root;
        var segment = tokens.next() orelse return error.KeyNotFound;

        // Walk down to the parent of the node being deleted.
        while (tokens.next()) |next_segment| {
            parent = parent.findChild(segment) orelse return error.KeyNotFound;
            segment = next_segment;
        }

        // Unlink the node first, then free it along with its descendants.
        const removed = parent.children.fetchRemove(segment) orelse return error.KeyNotFound;
        removed.value.deinit(self.interner);
        self.__proc.gpa.destroy(removed.value);
    }
};
