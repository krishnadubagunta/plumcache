//! Plugin loading.
//!
//! The `Orchestrator` loads the libraries listed in the config file and starts
//! a worker for each. See `core/hooks.zig` for when hooks run.

const std = @import("std");
const extractor = @import("utils/config/extractor.zig");
const hooks = @import("core/hooks.zig");
const plumplugin = @import("plumplugin");

/// Loads and keeps track of plugins.
pub const Orchestrator = struct {
    /// Process context used for allocation and for reading the config.
    __mainInit: std.process.Init,
    /// The loaded plugins.
    plugins: std.ArrayListUnmanaged(*const plumplugin.plugin.Plugin),

    /// Reads the config and reserves room for the listed plugins, without loading
    /// them.
    pub fn init(mainInit: std.process.Init) !Orchestrator {
        const configurator = extractor.Configurator.init(mainInit);
        const parsed = try configurator.readFromFile();
        defer parsed.deinit();
        const config = parsed.value;
        const pluginsLen = config.plugins.eviction.srcSet.len + config.plugins.queue.srcSet.len;
        const _orchestrator = Orchestrator{
            .__mainInit = mainInit,
            .plugins = std.ArrayListUnmanaged(*const plumplugin.plugin.Plugin).initCapacity(mainInit.gpa, pluginsLen) catch unreachable,
        };

        return _orchestrator;
    }

    /// Loads every eviction plugin, then every queue plugin, and starts their
    /// workers in that order. The orchestrator must then live as long as commands
    /// are being run.
    ///
    /// Stops at the first library that cannot be loaded and returns the error.
    pub fn loadPlugins(self: *Orchestrator) !void {
        if (@inComptime()) {
            @compileError("Error: Running in comptime");
        }
        const configurator = extractor.Configurator.init(self.__mainInit);
        const parsed = try configurator.readFromFile();
        defer parsed.deinit();
        const config = parsed.value;
        if (config.plugins.eviction.srcSet.len > 0) {
            for (config.plugins.eviction.srcSet) |src| {
                std.debug.print("Plugin Eviction: {s}\n", .{src});
                const plugin = plumplugin.loadPlugin(src) catch |err| {
                    std.debug.print("Error loading plugin: {}\n", .{err});
                    return err;
                };
                try self.plugins.append(self.__mainInit.gpa, plugin);
            }
        }

        if (config.plugins.queue.srcSet.len > 0) {
            for (config.plugins.queue.srcSet) |src| {
                std.debug.print("Plugin Queue: {s}\n", .{src});
                const plugin = plumplugin.loadPlugin(src) catch |err| {
                    std.debug.print("Error loading plugin: {}\n", .{err});
                    return err;
                };
                try self.plugins.append(self.__mainInit.gpa, plugin);
            }
        }

        try hooks.start(self.__mainInit.io, self.__mainInit.gpa, self.plugins.items);
    }
};
