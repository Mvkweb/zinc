//! xdg-shell wire tables, hand-written from proto/xdg-shell.xml.
//! Replaces wayland-scanner output: wl_interface/wl_message descriptors for
//! xdg_wm_base, xdg_surface, xdg_toplevel plus request opcode constants.
//! Core interfaces (registry/compositor/shm/surface/...) are extern symbols
//! from libwayland-client; only xdg tables live here.

const c = @import("c");

extern const wl_registry_interface: c.wl_interface;
extern const wl_compositor_interface: c.wl_interface;
extern const wl_shm_interface: c.wl_interface;
extern const wl_shm_pool_interface: c.wl_interface;
extern const wl_surface_interface: c.wl_interface;
extern const wl_buffer_interface: c.wl_interface;
extern const wl_callback_interface: c.wl_interface;
extern const wl_seat_interface: c.wl_interface;
extern const wl_keyboard_interface: c.wl_interface;
extern const wl_pointer_interface: c.wl_interface;
extern const wl_data_device_manager_interface: c.wl_interface;
extern const wl_data_device_interface: c.wl_interface;
extern const wl_data_source_interface: c.wl_interface;
extern const wl_region_interface: c.wl_interface;
extern const wl_subcompositor_interface: c.wl_interface;
extern const wl_subsurface_interface: c.wl_interface;
extern const wl_output_interface: c.wl_interface;

pub const core = struct {
    pub const registry: *const c.wl_interface = &wl_registry_interface;
    pub const compositor: *const c.wl_interface = &wl_compositor_interface;
    pub const shm: *const c.wl_interface = &wl_shm_interface;
    pub const shm_pool: *const c.wl_interface = &wl_shm_pool_interface;
    pub const surface: *const c.wl_interface = &wl_surface_interface;
    pub const buffer: *const c.wl_interface = &wl_buffer_interface;
    pub const callback: *const c.wl_interface = &wl_callback_interface;
    pub const seat: *const c.wl_interface = &wl_seat_interface;
    pub const keyboard: *const c.wl_interface = &wl_keyboard_interface;
    pub const pointer: *const c.wl_interface = &wl_pointer_interface;
    pub const data_device_manager: *const c.wl_interface = &wl_data_device_manager_interface;
    pub const data_device: *const c.wl_interface = &wl_data_device_interface;
    pub const data_source: *const c.wl_interface = &wl_data_source_interface;
    pub const region: *const c.wl_interface = &wl_region_interface;
    pub const subcompositor: *const c.wl_interface = &wl_subcompositor_interface;
    pub const subsurface: *const c.wl_interface = &wl_subsurface_interface;
    pub const output: *const c.wl_interface = &wl_output_interface;

    // Core request opcodes (stable ABI).
    pub const DISPLAY_SYNC: u32 = 0;
    pub const DISPLAY_GET_REGISTRY: u32 = 1;
    pub const REGISTRY_BIND: u32 = 0;
    pub const COMPOSITOR_CREATE_SURFACE: u32 = 0;
    pub const COMPOSITOR_CREATE_REGION: u32 = 1;
    pub const REGION_DESTROY: u32 = 0;
    pub const OUTPUT_RELEASE: u32 = 0;
    pub const SHM_CREATE_POOL: u32 = 0;
    pub const POOL_CREATE_BUFFER: u32 = 0;
    pub const POOL_DESTROY: u32 = 1;
    pub const SURFACE_DESTROY: u32 = 0;
    pub const SURFACE_ATTACH: u32 = 1;
    pub const SURFACE_FRAME: u32 = 3;
    pub const SURFACE_SET_OPAQUE_REGION: u32 = 4;
    pub const SURFACE_SET_INPUT_REGION: u32 = 5;
    pub const SURFACE_COMMIT: u32 = 6;
    pub const SURFACE_SET_BUFFER_SCALE: u32 = 8;
    pub const SURFACE_DAMAGE_BUFFER: u32 = 9;
    pub const SUBCOMPOSITOR_DESTROY: u32 = 0;
    pub const SUBCOMPOSITOR_GET_SUBSURFACE: u32 = 1;
    pub const SUBSURFACE_DESTROY: u32 = 0;
    pub const SUBSURFACE_SET_POSITION: u32 = 1;
    pub const SUBSURFACE_PLACE_ABOVE: u32 = 2;
    pub const SUBSURFACE_PLACE_BELOW: u32 = 3;
    pub const SUBSURFACE_SET_SYNC: u32 = 4;
    pub const SUBSURFACE_SET_DESYNC: u32 = 5;
    pub const SEAT_GET_KEYBOARD: u32 = 1;
    pub const SEAT_GET_POINTER: u32 = 0;
    pub const KEYBOARD_RELEASE: u32 = 0;
    pub const POINTER_RELEASE: u32 = 1;

    // wl_data_device_manager (stable ABI; we bind v3 max).
    // NOTE: document order, not alphabetical — create comes first.
    pub const DDM_CREATE_DATA_SOURCE: u32 = 0;
    pub const DDM_GET_DATA_DEVICE: u32 = 1;
    // wl_data_device.
    pub const DEVICE_SET_SELECTION: u32 = 1;
    pub const DEVICE_RELEASE: u32 = 2;
    // wl_data_source.
    pub const SOURCE_OFFER: u32 = 0;
    pub const SOURCE_DESTROY: u32 = 1;
    // wl_data_offer.
    pub const OFFER_ACCEPT: u32 = 0;
    pub const OFFER_RECEIVE: u32 = 1;
    pub const OFFER_DESTROY: u32 = 2;
    pub const OFFER_FINISH: u32 = 3;
    pub const OFFER_SET_ACTIONS: u32 = 4;

    pub const DND_ACTION_NONE: u32 = 0;
    pub const DND_ACTION_COPY: u32 = 1;
    pub const DND_ACTION_MOVE: u32 = 2;
    pub const DND_ACTION_ASK: u32 = 4;

    pub const SHM_FORMAT_ARGB8888: u32 = 0;
    pub const SHM_FORMAT_XRGB8888: u32 = 1;
};

/// Protocol-level proxy objects. Opaque: only addresses cross FFI.
pub const Compositor = opaque {};
pub const Shm = opaque {};
pub const ShmPool = opaque {};
pub const Surface = opaque {};
pub const Buffer = opaque {};
pub const Callback = opaque {};
pub const Seat = opaque {};
pub const Keyboard = opaque {};
pub const Pointer = opaque {};
pub const DataDeviceManager = opaque {};
pub const DataDevice = opaque {};
pub const DataSource = opaque {};
pub const DataOffer = opaque {};
pub const WmBase = opaque {};
pub const XdgSurface = opaque {};
pub const XdgToplevel = opaque {};
pub const CursorShapeManager = opaque {};
pub const CursorShapeDevice = opaque {};
pub const PrimarySelectionDeviceManager = opaque {};
pub const PrimarySelectionDevice = opaque {};
pub const PrimarySelectionOffer = opaque {};
pub const PrimarySelectionSource = opaque {};
pub const Region = opaque {};
pub const Subcompositor = opaque {};
pub const Subsurface = opaque {};
pub const LinuxDmabuf = opaque {};
pub const LinuxBufferParams = opaque {};
pub const LinuxDmabufFeedback = opaque {};
pub const Output = opaque {};
pub const Viewporter = opaque {};
pub const Viewport = opaque {};
pub const FractionalScaleManager = opaque {};
pub const FractionalScale = opaque {};

/// wl_array mirror (wayland-util). Only size/data are read.
pub const Array = extern struct {
    size: usize,
    alloc: usize,
    data: ?*anyopaque,
};

// ---------------------------------------------------------------------------
// xdg_wm_base (opcodes: destroy=0, create_positioner=1, get_xdg_surface=2, pong=3)
// ---------------------------------------------------------------------------

pub const wm_base = struct {
    pub const version: c_int = 7;
    pub const GET_XDG_SURFACE: u32 = 2;
    pub const PONG: u32 = 3;

    var types_get_xdg_surface = [_]?*const c.wl_interface{ null, null };
    var methods = [_]c.wl_message{
        .{ .name = "destroy", .signature = "", .types = null },
        .{ .name = "create_positioner", .signature = "n", .types = null },
        .{ .name = "get_xdg_surface", .signature = "no", .types = &types_get_xdg_surface },
        .{ .name = "pong", .signature = "u", .types = null },
    };
    var types_ping = [_]?*const c.wl_interface{null};
    var events = [_]c.wl_message{
        .{ .name = "ping", .signature = "u", .types = &types_ping },
    };

    pub var interface: c.wl_interface = .{
        .name = "xdg_wm_base",
        .version = version,
        .method_count = 4,
        .methods = &methods,
        .event_count = 1,
        .events = &events,
    };

    pub fn link(surface_iface: *const c.wl_interface) void {
        types_get_xdg_surface[0] = @ptrCast(&xdg_surface.interface);
        types_get_xdg_surface[1] = surface_iface;
    }
};

// ---------------------------------------------------------------------------
// xdg_surface (opcodes: destroy=0, get_toplevel=1, get_popup=2,
//              set_window_geometry=3, ack_configure=4)
// ---------------------------------------------------------------------------

pub const xdg_surface = struct {
    pub const version: c_int = 7;
    pub const GET_TOPLEVEL: u32 = 1;
    pub const SET_WINDOW_GEOMETRY: u32 = 3;
    pub const ACK_CONFIGURE: u32 = 4;

    var types_get_toplevel = [_]?*const c.wl_interface{null};
    var methods = [_]c.wl_message{
        .{ .name = "destroy", .signature = "", .types = null },
        .{ .name = "get_toplevel", .signature = "n", .types = &types_get_toplevel },
        .{ .name = "get_popup", .signature = "n?oo", .types = null },
        .{ .name = "set_window_geometry", .signature = "iiii", .types = null },
        .{ .name = "ack_configure", .signature = "u", .types = null },
    };
    var types_configure = [_]?*const c.wl_interface{null};
    var events = [_]c.wl_message{
        .{ .name = "configure", .signature = "u", .types = &types_configure },
    };

    pub var interface: c.wl_interface = .{
        .name = "xdg_surface",
        .version = version,
        .method_count = 5,
        .methods = &methods,
        .event_count = 1,
        .events = &events,
    };

    pub fn link(toplevel_iface: *const c.wl_interface) void {
        types_get_toplevel[0] = toplevel_iface;
    }
};

// ---------------------------------------------------------------------------
// xdg_toplevel (selected opcodes: set_title=2, set_app_id=3, ...)
// ---------------------------------------------------------------------------

pub const xdg_toplevel = struct {
    pub const version: c_int = 7;
    pub const SET_TITLE: u32 = 2;
    pub const SET_APP_ID: u32 = 3;
    pub const SHOW_WINDOW_MENU: u32 = 4;
    pub const MOVE: u32 = 5;
    pub const SET_MIN_SIZE: u32 = 8;
    pub const SET_MAXIMIZED: u32 = 9;
    pub const UNSET_MAXIMIZED: u32 = 10;
    pub const SET_FULLSCREEN: u32 = 11;
    pub const UNSET_FULLSCREEN: u32 = 12;
    pub const SET_MINIMIZED: u32 = 13;

    var methods = [_]c.wl_message{
        .{ .name = "destroy", .signature = "", .types = null },
        .{ .name = "set_parent", .signature = "?o", .types = null },
        .{ .name = "set_title", .signature = "s", .types = null },
        .{ .name = "set_app_id", .signature = "s", .types = null },
        .{ .name = "show_window_menu", .signature = "ouii", .types = null },
        .{ .name = "move", .signature = "ou", .types = null },
        .{ .name = "resize", .signature = "ouu", .types = null },
        .{ .name = "set_max_size", .signature = "ii", .types = null },
        .{ .name = "set_min_size", .signature = "ii", .types = null },
        .{ .name = "set_maximized", .signature = "", .types = null },
        .{ .name = "unset_maximized", .signature = "", .types = null },
        .{ .name = "set_fullscreen", .signature = "?o", .types = null },
        .{ .name = "unset_fullscreen", .signature = "", .types = null },
        .{ .name = "set_minimized", .signature = "", .types = null },
    };
    var types_configure = [_]?*const c.wl_interface{ null, null, null };
    var events = [_]c.wl_message{
        .{ .name = "configure", .signature = "iia", .types = &types_configure },
        .{ .name = "close", .signature = "", .types = null },
        .{ .name = "configure_bounds", .signature = "ii", .types = null },
        .{ .name = "wm_capabilities", .signature = "a", .types = null },
    };

    pub var interface: c.wl_interface = .{
        .name = "xdg_toplevel",
        .version = version,
        .method_count = 14,
        .methods = &methods,
        .event_count = 4,
        .events = &events,
    };
};

/// Cross-link xdg tables (must run before any marshal using them).
pub fn linkAll() void {
    xdg_surface.link(&xdg_toplevel.interface);
    wm_base.link(core.surface);
    cursor_shape.link(core.pointer);
    text_input.link(core.seat, core.surface);
    decoration.link(&xdg_toplevel.interface);
    primary_selection.link(core.seat);
    linux_dmabuf.link(core.surface, core.buffer);
    viewporter.link(core.surface);
    fractional_scale.link(core.surface);
}

// ---------------------------------------------------------------------------
// wp_viewporter / wp_viewport (stable viewporter.xml, version 1).
// manager requests: destroy=0, get_viewport=1 ("no")
// viewport requests: destroy=0, set_source=1 ("ffff"), set_destination=2 ("ii")
// ---------------------------------------------------------------------------

pub const viewporter = struct {
    pub const version: c_int = 1;
    pub const DESTROY: u32 = 0;
    pub const GET_VIEWPORT: u32 = 1;
    pub const VIEWPORT_DESTROY: u32 = 0;
    pub const VIEWPORT_SET_SOURCE: u32 = 1;
    pub const VIEWPORT_SET_DESTINATION: u32 = 2;

    var types_get_viewport = [_]?*const c.wl_interface{ null, null };
    var manager_methods = [_]c.wl_message{
        .{ .name = "destroy", .signature = "", .types = null },
        .{ .name = "get_viewport", .signature = "no", .types = &types_get_viewport },
    };
    pub var manager_interface: c.wl_interface = .{
        .name = "wp_viewporter",
        .version = version,
        .method_count = 2,
        .methods = &manager_methods,
        .event_count = 0,
        .events = null,
    };

    var viewport_methods = [_]c.wl_message{
        .{ .name = "destroy", .signature = "", .types = null },
        .{ .name = "set_source", .signature = "ffff", .types = null },
        .{ .name = "set_destination", .signature = "ii", .types = null },
    };
    pub var viewport_interface: c.wl_interface = .{
        .name = "wp_viewport",
        .version = version,
        .method_count = 3,
        .methods = &viewport_methods,
        .event_count = 0,
        .events = null,
    };

    pub fn link(surface_iface: *const c.wl_interface) void {
        types_get_viewport[0] = @ptrCast(&viewport_interface);
        types_get_viewport[1] = @ptrCast(surface_iface);
    }
};

// ---------------------------------------------------------------------------
// wp_fractional_scale_manager_v1 / wp_fractional_scale_v1
// (fractional-scale-v1.xml, version 1).
// manager requests: destroy=0, get_fractional_scale=1 ("no")
// scale requests: destroy=0
// scale events: preferred_scale=0 ("u") — scale in 1/120ths
// ---------------------------------------------------------------------------

pub const fractional_scale = struct {
    pub const version: c_int = 1;
    pub const MANAGER_DESTROY: u32 = 0;
    pub const MANAGER_GET_FRACTIONAL_SCALE: u32 = 1;
    pub const SCALE_DESTROY: u32 = 0;
    pub const EVENT_PREFERRED_SCALE: u32 = 0;

    var types_get_fractional_scale = [_]?*const c.wl_interface{ null, null };
    var manager_methods = [_]c.wl_message{
        .{ .name = "destroy", .signature = "", .types = null },
        .{ .name = "get_fractional_scale", .signature = "no", .types = &types_get_fractional_scale },
    };
    pub var manager_interface: c.wl_interface = .{
        .name = "wp_fractional_scale_manager_v1",
        .version = version,
        .method_count = 2,
        .methods = &manager_methods,
        .event_count = 0,
        .events = null,
    };

    var scale_methods = [_]c.wl_message{
        .{ .name = "destroy", .signature = "", .types = null },
    };
    var scale_events = [_]c.wl_message{
        .{ .name = "preferred_scale", .signature = "u", .types = null },
    };
    pub var scale_interface: c.wl_interface = .{
        .name = "wp_fractional_scale_v1",
        .version = version,
        .method_count = 1,
        .methods = &scale_methods,
        .event_count = 1,
        .events = &scale_events,
    };

    pub fn link(surface_iface: *const c.wl_interface) void {
        types_get_fractional_scale[0] = @ptrCast(&scale_interface);
        types_get_fractional_scale[1] = @ptrCast(surface_iface);
    }
};

/// Shared buffer-scale / wp_viewport state for a wl_surface (main window
/// surface and Indium GPU subsurfaces).
pub const SurfaceScaler = struct {
    viewport: ?*Viewport = null,
    sent_scale: i32 = 0,
    sent_vp_w: i32 = -1,
    sent_vp_h: i32 = -1,

    pub fn attach(self: *SurfaceScaler, vp_mgr: ?*Viewporter, surf: *Surface) void {
        if (self.viewport != null) return;
        const mgr = vp_mgr orelse return;
        self.viewport = @ptrCast(c.wl_proxy_marshal_constructor(
            @ptrCast(mgr),
            viewporter.GET_VIEWPORT,
            &viewporter.viewport_interface,
            @as(?*anyopaque, null),
            surf,
        ));
    }

    pub fn apply(
        self: *SurfaceScaler,
        surf: *Surface,
        compositor_v: u32,
        fractional_active: bool,
        int_scale: i32,
        logical_w: i32,
        logical_h: i32,
    ) void {
        if (fractional_active and self.viewport != null and logical_w > 0 and logical_h > 0) {
            if (compositor_v >= 3 and self.sent_scale != 1) {
                c.wl_proxy_marshal(@ptrCast(surf), core.SURFACE_SET_BUFFER_SCALE, @as(i32, 1));
                self.sent_scale = 1;
            }
            if (self.sent_vp_w != logical_w or self.sent_vp_h != logical_h) {
                c.wl_proxy_marshal(@ptrCast(self.viewport.?), viewporter.VIEWPORT_SET_DESTINATION, logical_w, logical_h);
                self.sent_vp_w = logical_w;
                self.sent_vp_h = logical_h;
            }
            return;
        }
        if (self.viewport) |vp| {
            if (self.sent_vp_w != -1 or self.sent_vp_h != -1) {
                c.wl_proxy_marshal(@ptrCast(vp), viewporter.VIEWPORT_SET_DESTINATION, @as(i32, -1), @as(i32, -1));
                self.sent_vp_w = -1;
                self.sent_vp_h = -1;
            }
        }
        if (compositor_v >= 3 and self.sent_scale != int_scale) {
            c.wl_proxy_marshal(@ptrCast(surf), core.SURFACE_SET_BUFFER_SCALE, int_scale);
            self.sent_scale = int_scale;
        }
    }

    pub fn deinit(self: *SurfaceScaler) void {
        if (self.viewport) |vp| {
            c.wl_proxy_marshal(@ptrCast(vp), viewporter.VIEWPORT_DESTROY);
            c.wl_proxy_destroy(@ptrCast(vp));
            self.viewport = null;
        }
        self.sent_scale = 0;
        self.sent_vp_w = -1;
        self.sent_vp_h = -1;
    }
};

// ---------------------------------------------------------------------------
// zxdg_decoration_manager_v1 / zxdg_toplevel_decoration_v1 (xdg-decoration-unstable-v1,
// version 1; server-side decorations).
// manager requests: destroy=0, get_toplevel_decoration=1 ("no")
// toplevel_decoration requests: destroy=0, set_mode=1 ("u"), unset_mode=2 ("")
// toplevel_decoration events: configure=0 ("u")
// ---------------------------------------------------------------------------

pub const decoration = struct {
    pub const version: c_int = 1;
    pub const MANAGER_DESTROY: u32 = 0;
    pub const MANAGER_GET_TOPLEVEL_DECORATION: u32 = 1;
    pub const TOPLEVEL_DECORATION_DESTROY: u32 = 0;
    pub const TOPLEVEL_DECORATION_SET_MODE: u32 = 1;
    pub const TOPLEVEL_DECORATION_UNSET_MODE: u32 = 2;

    pub const MODE_CLIENT_SIDE: u32 = 1;
    pub const MODE_SERVER_SIDE: u32 = 2;

    var types_get_toplevel = [_]?*const c.wl_interface{ null, null };
    var manager_methods = [_]c.wl_message{
        .{ .name = "destroy", .signature = "", .types = null },
        .{ .name = "get_toplevel_decoration", .signature = "no", .types = &types_get_toplevel },
    };
    pub var manager_interface: c.wl_interface = .{
        .name = "zxdg_decoration_manager_v1",
        .version = version,
        .method_count = 2,
        .methods = &manager_methods,
        .event_count = 0,
        .events = null,
    };

    var toplevel_methods = [_]c.wl_message{
        .{ .name = "destroy", .signature = "", .types = null },
        .{ .name = "set_mode", .signature = "u", .types = null },
        .{ .name = "unset_mode", .signature = "", .types = null },
    };
    var toplevel_events = [_]c.wl_message{
        .{ .name = "configure", .signature = "u", .types = null },
    };
    pub var toplevel_interface: c.wl_interface = .{
        .name = "zxdg_toplevel_decoration_v1",
        .version = version,
        .method_count = 3,
        .methods = &toplevel_methods,
        .event_count = 1,
        .events = &toplevel_events,
    };

    pub fn link(toplevel_iface: *const c.wl_interface) void {
        types_get_toplevel[0] = @ptrCast(&toplevel_interface);
        types_get_toplevel[1] = toplevel_iface;
    }
};

// ---------------------------------------------------------------------------
// wp_cursor_shape_manager_v1 (cursor-shape-v1, version 1; server-side
// cursors without theme images).
// manager requests: destroy=0, get_pointer=1 ("no"), get_tablet_tool_v2=2
// device requests: destroy=0, set_shape=1 ("uu")
// ---------------------------------------------------------------------------

pub const cursor_shape = struct {
    pub const version: c_int = 1;
    pub const MANAGER_GET_POINTER: u32 = 1;
    pub const DEVICE_DESTROY: u32 = 0;
    pub const DEVICE_SET_SHAPE: u32 = 1;
    pub const SHAPE_DEFAULT: u32 = 1;
    pub const SHAPE_POINTER: u32 = 4;
    pub const SHAPE_TEXT: u32 = 9;
    pub const SHAPE_GRAB: u32 = 16;
    pub const SHAPE_GRABBING: u32 = 17;

    var types_get_pointer = [_]?*const c.wl_interface{ null, null };
    var manager_methods = [_]c.wl_message{
        .{ .name = "destroy", .signature = "", .types = null },
        .{ .name = "get_pointer", .signature = "no", .types = &types_get_pointer },
        .{ .name = "get_tablet_tool_v2", .signature = "no", .types = null },
    };
    pub var manager_interface: c.wl_interface = .{
        .name = "wp_cursor_shape_manager_v1",
        .version = version,
        .method_count = 3,
        .methods = &manager_methods,
        .event_count = 0,
        .events = null,
    };
    var device_methods = [_]c.wl_message{
        .{ .name = "destroy", .signature = "", .types = null },
        .{ .name = "set_shape", .signature = "uu", .types = null },
    };
    pub var device_interface: c.wl_interface = .{
        .name = "wp_cursor_shape_device_v1",
        .version = version,
        .method_count = 2,
        .methods = &device_methods,
        .event_count = 0,
        .events = null,
    };

    pub fn link(pointer_iface: *const c.wl_interface) void {
        types_get_pointer[0] = @ptrCast(&device_interface);
        types_get_pointer[1] = pointer_iface;
    }
};

// ---------------------------------------------------------------------------
// zwp_text_input_manager_v3 / zwp_text_input_v3 (text-input-unstable-v3,
// version 1; IME composition for CJK input via fcitx5/ibus).
// Opcodes cross-checked against references/zt (native Zig implementation)
// and references/foot usage; both agree with the upstream protocol.
// manager requests: destroy=0, get_text_input=1 ("no": [text_input, seat])
// input requests: destroy=0, enable=1, disable=2, set_surrounding_text=3
//   ("sii"), set_text_change_cause=4 ("u"), set_content_type=5 ("uu"),
//   set_cursor_rectangle=6 ("iiii"), commit=7
// input events: enter=0 ("o": [surface]), leave=1,
//   preedit_string=2 ("?sii"), commit_string=3 ("?s"),
//   delete_surrounding_text=4 ("uu"), done=5 ("u")
// ---------------------------------------------------------------------------

pub const text_input = struct {
    pub const version: c_int = 1;
    pub const MANAGER_DESTROY: u32 = 0;
    pub const MANAGER_GET_TEXT_INPUT: u32 = 1;
    pub const DESTROY: u32 = 0;
    pub const ENABLE: u32 = 1;
    pub const DISABLE: u32 = 2;
    pub const SET_SURROUNDING_TEXT: u32 = 3;
    pub const SET_TEXT_CHANGE_CAUSE: u32 = 4;
    pub const SET_CONTENT_TYPE: u32 = 5;
    pub const SET_CURSOR_RECTANGLE: u32 = 6;
    pub const COMMIT: u32 = 7;
    pub const EVENT_ENTER: u32 = 0;
    pub const EVENT_LEAVE: u32 = 1;
    pub const EVENT_PREEDIT_STRING: u32 = 2;
    pub const EVENT_COMMIT_STRING: u32 = 3;
    pub const EVENT_DELETE_SURROUNDING_TEXT: u32 = 4;
    pub const EVENT_DONE: u32 = 5;
    /// Content hints (bitmask) and purposes; terminals use NONE/TERMINAL
    /// (foot parity: tells the IME not to offer autocorrect-style help).
    pub const HINT_NONE: u32 = 0;
    pub const PURPOSE_TERMINAL: u32 = 13;
    /// change_cause enum (protocol XML): input_method=0, other=1.
    pub const CHANGE_CAUSE_INPUT_METHOD: u32 = 0;
    pub const CHANGE_CAUSE_OTHER: u32 = 1;

    var types_get_text_input = [_]?*const c.wl_interface{ null, null };
    var manager_methods = [_]c.wl_message{
        .{ .name = "destroy", .signature = "", .types = null },
        .{ .name = "get_text_input", .signature = "no", .types = &types_get_text_input },
    };
    pub var manager_interface: c.wl_interface = .{
        .name = "zwp_text_input_manager_v3",
        .version = version,
        .method_count = 2,
        .methods = &manager_methods,
        .event_count = 0,
        .events = null,
    };
    var input_methods = [_]c.wl_message{
        .{ .name = "destroy", .signature = "", .types = null },
        .{ .name = "enable", .signature = "", .types = null },
        .{ .name = "disable", .signature = "", .types = null },
        .{ .name = "set_surrounding_text", .signature = "sii", .types = null },
        .{ .name = "set_text_change_cause", .signature = "u", .types = null },
        .{ .name = "set_content_type", .signature = "uu", .types = null },
        .{ .name = "set_cursor_rectangle", .signature = "iiii", .types = null },
        .{ .name = "commit", .signature = "", .types = null },
    };
    var types_enter = [_]?*const c.wl_interface{null};
    var input_events = [_]c.wl_message{
        .{ .name = "enter", .signature = "o", .types = &types_enter },
        .{ .name = "leave", .signature = "", .types = null },
        .{ .name = "preedit_string", .signature = "?sii", .types = null },
        .{ .name = "commit_string", .signature = "?s", .types = null },
        .{ .name = "delete_surrounding_text", .signature = "uu", .types = null },
        .{ .name = "done", .signature = "u", .types = null },
    };
    pub var input_interface: c.wl_interface = .{
        .name = "zwp_text_input_v3",
        .version = version,
        .method_count = 8,
        .methods = &input_methods,
        .event_count = 6,
        .events = &input_events,
    };

    pub fn link(seat_iface: *const c.wl_interface, surface_iface: *const c.wl_interface) void {
        types_get_text_input[0] = @ptrCast(&input_interface);
        types_get_text_input[1] = seat_iface;
        types_enter[0] = surface_iface;
    }
};

// ---------------------------------------------------------------------------
// zwp_primary_selection_device_manager_v1 / zwp_primary_selection_device_v1 /
// zwp_primary_selection_offer_v1 / zwp_primary_selection_source_v1
// (primary-selection-unstable-v1, version 1; X11-style PRIMARY selection).
// manager requests: create_source=0 ("n"), get_device=1 ("no"), destroy=2 ("")
// device requests: set_selection=0 ("?ou"), destroy=1 ("")
// device events: data_offer=0 ("n"), selection=1 ("?o")
// offer requests: receive=0 ("sh"), destroy=1 ("")
// offer events: offer=0 ("s")
// source requests: offer=0 ("s"), destroy=1 ("")
// source events: send=0 ("sh"), cancelled=1 ("")
// ---------------------------------------------------------------------------

pub const primary_selection = struct {
    pub const version: c_int = 1;

    // Manager requests
    pub const MANAGER_CREATE_SOURCE: u32 = 0;
    pub const MANAGER_GET_DEVICE: u32 = 1;
    pub const MANAGER_DESTROY: u32 = 2;

    // Device requests
    pub const DEVICE_SET_SELECTION: u32 = 0;
    pub const DEVICE_DESTROY: u32 = 1;

    // Device events
    pub const DEVICE_EVENT_DATA_OFFER: u32 = 0;
    pub const DEVICE_EVENT_SELECTION: u32 = 1;

    // Offer requests
    pub const OFFER_RECEIVE: u32 = 0;
    pub const OFFER_DESTROY: u32 = 1;

    // Offer events
    pub const OFFER_EVENT_OFFER: u32 = 0;

    // Source requests
    pub const SOURCE_OFFER: u32 = 0;
    pub const SOURCE_DESTROY: u32 = 1;

    // Source events
    pub const SOURCE_EVENT_SEND: u32 = 0;
    pub const SOURCE_EVENT_CANCELLED: u32 = 1;

    var types_create_source = [_]?*const c.wl_interface{null};
    var types_get_device = [_]?*const c.wl_interface{ null, null };
    var manager_methods = [_]c.wl_message{
        .{ .name = "create_source", .signature = "n", .types = &types_create_source },
        .{ .name = "get_device", .signature = "no", .types = &types_get_device },
        .{ .name = "destroy", .signature = "", .types = null },
    };
    pub var manager_interface: c.wl_interface = .{
        .name = "zwp_primary_selection_device_manager_v1",
        .version = version,
        .method_count = 3,
        .methods = &manager_methods,
        .event_count = 0,
        .events = null,
    };

    var types_set_selection = [_]?*const c.wl_interface{ null, null };
    var device_methods = [_]c.wl_message{
        .{ .name = "set_selection", .signature = "?ou", .types = &types_set_selection },
        .{ .name = "destroy", .signature = "", .types = null },
    };
    var types_data_offer = [_]?*const c.wl_interface{null};
    var types_selection = [_]?*const c.wl_interface{null};
    var device_events = [_]c.wl_message{
        .{ .name = "data_offer", .signature = "n", .types = &types_data_offer },
        .{ .name = "selection", .signature = "?o", .types = &types_selection },
    };
    pub var device_interface: c.wl_interface = .{
        .name = "zwp_primary_selection_device_v1",
        .version = version,
        .method_count = 2,
        .methods = &device_methods,
        .event_count = 2,
        .events = &device_events,
    };

    var offer_methods = [_]c.wl_message{
        .{ .name = "receive", .signature = "sh", .types = null },
        .{ .name = "destroy", .signature = "", .types = null },
    };
    var offer_events = [_]c.wl_message{
        .{ .name = "offer", .signature = "s", .types = null },
    };
    pub var offer_interface: c.wl_interface = .{
        .name = "zwp_primary_selection_offer_v1",
        .version = version,
        .method_count = 2,
        .methods = &offer_methods,
        .event_count = 1,
        .events = &offer_events,
    };

    var source_methods = [_]c.wl_message{
        .{ .name = "offer", .signature = "s", .types = null },
        .{ .name = "destroy", .signature = "", .types = null },
    };
    var source_events = [_]c.wl_message{
        .{ .name = "send", .signature = "sh", .types = null },
        .{ .name = "cancelled", .signature = "", .types = null },
    };
    pub var source_interface: c.wl_interface = .{
        .name = "zwp_primary_selection_source_v1",
        .version = version,
        .method_count = 2,
        .methods = &source_methods,
        .event_count = 2,
        .events = &source_events,
    };

    pub fn link(seat_iface: *const c.wl_interface) void {
        types_create_source[0] = @ptrCast(&source_interface);
        types_get_device[0] = @ptrCast(&device_interface);
        types_get_device[1] = seat_iface;
        types_set_selection[0] = @ptrCast(&source_interface);
        types_data_offer[0] = @ptrCast(&offer_interface);
        types_selection[0] = @ptrCast(&offer_interface);
    }
};

// ---------------------------------------------------------------------------
// linux-dmabuf-unstable-v1 (version 4):
//   zwp_linux_dmabuf_v1: destroy=0, create_params=1, get_default_feedback=2, get_surface_feedback=3
//   zwp_linux_buffer_params_v1: destroy=0, add=1, create=2, create_immed=3
//   zwp_linux_dmabuf_feedback_v1: destroy=0
// ---------------------------------------------------------------------------

pub const linux_dmabuf = struct {
    pub const version: c_int = 4;

    pub const DESTROY: u32 = 0;
    pub const CREATE_PARAMS: u32 = 1;
    pub const GET_DEFAULT_FEEDBACK: u32 = 2;
    pub const GET_SURFACE_FEEDBACK: u32 = 3;

    pub const PARAMS_DESTROY: u32 = 0;
    pub const PARAMS_ADD: u32 = 1;
    pub const PARAMS_CREATE: u32 = 2;
    pub const PARAMS_CREATE_IMMED: u32 = 3;

    pub const FEEDBACK_DESTROY: u32 = 0;

    var types_create_params = [_]?*const c.wl_interface{null};
    var types_get_default_feedback = [_]?*const c.wl_interface{null};
    var types_get_surface_feedback = [_]?*const c.wl_interface{ null, null };

    var dmabuf_methods = [_]c.wl_message{
        .{ .name = "destroy", .signature = "", .types = null },
        .{ .name = "create_params", .signature = "n", .types = &types_create_params },
        .{ .name = "get_default_feedback", .signature = "4n", .types = &types_get_default_feedback },
        .{ .name = "get_surface_feedback", .signature = "4no", .types = &types_get_surface_feedback },
    };
    var dmabuf_events = [_]c.wl_message{
        .{ .name = "format", .signature = "u", .types = null },
        .{ .name = "modifier", .signature = "3uuu", .types = null },
    };
    pub var dmabuf_interface: c.wl_interface = .{
        .name = "zwp_linux_dmabuf_v1",
        .version = version,
        .method_count = 4,
        .methods = &dmabuf_methods,
        .event_count = 2,
        .events = &dmabuf_events,
    };

    var types_create_immed = [_]?*const c.wl_interface{ null, null, null, null, null };
    var params_methods = [_]c.wl_message{
        .{ .name = "destroy", .signature = "", .types = null },
        .{ .name = "add", .signature = "huuuuu", .types = null },
        .{ .name = "create", .signature = "iiuu", .types = null },
        .{ .name = "create_immed", .signature = "2niiuu", .types = &types_create_immed },
    };
    var types_params_created = [_]?*const c.wl_interface{null};
    var params_events = [_]c.wl_message{
        .{ .name = "created", .signature = "n", .types = &types_params_created },
        .{ .name = "failed", .signature = "", .types = null },
    };
    pub var params_interface: c.wl_interface = .{
        .name = "zwp_linux_buffer_params_v1",
        .version = version,
        .method_count = 4,
        .methods = &params_methods,
        .event_count = 2,
        .events = &params_events,
    };

    var feedback_methods = [_]c.wl_message{
        .{ .name = "destroy", .signature = "", .types = null },
    };
    var feedback_events = [_]c.wl_message{
        .{ .name = "done", .signature = "", .types = null },
        .{ .name = "format_table", .signature = "hu", .types = null },
        .{ .name = "main_device", .signature = "a", .types = null },
        .{ .name = "tranche_done", .signature = "", .types = null },
        .{ .name = "tranche_target_device", .signature = "a", .types = null },
        .{ .name = "tranche_formats", .signature = "a", .types = null },
        .{ .name = "tranche_flags", .signature = "u", .types = null },
    };
    pub var feedback_interface: c.wl_interface = .{
        .name = "zwp_linux_dmabuf_feedback_v1",
        .version = version,
        .method_count = 1,
        .methods = &feedback_methods,
        .event_count = 7,
        .events = &feedback_events,
    };

    pub fn link(surface_iface: *const c.wl_interface, buffer_iface: *const c.wl_interface) void {
        types_create_params[0] = @ptrCast(&params_interface);
        types_get_default_feedback[0] = @ptrCast(&feedback_interface);
        types_get_surface_feedback[0] = @ptrCast(&feedback_interface);
        types_get_surface_feedback[1] = @ptrCast(surface_iface);
        types_create_immed[0] = @ptrCast(buffer_iface);
        types_params_created[0] = @ptrCast(buffer_iface);
    }
};

const std = @import("std");

fn cstr(p: [*c]const u8) ?[]const u8 {
    if (p == null) return null;
    return std.mem.span(@as([*:0]const u8, @ptrCast(p)));
}

fn expectName(iface: *const c.wl_interface, want: []const u8) !void {
    const got = cstr(iface.name) orelse return error.Fail;
    try std.testing.expectEqualStrings(want, got);
}

// Validates table shape against proto/xdg-shell.xml: every interface has a
// name, sane counts, non-null methods/events, and link() wires the object
// references marshal reads. Catches hand-table typos without a compositor.
test "xdg tables sane + linked" {
    linkAll();
    const ifaces = [_]*const c.wl_interface{
        &wm_base.interface,
        &xdg_surface.interface,
        &xdg_toplevel.interface,
    };
    const names = [_][]const u8{ "xdg_wm_base", "xdg_surface", "xdg_toplevel" };
    const methods = [_]c_int{ 4, 5, 14 };
    const events = [_]c_int{ 1, 1, 4 };
    for (ifaces, names, methods, events) |iface, want_name, want_m, want_e| {
        try expectName(iface, want_name);
        try std.testing.expectEqual(want_m, iface.method_count);
        try std.testing.expectEqual(want_e, iface.event_count);
        try std.testing.expect(iface.methods != null);
        try std.testing.expect(iface.events != null);
    }
    // get_xdg_surface "no": [xdg_surface, wl_surface].
    try std.testing.expect(wm_base.types_get_xdg_surface[0] != null);
    try std.testing.expect(wm_base.types_get_xdg_surface[1] != null);
    try expectName(wm_base.types_get_xdg_surface[0].?, "xdg_surface");
    try expectName(wm_base.types_get_xdg_surface[1].?, "wl_surface");
    try std.testing.expect(xdg_surface.types_get_toplevel[0] != null);
    // Opcode sanity (must match proto/xdg-shell.xml order).
    try std.testing.expectEqual(@as(u32, 2), wm_base.GET_XDG_SURFACE);
    try std.testing.expectEqual(@as(u32, 1), xdg_surface.GET_TOPLEVEL);
    try std.testing.expectEqual(@as(u32, 3), xdg_surface.SET_WINDOW_GEOMETRY);
    try std.testing.expectEqual(@as(u32, 4), xdg_surface.ACK_CONFIGURE);
    try std.testing.expectEqual(@as(u32, 4), xdg_toplevel.SHOW_WINDOW_MENU);
    try std.testing.expectEqual(@as(u32, 5), xdg_toplevel.MOVE);
    try std.testing.expectEqual(@as(u32, 9), xdg_toplevel.SET_MAXIMIZED);
    try std.testing.expectEqual(@as(u32, 10), xdg_toplevel.UNSET_MAXIMIZED);
    try std.testing.expectEqual(@as(u32, 13), xdg_toplevel.SET_MINIMIZED);
    // Cursor-shape tables (cursor-shape-v1): names, counts, linkage.
    try expectName(&cursor_shape.manager_interface, "wp_cursor_shape_manager_v1");
    try expectName(&cursor_shape.device_interface, "wp_cursor_shape_device_v1");
    try std.testing.expectEqual(@as(c_int, 3), cursor_shape.manager_interface.method_count);
    try std.testing.expectEqual(@as(c_int, 2), cursor_shape.device_interface.method_count);
    try std.testing.expect(cursor_shape.types_get_pointer[0] != null);
    try std.testing.expect(cursor_shape.types_get_pointer[1] != null);
    try expectName(cursor_shape.types_get_pointer[0].?, "wp_cursor_shape_device_v1");
    try expectName(cursor_shape.types_get_pointer[1].?, "wl_pointer");
    try std.testing.expectEqual(@as(u32, 1), cursor_shape.MANAGER_GET_POINTER);
    try std.testing.expectEqual(@as(u32, 1), cursor_shape.DEVICE_SET_SHAPE);
    try std.testing.expectEqual(@as(u32, 4), cursor_shape.SHAPE_POINTER);
    try std.testing.expectEqual(@as(u32, 9), cursor_shape.SHAPE_TEXT);
    try std.testing.expectEqual(@as(u32, 16), cursor_shape.SHAPE_GRAB);
    try std.testing.expectEqual(@as(u32, 17), cursor_shape.SHAPE_GRABBING);
    // text-input-v3 tables: names, counts, linkage, opcode order.
    try expectName(&text_input.manager_interface, "zwp_text_input_manager_v3");
    try expectName(&text_input.input_interface, "zwp_text_input_v3");
    try std.testing.expectEqual(@as(c_int, 2), text_input.manager_interface.method_count);
    try std.testing.expectEqual(@as(c_int, 8), text_input.input_interface.method_count);
    try std.testing.expectEqual(@as(c_int, 6), text_input.input_interface.event_count);
    try std.testing.expect(text_input.types_get_text_input[0] != null);
    try std.testing.expect(text_input.types_get_text_input[1] != null);
    try expectName(text_input.types_get_text_input[0].?, "zwp_text_input_v3");
    try expectName(text_input.types_enter[0].?, "wl_surface");
    try std.testing.expectEqual(@as(u32, 1), text_input.MANAGER_GET_TEXT_INPUT);
    try std.testing.expectEqual(@as(u32, 1), text_input.ENABLE);
    try std.testing.expectEqual(@as(u32, 3), text_input.SET_SURROUNDING_TEXT);
    try std.testing.expectEqual(@as(u32, 5), text_input.SET_CONTENT_TYPE);
    try std.testing.expectEqual(@as(u32, 6), text_input.SET_CURSOR_RECTANGLE);
    try std.testing.expectEqual(@as(u32, 7), text_input.COMMIT);
    try std.testing.expectEqual(@as(u32, 2), text_input.EVENT_PREEDIT_STRING);
    try std.testing.expectEqual(@as(u32, 5), text_input.EVENT_DONE);
    try std.testing.expectEqualStrings("sii", std.mem.span(text_input.input_methods[3].signature));
    try std.testing.expectEqualStrings("?sii", std.mem.span(text_input.input_events[2].signature));
    // decoration tables: names, counts, linkage, opcodes.
    try expectName(&decoration.manager_interface, "zxdg_decoration_manager_v1");
    try expectName(&decoration.toplevel_interface, "zxdg_toplevel_decoration_v1");
    try std.testing.expectEqual(@as(c_int, 2), decoration.manager_interface.method_count);
    try std.testing.expectEqual(@as(c_int, 3), decoration.toplevel_interface.method_count);
    try std.testing.expectEqual(@as(c_int, 1), decoration.toplevel_interface.event_count);
    try std.testing.expect(decoration.types_get_toplevel[0] != null);
    try std.testing.expect(decoration.types_get_toplevel[1] != null);
    try expectName(decoration.types_get_toplevel[0].?, "zxdg_toplevel_decoration_v1");
    try expectName(decoration.types_get_toplevel[1].?, "xdg_toplevel");
    try std.testing.expectEqual(@as(u32, 1), decoration.MANAGER_GET_TOPLEVEL_DECORATION);
    try std.testing.expectEqual(@as(u32, 1), decoration.TOPLEVEL_DECORATION_SET_MODE);
    try std.testing.expectEqual(@as(u32, 2), decoration.TOPLEVEL_DECORATION_UNSET_MODE);
    try std.testing.expectEqual(@as(u32, 1), decoration.MODE_CLIENT_SIDE);
    try std.testing.expectEqual(@as(u32, 2), decoration.MODE_SERVER_SIDE);
    // primary-selection tables: names, counts, linkage, opcodes.
    try expectName(&primary_selection.manager_interface, "zwp_primary_selection_device_manager_v1");
    try expectName(&primary_selection.device_interface, "zwp_primary_selection_device_v1");
    try expectName(&primary_selection.offer_interface, "zwp_primary_selection_offer_v1");
    try expectName(&primary_selection.source_interface, "zwp_primary_selection_source_v1");
    try std.testing.expectEqual(@as(c_int, 3), primary_selection.manager_interface.method_count);
    try std.testing.expectEqual(@as(c_int, 0), primary_selection.manager_interface.event_count);
    try std.testing.expectEqual(@as(c_int, 2), primary_selection.device_interface.method_count);
    try std.testing.expectEqual(@as(c_int, 2), primary_selection.device_interface.event_count);
    try std.testing.expectEqual(@as(c_int, 2), primary_selection.offer_interface.method_count);
    try std.testing.expectEqual(@as(c_int, 1), primary_selection.offer_interface.event_count);
    try std.testing.expectEqual(@as(c_int, 2), primary_selection.source_interface.method_count);
    try std.testing.expectEqual(@as(c_int, 2), primary_selection.source_interface.event_count);
    try std.testing.expect(primary_selection.types_create_source[0] != null);
    try expectName(primary_selection.types_create_source[0].?, "zwp_primary_selection_source_v1");
    try std.testing.expect(primary_selection.types_get_device[0] != null);
    try std.testing.expect(primary_selection.types_get_device[1] != null);
    try expectName(primary_selection.types_get_device[0].?, "zwp_primary_selection_device_v1");
    try expectName(primary_selection.types_get_device[1].?, "wl_seat");
    try std.testing.expect(primary_selection.types_set_selection[0] != null);
    try expectName(primary_selection.types_set_selection[0].?, "zwp_primary_selection_source_v1");
    try std.testing.expect(primary_selection.types_data_offer[0] != null);
    try expectName(primary_selection.types_data_offer[0].?, "zwp_primary_selection_offer_v1");
    try std.testing.expect(primary_selection.types_selection[0] != null);
    try expectName(primary_selection.types_selection[0].?, "zwp_primary_selection_offer_v1");
    try std.testing.expectEqual(@as(u32, 0), primary_selection.MANAGER_CREATE_SOURCE);
    try std.testing.expectEqual(@as(u32, 1), primary_selection.MANAGER_GET_DEVICE);
    try std.testing.expectEqual(@as(u32, 2), primary_selection.MANAGER_DESTROY);
    try std.testing.expectEqual(@as(u32, 0), primary_selection.DEVICE_SET_SELECTION);
    try std.testing.expectEqual(@as(u32, 1), primary_selection.DEVICE_DESTROY);
    try std.testing.expectEqual(@as(u32, 0), primary_selection.OFFER_RECEIVE);
    try std.testing.expectEqual(@as(u32, 1), primary_selection.OFFER_DESTROY);
    try std.testing.expectEqual(@as(u32, 0), primary_selection.SOURCE_OFFER);
    try std.testing.expectEqual(@as(u32, 1), primary_selection.SOURCE_DESTROY);
    // linux-dmabuf-unstable-v1 (v4): names, counts, linkage, opcodes.
    try expectName(&linux_dmabuf.dmabuf_interface, "zwp_linux_dmabuf_v1");
    try expectName(&linux_dmabuf.params_interface, "zwp_linux_buffer_params_v1");
    try expectName(&linux_dmabuf.feedback_interface, "zwp_linux_dmabuf_feedback_v1");
    try std.testing.expectEqual(@as(c_int, 4), linux_dmabuf.dmabuf_interface.method_count);
    try std.testing.expectEqual(@as(c_int, 2), linux_dmabuf.dmabuf_interface.event_count);
    try std.testing.expectEqual(@as(c_int, 4), linux_dmabuf.params_interface.method_count);
    try std.testing.expectEqual(@as(c_int, 2), linux_dmabuf.params_interface.event_count);
    try std.testing.expectEqual(@as(c_int, 1), linux_dmabuf.feedback_interface.method_count);
    try std.testing.expectEqual(@as(c_int, 7), linux_dmabuf.feedback_interface.event_count);
    try std.testing.expect(linux_dmabuf.types_create_params[0] != null);
    try expectName(linux_dmabuf.types_create_params[0].?, "zwp_linux_buffer_params_v1");
    try std.testing.expect(linux_dmabuf.types_get_default_feedback[0] != null);
    try expectName(linux_dmabuf.types_get_default_feedback[0].?, "zwp_linux_dmabuf_feedback_v1");
    try std.testing.expect(linux_dmabuf.types_create_immed[0] != null);
    try expectName(linux_dmabuf.types_create_immed[0].?, "wl_buffer");
    // viewporter + fractional-scale-v1: names, counts, linkage, opcodes.
    try expectName(&viewporter.manager_interface, "wp_viewporter");
    try expectName(&viewporter.viewport_interface, "wp_viewport");
    try std.testing.expectEqual(@as(c_int, 2), viewporter.manager_interface.method_count);
    try std.testing.expectEqual(@as(c_int, 3), viewporter.viewport_interface.method_count);
    try std.testing.expect(viewporter.types_get_viewport[0] != null);
    try std.testing.expect(viewporter.types_get_viewport[1] != null);
    try expectName(viewporter.types_get_viewport[0].?, "wp_viewport");
    try expectName(viewporter.types_get_viewport[1].?, "wl_surface");
    try std.testing.expectEqual(@as(u32, 1), viewporter.GET_VIEWPORT);
    try std.testing.expectEqual(@as(u32, 2), viewporter.VIEWPORT_SET_DESTINATION);
    try expectName(&fractional_scale.manager_interface, "wp_fractional_scale_manager_v1");
    try expectName(&fractional_scale.scale_interface, "wp_fractional_scale_v1");
    try std.testing.expectEqual(@as(c_int, 2), fractional_scale.manager_interface.method_count);
    try std.testing.expectEqual(@as(c_int, 1), fractional_scale.scale_interface.method_count);
    try std.testing.expectEqual(@as(c_int, 1), fractional_scale.scale_interface.event_count);
    try std.testing.expect(fractional_scale.types_get_fractional_scale[0] != null);
    try std.testing.expect(fractional_scale.types_get_fractional_scale[1] != null);
    try expectName(fractional_scale.types_get_fractional_scale[0].?, "wp_fractional_scale_v1");
    try expectName(fractional_scale.types_get_fractional_scale[1].?, "wl_surface");
    try std.testing.expectEqual(@as(u32, 1), fractional_scale.MANAGER_GET_FRACTIONAL_SCALE);
}
