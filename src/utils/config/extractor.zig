//! Reads PlumCache's TOML config file.
//!
//! The path is taken from the `CONFIG_FILE_PATH` environment variable, or is
//! `./default_config.toml` by default.

const std = @import("std");
const toml = @import("toml");
const tokenize = @import("plumplugin").tokenize;
const Allocator = std.mem.Allocator;

/// Default path to the configuration file if not specified by environment variable
const CONFIG_FILE_PATH: []const u8 = "./default_config.toml";
/// Environment variable name that can be used to override the default config file path
const ENV_VAR_FOR_CONFIG: []const u8 = "CONFIG_FILE_PATH";

/// Settings for one plugin category.
const PluginType = struct {
    /// Library names to load, without the `lib` prefix or file extension.
    srcSet: []const []const u8,
};
/// Plugin settings by category.
const PluginConf = struct {
    /// Configuration for eviction policy plugins
    eviction: PluginType,
    /// Configuration for queue management plugins
    queue: PluginType,
};

/// The contents of the config file. All fields except `delimiter` are required.
const Config = struct {
    /// The port number the server will listen on
    port: u16,
    /// The string that splits keys into segments. Defaults to `:`.
    delimiter: []const u8 = tokenize.default_delimiter,
    /// Configuration for various plugins grouped by category
    plugins: PluginConf,
};

/// Locates and reads the config file.
pub const Configurator = struct {
    allocator: Allocator,
    io: std.Io,
    env: *std.process.Environ.Map,
    /// Creates a `Configurator` using the process allocator, I/O and environment.
    pub fn init(mainInit: std.process.Init) Configurator {
        const configurator = Configurator{
            .allocator = mainInit.gpa,
            .io = mainInit.io,
            .env = mainInit.environ_map,
        };

        return configurator;
    }

    /// Determines the path to the configuration file to use.
    ///
    /// It first checks if an environment variable (specified by `ENV_VAR_FOR_CONFIG`)
    /// is set. If it is, it uses that path. Otherwise, it falls back to the default
    /// configuration path (`CONFIG_FILE_PATH`).
    ///
    /// Returns:
    ///   - A slice of `u8` representing the path to the configuration file.
    ///     It is borrowed (a constant or owned by the environment map), so the
    ///     caller must not free it.
    fn filepathForConfig(self: *const Configurator) []const u8 {
        const config_exists = self.env.contains(ENV_VAR_FOR_CONFIG);
        if (config_exists) {
            if (self.env.get(ENV_VAR_FOR_CONFIG)) |config| {
                return config;
            }
        }
        return CONFIG_FILE_PATH;
    }

    /// Reads and parses the config file.
    ///
    /// The strings and arrays in the result live in the result's arena. The caller
    /// must call `deinit` on the result, and must not use its `value` after that.
    pub fn readFromFile(self: *const Configurator) !toml.Parsed(Config) {
        var parser = toml.Parser(Config).init(self.allocator);
        defer parser.deinit();

        return parser.parseFile(self.io, self.filepathForConfig());
    }
};
