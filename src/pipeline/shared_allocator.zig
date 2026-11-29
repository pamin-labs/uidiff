//! An allocator the decode worker and its caller share, serialised by a mutex.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Decoder blocks retain their allocator until both images are released.
pub const SharedAllocator = struct {
    io: Io,
    backing: Allocator,
    mutex: Io.Mutex = .init,

    const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    /// The locked allocator. self must not move while it is in use.
    pub fn allocator(self: *SharedAllocator) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn lock(context: *anyopaque) *SharedAllocator {
        // allocator installs self as the vtable context.
        const self: *SharedAllocator = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(self.io);
        return self;
    }

    fn alloc(context: *anyopaque, len: usize, align_: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self = lock(context);
        defer self.mutex.unlock(self.io);
        return self.backing.rawAlloc(len, align_, ra);
    }

    fn resize(context: *anyopaque, block: []u8, align_: std.mem.Alignment, len: usize, ra: usize) bool {
        const self = lock(context);
        defer self.mutex.unlock(self.io);
        return self.backing.rawResize(block, align_, len, ra);
    }

    fn remap(context: *anyopaque, block: []u8, align_: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const self = lock(context);
        defer self.mutex.unlock(self.io);
        return self.backing.rawRemap(block, align_, len, ra);
    }

    fn free(context: *anyopaque, block: []u8, align_: std.mem.Alignment, ra: usize) void {
        const self = lock(context);
        defer self.mutex.unlock(self.io);
        self.backing.rawFree(block, align_, ra);
    }
};

test {
    std.testing.refAllDecls(@This());
}
