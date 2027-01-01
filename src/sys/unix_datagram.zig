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

/// What one datagram holds.
pub const Content = union(enum) {
    bytes: []const u8,
    /// Nothing but the file, which the receiver reads.
    file: *const File,
};

/// Bytes as a file in memory that nobody can change, as journald asks of one it is sent: for more than a datagram
/// takes. Linux; on any other system there is none, and the bytes stay too long.
pub const File = struct {
    handle: if (os == .linux) posix.fd_t else void,

    pub const OfError = error{ MessageOversize, SystemResources, Unexpected };

    pub fn of(bytes: []const u8) OfError!File {
        if (os != .linux) return error.MessageOversize;
        const made = linux.memfd_create("blackbox", linux.MFD.CLOEXEC | linux.MFD.ALLOW_SEALING);
        var file: File = .{
            .handle = switch (posix.errno(made)) {
                .SUCCESS => @intCast(made), // safe: a descriptor, the call having succeeded
                .MFILE, .NFILE, .NOMEM => return error.SystemResources,
                // Before Linux 3.17.
                .NOSYS => return error.MessageOversize,
                else => |e| return posix.unexpectedErrno(e),
            },
        };
        errdefer file.close();
        var rest = bytes;
        while (rest.len > 0) {
            const wrote = linux.write(file.handle, rest.ptr, rest.len);
            switch (posix.errno(wrote)) {
                .SUCCESS => rest = rest[wrote..],
                .INTR => {},
                .NOMEM, .NOSPC => return error.SystemResources,
                else => |e| return posix.unexpectedErrno(e),
            }
        }
        const seals = linux.F.SEAL_SEAL | linux.F.SEAL_SHRINK | linux.F.SEAL_GROW | linux.F.SEAL_WRITE;
        return switch (posix.errno(linux.fcntl(file.handle, linux.F.ADD_SEALS, seals))) {
            .SUCCESS => file,
            else => |e| posix.unexpectedErrno(e),
        };
    }

    pub fn close(file: *File) void {
        if (os == .linux) _ = linux.close(file.handle);
        file.* = undefined;
    }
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
    pub fn send(s: *const Sender, content: Content) SendError!void {
        switch (content) {
            .bytes => |bytes| return s.sendWith(bytes, &.{}),
            .file => |file| {
                if (os != .linux) aegis.assert.never("no such file was made here");
                const control: FileMessage = .{ .file = file.handle };
                return s.sendWith("", std.mem.asBytes(&control));
            },
        }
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
