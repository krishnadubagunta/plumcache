//! The PlumCache server.
//!
//! At startup it reads the config, loads plugins and creates the store. It then
//! accepts connections on `127.0.0.1` and handles them one at a time.

const std = @import("std");
const lib = @import("plum_lib");
const server = @import("server.zig");

/// Creates the plugin orchestrator.
pub fn createOrchestrator(mainInit: std.process.Init) !lib.orchestration.Orchestrator {
    return lib.orchestration.Orchestrator.init(mainInit);
}

/// Builds the address the server listens on, using the port from the config file.
fn listenAddress(mainInit: std.process.Init) !std.Io.net.IpAddress {
    const parsed = try lib.config.Configurator.init(mainInit).readFromFile();
    defer parsed.deinit();
    return std.Io.net.IpAddress.parse("127.0.0.1", parsed.value.port);
}

pub fn main(init: std.process.Init) !void {
    const address = try listenAddress(init);
    var orchestrator = try createOrchestrator(init);
    try orchestrator.loadPlugins();
    const parsed = try lib.config.Configurator.init(init).readFromFile();
    defer parsed.deinit();
    try lib.store.InitPlumStore(init, parsed.value.delimiter);

    var listener = try address.listen(init.io, .{ .reuse_address = true });

    std.debug.print("Listening on 127.0.0.1:{d}\n", .{address.getPort()});

    while (true) {
        const conn = listener.accept(init.io) catch |err| {
            std.debug.print("Error accepting connection: {}\n", .{err});
            continue;
        };
        // A failure on one connection must not stop the server.
        server.handleConnection(init, conn) catch |err| {
            std.debug.print("Error handling connection: {}\n", .{err});
        };
    }
}

test "listen address uses the port from the config file" {
    const testing = std.testing;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "config.toml",
        .data =
        \\port = 18081
        \\delimiter = ":"
        \\[plugins.eviction]
        \\srcSet = []
        \\[plugins.queue]
        \\srcSet = []
        ,
    });
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/config.toml", .{tmp.sub_path});

    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("CONFIG_FILE_PATH", path);

    const address = try listenAddress(.{
        .minimal = undefined,
        .arena = undefined,
        .gpa = testing.allocator,
        .io = testing.io,
        .environ_map = &env,
        .preopens = undefined,
    });
    try testing.expectEqual(@as(u16, 18081), address.getPort());
}

test "delimiter defaults to ':' when the config omits it" {
    const testing = std.testing;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "config.toml",
        .data =
        \\port = 18081
        \\[plugins.eviction]
        \\srcSet = []
        \\[plugins.queue]
        \\srcSet = []
        ,
    });
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/config.toml", .{tmp.sub_path});

    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("CONFIG_FILE_PATH", path);

    const parsed = try lib.config.Configurator.init(.{
        .minimal = undefined,
        .arena = undefined,
        .gpa = testing.allocator,
        .io = testing.io,
        .environ_map = &env,
        .preopens = undefined,
    }).readFromFile();
    defer parsed.deinit();
    try testing.expectEqualStrings(":", parsed.value.delimiter);
}
