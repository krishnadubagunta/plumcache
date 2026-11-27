//! Handler for `PING`.

const std = @import("std");

/// Returns `PONG`.
pub fn Ping() []const u8 {
    return "PONG";
}
