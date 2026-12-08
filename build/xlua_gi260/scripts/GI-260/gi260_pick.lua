--[[
GI 260 plugin-side click picking (copied from the GTX 327 gtx327_pick.lua, itself
from the GI 275 gi_pick.lua and the G5 g5_pick.lua, 2026-10-16) ("compatibility
mode"). Changed apart from names: read_obj() applies the full animation stack
(ANIM_trans / ANIM_rotate, keyframed or not) evaluated once at load, because
the GI 260 buttons sit under a 180 deg flip and the pitch-compensation tilt.

X-Plane only picks OBJ manipulators from the aircraft's ONE cockpit object
(OBJ8 spec: "Only triangles in the cockpit object can be in the manipulation
plane"). GI-260.obj is attached as an ordinary object so that any aircraft can
take it without giving up its own cockpit object; its manipulators are
therefore ignored by X-Plane, and this module emulates them:

  * GI-260.obj is read at start-up: every ATTR_manip_* batch (type, cursor,
    commands, triangles with the static part of their animation).
  * The .acf is read for the slot(s) that attach GI-260.obj: offset, rotation,
    hide dataref. Plugin picking switches itself off for a slot that X-Plane
    can already pick natively (the slot IS the cockpit object, the slot is
    ticked "clickable" in Plane Maker (_obj_flags 16384, X-Plane 12.4.4), or
    the host cockpit object already carries the unit's click regions), so
    nothing ever fires twice. Picking is the fallback for aircraft whose slot
    is not ticked clickable and for older X-Plane versions.
  * Every frame the manipulator groups (one for the GI 260: TEST and MUTE sit
    in one ANIM block of GI-260.obj) are projected with
    the 3D-cockpit camera; one small, invisible, undecorated window is laid
    tightly over each group. Nothing of the host aircraft outside those
    rectangles is ever covered.
  * Inside a window, the mouse ray is intersected with the manipulator
    triangles: a hit fires the command (Begin on mouse down, End on mouse up,
    like X-Plane's own manipulators) and sets the cursor. Mouse wheel turns
    the knob.

Touch screen (GI 275): an ATTR_manip_device batch (the screen triangles)
is picked the same way; the hit's barycentric position gives the screen UV,
i.e. the device framebuffer pixel, which goes to P.on_touch(phase, x, y)
("down" / "drag" / "up", framebuffer px, y up). While a touch is held the
mouse ray is intersected with the touched triangle's plane, so a drag keeps
reporting (extrapolated) positions after it leaves the glass. The wheel over
the screen goes to P.on_wheel(x, y, clicks).

Limits: 3D cockpit view only (no VR controllers, no external views); host
geometry in front of the unit does not block it; animations are evaluated
once at load with the datarefs' values at that time (GI 260: its
laminar/gi260/unit_pitch_in_acf, which is fixed by the .acf), so moving parts
are not followed.
--]]

local P = {}

local U, log, config
local FT = 0.3048

local slots = {}        -- attached GI-260.obj instances: base offset (m, CG frame), rotation, hide dataref
local groups = {}       -- manipulator groups: { batches = {...}, verts = {...}, win = window }
local active = nil      -- { cmd = ref } command held by the current click
local dr = {}
local enabled = false
local status = "off"

-----------------------------------------------------------------------------
-- small vector helpers (tables {x, y, z})
-----------------------------------------------------------------------------

local sin, cos, rad, tan = math.sin, math.cos, math.rad, math.tan
local unpack = unpack or table.unpack

local function rot_x(v, a) local c, s = cos(a), sin(a); return { v[1], v[2] * c - v[3] * s, v[2] * s + v[3] * c } end
local function rot_y(v, a) local c, s = cos(a), sin(a); return { v[1] * c + v[3] * s, v[2], -v[1] * s + v[3] * c } end
local function rot_z(v, a) local c, s = cos(a), sin(a); return { v[1] * c - v[2] * s, v[1] * s + v[2] * c, v[3] } end

-- X-Plane heading/pitch/roll (deg) -> rotation of a vector from the rotated
-- frame into the parent frame; inverse undoes it. Same convention for the
-- pilot's head and for attached objects (heading CW, pitch up, roll right).
local function to_parent(v, psi, the, phi) return rot_y(rot_x(rot_z(v, -rad(phi)), rad(the)), -rad(psi)) end
local function to_child(v, psi, the, phi) return rot_z(rot_x(rot_y(v, rad(psi)), -rad(the)), rad(phi)) end

local function sub(a, b) return { a[1] - b[1], a[2] - b[2], a[3] - b[3] } end
local function add(a, b) return { a[1] + b[1], a[2] + b[2], a[3] + b[3] } end
local function cross(a, b) return { a[2] * b[3] - a[3] * b[2], a[3] * b[1] - a[1] * b[3], a[1] * b[2] - a[2] * b[1] } end
local function dot(a, b) return a[1] * b[1] + a[2] * b[2] + a[3] * b[3] end

-- Moller-Trumbore, both faces; returns distance along the ray and the
-- barycentric (u, v) of the hit, or nil. unbounded: hit the triangle's plane
-- anywhere (drags that leave the glass).
local function ray_tri(o, d, a, b, c, unbounded)
    local e1, e2 = sub(b, a), sub(c, a)
    local p = cross(d, e2)
    local det = dot(e1, p)
    if math.abs(det) < 1e-12 then return nil end
    local inv = 1 / det
    local t = sub(o, a)
    local u = dot(t, p) * inv
    if not unbounded and (u < 0 or u > 1) then return nil end
    local q = cross(t, e1)
    local v = dot(d, q) * inv
    if not unbounded and (v < 0 or u + v > 1) then return nil end
    local dist = dot(e2, q) * inv
    if dist <= 0 then return nil end
    return dist, u, v
end

-----------------------------------------------------------------------------
-- Files
-----------------------------------------------------------------------------

local function norm_path(p)
    p = (p or ""):gsub("\\", "/")
    local out = {}
    for part in p:gmatch("[^/]+") do
        if part == ".." and #out > 0 and out[#out] ~= ".." then
            out[#out] = nil
        elseif part ~= "." then
            out[#out + 1] = part
        end
    end
    local lead = p:match("^/") and "/" or ""
    return lead .. table.concat(out, "/")
end

local CURSORS = {
    four_arrows = "xplm_CursorFourArrows", hand = "xplm_CursorHandle", button = "xplm_CursorButton",
    rotate_small = "xplm_CursorRotateSmall", rotate_small_left = "xplm_CursorRotateSmallLeft",
    rotate_small_right = "xplm_CursorRotateSmallRight", rotate_medium = "xplm_CursorRotateMedium",
    rotate_medium_left = "xplm_CursorRotateMediumLeft", rotate_medium_right = "xplm_CursorRotateMediumRight",
    rotate_large = "xplm_CursorRotateLarge", rotate_large_left = "xplm_CursorRotateLargeLeft",
    rotate_large_right = "xplm_CursorRotateLargeRight", up_down = "xplm_CursorUpDown", down = "xplm_CursorDown",
    up = "xplm_CursorUp", left_right = "xplm_CursorLeftRight", left = "xplm_CursorLeft", right = "xplm_CursorRight",
    arrow = "xplm_CursorArrow",
}

local function cursor_id(name)
    local key = CURSORS[name or ""] or "xplm_CursorHandle"
    return (XPLMCursorStatus and XPLMCursorStatus[key]) or 0
end

-- manipulator line -> { kind = "hold" | "pair", axis = "x" | "y", cursor, cmds = { name... } }
local function parse_manip(p)
    local k = p[1]
    if k == "ATTR_manip_command" or k == "ATTR_manip_command_knob2" then
        return { kind = "hold", cursor = p[2], cmds = { p[3] } }
    elseif k == "ATTR_manip_command_switch_left_right" or k == "ATTR_manip_command_switch_left_right2"
        or k == "ATTR_manip_command_knob" then
        return { kind = "pair", axis = "x", cursor = p[2], cmds = { p[3], p[4] } }
    elseif k == "ATTR_manip_command_switch_up_down" or k == "ATTR_manip_command_switch_up_down2" then
        return { kind = "pair", axis = "y", cursor = p[2], cmds = { p[3], p[4] } }
    elseif k == "ATTR_manip_device" then
        -- ATTR_manip_device <cursor> <device> <tooltip>: the touch screen
        return { kind = "screen", cursor = p[2], cmds = {}, device = p[3] }
    end
    return nil
end

-- Animation frames: { r = 3x3 rotation (rows), t = translation }; a vertex v
-- of the frame lands at r * v + t in its parent (OBJ-local metres).
local function frame_copy(m)
    return { r = { { m.r[1][1], m.r[1][2], m.r[1][3] }, { m.r[2][1], m.r[2][2], m.r[2][3] },
        { m.r[3][1], m.r[3][2], m.r[3][3] } }, t = { m.t[1], m.t[2], m.t[3] } }
end

local function frame_apply(m, v)
    local r = m.r
    return { r[1][1] * v[1] + r[1][2] * v[2] + r[1][3] * v[3] + m.t[1],
        r[2][1] * v[1] + r[2][2] * v[2] + r[2][3] * v[3] + m.t[2],
        r[3][1] * v[1] + r[3][2] * v[2] + r[3][3] * v[3] + m.t[3] }
end

-- m = m * translate(d)
local function frame_trans(m, d)
    local w = frame_apply({ r = m.r, t = { 0, 0, 0 } }, d)
    m.t = { m.t[1] + w[1], m.t[2] + w[2], m.t[3] + w[3] }
end

-- m = m * rotate(axis, deg); right-handed, like OBJ8 ANIM_rotate
local function frame_rotate(m, ax, deg)
    local len = math.sqrt(ax[1] * ax[1] + ax[2] * ax[2] + ax[3] * ax[3])
    if len < 1e-9 or deg == 0 then return end
    local x, y, z = ax[1] / len, ax[2] / len, ax[3] / len
    local c, s = cos(rad(deg)), sin(rad(deg))
    local C = 1 - c
    local q = {
        { c + x * x * C, x * y * C - z * s, x * z * C + y * s },
        { y * x * C + z * s, c + y * y * C, y * z * C - x * s },
        { z * x * C - y * s, z * y * C + x * s, c + z * z * C },
    }
    local r, out = m.r, {}
    for i = 1, 3 do
        out[i] = {}
        for j = 1, 3 do out[i][j] = r[i][1] * q[1][j] + r[i][2] * q[2][j] + r[i][3] * q[3][j] end
    end
    m.r = out
end

-- keyframes { { value, out... } } -> outputs at value v (clamped at the ends)
local function key_eval(keys, v)
    if #keys == 0 then return nil end
    table.sort(keys, function(a, b) return a[1] < b[1] end)
    if v <= keys[1][1] then return { unpack(keys[1], 2) } end
    if v >= keys[#keys][1] then return { unpack(keys[#keys], 2) } end
    for i = 1, #keys - 1 do
        local a, b = keys[i], keys[i + 1]
        if v <= b[1] then
            local f = (b[1] > a[1]) and (v - a[1]) / (b[1] - a[1]) or 0
            local out = {}
            for j = 2, #a do out[j - 1] = a[j] + (b[j] - a[j]) * f end
            return out
        end
    end
    return { unpack(keys[#keys], 2) }
end

-- manipulator batches, vertices in OBJ-local metres with the animation stack
-- applied as it stands at load; value_of(dataref) gives the animation inputs.
-- Screen batches also keep the vertex UVs.
local function read_obj(path, value_of)
    local f = io.open(path, "r")
    if not f then return nil, "cannot open " .. path end
    local vt, idx, batches = {}, {}, {}
    local stack = { { r = { { 1, 0, 0 }, { 0, 1, 0 }, { 0, 0, 1 } }, t = { 0, 0, 0 } } }
    local manip, top_group, group_seq = nil, 0, 0
    local keyed = nil   -- open ANIM_rotate_begin / ANIM_trans_begin block
    local function val(dref) return (dref and dref ~= "none") and (value_of(dref) or 0) or 0 end
    for line in f:lines() do
        local p = {}
        for w in line:gmatch("%S+") do p[#p + 1] = w end
        local k = p[1]
        if k == "VT" then
            vt[#vt + 1] = { tonumber(p[2]), tonumber(p[3]), tonumber(p[4]), tonumber(p[8]) or 0, tonumber(p[9]) or 0 }
        elseif k == "IDX" or k == "IDX10" then
            for i = 2, #p do idx[#idx + 1] = tonumber(p[i]) end
        elseif k == "ANIM_begin" then
            if #stack == 1 then group_seq = group_seq + 1; top_group = group_seq end
            stack[#stack + 1] = frame_copy(stack[#stack])
        elseif k == "ANIM_end" then
            stack[#stack] = nil
            if #stack == 1 then top_group = 0 end
        elseif k == "ANIM_trans" then
            -- ANIM_trans x1 y1 z1 x2 y2 z2 v1 v2 dref
            local d = { tonumber(p[2]), tonumber(p[3]), tonumber(p[4]) }
            local v1, v2 = tonumber(p[8]), tonumber(p[9])
            if p[10] and v1 and v2 then
                d = key_eval({ { v1, d[1], d[2], d[3] },
                    { v2, tonumber(p[5]), tonumber(p[6]), tonumber(p[7]) } }, val(p[10]))
            end
            frame_trans(stack[#stack], d)
        elseif k == "ANIM_rotate" then
            -- ANIM_rotate x y z r1 r2 v1 v2 dref
            local a = tonumber(p[5])
            local v1, v2 = tonumber(p[7]), tonumber(p[8])
            if p[9] and v1 and v2 then
                a = key_eval({ { v1, a }, { v2, tonumber(p[6]) } }, val(p[9]))[1]
            end
            frame_rotate(stack[#stack], { tonumber(p[2]), tonumber(p[3]), tonumber(p[4]) }, a)
        elseif k == "ANIM_rotate_begin" then
            keyed = { kind = "rotate", axis = { tonumber(p[2]), tonumber(p[3]), tonumber(p[4]) }, dref = p[5], keys = {} }
        elseif k == "ANIM_trans_begin" then
            keyed = { kind = "trans", dref = p[2], keys = {} }
        elseif k == "ANIM_rotate_key" and keyed then
            keyed.keys[#keyed.keys + 1] = { tonumber(p[2]), tonumber(p[3]) }
        elseif k == "ANIM_trans_key" and keyed then
            keyed.keys[#keyed.keys + 1] = { tonumber(p[2]), tonumber(p[3]), tonumber(p[4]), tonumber(p[5]) }
        elseif (k == "ANIM_rotate_end" or k == "ANIM_trans_end") and keyed then
            local out = key_eval(keyed.keys, val(keyed.dref))
            if out and keyed.kind == "rotate" then
                frame_rotate(stack[#stack], keyed.axis, out[1])
            elseif out then
                frame_trans(stack[#stack], out)
            end
            keyed = nil
        elseif k and k:sub(1, 11) == "ATTR_manip_" then
            manip = (k ~= "ATTR_manip_none") and parse_manip(p) or nil
            if k ~= "ATTR_manip_none" and not manip then log("pick: unsupported manipulator ignored: " .. k) end
        elseif k == "TRIS" and manip then
            local first, count = tonumber(p[2]), tonumber(p[3])
            local m = stack[#stack]
            local tris = {}
            for i = first, first + count - 1, 3 do
                local tri = { uv = {} }
                for j = 0, 2 do
                    local v = vt[idx[i + j + 1] + 1]
                    tri[j + 1] = frame_apply(m, v)
                    tri.uv[j + 1] = { v[4], v[5] }
                end
                tris[#tris + 1] = tri
            end
            batches[#batches + 1] = {
                kind = manip.kind, axis = manip.axis, cursor = manip.cursor, cmd_names = manip.cmds,
                tris = tris,
                -- batches outside any animation are their own group
                group = (top_group ~= 0) and top_group or (1000 + #batches),
            }
        end
    end
    f:close()
    return batches
end

local function read_acf(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local obja = {}
    local root = {}
    for line in f:lines() do
        local n, key, val = line:match("^P _obja/(%d+)/(%S+) (.*)$")
        if n then
            n = tonumber(n)
            obja[n] = obja[n] or {}
            obja[n][key] = val:gsub("%s+$", "")
        else
            local k2, v2 = line:match("^P acf/(%S+) (.*)$")
            if k2 == "_cgY" or k2 == "_cgZ" then root[k2] = tonumber(v2) end
        end
    end
    f:close()
    return obja, root
end

local function file_contains(path, needle)
    local f = io.open(path, "r")
    if not f then return false end
    local s = f:read("*a")
    f:close()
    return s:find(needle, 1, true) ~= nil
end

-----------------------------------------------------------------------------
-- Datarefs
-----------------------------------------------------------------------------

local function find(name)
    local h = XPLMFindDataRef(name)
    if h == nil then log("pick: dataref not found: " .. name) end
    return h
end

local scratch = {}

-- "path[3]" or "path" -> number, any type
local function read_any(h, index)
    if h == nil then return 0 end
    local t = XPLMGetDataRefTypes(h)
    if index then
        if t % 16 >= 8 then -- float array bit
            if XPLMGetDatavf(h, scratch, index, 1) == 1 then return scratch[1] or 0 end
        elseif t % 32 >= 16 then
            if XPLMGetDatavi(h, scratch, index, 1) == 1 then return scratch[1] or 0 end
        end
        return 0
    end
    if t % 4 >= 2 then return XPLMGetDataf(h) end
    if t % 2 >= 1 then return XPLMGetDatai(h) end
    if t % 8 >= 4 then return XPLMGetDatad(h) end
    return 0
end

local function hide_ref(spec)
    if not spec or spec == "" or spec == "none" then return nil end
    local name, index = spec:match("^(.-)%[(%d+)%]$")
    name = name or spec
    local h = XPLMFindDataRef(name)
    if h == nil then return nil end
    return { h = h, index = index and tonumber(index) or nil }
end

-----------------------------------------------------------------------------
-- Camera
-----------------------------------------------------------------------------

local cam = { ok = false }
local proj_m = {}

-- the camera of the last frame drawn (CG frame), read in a window's draw
-- callback: pos, axes, t (XPLMGetElapsedTime, s)
local drawn = { t = nil }
-- older than this (no window shown for a while): the head and the flight loop
local DRAWN_MAX_AGE_S = 0.25
-- the drawn camera this far from the pilot's head is not the cockpit's (a
-- G-load or head-tracking move is centimetres)
local DRAWN_MAX_OFF_M = 0.5
-- older than DRAWN_MAX_AGE_S but younger than this: the head plus the last
-- drawn offset from it (a camera jump back to the head would move the window)
local DRAWN_HOLD_S = 2

local function num(x) return tonumber(tostring(x)) or 0 end

local function now() return XPLMGetElapsedTime and num(XPLMGetElapsedTime()) or nil end

local function bounds()
    local b = XPLMGetScreenBoundsGlobal()
    if type(b) == "table" then
        return num(b.outLeft or b[1]), num(b.outTop or b[2]), num(b.outRight or b[3]), num(b.outBottom or b[4])
    end
    return 0, 0, 0, 0
end

-- The projection X-Plane really used for the last 3D frame. It includes the
-- mouse-wheel zoom, which field_of_view_deg does not (zoomed 72.5 deg showed
-- as 38 deg). OpenGL column-major: m[0] = 1/tan_h, m[5] = 1/tan_v, m[8]/m[9]
-- = frustum shift. Into c; false if not readable.
local function read_projection(c)
    local m = proj_m
    local ok = dr.proj and XPLMGetDatavf(dr.proj, m, 0, 16) == 16
        and m[1] and m[6] and m[1] > 0.05 and m[6] > 0.05 and m[11] and m[11] < 0
    if not ok then return false end
    c.tan_h, c.tan_v = 1 / m[1], 1 / m[6]
    c.shift_x, c.shift_y = -m[9], -m[10]
    return true
end

local function update_camera()
    cam.ok = false
    if XPLMGetDatai(dr.view_type) ~= 1026 then return end          -- 3D cockpit only
    if dr.vr and XPLMGetDatai(dr.vr) ~= 0 then return end
    local l, t, r, b = bounds()
    if r - l < 10 or t - b < 10 then return end
    local ww, wh = XPLMGetDatai(dr.win_w), XPLMGetDatai(dr.win_h)
    local aspect = (ww > 0 and wh > 0) and (ww / wh) or ((r - l) / (t - b))
    cam.l, cam.t, cam.r, cam.b = l, t, r, b
    -- no projection matrix: the field of view
    if not read_projection(cam) then
        cam.tan_h = tan(rad(XPLMGetDataf(dr.fov) * 0.5))
        cam.tan_v = cam.tan_h / aspect
        cam.shift_x = XPLMGetDataf(dr.fov_hr) * 2      -- frustum shift, 1 = one screen width
        cam.shift_y = XPLMGetDataf(dr.fov_vr) * 2
    end
    -- the camera of the frame on screen, while a window is drawn
    local tn = now()
    if drawn.t and tn and tn >= drawn.t and tn - drawn.t <= DRAWN_MAX_AGE_S then
        cam.pos, cam.ax_r, cam.ax_u, cam.ax_b = drawn.pos, drawn.ax_r, drawn.ax_u, drawn.ax_b
        if drawn.tan_h then
            cam.tan_h, cam.tan_v, cam.shift_x, cam.shift_y = drawn.tan_h, drawn.tan_v, drawn.shift_x, drawn.shift_y
        end
        cam.ok = true
        return
    end
    -- position: the pilot's head in the aircraft frame (without the G-loaded
    -- camera's movement), plus the last drawn offset for a while
    cam.pos = { XPLMGetDataf(dr.hx), XPLMGetDataf(dr.hy), XPLMGetDataf(dr.hz) }
    if drawn.off and tn and tn >= drawn.t and tn - drawn.t <= DRAWN_HOLD_S then
        cam.pos = add(cam.pos, drawn.off)
    end
    -- orientation: the camera X-Plane really rendered (world view angles, which
    -- include the aircraft attitude), brought into the aircraft frame. The head
    -- angles alone were off by ~25 px at large head yaw with the aircraft pitched.
    local vh, vp, vr = XPLMGetDataf(dr.vhdg), XPLMGetDataf(dr.vpitch), XPLMGetDataf(dr.vroll)
    local ah, ap, ar = XPLMGetDataf(dr.apsi), XPLMGetDataf(dr.athe), XPLMGetDataf(dr.aphi)
    local function axis(v) return to_child(to_parent(v, vh, vp, vr), ah, ap, ar) end
    cam.ax_r, cam.ax_u, cam.ax_b = axis({ 1, 0, 0 }), axis({ 0, 1, 0 }), axis({ 0, 0, 1 })
    cam.ok = true
end

-- In a window's draw callback: the camera of the frame on screen. View angles
-- and attitude of the same frame give the axes, the projection of the same
-- frame goes with them (a zoom in progress). Position: view_x/y/z - local_x/y/z
-- turned into the aircraft frame (the head moved by the G-loaded camera, head
-- tracking, a view change on its way); the pilot's head (exact) when that is
-- within the float step of view_x/y/z (millimetres far from the local origin)
-- or not the cockpit camera.
local function capture_camera()
    if XPLMGetDatai(dr.view_type) ~= 1026 then return end
    local t = now()
    if not t then return end
    local vh, vp, vr = XPLMGetDataf(dr.vhdg), XPLMGetDataf(dr.vpitch), XPLMGetDataf(dr.vroll)
    local ah, ap, ar = XPLMGetDataf(dr.apsi), XPLMGetDataf(dr.athe), XPLMGetDataf(dr.aphi)
    local function axis(v) return to_child(to_parent(v, vh, vp, vr), ah, ap, ar) end
    local head = { XPLMGetDataf(dr.hx), XPLMGetDataf(dr.hy), XPLMGetDataf(dr.hz) }
    local pos = head
    if dr.vx and dr.vy and dr.vz and dr.lx and dr.ly and dr.lz then
        local vx, vy, vz = XPLMGetDataf(dr.vx), XPLMGetDataf(dr.vy), XPLMGetDataf(dr.vz)
        -- local_x/y/z as doubles (they are float too: the float drops millimetres)
        local getd = XPLMGetDatad or XPLMGetDataf
        local p = to_child({ vx - getd(dr.lx), vy - getd(dr.ly), vz - getd(dr.lz) }, ah, ap, ar)
        local off = sub(p, head)
        local d = math.sqrt(dot(off, off))
        local step = math.max(math.abs(vx), math.abs(vy), math.abs(vz)) / 8388608      -- 2^-23
        if d > 2 * step and d <= DRAWN_MAX_OFF_M then
            pos = p
            if not drawn.moved then
                drawn.moved = true
                log(string.format("pick: camera from the drawn view (%.0f mm from the pilot's head)", d * 1000))
            end
        end
    end
    drawn.off = sub(pos, head)
    drawn.pos, drawn.t = pos, t
    drawn.ax_r, drawn.ax_u, drawn.ax_b = axis({ 1, 0, 0 }), axis({ 0, 1, 0 }), axis({ 0, 0, 1 })
    if not read_projection(drawn) then drawn.tan_h = nil end
    -- the clicks that come before the next flight loop
    if cam.ok then
        cam.pos, cam.ax_r, cam.ax_u, cam.ax_b = drawn.pos, drawn.ax_r, drawn.ax_u, drawn.ax_b
        if drawn.tan_h then
            cam.tan_h, cam.tan_v, cam.shift_x, cam.shift_y = drawn.tan_h, drawn.tan_v, drawn.shift_x, drawn.shift_y
        end
    end
end

-- CG-frame vector -> camera frame (x right, y up, z toward the viewer)
local function cam_local(v)
    return { dot(v, cam.ax_r), dot(v, cam.ax_u), dot(v, cam.ax_b) }
end

-- CG-frame point -> global boxels, or nil if behind the camera
local function project(p)
    local c = cam_local(sub(p, cam.pos))
    if c[3] > -1e-4 then return nil end
    local nx = (c[1] / -c[3]) / cam.tan_h + cam.shift_x
    local ny = (c[2] / -c[3]) / cam.tan_v + cam.shift_y
    return cam.l + (nx * 0.5 + 0.5) * (cam.r - cam.l), cam.b + (ny * 0.5 + 0.5) * (cam.t - cam.b)
end

-- global boxels -> ray (origin, dir) in the CG frame
local function mouse_ray(x, y)
    local nx = ((x - cam.l) / (cam.r - cam.l)) * 2 - 1 - cam.shift_x
    local ny = ((y - cam.b) / (cam.t - cam.b)) * 2 - 1 - cam.shift_y
    local a, b = nx * cam.tan_h, ny * cam.tan_v
    local d = {
        a * cam.ax_r[1] + b * cam.ax_u[1] - cam.ax_b[1],
        a * cam.ax_r[2] + b * cam.ax_u[2] - cam.ax_b[2],
        a * cam.ax_r[3] + b * cam.ax_u[3] - cam.ax_b[3],
    }
    return cam.pos, d
end

local function slot_visible(s)
    if not s.hide then return true end
    return read_any(s.hide.h, s.hide.index) == 0
end

local function to_cg(s, v) return add(to_parent(v, s.psi, s.the, s.phi), s.base) end

-----------------------------------------------------------------------------
-- Hit test
-----------------------------------------------------------------------------

-- nearest manipulator hit for a group: batch, slot, triangle, barycentric u, v
local function hit_group(g, x, y)
    if not cam.ok then return nil end
    local o, d = mouse_ray(x, y)
    local best, bb, bs, bt, bu, bv = nil, nil, nil, nil, nil, nil
    for _, s in ipairs(slots) do
        if s.on and slot_visible(s) then
            -- ray into the object's frame
            local lo = to_child(sub(o, s.base), s.psi, s.the, s.phi)
            local ld = to_child(d, s.psi, s.the, s.phi)
            for _, b in ipairs(g.batches) do
                for _, tri in ipairs(b.tris) do
                    local dist, u, v = ray_tri(lo, ld, tri[1], tri[2], tri[3])
                    if dist and (not best or dist < best) then
                        best, bb, bs, bt, bu, bv = dist, b, s, tri, u, v
                    end
                end
            end
        end
    end
    return bb, bs, bt, bu, bv
end

-- the group under the window first; windows of different groups can overlap
-- (the knob sits inside the screen's bounding box), so then every group
local function hit_any(g, x, y)
    local b, s, tri, u, v = hit_group(g, x, y)
    if b then return b, s, tri, u, v end
    for _, o in ipairs(groups) do
        if o ~= g then
            b, s, tri, u, v = hit_group(o, x, y)
            if b then return b, s, tri, u, v end
        end
    end
    return nil
end

-- barycentric (u, v) on a screen triangle -> device framebuffer px (y up)
local function tri_px(tri, u, v)
    local w = 1 - u - v
    local uv = tri.uv
    local tu = w * uv[1][1] + u * uv[2][1] + v * uv[3][1]
    local tv = w * uv[1][2] + u * uv[2][2] + v * uv[3][2]
    return tu * (config.screen_fb_w or 1), tv * (config.screen_fb_h or 1)
end

-- which command of a "pair" batch: screen side of the batch centre
local function pair_index(b, s, x, y)
    local cx, cy = project(to_cg(s, b.center))
    if not cx then return 1 end
    if b.axis == "y" then return (y >= cy) and 1 or 2 end
    return (x >= cx) and 1 or 2
end

-- a "pair" batch in the same group, for the mouse wheel
local function wheel_batch(g, b)
    if b.kind == "pair" then return b end
    -- a push cap turns the knob it sits on: the pair batch nearest in depth
    -- (GI 275 dual knob: the small knob's cap -> the small knob, not the large)
    local best, bd = nil, math.huge
    for _, o in ipairs(g.batches) do
        if o.kind == "pair" then
            local d = math.abs(o.center[3] - b.center[3])
            if d < bd then best, bd = o, d end
        end
    end
    return best
end

-----------------------------------------------------------------------------
-- Window callbacks
-----------------------------------------------------------------------------

P.on_touch = nil   -- function(phase, x, y): set by the master script
P.on_wheel = nil   -- function(x, y, clicks)

-- while a touch is held: the mouse on the touched triangle's plane
local function drag_px(x, y)
    if not (active and active.tri and cam.ok) then return nil end
    local o, d = mouse_ray(x, y)
    local s, tri = active.slot, active.tri
    local lo = to_child(sub(o, s.base), s.psi, s.the, s.phi)
    local ld = to_child(d, s.psi, s.the, s.phi)
    local dist, u, v = ray_tri(lo, ld, tri[1], tri[2], tri[3], true)
    if not dist then return nil end
    return tri_px(tri, u, v)
end

local function end_active(x, y)
    if active then
        if active.cmd then XPLMCommandEnd(active.cmd) end
        if active.tri and P.on_touch then
            local fx, fy = active.fx, active.fy
            if x then
                local px, py = drag_px(x, y)
                if px then fx, fy = px, py end
            end
            P.on_touch("up", fx, fy)
        end
        active = nil
    end
end

local function on_draw(win, g)
    -- invisible: the window only catches the mouse over the unit's controls,
    -- and reads the camera of the frame on screen
    local ok, err = pcall(capture_camera)
    if not ok and not drawn.err then
        drawn.err = true
        log("pick: camera capture error " .. tostring(err))
    end
end

local function on_click(win, x, y, mouse, g)
    local ok, ret = pcall(function()
        if mouse == XPLMMouseStatus.xplm_MouseDown then
            end_active()
            local b, s, tri, u, v = hit_any(g, x, y)
            if not b then return config.pick_pass_misses ~= 0 and 0 or 1 end
            if b.kind == "screen" then
                local fx, fy = tri_px(tri, u, v)
                active = { tri = tri, slot = s, fx = fx, fy = fy }
                if config.pick_debug ~= 0 then log(string.format("pick: touch %.1f, %.1f", fx, fy)) end
                if P.on_touch then P.on_touch("down", fx, fy) end
                return 1
            end
            local i = (b.kind == "pair") and pair_index(b, s, x, y) or 1
            local c = b.cmds[i]
            if c then
                XPLMCommandBegin(c)
                active = { cmd = c }
            end
            if config.pick_debug ~= 0 then log("pick: " .. tostring(b.cmd_names[i])) end
            return 1
        elseif mouse == XPLMMouseStatus.xplm_MouseDrag then
            if active and active.tri then
                local fx, fy = drag_px(x, y)
                if fx then
                    active.fx, active.fy = fx, fy
                    if P.on_touch then P.on_touch("drag", fx, fy) end
                end
            end
        elseif mouse == XPLMMouseStatus.xplm_MouseUp then
            end_active(x, y)
        end
        return 1
    end)
    if not ok then
        log("pick: click error " .. tostring(ret))
        end_active()
        return 1
    end
    return ret
end

local function on_cursor(win, x, y, g)
    local ok, ret = pcall(function()
        local b, s = hit_any(g, x, y)
        if not b then return XPLMCursorStatus.xplm_CursorDefault end
        local name = b.cursor or "hand"
        if b.kind == "pair" and name:match("^rotate_%a+$") and b.axis == "x" then
            name = name .. ((pair_index(b, s, x, y) == 1) and "_right" or "_left")
        end
        return cursor_id(name)
    end)
    if not ok then return 0 end
    return ret
end

local function on_wheel(win, x, y, wheel, clicks, g)
    local ok, ret = pcall(function()
        local b, s, tri, u, v = hit_any(g, x, y)
        if not b then return false end
        if b.kind == "screen" then
            if P.on_wheel and clicks ~= 0 then
                local fx, fy = tri_px(tri, u, v)
                P.on_wheel(fx, fy, clicks)
            end
            return true
        end
        local w = wheel_batch(g, b)
        if w and wheel == 0 and clicks ~= 0 then
            local c = (clicks > 0) and w.cmds[1] or w.cmds[2]
            for _ = 1, math.min(math.abs(clicks), 10) do XPLMCommandOnce(c) end
        end
        return true     -- consume over the unit's controls
    end)
    if not ok then return true end
    return ret
end

-----------------------------------------------------------------------------
-- Public
-----------------------------------------------------------------------------

function P.init(util, cfg)
    U, config = util, cfg
    log = U.log
end

-- obj_path: this package's GI-260.obj; acf_path: the user aircraft
function P.load(obj_path, acf_path)
    slots, groups = {}, {}
    status = "off"
    if config.pick_mode == 0 then
        status = "disabled in config.ini"
        log("pick: " .. status)
        return
    end
    local obja, root = read_acf(acf_path)
    if not obja then
        status = "cannot read " .. acf_path
        log("pick: " .. status)
        return
    end
    local acf_dir = norm_path(acf_path):match("^(.*)/[^/]*$") or ""
    local cg = { 0, (root._cgY or 0) * FT, (root._cgZ or 0) * FT }
    local function resolve(file) return norm_path(acf_dir .. "/objects/" .. file) end

    -- which slots attach the unit's OBJ: this package's file, else any file
    -- with the same name
    local want = string.lower(norm_path(obj_path))
    local base_name = want:match("([^/]+)$") or want
    local matches, cockpit_file = {}, nil
    for n, o in pairs(obja) do
        local file = o._v10_att_file_stl
        local flags = tonumber(o._obj_flags or "0") or 0
        if file and (flags % 4096) >= 2048 then cockpit_file = resolve(file) end
        if file and string.lower(resolve(file)) == want then matches[#matches + 1] = n end
    end
    if #matches == 0 then
        for n, o in pairs(obja) do
            local file = o._v10_att_file_stl
            if file and string.lower(resolve(file)):match("([^/]+)$") == base_name then
                matches[#matches + 1] = n
                obj_path = resolve(file)
            end
        end
    end
    if #matches == 0 then
        status = base_name .. " is not attached in " .. acf_path
        log("pick: " .. status)
        return
    end

    -- animation inputs, read once ("name" or "name[i]"); GI-260.obj's tilt is
    -- keyed by laminar/gi260/unit_pitch_in_acf, published by GI-260.lua
    local function value_of(spec)
        local ref = hide_ref(spec)
        if not ref then
            log("pick: animation dataref not found, using 0: " .. tostring(spec))
            return 0
        end
        return read_any(ref.h, ref.index)
    end
    local batches, err = read_obj(obj_path, value_of)
    if not batches then
        status = err
        log("pick: " .. err)
        return
    end
    local injected = cockpit_file and file_contains(cockpit_file, config.pick_inject_marker or "laminar/gi260") or false
    table.sort(matches)
    for _, n in ipairs(matches) do
        local o = obja[n]
        local flags = tonumber(o._obj_flags or "0") or 0
        local s = {
            n = n,
            base = {
                (tonumber(o._v10_att_x_acf_prt_ref) or 0) * FT - cg[1],
                (tonumber(o._v10_att_y_acf_prt_ref) or 0) * FT - cg[2],
                (tonumber(o._v10_att_z_acf_prt_ref) or 0) * FT - cg[3],
            },
            psi = tonumber(o._v10_att_psi_ref) or 0,
            the = tonumber(o._v10_att_the_ref) or 0,
            phi = tonumber(o._v10_att_phi_ref) or 0,
            hide = hide_ref(o._obj_hide_dataref),
            on = true,
        }
        if (flags % 4096) >= 2048 then
            s.on, s.why = false, "slot is the cockpit object (native clicks)"
        elseif (flags % 32768) >= 16384 and config.pick_mode ~= 2 then
            -- Plane Maker's "clickable" box (12.4.4: an attached object's
            -- manipulators are then X-Plane's own; picking too would fire twice)
            s.on, s.why = false, "slot is ticked clickable (native clicks)"
        elseif injected and config.pick_mode ~= 2 then
            s.on, s.why = false, "cockpit object already has the unit's click regions"
        end
        slots[#slots + 1] = s
        log(string.format("pick: %s slot %d at (%.3f, %.3f, %.3f) m from CG: %s", obj_path, n,
            s.base[1], s.base[2], s.base[3], s.on and "plugin picking" or s.why))
    end

    -- group the batches, resolve commands, cache vertices for the window rects
    local by_id = {}
    for _, b in ipairs(batches) do
        b.cmds = {}
        for i, name in ipairs(b.cmd_names) do b.cmds[i] = XPLMFindCommand(name) end
        local sx, sy, sz, n = 0, 0, 0, 0
        for _, tri in ipairs(b.tris) do
            for j = 1, 3 do sx, sy, sz, n = sx + tri[j][1], sy + tri[j][2], sz + tri[j][3], n + 1 end
        end
        b.center = { sx / n, sy / n, sz / n }
        local g = by_id[b.group]
        if not g then
            g = { batches = {}, verts = {}, rect = { 0, 0, 0, 0 } }
            by_id[b.group] = g
            groups[#groups + 1] = g
        end
        g.batches[#g.batches + 1] = b
        for _, tri in ipairs(b.tris) do
            for j = 1, 3 do g.verts[#g.verts + 1] = tri[j] end
        end
    end
    for _, g in ipairs(groups) do
        for _, b in ipairs(g.batches) do
            if b.kind == "screen" then g.screen = true end
        end
    end
    status = string.format("%d manipulator group(s), %d batch(es)", #groups, #batches)
    log("pick: " .. status)
end

function P.enable()
    if #groups == 0 then return end
    local any = false
    for _, s in ipairs(slots) do any = any or s.on end
    if not any then return end
    dr.view_type = find("sim/graphics/view/view_type")
    dr.vr = XPLMFindDataRef("sim/graphics/VR/enabled")
    dr.win_w = find("sim/graphics/view/window_width")
    dr.win_h = find("sim/graphics/view/window_height")
    dr.fov = find("sim/graphics/view/field_of_view_deg")
    dr.fov_hr = find("sim/graphics/view/field_of_view_horizontal_ratio")
    dr.fov_vr = find("sim/graphics/view/field_of_view_vertical_ratio")
    dr.proj = find("sim/graphics/view/projection_matrix_3d")
    dr.vhdg = find("sim/graphics/view/view_heading")
    dr.vpitch = find("sim/graphics/view/view_pitch")
    dr.vroll = find("sim/graphics/view/view_roll")
    dr.apsi = find("sim/flightmodel/position/psi")
    dr.athe = find("sim/flightmodel/position/theta")
    dr.aphi = find("sim/flightmodel/position/phi")
    dr.hx = find("sim/graphics/view/pilots_head_x")
    dr.hy = find("sim/graphics/view/pilots_head_y")
    dr.hz = find("sim/graphics/view/pilots_head_z")
    dr.hpsi = find("sim/graphics/view/pilots_head_psi")
    dr.hthe = find("sim/graphics/view/pilots_head_the")
    dr.hphi = find("sim/graphics/view/pilots_head_phi")
    -- the drawn camera's position (any missing: the pilot's head)
    dr.vx = XPLMFindDataRef("sim/graphics/view/view_x")
    dr.vy = XPLMFindDataRef("sim/graphics/view/view_y")
    dr.vz = XPLMFindDataRef("sim/graphics/view/view_z")
    dr.lx = XPLMFindDataRef("sim/flightmodel/position/local_x")
    dr.ly = XPLMFindDataRef("sim/flightmodel/position/local_y")
    dr.lz = XPLMFindDataRef("sim/flightmodel/position/local_z")
    for _, g in ipairs(groups) do
        g.win = XPLMCreateWindowEx({
            left = 0, top = 1, right = 1, bottom = 0,
            visible = false,
            drawWindowFunc = on_draw,
            handleMouseClickFunc = on_click,
            handleCursorFunc = on_cursor,
            handleMouseWheelFunc = on_wheel,
            refcon = g,
            decorateAsFloatingWindow = XPLMWindowDecoration.xplm_WindowDecorationNone,
            layer = XPLMWindowLayer.xplm_WindowLayerFlightOverlay,
        })
        g.shown = false
    end
    enabled = true
end

local function hide(g)
    if g.shown then
        XPLMSetWindowIsVisible(g.win, false)
        g.shown = false
    end
end

-- per frame: lay each window over its group's projected bounding box
function P.update()
    if not enabled then return end
    update_camera()
    for _, g in ipairs(groups) do
        local l, t, r, b = nil, nil, nil, nil
        if cam.ok and not active then
            for _, s in ipairs(slots) do
                if s.on and slot_visible(s) then
                    for _, v in ipairs(g.verts) do
                        local x, y = project(to_cg(s, v))
                        if not x then l = nil; break end
                        l = l and math.min(l, x) or x
                        r = r and math.max(r, x) or x
                        b = b and math.min(b, y) or y
                        t = t and math.max(t, y) or y
                    end
                end
            end
        end
        if active then
            -- keep the window still while a click is held
        elseif l and r > cam.l and l < cam.r and t > cam.b and b < cam.t
            and (r - l) < (cam.r - cam.l) * (g.screen and 0.95 or 0.5) then
            l, b = math.floor(l) - 1, math.floor(b) - 1
            r, t = math.ceil(r) + 1, math.ceil(t) + 1
            g.rect = { l, t, r, b }
            XPLMSetWindowGeometry(g.win, l, t, r, b)
            if config.pick_debug ~= 0 then
                g.dbg = (g.dbg or 0) + 1
                if g.dbg % 60 == 1 then
                    log(string.format("pick: window %s  l %d t %d r %d b %d  (screen %d %d %d %d)",
                        tostring(g.batches[1].cmd_names[1]), l, t, r, b, cam.l, cam.t, cam.r, cam.b))
                    -- self-test: the projected centre of each batch must pick that batch
                    for _, bt in ipairs(g.batches) do
                        local s1 = slots[1] or {}
                        local pt = bt.center
                        if bt.kind == "pair" then
                            -- rim: a point 90 % of the way to its outermost vertex (right side)
                            local far = pt
                            for _, tri in ipairs(bt.tris) do
                                for j = 1, 3 do if tri[j][1] > far[1] then far = tri[j] end end
                            end
                            pt = { pt[1] + (far[1] - pt[1]) * 0.9, pt[2], far[3] }
                        end
                        local px, py = project(to_cg(s1, pt))
                        local hb, hs = hit_group(g, px, py)
                        local side = (hb and hb.kind == "pair") and pair_index(hb, hs, px, py) or 1
                        log(string.format("pick: self-test %s at %.1f,%.1f -> %s", tostring(bt.cmd_names[1]),
                            px or -1, py or -1, hb and tostring(hb.cmd_names[side]) or "MISS"))
                    end
                end
            end
            if not g.shown then
                XPLMSetWindowIsVisible(g.win, true)
                g.shown = true
            end
        else
            hide(g)
        end
    end
end

function P.disable()
    end_active()
    for _, g in ipairs(groups) do
        if g.win then
            XPLMDestroyWindow(g.win)
            g.win = nil
        end
    end
    enabled = false
end

function P.status() return status end

return P
