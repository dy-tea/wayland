module wayland

#include <fcntl.h>
#include <signal.h>
#include <unistd.h>

import os
import wayland.protocols.viewporter
import wayland.protocols.wayland
import wayland.protocols.wlr_data_control_unstable_v1 as data_control
import wayland.protocols.wlr_foreign_toplevel_management_unstable_v1 as foreign_toplevel
import wayland.protocols.wlr_layer_shell_unstable_v1 as layer_shell
import wayland.protocols.wlr_output_management_unstable_v1 as output_management
import wayland.protocols.xdg_shell

// End to end tests against a compositor implemented in this file.
//
// `socketpair()` gives us two connected unix sockets: the client side is a real
// `Connection`, the other side plays the compositor. Both directions are
// checked at the byte level, which makes these tests cover the wire format, the
// object table, generated listener dispatch and file descriptor passing without
// needing a running compositor.

// socketpair(2) fills an array of C ints, so the declaration must use i32: V's
// int is a machine word, twice as wide on 64 bit systems.
fn C.socketpair(domain int, typ int, protocol int, sv &i32) int

// pwrite lets the fake compositor write through the shared memory descriptors
// the client sends, which is how the tests check that both sides really look at
// the same memory.
fn C.pwrite(fd int, buf voidptr, count u64, offset i64) i64

fn C.fcntl(fd int, cmd int, arg int) int

fn C.setsockopt(fd int, level int, optname int, optval voidptr, optlen u32) int

fn C.dup2(oldfd int, newfd int) int

fn C.close(fd int) int

fn C.read(fd int, buf voidptr, count u64) i64

fn C.write(fd int, buf voidptr, count u64) i64

fn C.signal(signum int, handler voidptr) voidptr

fn C.siginterrupt(signum int, flag int) int

fn C.ualarm(usec u32, interval u32) u32

fn new_pair() !(&Connection, int) {
	mut pair := [2]i32{}
	if C.socketpair(int(C.AF_UNIX), int(C.SOCK_STREAM), 0, &pair[0]) != 0 {
		return error('could not create a socket pair')
	}
	client := connection_from_fd(int(pair[0]))!
	return client, int(pair[1])
}

fn event_bytes(object_id u32, opcode int, args []ArgValue) ([]u8, []int) {
	mut encoder := new_encoder(object_id, opcode)
	encoder.args(args)
	return encoder.message(), encoder.fds
}

fn join_bytes(parts [][]u8) []u8 {
	mut joined := []u8{}
	for part in parts {
		joined << part
	}
	return joined
}

fn server_write(fd int, data []u8, fds []int) ! {
	mut sent := 0
	mut first := true
	for sent < data.len {
		pending := if first { fds } else { []int{} }
		written := send_bytes(fd, data[sent..], pending)!
		if written <= 0 {
			return error('fake compositor: write failed')
		}
		sent += written
		first = false
	}
}

fn server_read(fd int, count int) !Received {
	mut data := []u8{}
	mut fds := []int{}
	for data.len < count {
		chunk := receive_bytes(fd, count - data.len, false)!
		if chunk.n == 0 {
			return error('fake compositor: the client closed the connection')
		}
		data << chunk.data
		fds << chunk.fds
	}
	return Received{
		n:    count
		data: data
		fds:  fds
	}
}

fn split_messages(data []u8) [][]u8 {
	mut messages := [][]u8{}
	mut offset := 0
	for offset + wire_header_size <= data.len {
		size := int(get_u32_at(data, offset + 4) >> 16)
		if size < wire_header_size || offset + size > data.len {
			break
		}
		messages << data[offset..offset + size].clone()
		offset += size
	}
	return messages
}

fn test_globals_snapshot() {
	mut client, server_fd := new_pair()!
	defer {
		client.close()
		os.fd_close(server_fd)
	}
	// A fresh connection allocates the registry as id 2 and the roundtrip
	// callback as id 3, so the compositor can answer before the client asks.
	compositor, _ := event_bytes(u32(2), 0, [
		ArgValue(u32(1)),
		ArgValue('wl_compositor'),
		ArgValue(u32(6)),
	])
	shm, _ := event_bytes(u32(2), 0, [ArgValue(u32(2)), ArgValue('wl_shm'), ArgValue(u32(1))])
	done, _ := event_bytes(u32(3), 0, [ArgValue(u32(7))])
	server_write(server_fd, join_bytes([compositor, shm, done]), [])!

	globals := client.globals()!
	assert globals.len == 2
	assert globals[0].name == 1
	assert globals[0].interface == 'wl_compositor'
	assert globals[0].version == 6
	assert globals[1].interface == 'wl_shm'
	assert globals.find('wl_compositor')?.version == 6
	assert globals.find_all('wl_shm').len == 1
	if _ := globals.find('wl_seat') {
		assert false, 'wl_seat was not advertised by the fake compositor'
	}

	// The client must have sent exactly get_registry(2) and sync(3): the registry
	// protocol has no destroy request, so the registry stays for the lifetime of
	// the connection.
	sent := server_read(server_fd, 24)!
	messages := split_messages(sent.data)
	assert messages.len == 2
	assert get_u32_at(messages[0], 0) == 1
	assert int(get_u32_at(messages[0], 4) & 0xffff) == 1
	assert get_u32_at(messages[0], 8) == 2
	assert get_u32_at(messages[1], 0) == 1
	assert int(get_u32_at(messages[1], 4) & 0xffff) == 0
	assert get_u32_at(messages[1], 8) == 3

	// A global that goes away is dropped from the snapshot, a new one is added,
	// and asking again does not need another get_registry: the client keeps one
	// registry and accumulates what it has seen.
	removed, _ := event_bytes(u32(2), 1, [ArgValue(u32(1))])
	added, _ := event_bytes(u32(2), 0, [ArgValue(u32(3)), ArgValue('wl_output'), ArgValue(u32(4))])
	second_done, _ := event_bytes(u32(4), 0, [ArgValue(u32(8))])
	server_write(server_fd, join_bytes([removed, added, second_done]), [])!
	updated := client.globals()!
	assert updated.len == 2
	assert updated[0].name == 2
	assert updated[0].interface == 'wl_shm'
	assert updated[1].name == 3
	assert updated[1].interface == 'wl_output'
	assert updated[1].version == 4
	if _ := updated.find('wl_compositor') {
		assert false, 'wl_compositor was removed by the fake compositor'
	}
	second_sent := server_read(server_fd, 12)!
	assert get_u32_at(second_sent.data, 0) == 1
	assert int(get_u32_at(second_sent.data, 4) & 0xffff) == 0 // only a sync
	assert get_u32_at(second_sent.data, 8) == 4
}

fn test_roundtrip() {
	mut client, server_fd := new_pair()!
	defer {
		client.close()
		os.fd_close(server_fd)
	}
	done, _ := event_bytes(u32(2), 0, [ArgValue(u32(1))])
	server_write(server_fd, done, [])!
	client.roundtrip()!
	sent := server_read(server_fd, 12)!
	assert get_u32_at(sent.data, 0) == 1
	assert int(get_u32_at(sent.data, 4) & 0xffff) == 0
	assert get_u32_at(sent.data, 8) == 2
}

fn test_bind_global() {
	mut client, server_fd := new_pair()!
	defer {
		client.close()
		os.fd_close(server_fd)
	}
	global := Global{
		name:      4
		interface: 'wl_compositor'
		version:   6
	}
	object := client.bind_global(global, 'wl_compositor', 6, &wayland.wl_compositor_desc)!
	assert object.id == 3 // 2 is the connection's registry
	assert object.iface == 'wl_compositor'
	assert object.is_alive()
	// get_registry(2) and bind(name 4, version 6, id 3). The bind message is 40
	// bytes: header, name, interface string, version and the new id.
	sent := server_read(server_fd, 52)!
	messages := split_messages(sent.data)
	assert messages.len == 2
	bind := messages[1]
	string_bytes := pad_to_4('wl_compositor'.len + 1)
	assert get_u32_at(bind, 0) == 2 // the registry
	assert int(get_u32_at(bind, 4) & 0xffff) == 0 // wl_registry.bind
	assert get_u32_at(bind, 8) == 4 // name
	assert get_u32_at(bind, 12) == 14 // interface string length, including NUL
	assert get_u32_at(bind, 12 + 4 + string_bytes) == 6 // version
	assert get_u32_at(bind, 12 + 8 + string_bytes) == 3 // the new object id
}

fn test_bind_global_reuses_one_registry() {
	mut client, server_fd := new_pair()!
	defer {
		client.close()
		os.fd_close(server_fd)
	}
	compositor := Global{
		name:      1
		interface: 'wl_compositor'
		version:   6
	}
	shm := Global{
		name:      2
		interface: 'wl_shm'
		version:   1
	}
	first := client.bind_global(compositor, 'wl_compositor', 6, &wayland.wl_compositor_desc)!
	second := client.bind_global(shm, 'wl_shm', 1, &wayland.wl_shm_desc)!
	assert first.id == 3
	assert second.id == 4
	// Only one get_registry is sent for both binds: 12 bytes of get_registry, then
	// a 40 byte bind for wl_compositor and a 32 byte bind for wl_shm.
	sent := server_read(server_fd, 12 + 40 + 32)!
	messages := split_messages(sent.data)
	assert messages.len == 3
	assert get_u32_at(messages[0], 0) == 1
	assert int(get_u32_at(messages[0], 4) & 0xffff) == 1 // wl_display.get_registry
	assert int(get_u32_at(messages[1], 4) & 0xffff) == 0 // wl_registry.bind
	assert int(get_u32_at(messages[2], 4) & 0xffff) == 0 // wl_registry.bind
	assert get_u32_at(messages[1], 8) == 1 // first global name
	assert get_u32_at(messages[2], 8) == 2 // second global name
	assert get_u32_at(messages[2], 0) == 2 // both binds use registry 2
}

struct KeymapListener {
mut:
	got    bool
	format u32
	fd     int
	size   u32
}

fn (mut listener KeymapListener) keymap(_ wayland.WlKeyboard, format u32, fd int, size u32) {
	listener.got = true
	listener.format = format
	listener.fd = fd
	listener.size = size
}

fn (mut listener KeymapListener) enter(_ wayland.WlKeyboard, _ u32, _ wayland.WlSurface, _ []u8) {
}

fn (mut listener KeymapListener) leave(_ wayland.WlKeyboard, _ u32, _ wayland.WlSurface) {
}

fn (mut listener KeymapListener) key(_ wayland.WlKeyboard, _ u32, _ u32, _ u32, _ u32) {
}

fn (mut listener KeymapListener) modifiers(_ wayland.WlKeyboard, _ u32, _ u32, _ u32, _ u32, _ u32) {
}

fn (mut listener KeymapListener) repeat_info(_ wayland.WlKeyboard, _ i32, _ i32) {
}

fn test_event_with_file_descriptor() {
	mut client, server_fd := new_pair()!
	defer {
		client.close()
		os.fd_close(server_fd)
	}
	// Register a wl_keyboard object the way a generated bind helper would.
	keyboard_id := client.alloc_id()!
	client.register_object(keyboard_id, 'wl_keyboard', &wayland.wl_keyboard_desc)!
	mut keyboard := wayland.wl_keyboard_proxy(client, keyboard_id)
	mut listener := KeymapListener{}
	keyboard.set_listener(&listener)!

	// The compositor sends a keymap event carrying a file descriptor. Sending the
	// other end of the socket pair doubles as a check that the descriptor the
	// client received is a working duplicate.
	event, fds := event_bytes(keyboard_id, 0, [
		ArgValue(u32(1)),
		ArgValue(Fd{
			fd: server_fd
		}),
		ArgValue(u32(4096)),
	])
	server_write(server_fd, event, fds)!

	assert client.dispatch_pending()! == 1
	assert listener.got
	assert listener.format == 1
	assert listener.size == 4096
	assert listener.fd > 0
	assert send_bytes(listener.fd, 'ping'.bytes(), [])! > 0
	echoed := receive_bytes(client.fd, 16, false)!
	assert echoed.data.bytestr() == 'ping'
	os.fd_close(listener.fd)
}

fn test_request_with_file_descriptor() {
	mut client, server_fd := new_pair()!
	defer {
		client.close()
		os.fd_close(server_fd)
	}
	shm_id := client.alloc_id()!
	client.register_object(shm_id, 'wl_shm', &wayland.wl_shm_desc)!
	mut shm := wayland.wl_shm_proxy(client, shm_id)
	// Passing the client's own socket as the pool descriptor keeps the test
	// self contained: the compositor side can write to it and be heard.
	pool := shm.create_pool(client.fd, 4096)!
	client.flush()!
	assert pool.id == 3
	assert pool.iface == 'wl_shm_pool'

	sent := server_read(server_fd, 16)!
	assert sent.fds.len == 1
	assert get_u32_at(sent.data, 0) == 2
	assert int(get_u32_at(sent.data, 4) & 0xffff) == 0 // wl_shm.create_pool
	assert get_u32_at(sent.data, 8) == 3 // the new pool id
	assert get_u32_at(sent.data, 12) == 4096
	assert send_bytes(sent.fds[0], 'data'.bytes(), [])! > 0
	echoed := receive_bytes(server_fd, 16, false)!
	assert echoed.data.bytestr() == 'data'
	os.fd_close(sent.fds[0])
}

fn test_typed_request_and_listener_roundtrip() {
	mut client, server_fd := new_pair()!
	defer {
		client.close()
		os.fd_close(server_fd)
	}
	compositor_id := client.alloc_id()!
	client.register_object(compositor_id, 'wl_compositor', &wayland.wl_compositor_desc)!
	mut compositor := wayland.wl_compositor_proxy(client, compositor_id)
	surface := compositor.create_surface()!
	client.flush()!
	assert surface.id == 3
	assert surface.iface == 'wl_surface'

	sent := server_read(server_fd, 12)!
	assert get_u32_at(sent.data, 0) == 2
	assert int(get_u32_at(sent.data, 4) & 0xffff) == 0 // wl_compositor.create_surface
	assert get_u32_at(sent.data, 8) == 3

	// Now the compositor drives the surface: a configure-less event is not part
	// of wl_surface, so use enter, which takes an output object.
	output_id := client.alloc_id()!
	client.register_object(output_id, 'wl_output', &wayland.wl_output_desc)!
	enter, _ := event_bytes(3, 0, [ArgValue(ObjectRef{
		id: output_id
	})])
	server_write(server_fd, enter, [])!
	assert client.dispatch_pending()! == 1

	// Destroying the surface must be queued as a destructor request.
	surface.destroy()!
	client.flush()!
	destroy := server_read(server_fd, 8)!
	assert get_u32_at(destroy.data, 0) == 3
	assert int(get_u32_at(destroy.data, 4) & 0xffff) == 0
	assert !surface.is_alive()
	if _ := surface.attach(none, 0, 0) {
		assert false, 'requests on destroyed objects must fail'
	}
}

fn test_dispatch_blocks_until_an_event_arrives() {
	mut client, server_fd := new_pair()!
	defer {
		client.close()
		os.fd_close(server_fd)
	}
	keyboard_id := client.alloc_id()!
	client.register_object(keyboard_id, 'wl_keyboard', &wayland.wl_keyboard_desc)!
	mut keyboard := wayland.wl_keyboard_proxy(client, keyboard_id)
	mut listener := KeymapListener{}
	keyboard.set_listener(&listener)!
	// A single message split over two writes must still be reassembled.
	event, _ := event_bytes(keyboard_id, 0, [ArgValue(u32(0)), ArgValue(Fd{
		fd: server_fd
	}), ArgValue(u32(64))])
	server_write(server_fd, event[..10], [])!
	server_write(server_fd, event[10..], [server_fd])!
	client.dispatch()!
	assert listener.got
	assert listener.fd > 0
	os.fd_close(listener.fd)
}

// server_read_available blocks until the client writes something, then drains
// everything it has already sent, descriptors included. The flow test below
// knows how many messages each step produces, but not how the socket splits
// them, so it collects and then splits them itself.
fn server_read_available(fd int) !Received {
	first := receive_bytes(fd, 65536, false)!
	mut data := first.data
	mut fds := first.fds.clone()
	for {
		more := receive_bytes(fd, 65536, true)!
		if more.n == 0 {
			break
		}
		data << more.data
		fds << more.fds
	}
	return Received{
		n:    data.len
		data: data
		fds:  fds
	}
}

// --- the window flow ---------------------------------------------------------
//
// The tests below follow `examples/window` step by step: an xdg_toplevel is
// created, configured, acked and presented from a shared memory buffer, the
// compositor releases the buffer, and finally it asks for the window to close.

// FlowState is what the listeners report back to the loop that drives the flow,
// the same way the window example does.
struct FlowState {
mut:
	configured bool
	serial     u32
	frames     int
	closed     bool
}

struct FlowSurfaceListener {
mut:
	state &FlowState
}

fn (mut listener FlowSurfaceListener) configure(_ xdg_shell.XdgSurface, serial u32) {
	listener.state.serial = serial
	listener.state.configured = true
}

struct FlowToplevelListener {
mut:
	state &FlowState
}

fn (mut listener FlowToplevelListener) configure(_ xdg_shell.XdgToplevel, width i32, height i32, states []u8) {
	// The fake compositor leaves the size to the client and sends no states.
	assert width == 0
	assert height == 0
	assert states.len == 0
}

fn (mut listener FlowToplevelListener) close(_ xdg_shell.XdgToplevel) {
	listener.state.closed = true
}

fn (mut listener FlowToplevelListener) configure_bounds(_ xdg_shell.XdgToplevel, _width i32, _height i32) {
}

fn (mut listener FlowToplevelListener) wm_capabilities(_ xdg_shell.XdgToplevel, _capabilities []u8) {
}

struct FlowCallbackListener {
mut:
	state &FlowState
}

fn (mut listener FlowCallbackListener) done(_ wayland.WlCallback, _callback_data u32) {
	listener.state.frames++
}

fn test_shm_buffer_rejects_bad_arguments() {
	mut client, server_fd := new_pair()!
	defer {
		client.close()
		os.fd_close(server_fd)
	}
	shm_id := client.alloc_id()!
	client.register_object(shm_id, 'wl_shm', &wayland.wl_shm_desc)!
	shm := wayland.wl_shm_proxy(client, shm_id)
	if _ := ShmBuffer.new(shm, 0, 64, wayland.wl_shm_format_xrgb8888) {
		assert false, 'a buffer with a zero width must be rejected'
	} else {
		assert err.msg().contains('positive size')
	}
	if _ := ShmBuffer.new(shm, 64, 64, wayland.wl_shm_format_yuyv) {
		assert false, 'a format that is not 32 bits per pixel must be rejected'
	} else {
		assert err.msg().contains('32 bit')
	}
}

fn test_xdg_toplevel_window_flow() {
	mut client, server_fd := new_pair()!
	defer {
		client.close()
		os.fd_close(server_fd)
	}
	// A compositor with the three globals a window needs.
	compositor_global, _ := event_bytes(u32(2), 0, [
		ArgValue(u32(1)),
		ArgValue('wl_compositor'),
		ArgValue(u32(6)),
	])
	shm_global, _ := event_bytes(u32(2), 0, [ArgValue(u32(2)), ArgValue('wl_shm'), ArgValue(u32(3))])
	wm_base_global, _ := event_bytes(u32(2), 0, [
		ArgValue(u32(3)),
		ArgValue('xdg_wm_base'),
		ArgValue(u32(6)),
	])
	done, _ := event_bytes(u32(3), 0, [ArgValue(u32(1))])
	server_write(server_fd, join_bytes([compositor_global, shm_global, wm_base_global, done]), [])!

	// --- the client learns the globals and binds them ---
	globals := client.globals()!
	assert globals.len == 3
	startup := split_messages(server_read(server_fd, 24)!.data)
	assert startup.len == 2 // wl_display.get_registry and wl_display.sync
	compositor := wayland.bind_wl_compositor(client, globals.find('wl_compositor')!)!
	shm := wayland.bind_wl_shm(client, globals.find('wl_shm')!)!
	wm_base := xdg_shell.bind_xdg_wm_base(client, globals.find('xdg_wm_base')!)!
	binds := split_messages(server_read(server_fd, 108)!.data)
	assert binds.len == 3
	assert get_u32_at(binds[0], 0) == 2 // one registry carries all the binds
	assert get_u32_at(binds[0], 8) == 1 // the name of the wl_compositor global
	assert get_u32_at(binds[2], 8) == 3 // the name of the xdg_wm_base global

	// --- the client creates the toplevel and asks for a configure ---
	surface := compositor.create_surface()!
	xdg_surface := wm_base.get_xdg_surface(surface)!
	toplevel := xdg_surface.get_toplevel()!
	toplevel.set_title('test window')!
	toplevel.set_app_id('dev.wayland.test')!
	mut state := FlowState{}
	mut surface_listener := FlowSurfaceListener{
		state: &state
	}
	xdg_surface.set_listener(&surface_listener)!
	mut toplevel_listener := FlowToplevelListener{
		state: &state
	}
	toplevel.set_listener(&toplevel_listener)!
	surface.commit()!
	client.flush()!
	setup := split_messages(server_read_available(server_fd)!.data)
	assert setup.len == 6
	assert get_u32_at(setup[0], 0) == compositor.id
	assert int(get_u32_at(setup[0], 4) & 0xffff) == 0 // wl_compositor.create_surface
	assert get_u32_at(setup[1], 0) == wm_base.id
	assert int(get_u32_at(setup[1], 4) & 0xffff) == 2 // xdg_wm_base.get_xdg_surface
	assert get_u32_at(setup[1], 12) == surface.id
	assert get_u32_at(setup[2], 0) == xdg_surface.id
	assert int(get_u32_at(setup[2], 4) & 0xffff) == 1 // xdg_surface.get_toplevel
	assert get_u32_at(setup[5], 0) == surface.id
	assert int(get_u32_at(setup[5], 4) & 0xffff) == 6 // wl_surface.commit
	assert setup[5].len == 8 // the first commit carries no buffer

	// --- the compositor configures the window ---
	toplevel_configure, _ := event_bytes(toplevel.id, 0, [ArgValue(i32(0)), ArgValue(i32(0)),
		ArgValue([]u8{})])
	surface_configure, _ := event_bytes(xdg_surface.id, 0, [ArgValue(u32(7))])
	server_write(server_fd, join_bytes([toplevel_configure, surface_configure]), [])!
	assert client.dispatch_pending()! == 2
	assert state.configured
	assert state.serial == 7

	// --- the client acks the configure and presents a frame ---
	xdg_surface.ack_configure(state.serial)!
	buffer := ShmBuffer.new(shm, 64, 32, wayland.wl_shm_format_xrgb8888)!
	mut pixels := buffer.pixels()
	for i in 0 .. pixels.len {
		pixels[i] = u8(i & 0x7f)
	}
	assert !buffer.busy
	buffer.attach(surface)!
	assert buffer.busy
	mut callback_listener := FlowCallbackListener{
		state: &state
	}
	callback := surface.frame()!
	callback.set_listener(&callback_listener)!
	surface.commit()!
	client.flush()!
	present := server_read_available(server_fd)!
	assert present.fds.len == 1

	// The ack, the pool and buffer creation, the attach, the damage, the frame
	// callback and the commit arrive together.
	acked := split_messages(present.data)
	assert acked.len == 7
	assert get_u32_at(acked[0], 0) == xdg_surface.id
	assert int(get_u32_at(acked[0], 4) & 0xffff) == 4 // xdg_surface.ack_configure
	assert get_u32_at(acked[0], 8) == 7
	// wl_shm.create_pool: the new pool id and the size it covers; the descriptor
	// travels out of band and is checked below.
	assert get_u32_at(acked[1], 0) == shm.id
	assert int(get_u32_at(acked[1], 4) & 0xffff) == 0 // wl_shm.create_pool
	assert acked[1].len == 16
	assert get_u32_at(acked[1], 12) == u32(64 * 4 * 32)
	// wl_shm_pool.create_buffer: offset, width, height, stride and format.
	assert int(get_u32_at(acked[2], 4) & 0xffff) == 0 // wl_shm_pool.create_buffer
	assert acked[2].len == 32
	assert get_u32_at(acked[2], 12) == 0 // offset
	assert get_u32_at(acked[2], 16) == 64 // width
	assert get_u32_at(acked[2], 20) == 32 // height
	assert get_u32_at(acked[2], 24) == 256 // stride
	assert get_u32_at(acked[2], 28) == wayland.wl_shm_format_xrgb8888
	// wl_surface.attach, damage, frame and commit.
	assert get_u32_at(acked[3], 0) == surface.id
	assert int(get_u32_at(acked[3], 4) & 0xffff) == 1 // wl_surface.attach
	assert get_u32_at(acked[3], 8) == buffer.object.id
	assert int(get_u32_at(acked[4], 4) & 0xffff) == 2 // wl_surface.damage
	assert get_u32_at(acked[4], 16) == 64 // width
	assert get_u32_at(acked[4], 20) == 32 // height
	assert int(get_u32_at(acked[5], 4) & 0xffff) == 3 // wl_surface.frame
	assert get_u32_at(acked[5], 8) == callback.id
	assert int(get_u32_at(acked[6], 4) & 0xffff) == 6 // wl_surface.commit

	// The descriptor the compositor received is the memory the client maps:
	// writing through it changes the client's pixels.
	probe := [u8(9), u8(8), u8(7), u8(6)]
	C.pwrite(present.fds[0], probe.data, u64(4), i64(0))
	assert buffer.pixels()[0] == u8(9)
	assert buffer.pixels()[1] == u8(8)
	assert buffer.pixels()[2] == u8(7)
	assert buffer.pixels()[3] == u8(6)
	assert buffer.pixels()[4] == u8(4) // the rest of the mapping is untouched
	os.fd_close(present.fds[0])

	// --- the compositor releases the buffer and asks for the next frame ---
	release, _ := event_bytes(buffer.object.id, 0, [])
	callback_done, _ := event_bytes(callback.id, 0, [ArgValue(u32(0))])
	server_write(server_fd, join_bytes([release, callback_done]), [])!
	assert client.dispatch_pending()! == 2
	assert !buffer.busy
	assert state.frames == 1

	// --- the compositor closes the window ---
	close_event, _ := event_bytes(toplevel.id, 1, [])
	server_write(server_fd, close_event, [])!
	assert client.dispatch_pending()! == 1
	assert state.closed

	// Destroying the buffer gives the pool and the shared memory back.
	buffer.destroy()
	client.flush()!
	destroyed := split_messages(server_read_available(server_fd)!.data)
	assert destroyed.len == 2
	assert get_u32_at(destroyed[0], 0) == buffer.object.id
	assert int(get_u32_at(destroyed[0], 4) & 0xffff) == 0 // wl_buffer.destroy
	assert int(get_u32_at(destroyed[1], 4) & 0xffff) == 1 // wl_shm_pool.destroy
}

// --- keyboard input ----------------------------------------------------------
//
// The input test follows the seat part of `examples/window`: the seat reports
// its capabilities, the keyboard is created from them, the keymap arrives as a
// file descriptor and Escape closes the window.

// InputState is what the input listeners report to the test.
struct InputState {
mut:
	keyboard_created bool
	keyboard_id      u32
	keymap           string
	keymap_fd        int = -1
	focused          bool
	closed           bool
	last_key         string
}

struct InputSeatListener {
mut:
	state &InputState
}

fn (mut listener InputSeatListener) capabilities(seat wayland.WlSeat, capabilities u32) {
	if listener.state.keyboard_created || capabilities & wayland.wl_seat_capability_keyboard == 0 {
		return
	}
	keyboard := seat.get_keyboard() or { return }
	listener.state.keyboard_id = keyboard.id
	listener.state.keyboard_created = true
	keyboard.set_listener(&InputKeyboardListener{
		state: listener.state
	})!
}

fn (mut listener InputSeatListener) name(_ wayland.WlSeat, _name string) {
}

struct InputKeyboardListener {
mut:
	state &InputState
}

fn (mut listener InputKeyboardListener) keymap(_ wayland.WlKeyboard, format u32, fd int, size u32) {
	listener.state.keymap_fd = fd
	listener.state.keymap = read_keymap(format, fd, size) or { '' }
}

fn (mut listener InputKeyboardListener) enter(_ wayland.WlKeyboard, _serial u32, _surface wayland.WlSurface, _keys []u8) {
	listener.state.focused = true
}

fn (mut listener InputKeyboardListener) leave(_ wayland.WlKeyboard, _serial u32, _surface wayland.WlSurface) {
	listener.state.focused = false
}

fn (mut listener InputKeyboardListener) key(_ wayland.WlKeyboard, _serial u32, _time u32, key u32, state u32) {
	if state != wayland.wl_keyboard_key_state_pressed {
		return
	}
	listener.state.last_key = key_name(key) or { '' }
	if key == key_escape {
		listener.state.closed = true
	}
}

fn (mut listener InputKeyboardListener) modifiers(_ wayland.WlKeyboard, _serial u32, _mods_depressed u32, _mods_latched u32, _mods_locked u32, _group u32) {
}

fn (mut listener InputKeyboardListener) repeat_info(_ wayland.WlKeyboard, _rate i32, _delay i32) {
}

fn test_read_keymap_validation() {
	// An event without a descriptor has no keymap to read.
	if _ := read_keymap(wayland.wl_keyboard_keymap_format_xkb_v1, -1, 64) {
		assert false, 'a missing keymap descriptor must be rejected'
	} else {
		assert err.msg().contains('no descriptor')
	}
	// A compositor with no keymap sends the no-keymap format: the descriptor is
	// closed and the answer is empty, not an error.
	empty := os.open_file('/dev/null', 'r')!
	assert read_keymap(wayland.wl_keyboard_keymap_format_no_keymap, empty.fd, 0) or {
		assert false, 'the no-keymap format must not fail'
		''
	} == ''
	_, closed := os.fd_read(empty.fd, 1)
	assert closed < 0 // read_keymap owns and closes the descriptor

	// A format that is neither no-keymap nor xkb is not readable.
	unknown := os.open_file('/dev/null', 'r')!
	if _ := read_keymap(99, unknown.fd, 8) {
		assert false, 'an unknown keymap format must be rejected'
	} else {
		assert err.msg().contains('unsupported keyboard keymap format 99')
	}
	_, closed_unknown := os.fd_read(unknown.fd, 1)
	assert closed_unknown < 0

	// The size is the compositor's number, and it is not allowed to become a
	// large allocation.
	absurd := os.open_file('/dev/null', 'r')!
	if _ := read_keymap(wayland.wl_keyboard_keymap_format_xkb_v1, absurd.fd, 64 * 1024 * 1024) {
		assert false, 'an absurd keymap size must be rejected'
	} else {
		assert err.msg().contains('more than')
	}
	_, closed_absurd := os.fd_read(absurd.fd, 1)
	assert closed_absurd < 0

	// A keymap descriptor shares its file offset with the compositor and with
	// every other client that received the same keymap, so it can arrive with
	// the offset already at the end of the file: the text must still come back
	// whole, as it does for the mapping libwayland clients take.
	path := os.join_path(os.temp_dir(), 'wayland-keymap-offset-${os.getpid()}')
	text := 'xkb_keymap { xkb_keycodes "test" { }; };'
	os.write_file(path, text + '\x00')!
	file := os.open_file(path, 'r')!
	os.rm(path) or {}
	_, consumed := os.fd_read(file.fd, text.len + 1)
	assert consumed == text.len + 1
	assert read_keymap(wayland.wl_keyboard_keymap_format_xkb_v1, file.fd, u32(text.len + 1))! == text
	file.close()
}

fn test_keyboard_input_flow() {
	mut client, server_fd := new_pair()!
	defer {
		client.close()
		os.fd_close(server_fd)
	}
	// A compositor with a seat and a compositor global.
	seat_global, _ := event_bytes(u32(2), 0, [ArgValue(u32(1)), ArgValue('wl_seat'), ArgValue(u32(9))])
	compositor_global, _ := event_bytes(u32(2), 0, [
		ArgValue(u32(2)),
		ArgValue('wl_compositor'),
		ArgValue(u32(6)),
	])
	done, _ := event_bytes(u32(3), 0, [ArgValue(u32(1))])
	server_write(server_fd, join_bytes([seat_global, compositor_global, done]), [])!

	globals := client.globals()!
	seat := wayland.bind_wl_seat(client, globals.find('wl_seat')!)!
	compositor := wayland.bind_wl_compositor(client, globals.find('wl_compositor')!)!
	mut state := InputState{}
	mut seat_listener := InputSeatListener{
		state: &state
	}
	seat.set_listener(&seat_listener)!
	surface := compositor.create_surface()!
	client.flush()!
	server_read_available(server_fd)!
	assert !state.keyboard_created

	// The seat reports its capabilities, and the client answers with
	// wl_seat.get_keyboard.
	capabilities, _ := event_bytes(seat.id, 0, [
		ArgValue(wayland.wl_seat_capability_pointer | wayland.wl_seat_capability_keyboard),
	])
	server_write(server_fd, capabilities, [])!
	assert client.dispatch_pending()! == 1
	assert state.keyboard_created
	// The request was queued while dispatching, after dispatch flushed.
	client.flush()!
	get_keyboard := server_read_available(server_fd)!
	assert get_keyboard.data.len == 12
	assert get_u32_at(get_keyboard.data, 0) == seat.id
	assert int(get_u32_at(get_keyboard.data, 4) & 0xffff) == 1 // wl_seat.get_keyboard
	assert get_u32_at(get_keyboard.data, 8) == state.keyboard_id

	// The keymap travels as a file descriptor and a size, and the descriptor
	// belongs to the client.
	path := os.join_path(os.temp_dir(), 'wayland-keymap-${os.getpid()}')
	keymap_text := 'xkb_keymap {\n  xkb_keycodes "test" { <ESC> = 9; };\n}\n'
	os.write_file(path, keymap_text + '\x00')!
	keymap_file := os.open_file(path, 'r')!
	os.rm(path) or {}
	// The compositor wrote the file through the descriptor it sends, so the
	// offset it shares with the client is already at the end when the event
	// arrives; the reader has to rewind before it can see anything.
	_, written := os.fd_read(keymap_file.fd, keymap_text.len + 1)
	assert written == keymap_text.len + 1
	keymap_event, fds := event_bytes(state.keyboard_id, 0, [
		ArgValue(wayland.wl_keyboard_keymap_format_xkb_v1),
		ArgValue(Fd{
			fd: keymap_file.fd
		}),
		ArgValue(u32(keymap_text.len + 1)),
	])
	server_write(server_fd, keymap_event, fds)!
	assert client.dispatch_pending()! == 1
	assert state.keymap == keymap_text // the helper drops the terminating NUL
	// read_keymap closes the descriptor it was given.
	closed_read, n := os.fd_read(state.keymap_fd, 4)
	assert n < 0
	assert closed_read == ''
	keymap_file.close()

	// Focus, a key that is not Escape, and the Escape release: none of them
	// closes the window.
	enter, _ := event_bytes(state.keyboard_id, 1, [
		ArgValue(u32(5)),
		ArgValue(ObjectRef{
			id: surface.id
		}),
		ArgValue([]u8{}),
	])
	space, _ := event_bytes(state.keyboard_id, 3, [
		ArgValue(u32(6)),
		ArgValue(u32(0)),
		ArgValue(key_space),
		ArgValue(wayland.wl_keyboard_key_state_pressed),
	])
	escape_up, _ := event_bytes(state.keyboard_id, 3, [
		ArgValue(u32(7)),
		ArgValue(u32(0)),
		ArgValue(key_escape),
		ArgValue(wayland.wl_keyboard_key_state_released),
	])
	server_write(server_fd, join_bytes([enter, space, escape_up]), [])!
	assert client.dispatch_pending()! == 3
	assert state.focused
	assert state.last_key == 'Space'
	assert !state.closed

	// The Escape press closes the window, and losing focus is reported too.
	escape_down, _ := event_bytes(state.keyboard_id, 3, [
		ArgValue(u32(8)),
		ArgValue(u32(0)),
		ArgValue(key_escape),
		ArgValue(wayland.wl_keyboard_key_state_pressed),
	])
	leave, _ := event_bytes(state.keyboard_id, 2, [
		ArgValue(u32(9)),
		ArgValue(ObjectRef{
			id: surface.id
		}),
	])
	server_write(server_fd, join_bytes([escape_down, leave]), [])!
	assert client.dispatch_pending()! == 2
	assert state.closed
	assert !state.focused

	// Only the documented key codes have names.
	assert key_name(key_enter)? == 'Enter'
	assert key_name(key_escape)? == 'Escape'
	if _ := key_name(4321) {
		assert false, 'an undocumented key code has no name'
	}
}

// --- pointer input -----------------------------------------------------------
//
// The pointer test drives the `Pointer` helper the way `examples/window` does:
// the seat hands the pointer out, the fake compositor sends the events of a
// frame, and both the state and the requests that come back are checked. The
// positions travel as 24.8 fixed point, which is where a conversion that is not
// applied shows up as a position scaled by 256.

fn test_pointer_input_flow() {
	assert Fixed.new(120.5) == 30848 // 120.5 * 256: the wire has 24.8 fixed point
	mut client, server_fd := new_pair()!
	defer {
		client.close()
		os.fd_close(server_fd)
	}
	// A compositor with a seat, a compositor and a shm global.
	seat_global, _ := event_bytes(u32(2), 0, [ArgValue(u32(1)), ArgValue('wl_seat'), ArgValue(u32(9))])
	compositor_global, _ := event_bytes(u32(2), 0, [
		ArgValue(u32(2)),
		ArgValue('wl_compositor'),
		ArgValue(u32(6)),
	])
	shm_global, _ := event_bytes(u32(2), 0, [ArgValue(u32(3)), ArgValue('wl_shm'), ArgValue(u32(1))])
	done, _ := event_bytes(u32(3), 0, [ArgValue(u32(1))])
	server_write(server_fd, join_bytes([seat_global, compositor_global, shm_global, done]), [])!

	globals := client.globals()!
	seat := wayland.bind_wl_seat(client, globals.find('wl_seat')!)!
	compositor := wayland.bind_wl_compositor(client, globals.find('wl_compositor')!)!
	shm := wayland.bind_wl_shm(client, globals.find('wl_shm')!)!
	surface := compositor.create_surface()!
	client.flush()!
	server_read_available(server_fd)!

	// Creating a pointer asks the seat for one and makes the surface its cursor
	// is drawn on.
	mut pointer := wayland.Pointer.new(compositor, seat)!
	client.flush()!
	created := split_messages(server_read_available(server_fd)!.data)
	assert created.len == 2
	assert get_u32_at(created[0], 0) == seat.id
	assert int(get_u32_at(created[0], 4) & 0xffff) == 0 // wl_seat.get_pointer
	pointer_id := get_u32_at(created[0], 8)
	assert get_u32_at(created[1], 0) == compositor.id
	assert int(get_u32_at(created[1], 4) & 0xffff) == 0 // wl_compositor.create_surface
	cursor_surface_id := get_u32_at(created[1], 8)

	// The pointer enters at a fractional position and the helper rounds it to
	// the pixel it exposes.
	enter, _ := event_bytes(pointer_id, 0, [
		ArgValue(u32(11)),
		ArgValue(ObjectRef{
			id: surface.id
		}),
		ArgValue(Fixed.new(120.5)),
		ArgValue(Fixed.new(49.5)),
	])
	server_write(server_fd, enter, [])!
	assert client.dispatch_pending()! == 1
	assert pointer.inside
	assert pointer.serial == 11
	assert pointer.x == 121
	assert pointer.y == 50

	// Motion: 12.75 to the right and 5.5 up, rounded to whole pixels, and taken
	// exactly once.
	motion, _ := event_bytes(pointer_id, 2, [
		ArgValue(u32(5)),
		ArgValue(Fixed.new(133.25)),
		ArgValue(Fixed.new(44.0)),
	])
	server_write(server_fd, motion, [])!
	assert client.dispatch_pending()! == 1
	assert pointer.x == 133
	assert pointer.y == 44
	if delta := pointer.take_motion() {
		assert delta.dx == 13
		assert delta.dy == -6
	} else {
		assert false, 'a motion event must be reported'
	}
	if _ := pointer.take_motion() {
		assert false, 'the motion was already taken'
	}

	// One frame of scrolling: the value, the source, the high resolution steps
	// and the stop that says the gesture is over, which is what makes a frame a
	// unit rather than a pile of events. The opcodes follow the protocol: axis
	// is 4, frame 5, axis_source 6, axis_stop 7 and axis_value120 9.
	axis, _ := event_bytes(pointer_id, 4, [
		ArgValue(u32(7)),
		ArgValue(wayland.wl_pointer_axis_vertical_scroll),
		ArgValue(Fixed.new(-15.5)),
	])
	source, _ := event_bytes(pointer_id, 6, [ArgValue(wayland.wl_pointer_axis_source_wheel)])
	steps, _ := event_bytes(pointer_id, 9, [
		ArgValue(wayland.wl_pointer_axis_vertical_scroll),
		ArgValue(i32(-120)),
	])
	stop, _ := event_bytes(pointer_id, 7, [
		ArgValue(u32(9)),
		ArgValue(wayland.wl_pointer_axis_vertical_scroll),
	])
	frame, _ := event_bytes(pointer_id, 5, [])
	server_write(server_fd, join_bytes([axis, source, steps, stop, frame]), [])!
	assert client.dispatch_pending()! == 5
	assert pointer.take_frame()
	assert !pointer.take_frame()
	if scrolled := pointer.take_scroll() {
		assert scrolled.y == -15.5
		assert scrolled.x == 0
		assert scrolled.steps_y == -1 // 120 of the value120 units are one step
		assert scrolled.source == wayland.wl_pointer_axis_source_wheel
		assert scrolled.stopped
	} else {
		assert false, 'a scroll must be reported'
	}
	if _ := pointer.take_scroll() {
		assert false, 'the scroll was already taken'
	}

	// A client that bound a compositor older than wl_pointer 8 gets the same
	// information as wheel clicks, in a frame of its own.
	discrete, _ := event_bytes(pointer_id, 8, [
		ArgValue(wayland.wl_pointer_axis_vertical_scroll),
		ArgValue(i32(3)),
	])
	second_axis, _ := event_bytes(pointer_id, 4, [
		ArgValue(u32(8)),
		ArgValue(wayland.wl_pointer_axis_vertical_scroll),
		ArgValue(Fixed.new(45.0)),
	])
	second_frame, _ := event_bytes(pointer_id, 5, [])
	server_write(server_fd, join_bytes([discrete, second_axis, second_frame]), [])!
	assert client.dispatch_pending()! == 3
	if scrolled := pointer.take_scroll() {
		assert scrolled.y == 45.0
		assert scrolled.steps_y == 3
		assert !scrolled.stopped
	} else {
		assert false, 'the second scroll must be reported'
	}

	// Buttons report their own serial, which is what the grabs of xdg-shell
	// take, and the state is the set of buttons held down.
	press, _ := event_bytes(pointer_id, 3, [
		ArgValue(u32(21)),
		ArgValue(u32(9)),
		ArgValue(wayland.btn_left),
		ArgValue(wayland.wl_pointer_button_state_pressed),
	])
	release, _ := event_bytes(pointer_id, 3, [
		ArgValue(u32(22)),
		ArgValue(u32(9)),
		ArgValue(wayland.btn_left),
		ArgValue(wayland.wl_pointer_button_state_released),
	])
	server_write(server_fd, press, [])!
	assert client.dispatch_pending()! == 1
	assert pointer.pressed(wayland.btn_left)
	assert pointer.pressed_buttons() == [wayland.btn_left]
	assert button_name(wayland.btn_left)? == 'Left'
	assert pointer.serial == 21
	server_write(server_fd, release, [])!
	assert client.dispatch_pending()! == 1
	assert !pointer.pressed(wayland.btn_left)
	assert pointer.serial == 22

	// The cursor is a buffer of its own: setting it attaches the image to the
	// pointer's cursor surface, damages it, commits that surface and then hands
	// the whole thing to the compositor with the serial of the input event.
	mut image := wayland.ShmBuffer.new(shm, 24, 24, wayland.wl_shm_format_argb8888)!
	defer {
		image.destroy()
	}
	client.flush()!
	server_read_available(server_fd)!
	pointer.set_cursor(image, 12, 12)!
	client.flush()!
	cursor := split_messages(server_read_available(server_fd)!.data)
	assert cursor.len == 4
	assert get_u32_at(cursor[0], 0) == cursor_surface_id
	assert int(get_u32_at(cursor[0], 4) & 0xffff) == 1 // wl_surface.attach
	assert get_u32_at(cursor[0], 8) == image.object.id
	assert int(get_u32_at(cursor[1], 4) & 0xffff) == 2 // wl_surface.damage
	assert get_i32_at(cursor[1], 16) == 24
	assert get_i32_at(cursor[1], 20) == 24
	assert int(get_u32_at(cursor[2], 4) & 0xffff) == 6 // wl_surface.commit
	assert get_u32_at(cursor[3], 0) == pointer_id
	assert int(get_u32_at(cursor[3], 4) & 0xffff) == 0 // wl_pointer.set_cursor
	assert get_u32_at(cursor[3], 8) == 22
	assert get_u32_at(cursor[3], 12) == cursor_surface_id
	assert get_i32_at(cursor[3], 16) == 12
	assert get_i32_at(cursor[3], 20) == 12

	// Hiding it is the same request with a null surface.
	pointer.hide_cursor()!
	client.flush()!
	hidden := split_messages(server_read_available(server_fd)!.data)
	assert hidden.len == 1
	assert get_u32_at(hidden[0], 0) == pointer_id
	assert int(get_u32_at(hidden[0], 4) & 0xffff) == 0 // wl_pointer.set_cursor
	assert get_u32_at(hidden[0], 12) == 0 // the null surface

	// Leaving the surface drops the focus and the buttons with it: a compositor
	// keeps sending events to the surface of the press while a button is held,
	// so a leave means nothing is down any more.
	server_write(server_fd, press, [])!
	assert client.dispatch_pending()! == 1
	assert pointer.pressed(wayland.btn_left)
	leave, _ := event_bytes(pointer_id, 1, [
		ArgValue(u32(23)),
		ArgValue(ObjectRef{
			id: surface.id
		}),
	])
	server_write(server_fd, leave, [])!
	assert client.dispatch_pending()! == 1
	assert !pointer.inside
	assert !pointer.pressed(wayland.btn_left)

	// A client that is done with the pointer destroys it.
	pointer.release()!
	client.flush()!
	destroyed := split_messages(server_read_available(server_fd)!.data)
	assert destroyed.len == 1
	assert get_u32_at(destroyed[0], 0) == pointer_id
	assert int(get_u32_at(destroyed[0], 4) & 0xffff) == 1 // wl_pointer.release
}

// Requests carry fixed point arguments the other way around: the client works
// with plain numbers and the wire needs 24.8. wp_viewport.set_source is the
// request of the vendored protocols that takes them.
fn test_request_arguments_encode_fixed_point() {
	mut client, server_fd := new_pair()!
	defer {
		client.close()
		os.fd_close(server_fd)
	}
	viewport_id := client.alloc_id()!
	client.register_object(viewport_id, 'wp_viewport', &viewporter.wp_viewport_desc)!
	viewport := viewporter.wp_viewport_proxy(client, viewport_id)
	viewport.set_source(1.5, -2.25, 3.0, 0.5)!
	client.flush()!
	request := server_read_available(server_fd)!
	assert request.data.len == 24 // the header and four fixed point arguments
	assert get_u32_at(request.data, 0) == viewport_id
	assert int(get_u32_at(request.data, 4) & 0xffff) == 1 // wp_viewport.set_source
	assert int(get_i32_at(request.data, 8)) == 384 // 1.5
	assert int(get_i32_at(request.data, 12)) == -576 // -2.25, rounded down
	assert int(get_i32_at(request.data, 16)) == 768 // 3.0
	assert int(get_i32_at(request.data, 20)) == 128 // 0.5
}

// --- layer shell -------------------------------------------------------------
//
// A layer surface is a role on a wl_surface: the client asks for one, the
// compositor answers with a configure event, and only after the ack and a
// commit with a buffer does the surface map. The requests carry the anchor
// bitfield and the namespace string, which is where a wrong encoder shows up.

struct LayerSurfaceState {
mut:
	configured bool
	serial     u32
	width      u32
	height     u32
	closed     bool
}

struct LayerSurfaceListener {
mut:
	state &LayerSurfaceState
}

fn (mut listener LayerSurfaceListener) configure(_ layer_shell.ZwlrLayerSurfaceV1, serial u32, width u32, height u32) {
	listener.state.configured = true
	listener.state.serial = serial
	listener.state.width = width
	listener.state.height = height
}

fn (mut listener LayerSurfaceListener) closed(_ layer_shell.ZwlrLayerSurfaceV1) {
	listener.state.closed = true
}

fn test_wlr_layer_surface_flow() {
	mut client, server_fd := new_pair()!
	defer {
		client.close()
		os.fd_close(server_fd)
	}
	// A compositor with the two globals a layer surface needs.
	compositor_global, _ := event_bytes(u32(2), 0, [
		ArgValue(u32(1)),
		ArgValue('wl_compositor'),
		ArgValue(u32(6)),
	])
	layer_shell_global, _ := event_bytes(u32(2), 0, [
		ArgValue(u32(2)),
		ArgValue('zwlr_layer_shell_v1'),
		ArgValue(u32(5)),
	])
	done, _ := event_bytes(u32(3), 0, [ArgValue(u32(1))])
	server_write(server_fd, join_bytes([compositor_global, layer_shell_global, done]), [])!

	globals := client.globals()!
	compositor := wayland.bind_wl_compositor(client, globals.find('wl_compositor')!)!
	shell := layer_shell.bind_zwlr_layer_shell_v1(client, globals.find('zwlr_layer_shell_v1')!)!
	// The registry roundtrip and the two binds are already on the wire.
	server_read_available(server_fd)!

	// --- the client creates the surface and configures the role ---
	surface := compositor.create_surface()!
	layer_surface := shell.get_layer_surface(surface, none,
		layer_shell.zwlr_layer_shell_v1_layer_top, 'wayland-test')!
	assert layer_surface.iface == 'zwlr_layer_surface_v1'
	layer_surface.set_size(0, 32)!
	layer_surface.set_anchor(layer_shell.zwlr_layer_surface_v1_anchor_top |
		layer_shell.zwlr_layer_surface_v1_anchor_left |
		layer_shell.zwlr_layer_surface_v1_anchor_right)!
	layer_surface.set_exclusive_zone(32)!
	layer_surface.set_keyboard_interactivity(layer_shell.zwlr_layer_surface_v1_keyboard_interactivity_none)!
	mut state := LayerSurfaceState{}
	mut listener := LayerSurfaceListener{
		state: &state
	}
	layer_surface.set_listener(&listener)!
	// The first commit has no buffer attached: it asks for the configure.
	surface.commit()!
	client.flush()!
	setup := split_messages(server_read_available(server_fd)!.data)
	assert setup.len == 7

	// wl_compositor.create_surface.
	assert get_u32_at(setup[0], 0) == compositor.id
	assert int(get_u32_at(setup[0], 4) & 0xffff) == 0
	assert get_u32_at(setup[0], 8) == surface.id

	// zwlr_layer_shell_v1.get_layer_surface: id, surface, null output, layer,
	// namespace. The message is 44 bytes: the namespace is "wayland-test", 13
	// bytes with the NUL, padded to 16.
	assert get_u32_at(setup[1], 0) == shell.id
	assert int(get_u32_at(setup[1], 4) & 0xffff) == 0
	assert setup[1].len == 44
	assert get_u32_at(setup[1], 8) == layer_surface.id
	assert get_u32_at(setup[1], 12) == surface.id
	assert get_u32_at(setup[1], 16) == 0 // no output: the compositor decides
	assert get_u32_at(setup[1], 20) == layer_shell.zwlr_layer_shell_v1_layer_top
	assert get_u32_at(setup[1], 24) == 13 // the length includes the NUL
	assert setup[1][28..40].bytestr() == 'wayland-test'

	// The double-buffered role state: size, anchor and exclusive zone, then the
	// keyboard interactivity. Anchor top|left|right is 1|4|8.
	assert get_u32_at(setup[2], 0) == layer_surface.id
	assert int(get_u32_at(setup[2], 4) & 0xffff) == 0 // set_size
	assert get_u32_at(setup[2], 8) == 0 // width: assigned by the compositor
	assert get_u32_at(setup[2], 12) == 32
	assert int(get_u32_at(setup[3], 4) & 0xffff) == 1 // set_anchor
	assert get_u32_at(setup[3], 8) == 13
	assert int(get_u32_at(setup[4], 4) & 0xffff) == 2 // set_exclusive_zone
	assert get_i32_at(setup[4], 8) == 32
	assert int(get_u32_at(setup[5], 4) & 0xffff) == 4 // set_keyboard_interactivity
	assert get_u32_at(setup[5], 8) == layer_shell.zwlr_layer_surface_v1_keyboard_interactivity_none
	assert get_u32_at(setup[6], 0) == surface.id
	assert int(get_u32_at(setup[6], 4) & 0xffff) == 6 // wl_surface.commit
	assert setup[6].len == 8 // no buffer yet

	// --- the compositor configures, the client acks ---
	configure, _ := event_bytes(layer_surface.id, 0, [
		ArgValue(u32(9)),
		ArgValue(u32(1280)),
		ArgValue(u32(32)),
	])
	server_write(server_fd, configure, [])!
	assert client.dispatch_pending()! == 1
	assert state.configured
	assert state.serial == 9
	assert state.width == 1280
	assert state.height == 32

	layer_surface.ack_configure(state.serial)!
	client.flush()!
	ack := split_messages(server_read_available(server_fd)!.data)
	assert ack.len == 1
	assert get_u32_at(ack[0], 0) == layer_surface.id
	assert int(get_u32_at(ack[0], 4) & 0xffff) == 6 // ack_configure
	assert get_u32_at(ack[0], 8) == 9

	// --- the compositor closes the surface, the client tears it down ---
	closed, _ := event_bytes(layer_surface.id, 1, [])
	server_write(server_fd, closed, [])!
	assert client.dispatch_pending()! == 1
	assert state.closed

	layer_surface.destroy()!
	shell.destroy()!
	surface.destroy()!
	client.flush()!
	destroyed := split_messages(server_read_available(server_fd)!.data)
	assert destroyed.len == 3
	assert get_u32_at(destroyed[0], 0) == layer_surface.id
	assert int(get_u32_at(destroyed[0], 4) & 0xffff) == 7 // layer_surface.destroy
	assert get_u32_at(destroyed[1], 0) == shell.id
	assert int(get_u32_at(destroyed[1], 4) & 0xffff) == 1 // layer_shell.destroy
	assert get_u32_at(destroyed[2], 0) == surface.id
	assert int(get_u32_at(destroyed[2], 4) & 0xffff) == 0 // surface.destroy
	assert !layer_surface.is_alive()
	assert !shell.is_alive()
	assert !surface.is_alive()
}

// --- compositor created object ids -------------------------------------------
//
// Every new_id that arrives in an event (the data offers of wl_data_device and
// wlr-data-control, the objects of tablet and input timestamp protocols) is
// allocated by the compositor from its own id space, which starts at
// 0xff000000. The object table has to hold those ids without growing to them,
// and the client must never recycle or hand them out again.

struct ServerIdState {
mut:
	mimes    []string
	selected bool
}

struct ServerIdOfferListener {
mut:
	state &ServerIdState
}

fn (mut listener ServerIdOfferListener) offer(_ data_control.ZwlrDataControlOfferV1, mime_type string) {
	listener.state.mimes << mime_type
}

struct ServerIdDeviceListener {
mut:
	state &ServerIdState
}

fn (mut listener ServerIdDeviceListener) data_offer(_ data_control.ZwlrDataControlDeviceV1, offer data_control.ZwlrDataControlOfferV1) {
	offer.set_listener(&ServerIdOfferListener{
		state: listener.state
	}) or { return }
}

fn (mut listener ServerIdDeviceListener) selection(_ data_control.ZwlrDataControlDeviceV1, _offer ?data_control.ZwlrDataControlOfferV1) {
	listener.state.selected = true
}

fn (mut listener ServerIdDeviceListener) primary_selection(_ data_control.ZwlrDataControlDeviceV1, _offer ?data_control.ZwlrDataControlOfferV1) {
}

fn (mut listener ServerIdDeviceListener) finished(_ data_control.ZwlrDataControlDeviceV1) {
}

fn test_compositor_created_object_ids() {
	mut client, server_fd := new_pair()!
	defer {
		client.close()
		os.fd_close(server_fd)
	}
	// A compositor with a seat and the data control manager, version 2.
	seat_global, _ := event_bytes(u32(2), 0, [ArgValue(u32(1)), ArgValue('wl_seat'), ArgValue(u32(9))])
	manager_global, _ := event_bytes(u32(2), 0, [
		ArgValue(u32(2)),
		ArgValue('zwlr_data_control_manager_v1'),
		ArgValue(u32(2)),
	])
	done, _ := event_bytes(u32(3), 0, [ArgValue(u32(1))])
	server_write(server_fd, join_bytes([seat_global, manager_global, done]), [])!

	globals := client.globals()!
	seat := wayland.bind_wl_seat(client, globals.find('wl_seat')!)!
	manager := data_control.bind_zwlr_data_control_manager_v1(client, globals.find('zwlr_data_control_manager_v1')!)!
	device := manager.get_data_device(seat)!
	assert seat.id == 4
	assert device.id == 6
	mut state := ServerIdState{}
	device.set_listener(&ServerIdDeviceListener{
		state: &state
	})!
	client.flush()!
	server_read_available(server_fd)!

	// The compositor introduces an offer from its own id space: data_offer
	// announces the object, the offer events on it name the MIME types, and
	// selection completes the batch.
	server_id := server_id_start
	data_offer, _ := event_bytes(device.id, 0, [ArgValue(ObjectRef{
		id: server_id
	})])
	mime, _ := event_bytes(server_id, 0, [ArgValue('text/plain;charset=utf-8')])
	selection, _ := event_bytes(device.id, 1, [ArgValue(ObjectRef{
		id: server_id
	})])
	server_write(server_fd, join_bytes([data_offer, mime, selection]), [])!
	assert client.dispatch_pending()! == 3
	assert state.selected
	assert state.mimes == ['text/plain;charset=utf-8']
	assert client.objects[server_id].iface == 'zwlr_data_control_offer_v1'

	// Destroying the compositor's offer sends the destructor to its id, and
	// the id never enters the client's free list.
	offer := data_control.zwlr_data_control_offer_v1_proxy(client, server_id)
	offer.destroy()!
	client.flush()!
	destroyed := server_read_available(server_fd)!
	assert get_u32_at(destroyed.data, 0) == server_id_start
	assert int(get_u32_at(destroyed.data, 4) & 0xffff) == 1 // zwlr_data_control_offer_v1.destroy
	assert client.free_ids.len == 0

	// libwayland servers never confirm their own ids with wl_display.delete_id,
	// but the connection refuses to recycle them even if one arrived.
	delete_id, _ := event_bytes(u32(1), 1, [ArgValue(server_id)])
	server_write(server_fd, delete_id, [])!
	assert client.dispatch_pending()! == 1
	assert client.free_ids.len == 0

	// The next id the client allocates continues its own sequence, unharmed by
	// the compositor's ids in the table.
	assert client.alloc_id()! == 7
}

// --- dropped events, interrupted sockets and partial writes -------------------

fn open_fd_count() int {
	entries := os.ls('/proc/self/fd') or { return -1 }
	return entries.len
}

fn test_opaque_interface_drops_events_and_fds() {
	mut client, server_fd := new_pair()!
	defer {
		client.close()
		os.fd_close(server_fd)
	}
	mut spare := [2]i32{}
	assert C.socketpair(int(C.AF_UNIX), int(C.SOCK_STREAM), 0, &spare[0]) == 0
	defer {
		C.close(spare[0])
		C.close(spare[1])
	}
	opaque_id := client.alloc_id()!
	client.register_object(opaque_id, 'future_protocol', &wayland.opaque_iface)!
	before := open_fd_count()
	// The event carries an unknown payload and a file descriptor. An opaque
	// object has no descriptor to decode it with, so the event and its fd must
	// be dropped without an error and without leaving the fd open or queued.
	event, fds := event_bytes(opaque_id, 0, [ArgValue(Fd{
		fd: int(spare[0])
	}), ArgValue(u32(7))])
	server_write(server_fd, event, fds)!
	assert client.dispatch_pending()! == 1
	assert client.in_fds.len == 0
	assert open_fd_count() == before
}

fn test_unknown_object_event_discards_its_fds() {
	mut client, server_fd := new_pair()!
	defer {
		client.close()
		os.fd_close(server_fd)
	}
	mut first_pair := [2]i32{}
	mut second_pair := [2]i32{}
	assert C.socketpair(int(C.AF_UNIX), int(C.SOCK_STREAM), 0, &first_pair[0]) == 0
	assert C.socketpair(int(C.AF_UNIX), int(C.SOCK_STREAM), 0, &second_pair[0]) == 0
	defer {
		C.close(first_pair[0])
		C.close(first_pair[1])
		C.close(second_pair[0])
		C.close(second_pair[1])
	}
	// An event addressed to an object the client never created carries a
	// descriptor. Dropping the event must not leave that descriptor queued.
	unknown, unknown_fds := event_bytes(u32(4242), 0, [ArgValue(Fd{
		fd: int(first_pair[0])
	})])
	server_write(server_fd, unknown, unknown_fds)!
	assert client.dispatch_pending()! == 1
	assert client.in_fds.len == 0

	// The next event with a descriptor must receive its own descriptor, not the
	// one from the dropped event.
	keyboard_id := client.alloc_id()!
	client.register_object(keyboard_id, 'wl_keyboard', &wayland.wl_keyboard_desc)!
	mut keyboard := wayland.wl_keyboard_proxy(client, keyboard_id)
	mut listener := KeymapListener{}
	keyboard.set_listener(&listener)!
	event, fds := event_bytes(keyboard_id, 0, [ArgValue(u32(1)), ArgValue(Fd{
		fd: int(second_pair[0])
	}), ArgValue(u32(4096))])
	server_write(server_fd, event, fds)!
	assert client.dispatch_pending()! == 1
	assert listener.got
	assert listener.fd > 0
	assert send_bytes(listener.fd, 'ping'.bytes(), [])! > 0
	echoed := receive_bytes(second_pair[1], 16, true)!
	assert echoed.n == 4
	assert echoed.data.bytestr() == 'ping'
	os.fd_close(listener.fd)
}

fn test_flush_keeps_only_unsent_bytes_after_partial_write() {
	mut client, server_fd := new_pair()!
	defer {
		client.close()
		os.fd_close(server_fd)
	}
	// A small send buffer and a nonblocking socket make flush write a prefix and
	// then fail, which is the partial write that used to leave the whole buffer
	// queued and duplicate the prefix on the next try.
	sndbuf := i32(4096)
	assert C.setsockopt(client.fd, int(C.SOL_SOCKET), int(C.SO_SNDBUF), voidptr(&sndbuf),
		u32(sizeof(i32))) == 0
	flags := C.fcntl(client.fd, int(C.F_GETFL), 0)
	assert C.fcntl(client.fd, int(C.F_SETFL), flags | int(C.O_NONBLOCK)) == 0
	mut payload := []u8{len: 100_000}
	for i in 0 .. payload.len {
		payload[i] = u8(i % 251)
	}
	client.out_buf = payload.clone()
	if _ := client.flush() {
		assert false, 'a full nonblocking socket must make flush fail'
	}
	assert client.out_buf.len > 0
	assert client.out_buf.len < payload.len
	mut received := []u8{}
	mut rounds := 0
	for client.out_buf.len > 0 || received.len < payload.len {
		if client.out_buf.len > 0 {
			// EAGAIN is expected while the socket buffer is full; each attempt
			// must keep only the bytes that were not written yet.
			_ := client.flush()
		}
		for {
			chunk := receive_bytes(server_fd, 65536, true)!
			if chunk.n == 0 {
				break
			}
			received << chunk.data
		}
		// Every byte the server received must be gone from out_buf: if flush
		// kept an already written prefix, the two counts would disagree.
		assert received.len == payload.len - client.out_buf.len
		rounds++
		assert rounds < 1000
	}
	assert received == payload
	assert client.out_buf.len == 0
}

const eintr_test_fd = 255

fn eintr_write_delete_id(_ int) {
	// wl_display.delete_id(42): object 1, opcode 1, size 12, argument 42.
	msg := [u8(1), 0, 0, 0, 1, 0, 12, 0, 42, 0, 0, 0]
	C.write(eintr_test_fd, voidptr(&msg[0]), 12)
}

fn eintr_drain_server(_ int) {
	mut buf := [32768]u8{}
	C.read(eintr_test_fd, voidptr(&buf[0]), u64(buf.len))
}

fn test_recv_retries_eintr() {
	mut client, server_fd := new_pair()!
	assert C.dup2(server_fd, eintr_test_fd) >= 0
	C.close(server_fd)
	defer {
		C.ualarm(0, 0)
		C.signal(14, voidptr(0))
		client.close()
		C.close(eintr_test_fd)
	}
	C.signal(14, voidptr(eintr_write_delete_id))
	C.siginterrupt(14, 1)
	// Alarm fires while recvmsg blocks; the handler writes a message, recvmsg
	// returns EINTR, and the read must be retried instead of failing.
	C.ualarm(20_000, 0)
	msg := client.next_message()!
	C.ualarm(0, 0)
	assert msg.object_id == 1
	assert msg.opcode == 1
	assert msg.arg_u32(0)! == 42
}

fn test_send_retries_eintr() {
	mut client, server_fd := new_pair()!
	assert C.dup2(server_fd, eintr_test_fd) >= 0
	C.close(server_fd)
	defer {
		C.ualarm(0, 0)
		C.signal(14, voidptr(0))
		client.close()
		C.close(eintr_test_fd)
	}
	sndbuf := i32(4096)
	assert C.setsockopt(client.fd, int(C.SOL_SOCKET), int(C.SO_SNDBUF), voidptr(&sndbuf),
		u32(sizeof(i32))) == 0
	flags := C.fcntl(client.fd, int(C.F_GETFL), 0)
	assert C.fcntl(client.fd, int(C.F_SETFL), flags | int(C.O_NONBLOCK)) == 0
	// Fill the send buffer until it reports EAGAIN.
	filler := []u8{len: 1024, init: u8(0x61)}
	for {
		if _ := send_bytes(client.fd, filler, []) {
			continue
		}
		break
	}
	assert C.fcntl(client.fd, int(C.F_SETFL), flags) == 0
	marker := []u8{len: 64, init: u8(0x62)}
	C.signal(14, voidptr(eintr_drain_server))
	C.siginterrupt(14, 1)
	// The blocking sendmsg fills the buffer and waits. The alarm handler drains
	// the server side, so a retried sendmsg succeeds after the EINTR.
	C.ualarm(20_000, 0)
	written := send_bytes(client.fd, marker, [])!
	C.ualarm(0, 0)
	assert written == marker.len
	got := receive_bytes(eintr_test_fd, marker.len, false)!
	assert got.n == marker.len
	assert got.data == marker
}

// --- wlr-output-management-v1 -------------------------------------------------

struct OutputMgmtState {
mut:
	head        output_management.ZwlrOutputHeadV1
	mode        output_management.ZwlrOutputModeV1
	serial      u32
	done        bool
	name        string
	scale       f64
	width       i32
	height      i32
	refresh     i32
	preferred   bool
	mode_active bool
	succeeded   bool
}

struct OutputMgmtManagerListener {
mut:
	state &OutputMgmtState
}

fn (mut listener OutputMgmtManagerListener) head(_proxy output_management.ZwlrOutputManagerV1, head output_management.ZwlrOutputHeadV1) {
	listener.state.head = head
	head.set_listener(&OutputMgmtHeadListener{
		state: listener.state
	}) or {}
}

fn (mut listener OutputMgmtManagerListener) done(_proxy output_management.ZwlrOutputManagerV1, serial u32) {
	listener.state.serial = serial
	listener.state.done = true
}

fn (mut listener OutputMgmtManagerListener) finished(_proxy output_management.ZwlrOutputManagerV1) {
}

struct OutputMgmtHeadListener {
mut:
	state &OutputMgmtState
}

fn (mut listener OutputMgmtHeadListener) name(_proxy output_management.ZwlrOutputHeadV1, name string) {
	listener.state.name = name
}

fn (mut listener OutputMgmtHeadListener) description(_proxy output_management.ZwlrOutputHeadV1, _description string) {
}

fn (mut listener OutputMgmtHeadListener) physical_size(_proxy output_management.ZwlrOutputHeadV1, _width i32, _height i32) {
}

fn (mut listener OutputMgmtHeadListener) mode(_proxy output_management.ZwlrOutputHeadV1, mode output_management.ZwlrOutputModeV1) {
	listener.state.mode = mode
	mode.set_listener(&OutputMgmtModeListener{
		state: listener.state
	}) or {}
}

fn (mut listener OutputMgmtHeadListener) enabled(_proxy output_management.ZwlrOutputHeadV1, _enabled i32) {
}

fn (mut listener OutputMgmtHeadListener) current_mode(_proxy output_management.ZwlrOutputHeadV1, mode output_management.ZwlrOutputModeV1) {
	listener.state.mode_active = mode.id == listener.state.mode.id
}

fn (mut listener OutputMgmtHeadListener) position(_proxy output_management.ZwlrOutputHeadV1, _x i32, _y i32) {
}

fn (mut listener OutputMgmtHeadListener) transform(_proxy output_management.ZwlrOutputHeadV1, _transform i32) {
}

fn (mut listener OutputMgmtHeadListener) scale(_proxy output_management.ZwlrOutputHeadV1, scale f64) {
	listener.state.scale = scale
}

fn (mut listener OutputMgmtHeadListener) finished(_proxy output_management.ZwlrOutputHeadV1) {
}

fn (mut listener OutputMgmtHeadListener) make(_proxy output_management.ZwlrOutputHeadV1, _make string) {
}

fn (mut listener OutputMgmtHeadListener) model(_proxy output_management.ZwlrOutputHeadV1, _model string) {
}

fn (mut listener OutputMgmtHeadListener) serial_number(_proxy output_management.ZwlrOutputHeadV1, _serial_number string) {
}

fn (mut listener OutputMgmtHeadListener) adaptive_sync(_proxy output_management.ZwlrOutputHeadV1, _state u32) {
}

struct OutputMgmtModeListener {
mut:
	state &OutputMgmtState
}

fn (mut listener OutputMgmtModeListener) size(_proxy output_management.ZwlrOutputModeV1, width i32, height i32) {
	listener.state.width = width
	listener.state.height = height
}

fn (mut listener OutputMgmtModeListener) refresh(_proxy output_management.ZwlrOutputModeV1, refresh i32) {
	listener.state.refresh = refresh
}

fn (mut listener OutputMgmtModeListener) preferred(_proxy output_management.ZwlrOutputModeV1) {
	listener.state.preferred = true
}

fn (mut listener OutputMgmtModeListener) finished(_proxy output_management.ZwlrOutputModeV1) {
}

struct OutputMgmtConfigListener {
mut:
	succeeded bool
}

fn (mut listener OutputMgmtConfigListener) succeeded(_proxy output_management.ZwlrOutputConfigurationV1) {
	listener.succeeded = true
}

fn (mut listener OutputMgmtConfigListener) failed(_proxy output_management.ZwlrOutputConfigurationV1) {
}

fn (mut listener OutputMgmtConfigListener) cancelled(_proxy output_management.ZwlrOutputConfigurationV1) {
}

fn test_wlr_output_management_flow() {
	mut client, server_fd := new_pair()!
	defer {
		client.close()
		os.fd_close(server_fd)
	}
	manager_global, _ := event_bytes(u32(2), 0, [
		ArgValue(u32(1)),
		ArgValue('zwlr_output_manager_v1'),
		ArgValue(u32(4)),
	])
	done, _ := event_bytes(u32(3), 0, [ArgValue(u32(1))])
	server_write(server_fd, join_bytes([manager_global, done]), [])!
	globals := client.globals()!
	manager := output_management.bind_zwlr_output_manager_v1(client, globals.find('zwlr_output_manager_v1')!)!
	server_read_available(server_fd)!

	mut state := OutputMgmtState{}
	manager.set_listener(&OutputMgmtManagerListener{
		state: &state
	})!

	// The compositor creates the head and mode objects from its own id space
	// and describes them until manager.done closes the batch.
	head_id := server_id_start
	mode_id := server_id_start + 1
	manager_head, _ := event_bytes(manager.id, 0, [ArgValue(ObjectRef{
		id: head_id
	})])
	head_name, _ := event_bytes(head_id, 0, [ArgValue('DP-1')])
	head_mode, _ := event_bytes(head_id, 3, [ArgValue(ObjectRef{
		id: mode_id
	})])
	mode_size, _ := event_bytes(mode_id, 0, [ArgValue(i32(2560)), ArgValue(i32(1440))])
	mode_refresh, _ := event_bytes(mode_id, 1, [ArgValue(i32(60000))])
	mode_preferred, _ := event_bytes(mode_id, 2, [])
	head_enabled, _ := event_bytes(head_id, 4, [ArgValue(i32(1))])
	head_current_mode, _ := event_bytes(head_id, 5, [ArgValue(ObjectRef{
		id: mode_id
	})])
	head_position, _ := event_bytes(head_id, 6, [ArgValue(i32(0)), ArgValue(i32(0))])
	head_transform, _ := event_bytes(head_id, 7, [ArgValue(i32(0))])
	head_scale, _ := event_bytes(head_id, 8, [ArgValue(Fixed.new(1.5))])
	manager_done, _ := event_bytes(manager.id, 1, [ArgValue(u32(7))])
	server_write(server_fd, join_bytes([manager_head, head_name, head_mode, mode_size, mode_refresh,
		mode_preferred, head_enabled, head_current_mode, head_position, head_transform, head_scale,
		manager_done]), [])!
	assert client.dispatch_pending()! == 12
	assert state.done
	assert state.serial == 7
	assert state.head.id == head_id
	assert state.name == 'DP-1'
	assert state.scale == 1.5
	assert state.mode.id == mode_id
	assert state.width == 2560
	assert state.height == 1440
	assert state.refresh == 60000
	assert state.preferred
	assert state.mode_active

	// Create a configuration from the serial, enable the head, set its mode,
	// position and scale, then apply it.
	config := manager.create_configuration(state.serial)!
	mut config_listener := OutputMgmtConfigListener{}
	config.set_listener(&config_listener)!
	config_head := config.enable_head(state.head)!
	config_head.set_mode(state.mode)!
	config_head.set_position(100, 200)!
	config_head.set_scale(2.0)!
	config.apply()!
	client.flush()!
	sent := split_messages(server_read_available(server_fd)!.data)
	assert sent.len == 6
	assert get_u32_at(sent[0], 0) == manager.id
	assert int(get_u32_at(sent[0], 4) & 0xffff) == 0 // create_configuration
	assert get_u32_at(sent[0], 8) == config.id
	assert get_u32_at(sent[0], 12) == 7 // serial
	assert get_u32_at(sent[1], 0) == config.id
	assert int(get_u32_at(sent[1], 4) & 0xffff) == 0 // enable_head
	assert get_u32_at(sent[1], 12) == head_id
	assert get_u32_at(sent[2], 0) == config_head.id
	assert int(get_u32_at(sent[2], 4) & 0xffff) == 0 // set_mode
	assert get_u32_at(sent[2], 8) == mode_id
	assert int(get_u32_at(sent[3], 4) & 0xffff) == 2 // set_position
	assert get_i32_at(sent[3], 8) == 100
	assert get_i32_at(sent[3], 12) == 200
	assert int(get_u32_at(sent[4], 4) & 0xffff) == 4 // set_scale
	assert get_i32_at(sent[4], 8) == 512 // 2.0 in 24.8 fixed point
	assert get_u32_at(sent[5], 0) == config.id
	assert int(get_u32_at(sent[5], 4) & 0xffff) == 2 // apply

	applied, _ := event_bytes(config.id, 0, [])
	server_write(server_fd, applied, [])!
	assert client.dispatch_pending()! == 1
	assert config_listener.succeeded
	config.destroy()!
	assert !config.is_alive()
}

// --- wlr-foreign-toplevel-management-v1 ---------------------------------------

struct ForeignToplevelState {
mut:
	handle     foreign_toplevel.ZwlrForeignToplevelHandleV1
	title      string
	app_id     string
	states     []u8
	done       bool
	parent_set bool
	parent_id  u32
}

struct ForeignToplevelManagerListener {
mut:
	state &ForeignToplevelState
}

fn (mut listener ForeignToplevelManagerListener) toplevel(_proxy foreign_toplevel.ZwlrForeignToplevelManagerV1, handle foreign_toplevel.ZwlrForeignToplevelHandleV1) {
	listener.state.handle = handle
	handle.set_listener(&ForeignToplevelHandleListener{
		state: listener.state
	}) or {}
}

fn (mut listener ForeignToplevelManagerListener) finished(_proxy foreign_toplevel.ZwlrForeignToplevelManagerV1) {
}

struct ForeignToplevelHandleListener {
mut:
	state &ForeignToplevelState
}

fn (mut listener ForeignToplevelHandleListener) title(_proxy foreign_toplevel.ZwlrForeignToplevelHandleV1, title string) {
	listener.state.title = title
}

fn (mut listener ForeignToplevelHandleListener) app_id(_proxy foreign_toplevel.ZwlrForeignToplevelHandleV1, app_id string) {
	listener.state.app_id = app_id
}

fn (mut listener ForeignToplevelHandleListener) output_enter(_proxy foreign_toplevel.ZwlrForeignToplevelHandleV1, _output wayland.WlOutput) {
}

fn (mut listener ForeignToplevelHandleListener) output_leave(_proxy foreign_toplevel.ZwlrForeignToplevelHandleV1, _output wayland.WlOutput) {
}

fn (mut listener ForeignToplevelHandleListener) state(_proxy foreign_toplevel.ZwlrForeignToplevelHandleV1, state []u8) {
	listener.state.states = state
}

fn (mut listener ForeignToplevelHandleListener) done(_proxy foreign_toplevel.ZwlrForeignToplevelHandleV1) {
	listener.state.done = true
}

fn (mut listener ForeignToplevelHandleListener) closed(_proxy foreign_toplevel.ZwlrForeignToplevelHandleV1) {
}

fn (mut listener ForeignToplevelHandleListener) parent(_proxy foreign_toplevel.ZwlrForeignToplevelHandleV1, parent ?foreign_toplevel.ZwlrForeignToplevelHandleV1) {
	listener.state.parent_set = true
	if value := parent {
		listener.state.parent_id = value.id
	}
}

fn test_wlr_foreign_toplevel_management_flow() {
	mut client, server_fd := new_pair()!
	defer {
		client.close()
		os.fd_close(server_fd)
	}
	manager_global, _ := event_bytes(u32(2), 0, [
		ArgValue(u32(1)),
		ArgValue('zwlr_foreign_toplevel_manager_v1'),
		ArgValue(u32(3)),
	])
	done, _ := event_bytes(u32(3), 0, [ArgValue(u32(1))])
	server_write(server_fd, join_bytes([manager_global, done]), [])!
	globals := client.globals()!
	manager := foreign_toplevel.bind_zwlr_foreign_toplevel_manager_v1(client,
		globals.find('zwlr_foreign_toplevel_manager_v1')!)!
	server_read_available(server_fd)!

	mut state := ForeignToplevelState{}
	manager.set_listener(&ForeignToplevelManagerListener{
		state: &state
	})!

	handle_id := server_id_start
	toplevel_event, _ := event_bytes(manager.id, 0, [ArgValue(ObjectRef{
		id: handle_id
	})])
	title_event, _ := event_bytes(handle_id, 0, [ArgValue('Terminal')])
	app_id_event, _ := event_bytes(handle_id, 1, [ArgValue('foot')])
	state_event, _ := event_bytes(handle_id, 4, [ArgValue([u8(0), 0, 0, 0, 2, 0, 0, 0])])
	done_event, _ := event_bytes(handle_id, 5, [])
	parent_event, _ := event_bytes(handle_id, 7, [ArgValue(ObjectRef{
		id: u32(0)
	})])
	server_write(server_fd, join_bytes([toplevel_event, title_event, app_id_event, state_event,
		done_event, parent_event]), [])!
	assert client.dispatch_pending()! == 6
	assert state.handle.id == handle_id
	assert state.title == 'Terminal'
	assert state.app_id == 'foot'
	assert state.states == [u8(0), 0, 0, 0, 2, 0, 0, 0]
	assert state.done
	assert state.parent_set
	assert state.parent_id == 0 // a null parent, not an error

	// The control side: activate on a seat, fullscreen on an output, ask the
	// window to close, then destroy the handle.
	seat_id := client.alloc_id()!
	client.register_object(seat_id, 'wl_seat', &wayland.wl_seat_desc)!
	seat := wayland.wl_seat_proxy(client, seat_id)
	output_id := client.alloc_id()!
	client.register_object(output_id, 'wl_output', &wayland.wl_output_desc)!
	output := wayland.wl_output_proxy(client, output_id)
	state.handle.activate(seat)!
	state.handle.set_fullscreen(output)!
	state.handle.close()!
	state.handle.destroy()!
	client.flush()!
	sent := split_messages(server_read_available(server_fd)!.data)
	assert sent.len == 4
	assert get_u32_at(sent[0], 0) == handle_id
	assert int(get_u32_at(sent[0], 4) & 0xffff) == 4 // activate
	assert get_u32_at(sent[0], 8) == seat_id
	assert int(get_u32_at(sent[1], 4) & 0xffff) == 8 // set_fullscreen
	assert get_u32_at(sent[1], 8) == output_id
	assert int(get_u32_at(sent[2], 4) & 0xffff) == 5 // close
	assert int(get_u32_at(sent[3], 4) & 0xffff) == 7 // destroy
	assert !state.handle.is_alive()
}
