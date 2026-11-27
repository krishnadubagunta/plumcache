//! Runs plugin hooks on asynchronous workers.
//!
//! Each plugin has its own worker, which takes events from a queue one at a time
//! in the order they were sent. A hook never sees the live trie: it gets a
//! snapshot, a private copy taken when the event is sent. Its changes are merged
//! back afterwards, and the latest change wins, whether a command or a hook made
//! it. See `plumplugin.snapshot`.
//!
//! Only the calling thread, which runs the commands, touches the live trie, so
//! it needs no lock.
//!
//! For a `Before*` hook the command waits until the worker has finished, then
//! merges its changes before going on. Changes the hook makes to the key or
//! value, in place and without changing the length, are used by the command.
//! Several plugins on one hook run one after another in load order, each with a
//! snapshot that includes the earlier changes.
//!
//! An `After*` event is queued only if the command succeeds, and the command
//! does not wait for it. Its changes are merged by the first command that starts
//! after it finishes, or by `drain` or `stop`. Until then commands do not see
//! them. Each worker gets its own copy of `key` and `value`, so changes to them
//! have no effect. A worker holds at most `max_pending` unmerged events: past
//! that, the next command that sends it one waits.
//!
//! Hooks cannot reject a command. Hooks changing the trie do not trigger further
//! hooks. The pointers a hook receives are valid only during the call.

const std = @import("std");
const plumplugin = @import("plumplugin");
const store = @import("store.zig");
const commands = @import("../utils/commands.zig");

const Plugin = plumplugin.plugin.Plugin;
const Snapshot = plumplugin.Snapshot;
const PlumTrie = plumplugin.PlumTrie;

/// The number of `After*` events a worker can have unmerged. Each holds a full
/// copy of the trie.
const max_pending = 4;

/// One event: what a worker needs to run its hook.
const Task = struct {
    worker: *Worker,
    live: *store.PlumStore,
    snapshot: *Snapshot,
    key: []u8,
    value: []u8,
    /// Set for a `Before*` event, whose sender is waiting. Otherwise the worker
    /// returns the task through `results`.
    done: ?*std.Io.Event,
};

/// One plugin's queue and the task that serves it.
const Worker = struct {
    plugin: *const Plugin,
    buffer: [max_pending]*Task,
    queue: std.Io.Queue(*Task),
    thread: std.Io.Future(void),
    /// When the snapshots of unmerged `After*` events were taken, oldest first.
    /// Only the sending thread uses this and `pending`.
    pending_times: [max_pending]i96,
    pending: usize,

    fn serve(self: *Worker, io: std.Io) void {
        // A closed queue still returns the tasks left in it.
        while (self.queue.getOneUncancelable(io)) |task| {
            self.plugin.run(&task.snapshot.trie, task.key, task.value);
            // Hash here to spare the thread that merges.
            _ = task.snapshot.trie.hash();
            if (task.done) |done| {
                done.set(io);
            } else {
                // `results` has room for every unmerged event.
                results.putOneUncancelable(io, task) catch unreachable;
            }
        } else |err| switch (err) {
            error.Closed => {},
        }
    }
};

/// One worker per plugin, in load order.
var workers: []Worker = &.{};
/// Finished `After*` events waiting to be merged.
var results: std.Io.Queue(*Task) = undefined;
var results_buffer: []*Task = &.{};
/// Set by `start`, and valid while there are workers.
var worker_io: std.Io = undefined;
var worker_gpa: std.mem.Allocator = undefined;

/// Starts a worker for each plugin, after stopping any earlier workers. The
/// plugins must stay valid until `stop`.
///
/// All functions here must be called from the same thread, the one that runs
/// commands.
pub fn start(io: std.Io, gpa: std.mem.Allocator, list: []const *const Plugin) !void {
    stop();
    if (list.len == 0) return;

    const new_workers = try gpa.alloc(Worker, list.len);
    errdefer gpa.free(new_workers);
    const new_buffer = try gpa.alloc(*Task, list.len * max_pending);
    errdefer gpa.free(new_buffer);
    results = .init(new_buffer);

    var started: usize = 0;
    errdefer for (new_workers[0..started]) |*worker| {
        worker.queue.close(io);
        worker.thread.await(io);
    };
    for (new_workers, list) |*worker, plugin| {
        worker.plugin = plugin;
        worker.pending = 0;
        worker.queue = .init(&worker.buffer);
        worker.thread = try io.concurrent(Worker.serve, .{ worker, io });
        started += 1;
    }

    workers = new_workers;
    results_buffer = new_buffer;
    worker_io = io;
    worker_gpa = gpa;
}

/// Runs and merges all queued events, then stops the workers. Call before
/// freeing the store.
pub fn stop() void {
    if (workers.len == 0) return;
    drain();
    for (workers) |*worker| worker.queue.close(worker_io);
    for (workers) |*worker| worker.thread.await(worker_io);
    worker_gpa.free(workers);
    worker_gpa.free(results_buffer);
    workers = &.{};
    results_buffer = &.{};
}

/// Waits for every event sent so far and merges its changes.
pub fn drain() void {
    while (pendingCount() > 0) _ = collect(true);
}

/// Merges the changes of finished events, without waiting for others.
pub fn merge() void {
    if (workers.len == 0) return;
    while (collect(false)) {}
}

/// Sends an event to the worker of every plugin for `kind`. Waits for `Before*`
/// hooks and merges their changes, but does not wait for `After*` hooks.
///
/// If a snapshot cannot be made, the event is skipped and a message printed.
pub fn run(kind: plumplugin.hook.HookType, plum_store: *store.PlumStore, key: []u8, value: []u8) void {
    const wait = switch (kind) {
        .BeforeGet, .BeforeSave, .BeforeDelete => true,
        .AfterGet, .AfterSave, .AfterDelete => false,
    };
    for (workers) |*worker| {
        if (worker.plugin.hook != kind) continue;
        const sent = if (wait) runNow(worker, plum_store, key, value) else post(worker, plum_store, key, value);
        sent catch |err| {
            std.debug.print("{t} event skipped for plugin {s}: {t}\n", .{ kind, worker.plugin.name, err });
        };
    }
}

/// Runs a `Before*` hook and merges its changes before returning.
fn runNow(worker: *Worker, plum_store: *store.PlumStore, key: []u8, value: []u8) !void {
    var done: std.Io.Event = .unset;
    var task: Task = .{
        .worker = worker,
        .live = plum_store,
        .snapshot = try Snapshot.create(&plum_store.primary_store.collection),
        .key = key,
        .value = value,
        .done = &done,
    };
    // The queue is only closed by `stop`, which runs on this thread.
    worker.queue.putOneUncancelable(worker_io, &task) catch unreachable;
    done.waitUncancelable(worker_io);
    apply(&task);
}

/// Queues an `After*` event without waiting for its hook.
fn post(worker: *Worker, plum_store: *store.PlumStore, key: []const u8, value: []const u8) !void {
    // Make room first, so that the snapshot includes what gets merged.
    while (worker.pending == max_pending) _ = collect(true);

    const task = try worker_gpa.create(Task);
    errdefer worker_gpa.destroy(task);
    const key_copy = try worker_gpa.dupe(u8, key);
    errdefer worker_gpa.free(key_copy);
    const value_copy = try worker_gpa.dupe(u8, value);
    errdefer worker_gpa.free(value_copy);
    task.* = .{
        .worker = worker,
        .live = plum_store,
        .snapshot = try Snapshot.create(&plum_store.primary_store.collection),
        .key = key_copy,
        .value = value_copy,
        .done = null,
    };
    worker.pending_times[worker.pending] = task.snapshot.taken_at;
    worker.pending += 1;
    worker.queue.putOneUncancelable(worker_io, task) catch unreachable;
}

/// Merges one finished `After*` event. Returns whether there was one, after
/// waiting for it if `wait` is set. Only wait while an event is pending.
fn collect(wait: bool) bool {
    var one: [1]*Task = undefined;
    const count = results.getUncancelable(worker_io, &one, @intFromBool(wait)) catch unreachable;
    if (count == 0) return false;
    const task = one[0];

    // Each worker finishes its events in order, so this was its oldest.
    const worker = task.worker;
    worker.pending -= 1;
    std.mem.copyForwards(i96, worker.pending_times[0..worker.pending], worker.pending_times[1..][0..worker.pending]);

    apply(task);
    worker_gpa.free(task.key);
    worker_gpa.free(task.value);
    worker_gpa.destroy(task);
    return true;
}

/// Merges a task's snapshot into the live trie, then frees the snapshot.
fn apply(task: *Task) void {
    const live = &task.live.primary_store.collection;
    task.snapshot.mergeInto(live) catch {
        std.debug.print("Out of memory, changes from plugin {s} only partly merged\n", .{task.worker.plugin.name});
    };
    task.snapshot.destroy();

    // Deletes matter only to snapshots taken before them.
    var oldest: ?i96 = null;
    for (workers) |worker| {
        if (worker.pending == 0) continue;
        oldest = @min(oldest orelse worker.pending_times[0], worker.pending_times[0]);
    }
    live.forgetDeletions(oldest orelse std.math.maxInt(i96));
    live.record_deletes = oldest != null;
}

fn pendingCount() usize {
    var count: usize = 0;
    for (workers) |worker| count += worker.pending;
    return count;
}

const testing = std.testing;

var log_buf: [1024]u8 = undefined;
var log_len: usize = 0;

fn record(comptime tag: []const u8) *const fn (*PlumTrie, []u8, []u8) void {
    return struct {
        fn run(_: *PlumTrie, key: []u8, value: []u8) void {
            const line = std.fmt.bufPrint(log_buf[log_len..], "{s}({s},{s}) ", .{ tag, key, value }) catch unreachable;
            log_len += line.len;
        }
    }.run;
}

fn upper(_: *PlumTrie, key: []u8, value: []u8) void {
    _ = key;
    for (value) |*c| c.* = std.ascii.toUpper(c.*);
}

fn scribble(_: *PlumTrie, key: []u8, value: []u8) void {
    @memset(key, '!');
    @memset(value, '!');
}

fn redirectKey(_: *PlumTrie, key: []u8, value: []u8) void {
    _ = value;
    @memcpy(key, "real");
}

fn startStore() !void {
    log_len = 0;
    try store.InitPlumStore(.{
        .minimal = undefined,
        .arena = undefined,
        .gpa = testing.allocator,
        .io = testing.io,
        .environ_map = undefined,
        .preopens = undefined,
    }, ":");
}

fn stopStore() void {
    stop();
    store.GetPlumStore().deinit();
    testing.allocator.destroy(store.GetPlumStore());
}

fn startHooks(list: []const *const Plugin) !void {
    try start(testing.io, testing.allocator, list);
}

/// Runs a command, then waits for the events it queued, so tests are ordered.
fn expectReply(expected: []const u8, command: commands.Command, args: []const u8) !void {
    try testing.expectEqualStrings(expected, commands.ExecuteCommand(command, args));
    drain();
}

const every_hook = [_]*const Plugin{
    &.{ .name = "bs", .hook = .BeforeSave, .run = record("BeforeSave") },
    &.{ .name = "as", .hook = .AfterSave, .run = record("AfterSave") },
    &.{ .name = "bg", .hook = .BeforeGet, .run = record("BeforeGet") },
    &.{ .name = "ag", .hook = .AfterGet, .run = record("AfterGet") },
    &.{ .name = "bd", .hook = .BeforeDelete, .run = record("BeforeDelete") },
    &.{ .name = "ad", .hook = .AfterDelete, .run = record("AfterDelete") },
};

test "each command runs its before and after hooks" {
    try startStore();
    defer stopStore();
    try startHooks(&every_hook);

    try expectReply("OK", .SET, "k v");
    try expectReply("v", .GET, "k");
    try expectReply("OK", .DELETE, "k");

    try testing.expectEqualStrings("BeforeSave(k,v) AfterSave(k,v) " ++
        "BeforeGet(k,) AfterGet(k,v) " ++
        "BeforeDelete(k,) AfterDelete(k,) ", log_buf[0..log_len]);
}

test "after hooks do not run when the operation fails" {
    try startStore();
    defer stopStore();
    try startHooks(&every_hook);

    try expectReply("NOT_FOUND", .GET, "k");
    try expectReply("NOT_FOUND", .DELETE, "k");

    try testing.expectEqualStrings("BeforeGet(k,) BeforeDelete(k,) ", log_buf[0..log_len]);
}

test "rejected requests run no hooks" {
    try startStore();
    defer stopStore();
    try startHooks(&every_hook);

    try expectReply("ERROR", .SET, "k");
    try expectReply("ERROR", .GET, "");
    try expectReply("ERROR", .DELETE, "");

    try testing.expectEqual(@as(usize, 0), log_len);
}

test "a BeforeSave hook can change what is stored" {
    try startStore();
    defer stopStore();
    try startHooks(&.{&.{ .name = "upper", .hook = .BeforeSave, .run = upper }});

    try expectReply("OK", .SET, "k value");
    try expectReply("VALUE", .GET, "k");
}

test "BeforeGet and BeforeDelete hooks can change the key used" {
    try startStore();
    defer stopStore();
    try expectReply("OK", .SET, "real v");
    try startHooks(&.{
        &.{ .name = "g", .hook = .BeforeGet, .run = redirectKey },
        &.{ .name = "d", .hook = .BeforeDelete, .run = redirectKey },
    });

    try expectReply("v", .GET, "fake");
    try expectReply("OK", .DELETE, "fake");
    stop();
    try expectReply("NOT_FOUND", .GET, "real");
}

test "after hooks cannot change the reply or the stored data" {
    try startStore();
    defer stopStore();
    try startHooks(&.{
        &.{ .name = "s", .hook = .AfterSave, .run = scribble },
        &.{ .name = "g", .hook = .AfterGet, .run = scribble },
    });

    try expectReply("OK", .SET, "k value");
    try expectReply("value", .GET, "k");
    try expectReply("value", .GET, "k");
}

test "plugins on the same hook run in load order" {
    try startStore();
    defer stopStore();
    try startHooks(&.{
        &.{ .name = "1", .hook = .BeforeSave, .run = record("first") },
        &.{ .name = "u", .hook = .BeforeSave, .run = upper },
        &.{ .name = "2", .hook = .BeforeSave, .run = record("second") },
    });

    try expectReply("OK", .SET, "k v");

    try testing.expectEqualStrings("first(k,v) second(k,V) ", log_buf[0..log_len]);
}

fn deleteKey(trie: *PlumTrie, key: []u8, _: []u8) void {
    trie.delete(key) catch unreachable;
}

fn overwriteKey(trie: *PlumTrie, key: []u8, _: []u8) void {
    trie.set(key, "replaced") catch unreachable;
}

fn countSaves(trie: *PlumTrie, _: []u8, _: []u8) void {
    trie.set("stats:saves", "1") catch unreachable;
}

fn evictOld(trie: *PlumTrie, _: []u8, _: []u8) void {
    if (trie.root.findChild("old") != null) trie.delete("old") catch unreachable;
}

test "a hook can write to the trie" {
    try startStore();
    defer stopStore();
    try startHooks(&.{&.{ .name = "stats", .hook = .AfterSave, .run = countSaves }});

    try expectReply("OK", .SET, "k v");
    try expectReply("1", .GET, "stats:saves");
}

test "a hook can evict other keys from the trie" {
    try startStore();
    defer stopStore();
    try expectReply("OK", .SET, "old v");
    try startHooks(&.{&.{ .name = "evict", .hook = .BeforeSave, .run = evictOld }});

    try expectReply("OK", .SET, "new v");
    try expectReply("NOT_FOUND", .GET, "old");
    try expectReply("v", .GET, "new");
}

test "GET replies with the value found even if AfterGet deletes the key" {
    try startStore();
    defer stopStore();
    try expectReply("OK", .SET, "k value");
    try startHooks(&.{&.{ .name = "once", .hook = .AfterGet, .run = deleteKey }});

    try expectReply("value", .GET, "k");
    try expectReply("NOT_FOUND", .GET, "k");
}

test "GET replies with the value found even if AfterGet overwrites it" {
    try startStore();
    defer stopStore();
    try expectReply("OK", .SET, "k value");
    try startHooks(&.{&.{ .name = "touch", .hook = .AfterGet, .run = overwriteKey }});

    try expectReply("value", .GET, "k");
    try expectReply("replaced", .GET, "k");
}

var gate: std.Io.Event = .unset;
var gate_timed_out = false;
var hook_thread: std.Thread.Id = 0;

fn waitForGate(_: *PlumTrie, _: []u8, _: []u8) void {
    gate.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } }) catch {
        gate_timed_out = true;
    };
}

fn noteThread(_: *PlumTrie, _: []u8, _: []u8) void {
    hook_thread = std.Thread.getCurrentId();
}

var saves_seen: usize = 0;

fn countCalls(_: *PlumTrie, _: []u8, _: []u8) void {
    saves_seen += 1;
}

/// Another event may already have removed the key.
fn deleteIfPresent(trie: *PlumTrie, key: []u8, _: []u8) void {
    trie.delete(key) catch {};
}

fn deleteAfterGate(trie: *PlumTrie, key: []u8, value: []u8) void {
    waitForGate(trie, key, value);
    deleteIfPresent(trie, key, value);
}

var wrote: std.Io.Event = .unset;

/// Writes first, then keeps running until the gate opens.
fn deriveThenWait(trie: *PlumTrie, key: []u8, value: []u8) void {
    if (!std.mem.eql(u8, value, "first")) return;
    trie.set(key, "derived") catch unreachable;
    wrote.set(testing.io);
    waitForGate(trie, key, value);
}

/// Waits for the gate before writing.
fn waitThenDerive(trie: *PlumTrie, key: []u8, value: []u8) void {
    if (!std.mem.eql(u8, value, "first")) return;
    waitForGate(trie, key, value);
    trie.set(key, "derived") catch unreachable;
}

fn resetEvents() void {
    gate.reset();
    wrote.reset();
    gate_timed_out = false;
}

fn mirror(trie: *PlumTrie, key: []u8, value: []u8) void {
    var buf: [64]u8 = undefined;
    for (0..20) |i| {
        trie.set(std.fmt.bufPrint(&buf, "mirror:{s}:{d}", .{ key, i }) catch unreachable, value) catch unreachable;
    }
}

test "the reply does not wait for an After hook" {
    try startStore();
    defer stopStore();
    gate.reset();
    gate_timed_out = false;
    try startHooks(&.{&.{ .name = "slow", .hook = .AfterSave, .run = waitForGate }});

    // Not `expectReply`: that would wait for the hook.
    try testing.expectEqualStrings("OK", commands.ExecuteCommand(.SET, "k v"));
    gate.set(testing.io);
    drain();

    try testing.expect(!gate_timed_out);
}

test "hooks run on a worker, and the command waits for Before hooks" {
    try startStore();
    defer stopStore();
    hook_thread = 0;
    try startHooks(&.{&.{ .name = "who", .hook = .BeforeSave, .run = noteThread }});

    try testing.expectEqualStrings("OK", commands.ExecuteCommand(.SET, "k v"));

    // No drain: the hook must already have finished.
    try testing.expect(hook_thread != 0);
    try testing.expect(hook_thread != std.Thread.getCurrentId());
}

test "a worker receives its events in order, with their own copies" {
    try startStore();
    defer stopStore();
    try startHooks(&.{&.{ .name = "log", .hook = .AfterSave, .run = record("saved") }});

    for ([_][]const u8{ "a 1", "b 2", "c 3" }) |args| {
        try testing.expectEqualStrings("OK", commands.ExecuteCommand(.SET, args));
    }
    drain();

    try testing.expectEqualStrings("saved(a,1) saved(b,2) saved(c,3) ", log_buf[0..log_len]);
}

test "stop runs every queued event, even past the queue size" {
    try startStore();
    defer stopStore();
    saves_seen = 0;
    try startHooks(&.{&.{ .name = "count", .hook = .AfterSave, .run = countCalls }});

    for (0..2000) |_| _ = commands.ExecuteCommand(.SET, "k v");
    stop();

    try testing.expectEqual(@as(usize, 2000), saves_seen);
}

test "workers and commands can use the trie at the same time" {
    try startStore();
    defer stopStore();
    try startHooks(&.{
        &.{ .name = "mirror", .hook = .AfterSave, .run = mirror },
        &.{ .name = "evict", .hook = .AfterGet, .run = deleteIfPresent },
    });

    var buf: [32]u8 = undefined;
    for (0..300) |i| {
        try testing.expectEqualStrings("OK", commands.ExecuteCommand(.SET, try std.fmt.bufPrint(&buf, "k{d} v", .{i})));
        _ = commands.ExecuteCommand(.GET, try std.fmt.bufPrint(&buf, "k{d}", .{i / 2}));
    }
    drain();

    try expectReply("v", .GET, "mirror:k299:19");
}

test "an After hook's changes are not visible until it finishes" {
    try startStore();
    defer stopStore();
    try expectReply("OK", .SET, "k v");
    resetEvents();
    try startHooks(&.{&.{ .name = "once", .hook = .AfterGet, .run = deleteAfterGate }});

    // Not `expectReply`: that would wait for the hook.
    try testing.expectEqualStrings("v", commands.ExecuteCommand(.GET, "k"));
    try testing.expectEqualStrings("v", commands.ExecuteCommand(.GET, "k"));
    gate.set(testing.io);
    drain();

    try testing.expect(!gate_timed_out);
    try testing.expectEqualStrings("NOT_FOUND", commands.ExecuteCommand(.GET, "k"));
}

test "a client write made after a hook's write wins" {
    try startStore();
    defer stopStore();
    resetEvents();
    try startHooks(&.{&.{ .name = "derive", .hook = .AfterSave, .run = deriveThenWait }});

    try testing.expectEqualStrings("OK", commands.ExecuteCommand(.SET, "k first"));
    try wrote.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
    try testing.expectEqualStrings("OK", commands.ExecuteCommand(.SET, "k second"));
    gate.set(testing.io);
    drain();

    try testing.expect(!gate_timed_out);
    try expectReply("second", .GET, "k");
}

test "a hook write made after a client's write wins" {
    try startStore();
    defer stopStore();
    resetEvents();
    try startHooks(&.{&.{ .name = "derive", .hook = .AfterSave, .run = waitThenDerive }});

    try testing.expectEqualStrings("OK", commands.ExecuteCommand(.SET, "k first"));
    try testing.expectEqualStrings("OK", commands.ExecuteCommand(.SET, "k second"));
    gate.set(testing.io);
    drain();

    try testing.expect(!gate_timed_out);
    try expectReply("derived", .GET, "k");
}

test "finished hooks are merged by the next command, without drain" {
    try startStore();
    defer stopStore();
    try startHooks(&.{&.{ .name = "stats", .hook = .AfterSave, .run = countSaves }});
    try testing.expectEqualStrings("OK", commands.ExecuteCommand(.SET, "k v"));

    for (0..200) |_| {
        if (std.mem.eql(u8, commands.ExecuteCommand(.GET, "stats:saves"), "1")) return;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.NeverMerged;
}

test "deletes are only remembered while snapshots are waiting to merge" {
    try startStore();
    defer stopStore();
    resetEvents();
    try startHooks(&.{&.{ .name = "slow", .hook = .AfterSave, .run = waitForGate }});
    const live = &store.GetPlumStore().primary_store.collection;

    try testing.expectEqualStrings("OK", commands.ExecuteCommand(.SET, "k v"));
    try testing.expectEqualStrings("OK", commands.ExecuteCommand(.DELETE, "k"));
    try testing.expectEqual(1, live.deletions.count());
    gate.set(testing.io);
    drain();

    try testing.expectEqual(0, live.deletions.count());
    try testing.expect(!live.record_deletes);
}
