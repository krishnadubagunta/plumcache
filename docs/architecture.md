# The Plum data structure

Plum is the structure PlumCache keeps its data in: a **trie of key segments**. A key is split on a delimiter, `:` by default, and each segment is one step down the tree. Segment strings are stored once in a shared, reference-counted **intern pool**.

## Building blocks

```mermaid
classDiagram
    direction LR

    class PlumStore {
        primary_store : Store
        set(key, value)
        get(key)
        delete(key)
    }
    class Store {
        interner : *InternPool
        collection : PlumTrie
    }
    class PlumTrie {
        root : PlumAtom
        interner : *InternPool
        set(key, value)
        get(key)
        delete(key)
    }
    class PlumAtom {
        pure : PurePlumAtom
        children : StringHashMap of *PlumAtom
        addChild(segment)
        findChild(segment)
    }
    class PurePlumAtom {
        path : ?slice
        value : ?slice
        access_count : i16
        last_accessed : i96
        created_at : i96
    }
    class InternPool {
        pool : StringHashMap of u32
        intern(string)
        deintern(string)
    }

    PlumStore *-- Store
    Store *-- PlumTrie
    Store *-- InternPool : creates and frees
    PlumTrie *-- PlumAtom : root
    PlumAtom *-- PurePlumAtom : its own data
    PlumAtom *-- "0..*" PlumAtom : children
    PlumTrie ..> InternPool : uses
    PurePlumAtom ..> InternPool : path is interned
```

| Type | Role | Source |
| --- | --- | --- |
| `PlumStore` | Public interface. A single global instance serves the whole process. | [store.zig](../src/core/store.zig) |
| `Store` | One storage backend: a trie and its intern pool. | [store.zig](../src/core/store.zig) |
| `PlumTrie` | Splits keys into segments and walks the tree. | [trie.zig](../src/core/trie.zig) |
| `PlumAtom` | A tree node: its own data plus a map of children. | [atom.zig](../src/core/atom.zig) |
| `PurePlumAtom` | A node's data without the tree links: segment, value and access metadata. | [atom.zig](../src/core/atom.zig) |
| `InternPool` | Keeps one copy of each segment string and counts its users. | [intern.zig](../src/core/intern.zig) |

## Example

After these three commands:

```text
SET user:1001:name Alice
SET user:1001:email alice@example.com
SET user:1002:name Bob
```

the trie and the intern pool look like this. Solid arrows are parent-to-child links, labelled with the key in the parent's `children` map. Dotted arrows show which interned string a node's `path` refers to.

```mermaid
flowchart LR
    root(["root<br/>path: empty<br/>value: null"])
    user(["path: user<br/>value: null"])
    n1001(["path: 1001<br/>value: null"])
    n1002(["path: 1002<br/>value: null"])
    name1["path: name<br/>value: Alice"]
    email["path: email<br/>value: alice@example.com"]
    name2["path: name<br/>value: Bob"]

    root -- user --> user
    user -- 1001 --> n1001
    user -- 1002 --> n1002
    n1001 -- name --> name1
    n1001 -- email --> email
    n1002 -- name --> name2

    subgraph pool ["InternPool: string and reference count"]
        direction TB
        pempty["empty string : 1"]
        puser["user : 1"]
        p1001["1001 : 1"]
        p1002["1002 : 1"]
        pname["name : 2"]
        pemail["email : 1"]
    end

    root -.-> pempty
    user -.-> puser
    n1001 -.-> p1001
    n1002 -.-> p1002
    name1 -.-> pname
    name2 -.-> pname
    email -.-> pemail
```

The same tree as text:

```text
root ""
└── user
    ├── 1001
    │   ├── name   = "Alice"
    │   └── email  = "alice@example.com"
    └── 1002
        └── name   = "Bob"

InternPool: ""=1  user=1  1001=1  1002=1  name=2  email=1
```

Two things to notice:

- **Nodes and values are separate.** `user` and `1001` exist only as path steps. Their value is `null`, so `GET user` returns `NOT_FOUND`. Any node can hold a value and have children at the same time.
- **Interning shares strings, not nodes.** The two `name` nodes are separate and hold different values, but both refer to one copy of the string `name`, with a reference count of 2. A parent's `children` map uses that same copy as its key.

## Operations

With `k` segments in a key of `m` bytes, each operation splits the key and does one hash lookup per segment: O(m) on average, regardless of how many keys are stored. Deleting also costs time proportional to the size of the removed branch.

### Set

```mermaid
flowchart TD
    A["set(key, value)"] --> B["Start at root"]
    B --> C{"Another segment?"}
    C -- yes --> D{"Child exists?"}
    D -- yes --> E["Move to child"]
    D -- no --> F["Create child and intern its segment"]
    F --> E
    E --> C
    C -- no --> G["Copy value, then free any old value"]
```

If memory runs out partway through, the nodes already created stay in the tree without a value.

### Get

`get` follows one child per segment. A missing child means `KeyNotFound`. On reaching the final node it increments `access_count`, sets `last_accessed`, and returns the value. A node without a value is reported to the client as `NOT_FOUND`, although its access metadata is still updated.

The returned slice belongs to the trie. It stops being valid when that key is overwritten or deleted.

### Delete

`delete` removes a node **and everything below it**. It unlinks the node from its parent, then frees the branch, including values, and releases each segment from the intern pool.

Running `DELETE user:1001` on the example gives:

```text
root ""
└── user
    └── 1002
        └── name   = "Bob"

InternPool: ""=1  user=1  1002=1  name=1
```

`1001` and `email` drop to zero and are freed. `name` drops from 2 to 1 and is kept.

Parent nodes left with no value and no children are **not** removed. After `DELETE user:1002:name`, the node `user:1002` still exists.

## Keys

| Input | Meaning |
| --- | --- |
| `user:1001:name` | Three segments. |
| `user::1001:name`, `:user:1001:name:` | The same three segments: empty segments are ignored. |
| `user*1001*name` | One segment: only the delimiter splits keys. |
| `:` | No segments, so it refers to the root. `SET` and `GET` act on the root's value; `DELETE` returns `NOT_FOUND`. |

The table assumes the default delimiter, `:`. The `delimiter` setting in the config file can change it to any non-empty string, such as `/` or `->`. The default is defined in [tokenize.zig](../src/utils/tokenize.zig).

## Access metadata

Each node records data intended for eviction policies. **No eviction is implemented yet.**

| Field | Behaviour today |
| --- | --- |
| `created_at` | Wall-clock time in nanoseconds when the node was created. Overwriting a value does not change it. |
| `last_accessed` | `0` until the first `get` that reaches the node, then the time of the latest one. |
| `access_count` | Incremented by each such `get`. It is an `i16` and wraps from 32767 to -32768. |
