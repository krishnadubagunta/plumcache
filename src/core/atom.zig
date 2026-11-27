//! The nodes of the Plum data structure.
//!
//! ```
//! PlumAtom                      a node in the trie
//! ├── pure: PurePlumAtom        the node's own data
//! │   ├── path                  its key segment, interned
//! │   ├── value                 optional value, owned by the atom
//! │   └── access_count, last_accessed, created_at
//! └── children                  segment -> *PlumAtom
//! ```

const std = @import("std");
const intern = @import("intern.zig");

/// Optional initial access metadata for `PurePlumAtom.init`.
pub const AtomOptions = struct {
    /// Initial access count.
    access_count: i16 = 0,
    /// Initial last-access time in nanoseconds.
    last_accessed: i64 = 0,
};

/// A node's data without its tree links: segment, value and access metadata.
///
/// The metadata is intended for eviction policies. None is implemented yet.
pub const PurePlumAtom = struct {
    /// The interned key segment, or `null` after `deinit`.
    path: ?[]const u8,
    /// The value, owned by this atom. `null` for a node that is only a path step.
    value: ?[]u8,
    /// Number of `get`s that reached this node. Wraps on overflow.
    access_count: i16,
    /// Wall-clock time of the latest `get`, in nanoseconds. 0 until the first.
    last_accessed: i96,
    /// Wall-clock time the atom was created, in nanoseconds.
    created_at: i96,

    /// Process context: `gpa` allocates the value, `io` reads the clock.
    __proc: std.process.Init,

    /// Creates an atom with no value, interning `path` in `interner`.
    ///
    /// `options`, if given, sets the initial `access_count` and `last_accessed`.
    pub fn init(proc: std.process.Init, path: []const u8, interner: *intern.InternPool, options: ?AtomOptions) !PurePlumAtom {
        var access_count: i16 = 0;
        var last_accessed: i64 = 0;
        // If options are provided, use them to set initial access metadata.
        if (options) |opt| {
            access_count = opt.access_count;
            last_accessed = opt.last_accessed;
        }
        // Get the current wall-clock time for `created_at`.
        const now = std.Io.Timestamp.now(proc.io, .real);
        // Intern the segment so equal segments share one copy.
        const interned = try interner.intern(path);
        return PurePlumAtom{
            .__proc = proc,
            .path = interned,
            .value = null, // Value is initially null and set later by `setValue`.
            .access_count = access_count,
            .last_accessed = last_accessed,
            .created_at = now.nanoseconds,
        };
    }

    /// Frees the value and releases the segment from `interner`.
    pub fn deinit(self: *PurePlumAtom, interner: *intern.InternPool) void {
        interner.deintern(self.path.?); // De-intern the path.
        self.path = null;
        if (self.value) |value| self.__proc.gpa.free(value);
        self.value = null;
    }

    /// Replaces the value with a copy of `value`.
    ///
    /// The old value is freed only after the copy succeeds, so it is kept if
    /// allocation fails.
    pub fn setValue(self: *PurePlumAtom, value: []const u8) !void {
        // Duplicate first, so the old value survives if allocation fails.
        const copy = try self.__proc.gpa.dupe(u8, value);
        if (self.value) |old| self.__proc.gpa.free(old);
        self.value = copy;
    }

    /// Records an access: increments `access_count` and sets `last_accessed` to now.
    pub fn updateAccessCount(self: *PurePlumAtom) void {
        // Wrapping addition: after the largest i16 value comes the smallest.
        self.access_count = self.access_count +% 1;
        // Update the `last_accessed` timestamp to the current time.
        self.last_accessed = std.Io.Timestamp.now(self.__proc.io, .real).nanoseconds;
    }
};

/// A trie node: a `PurePlumAtom` plus its children.
///
/// A node can hold a value and have children at the same time.
pub const PlumAtom = struct {
    /// This node's segment, value and metadata.
    pure: PurePlumAtom,
    /// Process context. Its `gpa` allocates child nodes.
    __proc: std.process.Init,
    /// Children by segment. Each key is the child's interned `path`, and the map
    /// owns the child nodes.
    children: std.StringHashMap(*PlumAtom),

    /// Creates a node for the segment `key`, with no value and no children.
    pub fn init(
        mainInit: std.process.Init,
        key: []const u8,
        interner: *intern.InternPool,
    ) !PlumAtom {
        // Initialize an empty hash map for children using the provided allocator.
        const children = std.StringHashMap(*PlumAtom).init(mainInit.gpa);

        return PlumAtom{
            // Initialize the embedded `PurePlumAtom` with the given key and no initial options.
            .pure = try PurePlumAtom.init(mainInit, key, interner, null),
            .__proc = mainInit,
            .children = children,
        };
    }

    /// Frees all descendants, then this node's map, value and segment.
    ///
    /// Does not free the `PlumAtom` itself. For a heap-allocated node, the caller
    /// must then destroy it.
    pub fn deinit(self: *PlumAtom, interner: *intern.InternPool) void {
        // Recursively deinitialize and destroy every child `PlumAtom`.
        var children = self.children.valueIterator();
        while (children.next()) |child| {
            child.*.deinit(interner);
            self.__proc.gpa.destroy(child.*);
        }
        // Deinitialize the hash map used for children, freeing its internal memory.
        self.children.deinit();
        // Release this atom's path and value.
        self.pure.deinit(interner);
    }

    /// Creates a child for the segment `key` and returns it.
    ///
    /// The segment must not already have a child. Check with `findChild` first.
    pub fn addChild(self: *PlumAtom, key: []const u8, interner: *intern.InternPool) !*PlumAtom {
        // Allocate memory for the new child `PlumAtom` struct.
        const child = try self.__proc.gpa.create(PlumAtom);
        errdefer self.__proc.gpa.destroy(child);
        // Initialize the newly allocated child `PlumAtom` with the given key.
        child.* = try PlumAtom.init(self.__proc, key, interner);
        errdefer child.deinit(interner);
        // Insert the new child into the `children` hash map of the current atom.
        // The key for the hash map is the interned path of the child's `PurePlumAtom`.
        try self.children.put(child.pure.path.?, child);
        return child;
    }

    /// Returns the direct child for the segment `key`, or `null`.
    pub fn findChild(self: *const PlumAtom, key: []const u8) ?*PlumAtom {
        // Use the hash map's `get` method to find the child.
        // The `get` method returns `null` if the key is not found.
        return self.children.get(key);
    }
};
