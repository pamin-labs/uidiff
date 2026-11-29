//! Fails a filtered gate runner in which a filter selected none of the tests it names.
const std = @import("std");
const builtin = @import("builtin");
const filters = @import("required_test_options").filters;

fn selects(filter: []const u8) bool {
    for (builtin.test_functions) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".test.required test selection")) continue;
        if (std.mem.indexOf(u8, entry.name, filter) != null) return true;
    }
    return false;
}

test "required test selection" {
    for (filters) |filter| {
        if (!selects(filter)) return error.NoSelectedTests;
    }
}
