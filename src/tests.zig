//! Every test, from one root.

test {
    _ = @import("blackbox.zig");
    _ = @import("testing/logger_test.zig");
    _ = @import("testing/levels_test.zig");
    _ = @import("testing/encode_test.zig");
    _ = @import("testing/lines_test.zig");
    _ = @import("testing/rotation_test.zig");
    _ = @import("testing/limit_test.zig");
    _ = @import("testing/tail_test.zig");
    _ = @import("testing/system_test.zig");
}
