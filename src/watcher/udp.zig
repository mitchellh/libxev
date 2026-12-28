const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const posix = std.posix;
const stream = @import("stream.zig");
const common = @import("common.zig");
const ThreadPool = @import("../ThreadPool.zig");
const net = @import("../posix.zig").net;
const xev_posix = @import("../posix.zig");

/// UDP client and server.
///
/// This is a "higher-level abstraction" in libxev. The goal of higher-level
/// abstractions in libxev are to make it easier to use specific functionality
/// with the event loop, but does not promise perfect flexibility or optimal
/// performance. In almost all cases, the abstraction is good enough. But,
/// if you have specific needs or want to push for the most optimal performance,
/// use the platform-specific Loop directly.
pub fn UDP(comptime xev: type) type {
    if (xev.dynamic) return UDPDynamic(xev);

    return switch (xev.backend) {
        // Supported, uses sendmsg/recvmsg exclusively
        .io_uring,
        .epoll,
        => UDPSendMsg(xev),

        // Supported, uses sendto/recvfrom
        .kqueue => UDPSendto(xev),

        // Supported with tweaks
        .iocp => UDPSendtoIOCP(xev),

        // Noop
        .wasi_poll => struct {},
    };
}

/// The sender of the datagram a read took, or 0.0.0.0:0 when it took none: a
/// read that fails leaves `addr` as it was before.
fn takeSender(addr: *posix.sockaddr) std.Io.net.IpAddress {
    if (addr.family == posix.AF.UNSPEC) return .{ .ip4 = .unspecified(0) };
    defer addr.family = posix.AF.UNSPEC; // for when the read is rearmed
    return net.Address.initPosix(@alignCast(addr)).toIpAddress();
}

/// UDP implementation that uses sendto/recvfrom.
fn UDPSendto(comptime xev: type) type {
    return struct {
        const Self = @This();

        fd: posix.socket_t,

        /// See UDPSendMsg.State
        pub const State = struct {
            userdata: ?*anyopaque,
        };

        const S = stream.Stream(xev, Self, .{
            .close = true,
            .poll = true,
        });
        pub const close = S.close;
        pub const poll = S.poll;

        /// Initialize a new UDP with the family from the given address. Only
        /// the family is used, the actual address has no impact on the created
        /// resource.
        pub fn init(addr: std.Io.net.IpAddress) !Self {
            const posix_addr = net.Address.fromIpAddress(addr);
            return .{
                .fd = try xev_posix.socket(
                    posix_addr.any.family,
                    posix.SOCK.NONBLOCK | posix.SOCK.DGRAM | posix.SOCK.CLOEXEC,
                    0,
                ),
            };
        }

        /// Initialize a UDP socket from a file descriptor.
        pub fn initFd(fd: posix.socket_t) Self {
            return .{
                .fd = fd,
            };
        }

        /// Bind the address to the socket.
        pub fn bind(self: Self, addr: std.Io.net.IpAddress) !void {
            const posix_addr = net.Address.fromIpAddress(addr);
            try posix.setsockopt(self.fd, posix.SOL.SOCKET, posix.SO.REUSEPORT, &std.mem.toBytes(@as(c_int, 1)));
            try posix.setsockopt(self.fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, &std.mem.toBytes(@as(c_int, 1)));
            try xev_posix.bind(self.fd, &posix_addr.any, posix_addr.getOsSockLen());
        }

        /// Read from the socket. This performs a single read. The callback must
        /// requeue the read if additional reads want to be performed. Additional
        /// reads simultaneously can be queued by calling this multiple times. Note
        /// that depending on the backend, the reads can happen out of order.
        ///
        /// The callback's `addr` is the sender, or 0.0.0.0:0 when the read failed.
        pub fn read(
            self: Self,
            loop: *xev.Loop,
            c: *xev.Completion,
            s: *State,
            buf: xev.ReadBuffer,
            comptime Userdata: type,
            userdata: ?*Userdata,
            comptime cb: *const fn (
                ud: ?*Userdata,
                l: *xev.Loop,
                c: *xev.Completion,
                s: *State,
                addr: std.Io.net.IpAddress,
                s: Self,
                b: xev.ReadBuffer,
                r: xev.ReadError!usize,
            ) xev.CallbackAction,
        ) void {
            s.* = .{
                .userdata = userdata,
            };

            switch (buf) {
                inline .slice, .array => {
                    c.* = .{
                        .op = .{
                            .recvfrom = .{
                                .fd = self.fd,
                                .buffer = buf,
                            },
                        },
                        .userdata = s,
                        .callback = (struct {
                            fn callback(
                                ud: ?*anyopaque,
                                l_inner: *xev.Loop,
                                c_inner: *xev.Completion,
                                r: xev.Result,
                            ) xev.CallbackAction {
                                const s_inner = @as(?*State, @ptrCast(@alignCast(ud))).?;
                                return @call(.always_inline, cb, .{
                                    common.userdataValue(Userdata, s_inner.userdata),
                                    l_inner,
                                    c_inner,
                                    s_inner,
                                    takeSender(@alignCast(&c_inner.op.recvfrom.addr)),
                                    initFd(c_inner.op.recvfrom.fd),
                                    c_inner.op.recvfrom.buffer,
                                    r.recvfrom,
                                });
                            }
                        }).callback,
                    };
                    c.op.recvfrom.addr.family = posix.AF.UNSPEC;

                    loop.add(c);
                },
            }
        }

        /// Write to the socket. This performs a single write. Additional writes
        /// can be queued by calling this multiple times. Note that depending on the
        /// backend, writes can happen out of order.
        pub fn write(
            self: Self,
            loop: *xev.Loop,
            c: *xev.Completion,
            s: *State,
            addr: std.Io.net.IpAddress,
            buf: xev.WriteBuffer,
            comptime Userdata: type,
            userdata: ?*Userdata,
            comptime cb: *const fn (
                ud: ?*Userdata,
                l: *xev.Loop,
                c: *xev.Completion,
                s: *State,
                s: Self,
                b: xev.WriteBuffer,
                r: xev.WriteError!usize,
            ) xev.CallbackAction,
        ) void {
            const posix_addr = net.Address.fromIpAddress(addr);
            s.* = .{
                .userdata = userdata,
            };

            switch (buf) {
                inline .slice, .array => {
                    c.* = .{
                        .op = .{
                            .sendto = .{
                                .fd = self.fd,
                                .buffer = buf,
                                .addr = posix_addr,
                            },
                        },
                        .userdata = s,
                        .callback = (struct {
                            fn callback(
                                ud: ?*anyopaque,
                                l_inner: *xev.Loop,
                                c_inner: *xev.Completion,
                                r: xev.Result,
                            ) xev.CallbackAction {
                                const s_inner = @as(?*State, @ptrCast(@alignCast(ud))).?;
                                return @call(.always_inline, cb, .{
                                    common.userdataValue(Userdata, s_inner.userdata),
                                    l_inner,
                                    c_inner,
                                    s_inner,
                                    initFd(c_inner.op.sendto.fd),
                                    c_inner.op.sendto.buffer,
                                    r.sendto,
                                });
                            }
                        }).callback,
                    };

                    loop.add(c);
                },
            }
        }

        test {
            _ = UDPTests(xev, Self);
        }
    };
}

/// UDP implementation that uses sendto/recvfrom.
fn UDPSendtoIOCP(comptime xev: type) type {
    return struct {
        const Self = @This();
        const windows = @import("../windows.zig");

        fd: windows.HANDLE,

        /// See UDPSendMsg.State
        pub const State = struct {
            userdata: ?*anyopaque,
        };

        const S = stream.Stream(xev, Self, .{
            .close = true,
        });
        pub const close = S.close;

        /// Initialize a new UDP with the family from the given address. Only
        /// the family is used, the actual address has no impact on the created
        /// resource.
        pub fn init(addr: std.Io.net.IpAddress) !Self {
            const posix_addr = net.Address.fromIpAddress(addr);
            const socket = try windows.WSASocketW(posix_addr.any.family, windows.ws2_32.SOCK.DGRAM, 0, null, 0, windows.ws2_32.WSA_FLAG_OVERLAPPED);

            return .{
                .fd = socket,
            };
        }

        /// Initialize a UDP socket from a file descriptor.
        pub fn initFd(fd: windows.HANDLE) Self {
            return .{
                .fd = fd,
            };
        }

        /// Bind the address to the socket.
        pub fn bind(self: Self, addr: std.Io.net.IpAddress) !void {
            const posix_addr = net.Address.fromIpAddress(addr);
            const socket = @as(windows.ws2_32.SOCKET, @ptrCast(self.fd));
            if (windows.ws2_32.setsockopt(socket, windows.ws2_32.SOL.SOCKET, windows.ws2_32.SO.REUSEADDR, &std.mem.toBytes(@as(c_int, 1)), @sizeOf(c_int)) != 0) return error.Unexpected;
            if (windows.ws2_32.bind(socket, &posix_addr.any, @as(i32, @intCast(posix_addr.getOsSockLen()))) != 0) return error.Unexpected;
        }

        /// Read from the socket. This performs a single read. The callback must
        /// requeue the read if additional reads want to be performed. Additional
        /// reads simultaneously can be queued by calling this multiple times. Note
        /// that depending on the backend, the reads can happen out of order.
        ///
        /// TODO(mitchellh): a way to receive the remote addr
        pub fn read(
            self: Self,
            loop: *xev.Loop,
            c: *xev.Completion,
            s: *State,
            buf: xev.ReadBuffer,
            comptime Userdata: type,
            userdata: ?*Userdata,
            comptime cb: *const fn (
                ud: ?*Userdata,
                l: *xev.Loop,
                c: *xev.Completion,
                s: *State,
                addr: std.Io.net.IpAddress,
                s: Self,
                b: xev.ReadBuffer,
                r: xev.ReadError!usize,
            ) xev.CallbackAction,
        ) void {
            s.* = .{
                .userdata = userdata,
            };

            switch (buf) {
                inline .slice, .array => {
                    c.* = .{
                        .op = .{
                            .recvfrom = .{
                                .fd = self.fd,
                                .buffer = buf,
                            },
                        },
                        .userdata = s,
                        .callback = (struct {
                            fn callback(
                                ud: ?*anyopaque,
                                l_inner: *xev.Loop,
                                c_inner: *xev.Completion,
                                r: xev.Result,
                            ) xev.CallbackAction {
                                const s_inner: *State = @ptrCast(@alignCast(ud.?));
                                return @call(.always_inline, cb, .{
                                    common.userdataValue(Userdata, s_inner.userdata),
                                    l_inner,
                                    c_inner,
                                    s_inner,
                                    takeSender(@alignCast(&c_inner.op.recvfrom.addr)),
                                    initFd(c_inner.op.recvfrom.fd),
                                    c_inner.op.recvfrom.buffer,
                                    r.recvfrom,
                                });
                            }
                        }).callback,
                    };
                    c.op.recvfrom.addr.family = posix.AF.UNSPEC;

                    loop.add(c);
                },
            }
        }

        /// Write to the socket. This performs a single write. Additional writes
        /// can be queued by calling this multiple times. Note that depending on the
        /// backend, writes can happen out of order.
        pub fn write(
            self: Self,
            loop: *xev.Loop,
            c: *xev.Completion,
            s: *State,
            addr: std.Io.net.IpAddress,
            buf: xev.WriteBuffer,
            comptime Userdata: type,
            userdata: ?*Userdata,
            comptime cb: *const fn (
                ud: ?*Userdata,
                l: *xev.Loop,
                c: *xev.Completion,
                s: *State,
                s: Self,
                b: xev.WriteBuffer,
                r: xev.WriteError!usize,
            ) xev.CallbackAction,
        ) void {
            const posix_addr = net.Address.fromIpAddress(addr);
            s.* = .{
                .userdata = userdata,
            };

            switch (buf) {
                inline .slice, .array => {
                    c.* = .{
                        .op = .{
                            .sendto = .{
                                .fd = self.fd,
                                .buffer = buf,
                                .addr = posix_addr,
                            },
                        },
                        .userdata = s,
                        .callback = (struct {
                            fn callback(
                                ud: ?*anyopaque,
                                l_inner: *xev.Loop,
                                c_inner: *xev.Completion,
                                r: xev.Result,
                            ) xev.CallbackAction {
                                const s_inner: *State = @ptrCast(@alignCast(ud.?));
                                return @call(.always_inline, cb, .{
                                    common.userdataValue(Userdata, s_inner.userdata),
                                    l_inner,
                                    c_inner,
                                    s_inner,
                                    initFd(c_inner.op.sendto.fd),
                                    c_inner.op.sendto.buffer,
                                    r.sendto,
                                });
                            }
                        }).callback,
                    };

                    loop.add(c);
                },
            }
        }

        test {
            _ = UDPTests(xev, Self);
        }
    };
}

/// UDP implementation that uses sendmsg/recvmsg
fn UDPSendMsg(comptime xev: type) type {
    return struct {
        const Self = @This();

        const linux = std.os.linux;

        fd: posix.socket_t,

        /// UDP requires some extra state to perform operations. The state is
        /// opaque. This isn't part of xev.Completion because it is relatively
        /// large and would force ALL operations (not just UDP) to have a relatively
        /// large structure size and we didn't want to pay that cost.
        pub const State = struct {
            userdata: ?*anyopaque = null,
            op: union {
                recv: struct {
                    buf: xev.ReadBuffer,
                    addr_buffer: std.posix.sockaddr.storage = undefined,
                    msghdr: linux.msghdr,
                    iov: [1]posix.iovec,
                },

                send: struct {
                    buf: xev.WriteBuffer,
                    addr: net.Address,
                    msghdr: linux.msghdr_const,
                    iov: [1]posix.iovec_const,
                },
            },
        };

        const S = stream.Stream(xev, Self, .{
            .close = true,
            .poll = true,
        });
        pub const close = S.close;
        pub const poll = S.poll;

        /// Initialize a new UDP with the family from the given address. Only
        /// the family is used, the actual address has no impact on the created
        /// resource.
        pub fn init(addr: std.Io.net.IpAddress) !Self {
            const posix_addr = net.Address.fromIpAddress(addr);
            // On io_uring we don't use non-blocking sockets because we may
            // just get EAGAIN over and over from completions.
            const flags = flags: {
                var flags: u32 = posix.SOCK.DGRAM | posix.SOCK.CLOEXEC;
                if (xev.backend != .io_uring) flags |= posix.SOCK.NONBLOCK;
                break :flags flags;
            };

            return .{
                .fd = try xev_posix.socket(posix_addr.any.family, flags, 0),
            };
        }

        /// Initialize a UDP socket from a file descriptor.
        pub fn initFd(fd: posix.socket_t) Self {
            return .{
                .fd = fd,
            };
        }

        /// Bind the address to the socket.
        pub fn bind(self: Self, addr: std.Io.net.IpAddress) !void {
            const posix_addr = net.Address.fromIpAddress(addr);
            try posix.setsockopt(self.fd, posix.SOL.SOCKET, posix.SO.REUSEPORT, &std.mem.toBytes(@as(c_int, 1)));
            try posix.setsockopt(self.fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, &std.mem.toBytes(@as(c_int, 1)));
            try xev_posix.bind(self.fd, &posix_addr.any, posix_addr.getOsSockLen());
        }

        /// Read from the socket. This performs a single read. The callback must
        /// requeue the read if additional reads want to be performed. Additional
        /// reads simultaneously can be queued by calling this multiple times. Note
        /// that depending on the backend, the reads can happen out of order.
        ///
        /// The callback's `addr` is the sender, or 0.0.0.0:0 when the read failed.
        pub fn read(
            self: Self,
            loop: *xev.Loop,
            c: *xev.Completion,
            s: *State,
            buf: xev.ReadBuffer,
            comptime Userdata: type,
            userdata: ?*Userdata,
            comptime cb: *const fn (
                ud: ?*Userdata,
                l: *xev.Loop,
                c: *xev.Completion,
                s: *State,
                addr: std.Io.net.IpAddress,
                s: Self,
                b: xev.ReadBuffer,
                r: xev.ReadError!usize,
            ) xev.CallbackAction,
        ) void {
            s.op = .{ .recv = undefined };
            s.* = .{
                .userdata = userdata,
                .op = .{
                    .recv = .{
                        .buf = buf,
                        .msghdr = .{
                            .name = @ptrCast(&s.op.recv.addr_buffer),
                            .namelen = @sizeOf(@TypeOf(s.op.recv.addr_buffer)),
                            .iov = &s.op.recv.iov,
                            .iovlen = 1,
                            .control = null,
                            .controllen = 0,
                            .flags = 0,
                        },
                        .iov = undefined,
                    },
                },
            };
            s.op.recv.addr_buffer.family = posix.AF.UNSPEC;

            switch (s.op.recv.buf) {
                .slice => |v| {
                    s.op.recv.iov[0] = .{
                        .base = v.ptr,
                        .len = v.len,
                    };
                },

                .array => |*arr| {
                    s.op.recv.iov[0] = .{
                        .base = arr,
                        .len = arr.len,
                    };
                },
            }

            c.* = .{
                .op = .{
                    .recvmsg = .{
                        .fd = self.fd,
                        .msghdr = &s.op.recv.msghdr,
                    },
                },

                .userdata = s,
                .callback = (struct {
                    fn callback(
                        ud: ?*anyopaque,
                        l_inner: *xev.Loop,
                        c_inner: *xev.Completion,
                        r: xev.Result,
                    ) xev.CallbackAction {
                        const s_inner = @as(?*State, @ptrCast(@alignCast(ud))).?;
                        return @call(.always_inline, cb, .{
                            common.userdataValue(Userdata, s_inner.userdata),
                            l_inner,
                            c_inner,
                            s_inner,
                            takeSender(@ptrCast(&s_inner.op.recv.addr_buffer)),
                            initFd(c_inner.op.recvmsg.fd),
                            s_inner.op.recv.buf,
                            if (r.recvmsg) |v| v else |err| err,
                        });
                    }
                }).callback,
            };

            // If we're dup-ing, then we ask the backend to manage the fd.
            switch (xev.backend) {
                .io_uring,
                .kqueue,
                .wasi_poll,
                .iocp,
                => {},

                .epoll => c.flags.dup = true,
            }

            loop.add(c);
        }

        /// Write to the socket. This performs a single write. Additional writes
        /// can be queued by calling this multiple times. Note that depending on the
        /// backend, writes can happen out of order.
        pub fn write(
            self: Self,
            loop: *xev.Loop,
            c: *xev.Completion,
            s: *State,
            addr: std.Io.net.IpAddress,
            buf: xev.WriteBuffer,
            comptime Userdata: type,
            userdata: ?*Userdata,
            comptime cb: *const fn (
                ud: ?*Userdata,
                l: *xev.Loop,
                c: *xev.Completion,
                s: *State,
                s: Self,
                b: xev.WriteBuffer,
                r: xev.WriteError!usize,
            ) xev.CallbackAction,
        ) void {
            const posix_addr = net.Address.fromIpAddress(addr);
            // Set the active field for runtime safety
            s.op = .{ .send = undefined };
            s.* = .{
                .userdata = userdata,
                .op = .{
                    .send = .{
                        .addr = posix_addr,
                        .buf = buf,
                        .msghdr = .{
                            .name = &s.op.send.addr.any,
                            .namelen = posix_addr.getOsSockLen(),
                            .iov = &s.op.send.iov,
                            .iovlen = 1,
                            .control = null,
                            .controllen = 0,
                            .flags = 0,
                        },
                        .iov = undefined,
                    },
                },
            };

            switch (s.op.send.buf) {
                .slice => |v| {
                    s.op.send.iov[0] = .{
                        .base = v.ptr,
                        .len = v.len,
                    };
                },

                .array => |*arr| {
                    s.op.send.iov[0] = .{
                        .base = &arr.array,
                        .len = arr.len,
                    };
                },
            }

            // On backends like epoll, you watch file descriptors for
            // specific events. Our implementation doesn't merge multiple
            // completions for a single fd, so we have to dup the fd. This
            // means we use more fds than we could optimally. This isn't a
            // problem with io_uring.

            c.* = .{
                .op = .{
                    .sendmsg = .{
                        .fd = self.fd,
                        .msghdr = &s.op.send.msghdr,
                    },
                },

                .userdata = s,
                .callback = (struct {
                    fn callback(
                        ud: ?*anyopaque,
                        l_inner: *xev.Loop,
                        c_inner: *xev.Completion,
                        r: xev.Result,
                    ) xev.CallbackAction {
                        const s_inner = @as(?*State, @ptrCast(@alignCast(ud))).?;
                        return @call(.always_inline, cb, .{
                            common.userdataValue(Userdata, s_inner.userdata),
                            l_inner,
                            c_inner,
                            s_inner,
                            initFd(c_inner.op.sendmsg.fd),
                            s_inner.op.send.buf,
                            if (r.sendmsg) |v| v else |err| err,
                        });
                    }
                }).callback,
            };

            // If we're dup-ing, then we ask the backend to manage the fd.
            switch (xev.backend) {
                .io_uring,
                .kqueue,
                .wasi_poll,
                .iocp,
                => {},

                .epoll => c.flags.dup = true,
            }

            loop.add(c);
        }

        test {
            _ = UDPTests(xev, Self);
        }
    };
}

fn UDPDynamic(comptime xev: type) type {
    return struct {
        const Self = @This();
        const FdType = if (builtin.os.tag == .windows)
            std.os.windows.HANDLE
        else
            posix.socket_t;

        backend: Union,

        pub const Union = xev.Union(&.{"UDP"});
        pub const State = xev.Union(&.{ "UDP", "State" });

        const S = stream.Stream(xev, Self, .{
            .close = true,
            .poll = true,
            .type = "UDP",
        });
        pub const close = S.close;
        pub const poll = S.poll;

        pub fn init(addr: std.Io.net.IpAddress) !Self {
            return .{ .backend = switch (xev.backend) {
                inline else => |tag| backend: {
                    const api = (comptime xev.superset(tag)).Api();
                    break :backend @unionInit(
                        Union,
                        @tagName(tag),
                        try api.UDP.init(addr),
                    );
                },
            } };
        }

        pub fn initFd(fdvalue: std.posix.pid_t) Self {
            return .{ .backend = switch (xev.backend) {
                inline else => |tag| backend: {
                    const api = (comptime xev.superset(tag)).Api();
                    break :backend @unionInit(
                        Union,
                        @tagName(tag),
                        api.UDP.initFd(fdvalue),
                    );
                },
            } };
        }

        pub fn bind(self: Self, addr: std.Io.net.IpAddress) !void {
            switch (xev.backend) {
                inline else => |tag| try @field(
                    self.backend,
                    @tagName(tag),
                ).bind(addr),
            }
        }

        pub fn fd(self: Self) FdType {
            switch (xev.backend) {
                inline else => |tag| return @field(
                    self.backend,
                    @tagName(tag),
                ).fd,
            }
        }

        pub fn read(
            self: Self,
            loop: *xev.Loop,
            c: *xev.Completion,
            s: *State,
            buf: xev.ReadBuffer,
            comptime Userdata: type,
            userdata: ?*Userdata,
            comptime cb: *const fn (
                ud: ?*Userdata,
                l: *xev.Loop,
                c: *xev.Completion,
                s: *State,
                addr: std.Io.net.IpAddress,
                s: Self,
                b: xev.ReadBuffer,
                r: xev.ReadError!usize,
            ) xev.CallbackAction,
        ) void {
            switch (xev.backend) {
                inline else => |tag| {
                    const api = (comptime xev.superset(tag)).Api();
                    const api_cb = (struct {
                        fn callback(
                            ud_inner: ?*Userdata,
                            l_inner: *api.Loop,
                            c_inner: *api.Completion,
                            st_inner: *api.UDP.State,
                            addr_inner: std.Io.net.IpAddress,
                            s_inner: api.UDP,
                            b_inner: api.ReadBuffer,
                            r_inner: api.ReadError!usize,
                        ) xev.CallbackAction {
                            return cb(
                                ud_inner,
                                @fieldParentPtr("backend", @as(
                                    *xev.Loop.Union,
                                    @fieldParentPtr(@tagName(tag), l_inner),
                                )),
                                @fieldParentPtr("value", @as(
                                    *xev.Completion.Union,
                                    @fieldParentPtr(@tagName(tag), c_inner),
                                )),
                                @fieldParentPtr(
                                    @tagName(tag),
                                    st_inner,
                                ),
                                addr_inner,
                                Self.initFd(s_inner.fd),
                                xev.ReadBuffer.fromBackend(tag, b_inner),
                                r_inner,
                            );
                        }
                    }).callback;

                    c.ensureTag(tag);
                    s.* = @unionInit(State, @tagName(tag), undefined);

                    @field(
                        self.backend,
                        @tagName(tag),
                    ).read(
                        &@field(loop.backend, @tagName(tag)),
                        &@field(c.value, @tagName(tag)),
                        &@field(s, @tagName(tag)),
                        buf.toBackend(tag),
                        Userdata,
                        userdata,
                        api_cb,
                    );
                },
            }
        }

        pub fn write(
            self: Self,
            loop: *xev.Loop,
            c: *xev.Completion,
            s: *State,
            addr: std.Io.net.IpAddress,
            buf: xev.WriteBuffer,
            comptime Userdata: type,
            userdata: ?*Userdata,
            comptime cb: *const fn (
                ud: ?*Userdata,
                l: *xev.Loop,
                c: *xev.Completion,
                s: *State,
                s: Self,
                b: xev.WriteBuffer,
                r: xev.WriteError!usize,
            ) xev.CallbackAction,
        ) void {
            switch (xev.backend) {
                inline else => |tag| {
                    const api = (comptime xev.superset(tag)).Api();
                    const api_cb = (struct {
                        fn callback(
                            ud_inner: ?*Userdata,
                            l_inner: *api.Loop,
                            c_inner: *api.Completion,
                            st_inner: *api.UDP.State,
                            s_inner: api.UDP,
                            b_inner: api.WriteBuffer,
                            r_inner: api.WriteError!usize,
                        ) xev.CallbackAction {
                            return cb(
                                ud_inner,
                                @fieldParentPtr("backend", @as(
                                    *xev.Loop.Union,
                                    @fieldParentPtr(@tagName(tag), l_inner),
                                )),
                                @fieldParentPtr("value", @as(
                                    *xev.Completion.Union,
                                    @fieldParentPtr(@tagName(tag), c_inner),
                                )),
                                @fieldParentPtr(
                                    @tagName(tag),
                                    st_inner,
                                ),
                                Self.initFd(s_inner.fd),
                                xev.WriteBuffer.fromBackend(tag, b_inner),
                                r_inner,
                            );
                        }
                    }).callback;

                    c.ensureTag(tag);
                    s.* = @unionInit(State, @tagName(tag), undefined);

                    @field(
                        self.backend,
                        @tagName(tag),
                    ).write(
                        &@field(loop.backend, @tagName(tag)),
                        &@field(c.value, @tagName(tag)),
                        &@field(s, @tagName(tag)),
                        addr,
                        buf.toBackend(tag),
                        Userdata,
                        userdata,
                        api_cb,
                    );
                },
            }
        }

        test {
            _ = UDPTests(xev, Self);
        }
    };
}

fn UDPTests(comptime xev: type, comptime Impl: type) type {
    return struct {
        test "UDP: Stream decls" {
            if (!@hasDecl(Impl, "S")) return;
            const Stream = Impl.S;
            inline for (@typeInfo(Stream).@"struct".decls) |decl| {
                const Decl = @TypeOf(@field(Stream, decl.name));
                if (Decl == void) continue;
                if (!@hasDecl(Impl, decl.name)) {
                    @compileError("missing decl: " ++ decl.name);
                }
            }
        }

        test "UDP: read/write" {
            if (builtin.os.tag == .freebsd) return error.SkipZigTest;
            const testing = std.testing;

            var tpool = ThreadPool.init(.{});
            defer tpool.deinit();
            defer tpool.shutdown();
            var loop = try xev.Loop.init(.{ .thread_pool = &tpool });
            defer loop.deinit();

            const address = try std.Io.net.IpAddress.parse("127.0.0.1", 3132);
            const server = try Impl.init(address);
            const client = try Impl.init(address);

            // Bind / Recv
            try server.bind(address);
            var c_read: xev.Completion = undefined;
            var s_read: Impl.State = undefined;
            var recv_buf: [128]u8 = undefined;
            var recv_len: usize = 0;
            server.read(&loop, &c_read, &s_read, .{ .slice = &recv_buf }, usize, &recv_len, (struct {
                fn callback(
                    ud: ?*usize,
                    _: *xev.Loop,
                    _: *xev.Completion,
                    _: *Impl.State,
                    _: std.Io.net.IpAddress,
                    _: Impl,
                    _: xev.ReadBuffer,
                    r: xev.ReadError!usize,
                ) xev.CallbackAction {
                    ud.?.* = r catch unreachable;
                    return .disarm;
                }
            }).callback);

            // Send
            var send_buf = [_]u8{ 1, 1, 2, 3, 5, 8, 13 };
            var c_write: xev.Completion = undefined;
            var s_write: Impl.State = undefined;
            client.write(&loop, &c_write, &s_write, address, .{ .slice = &send_buf }, void, null, (struct {
                fn callback(
                    _: ?*void,
                    _: *xev.Loop,
                    _: *xev.Completion,
                    _: *Impl.State,
                    _: Impl,
                    _: xev.WriteBuffer,
                    r: xev.WriteError!usize,
                ) xev.CallbackAction {
                    _ = r catch unreachable;
                    return .disarm;
                }
            }).callback);

            // Wait for the send/receive
            try loop.run(.until_done);
            try testing.expect(recv_len > 0);
            try testing.expectEqualSlices(u8, &send_buf, recv_buf[0..recv_len]);

            // Close
            server.close(&loop, &c_read, void, null, (struct {
                fn callback(
                    _: ?*void,
                    _: *xev.Loop,
                    _: *xev.Completion,
                    _: Impl,
                    r: xev.CloseError!void,
                ) xev.CallbackAction {
                    _ = r catch unreachable;
                    return .disarm;
                }
            }).callback);
            client.close(&loop, &c_write, void, null, (struct {
                fn callback(
                    _: ?*void,
                    _: *xev.Loop,
                    _: *xev.Completion,
                    _: Impl,
                    r: xev.CloseError!void,
                ) xev.CallbackAction {
                    _ = r catch unreachable;
                    return .disarm;
                }
            }).callback);

            try loop.run(.until_done);
        }

        test "UDP: a read that fails has no sender" {
            // io_uring logs this error as an unexpected one.
            if (xev.dynamic or xev.backend == .io_uring) return error.SkipZigTest;
            if (builtin.os.tag == .windows or builtin.os.tag == .freebsd) return error.SkipZigTest;

            var loop = try xev.Loop.init(.{});
            defer loop.deinit();

            // Nobody is at the other end.
            const address = try std.Io.net.IpAddress.parse("127.0.0.1", 3133);
            const client = try Impl.init(address);
            defer xev_posix.close(client.fd);
            const posix_addr = net.Address.fromIpAddress(address);
            try xev_posix.connect(client.fd, &posix_addr.any, posix_addr.getOsSockLen());
            _ = try xev_posix.send(client.fd, "hello", 0);

            var read: OneRead = .{};
            read.start(&loop, client);
            try loop.run(.until_done);
            try read.expectFailed();
        }

        test "UDP: a canceled read has no sender" {
            // epoll doesn't tell a canceled operation.
            if (xev.dynamic or xev.backend == .epoll) return error.SkipZigTest;
            if (builtin.os.tag == .freebsd) return error.SkipZigTest;

            var loop = try xev.Loop.init(.{});
            defer loop.deinit();

            const address = try std.Io.net.IpAddress.parse("127.0.0.1", 3134);
            const server = try Impl.init(address);
            try server.bind(address);
            var read: OneRead = .{};
            read.start(&loop, server);
            try loop.run(.no_wait);

            var c_cancel: xev.Completion = .{ .op = .{ .cancel = .{ .c = &read.c } } };
            loop.add(&c_cancel);
            try loop.run(.until_done);
            try read.expectFailed();

            var c_close: xev.Completion = undefined;
            server.close(&loop, &c_close, void, null, (struct {
                fn callback(_: ?*void, _: *xev.Loop, _: *xev.Completion, _: Impl, _: xev.CloseError!void) xev.CallbackAction {
                    return .disarm;
                }
            }).callback);
            try loop.run(.until_done);
        }

        test "UDP: a read whose datagram another read took" {
            // Only epoll wakes both: each has a descriptor of its own there.
            if (xev.dynamic or xev.backend != .epoll) return error.SkipZigTest;

            var loop = try xev.Loop.init(.{});
            defer loop.deinit();

            const address = try std.Io.net.IpAddress.parse("127.0.0.1", 3135);
            const posix_addr = net.Address.fromIpAddress(address);
            const server = try Impl.init(address);
            defer xev_posix.close(server.fd);
            try server.bind(address);
            var reads: [2]OneRead = .{ .{}, .{} };
            for (&reads) |*read| read.start(&loop, server);
            try loop.run(.no_wait);

            const client = try Impl.init(address);
            defer xev_posix.close(client.fd);
            try xev_posix.connect(client.fd, &posix_addr.any, posix_addr.getOsSockLen());
            _ = try xev_posix.send(client.fd, "hello", 0);
            try loop.run(.until_done);

            const second: usize = if (reads[0].result.?) |_| 1 else |_| 0;
            try std.testing.expectEqual(@as(usize, 5), try reads[1 - second].result.?);
            try std.testing.expectError(error.WouldBlock, reads[second].result.?);
            try reads[second].expectFailed();
        }

        const OneRead = struct {
            c: xev.Completion = undefined,
            s: Impl.State = undefined,
            buf: [16]u8 = undefined,
            result: ?xev.ReadError!usize = null,
            sender: std.Io.net.IpAddress = undefined,

            fn start(self: *OneRead, loop: *xev.Loop, socket: Impl) void {
                socket.read(loop, &self.c, &self.s, .{ .slice = &self.buf }, OneRead, self, callback);
            }

            fn callback(
                ud: ?*OneRead,
                _: *xev.Loop,
                _: *xev.Completion,
                _: *Impl.State,
                addr: std.Io.net.IpAddress,
                _: Impl,
                _: xev.ReadBuffer,
                r: xev.ReadError!usize,
            ) xev.CallbackAction {
                ud.?.result = r;
                ud.?.sender = addr;
                return .disarm;
            }

            fn expectFailed(self: *const OneRead) !void {
                const result = self.result orelse return error.CallbackNeverRan;
                if (result) |n| {
                    std.debug.print("read {d} bytes\n", .{n});
                    return error.ReadSucceeded;
                } else |_| {}
                try std.testing.expectEqual(std.Io.net.IpAddress{ .ip4 = .unspecified(0) }, self.sender);
            }
        };
    };
}
