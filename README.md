# PlumCache

An in-memory key-value store written in Zig. Data is kept in the **Plum** data structure: a trie of key segments with shared, interned strings.

PlumCache is under active development. See [Current limitations](#current-limitations) before relying on it.

## The Plum data structure

Keys are split on `:` by default. Each segment is one level of the tree, so related keys share a branch. For `user:1001:name`, `user:1001:email` and `user:1002:name`:

```mermaid
flowchart LR
    root(["root"]) --> user(["user"])
    user --> a(["1001"])
    user --> b(["1002"])
    a --> n1["name = Alice"]
    a --> e["email = alice@example.com"]
    b --> n2["name = Bob"]
```

See [docs/architecture.md](docs/architecture.md) for the types involved, string interning, how each operation works and key edge cases.

## Requirements

- Zig 0.17.1 or later
- macOS or Linux (plugins load `.dylib` or `.so` files)

## Quick start

From the project folder:

```bash
zig build run
```

The server prints `Listening on 127.0.0.1:8080`. In another terminal:

```bash
echo "PING" | nc 127.0.0.1 8080                       # PONG
echo "SET user:1001:name Alice" | nc 127.0.0.1 8080   # OK
echo "GET user:1001:name" | nc 127.0.0.1 8080         # Alice
echo "DELETE user:1001" | nc 127.0.0.1 8080           # OK
echo "GET user:1001:name" | nc 127.0.0.1 8080         # NOT_FOUND
```

`zig build` alone puts the executable at `zig-out/bin/plum`. Start it from a folder that contains `default_config.toml`, or set `CONFIG_FILE_PATH`.

Data lives only in memory and is lost when the server stops.

## Protocol

PlumCache uses a plain-text protocol over TCP.

- **One command per connection.** The server reads once, replies and closes the connection. The single read is intentional: it is meant to avoid race conditions in a multi-threaded design.
- **Send each command in a single write**, at most 1024 bytes. Anything that does not arrive in that first read is not processed.
- **Replies have no framing and no trailing newline.** The connection closing marks the end of a reply.
- **Command names are case-sensitive.** An unknown command closes the connection without a reply.
- **Spaces separate arguments.** Keys and values cannot contain spaces. Extra arguments are ignored, so `SET k hello world` stores `hello`.

Because replies are plain strings, a stored value of `OK`, `NOT_FOUND` or `ERROR` looks the same as that status.

The server currently handles one connection at a time, so an idle client delays all others until it sends data or disconnects.

## Commands

| Command | Reply |
| --- | --- |
| `PING` | `PONG` |
| `SET <key> <value>` | `OK`. `ERROR` if the key or value is missing, or memory runs out. |
| `GET <key>` | The value, or `NOT_FOUND`. `ERROR` if the key is missing. |
| `DELETE <key>` | `OK`, or `NOT_FOUND`. `ERROR` if the key is missing. |

`DELETE` removes the key **and every key under it**. `DELETE user` removes `user:1001:name` too, and returns `OK` even if `user` never had a value of its own.

## Configuration

PlumCache reads `./default_config.toml`, relative to the folder you start it from. Set `CONFIG_FILE_PATH` to use another file:

```bash
CONFIG_FILE_PATH=/path/to/config.toml ./zig-out/bin/plum
```

The default file:

```toml
port = 8080
delimiter = ":"

[plugins.eviction]
srcSet = []

[plugins.queue]
srcSet = []
```

| Setting | Meaning |
| --- | --- |
| `port` | TCP port, from 0 to 65535. The host is always `127.0.0.1`. |
| `delimiter` | The string that splits keys into levels. Optional, `:` by default. It cannot be empty. Avoid spaces, which separate command arguments. |
| `plugins.eviction.srcSet` | Names of eviction plugins to load. |
| `plugins.queue.srcSet` | Names of queue plugins to load. |

All settings except `delimiter` are required. The server does not start if the file is missing, lacks a required setting or has an invalid value.

## Plugins

A plugin is a shared library that runs code before or after cache operations. It is defined by the [plumplugin](https://github.com/krishnadubagunta/plumplugin) package:

| Field | Meaning |
| --- | --- |
| `name` | Plugin name. |
| `hook` | The one hook the plugin runs on. |
| `run` | `fn (trie: *PlumTrie, key: []u8, value: []u8) void` |

### When hooks run

| Hook | Runs | `value` |
| --- | --- | --- |
| `BeforeSave` | Before `SET` stores. | The value to be stored. |
| `AfterSave` | After a successful `SET`. | The stored value. |
| `BeforeGet` | Before `GET` looks up the key. | Empty. |
| `AfterGet` | After `GET` finds a value. | The value found. |
| `BeforeDelete` | Before `DELETE` removes the key. | Empty. |
| `AfterDelete` | After a successful `DELETE`. | Empty. |

Each plugin has its own worker, which handles one event at a time, in order.

- **`Before*` hooks: the command waits.** Their changes are merged before the command continues. Editing the bytes of `key` or `value` in place also changes what the command uses. The length cannot change. Several plugins on one hook run in load order (eviction plugins first, then queue plugins), and each sees earlier changes.
- **`After*` hooks: the command does not wait.** They are sent only if the operation succeeds. Editing `key` or `value` has no effect.
- **`After*` changes appear later.** They are merged by the first command that starts after the hook finishes. A command sent right after the one that triggered a hook may not see its changes. For example, an `AfterGet` hook that deletes a key cannot guarantee the key is read only once.
- **Each worker can have 4 unmerged `After*` events.** The next command that sends it another waits. A hook that never returns therefore eventually stops the server. A stuck `Before*` hook stops it at once.
- Hooks cannot reject a command. Requests rejected for missing arguments, and `PING`, run no hooks.
- Events and unmerged changes are lost when the server stops.

### Using the trie

A hook receives a **snapshot**: its own copy of the whole trie, taken when the event is sent. It does not see changes made after that. No locking is needed.

| To | Use |
| --- | --- |
| Read a value | `trie.get(key)`. This also updates access data. |
| Store a value | `trie.set(key, value)` |
| Delete a key and everything under it | `trie.delete(key)` |
| Visit nodes without updating access data | Walk `trie.root.children`. Each node's `pure` holds `value`, `created_at`, `last_accessed` and `access_count`. |

When the changes are merged, **the latest change wins**, whether a command or a hook made it:

- A value written by a hook replaces the current one only if the hook wrote it later.
- A delete, on either side, removes only values written before it. Newer keys under a deleted branch survive.
- This uses the time of each change, not of the snapshot. A hook that writes something based on old data still wins if it writes later.
- Reads made with `get` add to `access_count` and may advance `last_accessed`.

Change the trie only through `set` and `delete`. Direct edits to nodes are not reliably merged. Do not change a node's children while iterating over them, call `trie.deinit`, or keep any pointer after the hook returns.

> **Cost:** every event copies the whole trie, for each plugin on that hook, on the thread running commands. This includes `Before*` hooks and hooks that never use the trie. In one release-build measurement with 100,000 keys, a copy took about 13 ms for nested keys (about 50 children per node) and 61 ms with all keys at one level.

### Writing a plugin

Each library provides one plugin and exports it with `exportPlugin`. This one upper-cases every stored value:

```zig
const std = @import("std");
const plumplugin = @import("plumplugin");

fn run(_: *plumplugin.PlumTrie, _: []u8, value: []u8) void {
    for (value) |*c| c.* = std.ascii.toUpper(c.*);
}

const instance = plumplugin.plugin.Plugin{ .name = "upper", .hook = .BeforeSave, .run = run };

comptime {
    plumplugin.exportPlugin(&instance);
}
```

Build it as a shared library, pointing at the same copy of the `plumplugin` source that the server uses:

```bash
zig build-lib -dynamic --dep plumplugin -Mroot=upper.zig \
    -Mplumplugin=/path/to/plumplugin/src/root.zig --name upper
```

> **Build plugins with the same Zig version, `plumplugin` source and build mode as the server.** A plugin runs its own compiled copy of the trie code on the server's memory. `zig build` and the command above both default to Debug. At startup the server rejects a library whose fingerprint differs, which covers the interface version, Zig version, build mode and type sizes. It cannot detect every difference. For example, a change to the trie code that keeps the sizes the same goes unnoticed unless `abi_version` is increased. Plugins run inside the server process with full access to it, so only load libraries you trust.

### Loading plugins

Add the library name, without `lib` or the extension, to either list in the config:

```toml
[plugins.eviction]
srcSet = ["upper"]
```

PlumCache opens `libupper.dylib` (macOS) or `libupper.so` (Linux) using the system's library search. If it is not in a standard location, set `DYLD_LIBRARY_PATH` (macOS) or `LD_LIBRARY_PATH` (Linux) to its folder. If any listed plugin cannot be loaded, the server does not start.

The `eviction` and `queue` lists only affect load order. Plugins in either list have the same access to the trie.

## Project layout

| Path | Contents |
| --- | --- |
| `src/main.zig` | Startup and the accept loop. |
| `src/server.zig` | Reading a request and writing the reply. |
| `src/utils/commands.zig` | Command parsing and dispatch. |
| `src/handlers/` | One handler per command. |
| `src/core/store.zig` | The store. The trie, atoms and intern pool are in the `plumplugin` package. |
| `src/orchestrator.zig` | Plugin loading. |
| `src/core/hooks.zig` | Running plugin hooks. |
| `src/utils/config/extractor.zig` | Config file reading. |
| `src/root.zig` | Root of the `plum_lib` module. |

How a request flows through them:

```mermaid
flowchart LR
    C["Client"] --> S["server.zig"]
    S --> P["commands.zig"]
    P --> H["handlers"]
    H --> PS["PlumStore"]
    PS --> T["PlumTrie"]
    S -- reply --> C
```

## Testing

```bash
zig build test
```

## API documentation

```bash
zig build docs
```

This generates Zig's API reference from the source comments into `zig-out/docs`, then runs `scripts/copy_docs.sh` with `sudo` to apply the PlumCache page template, so it may ask for your password. The script always writes to `zig-out/docs`, even if you choose a different install prefix.

The `Dockerfile` packages the generated `zig-out/docs` folder with the `zserve` web server on port 8080. It serves the documentation only, not the cache. Generate the docs before building the image.

## Current limitations

- One connection is handled at a time.
- No persistence, authentication or TLS. The server only listens locally.
- No built-in eviction or expiry, although nodes record access metadata that plugins can use.
- No prefix listing or search command.
- Plugin hooks cannot reject commands or change the length of `key` or `value`. They run only during commands, so there is no background expiry.
- Deleting a key can leave empty parent nodes in the tree.
