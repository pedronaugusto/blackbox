//! A Unix datagram socket that only sends: `std.Io`'s datagrams have an IP address at each end. A send is made now
//! and never waited for. POSIX; elsewhere `open` says there are none.
const builtin = @import("builtin");
const std = @import("std");
const aegis = @import("aegis");
const posix = std.posix;
const linux = std.os.linux;

const os = builtin.target.os.tag;

/// Whether this system has them.
pub const available = switch (os) {
    .linux, .freebsd, .netbsd, .openbsd, .dragonfly => true,
    else => os.isDarwin(),
};

const Handle = if (available) posix.socket_t else void;
const Address = if (available) posix.sockaddr.un else void;
/// A path's room in the system's address, with the zero that ends it.
const room = if (available) @typeInfo(@FieldType(posix.sockaddr.un, "path")).array.len else 0;
/// Darwin takes no flags with a socket's type.
const flags_with_type = !os.isDarwin();

pub const OpenError = error{ Unsupported, NameTooLong, SystemResources, Unexpected };

/// Why a datagram did not go.
pub const SendError = error{
    /// The other end's queue is full.
    WouldBlock,
    /// Nobody is bound at the path, now or any more.
    NoReceiver,
    AccessDenied,
    /// More than one datagram takes here.
    MessageOversize,
    SystemResources,
    Unexpected,
};

/// The socket, and the path each of its datagrams goes to: looked up at every send, so a receiver that was started
/// again at the same path is found.
pub const Sender = struct {
    handle: Handle,
    to: Address,

    pub fn open(path: []const u8) OpenError!Sender {
        if (!available) return error.Unsupported;
        if (path.len >= room) return error.NameTooLong;
        var to: posix.sockaddr.un = .{ .path = @splat(0) };
        @memcpy(to.path[0..path.len], path);
        const flags: u32 = if (flags_with_type) posix.SOCK.CLOEXEC else 0;
        while (true) {
            const rc = posix.system.socket(posix.AF.UNIX, posix.SOCK.DGRAM | flags, 0);
            switch (posix.errno(rc)) {
                .SUCCESS => {
                    const handle: posix.socket_t = @intCast(rc);
                    if (!flags_with_type) {
                        _ = posix.system.fcntl(handle, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC));
                        const on: c_int = 1;
                        _ = posix.system.setsockopt(handle, posix.SOL.SOCKET, posix.SO.NOSIGPIPE, std.mem.asBytes(&on), @sizeOf(c_int));
                    }
                    return .{ .handle = handle, .to = to };
                },
                .INTR => {},
                .MFILE, .NFILE, .NOBUFS, .NOMEM => return error.SystemResources,
                else => |e| return posix.unexpectedErrno(e),
            }
        }
    }

    pub fn close(s: *Sender) void {
        if (available) _ = posix.system.close(s.handle);
        s.* = undefined;
    }

    /// One datagram, whole or not at all.
    pub fn send(s: *const Sender, bytes: []const u8) SendError!void {
        return s.sendWith(bytes, &.{});
    }

    /// One datagram that holds nothing but a file of `bytes`, which its receiver reads: for more than a datagram
    /// takes. The file is in memory and can be changed by nobody once it is sent, as journald asks of one. Linux.
    pub fn sendAsFile(s: *const Sender, bytes: []const u8) SendError!void {
        if (os != .linux) return error.MessageOversize;
        const made = linux.memfd_create("blackbox", linux.MFD.CLOEXEC | linux.MFD.ALLOW_SEALING);
        const file: i32 = switch (posix.errno(made)) {
            .SUCCESS => @intCast(made),
            .MFILE, .NFILE, .NOMEM => return error.SystemResources,
            // Before Linux 3.17.
            .NOSYS => return error.MessageOversize,
            else => |e| return posix.unexpectedErrno(e),
        };
        defer _ = linux.close(file);
        var rest = bytes;
        while (rest.len > 0) {
            const wrote = linux.write(file, rest.ptr, rest.len);
            switch (posix.errno(wrote)) {
                .SUCCESS => rest = rest[wrote..],
                .INTR => {},
                .NOMEM, .NOSPC => return error.SystemResources,
                else => |e| return posix.unexpectedErrno(e),
            }
        }
        const seals = linux.F.SEAL_SEAL | linux.F.SEAL_SHRINK | linux.F.SEAL_GROW | linux.F.SEAL_WRITE;
        switch (posix.errno(linux.fcntl(file, linux.F.ADD_SEALS, seals))) {
            .SUCCESS => {},
            else => |e| return posix.unexpectedErrno(e),
        }
        const control: FileMessage = .{ .file = file };
        return s.sendWith("", std.mem.asBytes(&control));
    }

    /// The control message that hands a file on: `cmsghdr` and one descriptor.
    const FileMessage = extern struct {
        len: usize = @offsetOf(FileMessage, "file") + @sizeOf(i32),
        level: i32 = linux.SOL.SOCKET,
        kind: i32 = 1, // SCM_RIGHTS
        file: i32,
    };

    fn sendWith(s: *const Sender, bytes: []const u8, control: []const u8) SendError!void {
        if (!available) aegis.assert.never("no such socket was opened here");
        const parts: [1]posix.iovec_const = .{.{ .base = bytes.ptr, .len = bytes.len }};
        const message: posix.msghdr_const = .{
            .name = @ptrCast(&s.to), // safe: a Unix address is a socket address, its length given
            .namelen = @sizeOf(posix.sockaddr.un),
            .iov = &parts,
            .iovlen = 1,
            .control = if (control.len == 0) null else control.ptr,
            .controllen = @intCast(control.len),
            .flags = 0,
        };
        const flags: u32 = posix.MSG.DONTWAIT | if (@hasDecl(posix.MSG, "NOSIGNAL")) posix.MSG.NOSIGNAL else 0;
        while (true) switch (posix.errno(posix.system.sendmsg(s.handle, &message, flags))) {
            .SUCCESS => return,
            .INTR => {},
            .AGAIN => return error.WouldBlock,
            // Linux's own memory; on Darwin and the BSDs the other end's full queue, which they have no other word for.
            .NOBUFS => return if (os == .linux) error.SystemResources else error.WouldBlock,
            .NOMEM => return error.SystemResources,
            .NOENT, .NOTDIR, .CONNREFUSED, .CONNRESET, .PIPE => return error.NoReceiver,
            .ACCES, .PERM => return error.AccessDenied,
            .MSGSIZE => return error.MessageOversize,
            else => |e| return posix.unexpectedErrno(e),
        };
    }
};
