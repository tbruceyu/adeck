//! Capability: the terminal's "open capability" surface — the set of things AI
//! agents and local CLI callers (`adeck +ctl`) can query, invoke, and
//! control. See `capability/Registry.zig` for the capability table.
//!
//! Execution of capabilities lives in `App.dispatchCapability`, which runs on
//! the single app thread so all control is serialized through one dispatcher.

pub const Registry = @import("capability/Registry.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
