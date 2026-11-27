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

Plugin support is **partial**: libraries are loaded at startup, but their hooks are never called, so a plugin cannot change how the server behaves yet.

For each name in a `srcSet`, PlumCache opens `lib<name>.dylib` (macOS) or `lib<name>.so` (Linux) using the system's library search, then calls its exported `load` function. That function returns a pointer to a `Plugin`, defined by the [plumplugin](https://github.com/krishnadubagunta/plumplugin) package:

| Field | Meaning |
| --- | --- |
| `name` | Plugin name. |
| `hook` | One of `BeforeGet`, `BeforeSave`, `BeforeDelete`, `AfterGet`, `AfterSave` or `AfterDelete`. |
| `run` | Function that receives a key and a value. |

If any listed plugin cannot be loaded, the server does not start.

## Project layout

| Path | Contents |
| --- | --- |
| `src/main.zig` | Startup and the accept loop. |
| `src/server.zig` | Reading a request and writing the reply. |
| `src/utils/commands.zig` | Command parsing and dispatch. |
| `src/handlers/` | One handler per command. |
| `src/core/` | The Plum data structure: store, trie, atoms and intern pool. |
| `src/orchestrator.zig` | Plugin loading. |
| `src/utils/config/extractor.zig` | Config file reading. |
| `src/utils/tokenize.zig` | String splitting. |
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
- No eviction or expiry, although nodes record access metadata.
- No prefix listing or search command.
- Plugin hooks are not called.
- Deleting a key can leave empty parent nodes in the tree.
